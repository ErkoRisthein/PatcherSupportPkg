// a43-amd-wide-lanes: the compiler service crashed when a shader set a lane of a long or ulong vector by a number only known at run time, or picked
// one of a vector it had computed. Fix: AMDTextureAtomics, AMD_WIDE_LANE_FIX. Checks: both, with 2 to 4 lanes, by a uint and a ulong number, in a
// kernel, a vertex and a fragment function, against the CPU. Argument: GPU name (default: AMD).
#import "stages.h"

static const char *const bug = "a43-amd-wide-lanes";
typedef struct { int lanes; bool isSigned, byWideNumber; } Shape;
static uint64_t start(uint32_t i, int lane) { return (uint64_t)(i * 2654435761u + (uint32_t)lane * 40503u) << 32 | (i * 7u + (uint32_t)lane); }

static NSString *source(Shape shape) {
    const char *type = shape.isSigned ? "long" : "ulong", *number = shape.byWideNumber ? "ulong" : "uint";
    return inEveryStage([NSString stringWithFormat:@"typedef device const uint *IN;\n"
        "static %1$s start(uint i, uint lane) { return as_type<%1$s>(uint2(i * 7 + lane, i * 2654435761u + lane * 40503u)); }\n"
        "static void work(uint i, IN in, device ulong *out) {\n"
        "    %1$s%2$d wide; for (uint lane = 0; lane < %2$d; lane++) wide[lane] = start(i, lane);\n"
        "    const %3$s put = %3$s(in[i]) %% %2$d, pick = %3$s(in[i] >> 8) %% %2$d;\n"
        "    wide[put] = %1$s(0x123456789abcdef0ul) + i;\n"
        "    wide ^= wide >> 5;\n"
        "    out[i] = ulong(wide[pick]); }\n", type, shape.lanes, number]);
}
static uint64_t wanted(uint32_t i, uint32_t in, Shape shape) {
    uint64_t wide[4];
    for (int lane = 0; lane < shape.lanes; lane++) wide[lane] = start(i, lane);
    wide[in % (uint32_t)shape.lanes] = 0x123456789abcdef0ull + i;
    const uint64_t picked = wide[(in >> 8) % (uint32_t)shape.lanes];
    return picked ^ (shape.isSigned ? (uint64_t)((int64_t)picked >> 5) : picked >> 5);
}

static NSString *fault(id<MTLCommandQueue> queue, Shape shape, Stage stage) {
    NSError *error = nil;
    id<MTLLibrary> library = [queue.device newLibraryWithSource:source(shape) options:nil error:&error];
    if (!library) return error.localizedDescription;
    id<MTLBuffer> in = [queue.device newBufferWithLength:kItems * 4 options:0], out = [queue.device newBufferWithLength:kItems * 8 options:0];
    uint32_t *numbers = in.contents;
    for (uint32_t i = 0; i < kItems; i++) numbers[i] = (i * 2246822519u) >> 8;
    if (!runInStage(queue, library, stage, in, out, &error)) return error.localizedDescription ?: @"the GPU failed";
    for (uint32_t i = 0; i < kItems; i++) {
        const uint64_t got = ((const uint64_t *)out.contents)[i], want = wanted(i, numbers[i], shape);
        if (got != want) return [NSString stringWithFormat:@"item %u gives %#llx, want %#llx", i, got, want];
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "AMD");
    if (!dev) return SKIP(bug, "no such GPU");
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int shaders = 0;
    for (int kind = 0; kind < 4; kind++)
        for (int lanes = 2; lanes <= 4; lanes++)
            for (Stage stage = 0; stage < kStages; stage++, shaders++) @autoreleasepool {
                const Shape shape = {lanes, kind & 1, kind & 2};
                NSString *what = fault(queue, shape, stage);
                if (what) return FAIL(bug, "%s: %s%d by a %s, %s: %s", dev.name.UTF8String, shape.isSigned ? "long" : "ulong", lanes, shape.byWideNumber ? "ulong" : "uint", kStageNames[stage], what.UTF8String);
            }
    return PASS(bug, "%s: %d shaders set and pick lanes of 64-bit vectors", dev.name.UTF8String, shaders);
} }
