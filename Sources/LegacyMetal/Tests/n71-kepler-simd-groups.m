// n71-kepler-simd-groups: Kepler's compiler plugin has no SIMD-group ballot, vote, reduction, prefix sum or broadcast_first ("Compiler
// encountered an internal error"), which Godot's Forward+ renderer uses through MoltenVK, though the GPU has a vote instruction. Fix:
// GeForceAIRCompat, NVAIR_SIMD_GROUPS. Intel's plugins crash on them too. Fix: IntelTextureAtomics, INTEL_SIMD_GROUP_FIX.
// Checks each function against the CPU: every thread tells its place, the threads it sees active, who they are (simd_shuffle, which the
// plugin has) and all results, and the CPU works the results out from those threads' values. In all threads, in an if, in a loop with as
// many turns as the thread's value says, and in the loop that takes one value of simd_broadcast_first at a time; in thread groups of 64
// and 20, and in the fragment function of a slanted triangle, with its helper threads. Argument: GPU name.
#import "repro.h"
#import <objc/runtime.h>

static const char *const bug = "n71-kepler-simd-groups";
enum { kSide = 64, kThreads = kSide * kSide, kLanes = 32, kWho = 32 };
enum { Lane, Group, Active, ActiveHigh, Ballot, Votes, Sum, Product, MinInt, MaxInt, MinUint, MaxUint, And, Or, Xor, SumBefore, SumUpTo,
       ProductBefore, ProductUpTo, First, FloatSum, FloatMax, HalfMin, ShortMax, ByteSum, Turns, Helpers, GroupSize, Fields = 64 };  // from kWho: the thread in each lane
static const char *const kNames[] = {"place", "group", "active threads", "active threads", "ballot", "votes", "sum", "product", "min (int)",
    "max (int)", "min (uint)", "max (uint)", "and", "or", "xor", "exclusive prefix sum", "inclusive prefix sum", "exclusive prefix product",
    "inclusive prefix product", "broadcast_first", "sum (float3)", "max (float)", "min (half2)", "max (short2)", "sum (uchar)", "turns", "simd_is_helper_thread", "threads_per_simdgroup"};
enum { InAll, InIf, InLoop, InTurn, Flows };
static const char *const kFlowNames[Flows] = {"all threads", "an if", "a loop", "one value at a time"};

static NSString *source(int flow, bool fragment) {
    NSArray<NSString *> *open = @[@"{ {", @"if (x & 1) { {", @"for (uint turn = 0; turn <= x % 3; turn++) { {",
                                  @"for (uint turn = 0; turn < 64; turn++) { if (simd_broadcast_first(x % 5) == x % 5) { r[25] = turn + 1;"];
    NSString *head = fragment
        ? @"fragment float4 f(float4 p [[position]], uint lane [[thread_index_in_simdgroup]], uint size [[threads_per_simdgroup]], device const uint *values [[buffer(0)]], device uint *out [[buffer(1)]]) {\n"
           "    uint i = uint(p.x) + uint(p.y) * 64, group = 0;\n"
        : @"kernel void k(uint i [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]], uint group [[simdgroup_index_in_threadgroup]], uint size [[threads_per_simdgroup]],\n"
           "              device const uint *values [[buffer(0)]], device uint *out [[buffer(1)]]) {\n";
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "static ulong bits(simd_vote v) { return ulong(simd_vote::vote_t(v)); }\n"
        "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 0.9 : -0.97, i == 2 ? 0.95 : i ? -0.3 : -0.9, 0, 1); }\n%@"
        "    uint x = values[i]; int s = int(x) - 500; bool c = (x & 2) != 0; uint r[%d] = {lane, group}; r[27] = size;\n"
        "    %@\n"
        "        for (uint n = 0; n < 32; n++) r[%d + n] = simd_shuffle(i, ushort(n));\n"  // first: a helper thread loses what the compiler puts in scratch memory
        "        ulong active = bits(simd_active_threads_mask()); r[2] = uint(active); r[3] = 0; r[4] = uint(bits(simd_ballot(c)));\n"
        "        r[5] = uint(simd_all(c)) | uint(simd_any(c)) << 1 | uint(simd_is_first()) << 2 | uint(simd_ballot(c).any()) << 3 | uint(simd_ballot(x < 1000).all()) << 4;\n"
        "        r[6] = simd_sum(x); r[7] = simd_product(x | 1); r[8] = uint(simd_min(s)); r[9] = uint(simd_max(s)); r[10] = simd_min(x); r[11] = simd_max(x);\n"
        "        r[12] = simd_and(x); r[13] = simd_or(x); r[14] = simd_xor(x); r[15] = simd_prefix_exclusive_sum(x); r[16] = simd_prefix_inclusive_sum(x);\n"
        "        r[17] = simd_prefix_exclusive_product(x | 1); r[18] = simd_prefix_inclusive_product(x | 1); r[19] = simd_broadcast_first(x);\n"
        "        r[20] = uint(simd_sum(float3(0, 1, x)).z); r[21] = uint(int(simd_max(float(s)))); r[22] = uint(int(simd_min(half2(1, half(s))).y));\n"
        "        r[23] = uint(int(simd_max(short2(-1000, short(s))).y)); r[24] = simd_sum(uchar(x)) & 255; %@\n"
        "%@    } }\n"
        "    for (uint n = 0; n < %d; n++) out[i * %d + n] = r[n];\n%@}\n", head, Fields, open[flow], kWho,
        fragment ? @"r[26] = uint(bits(simd_ballot(simd_is_helper_thread())));" : @"", flow == InTurn ? @"        break;\n" : @"", Fields, Fields,
        fragment ? @"    return 1;\n" : @""];
}

static bool takesPart(int flow, uint32_t x) { return flow != InIf || (x & 1); }

// What thread `me` must have, from the values of the threads in `active`, whose places are in `who`
static void expected(const uint32_t *x, const uint32_t *who, uint32_t active, uint32_t lane, uint32_t size, uint32_t *e) {
    uint32_t me = who[lane], sum = 0, product = 1, low = ~0u, high = 0, and = ~0u, or = 0, xor = 0, before = 0, productBefore = 1, bytes = 0;
    int first = -1, lowInt = INT32_MAX, highInt = INT32_MIN;
    uint32_t ballot = 0;
    for (int l = 0; l < kLanes; l++) {
        if (!(active >> l & 1)) continue;
        uint32_t v = x[who[l]];
        int s = (int)v - 500;
        if (first < 0) first = l;
        if (v & 2) ballot |= 1u << l;
        if (l < (int)lane) before += v, productBefore *= v | 1;
        sum += v, product *= v | 1, low = MIN(low, v), high = MAX(high, v), and &= v, or |= v, xor ^= v, bytes += v & 255;
        lowInt = MIN(lowInt, s), highInt = MAX(highInt, s);
    }
    e[Ballot] = ballot;
    e[Votes] = (ballot == active) | (ballot != 0) << 1 | (first == (int)lane) << 2 | (ballot != 0) << 3 | (active == ~0u >> (32 - size)) << 4;
    e[Sum] = sum, e[Product] = product, e[MinInt] = lowInt, e[MaxInt] = highInt, e[MinUint] = low, e[MaxUint] = high, e[And] = and, e[Or] = or, e[Xor] = xor;
    e[SumBefore] = before, e[SumUpTo] = before + x[me], e[ProductBefore] = productBefore, e[ProductUpTo] = productBefore * (x[me] | 1), e[First] = x[who[first]];
    e[FloatSum] = sum, e[FloatMax] = highInt, e[HalfMin] = lowInt, e[ShortMax] = highInt, e[ByteSum] = bytes & 255;
}

// The records of one run: how many threads are wrong. first: a text for the first one.
static int wrongThreads(const uint32_t *r, const uint32_t *x, int flow, int perGroup, int count, bool fragment, int *checked, int *largest, NSMutableString *first) {
    int wrong = 0;
    for (int i = 0; i < count; i++) {
        const uint32_t *mine = r + i * Fields, *who = mine + kWho;
        uint32_t lane = mine[Lane], size = mine[GroupSize], active = mine[Active], e[Fields] = {0}, helpers = 0, together = 0;
        if ((fragment && lane == 0xeeeeeeee) || !takesPart(flow, x[i])) continue;  // not drawn, or not in the if
        int bad = !size || size > kLanes ? GroupSize : lane >= size || who[lane] != (uint32_t)i ? Lane : !(active >> lane & 1) ? Active : -1;
        for (int l = 0; bad < 0 && l < kLanes; l++) {
            if (!(active >> l & 1)) continue;
            if (l >= (int)size) { bad = Active; break; }
            const uint32_t *other = r + who[l] * Fields;
            if (who[l] >= (uint32_t)count || !takesPart(flow, x[who[l]]) || (flow == InTurn && x[who[l]] % 5 != x[i] % 5)) { bad = Active; break; }
            if (other[Lane] == 0xeeeeeeee) { helpers |= 1u << l; continue; }  // its writes were dropped
            if (other[Lane] != (uint32_t)l || other[Group] != mine[Group] || (flow != InLoop && other[Active] != active)) bad = Active;
        }
        if (!fragment)  // no reason to leave one out
            for (int j = i / perGroup * perGroup; j < i / perGroup * perGroup + perGroup; j++)
                if (r[j * Fields + Group] == mine[Group] && takesPart(flow, x[j])) together |= 1u << r[j * Fields + Lane];
        if (bad < 0 && !fragment && flow <= InIf && active != together) bad = Active;
        if (bad < 0) {
            expected(x, who, active, lane, size, e);
            for (int n = Ballot; bad < 0 && n <= ByteSum; n++) if (mine[n] != e[n]) bad = n;
            e[Helpers] = helpers;
            if (bad < 0 && fragment && mine[Helpers] != helpers) bad = Helpers;
            *largest = MAX(*largest, __builtin_popcount(active));
        }
        ++*checked;
        if (bad >= 0 && !wrong++ && !first.length)
            [first appendFormat:@"%s, %s, %d %s: %s is 0x%x, want 0x%x, active 0x%x", kFlowNames[flow], fragment ? "fragment function" : perGroup == 64 ? "groups of 64" : "groups of 20",
                                i, fragment ? "th pixel" : "th thread", kNames[bad], mine[bad], e[bad], active];
    }
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        if (strncmp(object_getClassName(dev), "NVMTL", 5) && !strstr(dev.name.UTF8String, "Intel")) return SKIP(bug, "Kepler and Intel only: it takes SIMD groups of at most 32 lanes for granted; i94 has these functions for all GPUs");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> values = [dev newBufferWithLength:kThreads * 4 options:0], out = [dev newBufferWithLength:kThreads * Fields * 4 options:0];
        uint32_t *x = values.contents;
        for (uint32_t i = 0; i < kThreads; i++) x[i] = (i * 2654435761u >> 9) % 1000;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
        int wrong = 0, threads = 0, pixels = 0, largest = 0;
        NSMutableString *first = [NSMutableString new];
        for (int flow = 0; flow < Flows; flow++) {
            NSString *why = nil;
            NSError *err = nil;
            id<MTLComputePipelineState> pipeline = reproComputePipeline(dev, source(flow, false), nil, &why);
            if (!pipeline) return FAIL(bug, "%s", why.UTF8String);
            for (int perGroup = 64; perGroup >= 20; perGroup -= 44) {
                memset(out.contents, 0xee, out.length);
                if (!reproDispatch(queue, pipeline, @[values, out], MTLSizeMake(kThreads / perGroup, 1, 1), MTLSizeMake(perGroup, 1, 1)))
                    return FAIL(bug, "%s: %s, groups of %d: the command buffer failed", name, kFlowNames[flow], perGroup);
                wrong += wrongThreads(out.contents, x, flow, perGroup, kThreads / perGroup * perGroup, false, &threads, &largest, first);
            }
            id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source(flow, true)] options:nil error:&err];
            if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"v"];
            pd.fragmentFunction = [lib newFunctionWithName:@"f"];
            pd.colorAttachments[0].pixelFormat = td.pixelFormat;
            id<MTLRenderPipelineState> drawing = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
            if (!drawing) return FAIL(bug, "%s: render pipeline: %s", name, err.localizedDescription.UTF8String);
            memset(out.contents, 0xee, out.length);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:pass];
            [r setRenderPipelineState:drawing];
            [r setFragmentBuffer:values offset:0 atIndex:0];
            [r setFragmentBuffer:out offset:0 atIndex:1];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [r endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: %s, fragment function: the command buffer failed", name, kFlowNames[flow]);
            wrong += wrongThreads(out.contents, x, flow, 0, kThreads, true, &pixels, &largest, first);
        }
        if (pixels < kThreads / 2) return FAIL(bug, "%s: only %d pixels drawn", name, pixels);
        if (wrong) return FAIL(bug, "%s: %d of %d threads and pixels wrong, the first in %s", name, wrong, threads + pixels, first.UTF8String);
        return PASS(bug, "%s: %d threads and %d pixels have the right results from up to %d in a SIMD-group", name, threads, pixels, largest);
    }
}
