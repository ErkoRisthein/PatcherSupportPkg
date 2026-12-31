// a46-amd-long-array-stores: with a13's rewrite, a private array filled in a loop from a buffer of 64-bit numbers kept GCN 1-3's compiler busy forever
// once an element was read by a signed index from the array's middle: it follows every number it reads along all paths, as it could be an address.
// Fix: AMDTextureAtomics, which accesses such arrays as pairs of words there. Checks: arrays of long and ulong, read like that and written up to
// 8 times at run-time indexes, against the CPU. Argument: GPU name.
#import "repro.h"

enum { kThreads = 256, kMostNumbers = 32, kResults = 2 };
#define WRITE(place) t[((b >> place) + c) % N] = (T)((ulong)(a + place) * 0x100000001ul);
#define TWO(step, place) step(place) step((place + 1u))
#define FOUR(step, place) TWO(step, place) TWO(step, (place + 2u))
#define EIGHT(step, place) FOUR(step, place) FOUR(step, (place + 4u))
#define TEXT(...) #__VA_ARGS__
#define EXPANDED_TEXT(...) TEXT(__VA_ARGS__)
#define BODY(type, count, writes) \
    typedef type T; enum { N = count }; T t[N]; for (uint k = 0; k < N; k++) t[k] = numbers[i + k]; \
    out[i * 2u] = (ulong)(t + N / 2)[(int)(a % N) - (int)N / 2]; ulong r = c; writes \
    for (uint k = 0; k < N; k++) r = r * 1000003ul + (ulong)t[k]; out[i * 2u + 1u] = r;
#define ARRAY_OF(type, count, name, writes) \
    {#type "[" #count "] with " name, #type, EXPANDED_TEXT(BODY(type, count, writes)), ^(ulong *out, const void *from, uint a, uint b, uint c, uint i) { const type *numbers = from; BODY(type, count, writes) }}
#define ARRAYS_OF(type) \
    ARRAY_OF(type, 20, "no writes", ), ARRAY_OF(type, 5, "a write", WRITE(0u)), ARRAY_OF(type, 20, "2 writes", TWO(WRITE, 0u)), ARRAY_OF(type, 20, "4 writes", FOUR(WRITE, 0u)), \
    ARRAY_OF(type, 20, "8 writes", EIGHT(WRITE, 0u)), ARRAY_OF(type, 32, "8 writes", EIGHT(WRITE, 0u))
typedef unsigned long ulong;
typedef struct { const char *name, *type, *body; void (^onCPU)(ulong *, const void *, uint, uint, uint, uint); } Array;

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "a46-amd-long-array-stores";
        id<MTLDevice> dev = reproDevice(argc, argv, "AMD");
        if (!dev) return SKIP(bug, "no such GPU");
        const Array arrays[] = {ARRAYS_OF(ulong), ARRAYS_OF(long)};
        const int count = sizeof arrays / sizeof *arrays;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> numbers = [dev newBufferWithLength:(kThreads + kMostNumbers) * sizeof(ulong) options:0], words = [dev newBufferWithLength:(kThreads + 2) * sizeof(uint) options:0];
        id<MTLBuffer> out = [dev newBufferWithLength:kThreads * kResults * sizeof(ulong) options:0];
        for (uint i = 0; i < kThreads + kMostNumbers; i++) ((ulong *)numbers.contents)[i] = i * 0x9e3779b97f4a7c15ul;
        const uint *w = words.contents;
        for (uint i = 0; i < kThreads + 2; i++) ((uint *)words.contents)[i] = i * 2654435761u;
        for (int n = 0; n < count; n++) {
            NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
                "kernel void k(device ulong *out [[buffer(0)]], const device %s *numbers [[buffer(1)]], const device uint *w [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n"
                "    const uint a = w[i], b = w[i + 1], c = w[i + 2]; %s\n}\n", arrays[n].type, arrays[n].body];
            NSString *why = nil;
            id<MTLComputePipelineState> pipeline = reproComputePipeline(dev, source, nil, &why);
            if (!pipeline) return FAIL(bug, "%s: %s: %s", dev.name.UTF8String, arrays[n].name, why.UTF8String);
            if (!reproDispatch(queue, pipeline, @[out, numbers, words], MTLSizeMake(kThreads / 64, 1, 1), MTLSizeMake(64, 1, 1)))
                return FAIL(bug, "%s: %s: the command buffer failed", dev.name.UTF8String, arrays[n].name);
            ulong want[kThreads * kResults];
            for (uint i = 0; i < kThreads; i++) {
                const ulong *got = (ulong *)out.contents + i * kResults;
                arrays[n].onCPU(want, numbers.contents, w[i], w[i + 1], w[i + 2], i);
                for (int r = 0; r < kResults; r++)
                    if (got[r] != want[i * kResults + r]) return FAIL(bug, "%s: %s: result %d of thread %u is %#lx, want %#lx", dev.name.UTF8String, arrays[n].name, r, i, got[r], want[i * kResults + r]);
            }
        }
        return PASS(bug, "%s: %d private arrays of 64-bit numbers from a buffer", dev.name.UTF8String, count);
    }
}
