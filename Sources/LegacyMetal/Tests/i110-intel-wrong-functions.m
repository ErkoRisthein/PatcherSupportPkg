// i110-intel-wrong-functions: functions of Metal's standard library that compile must give what the CPU does.
// The plugin's signed 64-bit madsat was wrong everywhere, and rhadd of the largest ulong with itself was half of it. In vertex and fragment functions madsat of 8- and 16-bit values didn't saturate, their
// clz, ctz and popcount counted 32 bits, and hadd and rhadd of an int lost the sign; in vertex functions subsat of uints didn't saturate.
// pack_float_to_snorm10a2 and its half version put a negative value's sign over the fields above it (i111).
// Checks: each for one to four lanes in a kernel, a vertex and a fragment function. Argument: GPU name.
#import "functions.h"

typedef __int128 Wide;
static uint64_t limited(Wide v, Wide least, Wide most) { return (uint64_t)(v < least ? least : v > most ? most : v); }
#define MADSAT(name, type, least, most) \
    static uint64_t name(Arguments a) { return limited((Wide)(type)a.x * (Wide)(type)a.y + (Wide)(type)a.z, least, most); }
MADSAT(charMadsat, int8_t, INT8_MIN, INT8_MAX)
MADSAT(ucharMadsat, uint8_t, 0, UINT8_MAX)
MADSAT(shortMadsat, int16_t, INT16_MIN, INT16_MAX)
MADSAT(ushortMadsat, uint16_t, 0, UINT16_MAX)
MADSAT(longMadsat, int64_t, INT64_MIN, INT64_MAX)
#define COUNTS(type, bits) \
    static uint64_t type##Clz(Arguments a) { return (type)a.x ? (uint64_t)__builtin_clz((type)a.x) - (32 - bits) : bits; } \
    static uint64_t type##Ctz(Arguments a) { return (type)a.x ? (uint64_t)__builtin_ctz((type)a.x) : bits; } \
    static uint64_t type##Popcount(Arguments a) { return (uint64_t)__builtin_popcount((type)a.x); }
COUNTS(uint8_t, 8)
COUNTS(uint16_t, 16)
static uint64_t halfSum(Arguments a) { return (uint64_t)(((int64_t)(int32_t)a.x + (int32_t)a.y) >> 1); }
static uint64_t roundedHalfSum(Arguments a) { return (uint64_t)(((int64_t)(int32_t)a.x + (int32_t)a.y + 1) >> 1); }
static uint64_t roundedHalfSumOfUlongs(Arguments a) {  // every other time of the largest ones
    const uint64_t largest = 0 - (a.z & 1);
    return (uint64_t)(((unsigned __int128)(a.x | largest) + (a.y | largest) + 1) >> 1);
}
static uint64_t uintSubsat(Arguments a) { return (uint32_t)a.x > (uint32_t)a.y ? (uint32_t)a.x - (uint32_t)a.y : 0; }

static uint32_t field(double value, int most) { return (uint32_t)lround(fmax(-1, fmin(value, 1)) * most); }
static uint64_t packed(const double colour[4]) {
    return (field(colour[0], 511) & 0x3ff) | (field(colour[1], 511) & 0x3ff) << 10 | (field(colour[2], 511) & 0x3ff) << 20 | field(colour[3], 1) << 30;
}
static uint64_t packedFloats(Arguments a) {  // no value of a byte / 63 lies between two results
    double colour[4];
    for (int k = 0; k < 4; k++) colour[k] = (int8_t)(a.x >> k * 8) / 63.0;
    return packed(colour);
}
static uint64_t packedHalves(Arguments a) {
    double colour[4];
    for (int k = 0; k < 4; k++) colour[k] = ((int)(a.x >> k * 8 & 7) - 4) / 3.0;
    return packed(colour);
}
#define BYTES "float4(int4(int(x) << 24, int(x) << 16, int(x) << 8, int(x)) >> 24)"
#define THIRDS "half4(int4(uint4(x, x >> 8, x >> 16, x >> 24) & 7) - 4)"

static const Function kFunctions[] = {
    {"madsat", "char", "madsat(x, y, z)", charMadsat}, {"madsat", "uchar", "madsat(x, y, z)", ucharMadsat},
    {"madsat", "short", "madsat(x, y, z)", shortMadsat}, {"madsat", "ushort", "madsat(x, y, z)", ushortMadsat},
    {"madsat", "long", "madsat(x, y, z)", longMadsat},
    {"clz", "char", "clz(x)", uint8_tClz}, {"clz", "uchar", "clz(x)", uint8_tClz}, {"clz", "short", "clz(x)", uint16_tClz}, {"clz", "ushort", "clz(x)", uint16_tClz},
    {"ctz", "char", "ctz(x)", uint8_tCtz}, {"ctz", "uchar", "ctz(x)", uint8_tCtz}, {"ctz", "short", "ctz(x)", uint16_tCtz}, {"ctz", "ushort", "ctz(x)", uint16_tCtz},
    {"popcount", "char", "popcount(x)", uint8_tPopcount}, {"popcount", "uchar", "popcount(x)", uint8_tPopcount},
    {"popcount", "short", "popcount(x)", uint16_tPopcount}, {"popcount", "ushort", "popcount(x)", uint16_tPopcount},
    {"hadd", "int", "hadd(x, y)", halfSum}, {"rhadd", "int", "rhadd(x, y)", roundedHalfSum}, {"subsat", "uint", "subsat(x, y)", uintSubsat},
    {"rhadd", "ulong", "rhadd(x | (0 - (z & 1)), y | (0 - (z & 1)))", roundedHalfSumOfUlongs},
    // the last two: not in every macOS's Metal (Sequoia 15.8's doesn't have them)
    {"pack_float_to_snorm10a2", "uint", "pack_float_to_snorm10a2(" BYTES " / 63)", packedFloats, 1},
    {"pack_half_to_snorm10a2", "uint", "pack_half_to_snorm10a2(" THIRDS " / 3)", packedHalves, 1},
};

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "i110-intel-wrong-functions";
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        size_t count = sizeof kFunctions / sizeof *kFunctions;
        NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\nuint packed(float4 v) { return pack_float_to_snorm10a2(v); }\n";
        NSError *error = nil;
        if (![dev newLibraryWithSource:source options:nil error:&error] && [error.localizedDescription containsString:@"undeclared identifier"]) count -= 2;
        return checkFunctions(bug, dev, kFunctions, count);
    }
}
