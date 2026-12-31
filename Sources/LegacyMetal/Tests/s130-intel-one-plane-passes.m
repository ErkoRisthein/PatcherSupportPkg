// s130-intel-one-plane-passes: a pass that attaches only the depth, or only the stencil, of a combined texture must leave the other plane as it was.
// Our cure for passes on stencil levels and slices goes through a temporary texture and copied both planes back, the one that wasn't attached with
// whatever the temporary held. Fix: LegacyMetalCompat/IntelStencilTargets.m. Checks: levels and slices of Depth32Float_Stencil8 textures, cleared and
// drawn with one plane attached; then both planes of all levels and slices are copied out. Argument: GPU name.
#import "repro.h"

enum { kSide = 48, kLevels = 2, kSlices = 6 };
static const float kDepthBefore = 0.25f, kDepthCleared = 1, kDepthDrawn = 0.5f;
enum { kStencilBefore = 64, kStencilCleared = 255, kStencilDrawn = 128 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.5, 1); }\n";
static const struct { MTLTextureType type; NSUInteger levels, slices; const char *name; } kShapes[] = {
    {MTLTextureType2D, kLevels, 1, "2D with levels"}, {MTLTextureType2DArray, 1, kSlices, "array"}, {MTLTextureType2DArray, kLevels, kSlices, "array with levels"},
    {MTLTextureTypeCube, 1, kSlices, "cube"}, {MTLTextureTypeCube, kLevels, kSlices, "cube with levels"}};
enum { kShapeCount = sizeof kShapes / sizeof *kShapes };
typedef struct { BOOL depth, stencil, clears, draws; } Work;  // depth, stencil: attached

static void encodePass(id<MTLCommandBuffer> commands, id<MTLTexture> texture, NSUInteger level, NSUInteger slice, Work work, BOOL first, id<MTLRenderPipelineState> pipeline) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    for (int i = 0; i < 2; i++) {
        if (i ? !work.stencil : !work.depth) continue;
        MTLRenderPassAttachmentDescriptor *a = i ? (id)pass.stencilAttachment : (id)pass.depthAttachment;
        a.texture = texture, a.level = level, a.slice = slice, a.loadAction = work.clears ? MTLLoadActionClear : MTLLoadActionLoad, a.storeAction = MTLStoreActionStore;
    }
    pass.depthAttachment.clearDepth = first ? kDepthBefore : kDepthCleared;
    pass.stencilAttachment.clearStencil = first ? kStencilBefore : kStencilCleared;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    if (work.draws) {
        MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
        d.depthCompareFunction = MTLCompareFunctionAlways, d.depthWriteEnabled = work.depth;
        if (work.stencil) {
            MTLStencilDescriptor *replaces = [MTLStencilDescriptor new];
            replaces.depthStencilPassOperation = MTLStencilOperationReplace;
            d.frontFaceStencil = d.backFaceStencil = replaces;
        }
        [encoder setRenderPipelineState:pipeline];
        [encoder setDepthStencilState:[texture.device newDepthStencilStateWithDescriptor:d]];
        [encoder setStencilReferenceValue:kStencilDrawn];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [encoder endEncoding];
}
static id<MTLBuffer> copyOut(id<MTLBlitCommandEncoder> blit, id<MTLTexture> texture, NSUInteger level, NSUInteger slice, BOOL stencil) {
    const NSUInteger side = texture.width >> level, row = side * (stencil ? 1 : sizeof(float));
    id<MTLBuffer> found = [texture.device newBufferWithLength:row * side options:MTLResourceStorageModeShared];
    [blit copyFromTexture:texture sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(side, side, 1) toBuffer:found
        destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * side options:stencil ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil];
    return found;
}
static NSString *whatIsWrong(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, int shape, NSUInteger level, NSUInteger slice, Work work) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = kShapes[shape].type, d.pixelFormat = MTLPixelFormatDepth32Float_Stencil8, d.width = d.height = kSide, d.mipmapLevelCount = kShapes[shape].levels;
    if (d.textureType == MTLTextureType2DArray) d.arrayLength = kShapes[shape].slices;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [queue.device newTextureWithDescriptor:d];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    for (NSUInteger l = 0; l < kShapes[shape].levels; l++) for (NSUInteger s = 0; s < kShapes[shape].slices; s++)
        encodePass(commands, texture, l, s, (Work){YES, YES, .clears = YES}, YES, nil);
    encodePass(commands, texture, level, slice, work, NO, pipeline);
    id<MTLBuffer> found[2][kLevels][kSlices];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (int i = 0; i < 2; i++) for (NSUInteger l = 0; l < kShapes[shape].levels; l++) for (NSUInteger s = 0; s < kShapes[shape].slices; s++)
        found[i][l][s] = copyOut(blit, texture, l, s, i);
    [blit endEncoding];
    if (!reproRun(commands)) return commands.error.localizedDescription ?: @"the commands failed";
    for (NSUInteger l = 0; l < kShapes[shape].levels; l++) for (NSUInteger s = 0; s < kShapes[shape].slices; s++) {
        const BOOL isTarget = l == level && s == slice;
        const float depth = !isTarget || !work.depth ? kDepthBefore : work.draws ? kDepthDrawn : kDepthCleared;
        const int stencil = !isTarget || !work.stencil ? kStencilBefore : work.draws ? kStencilDrawn : kStencilCleared;
        const NSUInteger side = kSide >> l;
        for (NSUInteger i = 0; i < side * side; i++) {
            const float gotDepth = ((const float *)found[0][l][s].contents)[i];
            const int gotStencil = ((const uint8_t *)found[1][l][s].contents)[i];
            if (gotDepth != depth) return [NSString stringWithFormat:@"depth of level %lu, slice %lu is %g at (%lu,%lu), want %g", l, s, gotDepth, i % side, i / side, depth];
            if (gotStencil != stencil) return [NSString stringWithFormat:@"stencil of level %lu, slice %lu is %d at (%lu,%lu), want %d", l, s, gotStencil, i % side, i / side, stencil];
        }
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s130-intel-one-plane-passes";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (int plane = 0; plane < 2; plane++) {
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"];
        plane ? (p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8) : (p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8);
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:p error:&error];
        if (!pipeline) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        for (int shape = 0; shape < kShapeCount; shape++) for (NSUInteger level = 0; level < kShapes[shape].levels; level++)
            for (NSUInteger slice = 0; slice < kShapes[shape].slices; slice += 2) for (int how = 1; how < 4; how++, checks++) @autoreleasepool {
                const Work work = {!plane, plane, how & 1, how & 2};
                NSString *wrong = whatIsWrong(queue, pipeline, shape, level, slice, work);
                if (!wrong) continue;
                wrong = [NSString stringWithFormat:@"%s, only %s of level %lu, slice %lu %s%s: %@", kShapes[shape].name, plane ? "stencil" : "depth", level, slice,
                                                   work.clears ? "cleared" : "loaded", work.draws ? " and drawn" : "", wrong];
                if (getenv("SHOW")) printf("%s\n", wrong.UTF8String);
                if (!failures++) first = wrong;
            }
    }
    if (failures) return FAIL(bug, "%s: %d of %d passes wrong, first %s", name, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d passes with one plane attached left the other alone", name, checks);
}}
