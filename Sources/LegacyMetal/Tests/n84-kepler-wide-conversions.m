// n84-kepler-wide-conversions: the plugin's library has no conversions between 64-bit integers and other integers or bools for
// vectors, and none between 64-bit integers and half: such a shader failed with "Unhandled constant" or ended the compiler
// service. Fix: GeForceAIRCompat NVAIR_INTRINSICS. Checks: long and ulong to and from 8 types, 1 to 4 lanes, vs the CPU.
// Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kCount = 64, kLanes = 4, kForms = 4 };  // a form: the first 1, 2, 3 or 4 lanes converted as one vector
typedef struct { const char *name, *stored; int bytes; bool isSigned; } Type;
static const Type kTypes[] = {{"bool", "uchar", 1, false}, {"uchar", "uchar", 1, false}, {"char", "char", 1, true}, {"ushort", "ushort", 2, false},
                              {"short", "short", 2, true}, {"uint", "uint", 4, false}, {"int", "int", 4, true}, {"half", "half", 2, true}};

static uint64_t value(const void *data, int index, const Type *t) {  // sign-extended for a signed integer type
    uint64_t v = 0;
    memcpy(&v, (const char *)data + index * t->bytes, (size_t)t->bytes);
    int unused = 64 - 8 * t->bytes;
    return t->isSigned ? (uint64_t)((int64_t)(v << unused) >> unused) : v;
}
static uint16_t halfOf(uint64_t v, bool isSigned) {  // the nearest half, to even
    uint16_t sign = isSigned && (int64_t)v < 0 ? 0x8000 : 0;
    if (sign) v = 0 - v;
    if (v >= 65520) return sign | 0x7c00;
    if (!v) return sign;
    int top = 63 - __builtin_clzll(v);
    uint32_t bits = top <= 10 ? (uint32_t)v << (10 - top) : (uint32_t)v >> (top - 10);
    if (top > 10) {
        uint32_t rest = (uint32_t)v & ((1u << (top - 10)) - 1), middle = 1u << (top - 11);
        bits += rest > middle || (rest == middle && (bits & 1));  // a carry goes on into the exponent
    }
    return sign | (uint16_t)(((uint32_t)(top + 14) << 10) + bits);
}
static uint64_t ofHalf(uint16_t h) {  // toward zero
    int shift = (h >> 10 & 31) - 25;
    uint64_t bits = (h & 0x3ff) | 0x400, v = shift >= 0 ? bits << shift : shift > -11 ? bits >> -shift : 0;
    return h & 0x8000 ? 0 - v : v;
}

static NSString *source(const Type *t, const char *wide) {
    bool isBool = !strcmp(t->name, "bool");
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n"
        "typedef %s W; typedef vec<W, 2> W2; typedef vec<W, 3> W3; typedef vec<W, 4> W4;\n"
        "typedef %s N; typedef vec<N, 2> N2; typedef vec<N, 3> N3; typedef vec<N, 4> N4;\n"
        "typedef %s S; typedef vec<S, 2> S2; typedef vec<S, 3> S3; typedef vec<S, 4> S4;\n"
        "kernel void k(device const W4 *wide [[buffer(0)]], device const S4 *narrow [[buffer(1)]], device S4 *toNarrow [[buffer(2)]],\n"
        "              device W4 *toWide [[buffer(3)]], uint i [[thread_position_in_grid]]) {\n"
        "    W4 w = wide[i]; N4 n = N4(narrow[i]%s);\n"
        "    toNarrow[i * 4] = S4(S(N(w.x)), 0, 0, 0); toNarrow[i * 4 + 1] = S4(S2(N2(w.xy)), 0, 0);\n"
        "    toNarrow[i * 4 + 2] = S4(S3(N3(w.xyz)), 0); toNarrow[i * 4 + 3] = S4(N4(w));\n"
        "    toWide[i * 4] = W4(W(n.x), 0, 0, 0); toWide[i * 4 + 1] = W4(W2(n.xy), 0, 0);\n"
        "    toWide[i * 4 + 2] = W4(W3(n.xyz), 0); toWide[i * 4 + 3] = W4(n);\n}\n",
        reproUniqueComment(), wide, t->name, t->stored, isBool ? " & 1" : ""];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n84-kepler-wide-conversions";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    const NSUInteger size = kCount * kLanes * sizeof(uint64_t);
    id<MTLBuffer> buffers[4] = {[dev newBufferWithLength:size options:0], [dev newBufferWithLength:size options:0],
                                [dev newBufferWithLength:size * kForms options:0], [dev newBufferWithLength:size * kForms options:0]};
    int checked = 0;
    for (int n = 0; n < (int)(sizeof kTypes / sizeof *kTypes) * 2; n++) @autoreleasepool {
        const Type *t = &kTypes[n / 2];
        const bool isSigned = n & 1, isBool = !strcmp(t->name, "bool"), isHalf = !strcmp(t->name, "half");
        const char *wideName = isSigned ? "long" : "ulong";
        srandom((unsigned)n + 1);
        for (int i = 0; i < kCount * kLanes; i++) {
            uint64_t v = (uint64_t)random() << 33 ^ (uint64_t)random() << 11 ^ (uint64_t)random();
            uint64_t w = i % 5 == 0 ? (uint64_t)(i - 20) : i % 5 == 1 ? 0 : isHalf ? v >> (i % 24 + 40) : v;  // half: most of them within its range
            if (isHalf && isSigned && i & 1) w = 0 - w;
            ((uint64_t *)buffers[0].contents)[i] = w;
            uint16_t h = (uint16_t)(v % 0x7c00) | (uint16_t)(isSigned && i & 1 ? 0x8000 : 0);  // finite, and not negative for ulong
            memcpy((char *)buffers[1].contents + i * t->bytes, isHalf ? (const void *)&h : &v, (size_t)t->bytes);
        }
        for (int k = 2; k < 4; k++) memset(buffers[k].contents, 0xcd, buffers[k].length);
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:source(t, wideName) options:nil error:&err];
        id<MTLComputePipelineState> ps = lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err] : nil;
        // the first failure ends the test: after a crash of the compiler service every new shader can wait 30 seconds
        if (!ps) return FAIL(bug, "%s: %s and %s: %s", name, wideName, t->name, err.localizedDescription.UTF8String);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setComputePipelineState:ps];
        for (NSUInteger k = 0; k < 4; k++) [e setBuffer:buffers[k] offset:0 atIndex:k];
        [e dispatchThreadgroups:MTLSizeMake(kCount / 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
        [e endEncoding];
        if (!reproRun(cb)) return FAIL(bug, "%s: %s and %s: the command buffer failed", name, wideName, t->name);
        for (int i = 0; i < kCount; i++) for (int form = 0; form < kForms; form++) for (int lane = 0; lane <= form; lane++) {
            int from = i * kLanes + lane, to = (i * kForms + form) * kLanes + lane;
            uint64_t w = ((const uint64_t *)buffers[0].contents)[from], small = value(buffers[1].contents, from, t), narrow = 0, gotNarrow = 0;
            narrow = isBool ? w != 0 : isHalf ? halfOf(w, isSigned) : w;
            uint64_t wide = isBool ? small & 1 : isHalf ? ofHalf((uint16_t)small) : small, gotWide = ((const uint64_t *)buffers[3].contents)[to];
            memcpy(&gotNarrow, (const char *)buffers[2].contents + to * t->bytes, (size_t)t->bytes);
            if (t->bytes < 8) narrow &= (1ull << 8 * t->bytes) - 1;
            checked += 2;
            if (gotNarrow != narrow) return FAIL(bug, "%s: %s%d to %s: 0x%llx became 0x%llx, want 0x%llx", name, wideName, form + 1, t->name, w, gotNarrow, narrow);
            if (gotWide != wide) return FAIL(bug, "%s: %s%d to %s: 0x%llx became 0x%llx, want 0x%llx", name, t->name, form + 1, wideName, small, gotWide, wide);
        }
    }
    return PASS(bug, "%s: %d values converted between 64-bit integers and 8 other types, alone and in vectors, match the CPU", name, checked);
}}
