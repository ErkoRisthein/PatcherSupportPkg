// s129-intel-layered-levels: a pass with several layers (renderTargetArrayLength) must clear and draw all of them, at every level. The Ivy Bridge
// driver loses most of them in depth textures with levels and in small levels of 3D textures. And our own cures for passes on levels and
// slices, which go through a temporary texture, kept the first layer alone: of color at levels above 0, and of stencil. Fix:
// LegacyMetalCompat/IntelRenderPasses.m, IntelColorTargets.m and IntelStencilTargets.m. Checks: layered clears, draws and both on each level of
// arrays, cubes and 3D textures of color, depth and stencil; every slice of every level is copied out. Argument: GPU name. SHOW=1 prints all faults.
#import "repro.h"

enum { kLevels = 3, kMostSlices = 8 };
static const NSUInteger kSides[] = {16, 33, 64, 68};  // stencil arrays of 16n + 1 rows are laid out wrong: 33, and 17 at level 2 of 68
enum { kSideCount = sizeof kSides / sizeof *kSides };
typedef enum { kClears = 1, kDraws = 2, kClearsAndDraws = 3, kClearsStencilAlone = 4 } Work;  // the last: loads the depth beside it
typedef enum { kColorPlane, kDepthPlane, kStencilPlane } Plane;
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\nstruct Corner { float4 position [[position]]; uint layer [[render_target_array_index]]; };\n"
    "vertex Corner full(uint i [[vertex_id]], uint layer [[instance_id]]) { return {float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.5, 1), layer}; }\n"
    "fragment float4 gray() { return 0.5; }\n";

typedef struct { MTLPixelFormat format; const char *name; BOOL color, depth, stencil; } Format;
static const Format kFormats[] = {
    {MTLPixelFormatR8Unorm, "R8Unorm", YES}, {MTLPixelFormatBGRA8Unorm, "BGRA8Unorm", YES}, {MTLPixelFormatRGBA32Float, "RGBA32Float", YES},
    {MTLPixelFormatDepth16Unorm, "Depth16Unorm", NO, YES}, {MTLPixelFormatDepth32Float, "Depth32Float", NO, YES},
    {MTLPixelFormatDepth32Float_Stencil8, "Depth32Float_Stencil8", NO, YES, YES}, {MTLPixelFormatStencil8, "Stencil8", NO, NO, YES}};
static const struct { MTLTextureType type; const char *name; } kShapes[] = {{MTLTextureType2DArray, "array"}, {MTLTextureTypeCube, "cube"}, {MTLTextureType3D, "3D"}};

static const char *const kWorkNames[] = {[kClears] = "cleared", [kDraws] = "drawn", [kClearsAndDraws] = "cleared and drawn", [kClearsStencilAlone] = "only stencil cleared"};
typedef struct { const Format *format; MTLTextureType type; const char *shape; NSUInteger side, levels, level; Work work; } Case;
static NSUInteger slicesAt(const Case *c, NSUInteger level) { return c->type == MTLTextureType3D ? kMostSlices >> level : 6; }
static NSUInteger texelBytes(const Format *f, Plane plane) {
    if (plane == kStencilPlane || f->format == MTLPixelFormatR8Unorm) return 1;
    return f->format == MTLPixelFormatRGBA32Float ? 16 : f->format == MTLPixelFormatDepth16Unorm ? 2 : 4;
}
static float firstChannel(const Format *f, Plane plane, const uint8_t *texel) {
    if (plane == kStencilPlane || (plane == kColorPlane && f->format != MTLPixelFormatRGBA32Float)) return texel[0] / 255.f;
    if (f->format == MTLPixelFormatDepth16Unorm) return (texel[0] | texel[1] << 8) / 65535.f;
    float value;
    memcpy(&value, texel, sizeof value);
    return value;
}

static MTLRenderPassDescriptor *passOn(id<MTLTexture> texture, const Case *c, NSUInteger level, NSUInteger slice, BOOL clears, float value) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassAttachmentDescriptor *attachments[] = {pass.colorAttachments[0], pass.depthAttachment, pass.stencilAttachment};
    const BOOL uses[] = {c->format->color, c->format->depth, c->format->stencil};
    for (int i = 0; i < 3; i++) {
        if (!uses[i]) continue;
        MTLRenderPassAttachmentDescriptor *a = attachments[i];
        a.texture = texture, a.level = level, a.loadAction = clears ? MTLLoadActionClear : MTLLoadActionLoad, a.storeAction = MTLStoreActionStore;
        c->type == MTLTextureType3D ? (a.depthPlane = slice) : (a.slice = slice);
    }
    pass.colorAttachments[0].clearColor = MTLClearColorMake(value, value, value, value);
    pass.depthAttachment.clearDepth = value;
    pass.stencilAttachment.clearStencil = (uint32_t)lrintf(value * 255);
    return pass;
}
static void drawLayers(id<MTLRenderCommandEncoder> encoder, id<MTLRenderPipelineState> pipeline, const Case *c) {
    if (!c->format->color) {
        MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
        d.depthCompareFunction = MTLCompareFunctionAlways, d.depthWriteEnabled = c->format->depth;
        if (c->format->stencil) {
            MTLStencilDescriptor *replaces = [MTLStencilDescriptor new];
            replaces.depthStencilPassOperation = MTLStencilOperationReplace;
            d.frontFaceStencil = d.backFaceStencil = replaces;
        }
        [encoder setDepthStencilState:[encoder.device newDepthStencilStateWithDescriptor:d]];
        [encoder setStencilReferenceValue:128];
    }
    [encoder setRenderPipelineState:pipeline];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:slicesAt(c, c->level)];
}
static id<MTLBuffer> copyOut(id<MTLBlitCommandEncoder> blit, id<MTLTexture> texture, const Case *c, Plane plane, NSUInteger level, NSUInteger slice) {
    const NSUInteger side = c->side >> level, row = side * texelBytes(c->format, plane);
    const BOOL is3D = c->type == MTLTextureType3D, isCombined = c->format->depth && c->format->stencil;
    id<MTLBuffer> found = [blit.device newBufferWithLength:row * side options:MTLResourceStorageModeShared];
    [blit copyFromTexture:texture sourceSlice:is3D ? 0 : slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, is3D ? slice : 0) sourceSize:MTLSizeMake(side, side, 1)
                 toBuffer:found destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * side
                  options:!isCombined ? MTLBlitOptionNone : plane == kStencilPlane ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil];
    return found;
}
static NSString *whatIsWrong(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, const Case *c) {
    const float kBefore = 0.25f, kCleared = 1, kDrawn = 0.5f;
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = c->type, d.pixelFormat = c->format->format, d.width = d.height = c->side, d.mipmapLevelCount = c->levels;
    if (c->type == MTLTextureType2DArray) d.arrayLength = slicesAt(c, 0);
    if (c->type == MTLTextureType3D) d.depth = kMostSlices;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [queue.device newTextureWithDescriptor:d];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    for (NSUInteger level = 0; level < c->levels; level++) for (NSUInteger slice = 0; slice < slicesAt(c, level); slice++)
        [[commands renderCommandEncoderWithDescriptor:passOn(texture, c, level, slice, YES, kBefore)] endEncoding];
    MTLRenderPassDescriptor *layered = passOn(texture, c, c->level, 0, c->work != kDraws, kCleared);
    if (c->work == kClearsStencilAlone) layered.depthAttachment.loadAction = MTLLoadActionLoad;
    layered.renderTargetArrayLength = slicesAt(c, c->level);
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:layered];
    if (c->work & kDraws) drawLayers(encoder, pipeline, c);
    [encoder endEncoding];
    id<MTLBuffer> found[3][kLevels][kMostSlices];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    const BOOL uses[] = {c->format->color, c->format->depth, c->format->stencil};
    for (Plane plane = kColorPlane; plane <= kStencilPlane; plane++) for (NSUInteger level = 0; uses[plane] && level < c->levels; level++)
        for (NSUInteger slice = 0; slice < slicesAt(c, level); slice++) found[plane][level][slice] = copyOut(blit, texture, c, plane, level, slice);
    [blit endEncoding];
    if (!reproRun(commands)) return commands.error.localizedDescription ?: @"the commands failed";
    static const char *const kPlanes[] = {"color", "depth", "stencil"};
    for (Plane plane = kColorPlane; plane <= kStencilPlane; plane++) for (NSUInteger level = 0; uses[plane] && level < c->levels; level++)
        for (NSUInteger slice = 0; slice < slicesAt(c, level); slice++) {
            const BOOL isLeft = level != c->level || (plane == kDepthPlane && c->work == kClearsStencilAlone);
            const float want = isLeft ? kBefore : c->work & kDraws ? kDrawn : kCleared;
            const NSUInteger side = c->side >> level, bytes = texelBytes(c->format, plane);
            for (NSUInteger i = 0; i < side * side; i++) {
                const float got = firstChannel(c->format, plane, (const uint8_t *)found[plane][level][slice].contents + i * bytes);
                if (fabsf(got - want) > 0.005f) return [NSString stringWithFormat:@"%s of level %lu, slice %lu is %.3f at (%lu,%lu), want %.3f", kPlanes[plane], level, slice, got, i % side, i / side, want];
            }
        }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s129-intel-layered-levels";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (size_t f = 0; f < sizeof kFormats / sizeof *kFormats; f++) {
        const Format *format = &kFormats[f];
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"], p.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
        if (format->color) p.colorAttachments[0].pixelFormat = format->format, p.fragmentFunction = [library newFunctionWithName:@"gray"];
        if (format->depth) p.depthAttachmentPixelFormat = format->format;
        if (format->stencil) p.stencilAttachmentPixelFormat = format->format;
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:p error:&error];
        if (!pipeline) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        for (int s = 0; s < (format->color ? 3 : 2); s++) for (NSUInteger levels = 1; levels <= kLevels; levels += kLevels - 1) for (int k = 0; k < kSideCount; k++)
            for (NSUInteger level = 0; level < levels; level++) for (Work work = kClears; work <= (format->depth && format->stencil ? kClearsStencilAlone : kClearsAndDraws); work++, checks++) @autoreleasepool {
                const NSUInteger side = kSides[k];
                const Case c = {format, kShapes[s].type, kShapes[s].name, side, levels, level, work};
                NSString *wrong = whatIsWrong(queue, pipeline, &c);
                if (!wrong) continue;
                wrong = [NSString stringWithFormat:@"%s %s %lux%lu of %lu levels, level %lu %s: %@", format->name, c.shape, side, side, levels, level,
                                                   kWorkNames[work], wrong];
                if (getenv("SHOW")) printf("%s\n", wrong.UTF8String);
                if (!failures++) first = wrong;
            }
    }
    if (failures) return FAIL(bug, "%s: %d of %d layered passes wrong, first %s", name, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d layered passes cleared and drew every layer of their level and nothing else", name, checks);
}}
