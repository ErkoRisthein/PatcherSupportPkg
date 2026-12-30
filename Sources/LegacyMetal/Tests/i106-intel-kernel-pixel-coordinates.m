// i106-intel-kernel-pixel-coordinates: a kernel that samples with coord::pixel, a linear filter and clamp_to_zero (or a border
// colour) must blend towards the border over the last half texel on every side of the texture. The compiler plugin samples at -1
// wherever a coordinate is negative, which cut the blend off on the left, top and front. Fix: IntelTextureAtomics
// INTEL_PIXEL_COORDINATE_FIX.
// Checks: 1D, 2D, 2D array and 3D textures full of ones, linear and nearest, with a sampler argument and a constexpr sampler, vs
// the CPU. Argument: GPU name.
#import "repro.h"
#include <math.h>

static const char *const bug = "i106-intel-kernel-pixel-coordinates";
enum { kSize = 4, kLayers = 2, kThreads = 1024 };
typedef struct { const char *name, *type, *coordinates; MTLTextureType textureType; int axes; } Kind;
static const Kind kKinds[] = {
    {"1D", "texture1d<float>", "at.x", MTLTextureType1D, 1},
    {"2D", "texture2d<float>", "at.xy", MTLTextureType2D, 2},
    {"2D array", "texture2d_array<float>", "at.xy, 1", MTLTextureType2DArray, 2},
    {"3D", "texture3d<float>", "at.xyz", MTLTextureType3D, 3},
};
enum { kKindCount = sizeof kKinds / sizeof *kKinds };

// How much of what a sample at u blends along one axis lies in the texture
static float insideNearest(float u) { return u >= 0 && u < kSize; }
static float insideLinear(float u) { return fmaxf(0, fminf(1, fminf(u, kSize - u) + 0.5f)); }

static id<MTLTexture> makeOnes(id<MTLDevice> dev, const Kind *kind) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = kind->textureType;
    td.pixelFormat = MTLPixelFormatR32Float;
    td.width = kSize;
    td.height = kind->axes > 1 ? kSize : 1;
    td.depth = kind->axes > 2 ? kSize : 1;
    td.arrayLength = kind->textureType == MTLTextureType2DArray ? kLayers : 1;
    id<MTLTexture> texture = [dev newTextureWithDescriptor:td];
    float ones[kSize * kSize];
    for (int i = 0; i < kSize * kSize; i++) ones[i] = 1;
    const MTLRegion plane = MTLRegionMake3D(0, 0, 0, td.width, td.height, 1);
    for (NSUInteger slice = 0; slice < td.arrayLength; slice++)
        for (NSUInteger z = 0; z < td.depth; z++) {
            MTLRegion region = plane;
            region.origin.z = z;
            [texture replaceRegion:region mipmapLevel:0 slice:slice withBytes:ones
                       bytesPerRow:kind->axes > 1 ? kSize * 4 : 0 bytesPerImage:kind->axes > 2 ? kSize * kSize * 4 : 0];
        }
    return texture;
}
static id<MTLComputePipelineState> makePipeline(id<MTLDevice> dev, const Kind *kind, bool linear, bool argument, NSError **err) {
    NSString *source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n"
        "constexpr sampler fixed(coord::pixel, address::clamp_to_zero, filter::%s);\n"
        "kernel void k(uint i [[thread_position_in_grid]], %s t [[texture(0)]], sampler given [[sampler(0)]], constant float4 *points [[buffer(0)]], "
        "device float *out [[buffer(1)]]) { float4 at = points[i]; out[i] = t.sample(%s, %s).x; }\n",
        reproUniqueComment(), linear ? "linear" : "nearest", kind->type, argument ? "given" : "fixed", kind->coordinates];
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:err];
    return library ? [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:err] : nil;
}
static id<MTLSamplerState> makeSampler(id<MTLDevice> dev, bool linear) {
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.normalizedCoordinates = NO;
    sd.minFilter = sd.magFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    sd.sAddressMode = sd.tAddressMode = sd.rAddressMode = MTLSamplerAddressModeClampToZero;
    return [dev newSamplerStateWithDescriptor:sd];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> points = [dev newBufferWithLength:kThreads * 16 options:0], out = [dev newBufferWithLength:kThreads * 4 options:0];
        float (*at)[4] = points.contents;
        srandom(106);
        for (int i = 0; i < kThreads; i++)  // from -1.5 to kSize + 1.5, never halfway between two texels
            for (int k = 0; k < 4; k++) at[i][k] = (float)(random() % (16 * (kSize + 3))) / 16 - 1.5f + 1 / 32.f;
        int failed = 0, checks = 0;
        NSString *first = nil;
        for (const Kind *kind = kKinds; kind < kKinds + kKindCount; kind++) {
            id<MTLTexture> ones = makeOnes(dev, kind);
            for (int linear = 0; linear < 2; linear++) for (int argument = 0; argument < 2; argument++) {
                NSError *err = nil;
                id<MTLComputePipelineState> pipeline = makePipeline(dev, kind, linear, argument, &err);
                if (!pipeline) return FAIL(bug, "%s: %s: %s", name, kind->name, err.localizedDescription.UTF8String);
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
                [encoder setComputePipelineState:pipeline];
                [encoder setTexture:ones atIndex:0];
                [encoder setSamplerState:makeSampler(dev, linear) atIndex:0];
                [encoder setBuffer:points offset:0 atIndex:0];
                [encoder setBuffer:out offset:0 atIndex:1];
                [encoder dispatchThreadgroups:MTLSizeMake(kThreads / 32, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
                [encoder endEncoding];
                if (!reproRun(cb)) return FAIL(bug, "%s: %s: the command buffer failed", name, kind->name);
                const float *got = out.contents;
                int wrong = 0, worst = 0;
                float want = 0;
                for (int i = 0; i < kThreads; i++) {
                    float inside = 1;
                    for (int k = 0; k < kind->axes; k++) inside *= linear ? insideLinear(at[i][k]) : insideNearest(at[i][k]);
                    if (!(fabsf(got[i] - inside) < 1 / 64.f) && !wrong++) worst = i, want = inside;
                }
                checks++;
                if (wrong && !failed++)
                    first = [NSString stringWithFormat:@"%s, %s, %s: %d of %d samples, at (%g, %g, %g) %g, want %g", kind->name, linear ? "linear" : "nearest",
                             argument ? "sampler argument" : "constexpr sampler", wrong, kThreads, at[worst][0], at[worst][1], at[worst][2], got[worst], want];
            }
        }
        if (failed) return FAIL(bug, "%s: %d of %d kernels wrong at the edges, first %s", name, failed, checks, first.UTF8String);
        return PASS(bug, "%s: %d kernels blend towards the border on every side", name, checks);
    }
}
