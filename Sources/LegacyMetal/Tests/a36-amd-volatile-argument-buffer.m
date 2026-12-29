// a36-amd-volatile-argument-buffer: a kernel with an argument buffer and a volatile variable must compile; WebKit's WebGPU guards every
// loop with one. OCLP 3.0.0's wrapper around the AMD compiler rewrote it into bitcode the compiler can't parse.
// Fix: tools/pass_bitcode_through.py. Checks: WebKit's loop, its buffer and length in an argument buffer. Argument: GPU name.
#import "repro.h"

static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Bindings { device array<uint, 1> &sums [[id(0)]]; uint length [[id(1)]]; };\n"
    "kernel void k(uint i [[thread_position_in_grid]], constant Bindings &bindings [[buffer(0)]]) {\n"
    "    uint sum = 0;\n"
    "    { volatile uint rounds = 0; if (!rounds) for (uint k = 0; k <= i; k++) { if (++rounds == 4294967295u) break; { sum += k + 1; } } }\n"
    "    bindings.sums[min(i, bindings.length / 4 - 1)] = sum;\n"
    "}\n";

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a36-amd-volatile-argument-buffer";
    enum { Threads = 64 };
    id<MTLDevice> device = reproDevice(argc, argv, "AMD");
    if (!device) return SKIP(bug, "no such GPU");
    const char *name = device.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:[kSource stringByAppendingString:reproUniqueComment()] options:nil error:&error];
    id<MTLFunction> function = [library newFunctionWithName:@"k"];
    id<MTLComputePipelineState> pipeline = function ? [device newComputePipelineStateWithFunction:function error:&error] : nil;
    if (!pipeline) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);
    id<MTLArgumentEncoder> bindings = [function newArgumentEncoderWithBufferIndex:0];
    id<MTLBuffer> arguments = [device newBufferWithLength:bindings.encodedLength options:MTLResourceStorageModeShared];
    id<MTLBuffer> sums = [device newBufferWithLength:Threads * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    [bindings setArgumentBuffer:arguments offset:0];
    [bindings setBuffer:sums offset:0 atIndex:0];
    *(uint32_t *)[bindings constantDataAtIndex:1] = (uint32_t)sums.length;
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:arguments offset:0 atIndex:0];
    [encoder useResource:sums usage:MTLResourceUsageWrite];
    [encoder dispatchThreadgroups:MTLSizeMake(Threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [encoder endEncoding];
    if (!reproRun(commands)) return FAIL(bug, "%s: command buffer failed", name);
    const uint32_t *got = sums.contents;
    for (uint32_t i = 0; i < Threads; i++)
        if (got[i] != (i + 1) * (i + 2) / 2) return FAIL(bug, "%s: thread %u: %u, want %u", name, i, got[i], (i + 1) * (i + 2) / 2);
    return PASS(bug, "%s: a kernel with an argument buffer and WebKit's loop guard compiles and adds up right", name);
}}
