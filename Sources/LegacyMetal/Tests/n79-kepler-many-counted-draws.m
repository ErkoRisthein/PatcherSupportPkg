// n79-kepler-many-counted-draws: the sums over a pass's draws in visibility results (n08) have a private slot for each of 16,384 draws. All later
// ones shared the last, so app slots with a single draw, which the driver counts right by itself, got another draw's count.
// Fix: LegacyMetalCompat/Kepler.m, each app slot gets a slot of its own for them. Checks: single draws in 100 app slots before and after 16,500
// draws in one, in both modes, and a sum below the limit; the same where four parts of a parallel pass share the slots. Argument: GPU name.
#import "repro.h"

static const char *const bug = "n79-kepler-many-counted-draws";
enum { kSide = 64, kSingles = 100 };

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLLibrary> lib = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
            "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\nfragment float4 f() { return 1; }\n" options:nil error:&err];
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"v"];
        pd.fragmentFunction = [lib newFunctionWithName:@"f"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pipeline) return FAIL(bug, "%s", err.localizedDescription.UTF8String);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [dev newTextureWithDescriptor:td];
        for (int run = 0; run < 8; run++) {
            const int many = run & 1 ? 16500 : 1000, parts = run & 4 ? 4 : 1;
            MTLVisibilityResultMode mode = run & 2 ? MTLVisibilityResultModeBoolean : MTLVisibilityResultModeCounting;
            id<MTLBuffer> results = [dev newBufferWithLength:(2 * kSingles + 1) * 8 options:0];
            memset(results.contents, 0xab, results.length);
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = target;
            pass.visibilityResultBuffer = results;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLParallelRenderCommandEncoder> whole = parts > 1 ? [cb parallelRenderCommandEncoderWithDescriptor:pass] : nil;
            id<MTLRenderCommandEncoder> part[4];
            for (int i = 0; i < parts; i++) {
                part[i] = whole ? [whole renderCommandEncoder] : [cb renderCommandEncoderWithDescriptor:pass];
                [part[i] setRenderPipelineState:pipeline];
            }
            for (int slot = 0; slot < 2 * kSingles + 1; slot++) {  // slot kSingles gets the many
                id<MTLRenderCommandEncoder> r = part[slot % parts];
                [r setVisibilityResultMode:mode offset:slot * 8];
                [r setScissorRect:slot == kSingles ? (MTLScissorRect){0, 0, 1, 1} : (MTLScissorRect){0, 0, slot % 63 + 1, 1}];
                for (int n = 0; n < (slot == kSingles ? many : 1); n++) [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
            for (int i = 0; i < parts; i++) [part[i] endEncoding];
            [whole endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: the command buffer failed", name);
            const uint64_t *got = results.contents;
            for (int slot = 0; slot < 2 * kSingles + 1; slot++) {
                uint64_t want = slot == kSingles ? many : slot % 63 + 1;
                if (slot == kSingles && many > 16000 && got[slot]) continue;  // past the private slots a sum isn't complete
                if (mode == MTLVisibilityResultModeBoolean ? !got[slot] || got[slot] == 0xababababababababull : got[slot] != want)
                    return FAIL(bug, "%s: %d part(s), %d draws in slot %d: slot %d holds %llu, want %llu", name, parts, many, kSingles, slot, got[slot], want);
            }
        }
        return PASS(bug, "%s: slots with one draw are right before and after 16,500 draws in another, in one encoder and in four parts", name);
    }
}
