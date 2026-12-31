// a48-amd-lower-half-signs: the lower half of a 64-bit number, made 64 bits wide again as an int, lost its sign on GCN 1-3 (`long(int(x)) - y`): AMD's
// compiler left the upper half 0 or took it from the first number. Fix: AMDTextureAtomics, AMD_WIDE_SIGN_FIX. Checks: ints of sums, differences, products
// and shifts, vectors of them and shifts up and down again, in every stage, against the CPU. Argument: GPU name.
#import "sametext.h"

static const char *const bug = "a48-amd-lower-half-signs";
#define VECTORS_OF(count) \
    SAME_TEXT("vectors of " #count, typedef uint U __attribute__((ext_vector_type(count))); typedef int I __attribute__((ext_vector_type(count))); \
        typedef long L __attribute__((ext_vector_type(count))); U u; u.x = b; u.y = c; u[count - 1] = a ^ c; \
        const L wide = __builtin_convertvector(u, L) * 0x100000001l + (long)a; \
        const L w = __builtin_convertvector(__builtin_convertvector(wide, I), L) - (long)b; return (ulong)w.x * 3ul + (ulong)w.y + (ulong)w[count - 1] * 5ul;)
static const SameText kFunctions[] = {
    SAME_TEXT("the int of a sum", const ulong x = (ulong)a + ((ulong)b << 32) + c; return (ulong)((long)(int)x - (long)c);)
    SAME_TEXT("the int of a difference", const ulong x = ((ulong)a << 32 | b) - c; return (ulong)((long)(int)x - (long)a);)
    SAME_TEXT("the int of a product", const ulong x = (ulong)c * b; return (ulong)(long)(int)x + a;)
    SAME_TEXT("the int of a product with a constant", const ulong x = ((ulong)a << 32 | b) * 5ul; return (ulong)((long)(int)x - (long)c);)
    SAME_TEXT("the int of a shift", const ulong x = ((ulong)a << 32 | b) >> (c & 31); return (ulong)(long)(int)x + b;)
    SAME_TEXT("the int of an exclusive or", const ulong x = ((ulong)a << 32 | b) ^ ((ulong)b << 32 | c); return (ulong)((long)(int)x * 3l - (long)a);)
    SAME_TEXT("shifted by 32 up and down", const ulong x = ((ulong)a << 32 | b) + c; return (ulong)((long)(x << 32) >> 32) - a;)
    SAME_TEXT("the int of a product of ints", return (ulong)((long)(int)(b * c) - (long)a);)
    SAME_TEXT("two ints compared", const ulong x = ((ulong)a << 32 | b) + c; return (long)(int)x < (long)(int)a ? 1ul : 2ul;)
    SAME_TEXT("the uint of a sum", const ulong x = ((ulong)a << 32 | b) + c; return (ulong)(uint)x - a;)
    VECTORS_OF(2) VECTORS_OF(3) VECTORS_OF(4)
};

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "AMD");
        if (!dev) return SKIP(bug, "no such GPU");
        SameTextResult result = {0};
        runSameTexts([dev newCommandQueue], kFunctions, sizeof kFunctions / sizeof *kFunctions, &result);
        return reportSameTexts(bug, dev, &result, "lower halves made 64 bits wide");
    }
}
