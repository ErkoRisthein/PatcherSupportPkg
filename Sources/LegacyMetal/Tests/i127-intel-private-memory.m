// i127-intel-private-memory: in vertex and fragment functions Intel's compiler counts the places of private variables in words but uses them as byte
// addresses, and addresses a variable in up to three ways, so the second array of a function started inside the first and two-dimensional arrays, arrays
// of structs and structs with arrays came out wrong. Arrays of bytes, halfwords and vectors of them ended the compiler or kept it busy forever. In all
// functions, a store at a run-time index was lost for the reads after it once the struct had been copied. Fix: IntelTextureAtomics,
// INTEL_PRIVATE_ADDRESS_FIX, INTEL_NARROW_PRIVATE_FIX, INTEL_PRIVATE_RELOAD_FIX. Checks: private arrays, structs and copies of them, of four element types,
// in every stage, against the CPU. Argument: GPU name.
#import "sametext.h"

static const char *const bug = "i127-intel-private-memory";
typedef uchar uchar3 __attribute__((ext_vector_type(3)));
typedef uchar uchar4 __attribute__((ext_vector_type(4)));
typedef ushort ushort2 __attribute__((ext_vector_type(2)));
typedef uint uint2 __attribute__((ext_vector_type(2)));
typedef ulong ulong2 __attribute__((ext_vector_type(2)));
typedef ushort ushort3 __attribute__((ext_vector_type(3)));

#define FOR_EVERY_ELEMENT(FUNCTIONS) FUNCTIONS(uint) FUNCTIONS(ushort) FUNCTIONS(uchar) FUNCTIONS(ulong)
#define ARRAYS_OF(type) \
    SAME_TEXT_OF(type, "[3][5]", E t[3][5]; for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 5u; k++) t[j][k] = (E)(b + j * 7u + k); t[b % 3u][c % 5u] = (E)a; \
        ulong r = t[a % 3u][(a >> 4) % 5u]; for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 5u; k++) r = r * 31ul + t[j][k]; return r;) \
    SAME_TEXT_OF(type, "three arrays", E x[3]; E y[4]; E z[3]; for (uint k = 0; k < 3u; k++) { x[k] = (E)(a + k); y[k] = (E)(b + k); z[k] = (E)(c + k); } y[3] = (E)(a >> 3); \
        x[a % 3u] = (E)b; y[b % 4u] = (E)a; z[(a >> 3) % 3u] = 7; ulong r = x[b % 3u]; r = r * 31ul + y[a % 4u]; r = r * 31ul + z[(b >> 4) % 3u]; \
        for (uint k = 0; k < 3u; k++) { r = r * 31ul + x[k]; r = r * 31ul + y[k]; r = r * 31ul + z[k]; } return r;) \
    SAME_TEXT_OF(type, "two long arrays", E x[20]; E y[24]; for (uint k = 0; k < 20u; k++) { x[k] = (E)(b + k * 3u); y[k] = (E)(c + k * 5u); } for (uint k = 20; k < 24u; k++) y[k] = 9; \
        x[a % 20u] = (E)b; y[b % 24u] = (E)a; ulong r = 1; for (uint k = 0; k < 20u; k++) { r = r * 31ul + x[k]; r = r * 31ul + y[k]; } return r + x[c % 20u] + y[(a >> 4) % 24u];) \
    SAME_TEXT_OF(type, "structs with an array", struct S { E x; E q[2]; }; struct S t[5]; for (uint j = 0; j < 5u; j++) { t[j].x = (E)(b + j); t[j].q[0] = (E)(c + j); t[j].q[1] = (E)(a + j); } \
        t[b % 5u].q[c % 2u] = (E)a; t[c % 5u].x = t[a % 5u].q[b % 2u]; ulong r = 1; for (uint j = 0; j < 5u; j++) { r = r * 31ul + t[j].x; r = r * 31ul + t[j].q[0]; r = r * 31ul + t[j].q[1]; } \
        return r + t[a % 5u].q[a % 2u];) \
    SAME_TEXT_OF(type, "structs in structs", struct I { E v; ushort k; }; struct S { uchar g; struct I i[2]; E w[3]; }; struct S t[3]; \
        for (uint j = 0; j < 3u; j++) { t[j].g = (uchar)(b >> j); for (uint k = 0; k < 2u; k++) { t[j].i[k].v = (E)(b + j * 9u + k); t[j].i[k].k = (ushort)(c >> k); } \
                                        for (uint k = 0; k < 3u; k++) t[j].w[k] = (E)(c + j * 5u + k); } \
        t[a % 3u].i[b % 2u].v = (E)a; t[b % 3u].i[c % 2u].k = 777; t[c % 3u].w[a % 3u] = (E)b; ulong r = t[a % 3u].g; \
        for (uint j = 0; j < 3u; j++) { r += t[j].g; for (uint k = 0; k < 2u; k++) { r = r * 31ul + t[j].i[k].v; r += t[j].i[k].k; } for (uint k = 0; k < 3u; k++) r = r * 31ul + t[j].w[k]; } \
        return r + t[c % 3u].i[a % 2u].k;) \
    SAME_TEXT_OF(type, "copies of a struct", struct S { E t[3][5]; uint n; }; struct S s; s.n = c; for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 5u; k++) s.t[j][k] = (E)(b + j * 7u + k); \
        struct S o = s; o.t[a % 3u][b % 5u] = (E)a; s = o; s.t[c % 3u][a % 5u] = (E)b; ulong r = s.n; \
        for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 5u; k++) { r = r * 31ul + s.t[j][k]; r = r * 31ul + o.t[j][k]; } return r;) \
    SAME_TEXT_OF(type, "copies within an array", struct S { E x; E q[2]; }; struct S t[5]; for (uint j = 0; j < 5u; j++) { t[j].x = (E)(b + j); t[j].q[0] = (E)(c + j); t[j].q[1] = (E)(a + j); } \
        t[a % 5u] = t[b % 5u]; const struct S o = t[c % 5u]; t[2] = o; ulong r = o.q[a % 2u]; \
        for (uint j = 0; j < 5u; j++) { r = r * 31ul + t[j].x; r = r * 31ul + t[j].q[0]; r = r * 31ul + t[j].q[1]; } return r;)
#define VECTORS_OF(type) \
    SAME_TEXT_OF(type, "vectors in [3][5]", E t[3][5]; for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 5u; k++) { t[j][k].x = b + j * 7u + k; t[j][k].y = c + j + k * 3u; } \
        t[b % 3u][c % 5u].y = a; t[a % 3u][b % 5u] = t[c % 3u][a % 5u]; ulong r = 1; \
        for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 5u; k++) { r = r * 31ul + t[j][k].x; r = r * 31ul + t[j][k].y; } return r;)

#define LANES_OF(type) \
    SAME_TEXT_OF(type, "lanes picked at run time", E t[3]; for (uint k = 0; k < 3u; k++) { t[k].x = a + k; t[k].y = b * (k + 1u); } t[b % 3u][c % 2u] = c; const E v = t[a % 3u]; \
        ulong r = v.x * 3ul + v[(b >> 4) % 2u] + t[c % 3u][(a >> 4) % 2u] * 5ul; for (uint k = 0; k < 3u; k++) { r = r * 31ul + t[k].x; r = r * 31ul + t[k].y; } return r;)
#define USED_IN_PART(type) \
    SAME_TEXT_OF(type, "read in part", E t[20]; for (uint k = 0; k < 20u; k++) t[k] = (E)a * (k + 1u) + b; t[b % 20u] = c; \
        return (t[a % 20u] & 255u) + ((t[c % 20u] >> 8) & 255u) * 3ul + (t[(a >> 5) % 20u] >> 24) * 5ul + (ushort)t[(b >> 5) % 20u] * 7ul + (ulong)(long)(char)t[(c >> 5) % 20u];)

static const SameText kFunctions[] = {FOR_EVERY_ELEMENT(ARRAYS_OF) USED_IN_PART(uint) USED_IN_PART(ulong) LANES_OF(uint2) LANES_OF(ushort2) LANES_OF(ulong2) VECTORS_OF(uchar4) VECTORS_OF(ushort2) VECTORS_OF(ushort3)};
static const SameText kEndless[] = {VECTORS_OF(uchar3)};  // without the fix the compiler never finishes with it, so only where all others are right

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        SameTextResult result = {0};
        runSameTexts(queue, kFunctions, sizeof kFunctions / sizeof *kFunctions, &result);
        if (!result.wrong) runSameTexts(queue, kEndless, sizeof kEndless / sizeof *kEndless, &result);
        return reportSameTexts(bug, dev, &result, "private arrays and structs");
    }
}
