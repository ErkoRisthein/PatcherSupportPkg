// What the fixes for the Haswell and Ivy Bridge drivers share. Both drivers have the same class names.
#import "Descriptors.h"

// The texture a view looks into, with the view's level and slice added (same pixel format only).
id<MTLTexture> rootTexture(id<MTLTexture> texture, NSUInteger *level, NSUInteger *slice);
static inline NSUInteger widthAt(id<MTLTexture> texture, NSUInteger level) { return MAX(texture.width >> level, 1ul); }
static inline NSUInteger heightAt(id<MTLTexture> texture, NSUInteger level) { return MAX(texture.height >> level, 1ul); }

// A render pass on its way to the driver. The changes run in the order IntelRenderPasses.m lists them.
typedef struct {
    id<MTLCommandBuffer> commandBuffer;
    MTLRenderPassDescriptor *asked, *changed;  // the app's; a copy, once something has to change
    NSMutableArray<dispatch_block_t> *afterwards;
    NSMutableDictionary<NSNumber *, NSNumber *> *laterStoreActions;  // by color attachment: those that the app sets on the encoder
    // Which attachments have a texture, asked once: each question to a pass descriptor takes 0.1 us, the driver's whole pass 5
    uint8_t colors;  // a bit for each
    BOOL hasDepth, hasStencil;
} IntelPass;
#define EACH_BIT(i, bits) (uint32_t left = (bits), i; left && (i = (uint32_t)__builtin_ctz(left), YES); left &= left - 1)
#define EACH_COLOR(i, pass) EACH_BIT(i, (pass)->colors)
static inline MTLRenderPassDescriptor *currentPass(IntelPass *pass) { return pass->changed ?: pass->asked; }
MTLRenderPassDescriptor *changePass(IntelPass *pass);
id<MTLRenderCommandEncoder> driverEncoder(id<MTLCommandBuffer> commandBuffer, MTLRenderPassDescriptor *descriptor);  // without these changes
void afterPass(IntelPass *pass, dispatch_block_t work);  // once its encoder has ended
NSDictionary<NSNumber *, NSNumber *> *laterStoreActions(IntelPass *pass);  // complete once its encoder has ended

typedef struct { NSUInteger level, slice, plane; } Subresource;
// How many slices or planes the pass can draw into, from the given one on: a layered pass has several.
NSUInteger layersFrom(IntelPass *pass, id<MTLTexture> texture, Subresource first);
// A private 2D render target with that many layers, and copies of its whole area out of and into as many slices or planes of another texture.
id<MTLTexture> temporaryTarget(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width, NSUInteger height, NSUInteger samples, NSUInteger layers);
void copyIntoTemporary(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> source, Subresource from, id<MTLTexture> temporary);
void copyOutOfTemporary(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> temporary, id<MTLTexture> target, Subresource to);

// Whether the start of a driver's function has this code, before a fix relies on places that only this build of it has.
static inline BOOL containsCode(const void *function, const uint8_t *code, size_t length) {
    enum { kStartOfFunction = 192 };
    return function && memmem(function, kStartOfFunction, code, length);
}

// `make`'s object for the key, made once: these drivers have one device.
id madeOnce(NSString *key, id (^make)(void));

// A place in a texture and one in a buffer, as the copy methods name them.
typedef struct { id<MTLTexture> texture; NSUInteger slice, level; MTLOrigin origin; } Place;
typedef struct { id<MTLBuffer> buffer; NSUInteger offset, bytesPerRow, bytesPerImage; } Rows;
void copyToTexture(id<MTLBlitCommandEncoder> blit, Rows from, MTLSize size, Place to, MTLBlitOption options);
void copyToBuffer(id<MTLBlitCommandEncoder> blit, Place from, MTLSize size, Rows to, MTLBlitOption options);
void copyBetween(id<MTLBlitCommandEncoder> blit, Place from, MTLSize size, Place to);
static inline BOOL holdsStencil(MTLPixelFormat format, MTLBlitOption options) {  // the bytes a copy with these options moves
    return format == MTLPixelFormatStencil8 || (format == MTLPixelFormatDepth32Float_Stencil8 && (options & MTLBlitOptionStencilFromDepthStencil));
}
static inline BOOL isDepth(MTLPixelFormat format) {
    return format == MTLPixelFormatDepth16Unorm || format == MTLPixelFormatDepth32Float || format == MTLPixelFormatDepth24Unorm_Stencil8 ||
           format == MTLPixelFormatDepth32Float_Stencil8;
}
static inline BOOL holdsDepthOrStencil(MTLPixelFormat format) {
    return format >= MTLPixelFormatDepth16Unorm && format <= MTLPixelFormatX24_Stencil8;
}
static inline BOOL holdsIntegers(MTLPixelFormat format) {
    switch (format) {
    case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint: case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint:
    case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint: case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint:
    case MTLPixelFormatRG16Uint: case MTLPixelFormatRG16Sint: case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA8Sint:
    case MTLPixelFormatRGB10A2Uint: case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRGBA16Uint:
    case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: case MTLPixelFormatStencil8:
    case MTLPixelFormatX32_Stencil8: case MTLPixelFormatX24_Stencil8:
        return YES;
    default:
        return NO;
    }
}
static inline BOOL isCube(id<MTLTexture> texture) {
    return texture.textureType == MTLTextureTypeCube || texture.textureType == MTLTextureTypeCubeArray;
}
static inline NSUInteger depthBytes(MTLPixelFormat format) { return format == MTLPixelFormatDepth16Unorm ? 2 : 4; }

// IntelTextures.m: whether the texture's depth has the driver's HiZ, which copies don't keep up to date.
BOOL hasHiZ(id<MTLTexture> texture);
void correctRowsOfSamples(id<MTLTexture> texture);  // of a multisampled color texture before a copy
id<MTLTexture> stencilOf(id<MTLTexture> texture, NSUInteger level, NSUInteger slice);  // a view that kernels can also write
BOOL losesHiZ(id<MTLTexture> texture, NSUInteger level);  // whether using the level takes the HiZ from the texture, which isn't a view
void prepareDepthLevel(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture, NSUInteger level, MTLLoadAction loadAction);  // before each pass on it
void lendNeedForHiZ(id<MTLTexture> attached, BOOL isEncoded);  // before and after the driver encodes a pass on it
// IntelBlitEnds.m: work after a blit encoder's end, in order. With `wait` the encoder's later commands run after it too.
void afterBlit(id<MTLBlitCommandEncoder> blit, BOOL wait, void (^work)(id<MTLCommandBuffer> commandBuffer));
BOOL commandsWait(id<MTLBlitCommandEncoder> blit);  // for its end: only recorded so far
void installIntelBlitEnds(void);
// IntelDepthCopies.m
void rewriteCopied(id<MTLBlitCommandEncoder> blit, Place to, MTLSize size, MTLBlitOption options);
void emptyPassOnFirstSlice(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture);
void settleDepth(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture);
BOOL hasSeveralParts(id<MTLTexture> texture);  // levels, slices or faces
BOOL kernelsCopyStencil(id<MTLTexture> texture);
void copyStencilWithKernel(id<MTLBlitCommandEncoder> blit, Place place, MTLSize size, Rows rows, BOOL intoTexture);
void copyDepthRows(id<MTLBlitCommandEncoder> blit, Place from, MTLSize size, Place to);
void copyDepthThroughBuffer(id<MTLCommandBuffer> commandBuffer, Place from, MTLSize size, Place to);
BOOL writesPastDepth(Place to, MTLSize size);
void copyStencilBetween(id<MTLCommandBuffer> commandBuffer, Place from, MTLSize size, Place to);
// IntelSwizzledViews.m: called for each texture written, so that swizzled copies of it follow
void textureWrittenByBlit(id<MTLBlitCommandEncoder> blit, id<MTLTexture> texture);
void texturesWrittenByPass(IntelPass *pass);
// IntelColorTargets.m
void clearThroughTemporaries(IntelPass *pass);
void clearTargetsApart(IntelPass *pass);
void resolveThroughTemporaries(IntelPass *pass);
void render3DLevelsThroughTemporaries(IntelPass *pass);
// IntelStencilTargets.m
void renderStencilThroughTemporary(IntelPass *pass);
BOOL attachDepthWithStencil(IntelPass *pass);  // YES if it did
void keepDepthOutOfStencilPass(id<MTLRenderCommandEncoder> encoder);
void installIntelStencilTargets(void);
// IntelDepthTargets.m
void clearDepthWithDraw(IntelPass *pass, id<MTLRenderCommandEncoder> encoder);
void attachOwnersOfViews(IntelPass *pass);
void drawFirstFaceBefore(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture, NSUInteger level, NSUInteger slice);
void installIntelDepthTargets(void);
// IvyBridgeCubeViews.m
typedef struct { uint8_t cube, flat; } CubeSplit;                    // texture indices: the same if the kernel only reads or writes the texture
NSData *splitCubes(id<MTLComputePipelineState> pipeline);            // CubeSplits: once for each new pipeline, whose arguments it changes
id<MTLTexture> flatHalf(id<MTLTexture> texture);                     // what to bind at the flat index: the texture itself if it doesn't need a view
// IntelSampleCopies.m
BOOL copySamplesByDrawing(id<MTLBlitCommandEncoder> blit, Place from, MTLSize size, Place to);  // NO if the driver has to copy
// IntelResolves.m
void resolveAllSamples(id<MTLRenderCommandEncoder> encoder);
uint32_t samplesOfPass(const char *driverEncoder);
char *driverEncoderOf(id<MTLRenderCommandEncoder> encoder);  // the C++ encoder behind it, NULL if its layout isn't the known one
