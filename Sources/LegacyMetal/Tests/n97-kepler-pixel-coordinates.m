// n97-kepler-pixel-coordinates: a sampler with pixel coordinates (coord::pixel, normalizedCoordinates = NO) read a texture with mip levels as if the
// coordinates were normalized, nearly always its last texel; a view of one level too. Apple's image filters (MPS) have such samplers: 38 of 40 runs came
// out wrong. Fix: LegacyMetalCompat, item 103, LEGACY_METAL_KEPLER_PIXEL_COORDINATES. Checks, against the CPU: samples, filtered ones, gathers and
// offsets with the shader's and the app's samplers in kernel, vertex and fragment functions, from whole textures, views of one and more levels, a slice of
// an array, a swizzled view and 3D textures, in six formats; that direct reads and size queries of the same texture still see its levels; one encoder
// that reads a texture with pixel coordinates and normalized ones in turn; the texture index the fix takes for itself; and four of Apple's filters.
// Argument: GPU name (default: NVIDIA).
#import "stages.h"
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

static const char *const bug = "n97-kepler-pixel-coordinates";
enum { kWidth = 53, kHeight = 38, kDepth = 6, kSlices = 3, kLevels = 4, kRow = 1024 };
typedef struct { float at[3]; uint32_t level; float want; } Item;
typedef enum { kWhole, kFirstLevel, kUpperLevels, kLastLevel, kSlice, kSwizzled, kVolume, kTextures } Kind;
static const char *const kKindNames[] = {"a texture", "a view of level 0", "a view of levels 1 and 2", "a view of level 3", "a view of a slice from level 1", "a swizzled view", "a 3D texture"};
static const struct { MTLPixelFormat format; int bytes; const char *name; } kFormats[] = {
    {MTLPixelFormatR32Float, 4, "R32Float"}, {MTLPixelFormatRGBA8Unorm, 4, "RGBA8Unorm"}, {MTLPixelFormatR8Unorm, 1, "R8Unorm"},
    {MTLPixelFormatRGBA32Float, 16, "RGBA32Float"}, {MTLPixelFormatRG16Unorm, 4, "RG16Unorm"}, {MTLPixelFormatDepth32Float, 4, "Depth32Float"}};
typedef struct { const char *sample; float dx, dy; int kind; } Way;  // kind: 0 one texel, at dx, dy; 1 the mean of it and its right neighbor; 2 with reads and queries
static const Way kWays[] = {
    {"t.sample(own, p).x", 0, 0, 0}, {"t.sample(own, p, level(0)).x", 0, 0, 0}, {"t.sample(pixels, p, level(0)).x", 0, 0, 0}, {"t.sample(pixels, p).x", 0, 0, 0},
    {"t.sample(ownSmooth, p + 0.5 * right, level(0)).x", 0, 0, 1}, {"t.sample(own, p, level(0), OFFSET(3, -2)).x", 3, -2, 0},
    {"t.gather(own, p.xy + 0.5).w", 0, 0, 0}, {"t.sample(own, p).x + (t.get_num_mip_levels() == levels && t.read(uint2(p.xy) >> 1, 1).x == other ? 0 : 5)", 0, 0, 2},
};

static float valueOf(int x, int y, int slice, int level) { return (float)((x * 7 + y * 31 + slice * 57 + level * 101) % 251) / 255; }
static int sizeAt(int size, int level) { return MAX(size >> level, 1); }

static id<MTLTexture> texture(id<MTLCommandQueue> queue, Kind kind, int format) {
    const bool isVolume = kind == kVolume, isArray = kind == kSlice;
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = isVolume ? MTLTextureType3D : isArray ? MTLTextureType2DArray : MTLTextureType2D;
    d.pixelFormat = kFormats[format].format;
    d.width = kWidth, d.height = kHeight, d.mipmapLevelCount = kLevels;
    if (isVolume) d.depth = kDepth;
    if (isArray) d.arrayLength = kSlices;
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> made = [queue.device newTextureWithDescriptor:d];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    const int bytes = kFormats[format].bytes;
    for (int level = 0; level < kLevels; level++)
        for (int slice = 0; slice < (isVolume ? sizeAt(kDepth, level) : isArray ? kSlices : 1); slice++) {
            const int width = sizeAt(kWidth, level), height = sizeAt(kHeight, level);
            id<MTLBuffer> rows = [queue.device newBufferWithLength:kRow * height options:0];
            for (int y = 0; y < height; y++)
                for (int x = 0; x < width; x++) {
                    const float value = valueOf(x, y, slice, level);
                    char *texel = (char *)rows.contents + y * kRow + x * bytes;
                    if (d.pixelFormat == MTLPixelFormatRGBA8Unorm || d.pixelFormat == MTLPixelFormatR8Unorm) memset(texel, (int)lroundf(value * 255), bytes);
                    else if (d.pixelFormat == MTLPixelFormatRG16Unorm) memset(texel, (int)lroundf(value * 255), bytes);  // v * 257 of 65535
                    else for (int c = 0; c < bytes / 4; c++) ((float *)texel)[c] = value;
                }
            [blit copyFromBuffer:rows sourceOffset:0 sourceBytesPerRow:kRow sourceBytesPerImage:kRow * height sourceSize:MTLSizeMake(width, height, 1)
                       toTexture:made destinationSlice:isVolume ? 0 : slice destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, isVolume ? slice : 0)];
        }
    [blit endEncoding];
    return reproRun(commands) ? made : nil;
}
static NSRange levelsOf(Kind kind) {
    return kind == kFirstLevel ? NSMakeRange(0, 1) : kind == kUpperLevels ? NSMakeRange(1, 2) : kind == kLastLevel ? NSMakeRange(3, 1) : kind == kSlice ? NSMakeRange(1, 3) : NSMakeRange(0, kLevels);
}
static id<MTLTexture> shown(id<MTLTexture> whole, Kind kind) {
    if (kind == kWhole || kind == kVolume) return whole;
    const NSRange slices = NSMakeRange(kind == kSlice ? 2 : 0, 1);
    if (kind != kSwizzled) return [whole newTextureViewWithPixelFormat:whole.pixelFormat textureType:MTLTextureType2D levels:levelsOf(kind) slices:slices];
    const MTLTextureSwizzleChannels swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleOne, MTLTextureSwizzleRed, MTLTextureSwizzleZero, MTLTextureSwizzleRed);
    return [whole newTextureViewWithPixelFormat:whole.pixelFormat textureType:MTLTextureType2D levels:levelsOf(kind) slices:slices swizzle:swizzle];
}
static NSArray<id<MTLSamplerState>> *samplers(id<MTLDevice> dev) {
    MTLSamplerDescriptor *normal = [MTLSamplerDescriptor new], *pixels = [MTLSamplerDescriptor new];
    normal.mipFilter = MTLSamplerMipFilterNearest;
    pixels.normalizedCoordinates = NO;
    return @[[dev newSamplerStateWithDescriptor:normal], [dev newSamplerStateWithDescriptor:pixels]];
}
static bool isNear(float got, float want) { return fabsf(got - want) < 0.001f; }

// Its GPU can't change the order of a texture's channels
static bool isIvyBridge(id<MTLDevice> device) { return [device.name containsString:@"HD Graphics 4000"] || [device.name containsString:@"HD Graphics 2500"]; }
static NSString *fault(id<MTLCommandQueue> queue, Kind kind, int format, const Way *way, Stage stage) {
    const bool isDepth = kFormats[format].format == MTLPixelFormatDepth32Float, isVolume = kind == kVolume;
    NSString *type = isVolume ? @"texture3d<float>" : isDepth ? @"depth2d<float>" : @"texture2d<float>", *sample = @(way->sample);
    if (isDepth) sample = [sample stringByReplacingOccurrencesOfString:@").x" withString:@")"];
    if (kind == kSwizzled) sample = [[sample stringByReplacingOccurrencesOfString:@").x" withString:@").y"] stringByReplacingOccurrencesOfString:@"+ 0.5)" withString:@"+ 0.5, int2(0), component::y)"];
    const NSRange levels = levelsOf(kind);
    const int first = (int)levels.location, slice = kind == kSlice ? 2 : 0;
    NSString *work = [NSString stringWithFormat:@"struct Item { packed_float3 at; uint level; float want; };\ntypedef device const Item *IN;\n#define OFFSET(x, y) %@\n"
        "constexpr sampler own(coord::pixel, address::clamp_to_edge), ownSmooth(coord::pixel, filter::linear, address::clamp_to_edge);\n"
        "static void work(uint i, IN in, device ulong *out, %@ t, sampler app, sampler pixels) {\n    %@ p = float3(in[i].at)%@, right(0);\n    right.x = 1;\n"
        "    const uint levels = in[i].level; const float other = in[i].want;\n    out[i] = as_type<uint>(float(%@));\n}\n",
        isVolume ? @"int3(x, y, 0)" : @"int2(x, y)", type, isVolume ? @"float3" : @"float2", isVolume ? @"" : @".xy", sample];
    NSError *error = nil;
    id<MTLLibrary> library = [queue.device newLibraryWithSource:inEveryStageWith(work, type) options:nil error:&error];
    id pipeline = library ? stagePipeline(library, stage, &error) : nil;
    if (!pipeline) return error.localizedDescription ?: @"doesn't compile";
    id<MTLTexture> view = nil;
    @try {
        view = shown(texture(queue, kind, format), kind);
    } @catch (NSException *e) {  // an unfixed stack has no swizzled ones
        if (!isIvyBridge(queue.device)) return e.reason ?: @"no such view";
    }
    if (!view) return kind == kSwizzled && isIvyBridge(queue.device) ? nil : @"no such view";
    id<MTLBuffer> items = [queue.device newBufferWithLength:kItems * sizeof(Item) options:0], out = [queue.device newBufferWithLength:kItems * 8 options:0];
    float want[kItems];
    const int width = sizeAt(kWidth, first), height = sizeAt(kHeight, first);
    for (int i = 0; i < kItems; i++) {
        Item *item = (Item *)items.contents + i;
        const int x = (int)random() % width, y = (int)random() % height, z = isVolume ? (int)random() % kDepth : slice;
        const int atX = MAX(0, MIN(width - 1, x + (int)way->dx)), atY = MAX(0, MIN(height - 1, y + (int)way->dy));
        *item = (Item){{x + 0.5f, y + 0.5f, z + 0.5f}, (uint32_t)levels.length, 0};
        want[i] = valueOf(atX, atY, z, first);
        if (way->kind == 1) want[i] = (want[i] + valueOf(MIN(width - 1, x + 1), y, z, first)) / 2;
        if (way->kind == 2) {  // the shader compares what it reads itself, so it needs the exact value
            const int x1 = MIN(x >> 1, sizeAt(kWidth, first + 1) - 1), y1 = MIN(y >> 1, sizeAt(kHeight, first + 1) - 1);
            item->at[0] = MIN(x, x1 * 2 + 1) + 0.5f, item->at[1] = MIN(y, y1 * 2 + 1) + 0.5f;
            want[i] = valueOf((int)item->at[0], (int)item->at[1], z, first);
            item->want = valueOf((int)item->at[0] >> 1, (int)item->at[1] >> 1, z, first + 1);
        }
    }
    memset(out.contents, 0xff, out.length);
    if (!runStageWith(queue, pipeline, stage, items, out, @[view], samplers(queue.device))) return @"the GPU failed";
    for (int i = 0; i < kItems; i++) {
        const Item *item = (const Item *)items.contents + i;
        float got;
        memcpy(&got, (const uint64_t *)out.contents + i, sizeof got);
        if (!isNear(got, want[i])) return [NSString stringWithFormat:@"at %g, %g, %g got %g, want %g", item->at[0], item->at[1], item->at[2], got * 255, want[i] * 255];
    }
    return nil;
}

// One encoder, one texture: pipelines and samplers with pixel coordinates and with normalized ones in turn, set in all the ways there are
// A kernel with 16 x 16 threads: `body` gives a value, from t (index 0) and u (index 64) and the app's sampler with pixel coordinates.
static id kernelFor(id<MTLDevice> dev, NSString *body, bool usesSecond) {
    NSString *source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nconstexpr sampler own(coord::pixel), normal(mip_filter::nearest);\n"
        "kernel void k(texture2d<float> t [[texture(0)]], %@ sampler app [[sampler(0)]], device float *out [[buffer(0)]], uint2 n [[thread_position_in_grid]]) {\n"
        "    const float2 p = float2(n) + 0.5;\n    out[n.y * 16 + n.x] = %@;\n}\n", reproUniqueComment(), usesSecond ? @"texture2d<float> u [[texture(64)]]," : @"", body];
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:&error];
    return library ? [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:&error] : nil;
}
// The kernels of one encoder; what's bound stays. The first is made when the encoder has its textures already.
static NSString *sequenceFault(id<MTLCommandQueue> queue) {
    static const struct { const char *body; bool usesSecond; int slice, level; } kKernels[] = {
        {"t.sample(own, p).x", false, 0, 0},
        {"t.sample(own, p).x", true, 0, 0},                                                      // the same code, u isn't used
        {"u.read(n).x", true, 1, 0},                                                             // the index the fix takes for t's sampler
        {"t.sample(own, p).x + 0 * u.read(n).x", true, 0, 0},                                    // is the shader's
        {"t.sample(normal, p / float2(26, 19), level(1)).x + 0 * t.sample(own, p).x", false, 0, 1},
        {"t.sample(own, p).x + 0 * t.sample(normal, p / float2(26, 19), level(1)).x", false, 0, 0},
        {"t.read(n, 1).x + 0 * t.sample(app, p).x", false, 0, 1},
        {"t.sample(app, p).x", false, 0, 0},
        {"u.sample(app, p).x", true, 1, 0},
        {"t.read(n, 1).x", false, 0, 1},
    };
    enum { kCount = sizeof kKernels / sizeof *kKernels };
    id<MTLDevice> dev = queue.device;
    id<MTLTexture> t = texture(queue, kWhole, 0), array = texture(queue, kSlice, 0);
    id<MTLTexture> u = [array newTextureViewWithPixelFormat:array.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(0, kLevels) slices:NSMakeRange(1, 1)];
    id<MTLBuffer> out = [dev newBufferWithLength:kCount * 1024 options:0];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
    [e setTexture:t atIndex:0];
    [e setTexture:u atIndex:64];
    for (int k = 0; k < kCount; k++) {
        id pipeline = kernelFor(dev, @(kKernels[k].body), kKernels[k].usesSecond);
        if (!pipeline) return [NSString stringWithFormat:@"%s doesn't compile", kKernels[k].body];
        if (strstr(kKernels[k].body, "(app")) [e setSamplerState:samplers(dev)[1] atIndex:0];
        [e setComputePipelineState:pipeline];
        [e setBuffer:out offset:k * 1024 atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake(2, 2, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    }
    [e endEncoding];
    if (!reproRun(commands)) return @"the GPU failed";
    for (int k = 0; k < kCount; k++)
        for (int i = 0; i < 256; i++) {
            const float got = ((float *)out.contents)[k * 256 + i], want = valueOf(i % 16, i / 16, kKernels[k].slice, kKernels[k].level);
            if (kKernels[k].usesSecond && k == 3) continue;  // left as it is: neither index is free
            if (!isNear(got, want)) return [NSString stringWithFormat:@"kernel %d (%s) at %d, %d got %g, want %g", k, kKernels[k].body, i % 16, i / 16, got * 255, want * 255];
        }
    return nil;
}
static NSString *mixedFault(id<MTLCommandQueue> queue, bool isFragment) {
    NSString *source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nconstexpr sampler own(coord::pixel);\n"
        "static float byOwn(texture2d<float> t, float2 n) { return t.sample(own, n).x; }\n"
        "static float byApp(texture2d<float> t, sampler s, float2 n, constant float3 &scale) { return t.sample(s, n * scale.xy, level(scale.z)).x; }\n"
        "kernel void ownKernel(texture2d<float> t [[texture(2)]], device float *out [[buffer(0)]], uint2 n [[thread_position_in_grid]]) { out[n.y * 16 + n.x] = byOwn(t, float2(n) + 0.5); }\n"
        "kernel void appKernel(texture2d<float> t [[texture(2)]], sampler s [[sampler(3)]], constant float3 &scale [[buffer(1)]], device float *out [[buffer(0)]], uint2 n [[thread_position_in_grid]]) { out[n.y * 16 + n.x] = byApp(t, s, float2(n) + 0.5, scale); }\n"
        "vertex float4 corner(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment void ownFragment(float4 at [[position]], texture2d<float> t [[texture(2)]], device float *out [[buffer(0)]]) { out[uint(at.y) * 16 + uint(at.x)] = byOwn(t, at.xy); }\n"
        "fragment void appFragment(float4 at [[position]], texture2d<float> t [[texture(2)]], sampler s [[sampler(3)]], constant float3 &scale [[buffer(1)]], device float *out [[buffer(0)]]) { out[uint(at.y) * 16 + uint(at.x)] = byApp(t, s, at.xy, scale); }\n", reproUniqueComment()];
    id<MTLDevice> dev = queue.device;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:&error];
    id pipelines[2];
    for (int k = 0; library && k < 2; k++) {
        id<MTLFunction> function = [library newFunctionWithName:[NSString stringWithFormat:@"%s%s", k ? "app" : "own", isFragment ? "Fragment" : "Kernel"]];
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"corner"];
        d.fragmentFunction = isFragment ? function : nil;
        d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
        pipelines[k] = isFragment ? (id)[dev newRenderPipelineStateWithDescriptor:d error:&error] : [dev newComputePipelineStateWithFunction:function error:&error];
    }
    if (!pipelines[0] || !pipelines[1]) return error.localizedDescription;
    enum { kOwn, kPixels, kNormal, kNormalUpper };
    static const int kSteps[] = {kNormalUpper, kOwn, kNormalUpper, kPixels, kNormal, kPixels, kOwn, kNormalUpper, kNormalUpper, kPixels, kPixels, kOwn, kOwn, kNormal};
    enum { kCount = sizeof kSteps / sizeof *kSteps };
    id<MTLTexture> t = texture(queue, kWhole, 0);
    NSArray<id<MTLSamplerState>> *both = samplers(dev);
    id<MTLBuffer> out = [dev newBufferWithLength:kCount * 1024 options:0];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    MTLTextureDescriptor *target = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:16 height:16 mipmapped:NO];
    target.usage = MTLTextureUsageRenderTarget;
    target.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:target];
    id<MTLComputeCommandEncoder> ce = isFragment ? nil : [commands computeCommandEncoder];
    id<MTLRenderCommandEncoder> re = isFragment ? [commands renderCommandEncoderWithDescriptor:pass] : nil;
    [ce setTexture:t atIndex:2], [re setFragmentTexture:t atIndex:2];
    for (int k = 0; k < kCount; k++) {
        const int step = kSteps[k];
        const float level = step == kNormalUpper, scale[4] = {step >= kNormal ? 1.f / sizeAt(kWidth, (int)level) : 1, step >= kNormal ? 1.f / sizeAt(kHeight, (int)level) : 1, level, 0}, low = 0, high = 9;
        id<MTLSamplerState> sampler = both[step == kPixels];
        const NSRange at = NSMakeRange(3, 1);
        if (ce) {
            [ce setComputePipelineState:pipelines[step != kOwn]];
            if (k % 4 == 0) [ce setSamplerState:sampler atIndex:3];
            else if (k % 4 == 1) [ce setSamplerStates:&sampler withRange:at];
            else if (k % 4 == 2) [ce setSamplerState:sampler lodMinClamp:low lodMaxClamp:high atIndex:3];
            else [ce setSamplerStates:&sampler lodMinClamps:&low lodMaxClamps:&high withRange:at];
            if (k == 9) [ce setTexture:t atIndex:2];
            [ce setBytes:scale length:16 atIndex:1];
            [ce setBuffer:out offset:k * 1024 atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(2, 2, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        } else {
            [re setRenderPipelineState:pipelines[step != kOwn]];
            if (k % 4 == 0) [re setFragmentSamplerState:sampler atIndex:3];
            else if (k % 4 == 1) [re setFragmentSamplerStates:&sampler withRange:at];
            else if (k % 4 == 2) [re setFragmentSamplerState:sampler lodMinClamp:low lodMaxClamp:high atIndex:3];
            else [re setFragmentSamplerStates:&sampler lodMinClamps:&low lodMaxClamps:&high withRange:at];
            if (k == 9) [re setFragmentTexture:t atIndex:2];
            [re setFragmentBytes:scale length:16 atIndex:1];
            [re setFragmentBuffer:out offset:k * 1024 atIndex:0];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
    }
    [ce endEncoding], [re endEncoding];
    if (!reproRun(commands)) return @"the GPU failed";
    for (int k = 0; k < kCount; k++)
        for (int i = 0; i < 256; i++) {
            const float got = ((float *)out.contents)[k * 256 + i], want = valueOf(i % 16, i / 16, 0, kSteps[k] == kNormalUpper);
            if (!isNear(got, want)) return [NSString stringWithFormat:@"step %d (%s) at %d, %d got %g, want %g", k, (const char *[]){"the shader's sampler", "pixel coordinates", "normalized", "normalized, level 1"}[kSteps[k]], i % 16, i / 16, got * 255, want * 255];
        }
    return nil;
}

// Apple's filters: a texture with levels has to give what one without gives
static NSString *filterFault(id<MTLCommandQueue> queue, int which, int level) {
    id<MTLDevice> dev = queue.device;
    MPSUnaryImageKernel *filter = which == 0 ? [[MPSImageGaussianBlur alloc] initWithDevice:dev sigma:2] : which == 1 ? [[MPSImageSobel alloc] initWithDevice:dev]
                                : which == 2 ? [[MPSImageAreaMax alloc] initWithDevice:dev kernelWidth:3 kernelHeight:3] : [[MPSImageLanczosScale alloc] initWithDevice:dev];
    const int width = sizeAt(kWidth, level), height = sizeAt(kHeight, level);
    id<MTLTexture> whole = texture(queue, kWhole, 0), results[2], sources[2];
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:width height:height mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    sources[0] = level ? [whole newTextureViewWithPixelFormat:whole.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(level, 1) slices:NSMakeRange(0, 1)] : whole;
    sources[1] = [dev newTextureWithDescriptor:d];
    id<MTLBuffer> out[2];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:whole sourceSlice:0 sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(width, height, 1) toTexture:sources[1] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    for (int k = 0; k < 2; k++) {
        results[k] = [dev newTextureWithDescriptor:d];
        [filter encodeToCommandBuffer:commands sourceTexture:sources[k] destinationTexture:results[k]];
    }
    blit = [commands blitCommandEncoder];
    for (int k = 0; k < 2; k++) {
        out[k] = [dev newBufferWithLength:kRow * height options:0];
        [blit copyFromTexture:results[k] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(width, height, 1) toBuffer:out[k] destinationOffset:0 destinationBytesPerRow:kRow destinationBytesPerImage:kRow * height];
    }
    [blit endEncoding];
    if (!reproRun(commands)) return @"the GPU failed";
    int differ = 0;
    for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++) differ += !isNear(((float *)((char *)out[0].contents + y * kRow))[x], ((float *)((char *)out[1].contents + y * kRow))[x]);
    return differ ? [NSString stringWithFormat:@"%d of %d pixels", differ, width * height] : nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        NSMutableArray<NSString *> *failures = [NSMutableArray array];
        int checks = 1;
        srandom(97);
        NSString *first = sequenceFault(queue);  // before anything else: nothing is tracked yet
        if (first) [failures addObject:[@"one encoder, " stringByAppendingString:first]];
        for (Kind kind = 0; kind < kTextures; kind++)
            for (size_t w = 0; w < sizeof kWays / sizeof *kWays; w++)
                for (Stage stage = 0; stage < kStages; stage++) @autoreleasepool {
                    const Way *way = &kWays[w];
                    const int format = kind == kSwizzled ? 0 : (int)(w + kind + stage) % (kind == kVolume ? 5 : 6);
                    if (strstr(way->sample, "gather") && kind == kVolume) continue;
                    if (way->kind == 2 && (kind == kVolume || levelsOf(kind).length < 2 || kFormats[format].format == MTLPixelFormatDepth32Float)) continue;
                    NSString *what = fault(queue, kind, way->kind == 2 || strstr(way->sample, "gather") ? 0 : format, way, stage);
                    checks++;
                    if (what) [failures addObject:[NSString stringWithFormat:@"%s, %s in a %s: %@", kKindNames[kind], way->sample, kStageNames[stage], what]];
                }
        for (int k = 0; k < 4; k++, checks++) {
            if (k == 2) {  // from here on, LegacyMetalCompat keeps track of all bindings, for the atomics on such textures (n42)
                NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\nkernel void k(texture2d<uint, access::read_write> t [[texture(0)]]) { t.write(t.read(uint2(0)) + 1, uint2(0)); }";
                id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:nil];
                if (library) [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:nil];
                NSString *what = sequenceFault(queue);
                checks++;
                if (what) [failures addObject:[@"with all bindings tracked, " stringByAppendingString:what]];
            }
            NSString *what = mixedFault(queue, k & 1);
            if (what) [failures addObject:[NSString stringWithFormat:@"one texture read in turns by %s: %@", k & 1 ? "fragment functions" : "kernels", what]];
        }
        if (MPSSupportsMTLDevice(dev))
            for (int which = 0; which < 4; which++)
                for (int level = 0; level < 3; level++, checks++) {
                    NSString *what = filterFault(queue, which, level);
                    if (what) [failures addObject:[NSString stringWithFormat:@"Apple's %s of level %d of a texture with levels: %@ wrong", (const char *[]){"blur", "Sobel filter", "maximum", "scaled copy"}[which], level, what]];
                }
        if (getenv("SHOW")) for (NSString *f in failures) printf("%s\n", f.UTF8String);
        if (failures.count) return FAIL(bug, "%s: %lu of %d checks wrong, e.g. %s", dev.name.UTF8String, (unsigned long)failures.count, checks, failures[0].UTF8String);
        return PASS(bug, "%s: %d checks", dev.name.UTF8String, checks);
    }
}
