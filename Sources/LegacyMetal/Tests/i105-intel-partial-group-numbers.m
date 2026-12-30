// i105-intel-partial-group-numbers: with dispatchThreads: and a grid that the groups don't fill, [[threadgroup_position_in_grid]]
// must go on counting in the partial groups at the grid's far edges. The driver runs those as walks of their own, which counted
// from 0 again: thread 12 of 13 in groups of 4 was in group 0, not 3. Fix: IntelTextureAtomics INTEL_PARTIAL_GROUP_FIX.
// Checks: 4 kernels that use the group number on 7 grids, vs the CPU. Argument: GPU name.
#import "repro.h"

static const char *const bug = "i105-intel-partial-group-numbers";
enum { kMaxThreads = 256 };
typedef struct { NSUInteger x, y, z; } Extent;
typedef struct { Extent threads, group; bool wholeGroups; } Grid;  // wholeGroups: dispatchThreadgroups:
static const Grid kGrids[] = {
    {{256, 1, 1}, {32, 1, 1}, false}, {{100, 1, 1}, {32, 1, 1}, false}, {{13, 7, 1}, {4, 4, 1}, false}, {{5, 6, 7}, {2, 4, 3}, false},
    {{1, 1, 1}, {8, 8, 1}, false},    {{17, 3, 2}, {16, 1, 1}, false},  {{12, 4, 2}, {4, 2, 1}, true},
};
enum { kGridCount = sizeof kGrids / sizeof *kGrids };

static uint32_t numbered(uint32_t x, uint32_t y, uint32_t z) { return (x | y << 8 | z << 16) + 1; }
static NSUInteger groupsAlong(NSUInteger threads, NSUInteger group) { return (threads + group - 1) / group; }

// What each kernel leaves in the buffer
static void numberPerThread(const Grid *grid, uint32_t *want) {
    const Extent n = grid->threads, g = grid->group;
    for (NSUInteger z = 0; z < n.z; z++) for (NSUInteger y = 0; y < n.y; y++) for (NSUInteger x = 0; x < n.x; x++)
        want[x + n.x * (y + n.y * z)] = numbered((uint32_t)(x / g.x), (uint32_t)(y / g.y), (uint32_t)(z / g.z));
}
static void threadsPerGroup(const Grid *grid, uint32_t *want) {
    const Extent n = grid->threads, g = grid->group;
    const NSUInteger across = groupsAlong(n.x, g.x), down = groupsAlong(n.y, g.y);
    for (NSUInteger z = 0; z < n.z; z++) for (NSUInteger y = 0; y < n.y; y++) for (NSUInteger x = 0; x < n.x; x++)
        want[x / g.x + across * (y / g.y + down * (z / g.z))]++;
}
typedef struct { const char *name, *arguments, *body; void (*want)(const Grid *grid, uint32_t *want); } Kernel;
static const Kernel kKernels[] = {
    {"the number per thread", "uint3 group [[threadgroup_position_in_grid]], uint3 t [[thread_position_in_grid]]",
     "out[t.x + n.threads.x * (t.y + n.threads.y * t.z)] = numbered(group);", numberPerThread},
    {"a ushort3 number", "ushort3 group [[threadgroup_position_in_grid]], ushort3 t [[thread_position_in_grid]]",
     "out[t.x + n.threads.x * (t.y + n.threads.y * t.z)] = numbered(uint3(group));", numberPerThread},
    {"the number beside the sizes", "uint3 group [[threadgroup_position_in_grid]], uint3 t [[thread_position_in_grid]], uint3 size [[threads_per_threadgroup]], "
     "uint3 full [[dispatch_threads_per_threadgroup]], uint3 local [[thread_position_in_threadgroup]], uint3 groups [[threadgroups_per_grid]]",
     "bool right = all(group * full + local == t) && all(local < size) && all(group < groups); out[t.x + n.threads.x * (t.y + n.threads.y * t.z)] = right ? numbered(group) : 0;", numberPerThread},
    {"the number alone", "uint3 group [[threadgroup_position_in_grid]]",
     "atomic_fetch_add_explicit((device atomic_uint *)out + group.x + n.groups.x * (group.y + n.groups.y * group.z), 1, memory_order_relaxed);", threadsPerGroup},
};
enum { kKernelCount = sizeof kKernels / sizeof *kKernels };

static id<MTLComputePipelineState> makePipeline(id<MTLDevice> dev, const Kernel *kernel, NSError **err) {
    NSString *source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct Counts { packed_uint3 threads, groups; };\n"
        "static uint numbered(uint3 group) { return (group.x | group.y << 8 | group.z << 16) + 1; }\n"
        "kernel void k(%s, device uint *out [[buffer(0)]], constant Counts &n [[buffer(1)]]) { %s }\n", reproUniqueComment(), kernel->arguments, kernel->body];
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:err];
    return library ? [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:err] : nil;
}
static bool dispatch(id<MTLCommandQueue> queue, id<MTLComputePipelineState> pipeline, const Grid *grid, id<MTLBuffer> out) {
    const Extent n = grid->threads, g = grid->group;
    const MTLSize group = MTLSizeMake(g.x, g.y, g.z), groups = MTLSizeMake(groupsAlong(n.x, g.x), groupsAlong(n.y, g.y), groupsAlong(n.z, g.z));
    const uint32_t counts[6] = {(uint32_t)n.x, (uint32_t)n.y, (uint32_t)n.z, (uint32_t)groups.width, (uint32_t)groups.height, (uint32_t)groups.depth};
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:out offset:0 atIndex:0];
    [encoder setBytes:counts length:sizeof counts atIndex:1];
    if (grid->wholeGroups) [encoder dispatchThreadgroups:groups threadsPerThreadgroup:group];
    else [encoder dispatchThreads:MTLSizeMake(n.x, n.y, n.z) threadsPerThreadgroup:group];
    [encoder endEncoding];
    return reproRun(cb);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> out = [dev newBufferWithLength:kMaxThreads * 4 options:0];
        int failed = 0;
        NSString *first = nil;
        for (const Kernel *kernel = kKernels; kernel < kKernels + kKernelCount; kernel++) {
            NSError *err = nil;
            id<MTLComputePipelineState> pipeline = makePipeline(dev, kernel, &err);
            if (!pipeline) return FAIL(bug, "%s: %s: %s", name, kernel->name, err.localizedDescription.UTF8String);
            for (const Grid *grid = kGrids; grid < kGrids + kGridCount; grid++) {
                uint32_t want[kMaxThreads] = {0};
                kernel->want(grid, want);
                memset(out.contents, 0, out.length);
                if (!dispatch(queue, pipeline, grid, out)) return FAIL(bug, "%s: %s: the command buffer failed", name, kernel->name);
                const uint32_t *got = out.contents;
                int wrong = 0, at = 0;
                for (int i = 0; i < kMaxThreads; i++)
                    if (got[i] != want[i] && !wrong++) at = i;
                if (wrong && !failed++)
                    first = [NSString stringWithFormat:@"%s, %lux%lux%lu threads in groups of %lux%lux%lu: %d wrong, at %d 0x%x, want 0x%x", kernel->name,
                             grid->threads.x, grid->threads.y, grid->threads.z, grid->group.x, grid->group.y, grid->group.z, wrong, at, got[at], want[at]];
            }
        }
        if (failed) return FAIL(bug, "%s: %d of %d dispatches wrong, first %s", name, failed, kKernelCount * kGridCount, first.UTF8String);
        return PASS(bug, "%s: partial groups are numbered right in %d dispatches", name, kKernelCount * kGridCount);
    }
}
