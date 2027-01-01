// i164-shifts-by-vectors.m: a vertex function on Haswell that shifts a vector of two or three numbers by another vector shifts some or all of them by 0.
// Metal shifts by the amount's lower bits, so the shader has an `and` with (31, 31, 0, 0) for two lanes. In vertex functions Intel's compiler (iCBE) looks if
// such a mask changes anything or leaves nothing, but makes the constant with one write for each of its numbers and takes the last for all lanes: with
// (31, 31, 0, 0) it shifts by 0, with (0, 31, 31, 31) by the whole amount. Four lanes, kernels and fragment functions are right. OCLP 3.0.0 alone does it, too.
// Fixed in IntelAdapter/intelatomics.cpp (shiftsByVectors; INTEL_VECTOR_SHIFT_FIX=0 turns it off).
// Each way is built for two to four numbers of 8 and 32 bits, as a kernel, a vertex and a fragment function. SHOW=1 prints all that is wrong.
#import "stages.h"

enum { kLanes = 4 };
typedef struct { const char *name; int bits; BOOL isSigned; } Type;
static const Type kTypes[] = {{"uint", 32, NO}, {"int", 32, YES}, {"uchar", 8, NO}, {"char", 8, YES}};
enum { kTypeCount = sizeof kTypes / sizeof *kTypes };
typedef struct { const char *code; int64_t (*expected)(const int64_t *x, const int64_t *y, int lane, int bits); } Way;  // the result's lower bits count
static int64_t toTheLeft(const int64_t *x, const int64_t *y, int k, int bits) { return x[k] << (y[k] & (bits - 1)); }
static int64_t toTheRight(const int64_t *x, const int64_t *y, int k, int bits) { return x[k] >> (y[k] & (bits - 1)); }
static int64_t byOneNumber(const int64_t *x, const int64_t *y, int k, int bits) { return x[k] << (y[0] & (bits - 1)); }
static int64_t oneBit(const int64_t *x, const int64_t *y, int k, int bits) { return x[k] & 1ll << (y[k] & (bits - 1)); }
static int64_t allButTheFirst(const int64_t *x, const int64_t *y, int k, int bits) { return k ? toTheLeft(x, y, k, bits) : x[k]; }
static int64_t aroundTheEnd(const int64_t *x, const int64_t *y, int k, int bits) {
    const uint64_t number = (uint64_t)x[k] & ((1ull << bits) - 1);
    const int by = y[k] & (bits - 1);
    return (int64_t)(number << by | number >> ((bits - by) & (bits - 1)));
}
static const Way kWays[] = {
    {"T(x << (y & T(kBits - 1)))", toTheLeft}, {"T(x >> (y & T(kBits - 1)))", toTheRight}, {"T(x << (y.x & (kBits - 1)))", byOneNumber},
    {"T(x & (T(1) << (y & T(kBits - 1))))", oneBit}, {"T(x << (y & kAllButTheFirst))", allButTheFirst},
    {"T(U(x) << (U(y) & U(kBits - 1))) | T(U(x) >> ((U(0) - U(y)) & U(kBits - 1)))", aroundTheEnd},
};
enum { kWayCount = sizeof kWays / sizeof *kWays };

static NSString *source(const Way *way, const Type *type, int lanes) {
    NSString *stores = @"", *mask = @"0";
    for (int i = 0; i < lanes; i++) {
        stores = [stores stringByAppendingFormat:@" out[i * 4 + %d] = ulong(long(r[%d]));", i, i];
        if (i) mask = [mask stringByAppendingFormat:@", %d", type->bits - 1];
    }
    const char *bare = type->isSigned ? type->name : type->name + 1;
    return inEveryStage([NSString stringWithFormat:@"typedef %s%d T;\ntypedef const device T *IN;\ntypedef u%s%d U;\nconstant int kBits = %d;\nconstant T kAllButTheFirst(%@);\n"
        "static void work(uint i, IN in, device ulong *out) {\n    T x = in[i * 2], y = in[i * 2 + 1], r = %s;\n   %@\n}\n", type->name, lanes, bare, lanes, type->bits, mask, way->code, stores]);
}
static void fill(void *vectors, const int64_t *numbers, const Type *type, int lanes) {  // x and y of every item, as the shader's T
    const int bytes = type->bits / 8, stride = lanes == 2 ? 2 : 4;
    for (int v = 0; v < kItems * 2; v++) for (int k = 0; k < lanes; k++) memcpy((char *)vectors + (v * stride + k) * bytes, numbers + v * kLanes + k, bytes);
}
static int64_t cut(int64_t number, const Type *type) {  // what the type holds of it
    const int unused = 64 - type->bits;
    return type->isSigned ? (int64_t)((uint64_t)number << unused) >> unused : (int64_t)((uint64_t)number << unused >> unused);
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "i164-shifts-by-vectors";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> in = [dev newBufferWithLength:kItems * 2 * kLanes * sizeof(int32_t) options:MTLResourceStorageModeShared];
    static int64_t numbers[kItems * 2 * kLanes];
    srandom(164);
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (const Type *type = kTypes; type < kTypes + kTypeCount; type++) {
        for (int i = 0; i < kItems * 2 * kLanes; i++) numbers[i] = cut((int64_t)((uint64_t)random() << 8 ^ (uint64_t)random()), type);
        for (const Way *way = kWays; way < kWays + kWayCount; way++) for (int lanes = 2; lanes <= kLanes; lanes++) { @autoreleasepool {
            NSError *error = nil;
            id<MTLLibrary> library = [dev newLibraryWithSource:source(way, type, lanes) options:nil error:&error];
            if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
            fill(in.contents, numbers, type, lanes);
            for (Stage stage = 0; stage < kStages; stage++) {
                id<MTLBuffer> out = [dev newBufferWithLength:kItems * kLanes * sizeof(int64_t) options:MTLResourceStorageModeShared];
                const BOOL ran = runInStage(queue, library, stage, in, out, &error);
                NSString *problem = ran ? nil : error ? @"doesn't compile" : @"the GPU failed";
                const int64_t *got = out.contents;
                for (int i = 0; ran && !problem && i < kItems; i++) for (int k = 0; k < lanes && !problem; k++) {
                    const int64_t *x = numbers + i * 2 * kLanes, *y = x + kLanes, want = cut(way->expected(x, y, k, type->bits), type);
                    if (got[i * kLanes + k] != want) problem = [NSString stringWithFormat:@"x %#llx, y %lld gave %#llx instead of %#llx", x[k], y[k], got[i * kLanes + k], want];
                }
                checks++;
                if (!problem) continue;
                failures++;
                NSString *what = [NSString stringWithFormat:@"%s for %s%d in a %s: %@", way->code, type->name, lanes, kStageNames[stage], problem];
                if (getenv("SHOW")) printf("%s\n", what.UTF8String);
                if (!first) first = what;
            }
        } }
    }
    if (failures) return FAIL(bug, "%s: %d of %d shaders wrong, first %s", dev.name.UTF8String, failures, checks, first.UTF8String);
    return PASS(bug, "%s: all %d shaders right", dev.name.UTF8String, checks);
}}
