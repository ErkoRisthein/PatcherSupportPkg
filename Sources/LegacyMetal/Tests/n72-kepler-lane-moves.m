// n72-kepler-lane-moves: simd_shuffle_rotate_up/_down and simd_shuffle_and_fill_up/_down gave other lanes' values: Kepler's compiler plugin
// makes all four simd_shuffle_xor, with the filling value as the mask. Fix: GeForceAIRCompat, NVAIR_ROTATE_FIX. Intel's plugin doesn't know
// the four at all. Fix: IntelTextureAtomics, INTEL_SIMD_GROUP_FIX.
// Checks, in a kernel and in a fragment function: every thread tells who is in which lane (simd_shuffle) and what it got, and the CPU works
// out what it should have; for scalars and vectors of 8, 16 and 32 bits, distances that are constant and not, and fills in rows of 2 lanes
// to the whole SIMD group. Argument: GPU name.
#import "repro.h"

static const char *const bug = "n72-kepler-lane-moves";
enum { kSide = 64, kThreads = kSide * kSide, kLanes = 64, kMoves = 16, kRotations = 6, kWho = 32, kFields = kWho + kLanes };
typedef struct { const char *call; bool up, fills; int distance, row; unsigned mask; } Move;  // $: a kernel can leave the row out; a row is at most the group; mask: the bits the type keeps
static const Move kMove[kMoves] = {
    {"simd_shuffle_rotate_up(x, ushort(1))", true, false, 1, kLanes, ~0u}, {"simd_shuffle_rotate_down(x, ushort(1))", false, false, 1, kLanes, ~0u},
    {"simd_shuffle_rotate_up(x, d[7])", true, false, 7, kLanes, ~0u}, {"simd_shuffle_rotate_down(ushort2(0, x), d[7]).y", false, false, 7, kLanes, 0xffff},
    {"uint(simd_shuffle_rotate_up(float3(1, 2, x), ushort(3)).z)", true, false, 3, kLanes, ~0u}, {"simd_shuffle_rotate_down(uchar(x), ushort(5))", false, false, 5, kLanes, 0xff},
    {"simd_shuffle_and_fill_up(x, y, ushort(1)$)", true, true, 1, kLanes, ~0u}, {"simd_shuffle_and_fill_down(x, y, ushort(1)$)", false, true, 1, kLanes, ~0u},
    {"simd_shuffle_and_fill_up(x, y, d[7]$)", true, true, 7, kLanes, ~0u}, {"simd_shuffle_and_fill_down(ushort4(x), ushort4(y), d[7]$).w", false, true, 7, kLanes, 0xffff},
    {"simd_shuffle_and_fill_up(x, y, ushort(2), ushort(8))", true, true, 2, 8, ~0u}, {"simd_shuffle_and_fill_down(x, y, ushort(3), ushort(16))", false, true, 3, 16, ~0u},
    {"uint(simd_shuffle_and_fill_up(float(x), float(y), ushort(1), ushort(4)))", true, true, 1, 4, ~0u}, {"simd_shuffle_and_fill_down(x, y, d[1], d[2])", false, true, 1, 2, ~0u},
    {"uint(simd_shuffle_and_fill_up(half2(x & 1023), half2(y & 1023), ushort(5)$).x)", true, true, 5, kLanes, 1023}, {"simd_shuffle_and_fill_down(uint3(x), uint3(y), d[7], ushort(8)).z", false, true, 7, 8, ~0u},
};
static uint32_t dataOf(uint32_t thread) { return thread * 7 + 3; }
static uint32_t fillingOf(uint32_t thread) { return thread * 5 + 100001; }

static NSString *bodyFor(bool fragment, int moves) {
    NSMutableString *body = [NSMutableString stringWithFormat:@"    uint x = i * 7 + 3, y = i * 5 + 100001, r[%d] = {lane, size};\n"
        "    for (uint n = 0; n < %d; n++) r[%d + n] = simd_shuffle(i, ushort(min(n, size - 1)));\n", kFields, kLanes, kWho];
    for (int n = 0; n < moves; n++) [body appendFormat:@"    r[%d] = %@;\n", 8 + n, [@(kMove[n].call) stringByReplacingOccurrencesOfString:@"$" withString:fragment ? @", ushort(size)" : @""]];
    [body appendFormat:@"    for (uint n = 0; n < %d; n++) out[i * %d + n] = r[n];\n", kFields, kFields];
    return body;
}
static NSString *source(int moves) {
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void k(uint i [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]], uint size [[threads_per_simdgroup]], device const ushort *d [[buffer(0)]], device uint *out [[buffer(1)]]) {\n%@}\n"
        "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 0.9 : -0.97, i == 2 ? 0.95 : i ? -0.3 : -0.9, 0, 1); }\n"
        "fragment float4 f(float4 p [[position]], uint lane [[thread_index_in_simdgroup]], uint size [[threads_per_simdgroup]], device const ushort *d [[buffer(0)]], device uint *out [[buffer(1)]]) {\n"
        "    uint i = uint(p.x) + uint(p.y) * 64;\n%@    return 1;\n}\n", bodyFor(false, moves), bodyFor(true, moves)];
}

// How many values are wrong; those from a lane without a thread that ran are not looked at
static int wrongValues(const uint32_t *r, bool fragment, int moves, int *checked, NSMutableString *first) {
    int wrong = 0;
    for (uint32_t i = 0; i < kThreads; i++) {
        const uint32_t *mine = r + i * kFields;
        const uint32_t lane = mine[0], size = mine[1];
        if (lane == 0xeeeeeeee) continue;  // not drawn
        if (lane >= size || size > kLanes || mine[kWho + lane] != i) { if (!wrong++ && !first.length) [first appendFormat:@"thread %u isn't in its lane %u", i, lane]; continue; }
        for (int n = 0; n < moves; n++) {
            const Move *m = &kMove[n];
            const int row = MIN(m->row, (int)size), place = lane % row, from = place + (m->up ? -m->distance : m->distance);
            const bool filled = m->fills && (from < 0 || from >= row);
            uint32_t sourceLane = lane - place + (from + row) % row, thread = mine[kWho + sourceLane];
            if (thread >= kThreads || r[thread * kFields] != sourceLane) continue;  // nobody there, or a helper thread
            uint32_t want = (filled ? fillingOf(thread) : dataOf(thread)) & m->mask, got = mine[8 + n];
            ++*checked;
            if (got != want && !wrong++ && !first.length) [first appendFormat:@"%s, %s: lane %u got %u, want %u", fragment ? "fragment function" : "kernel", m->call, lane, got, want];
        }
    }
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSString *why = nil;
        NSError *err = nil;
        const int moves = strstr(name, "AMD") ? kRotations : kMoves;  // Apple offers the fills from its Apple8 family on, and AMD's compiler doesn't know them
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> distances = [dev newBufferWithLength:64 options:0], out = [dev newBufferWithLength:kThreads * kFields * 4 options:0];
        for (int i = 0; i < 32; i++) ((uint16_t *)distances.contents)[i] = i;
        id<MTLComputePipelineState> pipeline = reproComputePipeline(dev, source(moves), nil, &why);
        if (!pipeline) return FAIL(bug, "%s", why.UTF8String);
        memset(out.contents, 0xee, out.length);
        if (!reproDispatch(queue, pipeline, @[distances, out], MTLSizeMake(kThreads / 64, 1, 1), MTLSizeMake(64, 1, 1))) return FAIL(bug, "%s: the kernel's command buffer failed", name);
        int inKernel = 0, inFragment = 0;
        NSMutableString *first = [NSMutableString new];
        int wrong = wrongValues(out.contents, false, moves, &inKernel, first);

        id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source(moves)] options:nil error:&err];
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"v"];
        pd.fragmentFunction = [lib newFunctionWithName:@"f"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> drawing = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!drawing) return FAIL(bug, "%s: render pipeline: %s", name, err.localizedDescription.UTF8String);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
        memset(out.contents, 0xee, out.length);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:pass];
        [r setRenderPipelineState:drawing];
        [r setFragmentBuffer:distances offset:0 atIndex:0];
        [r setFragmentBuffer:out offset:0 atIndex:1];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r endEncoding];
        if (!reproRun(cb)) return FAIL(bug, "%s: the draw's command buffer failed", name);
        wrong += wrongValues(out.contents, true, moves, &inFragment, first);
        if (!wrong && !inKernel && !inFragment) return SKIP(bug, "%s compiles the shaders, but each thread is alone in its SIMD group", name);
        if (inKernel < kThreads * moves / 2 || inFragment < 625 * moves) return FAIL(bug, "%s: only %d and %d values to look at", name, inKernel, inFragment);
        if (wrong) return FAIL(bug, "%s: %d of %d values wrong, the first: %s", name, wrong, inKernel + inFragment, first.UTF8String);
        return PASS(bug, "%s: rotations%s give the right lanes' values, %d in a kernel and %d in a fragment function", name, moves == kMoves ? " and fills" : "", inKernel, inFragment);
    }
}
