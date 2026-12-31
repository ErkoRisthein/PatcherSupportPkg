// n95-kepler-shifted-borrow: NVIDIA's compiler got 64-bit C - (x << n) and C + x * -(1 << n) wrong for a constant C whenever the shifted value's low
// half was 0: the high half came out 1 too large. In an address that's 4 GB off, an MMU fault: a loop that walks back through a buffer by a step
// it has read became such a sum, and lost the GPU. Comparing x * -(1 << n) with a constant went wrong the same way. Fix: GeForceAIRCompat NVAIR_SHIFTED_BORROW_FIX.
// Checks: 22 such sums and comparisons, scalars and vectors, against the CPU's, and that loop, in a kernel and in a fragment function. Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kValues = 8, kSums = 22, kSteps = 32, kItems = 64, kWords = kItems * (kSums + 1) };
static const uint32_t kX[kValues] = {0, 1, 2, 3, 0x40000000, 0x80000000, 0xc0000000, 0xffffffff};
// x: a uint; z: a ulong, x or x << 32; both languages compile the same text
#define SUMS(S) S(x * -4 + -4) S(x * -4 + 4) S(-4 - (x << 3)) S(z * -4 + -4) S(-4 - (z << 2)) S(z * -16 + -16) S((3 - x) << 2) S((3 - z) * 8) \
    S(0x7ffffffffull - (z << 1)) S(0xffffffffull - (x << 1)) S((-4 - (z << 2)) >> 32) S((x * -4 + -4) * two) S(-4 - ((x + z) << 2)) S(-4 - ((z & 3) << 31)) \
    S((x & 3) * 0xfffffffcull - 24) S(-4 - x * 0x500000004ull) S(z * 0x7ffffffffffffffeull + 255) \
    S(z * -2 < -5ull ? 7 : 9) S(z * -2 > 4 ? 7 : 9) S(x * -4 >= 0x100000000ull ? 7 : 9)
#define TEXT(e) "    v[k++] = " #e ";\n"
#define VALUE(e) v[k++] = e;
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "void all(uint n, device ulong *out, constant uint *xs, device int *b, uint two) {\n"
    "    ulong v[23]; int k = 0;\n    ulong x = xs[n % 8], z = n / 8 % 2 ? x << 32 : x;\n"
    SUMS(TEXT)
    "    ulong2 pair = ulong2(-4, 12) - (ulong2(x, z) << 2);\n    v[k++] = pair.x;\n    v[k++] = pair.y;\n"
    "    int got = 0, step = -b[2];\n    device int *p = b + 64;\n    for (uint i = 0; i < n % 32; i++) { p += step; got = *p; }\n    v[k++] = got;\n"
    "    for (int i = 0; i < 23; i++) out[n * 23 + i] = v[i];\n}\n"
    "kernel void k(device ulong *out [[buffer(0)]], constant uint *xs [[buffer(1)]], device int *b [[buffer(2)]], constant uint &two [[buffer(3)]], uint n [[thread_position_in_grid]]) { all(n, out, xs, b, two); }\n"
    "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"
    "fragment void f(device ulong *out [[buffer(0)]], constant uint *xs [[buffer(1)]], device int *b [[buffer(2)]], constant uint &two [[buffer(3)]], float4 at [[position]]) { all(uint(at.y) * 8 + uint(at.x), out, xs, b, two); }\n";

static void wanted(int n, uint64_t v[kSums + 1]) {
    const uint64_t x = kX[n % kValues], z = n / kValues % 2 ? x << 32 : x, two = 2;
    int k = 0;
    SUMS(VALUE)
    v[k++] = -4 - (x << 2);
    v[k++] = 12 - (z << 2);
    v[k++] = n % kSteps ? 64 - 2 * (n % kSteps) : 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n95-kepler-shifted-borrow";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:nil error:&err];
        if (!lib) return FAIL(bug, "%s: %s", name, err.localizedDescription.UTF8String);
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> xs = [dev newBufferWithBytes:kX length:sizeof kX options:0], b = [dev newBufferWithLength:128 * 4 options:0];
        for (int i = 0; i < 128; i++) ((int *)b.contents)[i] = i;
        const uint32_t two = 2;
        int wrong = 0;
        NSString *first = nil;
        for (int stage = 0; stage < 2; stage++) {
            id<MTLBuffer> out = [dev newBufferWithLength:kWords * 8 options:0];
            memset(out.contents, 0xa5, out.length);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            if (stage == 0) {
                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce setComputePipelineState:[dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err]];
                [ce setBuffer:out offset:0 atIndex:0];
                [ce setBuffer:xs offset:0 atIndex:1];
                [ce setBuffer:b offset:0 atIndex:2];
                [ce setBytes:&two length:4 atIndex:3];
                [ce dispatchThreadgroups:MTLSizeMake(kItems / 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
                [ce endEncoding];
            } else {
                MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
                pd.vertexFunction = [lib newFunctionWithName:@"whole"];
                pd.fragmentFunction = [lib newFunctionWithName:@"f"];
                pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:kItems / 8 mipmapped:NO];
                td.usage = MTLTextureUsageRenderTarget;
                td.storageMode = MTLStorageModePrivate;
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                [re setRenderPipelineState:[dev newRenderPipelineStateWithDescriptor:pd error:&err]];
                [re setFragmentBuffer:out offset:0 atIndex:0];
                [re setFragmentBuffer:xs offset:0 atIndex:1];
                [re setFragmentBuffer:b offset:0 atIndex:2];
                [re setFragmentBytes:&two length:4 atIndex:3];
                [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [re endEncoding];
            }
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.error) return FAIL(bug, "%s: %s", name, cb.error.localizedDescription.UTF8String);
            for (int n = 0; n < kItems; n++) {
                uint64_t want[kSums + 1];
                wanted(n, want);
                for (int i = 0; i <= kSums; i++) {
                    const uint64_t got = ((uint64_t *)out.contents)[n * (kSums + 1) + i];
                    if (got != want[i] && !wrong++) first = [NSString stringWithFormat:@"%s, item %d, %s %d: %#llx, want %#llx", stage ? "fragment" : "kernel", n, i < kSums ? "sum" : "loop", i, got, want[i]];
                }
            }
        }
        if (wrong) return FAIL(bug, "%s: %d of %d values wrong, first %s", name, wrong, 2 * kWords, first.UTF8String);
        return PASS(bug, "%s: %d sums and loops with 64-bit constants less shifted values", name, 2 * kWords);
    }
}
