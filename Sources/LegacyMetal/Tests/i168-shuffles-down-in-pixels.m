// i168-shuffles-down-in-pixels.m: a fragment function with simd_shuffle_down doesn't compile for Haswell ("Compilation failed"), while simd_shuffle_up, _xor and
// plain simd_shuffle do, and kernels can use all of them. MoltenVK writes it for Vulkan's subgroupShuffleDown, and offers that on these GPUs (i94). OCLP 3.0.0
// alone does it, too.
// Fixed in IntelAdapter/intelatomics.cpp (kMoves; INTEL_SIMD_GROUP_FIX=0 turns it and i94's off): made of simd_shuffle, like the moves that the plugin lacks altogether.
// Who is next to whom in a SIMD group is up to the GPU. But four pixels of a quad are always together, and so are their places n ^ 1 and n ^ 2: the thread that
// simd_shuffle_xor asks has to be the one that _down or _up asks, each for half of the threads. SHOW=1 prints all that is wrong; BUILD=1 only builds.
#import "stages.h"

static const char *const bug = "i168-shuffles-down-in-pixels";
enum { kLanes = 4, kLaneStep = 256, kAnswers = 3, kPerItem = kAnswers * kLanes };
enum { kXor, kDown, kUp };
typedef struct { uint32_t distance; } Item;
static const char *const kTypes[] = {"uint", "int", "float", "ushort", "half"};

static NSString *source(const char *type, int lanes, const char *distance) {
    NSMutableString *value = [NSMutableString string], *stores = [NSMutableString string];
    for (int k = 0; k < lanes; k++) {
        [value appendFormat:@"%si + %d", k ? ", " : "", k * kLaneStep];
        for (int answer = 0; answer < kAnswers; answer++)
            [stores appendFormat:@" out[i * %d + %d] = uint(%c%@);", kPerItem, answer * kLanes + k, "xdu"[answer], lanes > 1 ? [NSString stringWithFormat:@"[%d]", k] : @""];
    }
    return inEveryStage([NSString stringWithFormat:@"struct Item { uint distance; };\ntypedef constant Item *IN;\ntypedef %s%@ T;\n"
        "static void work(uint i, IN in, device ulong *out) {\n    const ushort n = %s;\n    T value = T(%@), x = simd_shuffle_xor(value, n), d = simd_shuffle_down(value, n), u = simd_shuffle_up(value, n);\n   %@\n}\n",
        type, lanes > 1 ? @(lanes).stringValue : @"", distance, value, stores]);
}
static NSString *faultIn(const uint64_t *out, int lanes) {
    for (int k = 0; k < lanes; k++) {
        int downs = 0, ups = 0;
        for (int i = 0; i < kItems; i++) {
            const uint64_t *answers = out + i * kPerItem, other = answers[kXor * kLanes + k];
            if (other < k * kLaneStep || other >= k * kLaneStep + kItems || other == k * kLaneStep + i) return [NSString stringWithFormat:@"thread %d, lane %d: simd_shuffle_xor says %llu", i, k, other];
            downs += answers[kDown * kLanes + k] == other, ups += answers[kUp * kLanes + k] == other;
            if (answers[kDown * kLanes + k] != other && answers[kUp * kLanes + k] != other)
                return [NSString stringWithFormat:@"thread %d, lane %d: %llu by _xor, but %llu by _down and %llu by _up", i, k, other, answers[kDown * kLanes + k], answers[kUp * kLanes + k]];
        }
        if (downs < kItems / 2 || ups < kItems / 2) return [NSString stringWithFormat:@"lane %d: only %d threads found their neighbor by _down and %d by _up, want %d each", k, downs, ups, kItems / 2];
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const bool onlyBuild = getenv("BUILD"), showsAll = getenv("SHOW");
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> in = [dev newBufferWithLength:sizeof(Item) options:MTLResourceStorageModeShared], out = [dev newBufferWithLength:kItems * kPerItem * 8 options:MTLResourceStorageModeShared];
    int shaders = 0, failures = 0;
    NSString *first = nil;
    for (int type = 0; type < (int)(sizeof kTypes / sizeof *kTypes); type++) for (int lanes = 1; lanes <= kLanes; lanes++) for (int way = 0; way < 4; way++) for (int stage = kKernel; stage <= kFragment; stage += kFragment) { @autoreleasepool {
        const int distance = 1 + way / 2, isLiteral = way % 2;
        NSError *error = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:source(kTypes[type], lanes, isLiteral ? @(distance).stringValue.UTF8String : "in->distance") options:nil error:&error];
        id pipeline = lib ? stagePipeline(lib, stage, &error) : nil;
        NSString *fault = pipeline ? nil : error.localizedDescription;
        if (pipeline && !onlyBuild) {
            ((Item *)in.contents)->distance = distance;
            memset(out.contents, 0xff, out.length);
            fault = runStage(queue, pipeline, stage, in, out) ? faultIn(out.contents, lanes) : @"the GPU gave up";
        }
        shaders++;
        if (!fault) continue;
        fault = [NSString stringWithFormat:@"%s%d in a %s, %s distance %d: %@", kTypes[type], lanes, kStageNames[stage], isLiteral ? "literal" : "variable", distance, fault];
        if (showsAll) printf("%s\n", fault.UTF8String);
        first = first ?: fault;
        failures++;
        if (pipeline && [fault hasSuffix:@"gave up"]) return FAIL(bug, "%s: %s", dev.name.UTF8String, fault.UTF8String);
    } }
    if (failures) return FAIL(bug, "%s: %d of %d shaders are wrong; %s", dev.name.UTF8String, failures, shaders, first.UTF8String);
    return PASS(bug, "%s: %d shaders %s", dev.name.UTF8String, shaders, onlyBuild ? "build" : "find the threads next to theirs");
} }
