// n124-quad-group-counts: [[quadgroups_per_threadgroup]] and [[dispatch_quadgroups_per_threadgroup]], which Kepler's compiler plugin doesn't know, so functions
// that use them weren't built, like SpatialVarianceQuad of macOS's video processing. [[quadgroup_index_in_threadgroup]] was missing in functions that have all five
// SIMD-group attributes too. Fix: GeForceAIRCompat, NVAIR_QUAD_ARGUMENTS.
// Checks the four quad-group attributes, as uint and as ushort, alone and next to the five SIMD-group ones, against the size of the thread group and the place in it: in
// groups of one, two and three dimensions, whose size is no multiple of 4 or 32 too, and in the smaller groups at the edges of a grid. And builds SpatialVarianceQuad.
// Argument: GPU name (default: NVIDIA).
#import "repro.h"

static const char *const bug = "n124-quad-group-counts";
enum { Number, Count, FullCount, Place, Lane, Group, Groups, FullGroups, GroupSize, Threads, FullThreads, Index, Fields = 16 };
static const char *const kNames[] = {"quadgroup_index_in_threadgroup", "quadgroups_per_threadgroup", "dispatch_quadgroups_per_threadgroup", "thread_index_in_quadgroup"};
static const char *const kLibrary = "/System/Library/PrivateFrameworks/VideoProcessing.framework/Versions/A/Resources/ProcessAccelerate.metallib";

static NSString *source(BOOL withGroups, BOOL isShort) {
    NSString *const type = isShort ? @"ushort" : @"uint";
    NSString *const groups = [@"T lane [[thread_index_in_simdgroup]], T group [[simdgroup_index_in_threadgroup]], T groups [[simdgroups_per_threadgroup]],\n"
                               "    T fullGroups [[dispatch_simdgroups_per_threadgroup]], T size [[threads_per_simdgroup]], " stringByReplacingOccurrencesOfString:@"T " withString:[type stringByAppendingString:@" "]];
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void k(device uint *out [[buffer(0)]], constant uint3 &grid [[buffer(1)]], uint3 at [[thread_position_in_grid]], uint3 threads [[threads_per_threadgroup]],\n"
        "    uint3 full [[dispatch_threads_per_threadgroup]], uint index [[thread_index_in_threadgroup]], %@\n"
        "    %@ number [[quadgroup_index_in_threadgroup]], %@ count [[quadgroups_per_threadgroup]], %@ fullCount [[dispatch_quadgroups_per_threadgroup]], %@ place [[thread_index_in_quadgroup]]) {\n"
        "    device uint *o = out + ((at.z * grid.y + at.y) * grid.x + at.x) * 16;\n"
        "    o[0] = number; o[1] = count; o[2] = fullCount; o[3] = place; o[9] = threads.x * threads.y * threads.z; o[10] = full.x * full.y * full.z; o[11] = index;\n"
        "    %@\n}\n", withGroups ? groups : @"", type, type, type, type, withGroups ? @"o[4] = lane; o[5] = group; o[6] = groups; o[7] = fullGroups; o[8] = size;" : @""];
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *const name = dev.name.UTF8String;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    const MTLSize sizes[] = {{64, 1, 1}, {20, 1, 1}, {1, 1, 1}, {35, 1, 1}, {8, 8, 1}, {5, 3, 1}, {7, 3, 2}, {16, 16, 4}}, grid = {112, 48, 4};
    id<MTLBuffer> out = [dev newBufferWithLength:grid.width * grid.height * grid.depth * Fields * 4 options:0];
    const uint32_t gridWords[4] = {(uint32_t)grid.width, (uint32_t)grid.height, (uint32_t)grid.depth, 0};
    id<MTLBuffer> gridBuffer = [dev newBufferWithBytes:gridWords length:sizeof gridWords options:0];
    NSUInteger threads = 0, atEdges = 0, wrong = 0;
    NSMutableString *first = [NSMutableString string];
    for (int withGroups = 0; withGroups < 2; withGroups++) for (int isShort = 0; isShort < 2; isShort++) {
        NSString *why = nil;
        id<MTLComputePipelineState> pipeline = reproComputePipeline(dev, source(withGroups, isShort), nil, &why);
        if (!pipeline) return FAIL(bug, "%s: %s SIMD-group attributes: %s", name, withGroups ? "with" : "without", why.UTF8String);
        for (size_t s = 0; s < sizeof sizes / sizeof *sizes; s++) @autoreleasepool {
            const MTLSize size = sizes[s];
            if (size.width * size.height * size.depth > pipeline.maxTotalThreadsPerThreadgroup) continue;
            memset(out.contents, 0xee, out.length);
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
            [encoder setComputePipelineState:pipeline];
            [encoder setBuffer:out offset:0 atIndex:0];
            [encoder setBuffer:gridBuffer offset:0 atIndex:1];
            [encoder dispatchThreads:grid threadsPerThreadgroup:size];  // the last groups of a row, column and layer have fewer threads if the grid is no multiple
            [encoder endEncoding];
            if (!reproRun(commands)) return FAIL(bug, "%s: GPU error", name);
            const uint32_t (*r)[Fields] = out.contents;
            for (NSUInteger i = 0; i < grid.width * grid.height * grid.depth; i++) {
                const uint32_t *o = r[i], full = (uint32_t)(size.width * size.height * size.depth);
                const NSUInteger x = i % grid.width, y = i / grid.width % grid.height, z = i / grid.width / grid.height;
                const NSUInteger w = MIN(size.width, grid.width - x / size.width * size.width), h = MIN(size.height, grid.height - y / size.height * size.height),
                                 d = MIN(size.depth, grid.depth - z / size.depth * size.depth);
                const uint32_t here = (uint32_t)(w * h * d);
                uint32_t want[4] = {o[Index] / 4, (here + 3) / 4, (full + 3) / 4, o[Index] % 4};
                if (withGroups) want[Number] = o[Group] * (o[GroupSize] / 4) + o[Lane] / 4, want[Place] = o[Lane] % 4;
                threads++;
                atEdges += here != full;
                int bad = o[Threads] != here || o[FullThreads] != full ? 4 : -1;
                for (int k = 0; bad < 0 && k < 4; k++) if (o[k] != want[k]) bad = k;
                if (bad < 0 || wrong++) continue;
                if (bad == 4) [first appendFormat:@"groups of %lux%lux%lu: the group's own size is %u (full %u) instead of %u (%u)", (unsigned long)size.width, (unsigned long)size.height, (unsigned long)size.depth, o[Threads], o[FullThreads], here, full];
                else [first appendFormat:@"groups of %lux%lux%lu, thread %lu,%lu,%lu: %s is %u instead of %u (%s, %s SIMD-group attributes)", (unsigned long)size.width, (unsigned long)size.height, (unsigned long)size.depth,
                                         (unsigned long)x, (unsigned long)y, (unsigned long)z, kNames[bad], o[bad], want[bad], isShort ? "ushort" : "uint", withGroups ? "with the" : "without"];
            }
        }
    }
    if (wrong) return FAIL(bug, "%s: %lu of %lu threads have a wrong quad-group attribute; first: %s", name, (unsigned long)wrong, (unsigned long)threads, first.UTF8String);
    if (!atEdges) return FAIL(bug, "%s: no smaller group was seen", name);
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(kLibrary)] error:nil];
    id<MTLFunction> function = [library newFunctionWithName:@"SpatialVarianceQuad"];
    if (function && ![dev newComputePipelineStateWithFunction:function error:&error]) return FAIL(bug, "%s: macOS's SpatialVarianceQuad: %s", name, error.localizedDescription.UTF8String);
    return PASS(bug, "%s: %lu threads, %lu of them in smaller groups at an edge, have the right quad-group attributes%s", name, (unsigned long)threads, (unsigned long)atEdges,
                function ? ", and macOS's SpatialVarianceQuad builds" : "");
}}
