// i94-intel-simd-groups: SIMD-group functions must build, and their answers must fit together, whatever size the groups have. The
// plugins crash on all but the broadcast and shuffles by index. MoltenVK 1.4.0 and 1.4.1 offer Vulkan's subgroups even so, and
// Godot's Forward+ renderer takes them. Fix: IntelTextureAtomics INTEL_SIMD_GROUP_FIX (each thread is a group of its own).
// Checks, in a kernel of 64 threads: totals that the first thread of each group adds up from its group's sum, minimum, maximum, or
// and xor; ballots, votes, prefix sums and products and shuffles against each other; that no two threads have the same place; and a
// loop that takes one value of simd_broadcast_first at a time. In a fragment function: the same loop, and that only the pixels
// drawn count as threads that aren't helpers. Argument: GPU name.
#import "repro.h"

static const char *const bug = "i94-intel-simd-groups";
enum { Threads = 64, Side = 16, Values = 5 };
enum { Sum, Count, Maximum, Minimum, Or, Xor, TakenInTurn, Real, Totals };
static const char *const kTotalNames[Totals] = {"sum", "number of threads", "maximum", "minimum", "or", "xor", "sum of values taken in turn", "sum of floats"};
enum { Ballots, Votes, Prefixes, Products, Fills, Rotations, Places, Mistakes };
static const char *const kMistakeNames[Mistakes] = {"ballots", "votes", "prefix sums", "prefix products", "shuffles with fill", "rotations", "places"};

// Apple offers this from the Apple8 family on, so not on the GPUs of Intel Macs, and AMD's compiler doesn't know it. The Intel fix covers it.
static const char *const kFillsAreWrong = "simd_shuffle_and_fill_up(x, y, ushort(1)) != (lane ? x - 7 : y + (size - 1) * 7) || simd_shuffle_and_fill_up(x, y, ushort(0)) != x || simd_shuffle_and_fill_down(x, y, ushort(1)) != (lane + 1 < size ? x + 7 : y - (size - 1) * 7)";

static NSString *source(bool checksFills) {
    return [NSString stringWithFormat:@"#include <metal_stdlib>\n#include <metal_simdgroup>\nusing namespace metal;\n"
        "static uint bits(simd_vote vote) { return popcount(uint2(as_type<uint2>((simd_vote::vote_t)vote))).x + popcount(uint2(as_type<uint2>((simd_vote::vote_t)vote))).y; }\n"
        "static uint inTurn(uint value) { for (int round = 0; round < 64; round++) { uint next = simd_broadcast_first(value); if (next == value) return next; } return 1000000; }\n"
        "kernel void k(uint i [[thread_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]], uint size [[threads_per_simdgroup]], uint group [[simdgroup_index_in_threadgroup]],\n"
        "              device atomic_uint *totals [[buffer(0)]], device atomic_uint *mistakes [[buffer(1)]], device atomic_uint *places [[buffer(2)]]) {\n"
        "    uint x = i * 7 + 3, y = x + 1000; uint sum = simd_sum(x), count = simd_sum(1u), high = simd_max(x), low = simd_min(x), any = simd_or(1u << (i %% 32)), odd = simd_xor(x); float real = simd_sum(float2(x, 1)).x;\n"
        "    if (simd_is_first()) {\n"
        "        atomic_fetch_add_explicit(totals + %d, sum, memory_order_relaxed); atomic_fetch_add_explicit(totals + %d, count, memory_order_relaxed); atomic_fetch_max_explicit(totals + %d, high, memory_order_relaxed); atomic_fetch_min_explicit(totals + %d, low, memory_order_relaxed);\n"
        "        atomic_fetch_or_explicit(totals + %d, any, memory_order_relaxed); atomic_fetch_xor_explicit(totals + %d, odd, memory_order_relaxed); atomic_fetch_add_explicit(totals + %d, uint(real), memory_order_relaxed); }\n"
        "    atomic_fetch_add_explicit(totals + %d, inTurn(x %% %d), memory_order_relaxed);\n"
        "    bool wrong[%d] = {bits(simd_ballot(true)) != count || bits(simd_active_threads_mask()) != count || bits(simd_ballot(x & 1)) != simd_sum(x & 1),\n"
        "        simd_all(x > 0) != true || simd_any(x == low) != true || simd_all(x == low) != (low == high) || simd_ballot(x > 0).all() != true || simd_ballot(x == 0).any() != false,\n"
        "        simd_prefix_inclusive_sum(x) - simd_prefix_exclusive_sum(x) != x || simd_prefix_exclusive_sum(half2(1)).y != half(simd_prefix_inclusive_sum(1u) - 1),\n"
        "        simd_prefix_inclusive_product(1u + (lane & 1)) != simd_prefix_exclusive_product(1u + (lane & 1)) * (1 + (lane & 1)) || simd_product(2.0f) != exp2(float(count)),\n"
        "        %s,\n"
        "        simd_shuffle_rotate_up(x, ushort(1)) != (lane ? x - 7 : x + (size - 1) * 7) || simd_shuffle_rotate_down(x, ushort(1)) != (lane + 1 < size ? x + 7 : x - (size - 1) * 7), lane >= size || group * size + lane >= %d};\n"
        "    for (int n = 0; n < %d; n++) if (wrong[n]) atomic_fetch_add_explicit(mistakes + n, 1, memory_order_relaxed);\n"
        "    if (!wrong[%d]) atomic_fetch_add_explicit(places + group * size + lane, 1, memory_order_relaxed); }\n"
        "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 1 : -1, i == 2 ? 1 : -1, %u * 1e-12, 1); }\n"
        "fragment float4 f(float4 p [[position]], device atomic_uint *drawn [[buffer(0)]]) { uint x = uint(p.x) + uint(p.y) * %d; if (!simd_is_helper_thread()) atomic_fetch_add_explicit(drawn, 1, memory_order_relaxed); return float4(inTurn(x %% %d) + 1); }",
        Sum, Count, Maximum, Minimum, Or, Xor, Real, TakenInTurn, Values, Mistakes, checksFills ? kFillsAreWrong : "false", Threads, Mistakes, Places, arc4random() >> 8, Side, Values];  // a new shader for each run, not a cached one
}

static NSString *kernelFault(id<MTLDevice> dev, id<MTLLibrary> lib) {
    NSError *error = nil;
    id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&error];
    if (!ps) return [@"no kernel pipeline: " stringByAppendingString:error.localizedDescription];
    id<MTLBuffer> totals = [dev newBufferWithLength:Totals * 4 options:0], mistakes = [dev newBufferWithLength:Mistakes * 4 options:0], places = [dev newBufferWithLength:Threads * 4 options:0];
    ((uint32_t *)totals.contents)[Minimum] = UINT32_MAX;
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:ps];
    [ce setBuffer:totals offset:0 atIndex:0]; [ce setBuffer:mistakes offset:0 atIndex:1]; [ce setBuffer:places offset:0 atIndex:2];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(Threads, 1, 1)];
    [ce endEncoding];
    if (!reproRun(cb)) return [NSString stringWithFormat:@"the kernel failed: %@", cb.error.localizedDescription];
    uint32_t want[Totals] = {[Count] = Threads, [Minimum] = UINT32_MAX};
    for (uint32_t i = 0; i < Threads; i++) {
        const uint32_t x = i * 7 + 3;
        want[Sum] += x; want[Real] += x; want[Maximum] = MAX(want[Maximum], x); want[Minimum] = MIN(want[Minimum], x);
        want[Or] |= 1u << (i % 32); want[Xor] ^= x; want[TakenInTurn] += x % Values;
    }
    for (int n = 0; n < Totals; n++) {
        const uint32_t got = ((uint32_t *)totals.contents)[n];
        if (got != want[n]) return [NSString stringWithFormat:@"the %s is %u, want %u", kTotalNames[n], got, want[n]];
    }
    for (int n = 0; n < Mistakes; n++)
        if (((uint32_t *)mistakes.contents)[n]) return [NSString stringWithFormat:@"%s wrong in %u of %d threads", kMistakeNames[n], ((uint32_t *)mistakes.contents)[n], Threads];
    for (int n = 0; n < Threads; n++)
        if (((uint32_t *)places.contents)[n] != 1) return [NSString stringWithFormat:@"%u threads in place %d of the threadgroup", ((uint32_t *)places.contents)[n], n];
    return nil;
}

static NSString *drawingFault(id<MTLDevice> dev, id<MTLLibrary> lib) {
    NSError *error = nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"v"];
    pd.fragmentFunction = [lib newFunctionWithName:@"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&error];
    if (!ps) return [@"no render pipeline: " stringByAppendingString:error.localizedDescription];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:Side height:Side mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModeManaged;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLBuffer> counted = [dev newBufferWithLength:4 options:0];
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:pass];
    [re setRenderPipelineState:ps];
    [re setFragmentBuffer:counted offset:0 atIndex:0];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be synchronizeResource:target];
    [be endEncoding];
    if (!reproRun(cb)) return [NSString stringWithFormat:@"the draw failed: %@", cb.error.localizedDescription];
    float pixels[Side * Side];
    [target getBytes:pixels bytesPerRow:Side * 4 fromRegion:MTLRegionMake2D(0, 0, Side, Side) mipmapLevel:0];
    uint32_t drawn = 0;
    for (int i = 0; i < Side * Side; i++) {
        if (!pixels[i]) continue;
        drawn++;
        if (pixels[i] != i % Values + 1) return [NSString stringWithFormat:@"pixel (%d, %d) is %g, want %d", i % Side, i / Side, pixels[i], i % Values + 1];
    }
    const uint32_t threads = *(uint32_t *)counted.contents;
    return drawn && threads == drawn ? nil : [NSString stringWithFormat:@"%u threads that aren't helpers, want the %u pixels drawn", threads, drawn];
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    NSError *error = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:source([dev.name containsString:@"Intel"]) options:nil error:&error];
    if (!lib) return FAIL(bug, "%s: no library: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
    NSString *fault = kernelFault(dev, lib) ?: drawingFault(dev, lib);
    if (fault) return FAIL(bug, "%s: %s", dev.name.UTF8String, fault.UTF8String);
    return PASS(bug, "%s: sums, ballots, votes, prefixes and shuffles of SIMD groups fit together, in a kernel and in a fragment function", dev.name.UTF8String);
}}
