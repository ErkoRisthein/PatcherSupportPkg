// n70-kepler-depth-clamp-range: with MTLDepthClipModeClamp, depth has to be clamped to the viewport's depth range. The Kepler driver has the GPU
// clamp it to [0, 1] and never sends the ranges. Fix: tools/fix_kepler_driver.py and LegacyMetalCompat/Kepler.m, item 95. Checks the depth that 64
// small viewports of one pass get, for several ranges (also reversed) and depths outside of them: with the mode set once, set again for
// each viewport, alternating with clipping (which draws nothing out there), with 16 viewports at once, after thousands of changes in one pass
// (the fix writes into the driver's command space), and in a pass that clips, right after one that clamped. Argument: GPU name.
#import "repro.h"

static const char *const bug = "n70-kepler-depth-clamp-range";
enum { kSide = 64, kCell = 8, kCells = 64, kMany = 6000 };
static const float kClear = 0.123f;
static const float kRanges[][2] = {{0, 1}, {0.25, 0.75}, {0, 0.5}, {0.5, 1}, {0.75, 0.25}, {1, 0}, {0.4, 0.4}};
static const float kDepths[] = {-0.5, 0, 0.5, 1, 1.5, 40, -40, 0.3, 1.01};
enum { kOnce, kEach, kAlternating, kArray, kManyChanges, kClipsAfter, kWays };
static const char *const kNames[] = {"the mode set once", "the mode set for each viewport", "clamping and clipping in turn", "16 viewports at once",
                                     "6000 changes in one pass", "a pass that clips after one that clamps"};

static MTLViewport viewport(int i) {
    const float *range = kRanges[i % 7];
    return (MTLViewport){i % 8 * kCell, i / 8 * kCell, kCell, kCell, range[0], range[1]};
}
static float depth(int i) { return kDepths[i % 9]; }
static float expected(int i, BOOL clips) {
    const float *range = kRanges[i % 7], z = depth(i);
    if (clips && (z < 0 || z > 1)) return kClear;
    return fminf(fmaxf(range[0] + z * (range[1] - range[0]), fminf(range[0], range[1])), fmaxf(range[0], range[1]));
}
static BOOL clips(int way, int i) { return way == kClipsAfter || (way == kAlternating && i % 2); }

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 position [[position]]; uint viewport [[viewport_array_index]]; };\n"
    "vertex V v(uint i [[vertex_id]], uint n [[instance_id]], constant float *z [[buffer(0)]]) {\n"
    "    return {float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, z[n], 1), n};\n}\n";

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
    if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
    MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
    rd.vertexFunction = [lib newFunctionWithName:@"v"];
    rd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    rd.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
    id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:rd error:&err];
    if (!pipeline) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = MTLCompareFunctionAlways;
    dd.depthWriteEnabled = YES;
    id<MTLDepthStencilState> writes = [dev newDepthStencilStateWithDescriptor:dd];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:kSide height:kSide mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int wrong = 0, checked = 0;
    NSString *first = nil;
    for (int way = 0; way < kWays; way++) {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLTexture> target = nil;
        for (int pass = way == kClipsAfter ? 0 : 1; pass < 2; pass++) {
            target = [dev newTextureWithDescriptor:td];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.depthAttachment.texture = target;
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.clearDepth = kClear;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setRenderPipelineState:pipeline];
            [re setDepthStencilState:writes];
            const BOOL clamps = way != kClipsAfter || !pass;
            if (clamps) [re setDepthClipMode:MTLDepthClipModeClamp];
            if (way == kArray) {
                for (int i = 0; i < kCells; i += 16) {
                    MTLViewport viewports[16];
                    float z[16];
                    for (int k = 0; k < 16; k++) viewports[k] = viewport(i + k), z[k] = depth(i + k);
                    [re setViewports:viewports count:16];
                    [re setVertexBytes:z length:sizeof z atIndex:0];
                    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:16];
                }
            } else {
                for (int n = way == kManyChanges ? kMany : kCells; n-- > 0;) {  // the last 64 draw what counts, all others something else there
                    const int i = n % kCells;
                    const float z = n < kCells ? depth(i) : 0.9f;
                    if (way == kEach || way == kAlternating || way == kManyChanges)
                        [re setDepthClipMode:clips(way, i) ? MTLDepthClipModeClip : MTLDepthClipModeClamp];
                    [re setViewport:viewport(i)];
                    [re setVertexBytes:&z length:sizeof z atIndex:0];
                    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
            }
            [re endEncoding];
        }
        id<MTLBuffer> out = [dev newBufferWithLength:kSide * kSide * 4 options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        [be copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
                   toBuffer:out destinationOffset:0 destinationBytesPerRow:kSide * 4 destinationBytesPerImage:kSide * kSide * 4];
        [be endEncoding];
        if (!reproRun(cb)) return FAIL(bug, "%s: %s: command buffer failed: %s", name, kNames[way], cb.error.localizedDescription.UTF8String);
        const float *px = out.contents;
        for (int y = 0; y < kSide; y++)
            for (int x = 0; x < kSide; x++, checked++) {
                const int i = y / kCell * 8 + x / kCell;
                const float want = expected(i, clips(way, i)), got = px[y * kSide + x];
                if (fabsf(got - want) < 1e-4f) continue;
                if (!wrong++)
                    first = [NSString stringWithFormat:@"%s: depth %g through the range %g to %g gives %g, want %g", kNames[way], depth(i), kRanges[i % 7][0],
                                                       kRanges[i % 7][1], got, want];
            }
    }
    if (wrong) return FAIL(bug, "%s: %d of %d pixels wrong, first %s", name, wrong, checked, first.UTF8String);
    return PASS(bug, "%s: depth is clamped to each viewport's range, and clipped where it should be (%d pixels)", name, checked);
}}
