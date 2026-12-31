// n102-kepler-depth-in-parallel-passes: the parts of a parallel render pass, and the passes after it, were depth-tested against the coarse depth (ZCULL) from
// before the pass on Kepler, since its driver doesn't store that at the end of a part: farther objects covered nearer ones, or nearer ones were missing.
// Draws twice with each pair of depth tests and values, in two parts or in a part and a later pass, in passes that load or clear a texture that was drawn
// into before; the depth must be what the tests say. Fix: LegacyMetalCompat, item 108, LEGACY_METAL_KEPLER_PARALLEL_DEPTH. Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kWide = 256, kHigh = 64, kX = 20, kY = 5, kX1 = 220, kY1 = 55 };
static NSString *const kSource = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "vertex float4 full(uint i [[vertex_id]], constant float &z [[buffer(0)]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, z, 1); }\n";
static BOOL passes(MTLCompareFunction test, float value, float old) { return ((test & 1) && value < old) || ((test & 2) && value == old) || ((test & 4) && value > old); }

int main(int argc, char **argv) { @autoreleasepool {
    const char *const bug = "n102-kepler-depth-in-parallel-passes";
    id<MTLDevice> device = reproDevice(argc, argv, "NVIDIA");
    if (!device) return SKIP(bug, "no such GPU");
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s", error.localizedDescription.UTF8String);
    static const struct { MTLPixelFormat format; const char *name; } kFormats[] = {{MTLPixelFormatDepth32Float, "Depth32Float"}, {MTLPixelFormatDepth16Unorm, "Depth16Unorm"},
                                                                                   {MTLPixelFormatDepth32Float_Stencil8, "Depth32Float_Stencil8"}};
    static const MTLCompareFunction kTests[] = {MTLCompareFunctionLess, MTLCompareFunctionLessEqual, MTLCompareFunctionGreater, MTLCompareFunctionGreaterEqual, MTLCompareFunctionAlways};
    static const float kBefore[] = {0.125f, 0.875f}, kValues[] = {0.25f, 0.5f, 0.75f};
    NSMutableArray<id<MTLDepthStencilState>> *tests = [NSMutableArray array];
    for (int t = 0; t < 5; t++) {
        MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
        d.depthCompareFunction = kTests[t], d.depthWriteEnabled = YES;
        [tests addObject:[device newDepthStencilStateWithDescriptor:d]];
    }
    id<MTLCommandQueue> queue = [device newCommandQueue];
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (int f = 0; f < 3; f++) {
        const BOOL stencil = kFormats[f].format == MTLPixelFormatDepth32Float_Stencil8;
        const NSUInteger size = kFormats[f].format == MTLPixelFormatDepth16Unorm ? 2 : 4;
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"], p.depthAttachmentPixelFormat = kFormats[f].format;
        if (stencil) p.stencilAttachmentPixelFormat = kFormats[f].format;
        id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:p error:&error];
        if (!pipeline) return FAIL(bug, "%s", error.localizedDescription.UTF8String);
        for (int clears = 0; clears < 2; clears++) for (int later = 0; later < 2; later++) for (int before = 0; before < 2; before++)
            for (int one = 0; one < 5; one++) for (int two = 0; two < 5; two++) @autoreleasepool {
                id<MTLCommandBuffer> commands = [queue commandBuffer];
                NSMutableArray<id<MTLBuffer>> *found = [NSMutableArray array];
                for (int v = 0; v < 9; v++) {
                    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kFormats[f].format width:kWide height:kHigh mipmapped:NO];
                    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget;
                    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
                    MTLRenderPassDescriptor *(^pass)(MTLLoadAction) = ^(MTLLoadAction load) {
                        MTLRenderPassDescriptor *made = [MTLRenderPassDescriptor renderPassDescriptor];
                        made.depthAttachment.texture = texture, made.depthAttachment.clearDepth = 0.5;
                        made.depthAttachment.loadAction = load, made.depthAttachment.storeAction = MTLStoreActionStore;
                        if (stencil) made.stencilAttachment.texture = texture, made.stencilAttachment.loadAction = load, made.stencilAttachment.storeAction = MTLStoreActionStore;
                        return made;
                    };
                    void (^draw)(id<MTLRenderCommandEncoder>, int, float, BOOL) = ^(id<MTLRenderCommandEncoder> encoder, int test, float value, BOOL part) {
                        [encoder setRenderPipelineState:pipeline];
                        [encoder setDepthStencilState:tests[(NSUInteger)test]];
                        if (part) [encoder setScissorRect:(MTLScissorRect){kX, kY, kX1 - kX, kY1 - kY}];
                        [encoder setVertexBytes:&value length:sizeof value atIndex:0];
                        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [encoder endEncoding];
                    };
                    draw([commands renderCommandEncoderWithDescriptor:pass(MTLLoadActionClear)], 4, kBefore[before], NO);
                    id<MTLParallelRenderCommandEncoder> parallel = [commands parallelRenderCommandEncoderWithDescriptor:pass(clears ? MTLLoadActionClear : MTLLoadActionLoad)];
                    draw([parallel renderCommandEncoder], one, kValues[v / 3], YES);
                    if (!later) draw([parallel renderCommandEncoder], two, kValues[v % 3], NO);
                    [parallel endEncoding];
                    if (later) draw([commands renderCommandEncoderWithDescriptor:pass(MTLLoadActionLoad)], two, kValues[v % 3], NO);
                    [found addObject:[device newBufferWithLength:kWide * kHigh * size options:MTLResourceStorageModeShared]];
                    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
                    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kWide, kHigh, 1) toBuffer:found[(NSUInteger)v]
                         destinationOffset:0 destinationBytesPerRow:kWide * size destinationBytesPerImage:kWide * kHigh * size options:stencil ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone];
                    [blit endEncoding];
                }
                [commands commit];
                [commands waitUntilCompleted];
                if (commands.error) return FAIL(bug, "%s", commands.error.localizedDescription.UTF8String);
                for (int v = 0; v < 9; v++) {
                    float expected[2];  // outside and inside the first draw
                    for (int inside = 0; inside < 2; inside++) {
                        expected[inside] = clears ? 0.5f : kBefore[before];
                        if (inside && passes(kTests[one], kValues[v / 3], expected[inside])) expected[inside] = kValues[v / 3];
                        if (passes(kTests[two], kValues[v % 3], expected[inside])) expected[inside] = kValues[v % 3];
                    }
                    int wrong = 0;
                    const void *const depths = found[(NSUInteger)v].contents;
                    for (int y = 0; y < kHigh; y++) for (int x = 0; x < kWide; x++) {
                        const float depth = size == 2 ? ((const uint16_t *)depths)[y * kWide + x] / 65535.0f : ((const float *)depths)[y * kWide + x];
                        wrong += fabsf(depth - expected[x >= kX && x < kX1 && y >= kY && y < kY1]) > 1e-4f;
                    }
                    checks++;
                    if (wrong && !failures++)
                        first = [NSString stringWithFormat:@"%s, %s pass, %g before, then %g with test %lu and %g with test %lu in %s: %d of %d pixels", kFormats[f].name, clears ? "clearing" : "loading",
                                                           kBefore[before], kValues[v / 3], (unsigned long)kTests[one], kValues[v % 3], (unsigned long)kTests[two],
                                                           later ? "a later pass" : "the next part", wrong, kWide * kHigh];
                }
            }
    }
    if (failures) return FAIL(bug, "%s: %d of %d depth textures wrong, first %s", device.name.UTF8String, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d depth textures drawn in parallel passes right", device.name.UTF8String, checks);
}}
