// n64-kepler-clears-after-parallel: after a parallel render pass with a sub-encoder, the later passes of the command buffer must
// still clear their attachments. The Kepler driver clears only in the first part of a pass, and counts the parts of all parallel
// passes in the command buffer. Fix: LegacyMetalCompat, Kepler.m item 91. Checks: orders of ordinary and parallel passes, each with
// its own color or depth texture that holds 0.9 before: the clears, every sub-encoder's draw, and no clear for a pass that loads.
// Argument: GPU name.
#import "repro.h"

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.5, 1); }\nfragment float4 f() { return float4(0.5); }\n";

// a letter is a pass: o ordinary, d ordinary that draws, l ordinary that loads and draws; 0 to 3 parallel with so many sub-encoders,
// the ones after the first draw; e parallel with one empty sub-encoder; k parallel that loads, with two sub-encoders that draw
static const char *const kOrders[] = {"od", "ee", "oe", "eo", "11", "1d", "d1", "00", "0e", "e0", "22", "23", "2d3", "222", "eeoe", "k2", "2k",
                                      "2l", "2ld", "3k0d"};
enum { kSize = 32, kStep = kSize * kSize * 4, kMost = 4 };

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n64-kepler-clears-after-parallel";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
        if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
        NSMutableArray<id<MTLRenderPipelineState>> *pipelines = [NSMutableArray array];  // color, depth
        for (int depth = 0; depth < 2; depth++) {
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"v"];
            if (depth) pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            else pd.fragmentFunction = [lib newFunctionWithName:@"f"], pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
            id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
            if (!pipeline) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
            [pipelines addObject:pipeline];
        }
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthWriteEnabled = YES;
        dd.depthCompareFunction = MTLCompareFunctionAlways;
        id<MTLDepthStencilState> writes = [dev newDepthStencilStateWithDescriptor:dd];
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        int passes = 0, lost = 0, undrawn = 0, cleared = 0;
        NSString *first = nil;
        for (int depth = 0; depth < 2; depth++)
            for (size_t o = 0; o < sizeof kOrders / sizeof *kOrders; o++) @autoreleasepool {
                const char *order = kOrders[o];
                const int count = (int)strlen(order);
                id<MTLTexture> t[kMost];
                MTLRenderPassDescriptor *(^pass)(id<MTLTexture>, MTLLoadAction, float) = ^(id<MTLTexture> texture, MTLLoadAction load, float value) {
                    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    MTLRenderPassAttachmentDescriptor *a = depth ? (MTLRenderPassAttachmentDescriptor *)rp.depthAttachment : rp.colorAttachments[0];
                    a.texture = texture;
                    a.loadAction = load;
                    a.storeAction = MTLStoreActionStore;
                    if (depth) rp.depthAttachment.clearDepth = value;
                    else rp.colorAttachments[0].clearColor = MTLClearColorMake(value, 0, 0, 0);
                    return rp;
                };
                void (^draw)(id<MTLRenderCommandEncoder>, NSUInteger) = ^(id<MTLRenderCommandEncoder> re, NSUInteger row) {  // 0.5 in one row
                    [re setRenderPipelineState:pipelines[depth]];
                    if (depth) [re setDepthStencilState:writes];
                    [re setScissorRect:(MTLScissorRect){0, row, kSize, 1}];
                    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                };
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                for (int i = 0; i < count; i++) {
                    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:depth ? MTLPixelFormatDepth32Float : MTLPixelFormatR32Float
                                                                                                  width:kSize height:kSize mipmapped:NO];
                    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                    td.storageMode = MTLStorageModePrivate;
                    t[i] = [dev newTextureWithDescriptor:td];
                    [[cb renderCommandEncoderWithDescriptor:pass(t[i], MTLLoadActionClear, 0.9f)] endEncoding];
                }
                [cb commit];
                cb = [queue commandBuffer];
                int drawn[kMost] = {0};  // bit n: row n
                for (int i = 0; i < count; i++) {
                    const char kind = order[i];
                    MTLRenderPassDescriptor *rp = pass(t[i], kind == 'l' || kind == 'k' ? MTLLoadActionLoad : MTLLoadActionClear, 0.125f * (i + 1));
                    if (kind == 'o' || kind == 'd' || kind == 'l') {
                        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                        if (kind != 'o') draw(re, 5), drawn[i] = 1 << 5;
                        [re endEncoding];
                        continue;
                    }
                    id<MTLParallelRenderCommandEncoder> pe = [cb parallelRenderCommandEncoderWithDescriptor:rp];
                    const int parts = kind == 'e' ? 1 : kind == 'k' ? 2 : kind - '0';
                    id<MTLRenderCommandEncoder> part[3];
                    for (int p = 0; p < parts; p++) part[p] = [pe renderCommandEncoder];
                    for (int p = parts - 1; p >= 0; p--) {  // encoded in another order than they run
                        if (kind != 'e') draw(part[p], p * 9), drawn[i] |= 1 << p * 9;
                        [part[p] endEncoding];
                    }
                    [pe endEncoding];
                }
                id<MTLBuffer> out = [dev newBufferWithLength:kMost * kStep options:MTLResourceStorageModeShared];
                id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                for (int i = 0; i < count; i++)
                    [b copyFromTexture:t[i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1)
                                 toBuffer:out destinationOffset:i * kStep destinationBytesPerRow:kSize * 4 destinationBytesPerImage:kStep];
                [b endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.error) return FAIL(bug, "%s: order %s: %s", name, order, cb.error.localizedDescription.UTF8String);
                for (int i = 0; i < count; i++) {
                    const float *held = (const float *)out.contents + i * kSize * kSize;
                    const BOOL loads = order[i] == 'l' || order[i] == 'k';
                    int stale = 0, missing = 0, wiped = 0;
                    for (int p = 0; p < kSize * kSize; p++) {
                        const BOOL row = drawn[i] >> p / kSize & 1;
                        const float want = row ? 0.5f : loads ? 0.9f : 0.125f * (i + 1);
                        if (fabsf(held[p] - want) > 1e-4f) row ? missing++ : loads ? wiped++ : stale++;
                    }
                    passes++;
                    lost += stale > 0;
                    undrawn += missing > 0;
                    cleared += wiped > 0;
                    if (!first && (stale || missing || wiped))
                        first = [NSString stringWithFormat:@"%s, order %s, pass %d: %d pixels not cleared, %d not drawn, %d cleared though loaded",
                                                           depth ? "depth" : "color", order, i + 1, stale, missing, wiped];
                }
            }
        if (first) return FAIL(bug, "%s: of %d passes %d lost their clear, %d a draw, %d what they loaded; the first: %s", name, passes, lost, undrawn, cleared, first.UTF8String);
        return PASS(bug, "%s: %d passes in %zu orders of ordinary and parallel passes clear, load and draw right", name, passes, sizeof kOrders / sizeof *kOrders * 2);
    }
}
