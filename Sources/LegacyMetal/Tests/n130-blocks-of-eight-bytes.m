// n130-blocks-of-eight-bytes: a struct of eight single bytes, such as uchar v[8] or two packed_uchar4, is copied as one 64-bit number, at places that can be any.
// Kepler's compiler plugin splits such a read and such a write wrongly. If one came from constant memory, a table of the program for instance, only its first byte
// was written; the others were whatever a register held. And a function that took one into a variable, changed a byte of it at a computed place and used it then
// crashed the compiler ("Compiler encountered an internal error"). Fix: GeForceAIRCompat, NVAIR_UNALIGNED_WORDS.
// Checks structs of 4, 8 and 16 bytes from seven places, each used in four ways: every byte that is written, and those in between, which have to keep what they held.
// Arguments: GPU name (default: NVIDIA); SHOW=1 lists all that is wrong; BUILD=1 only builds.
#import "repro.h"
static const char *const bug = "n130-blocks-of-eight-bytes";
static const struct { const char *name, *members; int size, align; } kStructs[] = {
    {"uchar[8]", "uchar v[8];", 8, 1}, {"two packed_uchar4", "packed_uchar4 a, b;", 8, 1}, {"a uchar and seven more", "uchar a; uchar b[3]; packed_char4 c;", 8, 1},
    {"two structs of four", "struct { uchar v[4]; } a, b;", 8, 1}, {"ushort[4]", "ushort v[4];", 8, 2}, {"packed_half4", "packed_half4 v;", 8, 2}, {"uint[2]", "uint v[2];", 8, 4},
    {"uchar[4]", "uchar v[4];", 4, 1}, {"uchar[16]", "uchar v[16];", 16, 1}};
static const struct { const char *name, *text; } kPlaces[] = {
    {"device memory", "from[i]"}, {"constant memory", "fixed[i]"}, {"a fixed place in constant memory", "fixed[3]"}, {"a struct in constant memory", "p.x"},
    {"an array in such a struct", "p.list[i & 3]"}, {"a table of the program", "*(constant S *)&table[(i & 3) * sizeof(S)]"}, {"threadgroup memory", "m[i]"}};
static const struct { const char *name, *text; } kUses[] = {
    {"copied", "((device S *)out)[i] = %@;"},
    {"copied to odd places", "*(device S *)(out + i * (sizeof(S) + 4) + 1) = %@;"},
    {"changed in a variable", "S s = %@; if (i & (two - 1)) ((thread uchar *)&s)[i %% sizeof(S)] = 9; ((device S *)out)[i] = s;"},
    {"by way of threadgroup memory", "t[i] = %@; threadgroup_barrier(mem_flags::mem_threadgroup); ((device S *)out)[i] = t[i];"}};
enum { Structs = sizeof kStructs / sizeof *kStructs, Places = sizeof kPlaces / sizeof *kPlaces, Uses = sizeof kUses / sizeof *kUses, Threads = 16, Lead = 5, Table = 64, Kept = 238 };

static uint8_t held(int k) { return 1 + k * 37 % 120; }  // in both buffers that are read
static uint8_t inTable(int k) { return 3 + k * 3; }

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *const name = dev.name.UTF8String;
    NSMutableString *text = [NSMutableString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nconstant uchar table[%d] __attribute__((aligned(16))) = {", reproUniqueComment(), Table];
    for (int k = 0; k < Table; k++) [text appendFormat:@"%d, ", inTable(k)];
    [text appendString:@"};\n"];
    for (int s = 0; s < Structs; s++) {
        [text appendFormat:@"namespace n%d { struct S { %s }; struct P { uchar lead[%d]; S x; S list[4]; };\n", s, kStructs[s].members, Lead];
        for (int p = 0; p < Places; p++) for (int u = 0; u < Uses; u++)
            [text appendFormat:@"kernel void k%d_%d_%d(uint i [[thread_position_in_grid]], device uchar *out [[buffer(0)]], const device S *from [[buffer(1)]], constant S *fixed [[buffer(2)]], "
                "constant P &p [[buffer(3)]], constant uint &two [[buffer(4)]], threadgroup S *m [[threadgroup(0)]], threadgroup S *t [[threadgroup(1)]]) { %s%@ }\n", s, p, u,
                p == 6 ? "m[i] = from[i]; threadgroup_barrier(mem_flags::mem_threadgroup); " : "", [NSString stringWithFormat:@(kUses[u].text), @(kPlaces[p].text)]];
        [text appendString:@"}\n"];
    }
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:text options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> from = [dev newBufferWithLength:Threads * 16 options:0], out = [dev newBufferWithLength:Threads * 20 + 1 options:0];
    for (int k = 0; k < Threads * 16; k++) ((uint8_t *)from.contents)[k] = held(k);
    int cases = 0, wrong = 0;
    NSMutableString *first = [NSMutableString string];
    for (int s = 0; s < Structs; s++) for (int p = 0; p < Places; p++) for (int u = 0; u < Uses; u++) {
        NSString *const what = [NSString stringWithFormat:@"%s from %s, %s", kStructs[s].name, kPlaces[p].name, kUses[u].name];
        id<MTLFunction> function = [library newFunctionWithName:[NSString stringWithFormat:@"n%d::k%d_%d_%d", s, s, p, u]];
        id<MTLComputePipelineState> pipeline = function ? [dev newComputePipelineStateWithFunction:function error:&error] : nil;
        if (!pipeline) return FAIL(bug, "%s: %s: %s (%d of %d before it wrong%s%s)", name, what.UTF8String, error.localizedDescription.UTF8String, wrong, cases, wrong ? ": " : "", first.UTF8String);
        cases++;
        if (getenv("BUILD")) continue;
        const int size = kStructs[s].size, align = kStructs[s].align, lead = (Lead + align - 1) / align * align, step = u == 1 ? size + 4 : size, start = u == 1;
        if (start % align) { cases--; continue; }  // an odd place is none for half-words
        memset(out.contents, Kept, out.length);
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        [e setBuffer:out offset:0 atIndex:0]; [e setBuffer:from offset:0 atIndex:1]; [e setBuffer:from offset:0 atIndex:2]; [e setBuffer:from offset:0 atIndex:3]; [e setBytes:&(uint32_t){2} length:4 atIndex:4];
        [e setThreadgroupMemoryLength:Threads * size atIndex:0]; [e setThreadgroupMemoryLength:Threads * size atIndex:1];
        [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(Threads, 1, 1)];
        [e endEncoding];
        if (!reproRun(commands)) return FAIL(bug, "%s: %s: GPU error", name, what.UTF8String);
        for (int k = 0; k < (int)out.length; k++) {
            const int i = (k - start) / step, byte = (k - start) % step;
            const bool inside = k >= start && i < Threads && byte < size;
            const int want = !inside ? Kept : u == 2 && (i & 1) && byte == i % size ? 9 : p == 5 ? inTable((i & 3) * size + byte) : held(byte + (p == 2 ? 3 * size : p == 3 ? lead : p == 4 ? lead + (1 + (i & 3)) * size : i * size));
            const int got = ((uint8_t *)out.contents)[k];
            if (got == want) continue;
            if (getenv("SHOW")) printf("%s: byte %d of thread %d is %d instead of %d\n", what.UTF8String, byte, i, got, want);
            if (!wrong++) [first appendFormat:@"%@: byte %d of thread %d is %d instead of %d", what, byte, i, got, want];
            break;
        }
    }
    if (wrong) return FAIL(bug, "%s: %d of %d uses of small structs are wrong: %s", name, wrong, cases, first.UTF8String);
    return getenv("BUILD") ? SKIP(bug, "%s: %d functions built; nothing run (BUILD)", name, cases) : PASS(bug, "%s: %d uses of small structs write every byte right, and no other", name, cases);
} }
