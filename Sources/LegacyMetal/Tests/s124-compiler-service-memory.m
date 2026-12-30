// s124-compiler-service-memory: a kernel with thousands of buffer reads couldn't be built, and smaller ones crashed the compiler service now and
// then: when that process crosses its soft memory limit (100 MB on macOS 15), the kernel clears the vector registers of the thread that does it, in
// the middle of whatever it copies. Fix: Common/MemoryLimit.h crosses it at a harmless moment (LEGACY_METAL_MEMORY_LIMIT, in the service).
// Checks: a kernel with READS (5000) reads builds and sums right. Compiled in the test's own process it has no such limit and passes.
// Argument: GPU name (default: NVIDIA).
#import "repro.h"

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s124-compiler-service-memory";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    const int reads = getenv("READS") ? atoi(getenv("READS")) : 5000;
    NSMutableString *source = [reproUniqueComment() mutableCopy];
    [source appendString:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void f(device const float *a [[buffer(0)]], device const float *b [[buffer(1)]], device float *o [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n    float s = 0;\n"];
    for (int i = 0; i < reads / 2; i++) [source appendFormat:@"    s += a[%d]; s += b[%d] * %d.0f;\n", 2 * i, 2 * i, i % 7 + 1];
    [source appendString:@"    o[i] = s;\n}\n"];
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.fastMathEnabled = NO;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:options error:&error];
    if (!library) return FAIL(bug, "%s: library: %s", name, error.localizedDescription.UTF8String);
    NSDate *start = [NSDate date];
    id<MTLComputePipelineState> pipeline = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"f"] error:&error];
    const double seconds = -start.timeIntervalSinceNow;
    if (!pipeline) return FAIL(bug, "%s: %d reads, after %.0f s: %s", name, reads, seconds, error.localizedDescription.UTF8String);
    float *values = calloc(reads, sizeof(float)), want = 0;
    for (int i = 0; i < reads / 2; i++) values[2 * i] = i % 13, want += values[2 * i], want += values[2 * i] * (i % 7 + 1);
    id<MTLBuffer> in = [dev newBufferWithBytes:values length:reads * sizeof(float) options:MTLResourceStorageModeShared], out = [dev newBufferWithLength:4 options:MTLResourceStorageModeShared];
    free(values);
    id<MTLCommandBuffer> commands = [[dev newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:in offset:0 atIndex:0];
    [encoder setBuffer:in offset:0 atIndex:1];
    [encoder setBuffer:out offset:0 atIndex:2];
    [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [encoder endEncoding];
    if (!reproRun(commands)) return FAIL(bug, "%s: command buffer failed", name);
    const float got = *(float *)out.contents;
    if (got != want) return FAIL(bug, "%s: %d reads sum to %g instead of %g", name, reads, got, want);
    return PASS(bug, "%s: a kernel with %d buffer reads built in %.1f s and sums right", name, reads, seconds);
} }
