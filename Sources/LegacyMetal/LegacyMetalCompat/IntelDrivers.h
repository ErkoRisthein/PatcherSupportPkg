// What the fixes for the Haswell and Ivy Bridge drivers share. Both drivers have the same class names.
#import "Descriptors.h"

BOOL isIvyBridgeDriver(void);
BOOL isHaswellDriver(void);

// The texture a view looks into, with the view's level and slice added (same pixel format only).
id<MTLTexture> rootTexture(id<MTLTexture> texture, NSUInteger *level, NSUInteger *slice);
static inline NSUInteger widthAt(id<MTLTexture> texture, NSUInteger level) { return MAX(texture.width >> level, 1ul); }
static inline NSUInteger heightAt(id<MTLTexture> texture, NSUInteger level) { return MAX(texture.height >> level, 1ul); }

// A render pass on its way to the driver. The changes run in the order IntelRenderPasses.m lists them.
typedef struct {
    id<MTLCommandBuffer> commandBuffer;
    MTLRenderPassDescriptor *asked, *changed;  // the app's; a copy, once something has to change
    NSMutableArray<dispatch_block_t> *afterwards;
} IntelPass;
static inline MTLRenderPassDescriptor *currentPass(IntelPass *pass) { return pass->changed ?: pass->asked; }
MTLRenderPassDescriptor *changePass(IntelPass *pass);
void afterPass(IntelPass *pass, dispatch_block_t work);  // once its encoder has ended

// A private 2D render target, and copies of its whole area out of and into one plane of another texture.
id<MTLTexture> temporaryTarget(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width, NSUInteger height, NSUInteger samples);
typedef struct { NSUInteger level, slice, plane; } Subresource;
void copyIntoTemporary(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> source, Subresource from, id<MTLTexture> temporary);
void copyOutOfTemporary(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> temporary, id<MTLTexture> target, Subresource to);

// `make`'s object for the key, made once: these drivers have one device.
id madeOnce(NSString *key, id (^make)(void));

// IntelTextures.m: whether the texture's depth has the driver's HiZ, which copies don't keep up to date.
BOOL hasHiZ(id<MTLTexture> texture);
// IntelColorTargets.m
void clearThroughTemporaries(IntelPass *pass);
void resolveThroughTemporaries(IntelPass *pass);
void render3DLevelsThroughTemporaries(IntelPass *pass);
// IntelStencilTargets.m
void renderStencilThroughTemporary(IntelPass *pass);
BOOL attachDepthWithStencil(IntelPass *pass);  // YES if it did
void keepDepthOutOfStencilPass(id<MTLRenderCommandEncoder> encoder);
void installIntelStencilTargets(void);
// IntelDepthTargets.m
void clearDepthWithDraw(IntelPass *pass, id<MTLRenderCommandEncoder> encoder);
void repairDepthLevels(IntelPass *pass);
void resolveClearedDepth(IntelPass *pass);
