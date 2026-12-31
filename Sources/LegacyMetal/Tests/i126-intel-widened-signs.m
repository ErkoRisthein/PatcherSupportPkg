// i126-intel-widened-signs: on Haswell, an int made 64 bits wide in a vertex or fragment function lost its sign, so the high half of the long was 0, and
// the high half of a product with a small constant was 0 in every kind of function where the constant came out of an unrolled loop. Fix:
// IntelTextureAtomics, INTEL_WIDE_SIGN_FIX and INTEL_SMALL_PRODUCT_FIX. Checks: signs and products of ints, shorts and chars made 64 bits wide, in every
// stage, against the CPU. Argument: GPU name.
#import "sametext.h"

static const char *const bug = "i126-intel-widened-signs";
static const SameText kFunctions[] = {
    SAME_TEXT("the high half of an int", const long x = (int)a; return (ulong)x >> 32;)
    SAME_TEXT("the high half of an int times 4099", const long x = (int)a; return (uint)((ulong)x >> 32) * 4099u;)
    SAME_TEXT("the high half of a short", const long x = (short)a; return (ulong)x >> 32;)
    SAME_TEXT("the high half of a char", const long x = (char)a; return (ulong)x >> 32;)
    SAME_TEXT("an int", return (ulong)(long)(int)a;)
    SAME_TEXT("an int plus an int", return (ulong)((long)(int)a + (long)(int)b);)
    SAME_TEXT("an int times 5", return (ulong)((long)(int)a * 5);)
    SAME_TEXT("an int times -3", return (ulong)((long)(int)a * -3);)
    SAME_TEXT("an int times an int", return (ulong)((long)(int)a * (long)(int)c);)
    SAME_TEXT("the high half of an int times an int", return (ulong)((long)(int)a * (long)(int)b) >> 32;)
    SAME_TEXT("an int shifted down", return (ulong)((long)(int)a >> (b % 40u));)
    SAME_TEXT("an int compared", return (long)(int)a < (long)(int)b ? 1ul : (long)(int)a < -5 ? 2ul : 3ul;)
    SAME_TEXT("a short times a char", return (ulong)((long)(short)a * (long)(char)b);)
    SAME_TEXT("the sign of an int times 65535", return (uint)((int)a >> 31) * 65535u;)
    SAME_TEXT("uints times a loop's counter", ulong r = c; for (uint k = 0; k < 6u; k++) r = r * 31ul + ((ulong)b * (k + 1u) << k); return r;)
    SAME_TEXT("ulongs times a loop's counter", ulong x = ((ulong)a << 32) | b; ulong r = c; for (ulong k = 0; k < 6ul; k++) r = (r ^ (r >> 9)) + x * (k + 1ul); return r;)
    SAME_TEXT("shorts times a loop's counter", ulong r = c; for (int k = -3; k < 3; k++) r = r * 7ul + (ulong)((long)(short)a * (long)k); return r;)
    SAME_TEXT("ints times a loop's counter", ulong r = c; for (int k = -3; k < 3; k++) r = r * 7ul + (ulong)((long)(int)b * (long)k); return r;)
};

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        SameTextResult result = {0};
        runSameTexts(queue, kFunctions, sizeof kFunctions / sizeof *kFunctions, &result);
        return reportSameTexts(bug, dev, &result, "signs and products of 64-bit numbers");
    }
}
