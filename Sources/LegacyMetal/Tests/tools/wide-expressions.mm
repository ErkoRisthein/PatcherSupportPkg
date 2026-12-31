// wide-expressions [GPU name (default: NVIDIA)]: the expressions of wide-expressions.py for 144 sets of values full of zeros and the edges of 32 and 64 bits, on the
// GPU against the CPU. Six go into a kernel, or EACH=n; ONLY=n: that one alone. It found n95's many forms and n96. 5,000 take about ten seconds on a GTX 770.
//   python3 tools/wide-expressions.py 5000 1 > build/expressions.h    (5000 random ones of seed 1; products: a fixed list, best with EACH=1)
//   clang++ -std=c++20 -fobjc-arc -O1 -fwrapv -Wno-everything -I. -Ibuild -framework Foundation -framework Metal -framework CoreGraphics tools/wide-expressions.mm -o build/wide-expressions
#include "repro.h"
#include <atomic>
typedef unsigned int uint; typedef unsigned long long u64; typedef long long i64;
enum { kValues = 12, kItems = kValues * kValues };
static const uint kSmall[kValues] = {0, 1, 2, 3, 0x3fffffff, 0x40000000, 0x7fffffff, 0x80000000, 0xc0000000, 0xffffffff, 7, 0x12345678};
static const u64 kLarge[kValues] = {0, 1, 4, 8, 0xfffffffcull, 0xffffffffull, 0x100000000ull, 0x507d1f800ull, 0x7fffffffffffffffull, 0x8000000000000000ull, 0xfffffffffffffffcull, 0xffffffffffffffffull};
static const char *const kTexts[] = {
#define F(...) #__VA_ARGS__,
#include "expressions.h"
#undef F
};
static u64 (*const kWanted[])(uint, uint, u64, u64) = {
#define F(...) [](uint x, uint w, u64 y, u64 z) -> u64 { return (u64)(__VA_ARGS__); },
#include "expressions.h"
#undef F
};

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP("wide-expressions", "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> small[2], large[2];
        for (int i = 0; i < 2; i++) small[i] = [dev newBufferWithLength:kItems * 4 options:0], large[i] = [dev newBufferWithLength:kItems * 8 options:0];
        uint *x = (uint *)small[0].contents, *w = (uint *)small[1].contents;
        u64 *y = (u64 *)large[0].contents, *z = (u64 *)large[1].contents;
        for (int k = 0; k < kItems; k++) {
            x[k] = kSmall[k % kValues], y[k] = kLarge[k / kValues], w[k] = kSmall[(k * 7 + k / kValues) % kValues];
            z[k] = k % 5 == 0 ? kLarge[(k * 5 + 3) % kValues] : (u64)x[k] << (k / kValues % 2 ? 0 : 32);
        }
        const int total = sizeof kTexts / sizeof *kTexts, only = getenv("ONLY") ? atoi(getenv("ONLY")) : -1, each = only >= 0 ? 1 : getenv("EACH") ? atoi(getenv("EACH")) : 6;
        const int start = MAX(only, 0), end = only >= 0 ? only + 1 : total;
        NSMutableDictionary<NSNumber *, id<MTLComputePipelineState>> *pipelines = [NSMutableDictionary new];
        static std::atomic<int> refused;
        dispatch_apply((end - start + each - 1) / each, dispatch_get_global_queue(0, 0), ^(size_t group) {
            @autoreleasepool {
                const int from = start + (int)group * each;
                NSMutableString *source = [@"#include <metal_stdlib>\nusing namespace metal;\ntypedef ulong u64; typedef long i64;\n"
                    "kernel void k(device ulong *out [[buffer(0)]], device const uint *xs [[buffer(1)]], device const uint *ws [[buffer(2)]], device const ulong *ys [[buffer(3)]],\n"
                    "              device const ulong *zs [[buffer(4)]], uint n [[thread_position_in_grid]]) {\n    uint x = xs[n], w = ws[n]; ulong y = ys[n], z = zs[n];\n" mutableCopy];
                for (int f = from; f < MIN(end, from + each); f++) [source appendFormat:@"    out[n * %d + %d] = ulong(%s);\n", each, f - from, kTexts[f]];
                [source appendString:@"}\n"];
                NSString *why = nil;
                id<MTLComputePipelineState> pipeline = reproComputePipeline(dev, source, nil, &why);
                if (!pipeline) { refused++; printf("NOT COMPILED %d: %.300s\n", from, why.UTF8String); return; }
                @synchronized(pipelines) { pipelines[@(from)] = pipeline; }
            }
        });
        int bad = 0;
        for (NSNumber *key in [pipelines.allKeys sortedArrayUsingSelector:@selector(compare:)]) @autoreleasepool {
            const int from = key.intValue;
            id<MTLBuffer> out = [dev newBufferWithLength:kItems * 8 * each options:0];
            memset(out.contents, 0xa5, out.length);
            if (!reproDispatch(queue, pipelines[key], @[out, small[0], small[1], large[0], large[1]], MTLSizeMake(kItems / 16, 1, 1), MTLSizeMake(16, 1, 1)))
                return FAIL("wide-expressions", "%s: the command buffer with expression %d failed", dev.name.UTF8String, from);
            for (int f = from; f < MIN(end, from + each); f++) {
                int wrong = 0, first = -1;
                u64 got = 0, want = 0;
                for (int n = 0; n < kItems; n++) {
                    const u64 g = ((u64 *)out.contents)[n * each + f - from], v = kWanted[f](x[n], w[n], y[n], z[n]);
                    if (g != v && !wrong++) first = n, got = g, want = v;
                }
                if (!wrong) continue;
                bad++;
                printf("WRONG %d, %d of %d: %s | x %#x, w %#x, y %#llx, z %#llx: %#llx, want %#llx\n", f, wrong, kItems, kTexts[f], x[first], w[first], y[first], z[first], got, want);
            }
        }
        if (bad || refused) return FAIL("wide-expressions", "%s: %d of %d wrong, %d kernels not compiled", dev.name.UTF8String, bad, end - start, refused.load());
        return PASS("wide-expressions", "%s: %d expressions are the CPU's", dev.name.UTF8String, end - start);
    }
}
