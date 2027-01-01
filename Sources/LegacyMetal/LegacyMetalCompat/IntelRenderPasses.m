// Render passes on the Haswell and Ivy Bridge drivers: runs the changes to the pass, to its new encoder and after its end.
#import "IntelDrivers.h"
#include <objc/message.h>
#include <os/lock.h>

static const char kCommandBuffer[] = "MTLIGAccelCommandBuffer", kEncoder[] = "MTLIGAccelRenderCommandEncoder";

// Remembered: every pass and copy asks several times, and dyld takes about a microsecond to name a class's image
static BOOL isDriver(const char *bundle, int *known) {  // known: 0 not loaded yet, 1 yes, -1 no
    if (!*known && objc_getClass(kCommandBuffer)) *known = comesFromDriver(kCommandBuffer, bundle) ? 1 : -1;
    return *known > 0;
}
BOOL isIvyBridgeDriver(void) {
    static int known;
    return isDriver("AppleIntelHD4000GraphicsMTLDriver", &known);
}
BOOL isHaswellDriver(void) {
    static int known;
    return isDriver("AppleIntelHD5000GraphicsMTLDriver", &known);
}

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
NSDictionary<NSNumber *, NSNumber *> *laterStoreActions(IntelPass *pass) {
    if (!pass->laterStoreActions) pass->laterStoreActions = [NSMutableDictionary dictionary];
    return pass->laterStoreActions;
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

NSUInteger layersFrom(IntelPass *pass, id<MTLTexture> texture, Subresource first) {
    const NSUInteger asked = MAX(pass->asked.renderTargetArrayLength, 1ul);
    if (texture.textureType == MTLTextureType3D) return MIN(asked, MAX(texture.depth >> first.level, 1ul) - first.plane);
    return MIN(asked, texture.arrayLength * (isCube(texture) ? 6 : 1) - first.slice);
}
id<MTLTexture> temporaryTarget(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width, NSUInteger height, NSUInteger samples, NSUInteger layers) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    if (samples > 1) descriptor.textureType = MTLTextureType2DMultisample, descriptor.sampleCount = samples;
    if (layers > 1) descriptor.textureType = MTLTextureType2DArray, descriptor.arrayLength = layers;  // there are no multisampled arrays
    descriptor.usage = MTLTextureUsageRenderTarget;
    descriptor.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:descriptor];
}
static void advance(Subresource *place, id<MTLTexture> texture) { texture.textureType == MTLTextureType3D ? place->plane++ : place->slice++; }
static void copyLayers(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> source, Subresource from, id<MTLTexture> target, Subresource to, MTLSize size,
                       NSUInteger layers) {
    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
    for (; layers; layers--, advance(&from, source), advance(&to, target))
        [blit copyFromTexture:source sourceSlice:from.slice sourceLevel:from.level sourceOrigin:MTLOriginMake(0, 0, from.plane) sourceSize:size
                    toTexture:target destinationSlice:to.slice destinationLevel:to.level destinationOrigin:MTLOriginMake(0, 0, to.plane)];
    [blit endEncoding];
}
void copyIntoTemporary(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> source, Subresource from, id<MTLTexture> temporary) {
    copyLayers(commandBuffer, source, from, temporary, (Subresource){0, 0, 0}, MTLSizeMake(widthAt(source, from.level), heightAt(source, from.level), 1),
               temporary.arrayLength);
}
void copyOutOfTemporary(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> temporary, id<MTLTexture> target, Subresource to) {
    copyLayers(commandBuffer, temporary, (Subresource){0, 0, 0}, target, to, MTLSizeMake(widthAt(target, to.level), heightAt(target, to.level), 1),
               temporary.arrayLength);
}

// The drivers set the default viewport up for slot 0 only: primitives sent to slots 1-15 with [[viewport_array_index]] were dropped
// until the app set a viewport. (s56)
static void fitInto(MTLRenderPassAttachmentDescriptor *attachment, NSUInteger *width, NSUInteger *height) {
    id<MTLTexture> texture = attachment.texture;
    const NSUInteger level = attachment.level;
    *width = MIN(*width, widthAt(texture, level));
    *height = MIN(*height, heightAt(texture, level));
}
static void setDefaultViewport(id<MTLRenderCommandEncoder> encoder, IntelPass *pass) {
    MTLRenderPassDescriptor *asked = pass->asked;
    NSUInteger width = asked.renderTargetWidth, height = asked.renderTargetHeight;
    if (!width || !height) {  // the smallest attachment, as on Apple's GPUs
        width = height = NSUIntegerMax;
        if (pass->hasDepth) fitInto(asked.depthAttachment, &width, &height);
        if (pass->hasStencil) fitInto(asked.stencilAttachment, &width, &height);
        for EACH_COLOR(i, pass) fitInto(asked.colorAttachments[i], &width, &height);
        if (width == NSUIntegerMax) return;
    }
    [encoder setViewport:(MTLViewport){0, 0, (double)width, (double)height, 0, 1}];
}

static const void *kAfterwardsKey = &kAfterwardsKey;
static const void *kLaterStoreActionsKey = &kLaterStoreActionsKey;
static _Atomic BOOL anyAfterwards, anyLaterStoreActions;  // most apps never have any: their encoders aren't asked
static id (*originalEncoder)(id, SEL, MTLRenderPassDescriptor *);
id<MTLRenderCommandEncoder> driverEncoder(id<MTLCommandBuffer> commandBuffer, MTLRenderPassDescriptor *descriptor) {
    if (!originalEncoder) return [commandBuffer renderCommandEncoderWithDescriptor:descriptor];
    return originalEncoder(commandBuffer, @selector(renderCommandEncoderWithDescriptor:), descriptor);
}
static BOOL hasTexture(const void *attachment) {
    return attachment && ((const void *(*)(const void *, SEL))objc_msgSend)(attachment, @selector(texture));  // without ARC's retain
}
static id renderEncoder(id self, SEL _cmd, MTLRenderPassDescriptor *descriptor) {
    if (!descriptor) return originalEncoder(self, _cmd, descriptor);
    const void *attachments[kPassAttachments];
    passAttachments((__bridge const void *)descriptor, attachments);
    IntelPass pass = {.commandBuffer = self, .asked = descriptor, .hasDepth = hasTexture(attachments[kPassDepth]),
                      .hasStencil = hasTexture(attachments[kPassStencil])};
    for (NSUInteger i = 0; i < kColorAttachments; i++)
        if (hasTexture(attachments[i])) pass.colors |= 1 << i;
    clearThroughTemporaries(&pass);
    clearTargetsApart(&pass);
    resolveThroughTemporaries(&pass);
    render3DLevelsThroughTemporaries(&pass);
    if (pass.hasDepth || pass.hasStencil) renderStencilThroughTemporary(&pass);
    BOOL depthAdded = pass.hasStencil && !pass.hasDepth && attachDepthWithStencil(&pass);
    if (pass.hasDepth || depthAdded) {
        attachOwnersOfViews(&pass);
        MTLRenderPassDepthAttachmentDescriptor *depth = currentPass(&pass).depthAttachment;
        prepareDepthLevel(self, depth.texture, depth.level, depth.loadAction);
        drawFirstFaceBefore(self, depth.texture, depth.level, depth.slice);
    }
    id<MTLTexture> depth = pass.hasDepth || depthAdded ? currentPass(&pass).depthAttachment.texture : nil;
    lendNeedForHiZ(depth, NO);
    id<MTLRenderCommandEncoder> encoder = originalEncoder(self, _cmd, currentPass(&pass));
    lendNeedForHiZ(depth, YES);
    if (!encoder) return nil;
    resolveAllSamples(encoder);  // and again at its end: the driver may send a long pass in parts
    if (depthAdded) keepDepthOutOfStencilPass(encoder);
    if (pass.hasDepth) clearDepthWithDraw(&pass, encoder);
    setDefaultViewport(encoder, &pass);
    texturesWrittenByPass(&pass);  // last: after the copies out of temporaries
    if (pass.afterwards) {
        anyAfterwards = YES;
        objc_setAssociatedObject(encoder, kAfterwardsKey, pass.afterwards, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (pass.laterStoreActions) {
        anyLaterStoreActions = YES;
        objc_setAssociatedObject(encoder, kLaterStoreActionsKey, pass.laterStoreActions, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return encoder;
}

static void (*originalSetColorStoreAction)(id, SEL, MTLStoreAction, NSUInteger);
static void setColorStoreAction(id self, SEL _cmd, MTLStoreAction action, NSUInteger index) {
    originalSetColorStoreAction(self, _cmd, action, index);
    if (anyLaterStoreActions) ((NSMutableDictionary *)objc_getAssociatedObject(self, kLaterStoreActionsKey))[@(index)] = @(action);
}

static void (*originalEndEncoding)(id, SEL);
static void endEncoding(id self, SEL _cmd) {
    NSArray<dispatch_block_t> *afterwards = anyAfterwards ? objc_getAssociatedObject(self, kAfterwardsKey) : nil;
    resolveAllSamples(self);
    originalEndEncoding(self, _cmd);
    if (!afterwards) return;
    objc_setAssociatedObject(self, kAfterwardsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    for (dispatch_block_t work in afterwards) work();
}

// The driver splits a parallel pass into parts, each an encoder of its own: one that loads or clears, the app's, and one that stores. In
// between they neither load nor store, which loses a clear in the HiZ, and what the changes above keep in temporaries. So every part does
// both, and is a whole pass to them. (s108)
static const char kParallelEncoder[] = "MTLIGAccelParallelRenderCommandEncoder";
static MTLRenderPassDescriptor *partOf(id parallelEncoder, const char *name) {
    return object_getIvar(parallelEncoder, class_getInstanceVariable(objc_getClass(kParallelEncoder), name));
}
static void storeAndLoadBetween(MTLRenderPassAttachmentDescriptor *first, MTLRenderPassAttachmentDescriptor *app, MTLRenderPassAttachmentDescriptor *last) {
    if (!app.texture) return;
    first.storeAction = app.storeAction = MTLStoreActionStore;
    app.loadAction = last.loadAction = MTLLoadActionLoad;
}
static void (*originalMakeParts)(id, SEL, MTLRenderPassDescriptor *);
static void makeParts(id self, SEL _cmd, MTLRenderPassDescriptor *descriptor) {
    originalMakeParts(self, _cmd, descriptor);
    MTLRenderPassDescriptor *first = partOf(self, "loadRenderPassDescriptor"), *app = partOf(self, "mainRenderPassDescriptor"),
                            *last = partOf(self, "storeRenderPassDescriptor");
    for (NSUInteger i = 0; i < kColorAttachments; i++) storeAndLoadBetween(first.colorAttachments[i], app.colorAttachments[i], last.colorAttachments[i]);
    storeAndLoadBetween(first.depthAttachment, app.depthAttachment, last.depthAttachment);
    storeAndLoadBetween(first.stencilAttachment, app.stencilAttachment, last.stencilAttachment);
    report("parts of a parallel pass load and store");
}

void installIntelRenderPasses(void) {
    if (originalEncoder || !objc_getClass(kCommandBuffer) || switchedOff("LEGACY_METAL_INTEL_PASSES")) return;
    installIntelStencilTargets();
    installIntelDepthTargets();
    originalEncoder = (void *)replaceMethod(kCommandBuffer, "renderCommandEncoderWithDescriptor:", (IMP)renderEncoder);
    originalEndEncoding = (void *)replaceMethod(kEncoder, "endEncoding", (IMP)endEncoding);
    originalSetColorStoreAction = (void *)replaceMethod(kEncoder, "setColorStoreAction:atIndex:", (IMP)setColorStoreAction);
    originalMakeParts = (void *)replaceMethod(kParallelEncoder, "generateRenderPassDescriptors:", (IMP)makeParts);
}
