// a62-reversed-by-hand.m: functions that reverse the bytes or the bits of a 64-bit number with shifts don't compile on an R9 M370X.
// libAMDIL902's optimizer recognizes the shifts and makes one LLVM function of them, bswap, for which it has no instructions when the number has 64 bits: the
// compiler service crashes. Hashes such as SHA-512 read their input like this. OCLP 3.0.0 alone does it, too.
// Fixed in libAMDIL902/make_parser_fix.py (patch 10; PARSERFIX_SKIP_WIDE_SWAP=1 when it's built leaves it out).
// Each way is built for one to four numbers of 16, 32 and 64 bits, as a kernel, a vertex and a fragment function. SHOW=1 prints all that is wrong.
#import "stages.h"

enum { kLanes = 4 };
typedef struct { const char *name, *type; int bits; BOOL reversesBits; const char *code; } Way;
#define BITS_IN_BYTES(m1, m2, m4) "x = ((x >> 1) & " m1 ") | ((x & " m1 ") << 1); x = ((x >> 2) & " m2 ") | ((x & " m2 ") << 2); x = ((x >> 4) & " m4 ") | ((x & " m4 ") << 4); "
#define SWAP16 "x = T((x >> 8) | (x << 8));"
#define SWAP32 "x = (x >> 24) | ((x >> 8) & 0xff00) | ((x << 8) & 0xff0000) | (x << 24);"
#define SWAP64 "x = (x >> 56) | ((x >> 40) & 0xff00ul) | ((x >> 24) & 0xff0000ul) | ((x >> 8) & 0xff000000ul) | ((x << 8) & 0xff00000000ul) | ((x << 24) & 0xff0000000000ul)" \
    " | ((x << 40) & 0xff000000000000ul) | (x << 56);"
#define HALVES64 "x = ((x >> 8) & 0x00ff00ff00ff00fful) | ((x & 0x00ff00ff00ff00fful) << 8); x = ((x >> 16) & 0x0000ffff0000fffful) | ((x & 0x0000ffff0000fffful) << 16); x = (x >> 32) | (x << 32);"
static const Way kWays[] = {
    {"the bytes of 16 bits", "ushort", 16, NO, SWAP16}, {"the bytes of 32 bits", "uint", 32, NO, SWAP32}, {"the bytes of 64 bits", "ulong", 64, NO, SWAP64},
    {"the bytes of 64 bits, by halves", "ulong", 64, NO, HALVES64},
    {"16 bits", "ushort", 16, YES, BITS_IN_BYTES("0x5555", "0x3333", "0x0f0f") SWAP16},
    {"32 bits", "uint", 32, YES, BITS_IN_BYTES("0x55555555", "0x33333333", "0x0f0f0f0f") SWAP32},
    {"64 bits", "ulong", 64, YES, BITS_IN_BYTES("0x5555555555555555ul", "0x3333333333333333ul", "0x0f0f0f0f0f0f0f0ful") HALVES64},
};
enum { kWayCount = sizeof kWays / sizeof *kWays };
static uint64_t reversed(uint64_t x, int bits, int step) {
    uint64_t result = 0;
    for (int at = 0; at < bits; at += step) result |= (x >> at & ((1ull << step) - 1)) << (bits - step - at);
    return result;
}
static NSString *source(const Way *way, int lanes) {
    NSString *width = lanes > 1 ? @(lanes).stringValue : @"", *values = @"", *stores = @"";
    for (int i = 0; i < lanes; i++) {
        values = [values stringByAppendingFormat:@"%s%s(in[i * 4 + %d])", i ? ", " : "", way->type, i];
        stores = [stores stringByAppendingFormat:@" out[i * 4 + %d] = ulong(x%@);", i, lanes > 1 ? [NSString stringWithFormat:@"[%d]", i] : @""];
    }
    return inEveryStage([NSString stringWithFormat:@"typedef const device ulong *IN;\ntypedef %s%@ T;\nstatic void work(uint i, IN in, device ulong *out) {\n    T x = T(%@);\n    %s\n   %@\n}\n",
        way->type, width, values, way->code, stores]);
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a62-reversed-by-hand";
    id<MTLDevice> dev = reproDevice(argc, argv, "AMD");
    if (!dev) return SKIP(bug, "no such GPU");
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> in = [dev newBufferWithLength:kItems * kLanes * sizeof(uint64_t) options:MTLResourceStorageModeShared];
    uint64_t *numbers = in.contents;
    srandom(62);
    for (int i = 0; i < kItems * kLanes; i++) numbers[i] = (uint64_t)random() << 42 ^ (uint64_t)random() << 21 ^ (uint64_t)random();
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (const Way *way = kWays; way < kWays + kWayCount; way++) for (int lanes = 1; lanes <= kLanes; lanes++) { @autoreleasepool {
        NSError *error = nil;
        id<MTLLibrary> library = [dev newLibraryWithSource:source(way, lanes) options:nil error:&error];
        if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
        for (Stage stage = 0, next; stage < kStages; stage = next) {
            next = stage + 1;
            id<MTLBuffer> out = [dev newBufferWithLength:kItems * kLanes * sizeof(uint64_t) options:MTLResourceStorageModeShared];
            const BOOL ran = runInStage(queue, library, stage, in, out, &error);
            NSString *problem = ran ? nil : error ? @"doesn't compile" : @"the GPU failed";
            const uint64_t *got = out.contents, kept = way->bits == 64 ? ~0ull : (1ull << way->bits) - 1;
            for (int i = 0; ran && !problem && i < kItems * kLanes; i++) {
                const uint64_t x = numbers[i] & kept, want = reversed(x, way->bits, way->reversesBits ? 1 : 8);
                if (i % kLanes < lanes && got[i] != want) problem = [NSString stringWithFormat:@"%#llx gave %#llx instead of %#llx", x, got[i], want];
            }
            if (!ran && error) next = kStages;  // the other stages fail alike, and each crash of the compiler takes seconds
            checks += next - stage;
            if (!problem) continue;
            failures += next - stage;
            NSString *what = [NSString stringWithFormat:@"%s with %d lane(s) in a %s: %@", way->name, lanes, kStageNames[stage], problem];
            if (getenv("SHOW")) printf("%s\n", what.UTF8String);
            if (!first) first = what;
        }
    } }
    if (failures) return FAIL(bug, "%s: %d of %d shaders wrong, first %s", dev.name.UTF8String, failures, checks, first.UTF8String);
    return PASS(bug, "%s: all %d shaders right", dev.name.UTF8String, checks);
}}
