// i96-intel-integer-alpha-gather: gather(..., component::w) on an integer texture whose format has no alpha must return 1, as reads and
// samples do. Ivy Bridge's gather4 returns the bits of 1.0f (1065353216). Fix: IntelTextureAtomics INTEL_ALPHA_GATHER_FIX.
// Checks: 2D, 2D array, cube and cube array textures, uint, int and short (which the plugins could gather from 2D textures only, i97), in a
// kernel and in a fragment function, against four reads from a 2D texture with the same texels; also a format with alpha, whose alphas are
// 1, 1065353216 and others next to each other and must stay as they are. Argument: GPU name.
#import "repro.h"

static const char *const bug = "i96-intel-integer-alpha-gather";
enum { kSize = 8, kInner = kSize - 1, kFace = 4, kLayer = 1, kOneAsFloat = 0x3f800000 };
typedef struct { const char *name, *declared, *gather; MTLTextureType type; NSUInteger slice; } Kind;
static const Kind kKinds[] = {
    {"2D", "texture2d<T>", "t.gather(s, uv, int2(0), component::w)", MTLTextureType2D, 0},
    {"2D with an offset", "texture2d<T>", "t.gather(s, uv - float2(1, 0) / 8, int2(1, 0), component::w)", MTLTextureType2D, 0},
    {"2D array", "texture2d_array<T>", "t.gather(s, uv, 1, int2(0), component::w)", MTLTextureType2DArray, kLayer},
    {"cube", "texturecube<T>", "t.gather(s, float3(uv.x * 2 - 1, 1 - uv.y * 2, 1), component::w)", MTLTextureTypeCube, kFace},
    {"cube array", "texturecube_array<T>", "t.gather(s, float3(uv.x * 2 - 1, 1 - uv.y * 2, 1), 1, component::w)", MTLTextureTypeCubeArray, 6 + kFace}};
typedef struct { MTLPixelFormat format; const char *name, *type; NSUInteger channels, bytes; } Format;
static const Format kFormats[] = {{MTLPixelFormatR8Uint, "R8Uint", "uint", 1, 1}, {MTLPixelFormatRG16Sint, "RG16Sint", "int", 2, 2}, {MTLPixelFormatR32Uint, "R32Uint", "uint", 1, 4},
                                  {MTLPixelFormatR16Sint, "R16Sint", "short", 1, 2}, {MTLPixelFormatRGBA32Uint, "RGBA32Uint", "uint", 4, 4}, {MTLPixelFormatRGBA16Sint, "RGBA16Sint", "short", 4, 2}};

static NSString *source(Kind kind, Format format) {
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\ntypedef %s T; constexpr sampler s(filter::nearest);\n"
        "static uint wrongAt(%s t, texture2d<T> flat, uint2 at) {  // the lanes of the gather around the corner of four texels that differ from reads\n"
        "    float2 uv = float2(at) / %d; uint2 p = at - uint2(1, 0); T a = flat.read(p).w; p = at; T b = flat.read(p).w; p = at - uint2(0, 1); T c = flat.read(p).w; p = at - 1; T d = flat.read(p).w;\n"
        "    vec<T, 4> got = %s; return uint(got.x != a) | uint(got.y != b) << 1 | uint(got.z != c) << 2 | uint(got.w != d) << 3; }\n"
        "kernel void k(%s t [[texture(0)]], texture2d<T> flat [[texture(1)]], device uint *o [[buffer(0)]], uint2 i [[thread_position_in_grid]]) { o[i.y * %d + i.x] = wrongAt(t, flat, i + 1); }\n"
        "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment float4 f(float4 p [[position]], %s t [[texture(0)]], texture2d<T> flat [[texture(1)]]) { return float4(wrongAt(t, flat, uint2(p.xy) + 1)); }\n",
        reproUniqueComment(), format.type, kind.declared, kSize, kind.gather, kind.declared, kInner, kind.declared];
}
static void fill(id<MTLTexture> texture, Kind kind, Format format) {
    uint8_t texels[kSize * kSize * 16];
    const uint32_t alphas[] = {1, kOneAsFloat, 0, 1, kOneAsFloat, 7, 1, 1, kOneAsFloat, kOneAsFloat, kOneAsFloat};  // 11: another pattern in each row
    for (NSUInteger n = 0; n < kSize * kSize * format.channels; n++) {
        const uint32_t value = n % 4 == 3 ? alphas[n / 4 % 11] : (uint32_t)n + 2;
        memcpy(texels + n * format.bytes, &value, format.bytes);
    }
    const NSUInteger row = kSize * format.channels * format.bytes;
    [texture replaceRegion:MTLRegionMake2D(0, 0, kSize, kSize) mipmapLevel:0 slice:kind.slice withBytes:texels bytesPerRow:row bytesPerImage:row * kSize];
}
static id<MTLTexture> newTexture(id<MTLDevice> dev, Kind kind, Format format) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = kind.type, d.pixelFormat = format.format, d.width = d.height = kSize, d.storageMode = MTLStorageModeManaged;
    d.arrayLength = kind.type == MTLTextureType2DArray || kind.type == MTLTextureTypeCubeArray ? 2 : 1;
    id<MTLTexture> texture = [dev newTextureWithDescriptor:d];
    fill(texture, kind, format);
    return texture;
}
static NSString *fault(id<MTLDevice> dev, Kind kind, Format format) {
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source(kind, format) options:nil error:&error];
    if (!library) return error.localizedDescription;
    id<MTLComputePipelineState> kernel = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:&error];
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [library newFunctionWithName:@"v"], p.fragmentFunction = [library newFunctionWithName:@"f"], p.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
    id<MTLRenderPipelineState> draw = [dev newRenderPipelineStateWithDescriptor:p error:&error];
    if (!kernel || !draw) return error.localizedDescription ?: @"no pipeline";
    id<MTLTexture> texture = newTexture(dev, kind, format), flat = newTexture(dev, kKinds[0], format);
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:kInner height:kInner mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModeManaged;
    id<MTLTexture> target = [dev newTextureWithDescriptor:t];
    id<MTLBuffer> out = [dev newBufferWithLength:kInner * kInner * 4 options:MTLResourceStorageModeShared];
    memset(out.contents, 0xff, out.length);
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> compute = [cb computeCommandEncoder];
    [compute setComputePipelineState:kernel];
    [compute setTexture:texture atIndex:0];
    [compute setTexture:flat atIndex:1];
    [compute setBuffer:out offset:0 atIndex:0];
    [compute dispatchThreadgroups:MTLSizeMake(kInner, kInner, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [compute endEncoding];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(-1, 0, 0, 0);
    id<MTLRenderCommandEncoder> render = [cb renderCommandEncoderWithDescriptor:pass];
    [render setRenderPipelineState:draw];
    [render setFragmentTexture:texture atIndex:0];
    [render setFragmentTexture:flat atIndex:1];
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render endEncoding];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit synchronizeResource:target];
    [blit endEncoding];
    if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
    float pixels[kInner * kInner];
    [target getBytes:pixels bytesPerRow:kInner * 4 fromRegion:MTLRegionMake2D(0, 0, kInner, kInner) mipmapLevel:0];
    int inKernel = 0, inFragment = 0;
    for (int i = 0; i < kInner * kInner; i++) inKernel += ((uint32_t *)out.contents)[i] != 0, inFragment += pixels[i] != 0;
    return inKernel || inFragment ? [NSString stringWithFormat:@"%d of %d gathers wrong in a kernel, %d in a fragment function", inKernel, kInner * kInner, inFragment] : nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    int count = 0, wrong = 0;
    NSString *first = nil;
    for (size_t k = 0; k < sizeof kKinds / sizeof *kKinds; k++) for (size_t f = 0; f < sizeof kFormats / sizeof *kFormats; f++, count++) @autoreleasepool {
        NSString *why = fault(dev, kKinds[k], kFormats[f]);
        if (why && getenv("VERBOSE")) printf("%s %s: %s\n", kFormats[f].name, kKinds[k].name, why.UTF8String);
        if (why && !wrong++) first = [NSString stringWithFormat:@"%s %s: %@", kFormats[f].name, kKinds[k].name, why];
    }
    if (wrong) return FAIL(bug, "%s: %d of %d textures, first %s", dev.name.UTF8String, wrong, count, first.UTF8String);
    return PASS(bug, "%s: alpha gathers from %d integer textures agree with reads", dev.name.UTF8String, count);
}}
