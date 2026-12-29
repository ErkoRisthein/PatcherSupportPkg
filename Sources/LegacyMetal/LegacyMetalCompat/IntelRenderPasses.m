// Render passes on the Haswell and Ivy Bridge drivers: runs the changes to the pass, to its new encoder and after its end.
#import "IntelDrivers.h"
#include <os/lock.h>

static const char kCommandBuffer[] = "MTLIGAccelCommandBuffer", kEncoder[] = "MTLIGAccelRenderCommandEncoder";

BOOL isIvyBridgeDriver(void) { return comesFromDriver(kCommandBuffer, "AppleIntelHD4000GraphicsMTLDriver"); }
BOOL isHaswellDriver(void) { return comesFromDriver(kCommandBuffer, "AppleIntelHD5000GraphicsMTLDriver"); }

id<MTLTexture> rootTexture(id<MTLTexture> texture, NSUInteger *level, NSUInteger *slice) {
    while (texture.parentTexture && texture.parentTexture.pixelFormat == texture.pixelFormat) {
        *level += texture.parentRelativeLevel;
        *slice += texture.parentRelativeSlice;
        texture = texture.parentTexture;
    }
    return texture;
}

MTLRenderPassDescriptor *changePass(IntelPass *pass) {
    if (!pass->changed) pass->changed = [pass->asked copy];
    return pass->changed;
}
void afterPass(IntelPass *pass, dispatch_block_t work) {
    if (!pass->afterwards) pass->afterwards = [NSMutableArray array];
    [pass->afterwards addObject:work];
}

id madeOnce(NSString *key, id (^make)(void)) {
    static NSMutableDictionary *made;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&lock);
    if (!made) made = [NSMutableDictionary dictionary];
    id object = made[key];
    os_unfair_lock_unlock(&lock);
    if (object) return object;
    object = make();
    os_unfair_lock_lock(&lock);
    if (object) made[key] = object;
    os_unfair_lock_unlock(&lock);
    return object;
}

id<MTLTexture> temporaryTarget(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width, NSUInteger height, NSUInteger samples) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    if (samples > 1) descriptor.textureType = MTLTextureType2DMultisample, descriptor.sampleCount = samples;
    descriptor.usage = MTLTextureUsageRenderTarget;
    descriptor.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:descriptor];
}
static void copyPlane(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> source, Subresource from, id<MTLTexture> target, Subresource to, MTLSize size) {
    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
    [blit copyFromTexture:source sourceSlice:from.slice sourceLevel:from.level sourceOrigin:MTLOriginMake(0, 0, from.plane) sourceSize:size
                toTexture:target destinationSlice:to.slice destinationLevel:to.level destinationOrigin:MTLOriginMake(0, 0, to.plane)];
    [blit endEncoding];
}
void copyIntoTemporary(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> source, Subresource from, id<MTLTexture> temporary) {
    copyPlane(commandBuffer, source, from, temporary, (Subresource){0, 0, 0}, MTLSizeMake(temporary.width, temporary.height, 1));
}
void copyOutOfTemporary(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> temporary, id<MTLTexture> target, Subresource to) {
    copyPlane(commandBuffer, temporary, (Subresource){0, 0, 0}, target, to, MTLSizeMake(widthAt(target, to.level), heightAt(target, to.level), 1));
}

// The drivers set the default viewport up for slot 0 only: primitives sent to slots 1-15 with [[viewport_array_index]] were dropped
// until the app set a viewport. (s56)
static void setDefaultViewport(id<MTLRenderCommandEncoder> encoder, MTLRenderPassDescriptor *pass) {
    NSUInteger width = pass.renderTargetWidth, height = pass.renderTargetHeight;
    if (!width || !height) {  // the smallest attachment, as on Apple's GPUs
        width = height = NSUIntegerMax;
        MTLRenderPassAttachmentDescriptor *attachments[2 + kColorAttachments] = {pass.depthAttachment, pass.stencilAttachment};
        for (NSUInteger i = 0; i < kColorAttachments; i++) attachments[2 + i] = pass.colorAttachments[i];
        for (NSUInteger i = 0; i < 2 + kColorAttachments; i++) {
            id<MTLTexture> texture = attachments[i].texture;
            if (!texture) continue;
            width = MIN(width, widthAt(texture, attachments[i].level));
            height = MIN(height, heightAt(texture, attachments[i].level));
        }
        if (width == NSUIntegerMax) return;
    }
    [encoder setViewport:(MTLViewport){0, 0, (double)width, (double)height, 0, 1}];
}

static const void *kAfterwardsKey = &kAfterwardsKey;
static id (*originalEncoder)(id, SEL, MTLRenderPassDescriptor *);
static id renderEncoder(id self, SEL _cmd, MTLRenderPassDescriptor *descriptor) {
    if (!descriptor) return originalEncoder(self, _cmd, descriptor);
    IntelPass pass = {self, descriptor, nil, nil};
    clearThroughTemporaries(&pass);
    resolveThroughTemporaries(&pass);
    render3DLevelsThroughTemporaries(&pass);
    renderStencilThroughTemporary(&pass);
    BOOL depthAdded = attachDepthWithStencil(&pass);
    repairDepthLevels(&pass);
    id<MTLRenderCommandEncoder> encoder = originalEncoder(self, _cmd, currentPass(&pass));
    if (!encoder) return nil;
    if (depthAdded) keepDepthOutOfStencilPass(encoder);
    clearDepthWithDraw(&pass, encoder);
    setDefaultViewport(encoder, descriptor);
    resolveClearedDepth(&pass);
    texturesWrittenByPass(&pass);  // last: after the copies out of temporaries
    if (pass.afterwards) objc_setAssociatedObject(encoder, kAfterwardsKey, pass.afterwards, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return encoder;
}

static void (*originalEndEncoding)(id, SEL);
static void endEncoding(id self, SEL _cmd) {
    NSArray<dispatch_block_t> *afterwards = objc_getAssociatedObject(self, kAfterwardsKey);
    originalEndEncoding(self, _cmd);
    if (!afterwards) return;
    objc_setAssociatedObject(self, kAfterwardsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    for (dispatch_block_t work in afterwards) work();
}

void installIntelRenderPasses(void) {
    if (originalEncoder || !objc_getClass(kCommandBuffer) || switchedOff("LEGACY_METAL_INTEL_PASSES")) return;
    installIntelStencilTargets();
    originalEncoder = (void *)replaceMethod(kCommandBuffer, "renderCommandEncoderWithDescriptor:", (IMP)renderEncoder);
    originalEndEncoding = (void *)replaceMethod(kEncoder, "endEncoding", (IMP)endEncoding);
}
