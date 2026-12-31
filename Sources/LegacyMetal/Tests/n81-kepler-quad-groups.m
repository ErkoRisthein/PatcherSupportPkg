// n81-kepler-quad-groups: Kepler's compiler plugin has only quad_shuffle_xor of the quad-group functions; MetalFX's temporal scaler needs
// more of them. Fix: GeForceAIRCompat, NVAIR_QUAD_GROUPS.
// Checks each function against the CPU: every thread tells its lane, the threads its SIMD group has active and who they are (simd_shuffle),
// and all quad results; the CPU works them out from the values of the four lanes of the thread's quad (lanes 4k to 4k+3). In all threads
// and in an if that half of the threads leave out (inactive ones); kernels in thread groups of 64 and 20 and the fragment function of a
// slanted triangle, with its helper threads at the edges, where the four lanes must be the 2 x 2 pixels in Metal's order. A value read from an inactive thread is undefined and not checked. Argument: GPU name.
#import "repro.h"

static const char *const bug = "n81-kepler-quad-groups";
enum { kSide = 64, kThreads = kSide * kSide, kWho = 32 };
enum { Lane, QuadLane, Active, QuadActive, Ballot, Votes, Sum, Product, MinInt, MaxInt, And, Or, Xor, SumBefore, SumUpTo, ProductBefore, ProductUpTo,
       First, Broadcast, Shuffle, Up, Down, RotateUp, RotateDown, FillUp, FillDown, FloatSum, ShuffleXor, Helpers, QuadIndex, MinUint, FloatMax, Lanes = 64, Fields = kWho + Lanes };
static const char *const kNames[] = {"lane", "thread_index_in_quadgroup (or the pixel of a lane)", "active threads", "quad_active_threads_mask", "quad_ballot", "votes", "sum",
    "product", "min (int)", "max (int)", "and", "or", "xor", "exclusive prefix sum", "inclusive prefix sum", "exclusive prefix product",
    "inclusive prefix product", "broadcast_first", "broadcast", "shuffle", "shuffle_up", "shuffle_down", "rotate_up", "rotate_down", "fill_up",
    "fill_down (modulo 2)", "sum (float3)", "shuffle_xor", "quad_is_helper_thread", "quadgroup_index_in_threadgroup", "min (uint)", "max (float)"};

static bool hasFills = true;  // Apple offers them from its Apple8 family on, and AMD's compiler doesn't know them

static NSString *source(int flow, bool fragment) {
    NSString *head = fragment
        ? @"fragment float4 f(float4 p [[position]], uint lane [[thread_index_in_simdgroup]], uint size [[threads_per_simdgroup]], uint ql [[thread_index_in_quadgroup]], device const uint *values [[buffer(0)]], device uint *out [[buffer(1)]]) {\n"
           "    uint i = uint(p.x) + uint(p.y) * 64, qg = 0;\n"
        : @"kernel void k(uint i [[thread_position_in_grid]], uint lane [[thread_index_in_simdgroup]], uint size [[threads_per_simdgroup]], uint ql [[thread_index_in_quadgroup]], uint qg [[quadgroup_index_in_threadgroup]],\n"
           "              device const uint *values [[buffer(0)]], device uint *out [[buffer(1)]]) {\n";
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "static uint bits(quad_vote v) { return uint(quad_vote::vote_t(v)); }\n"
        "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 0.9 : -0.97, i == 2 ? 0.95 : i ? -0.3 : -0.9, 0, 1); }\n%@"
        "    uint x = values[i]; int s = int(x) - 500; bool c = (x & 2) != 0; uint r[96] = {lane, ql};\n"
        "    %@\n"
        "        for (uint n = 0; n < 64; n++) r[32 + n] = simd_shuffle(i, ushort(min(n, size - 1)));\n"
        "        r[2] = uint(ulong(simd_vote::vote_t(simd_active_threads_mask())) >> (lane & ~3u)) & 15; r[3] = bits(quad_active_threads_mask()); r[4] = bits(quad_ballot(c));\n"
        "        r[5] = uint(quad_all(c)) | uint(quad_any(c)) << 1 | uint(quad_is_first()) << 2 | uint(quad_ballot(c).any()) << 3 | uint(quad_ballot(x < 1000).all()) << 4;\n"
        "        r[6] = quad_sum(x); r[7] = quad_product(x | 1); r[8] = uint(quad_min(s)); r[9] = uint(quad_max(s));\n"
        "        r[10] = quad_and(x); r[11] = quad_or(x); r[12] = quad_xor(x); r[13] = quad_prefix_exclusive_sum(x); r[14] = quad_prefix_inclusive_sum(x);\n"
        "        r[15] = quad_prefix_exclusive_product(x | 1); r[16] = quad_prefix_inclusive_product(x | 1); r[17] = quad_broadcast_first(x);\n"
        "        r[18] = quad_broadcast(x, ushort(2)); r[19] = quad_shuffle(x, ushort(3 - (lane & 3))); r[20] = quad_shuffle_up(x, ushort(1)); r[21] = quad_shuffle_down(x, ushort(1));\n"
        "        r[22] = quad_shuffle_rotate_up(x, ushort(1)); r[23] = quad_shuffle_rotate_down(x, ushort(1));\n"
        "        %@ r[26] = uint(quad_sum(float3(0, 1, x)).z); r[27] = quad_shuffle_xor(x, ushort(1));\n"
        "        r[30] = quad_min(x); r[31] = uint(int(quad_max(float(s)))); %@\n"
        "    }\n"
        "    for (uint n = 0; n < 96; n++) out[i * 96 + n] = r[n];\n%@}\n", head, flow ? @"if (x & 1) {" : @"{",
        hasFills ? @"r[24] = quad_shuffle_and_fill_up(x, x + 7, ushort(1)); r[25] = quad_shuffle_and_fill_down(x, x + 7, ushort(1), ushort(2));" : @"",
        fragment ? @"r[28] = bits(quad_ballot(quad_is_helper_thread()));" : @"r[29] = qg;", fragment ? @"    return 1;\n" : @""];
}

static bool takesPart(int flow, uint32_t x) { return !flow || (x & 1); }

// The records of one run: how many threads are wrong. first: a text for the first one.
static int wrongThreads(const uint32_t *r, const uint32_t *x, int flow, int perGroup, int count, bool fragment, int *checked, int *partial, NSMutableString *first) {
    int wrong = 0;
    for (int i = 0; i < count; i++) {
        const uint32_t *mine = r + i * Fields, *who = mine + kWho;
        uint32_t lane = mine[Lane], e[Fields] = {0}, known = ~0u;  // known: the fields that are defined
        if ((fragment && lane == 0xeeeeeeee) || !takesPart(flow, x[i])) continue;  // not drawn, or not in the if
        uint32_t base = lane & ~3u, place = lane & 3, active = mine[Active], helpers = 0, v[4] = {0};
        int bad = lane >= Lanes || who[lane] != (uint32_t)i ? Lane : !(active >> place & 1) ? Active : -1;
        for (uint32_t l = 0; bad < 0 && l < 4; l++) {
            if (!(active >> l & 1)) continue;
            uint32_t other = who[base + l];
            if (other >= (uint32_t)count || !takesPart(flow, x[other])) { bad = Active; break; }
            v[l] = x[other];
            if (fragment && other != ((uint32_t)i % 64 & ~1u) + (l & 1) + (((uint32_t)i / 64 & ~1u) + (l >> 1)) * 64) { bad = QuadLane; break; }  // lane 0 upper left, 1 upper right, 2 and 3 below
            if (r[other * Fields + Lane] == 0xeeeeeeee) helpers |= 1u << l;  // its writes were dropped
            else if (r[other * Fields + Lane] != base + l) bad = Active;
        }
        if (bad < 0) {
            uint32_t sum = 0, product = 1, low = ~0u, and = ~0u, or = 0, xor = 0, before = 0, productBefore = 1, ballot = 0;
            int firstLane = -1, lowInt = INT32_MAX, highInt = INT32_MIN;
            for (uint32_t l = 0; l < 4; l++) {
                if (!(active >> l & 1)) continue;
                int s = (int)v[l] - 500;
                if (firstLane < 0) firstLane = l;
                if (v[l] & 2) ballot |= 1u << l;
                if (l < place) before += v[l], productBefore *= v[l] | 1;
                sum += v[l], product *= v[l] | 1, low = MIN(low, v[l]), and &= v[l], or |= v[l], xor ^= v[l], lowInt = MIN(lowInt, s), highInt = MAX(highInt, s);
            }
            #define FROM(field, l, value) do { if (active >> (l) & 1) e[field] = (value); else known &= ~(1u << field); } while (0)
            e[Lane] = lane, e[QuadLane] = place, e[Active] = mine[Active], e[QuadActive] = active, e[Ballot] = ballot;
            e[Votes] = (ballot == active) | (ballot != 0) << 1 | (firstLane == (int)place) << 2 | (ballot != 0) << 3 | (active == 15) << 4;
            e[Sum] = sum, e[Product] = product, e[MinInt] = lowInt, e[MaxInt] = highInt, e[And] = and, e[Or] = or, e[Xor] = xor, e[MinUint] = low, e[FloatMax] = highInt;
            e[SumBefore] = before, e[SumUpTo] = before + v[place], e[ProductBefore] = productBefore, e[ProductUpTo] = productBefore * (v[place] | 1);
            e[First] = v[firstLane], e[FloatSum] = sum;
            FROM(Broadcast, 2, v[2]); FROM(Shuffle, 3 - place, v[3 - place]); FROM(ShuffleXor, place ^ 1, v[place ^ 1]);
            if (place >= 1) FROM(Up, place - 1, v[place - 1]); else e[Up] = v[place];
            if (place <= 2) FROM(Down, place + 1, v[place + 1]); else e[Down] = v[place];
            FROM(RotateUp, (place + 3) & 3, v[(place + 3) & 3]); FROM(RotateDown, (place + 1) & 3, v[(place + 1) & 3]);
            if (place >= 1) FROM(FillUp, place - 1, v[place - 1]); else FROM(FillUp, 3, v[3] + 7);
            if (!(place & 1)) FROM(FillDown, place + 1, v[place + 1]); else FROM(FillDown, place - 1, v[place - 1] + 7);
            if (fragment) e[Helpers] = helpers, known &= ~(1u << QuadIndex); else e[QuadIndex] = (i % perGroup) / 4, known &= ~(1u << Helpers);
            if (!hasFills) known &= ~(1u << FillUp | 1u << FillDown);
            for (int n = QuadLane; bad < 0 && n < 32; n++) if ((known >> n & 1) && mine[n] != e[n]) bad = n;
            if (active != 15) ++*partial;
        }
        ++*checked;
        if (bad >= 0 && !wrong++ && !first.length)
            [first appendFormat:@"%s, %s, %d%s: %s is 0x%x, want 0x%x, lane %u, quad's active 0x%x", flow ? "an if" : "all threads", fragment ? "fragment function" : perGroup == 64 ? "groups of 64" : "groups of 20",
                                i, fragment ? "th pixel" : "th thread", kNames[bad], mine[bad], e[bad], lane, active];
    }
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        hasFills = !strstr(name, "AMD");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> values = [dev newBufferWithLength:kThreads * 4 options:0], out = [dev newBufferWithLength:kThreads * Fields * 4 options:0];
        uint32_t *x = values.contents;
        for (uint32_t i = 0; i < kThreads; i++) x[i] = (i * 2654435761u >> 9) % 1000;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
        int wrong = 0, threads = 0, pixels = 0, partial = 0, partialPixels = 0;
        NSMutableString *first = [NSMutableString new];
        for (int flow = 0; flow < 2; flow++) {
            NSString *why = nil;
            NSError *err = nil;
            id<MTLComputePipelineState> pipeline = reproComputePipeline(dev, source(flow, false), nil, &why);
            if (!pipeline) return FAIL(bug, "%s", why.UTF8String);
            for (int perGroup = 64; perGroup >= 20; perGroup -= 44) {
                memset(out.contents, 0xee, out.length);
                if (!reproDispatch(queue, pipeline, @[values, out], MTLSizeMake(kThreads / perGroup, 1, 1), MTLSizeMake(perGroup, 1, 1)))
                    return FAIL(bug, "%s: groups of %d: the command buffer failed", name, perGroup);
                wrong += wrongThreads(out.contents, x, flow, perGroup, kThreads / perGroup * perGroup, false, &threads, &partial, first);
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
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:drawing];
            [enc setFragmentBuffer:values offset:0 atIndex:0];
            [enc setFragmentBuffer:out offset:0 atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: fragment function: the command buffer failed", name);
            wrong += wrongThreads(out.contents, x, flow, 0, kThreads, true, &pixels, &partialPixels, first);
        }
        if (wrong) return FAIL(bug, "%s: %d of %d threads and pixels have a wrong quad-group result; first: %s", name, wrong, threads + pixels, first.UTF8String);
        if (!partial || !partialPixels) return FAIL(bug, "%s: no quad with an inactive thread was seen (%d threads, %d pixels)", name, partial, partialPixels);
        return PASS(bug, "%s: %d threads and %d pixels match the CPU (%d and %d of them in quads with inactive threads)", name, threads, pixels, partial, partialPixels);
    }
}
