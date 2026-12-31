// a44-amd-negative-index: from a pointer that is chosen between two buffers, or walks through one, AMD's compiler added the index as an unsigned 32-bit
// number: with a negative one it read 0 from 4 GB further on, and writes were lost. OCLP's own files do the same, except in small loops, which they unroll.
// Fix: libAMDIL902, patch 9 (tools/verify.sh without it: PARSERFIX_SKIP_NEGATIVE_INDEX=1).
// Checks: every thread's value against the CPU's for loads, stores and atomics of several sizes at negative and positive indices. Argument: GPU name.
#import "repro.h"

static const char *const bug = "a44-amd-negative-index";
enum { kThreads = 128, kInts = 1024 };
// a[k] = 1000 + k, b[k] = k; x = 0 to 63, i = x - 8; the first 64 threads take b + 256, the others a + 512
static const struct { const char *name, *body; } kKinds[] = {
    {"an int index", "got = q[i]; want = start + i;"},
    {"a long index", "long l = b[300] - 300 + i; got = q[l]; want = start + i;"},
    {"an unsigned index", "got = q[uint(x)]; want = start + x;"},
    {"a constant", "got = q[-1]; want = start - 1;"},
    {"a difference", "got = q[(b[2] - 2) - x]; want = start - x;"},
    {"p[-1] in a loop", "for (device int *p = q; p < q + 4; p++) got += p[-1]; want = start * 4 + 2;"},
    {"*--p in a loop", "device int *p = q; for (int k = 0; k < x; k++) got = *--p; want = x ? start - x : 0;"},
    {"a negative step", "device int *p = q; int step = -b[2]; for (int k = 0; k < x; k++) { p += step; got = *p; } want = x ? start - x * 2 : 0;"},
    {"a struct", "struct T { int e[2]; }; got = ((device T *)q)[i].e[1]; want = start + 2 * i + 1;"},
    {"a short", "got = ((device short *)q)[2 * i]; want = start + i;"},
    {"a byte", "got = ((device uchar *)q)[4 * i]; want = (start + i) & 255;"},
    {"four ints", "got = int4(((device packed_int4 *)q)[i]).y; want = start + 4 * i + 1;"},
    {"a constant buffer", "constant int *c = second ? (constant int *)ca + 512 : cb + 256; got = c[i]; want = start + i;"},
    {"a store", "device int *z = second ? w + 72 : u + 8; z[i] = 7 + i; got = (second ? w + 64 : u)[x]; want = 7 + i;"},
    {"stores of bytes", "device uchar *z = (device uchar *)(second ? w + 72 : u + 8); z[4 * i] = x; got = (second ? w + 64 : u)[x] & 255; want = x;"},
    {"an atomic", "device atomic_int *z = (device atomic_int *)(second ? w + 72 : u + 8); atomic_store_explicit(z + i, 9 - i, memory_order_relaxed);\n"
                  "    got = atomic_fetch_add_explicit(z + i, 1, memory_order_relaxed) + (second ? w + 64 : u)[x]; want = 2 * (9 - i) + 1;"},
};
enum { kKindCount = sizeof kKinds / sizeof *kKinds };

static NSString *source(const char *body) {
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void k(uint n [[thread_position_in_grid]], device int *out [[buffer(0)]], device int *a [[buffer(1)]], device int *b [[buffer(2)]],\n"
        "              device int *u [[buffer(3)]], device int *w [[buffer(4)]], constant int *ca [[buffer(5)]], constant int *cb [[buffer(6)]]) {\n"
        "    int x = n & 63, i = x - 8, got = 0, want = 0;\n    bool second = n & 64;\n    device int *q = second ? a + 512 : b + 256;\n    int start = second ? 1512 : 256;\n"
        "    %s\n    out[2 * n] = got;\n    out[2 * n + 1] = want;\n}\n", body];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "AMD");
        if (!dev) return SKIP(bug, "no such GPU");
        if ([dev.name containsString:@"HD Graphics 4000"] && !getenv("A44_ANY_GPU")) return SKIP(bug, "without the Intel adapter this can hang %s (A44_ANY_GPU=1 runs it)", dev.name.UTF8String);
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> a = [dev newBufferWithLength:kInts * 4 options:0], b = [dev newBufferWithLength:kInts * 4 options:0];
        id<MTLBuffer> u = [dev newBufferWithLength:kInts * 4 options:0], w = [dev newBufferWithLength:kInts * 4 options:0], out = [dev newBufferWithLength:kThreads * 8 options:0];
        for (int k = 0; k < kInts; k++) ((int *)a.contents)[k] = 1000 + k, ((int *)b.contents)[k] = k;
        NSMutableString *bad = [NSMutableString new];
        int wrongKinds = 0;
        for (int kind = 0; kind < kKindCount; kind++) {
            NSString *why = nil;
            id<MTLComputePipelineState> pipeline = reproComputePipeline(dev, source(kKinds[kind].body), nil, &why);
            if (!pipeline) return FAIL(bug, "%s: %s: %s", name, kKinds[kind].name, why.UTF8String);
            memset(u.contents, 0, u.length), memset(w.contents, 0, w.length), memset(out.contents, 0xee, out.length);
            for (int n = 0; n < kThreads; n++) ((int *)out.contents)[2 * n] = 0;  // no value equals the wanted one if nothing runs
            if (!reproDispatch(queue, pipeline, @[out, a, b, u, w, a, b], MTLSizeMake(kThreads / 64, 1, 1), MTLSizeMake(64, 1, 1)))
                return FAIL(bug, "%s: %s: the command buffer failed", name, kKinds[kind].name);
            const int *r = out.contents;
            int wrong = 0, first = -1;
            for (int n = 0; n < kThreads; n++) if (r[2 * n] != r[2 * n + 1] && !wrong++) first = n;
            if (wrong) wrongKinds++, [bad appendFormat:@"%@%s: %d of %d threads, thread %d got %d, want %d", bad.length ? @"; " : @"", kKinds[kind].name, wrong, kThreads, first, r[2 * first], r[2 * first + 1]];
        }
        if (wrongKinds) return FAIL(bug, "%s: %d of %d kinds wrong: %s", name, wrongKinds, kKindCount, bad.UTF8String);
        return PASS(bug, "%s: %d kinds of loads, stores and atomics are right at negative indices from a computed pointer", name, kKindCount);
    }
}
