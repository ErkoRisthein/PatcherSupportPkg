// a40-amd-loop-exits: in a shader with several loops written the way naga (wgpu, Bevy, Vello) writes every `for`, with a flag set for
// the next pass, libAMDIL902 removes the loops' exits: they run until something else stops them, or hang the GPU. Fix:
// AMDTextureAtomics AMD_LOOP_TEST_FIX.
// Checks: sums of four such loops against the CPU. Each loop also ends after 60 passes, so a failure can't hang. Argument: GPU name.
#import "repro.h"

enum { kThreads = 256, kLoops = 4, kLongest = 9 };
static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "// of in[i] & 3 and the value before it; not inlined by the front end, as in a large shader\n"
    "__attribute__((noinline)) uint sumOfPairs(uint count, device const uint *in) {\n"
    "  uint i = 0u, sum = 0u, previous = 0u, value = 0u; uint2 passes = uint2(0u, 60u + in[0]); bool first = true;\n"
    "  while (true) {\n"
    "    if (all(passes == uint2(0u))) { break; }\n"
    "    passes -= uint2(passes.y == 0u, 1u);\n"
    "    if (!first) { uint old = i; i = old + 1u; }\n"
    "    first = false;\n"
    "    uint now = i;\n"
    "    if (now < count) { } else { break; }\n"
    "    { uint next = in[i]; value = 0u; if (next != 77u) { value = next & 3u; } sum += previous + value; previous = value; }\n"
    "  }\n"
    "  return sum;\n"
    "}\n"
    "kernel void fourLoops(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]], uint t [[thread_position_in_grid]]) {\n"
    "  uint count = in[t] % 7u + 1u, sum = sumOfPairs(count, in);\n"
    "  sum = sum * 3u + sumOfPairs(count * 2u % 9u, in);\n"
    "  sum = sum * 3u + sumOfPairs(count * 3u % 9u, in);\n"
    "  sum = sum * 3u + sumOfPairs(count * 4u % 9u, in);\n"
    "  out[t] = sum;\n"
    "}\n";

static uint32_t sumOfPairs(uint32_t count, const uint32_t *in) {
    uint32_t sum = 0, previous = 0;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t value = in[i] != 77 ? in[i] & 3 : 0;
        sum += previous + value;
        previous = value;
    }
    return sum;
}
static uint32_t expected(uint32_t thread, const uint32_t *in) {
    uint32_t count = in[thread] % 7 + 1, sum = 0;
    for (uint32_t loop = 1; loop <= kLoops; loop++) sum = sum * 3 + sumOfPairs(count * loop % kLongest, in);
    return sum;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "a40-amd-loop-exits";
        id<MTLDevice> device = reproDevice(argc, argv, "AMD");
        if (!device) return SKIP(bug, "no such GPU");
        const char *name = device.name.UTF8String;
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", name, error.localizedDescription.UTF8String);
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"fourLoops"] error:&error];
        if (!pipeline) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);
        uint32_t input[kThreads];
        for (uint32_t i = 0; i < kThreads; i++) input[i] = i * 2654435761u;  // input[0] = 0: the loops' limit of 60 passes
        id<MTLBuffer> in = [device newBufferWithBytes:input length:sizeof input options:MTLResourceStorageModeShared];
        id<MTLBuffer> out = [device newBufferWithLength:sizeof input options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        [encoder setBuffer:in offset:0 atIndex:0];
        [encoder setBuffer:out offset:0 atIndex:1];
        [encoder dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [encoder endEncoding];
        if (!reproRun(commands)) return FAIL(bug, "%s: the command buffer failed", name);
        const uint32_t *sums = out.contents;
        int wrong = 0, firstWrong = -1;
        for (int t = 0; t < kThreads; t++)
            if (sums[t] != expected(t, input) && !wrong++) firstWrong = t;
        if (wrong) return FAIL(bug, "%s: %d of %d sums wrong (thread %d: %u, not %u)", name, wrong, kThreads, firstWrong, sums[firstWrong], expected(firstWrong, input));
        return PASS(bug, "%s: four loops with a first-pass flag end where they should", name);
    }
}
