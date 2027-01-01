// a65-small-arrays-of-structs: AMD: in a function's own array of up to 4 structs that hold an array, such as `struct { float weights[4]; } layers[2]`, a read like
// layers[1].weights[i] only ever gave one of the first 2 weights; and with `float4x4 m[1]`, m[0][i] was always the first column. AMD's compiler turns small arrays
// into choices between their entries, and took the number of structs for the number of weights. OCLP 3.0.0 alone does it, too. Fix: patch 11 of libAMDIL902.
// Checks: 1 to 5 structs (or rows) with 1 to 5 numbers each, in seven arrangements, filled in three ways, at a struct, a number or both that are only known
// when the shader runs.
// Arguments: GPU name; BUILD=1 only builds them; SHOW=1 lists what is wrong.
#import "repro.h"

enum { kThreads = 64, kMost = 5 };
static const struct { const char *name, *declaration, *place; } kArrangements[] = {
    {"structs with an array", "struct { float v[%2$u]; } t[%1$u]", "t[%@].v[%@]"},
    {"rows", "float t[%1$u][%2$u]", "t[%@][%@]"},
    {"rows in a struct", "struct { float v[%1$u][%2$u]; } t", "t.v[%@][%@]"},
    {"structs with an array in a struct", "struct { struct { float v[%2$u]; } s[%1$u]; } t", "t.s[%@].v[%@]"},
    {"structs with a number and an array", "struct { float number; float v[%2$u]; } t[%1$u]", "t[%@].v[%@]"},
    {"structs with an array and a number", "struct { float v[%2$u]; float number; } t[%1$u]", "t[%@].v[%@]"},
    {"structs with rows", "struct { float v[1][%2$u]; } t[%1$u]", "t[%@].v[0][%@]"},
};
enum { kArrangementCount = sizeof kArrangements / sizeof *kArrangements, kWays = 3 };
static const char *const kWayNames[kWays] = {"filled by a loop", "filled one by one", "a part filled by a loop, one changed"};

typedef enum { kBothComputed, kFixedStruct, kFixedNumber, kReads } Read;
static const char *const kReadNames[kReads] = {"read anywhere", "read in the last struct", "read at the last number"};
static uint32_t structRead(Read read, uint32_t i, uint32_t structs, uint32_t numbers) { return read == kFixedStruct ? structs - 1 : i / numbers % structs; }
static uint32_t numberRead(Read read, uint32_t i, uint32_t numbers) { return read == kFixedNumber ? numbers - 1 : i % numbers; }

static NSString *place(size_t arrangement, NSString *struct_, NSString *number) { return [NSString stringWithFormat:@(kArrangements[arrangement].place), struct_, number]; }
static NSString *kernelText(size_t arrangement, uint32_t structs, uint32_t numbers, int way, Read read) {
    NSMutableString *fill = [NSMutableString string];
    if (way == 1) {
        for (uint32_t s = 0; s < structs; s++) for (uint32_t k = 0; k < numbers; k++) [fill appendFormat:@"%@ = in[%u]; ", place(arrangement, @(s).stringValue, @(k).stringValue), s * numbers + k];
    } else {
        [fill appendFormat:@"for (uint s = 0; s < %u; s++) for (uint k = 0; k < %u; k++) %@ = in[s * %u + k]; ", structs, numbers, place(arrangement, @"s", @"k"), numbers];
        if (way == 2) [fill appendFormat:@"%@ = 1000; ", place(arrangement, [NSString stringWithFormat:@"(i / 3) %% %u", structs], [NSString stringWithFormat:@"(i / 5) %% %u", numbers])];
    }
    NSString *declaration = [NSString stringWithFormat:@(kArrangements[arrangement].declaration), structs, numbers];
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nkernel void k(uint i [[thread_position_in_grid]], device const float *in [[buffer(0)]], device float *o [[buffer(1)]]) { "
        "%@; %@o[i] = %@; }\n", declaration, fill,
        place(arrangement, read == kFixedStruct ? @(structs - 1).stringValue : [NSString stringWithFormat:@"(i / %u) %% %u", numbers, structs],
              read == kFixedNumber ? @(numbers - 1).stringValue : [NSString stringWithFormat:@"i %% %u", numbers])];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "a65-small-arrays-of-structs";
        id<MTLDevice> device = reproDevice(argc, argv, "AMD");
        if (!device) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        float numbersIn[kMost * kMost];
        for (uint32_t k = 0; k < kMost * kMost; k++) numbersIn[k] = k * 3 + 7;
        id<MTLBuffer> in = [device newBufferWithBytes:numbersIn length:sizeof numbersIn options:MTLResourceStorageModeShared];
        id<MTLBuffer> out = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
        unsigned arrays = 0, unbuilt = 0, wrong = 0;
        NSString *first = nil;
        for (size_t a = 0; a < kArrangementCount; a++) for (uint32_t structs = 1; structs <= kMost; structs++) for (uint32_t numbers = 1; numbers <= kMost; numbers++)
            for (int way = 0; way < kWays; way++) for (Read read = 0; read < kReads; read++) @autoreleasepool {
                NSString *problem = nil;
                id<MTLComputePipelineState> pipeline = reproComputePipeline(device, kernelText(a, structs, numbers, way, read), nil, &problem);
                arrays++;
                if (pipeline && !getenv("BUILD")) {
                    memset(out.contents, 0, out.length);
                    if (!reproDispatch(queue, pipeline, @[in, out], MTLSizeMake(1, 1, 1), MTLSizeMake(kThreads, 1, 1))) return FAIL(bug, "the command buffer failed");
                    const float *got = out.contents;
                    for (uint32_t i = 0; i < kThreads && !problem; i++) {
                        const uint32_t s = structRead(read, i, structs, numbers), k = numberRead(read, i, numbers);
                        const float wanted = way == 2 && s == i / 3 % structs && k == i / 5 % numbers ? 1000 : numbersIn[s * numbers + k];
                        if (got[i] != wanted) problem = [NSString stringWithFormat:@"thread %u got %g instead of %g", i, got[i], wanted], wrong++;
                    }
                } else if (!pipeline) unbuilt++;
                if (!problem) continue;
                NSString *line = [NSString stringWithFormat:@"%u %s of %u, %s, %s: %@", structs, kArrangements[a].name, numbers, kWayNames[way], kReadNames[read], [problem substringToIndex:MIN(problem.length, 70)]];
                if (getenv("SHOW")) puts(line.UTF8String), fflush(stdout);
                if (!first) first = line;
            }
        if (first) return FAIL(bug, "%s: of %u arrays %u don't build and %u read wrong: %s", device.name.UTF8String, arrays, unbuilt, wrong, first.UTF8String);
        return PASS(bug, "%s: %u arrays of arrays %s", device.name.UTF8String, arrays, getenv("BUILD") ? "build" : "read right");
    }
}
