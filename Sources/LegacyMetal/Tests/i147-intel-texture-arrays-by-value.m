// A function that gets an array of textures or samplers by value gets a copy of it. Where a shader calls such functions in a branch and again after it, the front end builds
// the copy once on each side of the branch and hands the whole array on. Then nothing saw any more which textures its elements are: a picked one read as 0.
#import "repro.h"

enum { kElements = 4, kSide = 8, kWidth = 64, kThreads = 64, kPick = 1 };
typedef uint32_t (*Expected)(uint32_t i), (*Texels)(uint32_t element, uint32_t x);
typedef struct { const char *name, *body; Expected expected; } Way;
static uint32_t texel(uint32_t element, uint32_t x) { return 1000 * (element % kElements + 1) + x % kWidth; }
static uint32_t other(uint32_t element, uint32_t x) { return 7000 + texel(element, x); }
static uint32_t level(uint32_t sampler) { return 100 * (sampler % kElements + 1); }
static uint32_t oneSide(uint32_t i) { return (i & 1 ? texel(i >> 2, i + 3) : i) * 7 + texel(kPick + 2, i + 1); }
static uint32_t bothSides(uint32_t i) { return (i & 1 ? texel(i >> 2, i + 3) : texel(kPick, i)) * 7 + texel(i >> 1, i + 1); }
static uint32_t nested(uint32_t i) { return (i & 1 ? i & 2 ? texel(i >> 2, i) : texel(i >> 3, i) : i) * 7 + texel(kPick + 2, i + 1); }
static uint32_t threeCalls(uint32_t i) { return ((i & 1 ? texel(i, i) : i) * 7 + (i & 2 ? texel(kPick, i) : 5)) * 7 + texel(i >> 2, i); }
static uint32_t loop(uint32_t i) {
    uint32_t r = i;
    for (uint32_t n = 0; n < 3; n++) r = r * 3 + (i >> n & 1 ? texel(i + n, i) : n);
    return r * 7 + texel(kPick, i);
}
static uint32_t twoArrays(uint32_t i) { return ((i & 1 ? texel(i >> 1, i) : other(i >> 1, i)) * 7 + texel(kPick + 2, i)) * 7 + other(kPick + 1, i); }
static uint32_t samplers(uint32_t i) { return (i & 1 ? level(i >> 2) : i) * 7 + level(kPick + 2); }
static const Way kWays[] = {
    {"a call on one side", "if (i & 1) r = READ(t, i >> 2, i + 3); else r = i; r = r * 7 + READ(t, pick + 2, i + 1);", oneSide},
    {"calls on both sides", "if (i & 1) r = READ(t, i >> 2, i + 3); else r = READ(t, pick, i); r = r * 7 + READ(t, i >> 1, i + 1);", bothSides},
    {"branches in a branch", "if (i & 1) { if (i & 2) r = READ(t, i >> 2, i); else r = READ(t, i >> 3, i); } else r = i; r = r * 7 + READ(t, pick + 2, i + 1);", nested},
    {"two branches", "if (i & 1) r = READ(t, i, i); else r = i; r *= 7; if (i & 2) r += READ(t, pick, i); else r += 5; r = r * 7 + READ(t, i >> 2, i);", threeCalls},
    {"a loop", "r = i; for (uint n = 0; n < 3; n++) if (i >> n & 1) r = r * 3 + READ(t, i + n, i); else r = r * 3 + n; r = r * 7 + READ(t, pick, i);", loop},
    {"two arrays", "if (i & 1) r = READ(t, i >> 1, i); else r = READ(u, i >> 1, i); r = r * 7 + READ(t, pick + 2, i); r = r * 7 + READ(u, pick + 1, i);", twoArrays},
    {"samplers", "if (i & 1) r = LEVEL(s, i >> 2); else r = i; r = r * 7 + LEVEL(s, pick + 2);", samplers},
};
static const char *const kStages[] = {"kernel", "vertex", "fragment"};
#define ARGUMENTS "array<texture2d<uint>, 4> t [[texture(3)]], array<texture2d<uint>, 4> u [[texture(9)]], texture2d<float> levels [[texture(1)]], array<sampler, 4> s [[sampler(2)]]," \
                  " device uint *out [[buffer(0)]], constant uint &pick [[buffer(1)]]"
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\nstruct Out { float4 p [[position]]; float size [[point_size]]; };\n"
    "__attribute__((noinline)) static uint picked(array<texture2d<uint>, 4> t, uint e, uint x) { return t[e %% 4].read(uint2(x %% 8, x / 8 %% 8)).x; }\n"
    "__attribute__((noinline)) static uint sampled(array<sampler, 4> s, texture2d<float> levels, uint e) { return uint(levels.sample(s[e %% 4], float2(0.5), level(0)).x); }\n"
    "#define READ(A, E, X) picked(A, E, X)\n#define LEVEL(A, E) sampled(A, levels, E)\n"
    "kernel void inKernel(uint i [[thread_position_in_grid]], " ARGUMENTS ") { uint r = 0; %s out[i] = r; }\n"
    "vertex Out inVertex(uint i [[vertex_id]], " ARGUMENTS ") { uint r = 0; %s out[i] = r; return {float4(0, 0, 0, 1), 1}; }\n"
    "vertex float4 whole(uint i [[vertex_id]]) { return float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1); }\n"
    "fragment float4 inFragment(float4 p [[position]], " ARGUMENTS ") { const uint i = uint(p.y) * 8 + uint(p.x); uint r = 0; %s out[i] = r; return 1; }\n"
    "fragment float4 white() { return 1; }\n";

static id<MTLTexture> elementTexture(id<MTLDevice> device, Texels value, uint32_t element) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kSide height:kSide mipmapped:NO];
    d.storageMode = MTLStorageModeManaged, d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    uint32_t texels[kWidth];
    for (uint32_t x = 0; x < kWidth; x++) texels[x] = value(element, x);
    [texture replaceRegion:MTLRegionMake2D(0, 0, kSide, kSide) mipmapLevel:0 withBytes:texels bytesPerRow:kSide * sizeof(uint32_t)];
    return texture;
}
static id<MTLTexture> levelTexture(id<MTLDevice> device) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:kSide height:kSide mipmapped:YES];
    d.storageMode = MTLStorageModeManaged, d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    for (uint32_t k = 0; k < kElements; k++) {
        float texels[kWidth];
        for (uint32_t x = 0; x < kWidth; x++) texels[x] = level(k);
        [texture replaceRegion:MTLRegionMake2D(0, 0, kSide >> k, kSide >> k) mipmapLevel:k withBytes:texels bytesPerRow:kSide * sizeof(float)];
    }
    return texture;
}
static id<MTLSamplerState> samplerOfLevel(id<MTLDevice> device, uint32_t k) {
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    d.mipFilter = MTLSamplerMipFilterNearest, d.lodMinClamp = k, d.lodMaxClamp = k;
    return [device newSamplerStateWithDescriptor:d];
}
static id<MTLTexture> target(id<MTLDevice> device) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}
static id pipelineOf(id<MTLLibrary> library, int stage, NSError **error) {
    if (!stage) return [library.device newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:stage == 1 ? @"inVertex" : @"whole"], d.fragmentFunction = [library newFunctionWithName:stage == 1 ? @"white" : @"inFragment"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return [library.device newRenderPipelineStateWithDescriptor:d error:error];
}
static void run(id<MTLCommandQueue> queue, id pipeline, int stage, id<MTLBuffer> out) {
    id<MTLDevice> device = queue.device;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLTexture> levels = levelTexture(device);
    const uint32_t pick = kPick;
#define SET(encoder, Stage) \
    for (uint32_t k = 0; k < kElements; k++) \
        [encoder set##Stage##Texture:elementTexture(device, texel, k) atIndex:3 + k], [encoder set##Stage##Texture:elementTexture(device, other, k) atIndex:9 + k], \
            [encoder set##Stage##SamplerState:samplerOfLevel(device, k) atIndex:2 + k]; \
    [encoder set##Stage##Texture:levels atIndex:1], [encoder set##Stage##Buffer:out offset:0 atIndex:0], [encoder set##Stage##Bytes:&pick length:sizeof pick atIndex:1]
    if (!stage) {
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        SET(e, );
        [e dispatchThreadgroups:MTLSizeMake(kThreads / 32, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [e endEncoding];
    } else {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target(device), pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:pipeline];
        if (stage == 1) { SET(e, Vertex); } else { SET(e, Fragment); }
        [e drawPrimitives:stage == 1 ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:stage == 1 ? kThreads : 3];
        [e endEncoding];
    }
    reproRun(commands);
}
static NSString *faultOf(id<MTLCommandQueue> queue, Way way, int stage) {
    NSError *error = nil;
    NSString *source = [reproUniqueComment() stringByAppendingFormat:kSource, way.body, way.body, way.body];
    id<MTLLibrary> library = [queue.device newLibraryWithSource:source options:nil error:&error];
    if (!library) return error.localizedDescription;
    id pipeline = pipelineOf(library, stage, &error);
    if (!pipeline) return [NSString stringWithFormat:@"doesn't build: %@", error.localizedDescription];
    id<MTLBuffer> out = [queue.device newBufferWithLength:kThreads * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    run(queue, pipeline, stage, out);
    const uint32_t *values = out.contents;
    uint32_t wrong = 0, first = 0;
    for (uint32_t i = kThreads; i-- > 0;)
        if (values[i] != way.expected(i)) wrong++, first = i;
    return wrong ? [NSString stringWithFormat:@"%u of %d wrong, number %u is %u, not %u", wrong, kThreads, first, values[first], way.expected(first)] : nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i147-intel-texture-arrays-by-value";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        const int ways = sizeof kWays / sizeof *kWays, stages = sizeof kStages / sizeof *kStages;
        for (int k = 0; k < ways * stages; k++) {
            NSString *fault = faultOf(queue, kWays[k / stages], k % stages);
            if (fault) [faults addObject:[NSString stringWithFormat:@"%s (%s): %@", kWays[k / stages].name, kStages[k % stages], fault]];
        }
        if (getenv("SHOW")) for (NSString *fault in faults) printf("%s\n", fault.UTF8String);
        if (faults.count) return FAIL(bug, "%s: %lu of %d shaders wrong, %s", device.name.UTF8String, (unsigned long)faults.count, ways * stages, faults[0].UTF8String);
        return PASS(bug, "%s: %d shaders read the right elements of arrays by value", device.name.UTF8String, ways * stages);
    }
}
