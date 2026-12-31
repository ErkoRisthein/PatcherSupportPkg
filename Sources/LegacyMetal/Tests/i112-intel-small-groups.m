// i112-intel-small-groups: small shaders that ask which threads of their SIMD group take part. In small kernels, 32 threads a group, Intel's
// back end told 16 of them; in small fragment functions, 16 a group, only 8; and when both sides of an if ask, one got the other's answer.
// NVIDIA's back end unrolled the loop, and lanes with different numbers of turns got each other's masks. On AMD, LLVM made one call of two equal
// ones on both sides of an if, before it, so that all threads answered. (macOS 15's front end does the same, so these shapes run from macOS 26 on.)
// Fix: IntelTextureAtomics, INTEL_SIMD_GROUP_FIX; GeForceAIRCompat, NVAIR_VOTE_LOOPS (n92); AMDTextureAtomics, AMD_GROUP_CALL_FIX.
// Checks: ballots, masks in an if and in a loop, and sums of the threads that leave a loop together, each in a kernel and in a fragment
// function of its own (in a big shader the groups are smaller). Every thread tells who is in its group, and the CPU works out the rest.
// Argument: GPU name.
#import "repro.h"

static const char *const bug = "i112-intel-small-groups";
enum { kSide = 16, kThreads = kSide * kSide, kLanes = 64, kLane = kLanes, kSize, kResult, kResultHigh, kFields };
typedef enum { SameSide, AllWithBit, StillLooping, SameValue } Partners;  // which threads of the group a shape's mask or sum has
typedef struct { const char *body; Partners partners; bool sums, asksTheSame; } Shape;
static const Shape kShapes[] = {
    {"if (c) r = mask(); else r = everyone();", SameSide, false},
    {"r = bits(simd_ballot(c));", AllWithBit, false},
    {"ulong a = mask(), b = mask(); if (c) r = mask(); else r = b ^ everyone(); r ^= a ^ b;", AllWithBit, false},
    {"for (uint turn = 0; turn < v; turn++) r = mask();", StillLooping, false},
    {"for (uint turn = 0; turn < 64; turn++) if (simd_broadcast_first(v) == v) { r = mask(); break; }", SameValue, false},
    {"for (uint turn = 0; turn < 64; turn++) if (simd_broadcast_first(v) == v) { r = simd_sum(x); break; }", SameValue, true},
    {"if (c) r = simd_sum(x); else r = uint(simd_sum(int(x)));", SameSide, true},
    {"if (c) r = mask(); else r = mask();", SameSide, false, true},  // the same call on both sides
    {"ulong a = mask(), b = mask(); if (c) r = mask(); else r = b ^ mask(); r ^= a ^ b;", AllWithBit, false, true},
    {"if (c) r = simd_sum(x); else r = simd_sum(x);", SameSide, true, true},
};
static uint32_t dataOf(uint32_t thread) { return (thread * 2654435761u >> 9) % 1000; }

static NSString *source(const char *body) {
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "static ulong bits(simd_vote v) { return ulong(simd_vote::vote_t(v)); }\nstatic ulong mask() { return bits(simd_active_threads_mask()); }\n"
        "static ulong everyone() { return bits(simd_ballot(true)); }  // the same, by another name: the front end of macOS 15 makes one call of two equal ones in an if\n"
        "static ulong shape(uint x) { ulong r = 0; uint v = x %% 5; bool c = (x & 2) != 0; %s return r; }\n"
        "static void tell(device uint *out, uint i, uint lane, uint size, ulong r) {\n"
        "    out += i * %d; out[%d] = lane; out[%d] = size; out[%d] = uint(r); out[%d] = uint(r >> 32); for (uint n = 0; n < size; n++) out[n] = simd_shuffle(i, ushort(n)); }\n"
        "kernel void k(uint i [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]], uint size [[threads_per_simdgroup]], device const uint *x [[buffer(0)]],\n"
        "              device uint *out [[buffer(1)]]) { tell(out, i, lane, size, shape(x[i])); }\n"
        "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment float4 f(float4 p [[position]], uint lane [[thread_index_in_simdgroup]], uint size [[threads_per_simdgroup]], device const uint *x [[buffer(0)]],\n"
        "                  device uint *out [[buffer(1)]]) { uint i = uint(p.x) + uint(p.y) * %d; tell(out, i, lane, size, shape(x[i])); return 1; }\n",
        body, kFields, kLane, kSize, kResult, kResultHigh, kSide];
}

static bool arePartners(Partners partners, uint32_t me, uint32_t other) {
    switch (partners) {
        case SameSide: return (me & 2) == (other & 2);
        case AllWithBit: return other & 2;
        case StillLooping: return me % 5 && other % 5 >= me % 5;  // in the last turn of `me`
        case SameValue: return me % 5 == other % 5;
    }
}

static NSString *fault(const uint32_t *out, const Shape *shape, const char *stage) {
    for (uint32_t i = 0; i < kThreads; i++) {
        const uint32_t *mine = out + i * kFields, lane = mine[kLane], size = mine[kSize];
        if (size > kLanes || lane >= size || mine[lane] != i) return [NSString stringWithFormat:@"%s: thread %u isn't in its lane %u of %u", stage, i, lane, size];
        uint64_t want = 0;
        const uint64_t got = (uint64_t)mine[kResultHigh] << 32 | mine[kResult];
        for (uint32_t l = 0; l < size; l++) {
            const uint32_t other = mine[l];
            const bool ran = other < kThreads && out[other * kFields + kLane] == l && out[other * kFields + lane] == i;
            if (ran && arePartners(shape->partners, dataOf(i), dataOf(other))) want = shape->sums ? want + dataOf(other) : want | 1ull << l;
        }
        if (got != want) return [NSString stringWithFormat:@"%s, groups of %u: thread %u in lane %u got 0x%llx, want 0x%llx", stage, size, i, lane, got, want];
    }
    return nil;
}

static id<MTLRenderPipelineState> drawing(id<MTLDevice> dev, NSString *source, NSString **why) {
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error];
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:@"v"];
    descriptor.fragmentFunction = [library newFunctionWithName:@"f"];
    descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pipeline = library ? [dev newRenderPipelineStateWithDescriptor:descriptor error:&error] : nil;
    if (!pipeline) *why = error.localizedDescription;
    return pipeline;
}
static bool draw(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, id<MTLBuffer> data, id<MTLBuffer> out) {
    MTLTextureDescriptor *target = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
    target.usage = MTLTextureUsageRenderTarget;
    target.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [queue.device newTextureWithDescriptor:target];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    [encoder setFragmentBuffer:data offset:0 atIndex:0];
    [encoder setFragmentBuffer:out offset:0 atIndex:1];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    return reproRun(commands);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> data = [dev newBufferWithLength:kThreads * 4 options:0], out = [dev newBufferWithLength:kThreads * kFields * 4 options:0];
        for (uint32_t i = 0; i < kThreads; i++) ((uint32_t *)data.contents)[i] = dataOf(i);
        int wrong = 0, checked = 0;
        NSString *first = nil;
        for (const Shape *shape = kShapes; shape < kShapes + sizeof kShapes / sizeof *kShapes; shape++) {
            if (@available(macOS 26, *)) {} else if (shape->asksTheSame) continue;
            NSString *why = nil;
            id<MTLComputePipelineState> kernel = reproComputePipeline(dev, source(shape->body), nil, &why);
            memset(out.contents, 0xee, out.length);
            if (kernel && !reproDispatch(queue, kernel, @[data, out], MTLSizeMake(kThreads / 64, 1, 1), MTLSizeMake(64, 1, 1))) why = @"the kernel's command buffer failed";
            if (!why) why = fault(out.contents, shape, "a kernel");
            if (why && !wrong++) first = [NSString stringWithFormat:@"%s: %@", shape->body, why];
            why = nil;
            id<MTLRenderPipelineState> pipeline = drawing(dev, source(shape->body), &why);
            memset(out.contents, 0xee, out.length);
            if (pipeline && !draw(queue, pipeline, data, out)) why = @"the draw's command buffer failed";
            if (!why) why = fault(out.contents, shape, "a fragment function");
            if (why && !wrong++) first = [NSString stringWithFormat:@"%s: %@", shape->body, why];
            checked += 2;
        }
        if (wrong) return FAIL(bug, "%s: %d of %d small shaders wrong, the first: %s", name, wrong, checked, first.UTF8String);
        return PASS(bug, "%s: %d small shaders know which threads take part", name, checked);
    }
}
