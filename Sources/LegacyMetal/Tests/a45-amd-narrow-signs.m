// a45-amd-narrow-signs: a char or short made 64 bits wide lost its sign on GCN 1-3, and a short all but its lowest 8 bits, when it came out of a 32-bit
// number: AMD's compiler left the upper half 0. Fix: AMDTextureAtomics, AMD_WIDE_SIGN_FIX. Checks: chars and shorts of 32- and 64-bit numbers, vectors
// of them and shifts up and down again, in sums, products and comparisons, in every stage, against the CPU. Argument: GPU name.
#import "sametext.h"

static const char *const bug = "a45-amd-narrow-signs";
#define VECTORS_OF(type, count) \
    SAME_TEXT(#type " vectors of " #count, typedef type N __attribute__((ext_vector_type(count))); typedef uint U __attribute__((ext_vector_type(count))); \
        typedef long L __attribute__((ext_vector_type(count))); U u; u.x = b; u.y = c; u[count - 1] = a ^ c; \
        const L w = __builtin_convertvector(__builtin_convertvector(u, N), L); return (ulong)w.x * 3ul + (ulong)w.y + (ulong)w[count - 1] * 5ul;)
static const SameText kFunctions[] = {
    SAME_TEXT("a char", return (ulong)(long)(char)a;)
    SAME_TEXT("a char in a sum", return a * 3ul + (ulong)(long)(char)c;)
    SAME_TEXT("a short in a sum", return a * 3ul + (ulong)(long)(short)c;)
    SAME_TEXT("an int in a sum", return a * 3ul + (ulong)(long)(int)c;)
    SAME_TEXT("the char of a sum", return (ulong)(long)(char)(a + b);)
    SAME_TEXT("a char from the middle", return (ulong)(long)(char)(a >> 5);)
    SAME_TEXT("a char in an or", return ((ulong)a << 8) | (ulong)(long)(char)c;)
    SAME_TEXT("a char or b", const char x = (char)a; return x == -1 ? b : (ulong)(long)x;)
    SAME_TEXT("the char of a ulong", const ulong x = (ulong)c * b; return (ulong)(long)(char)x + a;)
    SAME_TEXT("the short of a ulong", const ulong x = (ulong)c * b; return (ulong)(long)(short)x + a;)
    SAME_TEXT("shifted by 56 up and down", return a * 3ul + (ulong)((long)((ulong)c << 56) >> 56);)
    SAME_TEXT("shifted by 48 up and down", return a * 3ul + (ulong)((long)((ulong)c << 48) >> 48);)
    SAME_TEXT("shifted by 40 up and down", return a * 3ul + (ulong)((long)((ulong)c << 40) >> 40);)
    SAME_TEXT("a char and a short compared", return (long)(char)c < (long)(short)b ? 1ul : 2ul;)
    SAME_TEXT("a char times a short", return (ulong)((long)(char)a * (long)(short)b - (long)c);)
    SAME_TEXT("a uchar and a ushort", return a * 3ul + (ulong)(uchar)c + (ulong)(ushort)b * 5ul;)
    VECTORS_OF(char, 2) VECTORS_OF(char, 3) VECTORS_OF(char, 4) VECTORS_OF(short, 2) VECTORS_OF(short, 3) VECTORS_OF(short, 4)
};

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "AMD");
        if (!dev) return SKIP(bug, "no such GPU");
        SameTextResult result = {0};
        runSameTexts([dev newCommandQueue], kFunctions, sizeof kFunctions / sizeof *kFunctions, &result);
        return reportSameTexts(bug, dev, &result, "chars and shorts made 64 bits wide");
    }
}
