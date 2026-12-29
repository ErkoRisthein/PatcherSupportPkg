// s102-intel-encoder-state-threads: on Ivy Bridge LegacyMetalCompat keeps what each encoder has bound, to bind what its argument buffers
// refer to and to put back what the app had bound there. Each thread remembers its last encoder's: a new encoder at an old one's
// address, or one that moved to another thread, must not get the old one's.
// Checks: encoders made on one thread and used and freed on four, two at a time by turns, for 6 s; every result right. Argument: GPU name.
#import "repro.h"

static NSString *const source =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct Bindings { device uint *out [[id(0)]]; const device uint *in [[id(1)]]; };\n"
    "kernel void referred(constant Bindings &b [[buffer(0)]], constant uint &added [[buffer(1)]]) { b.out[0] = b.in[0] + added; }\n"
    "kernel void bound(device uint *out [[buffer(30)]], const device uint *in [[buffer(29)]], constant uint &added [[buffer(1)]]) {\n"
    "    out[1] = in[0] * 3 + added;\n"
    "}\n";
enum { kThreads = 4, kEncoders = 2 };

typedef struct {
    id<MTLCommandBuffer> commandBuffer;
    id<MTLComputeCommandEncoder> encoder;
    id<MTLBuffer> arguments, in, out;
    uint32_t value, added;
} Work;

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "s102-intel-encoder-state-threads";
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *error = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error];
        if (!lib) return FAIL(bug, "%s: library: %s", name, error.localizedDescription.UTF8String);
        id<MTLFunction> function = [lib newFunctionWithName:@"referred"];
        id<MTLComputePipelineState> referred = [dev newComputePipelineStateWithFunction:function error:&error];
        id<MTLComputePipelineState> bound = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"bound"] error:&error];
        if (!referred || !bound) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);
        id<MTLArgumentEncoder> argumentEncoder = [function newArgumentEncoderWithBufferIndex:0];
        id<MTLCommandQueue> queue = [dev newCommandQueueWithMaxCommandBufferCount:64];

        Work work[kThreads][kEncoders];
        for (int t = 0; t < kThreads; t++)
            for (int e = 0; e < kEncoders; e++) {
                Work *w = &work[t][e];
                w->arguments = [dev newBufferWithLength:MAX(argumentEncoder.encodedLength, 256ul) options:MTLResourceStorageModeShared];
                w->in = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
                w->out = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
                [argumentEncoder setArgumentBuffer:w->arguments offset:0];
                [argumentEncoder setBuffer:w->out offset:0 atIndex:0];
                [argumentEncoder setBuffer:w->in offset:0 atIndex:1];
            }
        Work(*shared)[kEncoders] = work;
        unsigned rounds = 0;
        for (CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 6; CFAbsoluteTimeGetCurrent() < end; rounds++) @autoreleasepool {
            for (int t = 0; t < kThreads; t++)
                for (int e = 0; e < kEncoders; e++) {
                    Work *w = &work[t][e];
                    w->value = rounds * 64 + (uint32_t)(t * kEncoders + e);
                    w->added = 7 * w->value + 1;
                    *(uint32_t *)w->in.contents = w->value;
                    memset(w->out.contents, 0, 8);
                    w->commandBuffer = [queue commandBuffer];
                    w->encoder = [w->commandBuffer computeCommandEncoder];
                }
            dispatch_apply(kThreads, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t t) {
                @autoreleasepool {
                    Work *w = shared[t];
                    const MTLSize one = MTLSizeMake(1, 1, 1);
                    // by turns: the app's own buffers go to indices that the first pipeline's references borrow
                    for (int e = 0; e < kEncoders; e++) {
                        [w[e].encoder setBuffer:w[e].out offset:0 atIndex:30];
                        [w[e].encoder setBuffer:w[e].in offset:0 atIndex:29];
                    }
                    for (int e = 0; e < kEncoders; e++) {
                        [w[e].encoder setComputePipelineState:referred];
                        [w[e].encoder setBuffer:w[e].arguments offset:0 atIndex:0];
                        [w[e].encoder useResource:w[e].in usage:MTLResourceUsageRead];
                        [w[e].encoder useResource:w[e].out usage:MTLResourceUsageRead | MTLResourceUsageWrite];
                    }
                    for (int e = 0; e < kEncoders; e++) {
                        [w[e].encoder setBytes:&w[e].added length:4 atIndex:1];
                        [w[e].encoder dispatchThreadgroups:one threadsPerThreadgroup:one];
                    }
                    for (int e = 0; e < kEncoders; e++) {
                        [w[e].encoder setComputePipelineState:bound];
                        [w[e].encoder dispatchThreadgroups:one threadsPerThreadgroup:one];
                        [w[e].encoder endEncoding];
                        w[e].encoder = nil;
                        [w[e].commandBuffer commit];
                    }
                }
            });
            for (int t = 0; t < kThreads; t++)
                for (int e = 0; e < kEncoders; e++) {
                    Work *w = &work[t][e];
                    [w->commandBuffer waitUntilCompleted];
                    if (w->commandBuffer.error) return FAIL(bug, "%s: round %u: %s", name, rounds, w->commandBuffer.error.localizedDescription.UTF8String);
                    w->commandBuffer = nil;
                    const uint32_t *got = w->out.contents, want[2] = {w->value + w->added, w->value * 3 + w->added};
                    if (got[0] != want[0] || got[1] != want[1])
                        return FAIL(bug, "%s: round %u, thread %d, encoder %d: %u and %u, want %u and %u", name, rounds, t, e, got[0], got[1], want[0], want[1]);
                }
        }
        return PASS(bug, "%s: %u rounds of %d encoders, each used on another thread than it was made on: every result right", name, rounds, kThreads * kEncoders);
    }
}
