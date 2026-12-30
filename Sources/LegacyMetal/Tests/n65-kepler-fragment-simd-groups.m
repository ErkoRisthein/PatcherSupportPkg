// n65-kepler-fragment-simd-groups: SIMD-group reductions, ballots, votes and broadcast_first in fragment functions, as in Godot's
// Forward+ shaders. The Kepler plugin has none of them: the pipeline fails or the compiler service crashes. Metal doesn't say which
// fragments form a group, so the checks are that all functions agree on one: each fragment counts what doesn't hold, the first ones of
// all groups together cover every fragment once, and bits collected with simd_or and written by the first are complete.
// Fix: GeForceAIRCompat, nvair.cpp NVAIR_FRAGMENT_GROUPS_FIX. Argument: GPU name.
#import "repro.h"

enum { kSize = 64, kChecks = 16 };
static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
    "#define CHECK(n, ok) if (!(ok)) atomic_fetch_add_explicit(&wrong[n], 1, memory_order_relaxed)\n"
    "fragment float4 f(float4 p [[position]], uint lane [[thread_index_in_simdgroup]], uint size [[threads_per_simdgroup]],\n"
    "                  device atomic_uint *wrong [[buffer(0)]], device atomic_uint *sums [[buffer(1)]], device atomic_uint *bits [[buffer(2)]]) {\n"
    "    uint2 at = uint2(p.xy); uint x = at.x * 7919u ^ at.y * 104729u; float r = float(x % 1000u) + 1.0; ushort s = ushort(x); int n = int(x) - 50000;\n"
    "    uint first = simd_broadcast_first(x), count = simd_sum(1u), before = simd_prefix_exclusive_sum(1u);\n"
    "    ulong active = ulong(simd_vote::vote_t(simd_active_threads_mask())), odd = ulong(simd_vote::vote_t(simd_ballot((x & 1u) != 0u)));\n"
    "    CHECK(0, simd_min(x) <= x && simd_max(x) >= x && simd_min(n) <= n && simd_max(n) >= n);\n"
    "    CHECK(1, (simd_or(x) & x) == x && (simd_and(x) & ~x) == 0u && (simd_or(uint2(x, ~x)).y & ~x) == ~x);\n"
    "    CHECK(2, simd_min(first) == simd_max(first) && simd_min(x) <= first && first <= simd_max(x));\n"
    "    CHECK(3, popcount(uint2(as_type<uint2>(active))).x + popcount(as_type<uint2>(active)).y == count && (active >> lane & 1ul) == 1ul);\n"
    "    CHECK(4, (odd >> lane & 1ul) == (x & 1u) && (odd & ~active) == 0ul);\n"
    "    CHECK(5, lane < size && count <= size && before < count && simd_prefix_inclusive_sum(1u) == before + 1u);\n"
    "    CHECK(6, simd_is_first() == (before == 0u) && (!simd_is_first() || first == x));\n"
    "    CHECK(7, simd_all(x >= simd_min(x)) && simd_any(x == simd_max(x)) && !simd_any(x < simd_min(x)));\n"
    "    CHECK(8, simd_min(r) <= r && simd_max(r) >= r && simd_sum(r) >= r && simd_product(1.0f) == 1.0f && simd_prefix_inclusive_product(2u) == 2u << before);\n"
    "    CHECK(9, simd_max(s) >= s && simd_min(half(at.x)) <= half(at.x) && simd_broadcast_first(ushort(first)) == ushort(first));\n"
    "    CHECK(10, !simd_is_helper_thread());\n"
    "    uint turns = 0, key = x % 5u, all = 0;  // a loop that takes the values of the group one after another\n"
    "    while (turns < 65u) { turns++; if (simd_broadcast_first(key) == key) { all = simd_sum(1u); break; } }\n"
    "    CHECK(11, turns <= 5u && all >= 1u && all <= count);\n"
    "    uint low = simd_min(x % 32u), high = simd_max(x % 32u), seen = 0;  // Godot's: a loop over the range of the group\n"
    "    for (uint i = low; i <= high; i++) if (i == x % 32u) seen++;\n"
    "    CHECK(12, seen == 1u);\n"
    "    uint word = (at.y * 64u + at.x) / 32u, same = simd_broadcast_first(word) == word ? 1u : 0u;\n"
    "    uint collected = simd_or(same ? 1u << (at.x & 31u) : 0u);\n"
    "    if (simd_is_first()) { atomic_fetch_add_explicit(&sums[0], count, memory_order_relaxed); atomic_fetch_add_explicit(&sums[1], 1, memory_order_relaxed);\n"
    "        atomic_fetch_or_explicit(&bits[word], collected, memory_order_relaxed); }\n"
    "    if (!same) atomic_fetch_or_explicit(&bits[word], 1u << (at.x & 31u), memory_order_relaxed);\n"
    "    return float4(float(count) / 255.0); }\n";

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n65-kepler-fragment-simd-groups";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
        if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"v"];
        pd.fragmentFunction = [lib newFunctionWithName:@"f"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pipeline) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSize height:kSize mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLBuffer> wrong = [dev newBufferWithLength:kChecks * 4 options:MTLResourceStorageModeShared], sums = [dev newBufferWithLength:16 options:0],
                      bits = [dev newBufferWithLength:kSize * kSize / 8 options:MTLResourceStorageModeShared];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:pipeline];
        [re setFragmentBuffer:wrong offset:0 atIndex:0];
        [re setFragmentBuffer:sums offset:0 atIndex:1];
        [re setFragmentBuffer:bits offset:0 atIndex:2];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.error) return FAIL(bug, "%s: %s", name, cb.error.localizedDescription.UTF8String);
        const uint32_t *w = wrong.contents, *s = sums.contents, *b = bits.contents;
        NSMutableString *what = [NSMutableString string];
        for (int i = 0; i < kChecks; i++)
            if (w[i]) [what appendFormat:@" check %d in %u fragments;", i, w[i]];
        int missing = 0;
        for (int i = 0; i < kSize * kSize / 32; i++) missing += __builtin_popcount(~b[i]);
        if (what.length || s[0] != kSize * kSize || missing)
            return FAIL(bug, "%s:%s the groups hold %u of %d fragments, %d bits missing", name, what.UTF8String, s[0], kSize * kSize, missing);
        return PASS(bug, "%s: %d fragments in %u groups, every function agrees on them", name, kSize * kSize, s[1]);
    }
}
