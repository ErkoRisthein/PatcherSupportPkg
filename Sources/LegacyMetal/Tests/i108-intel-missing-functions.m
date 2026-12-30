// i108-intel-missing-functions: functions of Metal's standard library that the compiler plugin lacks must compile and give what the CPU does.
// reverse_bits, extract_bits and insert_bits of 64-bit values, and rotate in vertex and fragment functions, ended the compiler service; addsat and
// subsat of 8- and 16-bit values didn't saturate in vertex and fragment functions, or didn't compile.
// Checks: each for one to four lanes in a kernel, a vertex and a fragment function, with fields of 0 to 64 bits. Argument: GPU name.
#import "functions.h"

static uint64_t low(uint64_t v, uint32_t bits) { return bits > 63 ? v : v & ((1ull << bits) - 1); }
static uint64_t reversed(Arguments a) {
    uint64_t r = 0;
    for (int i = 0; i < 64; i++) r |= (a.x >> i & 1) << (63 - i);
    return r;
}
static uint64_t extracted(Arguments a) { return a.bits ? low(a.x >> a.offset, a.bits) : 0; }
static uint64_t extractedSigned(Arguments a) {
    uint64_t field = extracted(a);
    return a.bits && field >> (a.bits - 1) & 1 ? field | ~low(~0ull, a.bits) : field;
}
static uint64_t inserted(Arguments a) {
    if (!a.bits) return a.x;
    uint64_t mask = low(~0ull, a.bits) << a.offset;
    return (a.x & ~mask) | (a.y << a.offset & mask);
}
static uint64_t rotated(Arguments a) { return a.y & 63 ? a.x << (a.y & 63) | a.x >> (64 - (a.y & 63)) : a.x; }
static uint64_t saturated(int64_t v, int64_t least, int64_t most) { return (uint64_t)MAX(least, MIN(v, most)); }
#define SATURATED(name, type, operator, least, most) \
    static uint64_t name(Arguments a) { return saturated((int64_t)(type)a.x operator (int64_t)(type)a.y, least, most); }
SATURATED(ucharSum, uint8_t, +, 0, UINT8_MAX)
SATURATED(ushortSum, uint16_t, +, 0, UINT16_MAX)
SATURATED(charSum, int8_t, +, INT8_MIN, INT8_MAX)
SATURATED(shortSum, int16_t, +, INT16_MIN, INT16_MAX)
SATURATED(ucharDifference, uint8_t, -, 0, UINT8_MAX)
SATURATED(ushortDifference, uint16_t, -, 0, UINT16_MAX)
SATURATED(charDifference, int8_t, -, INT8_MIN, INT8_MAX)
SATURATED(shortDifference, int16_t, -, INT16_MIN, INT16_MAX)

static const Function kFunctions[] = {
    {"addsat", "uchar", "addsat(x, y)", ucharSum}, {"addsat", "ushort", "addsat(x, y)", ushortSum},
    {"addsat", "char", "addsat(x, y)", charSum}, {"addsat", "short", "addsat(x, y)", shortSum},
    {"subsat", "uchar", "subsat(x, y)", ucharDifference}, {"subsat", "ushort", "subsat(x, y)", ushortDifference},
    {"subsat", "char", "subsat(x, y)", charDifference}, {"subsat", "short", "subsat(x, y)", shortDifference},
    {"reverse_bits", "ulong", "reverse_bits(x)", reversed}, {"reverse_bits", "long", "reverse_bits(x)", reversed},
    {"extract_bits", "ulong", "extract_bits(x, t.offset, t.bits)", extracted}, {"extract_bits", "long", "extract_bits(x, t.offset, t.bits)", extractedSigned},
    {"insert_bits", "ulong", "insert_bits(x, y, t.offset, t.bits)", inserted}, {"insert_bits", "long", "insert_bits(x, y, t.offset, t.bits)", inserted},
    {"rotate", "ulong", "rotate(x, y)", rotated}, {"rotate", "long", "rotate(x, y)", rotated},
};

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "i108-intel-missing-functions";
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        return dev ? checkFunctions(bug, dev, kFunctions, sizeof kFunctions / sizeof *kFunctions) : SKIP(bug, "no such GPU");
    }
}
