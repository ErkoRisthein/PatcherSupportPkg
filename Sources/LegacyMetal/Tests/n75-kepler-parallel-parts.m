// n75-kepler-parallel-parts: a command buffer may hold any number of parallel passes' parts. On Kepler each part took one
// of the queue's 64 command buffer places until the whole command buffer was gone, so the 65th part waited for ever.
// Fix: LegacyMetalCompat item 100. Checks: 65, 128 and 200 parts in one command buffer, as one pass and as one pass per
// part, each part drawing its own column (read back); afterwards the queue still gives 64 command buffers and no 65th.
// A wait of 20 s counts as the hang. Argument: GPU name (default: NVIDIA).
#import "repro.h"

static NSString *const src = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "vertex float4 vs(uint vid [[vertex_id]], constant float4 &r [[buffer(0)]]) {\n"
    "    float2 c = select(r.xy, r.zw, bool2(vid & uint2(2, 1))); return float4(c, 0.5, 1.0); }\n"
    "fragment float4 fs() { return float4(1.0, 0.0, 0.0, 1.0); }\n";
static const char *bug = "n75-kepler-parallel-parts";
static volatile int stage;
static char what[64] = "start";

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int last = -1, same = 0;; ) {
            usleep(500000);
            same = stage == last ? same + 1 : 0;
            last = stage;
            if (same >= 40) { FAIL(bug, "%s: no progress for 20 s at: %s", name, what); _exit(1); }
        }
    });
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
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:4 mipmapped:NO];
    td.storageMode = MTLStorageModeManaged;
    td.usage = MTLTextureUsageRenderTarget;
    static const int counts[] = {8, 64, 65, 128, 200};
    for (unsigned n = 0; n < sizeof counts / sizeof *counts; n++)
        for (int perPass = 0; perPass < 2; perPass++) @autoreleasepool {
            const int parts = counts[n];
            snprintf(what, sizeof what, "%d parts, %s", parts, perPass ? "a pass each" : "one pass");
            stage++;
            id<MTLTexture> target = [dev newTextureWithDescriptor:td];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLParallelRenderCommandEncoder> pe = nil;
            for (int i = 0; i < parts; i++) {
                if (perPass || !i) {
                    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = target;
                    rp.colorAttachments[0].loadAction = i ? MTLLoadActionLoad : MTLLoadActionClear;
                    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    pe = [cb parallelRenderCommandEncoderWithDescriptor:rp];
                }
                id<MTLRenderCommandEncoder> re = [pe renderCommandEncoder];
                const float rect[4] = {-1 + i / 128.0f, -1, -1 + (i + 1) / 128.0f, 1};
                [re setRenderPipelineState:ps];
                [re setVertexBytes:rect length:16 atIndex:0];
                [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [re endEncoding];
                if (perPass || i == parts - 1) [pe endEncoding];
                stage++;
            }
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit synchronizeResource:target];
            [blit endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: %s: command buffer failed", name, what);
            uint8_t px[4][256][4];
            [target getBytes:px bytesPerRow:1024 fromRegion:MTLRegionMake2D(0, 0, 256, 4) mipmapLevel:0];
            int wrong = 0, firstWrong = -1;
            for (int y = 0; y < 4; y++)
                for (int x = 0; x < 256; x++)
                    if (px[y][x][0] != (x < parts ? 255 : 0) || px[y][x][2] != (x < parts ? 0 : 255)) { if (!wrong++) firstWrong = x; }
            if (wrong) return FAIL(bug, "%s: %s: %d of 1024 pixels wrong, first in column %d", name, what, wrong, firstWrong);
        }
    // the queue's limit is as it was: 64 command buffers at once, the 65th waits until one is gone
    snprintf(what, sizeof what, "64 command buffers at once");
    stage++;
    __block volatile int extra = 0;
    @autoreleasepool {
        NSMutableArray *held = [NSMutableArray array];
        for (int i = 0; i < 64; i++) { [held addObject:[queue commandBuffer]]; stage++; }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool { id<MTLCommandBuffer> cb = [queue commandBuffer]; extra = 1; [cb commit]; [cb waitUntilCompleted]; } extra = 2; });
        usleep(500000);
        if (extra) return FAIL(bug, "%s: a 65th command buffer was made while 64 were held: the queue's count is off", name);
        for (id<MTLCommandBuffer> cb in held) { [cb commit]; }
        for (id<MTLCommandBuffer> cb in held) { [cb waitUntilCompleted]; }
        [held removeAllObjects];
    }
    snprintf(what, sizeof what, "the 65th command buffer after the 64 are gone");
    stage++;
    while (extra != 2) usleep(10000);
    return PASS(bug, "%s: 65, 128 and 200 parts in one command buffer drawn, as one pass and a pass each; the queue's limit unchanged", name);
} }
