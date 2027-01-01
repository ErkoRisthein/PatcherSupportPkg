// i163-magnitudes-by-hand.m: functions that write a number's magnitude as x < 0 ? -x : x don't compile.
// Apple's front end turns this, x > 0 ? x : -x and the like into LLVM's own fabs, with fast math, which is the default. The old compilers of
// Intel and NVIDIA don't know it. Haswell's knows it for a single float and crashes on vectors and halves; Kepler's refuses all of them
// ("Unhandled atom in intrinsic: llvm.fabs.f32"). OCLP 3.0.0 alone does it, too. Metal's own fabs and abs are fine.
// Fixed in IntelAdapter/intelatomics.cpp (metalMagnitudes; INTEL_MAGNITUDE_FIX=0 turns it off) and NVIDIAAdapter/nvair.cpp
// (callMetalsMath; NVAIR_LLVM_MATH=0).
// Each way is built for all floats and halves, as a kernel, a vertex and a fragment function, and as a kernel without fast math. The numbers are
// quarters from -8 to 8, so every result is exact in a half, too. SHOW=1 prints all that is wrong.
#import "stages.h"

enum { kLanes = 4 };
typedef struct { const char *code; float (*expected)(float x, float y); } Way;
static float magnitude(float x, float y) { return fabsf(x); }
static float negated(float x, float y) { return -fabsf(x); }
static float distanceOf(float x, float y) { return fabsf(x - y); }
static float below(float x, float y) { return y - fabsf(x); }
static float product(float x, float y) { return x * fabsf(x); }
static float smaller(float x, float y) { return fabsf(x) < fabsf(y) ? x : y; }
static const Way kWays[] = {
    {"select(x, -x, x < 0)", magnitude}, {"select(-x, x, x > 0)", magnitude}, {"select(x, -x, x <= 0)", magnitude}, {"select(-x, x, x >= 0)", magnitude},
    {"max(x, -x)", magnitude}, {"as_type<T>(U(as_type<U>(x) & U(~kSign)))", magnitude},
    {"-select(x, -x, x < 0)", negated}, {"select(-x, x, x < 0)", negated}, {"as_type<T>(U(as_type<U>(x) | U(kSign)))", negated},
    {"select(x - y, y - x, x < y)", distanceOf}, {"y - select(x, -x, x < 0)", below}, {"x * select(x, -x, x < 0)", product},
    {"select(y, x, select(x, -x, x < 0) < select(y, -y, y < 0))", smaller},
};
enum { kWayCount = sizeof kWays / sizeof *kWays };

static NSString *source(const Way *way, BOOL isHalf, int lanes) {
    NSString *width = lanes > 1 ? @(lanes).stringValue : @"", *values[2] = {@"", @""}, *stores = @"";
    const char *type = isHalf ? "half" : "float";
    for (int i = 0; i < lanes; i++) {
        for (int k = 0; k < 2; k++) values[k] = [values[k] stringByAppendingFormat:@"%s%s(t.%c[%d])", i ? ", " : "", type, "xy"[k], i];
        stores = [stores stringByAppendingFormat:@" out[i * 4 + %d] = as_type<uint>(float(r%@));", i, lanes > 1 ? [NSString stringWithFormat:@"[%d]", i] : @""];
    }
    return inEveryStage([NSString stringWithFormat:@"struct Item { float x[4], y[4]; };\ntypedef constant Item *IN;\ntypedef %s%@ T;\ntypedef %s%@ U;\nconstant %s kSign = %s;\n"
        "static void work(uint i, IN items, device ulong *out) {\n    constant Item &t = items[i];\n    T x(%@), y(%@), r = %s;\n   %@\n}\n",
        type, width, isHalf ? "ushort" : "uint", width, isHalf ? "ushort" : "uint", isHalf ? "0x8000" : "0x80000000", values[0], values[1], way->code, stores]);
}
typedef struct { float x[kLanes], y[kLanes]; } Item;
static float quarters(void) { return (float)(random() % 65 - 32) / 4; }
static BOOL same(uint64_t bits, float want) {
    const uint32_t low = (uint32_t)bits;
    float got;
    memcpy(&got, &low, sizeof got);
    return bits >> 32 == 0 && got == want;  // 0 and -0 are the same: fast math may return either
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "i163-magnitudes-by-hand";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> in = [dev newBufferWithLength:kItems * sizeof(Item) options:MTLResourceStorageModeShared];
    Item *items = in.contents;
    srandom(163);
    for (int i = 0; i < kItems; i++) for (int k = 0; k < kLanes; k++) items[i].x[k] = quarters(), items[i].y[k] = quarters();
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (const Way *way = kWays; way < kWays + kWayCount; way++) for (int isHalf = 0; isHalf < 2; isHalf++) for (int lanes = 1; lanes <= kLanes; lanes++) for (int fast = 0; fast < 2; fast++) { @autoreleasepool {
        NSError *error = nil;
        MTLCompileOptions *options = [MTLCompileOptions new];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        options.fastMathEnabled = fast;
#pragma clang diagnostic pop
        id<MTLLibrary> library = [dev newLibraryWithSource:source(way, isHalf, lanes) options:options error:&error];
        if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
        const Stage end = fast ? kStages : kVertex;
        for (Stage stage = 0, next; stage < end; stage = next) {
            next = stage + 1;
            id<MTLBuffer> out = [dev newBufferWithLength:kItems * kLanes * sizeof(uint64_t) options:MTLResourceStorageModeShared];
            const BOOL ran = runInStage(queue, library, stage, in, out, &error);
            NSString *problem = ran ? nil : error ? @"doesn't compile" : @"the GPU failed";
            const uint64_t *got = out.contents;
            for (int i = 0; ran && !problem && i < kItems; i++) for (int k = 0; k < lanes && !problem; k++) {
                const float x = items[i].x[k], y = items[i].y[k], want = way->expected(x, y);
                if (!same(got[i * kLanes + k], want)) problem = [NSString stringWithFormat:@"x %g, y %g gave the bits %#llx instead of %g", x, y, got[i * kLanes + k], want];
            }
            if (!ran && error) next = end;  // the other stages fail alike, and each crash of the compiler takes seconds
            checks += next - stage;
            if (!problem) continue;
            failures += next - stage;
            NSString *what = [NSString stringWithFormat:@"%s for %s with %d lane(s)%s in a %s: %@", way->code, isHalf ? "half" : "float", lanes, fast ? "" : ", no fast math,", kStageNames[stage], problem];
            if (getenv("SHOW")) printf("%s\n", what.UTF8String);
            if (!first) first = what;
        }
    } }
    if (failures) return FAIL(bug, "%s: %d of %d shaders wrong, first %s", dev.name.UTF8String, failures, checks, first.UTF8String);
    return PASS(bug, "%s: all %d shaders right", dev.name.UTF8String, checks);
}}
