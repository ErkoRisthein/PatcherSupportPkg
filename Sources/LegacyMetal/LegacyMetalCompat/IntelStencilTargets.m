// Stencil attachments the Haswell and Ivy Bridge drivers get wrong.
#import "IntelDrivers.h"

// Passes and blits disagree on stencil textures with several levels or slices: passes on them go through a temporary texture of the
// subresource's size, copied in and out by blits (s47), layered passes through an array of one level (s129).
static BOOL hasSeparateStencil(id<MTLTexture> texture) {
    return texture.pixelFormat == MTLPixelFormatStencil8 || texture.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
}

// A layered pass clears stencil in its first layer alone, unless it clears depth as well.
static void clearEachLayer(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture, uint32_t value) {
    for (NSUInteger slice = 0; slice < texture.arrayLength; slice++) {
        MTLRenderPassDescriptor *clear = [MTLRenderPassDescriptor renderPassDescriptor];
        clear.stencilAttachment.texture = texture;
        clear.stencilAttachment.slice = slice;
        clear.stencilAttachment.loadAction = MTLLoadActionClear;
        clear.stencilAttachment.storeAction = MTLStoreActionStore;
        clear.stencilAttachment.clearStencil = value;
        [driverEncoder(commandBuffer, clear) endEncoding];
    }
}

// The driver and the GPU disagree on where the stencil of an array's slices lies when its height is one more than a multiple of 16.
static NSUInteger heightForLayers(NSUInteger height, NSUInteger layers) { return layers > 1 && height % 16 == 1 ? height + 1 : height; }

void renderStencilThroughTemporary(IntelPass *pass) {
    MTLRenderPassDescriptor *current = currentPass(pass);
    MTLRenderPassStencilAttachmentDescriptor *stencil = current.stencilAttachment;
    MTLRenderPassDepthAttachmentDescriptor *depth = current.depthAttachment;
    MTLRenderPassAttachmentDescriptor *attached = stencil.texture ? stencil : depth;
    if (!attached.texture) return;
    BOOL sameTexture = depth.texture == attached.texture && depth.level == attached.level && depth.slice == attached.slice;
    if (depth.texture && !sameTexture) return;
    NSUInteger level = attached.level, slice = attached.slice;
    id<MTLTexture> target = rootTexture(attached.texture, &level, &slice);
    if (!hasSeparateStencil(target) || !hasSeveralParts(target) || target.textureType == MTLTextureType3D) return;
    id<MTLCommandBuffer> commandBuffer = pass->commandBuffer;
    const Subresource place = {level, slice, 0};
    const NSUInteger layers = layersFrom(pass, target, place);
    id<MTLTexture> temporary =
        temporaryTarget(commandBuffer.device, target.pixelFormat, widthAt(target, level), heightForLayers(heightAt(target, level), layers), target.sampleCount, layers);
    if (!temporary) return;
    // Copies move both planes, so one that the pass leaves alone has to be in the temporary, too (s130)
    const BOOL leavesPlaneAlone = target.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 && (!stencil.texture || !depth.texture);
    BOOL loads = leavesPlaneAlone, stores = NO;
    for (MTLRenderPassAttachmentDescriptor *a in @[stencil, depth]) {
        loads |= a.texture && a.loadAction == MTLLoadActionLoad;
        stores |= a.texture && a.storeAction != MTLStoreActionDontCare && a.storeAction != MTLStoreActionMultisampleResolve;  // or may, later
    }
    if (loads) copyIntoTemporary(commandBuffer, target, place, temporary);
    if (stores) afterPass(pass, ^{ copyOutOfTemporary(commandBuffer, temporary, target, place); });
    MTLRenderPassDescriptor *changed = changePass(pass);
    for (MTLRenderPassAttachmentDescriptor *a in @[changed.stencilAttachment, changed.depthAttachment]) {
        if (!a.texture) continue;
        a.texture = temporary;
        a.level = a.slice = a.depthPlane = 0;
    }
    const BOOL clearsDepth = depth.texture && depth.loadAction == MTLLoadActionClear;
    if (layers > 1 && stencil.texture && stencil.loadAction == MTLLoadActionClear && !clearsDepth) {
        clearEachLayer(commandBuffer, temporary, stencil.clearStencil);
        changed.stencilAttachment.loadAction = MTLLoadActionLoad;
    }
    report("stencil at level %lu, slice %lu rendered through a temporary texture", (unsigned long)level, (unsigned long)slice);
}

// On Ivy Bridge a fragment function that writes [[sample_mask]] (ANGLE's do whenever multisampled) writes no stencil in a pass without
// depth. A combined depth and stencil texture is attached as depth too, with depth/stencil states that neither test nor write depth
// (Never stays Never), as passes without depth behave. A Stencil8 texture can't be attached as depth and stays as it was. (s67)
BOOL attachDepthWithStencil(IntelPass *pass) {
    MTLRenderPassStencilAttachmentDescriptor *stencil = currentPass(pass).stencilAttachment;
    MTLPixelFormat format = stencil.texture.pixelFormat;
    BOOL combined = format == MTLPixelFormatDepth32Float_Stencil8 || format == MTLPixelFormatDepth24Unorm_Stencil8;
    if (!stencil.texture || !combined || currentPass(pass).depthAttachment.texture || !isIvyBridgeDriver()) return NO;
    MTLRenderPassDepthAttachmentDescriptor *depth = changePass(pass).depthAttachment;
    depth.texture = stencil.texture;
    depth.level = stencil.level;
    depth.slice = stencil.slice;
    depth.depthPlane = stencil.depthPlane;
    depth.loadAction = MTLLoadActionLoad;
    depth.storeAction = MTLStoreActionStore;
    report("stencil-only pass: depth attached as well");
    return YES;
}

static const void *kIgnoresDepthKey = &kIgnoresDepthKey;    // on such a pass's encoder
static const void *kDescriptorKey = &kDescriptorKey;        // on a depth/stencil state: what it was made from
static const void *kWithoutDepthKey = &kWithoutDepthKey;    // on a depth/stencil state: the same without depth
static _Atomic BOOL anyIgnoresDepth;
void keepDepthOutOfStencilPass(id<MTLRenderCommandEncoder> encoder) {
    anyIgnoresDepth = YES;
    objc_setAssociatedObject(encoder, kIgnoresDepthKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static id (*originalNewState)(id, SEL, MTLDepthStencilDescriptor *) NS_RETURNS_RETAINED;
static id newState(id self, SEL _cmd, MTLDepthStencilDescriptor *descriptor) NS_RETURNS_RETAINED;
static id newState(id self, SEL _cmd, MTLDepthStencilDescriptor *descriptor) {
    id state = originalNewState(self, _cmd, descriptor);
    if (state && descriptor) objc_setAssociatedObject(state, kDescriptorKey, [descriptor copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return state;
}

static id withoutDepth(id<MTLDepthStencilState> state, id<MTLDevice> device) {  // the driver's states have no device
    id known = objc_getAssociatedObject(state, kWithoutDepthKey);
    if (known) return known;
    MTLDepthStencilDescriptor *descriptor = [objc_getAssociatedObject(state, kDescriptorKey) copy];
    BOOL never = descriptor.depthCompareFunction == MTLCompareFunctionNever;
    if (!descriptor || (!descriptor.depthWriteEnabled && (never || descriptor.depthCompareFunction == MTLCompareFunctionAlways))) return state;
    if (!never) descriptor.depthCompareFunction = MTLCompareFunctionAlways;
    descriptor.depthWriteEnabled = NO;
    id<MTLDepthStencilState> changed = [device newDepthStencilStateWithDescriptor:descriptor];
    if (changed) objc_setAssociatedObject(state, kWithoutDepthKey, changed, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return changed ?: state;
}
static void (*originalSetState)(id, SEL, id);
static void setState(id self, SEL _cmd, id state) {
    BOOL ignoresDepth = anyIgnoresDepth && state && objc_getAssociatedObject(self, kIgnoresDepthKey);
    originalSetState(self, _cmd, ignoresDepth ? withoutDepth(state, [(id<MTLRenderCommandEncoder>)self device]) : state);
}

void installIntelStencilTargets(void) {
    if (!isIvyBridgeDriver()) return;
    originalNewState = (void *)replaceMethod("MTLIGAccelDevice", "newDepthStencilStateWithDescriptor:", (IMP)newState);
    originalSetState = (void *)replaceMethod("MTLIGAccelRenderCommandEncoder", "setDepthStencilState:", (IMP)setState);
}
