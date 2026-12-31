// s134-intel-stencil-place: in a pass with a stencil but no depth, Ivy Bridge's driver cleared and drew the stencil somewhere else, or not at all, where the
// color target was a level of its texture, or part of an array, a cube or a 3D texture. Fix: LegacyMetalCompat, IntelStencilTargets.m
// (LEGACY_METAL_INTEL_PASSES=0 turns off all changes to passes).
// Checks: Stencil8 and stencil-only Depth32Float_Stencil8, whole or as a level or slice, with color targets of all types: the stencil and the color of a clear
// and a draw, and that the stencil's other levels and slices keep what they held. Argument: GPU name (default: Intel).
#import "repro.h"

static const char *const bug = "s134-intel-stencil-place";
enum { W = 48, H = 48, kCleared = 0x5b, kDrawn = 3, kOther = 0x3e };
typedef struct { const char *name; MTLTextureType type; NSUInteger layers, level, slice, plane; } Place;
static const Place kColors[] = {{"2D", MTLTextureType2D, 1, 0, 0, 0}, {"2D level 1", MTLTextureType2D, 1, 1, 0, 0}, {"2D level 3", MTLTextureType2D, 1, 3, 0, 0},
                                {"array slice 0", MTLTextureType2DArray, 3, 0, 0, 0}, {"array slice 2", MTLTextureType2DArray, 3, 0, 2, 0}, {"array slice 1 level 2", MTLTextureType2DArray, 3, 2, 1, 0},
                                {"cube face 0", MTLTextureTypeCube, 1, 0, 0, 0}, {"cube face 4", MTLTextureTypeCube, 1, 0, 4, 0}, {"cube face 5 level 1", MTLTextureTypeCube, 1, 1, 5, 0},
                                {"3D plane 0", MTLTextureType3D, 4, 0, 0, 0}, {"3D plane 3", MTLTextureType3D, 4, 0, 0, 3}, {"3D plane 1 level 1", MTLTextureType3D, 4, 1, 0, 1}};
static const Place kStencils[] = {{"whole", MTLTextureType2D, 1, 0, 0, 0}, {"level 1", MTLTextureType2D, 1, 1, 0, 0}, {"level 2", MTLTextureType2D, 1, 2, 0, 0},
                                  {"slice 2", MTLTextureType2DArray, 3, 0, 2, 0}, {"slice 1 level 1", MTLTextureType2DArray, 3, 1, 1, 0}};
enum { kColorCount = sizeof kColors / sizeof *kColors, kStencilCount = sizeof kStencils / sizeof *kStencils };

static id<MTLTexture> textureFor(id<MTLDevice> device, MTLPixelFormat format, const Place *p) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:W << p->level height:H << p->level mipmapped:NO];
    d.textureType = p->type, d.mipmapLevelCount = p->level + 2;
    if (p->type == MTLTextureType3D) d.depth = p->layers << p->level;
    else d.arrayLength = p->layers;
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}
static void attach(MTLRenderPassAttachmentDescriptor *a, id<MTLTexture> texture, const Place *p) {
    a.texture = texture, a.level = p->level, a.slice = p->slice, a.depthPlane = p->plane;
    a.loadAction = MTLLoadActionClear, a.storeAction = MTLStoreActionStore;
}
// nil: all right
static NSString *whatIsWrong(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, id<MTLDepthStencilState> state, MTLPixelFormat format, const Place *colorPlace, const Place *stencilPlace) {
    id<MTLDevice> device = queue.device;
    const MTLBlitOption option = format == MTLPixelFormatStencil8 ? MTLBlitOptionNone : MTLBlitOptionStencilFromDepthStencil;
    id<MTLTexture> color = textureFor(device, MTLPixelFormatRGBA8Unorm, colorPlace), stencil = textureFor(device, format, stencilPlace);
    const NSUInteger levels = stencil.mipmapLevelCount, slices = stencil.arrayLength, most = stencil.width * stencil.height;
    id<MTLBuffer> old = [device newBufferWithLength:most options:MTLResourceStorageModeShared], colors = [device newBufferWithLength:W * H * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> found = [device newBufferWithLength:most * levels * slices options:MTLResourceStorageModeShared];
    memset(old.contents, kOther, old.length);
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (NSUInteger level = 0; level < levels; level++) for (NSUInteger slice = 0; slice < slices; slice++) {
        const NSUInteger w = stencil.width >> level, h = stencil.height >> level;
        [blit copyFromBuffer:old sourceOffset:0 sourceBytesPerRow:w sourceBytesPerImage:w * h sourceSize:MTLSizeMake(w, h, 1) toTexture:stencil destinationSlice:slice destinationLevel:level
             destinationOrigin:MTLOriginMake(0, 0, 0) options:option];
    }
    [blit endEncoding];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    attach(pass.colorAttachments[0], color, colorPlace), pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
    attach(pass.stencilAttachment, stencil, stencilPlace), pass.stencilAttachment.clearStencil = kCleared;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    [encoder setDepthStencilState:state];
    [encoder setStencilReferenceValue:kDrawn];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [encoder endEncoding];
    blit = [commands blitCommandEncoder];
    for (NSUInteger level = 0; level < levels; level++) for (NSUInteger slice = 0; slice < slices; slice++) {
        const NSUInteger w = stencil.width >> level, h = stencil.height >> level;
        [blit copyFromTexture:stencil sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:found destinationOffset:(level * slices + slice) * most
            destinationBytesPerRow:w destinationBytesPerImage:w * h options:option];
    }
    [blit copyFromTexture:color sourceSlice:colorPlace->slice sourceLevel:colorPlace->level sourceOrigin:MTLOriginMake(0, 0, colorPlace->plane) sourceSize:MTLSizeMake(W, H, 1) toBuffer:colors destinationOffset:0
        destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4];
    [blit endEncoding];
    if (!reproRun(commands)) return commands.error.localizedDescription;
    for (NSUInteger level = 0; level < levels; level++) for (NSUInteger slice = 0; slice < slices; slice++) {
        const BOOL isTarget = level == stencilPlace->level && slice == stencilPlace->slice;
        const uint8_t *texels = (const uint8_t *)found.contents + (level * slices + slice) * most;
        const NSUInteger w = stencil.width >> level, h = stencil.height >> level;
        for (NSUInteger i = 0; i < w * h; i++) {
            const int wanted = !isTarget ? kOther : i % w < w / 2 ? kDrawn : kCleared;
            if (texels[i] != wanted) return [NSString stringWithFormat:@"%s is %d at (%lu,%lu), not %d", isTarget ? "the stencil" : "another level or slice of the stencil", texels[i], i % w, i / w, wanted];
        }
    }
    for (NSUInteger i = 0; i < W * H; i++) {
        const uint32_t texel = ((const uint32_t *)colors.contents)[i], wanted = i % W < W / 2 ? 0xff0000ff : 0xffff0000;
        if (texel != wanted) return [NSString stringWithFormat:@"the color is %08x at (%lu,%lu), not %08x", texel, i % W, i / W, wanted];
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "Intel");
    if (!device) return SKIP(bug, "no such GPU");
    const char *name = device.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:@"using namespace metal;\n"
        "vertex float4 leftHalf(uint id [[vertex_id]]) { return float4(id & 1 ? 0.0 : -1.0, id & 2 ? 1.0 : -1.0, 0.5, 1); }\n"
        "fragment float4 red() { return float4(1, 0, 0, 1); }\n" options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    MTLDepthStencilDescriptor *stencilTest = [MTLDepthStencilDescriptor new];
    stencilTest.frontFaceStencil.depthStencilPassOperation = stencilTest.backFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
    id<MTLDepthStencilState> state = [device newDepthStencilStateWithDescriptor:stencilTest];
    id<MTLCommandQueue> queue = [device newCommandQueue];
    static const MTLPixelFormat kFormats[] = {MTLPixelFormatStencil8, MTLPixelFormatDepth32Float_Stencil8};
    static const char *const kFormatNames[] = {"Stencil8", "Depth32Float_Stencil8 as stencil"};
    int checks = 0, wrongCount = 0;
    NSString *first = nil;
    for (int f = 0; f < 2; f++) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"leftHalf"], d.fragmentFunction = [library newFunctionWithName:@"red"];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm, d.stencilAttachmentPixelFormat = kFormats[f];
        id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:d error:&error];
        if (!pipeline) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        for (int c = 0; c < kColorCount; c++) for (int s = 0; s < kStencilCount; s++) @autoreleasepool {
            NSString *wrong = whatIsWrong(queue, pipeline, state, kFormats[f], &kColors[c], &kStencils[s]);
            checks++;
            if (wrong && !wrongCount++) first = [NSString stringWithFormat:@"%s, %s, with color in %s: %@", kFormatNames[f], kStencils[s].name, kColors[c].name, wrong];
        }
    }
    if (wrongCount) return FAIL(bug, "%s: %d of %d passes wrong, first %s", name, wrongCount, checks, first.UTF8String);
    return PASS(bug, "%s: %d passes without depth drew color and stencil where they belong", name, checks);
} }
