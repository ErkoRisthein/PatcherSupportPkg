// s100-intel-compute-heap-use: useHeap: and useHeaps:count: on a compute encoder must work, as on a render encoder; the
// Haswell and Ivy Bridge drivers don't have them, so the app ended. Fix: LegacyMetalCompat, NewerEncoderCalls.m.
// Checks: a kernel copies a heap's buffer, bound directly and through an argument buffer. Argument: GPU name.
#import "repro.h"

static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Bindings { const device uint *from [[id(0)]]; };\n"
    "kernel void direct(const device uint *from [[buffer(0)]], device uint *to [[buffer(1)]], uint i [[thread_position_in_grid]]) { to[i] = from[i]; }\n"
    "kernel void indirect(constant Bindings &b [[buffer(0)]], device uint *to [[buffer(1)]], uint i [[thread_position_in_grid]]) { to[i] = b.from[i]; }\n";
enum { kCount = 64 };

static uint32_t wanted(uint32_t i, BOOL indirect) { return i * 3 + (indirect ? 1000 : 1); }

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s100-intel-compute-heap-use";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error];
    if (!library) return FAIL(bug, "%s: library: %s", name, error.localizedDescription.UTF8String);
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.size = 1 << 16;
    hd.storageMode = MTLStorageModePrivate;
    hd.hazardTrackingMode = MTLHazardTrackingModeTracked;
    id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
    if (!heap) return SKIP(bug, "%s has no heaps", name);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    for (int indirect = 0; indirect < 2; indirect++) for (int several = 0; several < 2; several++) {
        const NSUInteger length = kCount * sizeof(uint32_t);
        id<MTLFunction> function = [library newFunctionWithName:indirect ? @"indirect" : @"direct"];
        id<MTLComputePipelineState> pipeline = [dev newComputePipelineStateWithFunction:function error:&error];
        if (!pipeline) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);
        id<MTLBuffer> values = [dev newBufferWithLength:length options:0], result = [dev newBufferWithLength:length options:0];
        for (uint32_t i = 0; i < kCount; i++) ((uint32_t *)values.contents)[i] = wanted(i, indirect);
        id<MTLBuffer> inHeap = [heap newBufferWithLength:length options:MTLResourceStorageModePrivate], arguments = nil;
        if (indirect) {
            id<MTLArgumentEncoder> encoder = [function newArgumentEncoderWithBufferIndex:0];
            arguments = [dev newBufferWithLength:encoder.encodedLength options:0];
            [encoder setArgumentBuffer:arguments offset:0];
            [encoder setBuffer:inHeap offset:0 atIndex:0];
        }
        id<MTLCommandBuffer> upload = [queue commandBuffer], work = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [upload blitCommandEncoder];
        [blit copyFromBuffer:values sourceOffset:0 toBuffer:inHeap destinationOffset:0 size:length];
        [blit endEncoding];
        [upload commit];
        id<MTLComputeCommandEncoder> compute = [work computeCommandEncoder];
        @try {
            const id<MTLHeap> list[] = {heap};
            if (several) [compute useHeaps:list count:1];
            else [compute useHeap:heap];
        } @catch (NSException *e) {
            [compute endEncoding];
            return FAIL(bug, "%s: %s", name, e.reason.UTF8String);
        }
        [compute setComputePipelineState:pipeline];
        [compute setBuffer:indirect ? arguments : inHeap offset:0 atIndex:0];
        [compute setBuffer:result offset:0 atIndex:1];
        [compute dispatchThreadgroups:MTLSizeMake(kCount, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [compute endEncoding];
        [work commit];
        [work waitUntilCompleted];
        if (work.error) return FAIL(bug, "%s: %s", name, work.error.localizedDescription.UTF8String);
        for (uint32_t i = 0; i < kCount; i++) {
            uint32_t got = ((uint32_t *)result.contents)[i];
            if (got != wanted(i, indirect))
                return FAIL(bug, "%s: %s, value %u is %u, want %u", name, indirect ? "through an argument buffer" : "bound directly", i, got, wanted(i, indirect));
        }
    }
    return PASS(bug, "%s: kernels read a heap's buffer after useHeap: and useHeaps:count:, bound directly and through an argument buffer", name);
} }
