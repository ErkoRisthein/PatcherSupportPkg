// n93-kepler-lane-numbers: a vector's lane picked or set by a 64-bit number only known at run time (`v[i]` with a long, ulong or size_t i) was the wrong
// one on Kepler. Fix: GeForceAIRCompat, NVAIR_LANE_NUMBER_FIX. Checks: both, for 2 to 4 lanes of five types and three types of numbers, in a kernel, a
// vertex and a fragment function, against the CPU (a43 has the 64-bit vectors). Argument: GPU name (default: NVIDIA).
#import "stages.h"

static const char *const bug = "n93-kepler-lane-numbers";
typedef struct { const char *name; uint32_t mask; } Type;
static const Type kTypes[] = {{"uint", ~0u}, {"float", ~0u}, {"half", ~0u}, {"ushort", 0xffff}, {"uchar", 0xff}};
static const char *const kNumbers[] = {"ulong", "long", "uint"};
enum { kLanes = 4 };

static NSString *source(const Type *type, int lanes, const char *number) {
    return inEveryStage([NSString stringWithFormat:@"typedef device const uint *IN;\n"
        "static void work(uint i, IN in, device ulong *out) {\n"
        "    %1$s%2$d v; for (uint lane = 0; lane < %2$d; lane++) v[lane] = %1$s(i * 3 + lane * 40 + 1);\n"
        "    const %3$s put = %3$s(in[i]) %% %2$d, pick = %3$s(in[i] >> 8) %% %2$d;\n"
        "    v[put] = %1$s(i + 7);\n"
        "    v += v;\n"
        "    uint all = 0; for (uint lane = 0; lane < %2$d; lane++) all = all * 31 + uint(v[lane]);\n"
        "    out[i] = ulong(uint(v[pick])) << 32 | all; }\n", type->name, lanes, number]);
}
static uint64_t wanted(uint32_t i, uint32_t in, const Type *type, uint32_t lanes) {
    uint32_t v[kLanes], all = 0;
    for (uint32_t lane = 0; lane < lanes; lane++) v[lane] = i * 3 + lane * 40 + 1;
    v[in % lanes] = i + 7;
    for (uint32_t lane = 0; lane < lanes; lane++) v[lane] = v[lane] * 2 & type->mask, all = all * 31 + v[lane];
    return (uint64_t)v[(in >> 8) % lanes] << 32 | all;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> in = [dev newBufferWithLength:kItems * 4 options:0], out = [dev newBufferWithLength:kItems * 8 options:0];
    uint32_t *numbers = in.contents;
    for (uint32_t i = 0; i < kItems; i++) numbers[i] = (i * 2246822519u) >> 8;
    int shaders = 0, wrong = 0;
    NSString *first = nil;
    for (const Type *type = kTypes; type < kTypes + sizeof kTypes / sizeof *kTypes; type++)
        for (int number = 0; number < 3; number++)
            for (int lanes = 2; lanes <= kLanes; lanes++) @autoreleasepool {
                NSError *error = nil;
                id<MTLLibrary> library = [dev newLibraryWithSource:source(type, lanes, kNumbers[number]) options:nil error:&error];
                if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
                for (Stage stage = 0; stage < kStages; stage++, shaders++) {
                    memset(out.contents, 0, out.length);
                    if (!runInStage(queue, library, stage, in, out, &error)) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String ?: "the GPU failed");
                    for (uint32_t i = 0; i < kItems; i++) {
                        const uint64_t got = ((const uint64_t *)out.contents)[i], want = wanted(i, numbers[i], type, lanes);
                        if (got == want) continue;
                        wrong++;
                        if (!first) first = [NSString stringWithFormat:@"%s%d by a %s, %s: item %u gives %#llx, want %#llx", type->name, lanes, kNumbers[number], kStageNames[stage], i, got, want];
                        break;
                    }
                }
            }
    if (wrong) return FAIL(bug, "%s: %d of %d shaders take a wrong lane, the first: %s", name, wrong, shaders, first.UTF8String);
    return PASS(bug, "%s: %d shaders pick and set the right lanes", name, shaders);
} }
