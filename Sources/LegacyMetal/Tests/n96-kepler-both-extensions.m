// n96-kepler-both-extensions: where a function extended the same 32-bit value to 64 bits both as unsigned and as signed, NVIDIA's compiler could take the
// signed one's high half for both, so 2 * ulong(x) >= y - int(x) compared a negative number. Fix: GeForceAIRCompat NVAIR_BOTH_EXTENSIONS_FIX.
// Checks: four such functions, each in a kernel and in a fragment function, against the CPU's values. Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kValues = 8, kItems = kValues * kValues, kFunctions = 4 };
static const uint32_t kX[kValues] = {0, 1, 7, 0x3fffffff, 0x7fffffff, 0x80000000, 0xc0000000, 0xffffffff};
static const uint64_t kY[kValues] = {0, 4, 0xfffffffc, 0x100000000, 0x507d1f800, 0x7fffffffffffffff, 0x8000000000000000, 0xffffffffffffffff};
#define FUNCTIONS(F) F((ulong(x) + x) >= (y - int(x)) ? x : y) F((ulong(x) + x) < (y - int(x)) ? y : x) \
    F(long(y == (ulong(x) + x) ? y : x) >= int(x) ? int(x) : y) F((ulong(x) + x) >= (y + 9 - int(x)) ? x : y)
#define TEXT(...) @#__VA_ARGS__,
static NSString *const kTexts[kFunctions] = {FUNCTIONS(TEXT)};
#define ulong(v) ((uint64_t)(v))
#define long(v) ((int64_t)(v))
#define int(v) ((int32_t)(v))
#define VALUE(...) (uint64_t)(__VA_ARGS__),

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n96-kepler-both-extensions";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> xs = [dev newBufferWithBytes:kX length:sizeof kX options:0], ys = [dev newBufferWithBytes:kY length:sizeof kY options:0];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kValues height:kValues mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [dev newTextureWithDescriptor:td];
        unsigned wrong = 0;
        NSString *first = nil;
        for (unsigned f = 0; f < kFunctions; f++) {
            NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
                "void one(device ulong *out, constant uint *xs, constant ulong *ys, uint n) { uint x = xs[n %% 8]; ulong y = ys[n / 8]; out[n] = %@; }\n"
                "kernel void k(device ulong *out [[buffer(0)]], constant uint *xs [[buffer(1)]], constant ulong *ys [[buffer(2)]], uint n [[thread_position_in_grid]]) { one(out, xs, ys, n); }\n"
                "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"
                "fragment void f(device ulong *out [[buffer(0)]], constant uint *xs [[buffer(1)]], constant ulong *ys [[buffer(2)]], float4 at [[position]]) { one(out, xs, ys, uint(at.y) * 8 + uint(at.x)); }\n",
                kTexts[f]];
            NSError *err = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:source options:nil error:&err];
            if (!lib) return FAIL(bug, "%s: %s", name, err.localizedDescription.UTF8String);
            for (int stage = 0; stage < 2; stage++) {
                id<MTLBuffer> out = [dev newBufferWithLength:kItems * 8 options:0];
                memset(out.contents, 0xa5, out.length);
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                if (stage == 0) {
                    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                    [ce setComputePipelineState:[dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err]];
                    [ce setBuffer:out offset:0 atIndex:0];
                    [ce setBuffer:xs offset:0 atIndex:1];
                    [ce setBuffer:ys offset:0 atIndex:2];
                    [ce dispatchThreadgroups:MTLSizeMake(kItems / 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
                    [ce endEncoding];
                } else {
                    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
                    pd.vertexFunction = [lib newFunctionWithName:@"whole"];
                    pd.fragmentFunction = [lib newFunctionWithName:@"f"];
                    pd.colorAttachments[0].pixelFormat = td.pixelFormat;
                    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = target;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                    [re setRenderPipelineState:[dev newRenderPipelineStateWithDescriptor:pd error:&err]];
                    [re setFragmentBuffer:out offset:0 atIndex:0];
                    [re setFragmentBuffer:xs offset:0 atIndex:1];
                    [re setFragmentBuffer:ys offset:0 atIndex:2];
                    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [re endEncoding];
                }
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.error) return FAIL(bug, "%s: %s", name, cb.error.localizedDescription.UTF8String);
                for (int n = 0; n < kItems; n++) {
                    const uint32_t x = kX[n % kValues];
                    const uint64_t y = kY[n / kValues], want[kFunctions] = {FUNCTIONS(VALUE)}, got = ((uint64_t *)out.contents)[n];
                    if (got != want[f] && !wrong++) first = [NSString stringWithFormat:@"%@ in a %s, x %#x, y %#llx: %#llx, want %#llx", kTexts[f], stage ? "fragment function" : "kernel", x, y, got, want[f]];
                }
            }
        }
        if (wrong) return FAIL(bug, "%s: %u of %d values wrong, first %s", name, wrong, 2 * kFunctions * kItems, first.UTF8String);
        return PASS(bug, "%s: %d values from numbers extended both ways", name, 2 * kFunctions * kItems);
    }
}
