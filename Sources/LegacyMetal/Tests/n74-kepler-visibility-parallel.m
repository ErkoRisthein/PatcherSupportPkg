// n74-kepler-visibility-parallel: visibility results in a parallel render pass must be what the same draws give in an
// ordinary pass: per slot the sum of all parts' draws, 0 for a slot set without a draw. Kepler kept one draw's count.
// Fix: LegacyMetalCompat item 99. Checks: 1 to 4 parts (some empty), 0 to 3 draws each, counting and Boolean modes,
// 1 to 3 passes per command buffer, slots shared between parts; parallel and ordinary against the expected sums.
// Argument: GPU name (default: NVIDIA).
#import "repro.h"
#import <objc/runtime.h>

static NSString *const src = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "vertex float4 vs(uint vid [[vertex_id]], constant float4 &r [[buffer(0)]]) {\n"
    "    float2 c = select(r.xy, r.zw, bool2(vid & uint2(2, 1))); return float4(c, 0.5, 1.0); }\n"
    "fragment float4 fs() { return float4(1.0, 0.0, 0.0, 1.0); }\n";
static uint32_t seed;
static uint32_t rnd(uint32_t n) { seed = seed * 1664525u + 1013904223u; return (seed >> 8) % n; }
enum { kSlots = 8, kPasses = 3 };

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n74-kepler-visibility-parallel";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    if (strncmp(object_getClassName(dev), "NVMTL", 5)) return SKIP(bug, "Kepler only: a pass comes back to a slot here, which Metal's validation forbids; the Kepler fix sums those draws too");
    const char *name = dev.name.UTF8String;
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
    if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!ps) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    static float rects[3][4] = {{-1, -1, 0, 1}, {0, -1, 1, 1}, {2, 2, 3, 3}};  // left and right half (2048 samples each), outside
    int wrong = 0, wrongOrdinary = 0, cases = 0;
    char first[256] = "";
    for (int c = 0; c < 60; c++) @autoreleasepool {
        const int passes = 1 + c % kPasses, boolean = c / kPasses % 2;
        const uint32_t start = 77 + (uint32_t)c * 1000;
        uint64_t got[2][kPasses * kSlots], want[kPasses * kSlots];
        BOOL set[kPasses * kSlots];
        for (int parallel = 0; parallel < 2; parallel++) {
            seed = start;
            memset(want, 0, sizeof want);
            memset(set, 0, sizeof set);
            id<MTLBuffer> vis = [dev newBufferWithLength:sizeof want options:MTLResourceStorageModeShared];
            memset(vis.contents, 0xAB, sizeof want);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            for (int p = 0; p < passes; p++) {
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = target;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                rp.visibilityResultBuffer = vis;
                id<MTLParallelRenderCommandEncoder> pe = parallel ? [cb parallelRenderCommandEncoderWithDescriptor:rp] : nil;
                id<MTLRenderCommandEncoder> one = parallel ? nil : [cb renderCommandEncoderWithDescriptor:rp];
                const int parts = 1 + (int)rnd(4);
                for (int part = 0; part < parts; part++) {
                    id<MTLRenderCommandEncoder> re = parallel ? [pe renderCommandEncoder] : one;
                    const int groups = (int)rnd(4);  // 0: an empty part
                    [re setRenderPipelineState:ps];
                    for (int g = 0; g < groups; g++) {
                        const int slot = p * kSlots + (int)rnd(kSlots), draws = (int)rnd(4);
                        [re setVisibilityResultMode:boolean ? MTLVisibilityResultModeBoolean : MTLVisibilityResultModeCounting offset:slot * 8];
                        set[slot] = YES;
                        for (int d = 0; d < draws; d++) {
                            const uint32_t r = rnd(3);
                            [re setVertexBytes:rects[r] length:16 atIndex:0];
                            [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                            if (r < 2) want[slot] += 2048;
                        }
                    }
                    [re setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];  // a part starts with it disabled, so the ordinary pass does too
                    if (parallel) [re endEncoding];
                }
                [(id<MTLCommandEncoder>)(parallel ? (id)pe : (id)one) endEncoding];
            }
            if (!reproRun(cb)) return FAIL(bug, "%s: command buffer failed", name);
            memcpy(got[parallel], vis.contents, sizeof want);
        }
        for (int s = 0; s < passes * kSlots; s++) {
            if (!set[s]) continue;  // a slot never set is undefined
            cases++;
            for (int parallel = 0; parallel < 2; parallel++) {
                const uint64_t g = got[parallel][s];
                if (boolean ? (g != 0) == (want[s] != 0) : g == want[s]) continue;
                if (!parallel) { wrongOrdinary++; continue; }
                if (!wrong++) snprintf(first, sizeof first, "case %d (%s, %d pass(es)) slot %d: parallel %llu, ordinary %llu, expected %llu", c,
                                       boolean ? "Boolean" : "counting", passes, s, g, got[0][s], want[s]);
            }
        }
    }
    if (wrongOrdinary) return FAIL(bug, "%s: %d of %d slots wrong in ORDINARY passes (n08's bug); parallel: %d wrong", name, wrongOrdinary, cases, wrong);
    if (wrong) return FAIL(bug, "%s: %d of %d slots wrong in parallel passes; %s", name, wrong, cases, first);
    return PASS(bug, "%s: %d slots of 60 command buffers the same in parallel and ordinary passes", name, cases);
} }
