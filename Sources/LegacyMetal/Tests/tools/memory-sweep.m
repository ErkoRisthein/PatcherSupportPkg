// memory-sweep [GPU name (default: NVIDIA)]: elements of every type (11 scalars, 1 to 4 lanes, packed too) read and written in device, constant, threadgroup
// and thread memory, through indexes of every integer type (signed ones also negative), whole and one lane, in kernels, against the CPU: 308 kernels.
// ONLY="ushort3 threadgroup": that one; SHOW=1: its source too.
//   clang -fobjc-arc -O1 -Wno-deprecated-declarations -I. -framework Foundation -framework Metal -framework CoreGraphics tools/memory-sweep.m -o build/memory-sweep
#import "stages.h"
enum { kThreads = 16, kReads = 4, kIndexes = 8, kSlots = kThreads * kIndexes, kPrivate = 20 };
typedef struct { const char *name, *bits; int size; } Scalar;
static const Scalar kScalars[] = {{"char", "ulong(long(x))", 1}, {"uchar", "ulong(x)", 1}, {"bool", "ulong(x)", 1}, {"short", "ulong(long(x))", 2}, {"ushort", "ulong(x)", 2}, {"half", "ulong(as_type<ushort>(x))", 2},
    {"int", "ulong(long(x))", 4}, {"uint", "ulong(x)", 4}, {"float", "ulong(as_type<uint>(x))", 4}, {"long", "ulong(x)", 8}, {"ulong", "ulong(x)", 8}};
static const char *const kIndex[kIndexes] = {"uint", "int", "ulong", "long", "ushort", "short", "uchar", "char"};
static const char *const kMemory[] = {"device", "constant", "threadgroup", "thread"};
typedef struct { const Scalar *s; int lanes; bool packed; } Type;
static int stride(Type t) { return t.s->size * (t.lanes == 3 && !t.packed ? 4 : t.lanes); }
static uint64_t load(const uint8_t *p, const Scalar *s) { switch (s->name[0] == 'u' || s->name[0] == 'b' || s->name[0] == 'h' || s->name[0] == 'f' ? s->size : -s->size) { case 1: return *p; case 2: return *(uint16_t *)p; case 4: return *(uint32_t *)p;
    case -1: return (uint64_t)(int64_t)*(int8_t *)p; case -2: return (uint64_t)(int64_t)*(int16_t *)p; case -4: return (uint64_t)(int64_t)*(int32_t *)p; default: return *(uint64_t *)p; } }
static void store(uint8_t *p, const Scalar *s, uint32_t n) { if (s->name[0] == 'b') *p = n & 1; else if (s->name[0] == 'h') *(__fp16 *)p = (__fp16)(n % 2000); else if (s->name[0] == 'f') *(float *)p = n % 100000; else { uint64_t v = (uint64_t)n * 0x100000001ull; memcpy(p, &v, s->size); } }
static uint64_t hash(const uint8_t *p, Type t) { uint64_t r = 0; for (int l = 0; l < t.lanes; l++) r = r * 31 + load(p + l * t.s->size, t.s); return r; }
static NSString *source(Type t, int memory) {
    NSString *one = @(t.s->name), *type = [NSString stringWithFormat:@"%s%@%@", t.packed ? "packed_" : "", one, t.lanes > 1 ? @(t.lanes).stringValue : @""], *plain = [NSString stringWithFormat:@"%@%@", one, t.lanes > 1 ? @(t.lanes).stringValue : @""];
    NSString *make = [one isEqual:@"bool"] ? @"bool(n & 1u)" : [one isEqual:@"half"] ? @"half(n % 2000u)" : [one isEqual:@"float"] ? @"float(n % 100000u)" : [NSString stringWithFormat:@"%@(ulong(n) * 0x100000001ul)", one];
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\ntypedef %@ T; typedef %@ P; typedef %@ S;\nstatic ulong bits(S x) { return %s; }\nstatic S made(uint n) { return %@; }\n", reproUniqueComment(), type, plain, one, t.s->bits, make];
    if (t.lanes == 1) [s appendString:@"static ulong hash(P v) { return bits(v); }\nstatic P value(uint n) { return made(n); }\n"];
    else [s appendFormat:@"static ulong hash(P v) { ulong r = 0; for (uint l = 0; l < %d; l++) r = r * 31ul + bits(v[l]); return r; }\nstatic P value(uint n) { P v; for (uint l = 0; l < %d; l++) v[l] = made(n + l * 1000003u); return v; }\n", t.lanes, t.lanes];
    [s appendFormat:@"kernel void k(uint i [[thread_index_in_threadgroup]], device const uint *in [[buffer(0)]], device ulong *out [[buffer(1)]], device T *a [[buffer(2)]], constant T *c [[buffer(3)]], device T *b [[buffer(4)]], threadgroup T *g [[threadgroup(0)]]) {\n"];
    const char *from = memory == 0 ? "a" : memory == 1 ? "c" : memory == 2 ? "g" : "t"; const int range = memory == 3 ? kPrivate : 100, middle = memory == 3 ? 10 : 50;
    if (memory == 2) [s appendFormat:@"    for (uint q = 0; q < %d; q++) g[i * %d + q] = a[i * %d + q];\n    threadgroup_barrier(mem_flags::mem_threadgroup);\n", kIndexes, kIndexes, kIndexes];
    if (memory == 3) [s appendFormat:@"    T t[%d]; for (uint q = 0; q < %d; q++) t[q] = a[q + i];\n", kPrivate, kPrivate];
    for (int x = 0; x < kIndexes; x++) { const bool sign = x & 1; [s appendFormat:@"    { ulong r = 0; for (uint q = 0; q < %d; q++) { const %s j = %s(int(in[i * %d + q + %d] %% %du) - %d); r = r * 1000003ul + hash(P(%s[%s j])); } out[i * %d + %d] = r; }\n", kReads, kIndex[x], kIndex[x], kReads, x, range, sign ? middle : 0, from, sign ? (middle == 50 ? "50 +" : "10 +") : "", 2 * kIndexes, x];
        if (sign) { NSString *old = [NSString stringWithFormat:@"%s[%s j]", from, middle == 50 ? "50 +" : "10 +"], *new = [NSString stringWithFormat:@"(%s + %d)[j]", from, middle]; [s replaceOccurrencesOfString:old withString:new options:0 range:NSMakeRange(0, s.length)]; } }
    if (memory == 2) [s appendString:@"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"];
    const char *to = memory == 2 ? "g" : memory == 3 ? "t" : "b";
    if (memory != 1) for (int x = 0; x < kIndexes; x++) { NSString *slot = memory == 3 ? [NSString stringWithFormat:@"(in[i] + %du) %% %du", x * 2, kPrivate] : [NSString stringWithFormat:@"(i * %du + %du)", kIndexes, x];
        [s appendFormat:@"    { const %s j = %s(%@); %s[j] = T(value(i * 77u + %du)); %@ }\n", kIndex[x], kIndex[x], slot, to, x * 5, t.lanes == 1 ? @"" : [NSString stringWithFormat:@"%s[j][%s(in[i + 3] %% %du)] = made(i + %du);", to, kIndex[x], t.lanes, x + 9]]; }
    if (memory == 2) [s appendFormat:@"    threadgroup_barrier(mem_flags::mem_threadgroup);\n    for (uint q = 0; q < %d; q++) b[i * %d + q] = g[i * %d + q];\n", kIndexes, kIndexes, kIndexes];
    if (memory == 3) [s appendFormat:@"    ulong r = 0; for (uint q = 0; q < %d; q++) r = r * 1000003ul + hash(P(t[q])); out[i * %d + %d] = r;\n", kPrivate, 2 * kIndexes, kIndexes];
    [s appendString:@"}\n"]; return s;
}
int main(int argc, char **argv) { @autoreleasepool {
    setvbuf(stdout, NULL, _IOLBF, 0);  // what it found so far, also when it is stopped
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA"); if (!dev) return SKIP("memory-sweep", "no such GPU"); id<MTLCommandQueue> queue = [dev newCommandQueue]; int kernels = 0, wrong = 0; const char *only = getenv("ONLY");
    id<MTLBuffer> in = [dev newBufferWithLength:1024 options:0]; uint32_t *n = in.contents; for (uint32_t i = 0; i < 256; i++) n[i] = (i * 2246822519u) >> 9;
    for (size_t k = 0; k < sizeof kScalars / sizeof *kScalars; k++) for (int lanes = 1; lanes <= 4; lanes++) for (int packed = 0; packed < (lanes > 1 ? 2 : 1); packed++) for (int memory = 0; memory < 4; memory++) @autoreleasepool {
        const Type t = {&kScalars[k], lanes, packed}; NSString *name = [NSString stringWithFormat:@"%s%s%s %s", packed ? "packed_" : "", t.s->name, lanes > 1 ? @(lanes).stringValue.UTF8String : "", kMemory[memory]]; if (only && ![name isEqual:@(only)]) continue;
        NSString *text = source(t, memory); if (getenv("SHOW")) puts(text.UTF8String); NSError *e = nil; id<MTLLibrary> l = [dev newLibraryWithSource:text options:nil error:&e]; id<MTLComputePipelineState> p = l ? [dev newComputePipelineStateWithFunction:[l newFunctionWithName:@"k"] error:&e] : nil; kernels++;
        if (!p) { wrong++; printf("%-26s doesn't build: %.200s\n", name.UTF8String, e.localizedDescription.UTF8String); continue; }
        const int step = stride(t); id<MTLBuffer> a = [dev newBufferWithLength:kSlots * step options:0], b = [dev newBufferWithLength:kSlots * step options:0], out = [dev newBufferWithLength:kThreads * 2 * kIndexes * 8 options:0]; uint8_t *A = a.contents;
        for (int q = 0; q < kSlots; q++) for (int lane = 0; lane < lanes; lane++) store(A + q * step + lane * t.s->size, t.s, (uint32_t)(q * 40503 + lane * 977 + 1));
        id<MTLCommandBuffer> commands = [queue commandBuffer]; id<MTLComputeCommandEncoder> c = [commands computeCommandEncoder]; [c setComputePipelineState:p]; [c setBuffer:in offset:0 atIndex:0]; [c setBuffer:out offset:0 atIndex:1]; [c setBuffer:a offset:0 atIndex:2]; [c setBuffer:a offset:0 atIndex:3]; [c setBuffer:b offset:0 atIndex:4];
        [c setThreadgroupMemoryLength:(kSlots * step + 15) & ~15 atIndex:0]; [c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(kThreads, 1, 1)]; [c endEncoding]; if (!reproRun(commands)) { wrong++; printf("%-26s the GPU failed\n", name.UTF8String); continue; }
        const uint64_t *got = out.contents; NSMutableString *what = [NSMutableString new]; const int range = memory == 3 ? kPrivate : 100;
        for (int x = 0; x < kIndexes; x++) { int bad = 0; for (int i = 0; i < kThreads; i++) { uint64_t r = 0; for (int q = 0; q < kReads; q++) r = r * 1000003 + hash(A + ((memory == 3 ? i : 0) + n[i * kReads + q + x] % (uint32_t)range) * step, t); bad += got[i * 2 * kIndexes + x] != r; } if (bad) [what appendFormat:@" read by %s (%d)", kIndex[x], bad]; }
        for (int x = 0; x < kIndexes && memory != 1; x++) { if (memory == 3) break; int bad = 0; for (int i = 0; i < kThreads; i++) { uint8_t want[32] = {0}; for (int lane = 0; lane < lanes; lane++) store(want + lane * t.s->size, t.s, (uint32_t)(i * 77 + x * 5 + lane * 1000003)); if (lanes > 1) store(want + n[i + 3] % (uint32_t)lanes * t.s->size, t.s, (uint32_t)(i + x + 9)); bad += hash((uint8_t *)b.contents + (i * kIndexes + x) * step, t) != hash(want, t); } if (bad) [what appendFormat:@" written by %s (%d)", kIndex[x], bad]; }
        if (memory == 3) { int bad = 0; for (int i = 0; i < kThreads; i++) { uint8_t mine[kPrivate * 32]; for (int q = 0; q < kPrivate; q++) memcpy(mine + q * step, A + (i + q) * step, step); for (int x = 0; x < kIndexes; x++) { uint8_t *to = mine + (n[i] + (uint32_t)x * 2) % kPrivate * step; for (int lane = 0; lane < lanes; lane++) store(to + lane * t.s->size, t.s, (uint32_t)(i * 77 + x * 5 + lane * 1000003)); if (lanes > 1) store(to + n[i + 3] % (uint32_t)lanes * t.s->size, t.s, (uint32_t)(i + x + 9)); }
            uint64_t r = 0; for (int q = 0; q < kPrivate; q++) r = r * 1000003 + hash(mine + q * step, t); bad += got[i * 2 * kIndexes + kIndexes] != r; } if (bad) [what appendFormat:@" the array after the writes (%d)", bad]; }
        if (what.length) { wrong++; printf("%-26s%s\n", name.UTF8String, what.UTF8String); } }
    printf("%d of %d kernels wrong\n", wrong, kernels); return wrong != 0; } }
