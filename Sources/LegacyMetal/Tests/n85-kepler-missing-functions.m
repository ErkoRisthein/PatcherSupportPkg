// n85-kepler-missing-functions: the plugin's library lacks 213 functions of Metal's standard library: median3 of half and float, min3
// and max3 of their vectors, all of the 64-bit integer functions for vectors and half of them for scalars. Such a shader failed with
// "Unhandled constant" or ended the compiler service. Fix: GeForceAIRCompat NVAIR_INTRINSICS. Checks: each, for 1 to 4 lanes, vs the CPU.
// Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kCount = 256, kLanes = 4, kForms = 4 };  // a form: the first 1, 2, 3 or 4 lanes as one vector
typedef struct { uint64_t a, b, c; uint32_t offset, count; bool isSigned; } Input;
typedef struct { const char *name, *call; uint64_t (*want)(const Input *in); } Function;  // S: the swizzle of a form

static bool less(uint64_t x, uint64_t y, bool isSigned) { return isSigned ? (int64_t)x < (int64_t)y : x < y; }
static uint64_t low(uint64_t x, uint64_t y, bool s) { return less(x, y, s) ? x : y; }
static uint64_t high(uint64_t x, uint64_t y, bool s) { return less(x, y, s) ? y : x; }
static __int128 exact(uint64_t x, bool s) { return s ? (__int128)(int64_t)x : (__int128)x; }
static uint64_t saturated(__int128 v, bool s) {
    __int128 most = s ? (__int128)INT64_MAX : (__int128)UINT64_MAX, least = s ? (__int128)INT64_MIN : 0;
    return (uint64_t)(v > most ? most : v < least ? least : v);
}
static uint64_t wantMin(const Input *n) { return low(n->a, n->b, n->isSigned); }
static uint64_t wantMax(const Input *n) { return high(n->a, n->b, n->isSigned); }
static uint64_t wantMin3(const Input *n) { return low(wantMin(n), n->c, n->isSigned); }
static uint64_t wantMax3(const Input *n) { return high(wantMax(n), n->c, n->isSigned); }
static uint64_t wantMedian3(const Input *n) { return n->a + n->b + n->c - wantMin3(n) - wantMax3(n); }
static uint64_t wantClamp(const Input *n) { return low(high(n->a, wantMin(&(Input){n->b, n->c, 0, 0, 0, n->isSigned}), n->isSigned), high(n->b, n->c, n->isSigned), n->isSigned); }
static uint64_t wantAbs(const Input *n) { return less(n->a, 0, n->isSigned) ? 0 - n->a : n->a; }
static uint64_t wantAbsDiff(const Input *n) { return wantMax(n) - wantMin(n); }
static uint64_t wantAddSat(const Input *n) { return saturated(exact(n->a, n->isSigned) + exact(n->b, n->isSigned), n->isSigned); }
static uint64_t wantSubSat(const Input *n) { return saturated(exact(n->a, n->isSigned) - exact(n->b, n->isSigned), n->isSigned); }
static uint64_t wantMadSat(const Input *n) {
    if (n->isSigned) return saturated(exact(n->a, true) * exact(n->b, true) + exact(n->c, true), true);
    unsigned __int128 v = (unsigned __int128)n->a * n->b + n->c;
    return v >> 64 ? UINT64_MAX : (uint64_t)v;
}
static uint64_t wantHadd(const Input *n) { return (uint64_t)((exact(n->a, n->isSigned) + exact(n->b, n->isSigned)) >> 1); }
static uint64_t wantRhadd(const Input *n) { return (uint64_t)((exact(n->a, n->isSigned) + exact(n->b, n->isSigned) + 1) >> 1); }
static uint64_t wantMulHi(const Input *n) { return n->isSigned ? (uint64_t)((exact(n->a, true) * exact(n->b, true)) >> 64) : (uint64_t)(((unsigned __int128)n->a * n->b) >> 64); }
static uint64_t wantMadHi(const Input *n) { return wantMulHi(n) + n->c; }
static uint64_t wantRotate(const Input *n) { unsigned by = n->b & 63; return by ? n->a << by | n->a >> (64 - by) : n->a; }
static uint64_t wantPopcount(const Input *n) { return (uint64_t)__builtin_popcountll(n->a); }
static uint64_t wantClz(const Input *n) { return n->a ? (uint64_t)__builtin_clzll(n->a) : 64; }
static uint64_t wantCtz(const Input *n) { return n->a ? (uint64_t)__builtin_ctzll(n->a) : 64; }
static uint64_t wantReverse(const Input *n) { uint64_t r = 0; for (int k = 0; k < 64; k++) r |= (n->a >> k & 1) << (63 - k); return r; }
static uint64_t wantExtract(const Input *n) {
    if (!n->count) return 0;
    uint64_t top = n->a << (64 - n->count - n->offset);
    return n->isSigned ? (uint64_t)((int64_t)top >> (64 - n->count)) : top >> (64 - n->count);
}
static uint64_t wantInsert(const Input *n) {
    if (!n->count) return n->a;
    uint64_t mask = ~0ull >> (64 - n->count) << n->offset;
    return (n->a & ~mask) | (n->b << n->offset & mask);
}
static const Function kIntegers[] = {
    {"min", "min(a S, b S)", wantMin}, {"max", "max(a S, b S)", wantMax}, {"min3", "min3(a S, b S, c S)", wantMin3},
    {"max3", "max3(a S, b S, c S)", wantMax3}, {"median3", "median3(a S, b S, c S)", wantMedian3},
    {"clamp", "clamp(a S, min(b, c) S, max(b, c) S)", wantClamp}, {"abs", "abs(a S)", wantAbs}, {"absdiff", "absdiff(a S, b S)", wantAbsDiff},
    {"addsat", "addsat(a S, b S)", wantAddSat}, {"subsat", "subsat(a S, b S)", wantSubSat}, {"madsat", "madsat(a S, b S, c S)", wantMadSat},
    {"hadd", "hadd(a S, b S)", wantHadd}, {"rhadd", "rhadd(a S, b S)", wantRhadd}, {"mulhi", "mulhi(a S, b S)", wantMulHi},
    {"madhi", "madhi(a S, b S, c S)", wantMadHi}, {"rotate", "rotate(a S, b S)", wantRotate}, {"popcount", "popcount(a S)", wantPopcount},
    {"clz", "clz(a S)", wantClz}, {"ctz", "ctz(a S)", wantCtz}, {"reverse_bits", "reverse_bits(a S)", wantReverse},
    {"extract_bits", "extract_bits(a S, bits.x, bits.y)", wantExtract}, {"insert_bits", "insert_bits(a S, b S, bits.x, bits.y)", wantInsert},
};
static const char *const kFloats[] = {"min3", "max3", "median3"};  // the smallest, the largest and the middle one
static const struct { const char *name, *space; int bytes; } kFloatTypes[] = {{"float", "", 4}, {"float", "precise::", 4}, {"half", "", 2}};

static float floatValue(const void *data, int index, int bytes) {
    if (bytes == 4) return ((const float *)data)[index];
    uint16_t h = ((const uint16_t *)data)[index];
    int exponent = h >> 10 & 31, fraction = h & 0x3ff;
    float v = exponent == 31 ? (fraction ? NAN : INFINITY) : exponent ? ldexpf((float)(fraction | 0x400), exponent - 25) : ldexpf((float)fraction, -24);
    return h & 0x8000 ? -v : v;
}
static uint64_t randomBits(void) { return (uint64_t)random() << 33 ^ (uint64_t)random() << 11 ^ (uint64_t)random(); }
static uint64_t randomInteger(void) {  // half of them at an edge
    static const uint64_t edges[] = {0, 1, 2, ~0ull, ~1ull, 1ull << 63, (1ull << 63) + 1, ~0ull >> 1, 1ull << 32, 0xffffffffull, 0x80000000ull, 0xffffffff00000000ull, 63, 64};
    uint64_t v = randomBits();
    return random() & 1 ? edges[v % (sizeof edges / sizeof *edges)] : v >> (random() & 1 ? random() % 64 : 0);
}
static NSString *source(const char *type, const char *call) {  // the 4 forms of one call
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\ntypedef %s T; typedef vec<T, 2> T2; typedef vec<T, 3> T3; typedef vec<T, 4> T4;\n"
        "#define CALL(S) %s\n"
        "kernel void k(device const T4 *in [[buffer(0)]], device const uint2 *ranges [[buffer(1)]], device T4 *out [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n"
        "    T4 a = in[i * 3], b = in[i * 3 + 1], c = in[i * 3 + 2]; uint2 bits = ranges[i];\n"
        "    out[i * 4] = T4(T(CALL(.x)), 0, 0, 0); out[i * 4 + 1] = T4(T2(CALL(.xy)), 0, 0);\n"
        "    out[i * 4 + 2] = T4(T3(CALL(.xyz)), 0); out[i * 4 + 3] = T4(CALL(.xyzw));\n}\n", reproUniqueComment(), type, call];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n85-kepler-missing-functions";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> in = [dev newBufferWithLength:kCount * kLanes * 3 * 8 options:0], ranges = [dev newBufferWithLength:kCount * 8 options:0];
    id<MTLBuffer> out = [dev newBufferWithLength:kCount * kLanes * kForms * 8 options:0];
    enum { kIntegerCases = sizeof kIntegers / sizeof *kIntegers * 2, kFloatKinds = sizeof kFloats / sizeof *kFloats, kFloatCases = kFloatKinds * sizeof kFloatTypes / sizeof *kFloatTypes };
    int checked = 0;
    srandom(85);
    for (int n = 0; n < kIntegerCases + kFloatCases; n++) @autoreleasepool {
        const bool isInteger = n < kIntegerCases, isSigned = n & 1;
        const int kind = (n - kIntegerCases) % kFloatKinds, floatType = isInteger ? 0 : (n - kIntegerCases) / kFloatKinds;
        const int bytes = isInteger ? 8 : kFloatTypes[floatType].bytes;
        const char *type = isInteger ? (isSigned ? "long" : "ulong") : kFloatTypes[floatType].name;
        const char *function = isInteger ? kIntegers[n / 2].name : kFloats[kind];
        for (int i = 0; i < kCount * kLanes * 3; i++) {
            if (isInteger) ((uint64_t *)in.contents)[i] = randomInteger();
            else if (bytes == 4) ((float *)in.contents)[i] = i % 11 == 0 ? (i & 1 ? INFINITY : -INFINITY) : ldexpf((float)random() / (1u << 30) - 1, (int)(random() % 60) - 30);
            else ((uint16_t *)in.contents)[i] = (uint16_t)((unsigned long)random() % 0x7c01 | (random() & 1 ? 0x8000 : 0));  // no NaN
        }
        for (int i = 0; i < kCount; i++) {
            uint32_t *range = (uint32_t *)ranges.contents + i * 2;
            range[1] = i % 8 == 0 ? 0 : i % 8 == 1 ? 64 : (uint32_t)random() % 65, range[0] = (uint32_t)random() % (65 - range[1]);
        }
        memset(out.contents, 0xcd, out.length);
        NSString *call = isInteger ? @(kIntegers[n / 2].call) : [NSString stringWithFormat:@"%s%s(a S, b S, c S)", kFloatTypes[floatType].space, function];
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:source(type, call.UTF8String) options:nil error:&err];
        id<MTLComputePipelineState> ps = lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err] : nil;
        // the first failure ends the test: after a crash of the compiler service every new shader can wait 30 seconds
        if (!ps) return FAIL(bug, "%s: %s of %s: %s", name, function, type, err.localizedDescription.UTF8String);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setComputePipelineState:ps];
        [e setBuffer:in offset:0 atIndex:0];
        [e setBuffer:ranges offset:0 atIndex:1];
        [e setBuffer:out offset:0 atIndex:2];
        [e dispatchThreadgroups:MTLSizeMake(kCount / 32, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [e endEncoding];
        if (!reproRun(cb)) return FAIL(bug, "%s: %s of %s: the command buffer failed", name, function, type);
        for (int i = 0; i < kCount; i++) for (int form = 0; form < kForms; form++) for (int lane = 0; lane <= form; lane++) {
            const int at = (i * kForms + form) * kLanes + lane, from[3] = {i * 12 + lane, i * 12 + 4 + lane, i * 12 + 8 + lane};
            checked++;
            if (isInteger) {
                const uint64_t *v = in.contents, got = ((const uint64_t *)out.contents)[at];
                const uint32_t *range = (const uint32_t *)ranges.contents + i * 2;
                Input input = {v[from[0]], v[from[1]], v[from[2]], range[0], range[1], isSigned};
                uint64_t want = kIntegers[n / 2].want(&input);
                if (got != want) return FAIL(bug, "%s: %s of %s%d (0x%llx, 0x%llx, 0x%llx, bits %u + %u) gives 0x%llx, want 0x%llx", name, function, type, form + 1, input.a, input.b, input.c, range[0], range[1], got, want);
            } else {
                float a = floatValue(in.contents, from[0], bytes), b = floatValue(in.contents, from[1], bytes), c = floatValue(in.contents, from[2], bytes);
                float least = fminf(a, fminf(b, c)), most = fmaxf(a, fmaxf(b, c)), middle = fmaxf(fminf(a, b), fminf(fmaxf(a, b), c));
                float got = floatValue(out.contents, at, bytes), want = kind == 0 ? least : kind == 1 ? most : middle;
                if (!(got == want)) return FAIL(bug, "%s: %s%s of %s%d (%g, %g, %g) gives %g, want %g", name, kFloatTypes[floatType].space, function, type, form + 1, a, b, c, got, want);
            }
        }
    }
    return PASS(bug, "%s: %d results of %d functions, for single values and vectors, match the CPU", name, checked, (int)(kIntegerCases + kFloatCases));
}}
