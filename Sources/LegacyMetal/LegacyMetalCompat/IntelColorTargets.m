// Color attachments that the Haswell and Ivy Bridge drivers clear, resolve or draw into wrong.
#import "IntelDrivers.h"

// Clears that miss texels: of targets at most 2 texels wide below row 16 (with the fast clear, whose channels are 0 or 1), of R8Unorm
// and RG8Unorm at level 1+, and of BGRA8Unorm at level 1+: the columns past the last multiple of 4, and at levels 2+ more than those
// where the level's column in the mip layout (after level 1's width rounded up to 4) isn't a multiple of 16. They are cleared in a
// temporary texture and copied. (s24)
static BOOL isFastClear(MTLClearColor color) {
    const double channels[] = {color.red, color.green, color.blue, color.alpha};
    for (int i = 0; i < 4; i++)
        if (channels[i] != 0 && channels[i] != 1) return NO;
    return YES;
}
static BOOL isNarrow(id<MTLTexture> texture, NSUInteger level) { return texture.width >> level <= 2 && texture.height >> level > 16; }
static BOOL missesFormatAtLevel(id<MTLTexture> texture, NSUInteger level) {
    MTLPixelFormat format = texture.pixelFormat;
    if (format == MTLPixelFormatR8Unorm || format == MTLPixelFormatRG8Unorm) return level > 0;
    if (format != MTLPixelFormatBGRA8Unorm && format != MTLPixelFormatBGRA8Unorm_sRGB) return NO;
    if (level == 0 || texture.textureType == MTLTextureType3D) return NO;
    NSUInteger column = (widthAt(texture, 1) + 3) & ~3ul;
    BOOL hasPartialBlock = widthAt(texture, level) % 4 != 0, isOffColumn = level >= 2 && column % 16 != 0;
    return hasPartialBlock || isOffColumn;
}

void clearThroughTemporaries(IntelPass *pass) {
    for EACH_COLOR(i, pass) {
        MTLRenderPassColorAttachmentDescriptor *a = pass->asked.colorAttachments[i];
        if (a.loadAction != MTLLoadActionClear || a.texture.sampleCount > 1) continue;
        NSUInteger level = a.level, slice = a.slice;
        id<MTLTexture> target = rootTexture(a.texture, &level, &slice);
        if (!level && target.width > 2) continue;  // most targets
        BOOL narrow = isNarrow(target, level) && isFastClear(a.clearColor);
        if (!narrow && !missesFormatAtLevel(target, level)) continue;
        const Subresource place = {level, slice, a.depthPlane};
        const NSUInteger layers = layersFrom(pass, target, place);
        id<MTLTexture> temporary =
            temporaryTarget(pass->commandBuffer.device, target.pixelFormat, narrow ? 4 : widthAt(target, level), heightAt(target, level), 1, layers);
        if (!temporary) continue;
        MTLRenderPassDescriptor *clear = [MTLRenderPassDescriptor renderPassDescriptor];
        if (layers > 1) clear.renderTargetArrayLength = layers;
        clear.colorAttachments[0].texture = temporary;
        clear.colorAttachments[0].loadAction = MTLLoadActionClear;
        clear.colorAttachments[0].storeAction = MTLStoreActionStore;
        clear.colorAttachments[0].clearColor = a.clearColor;
        [[pass->commandBuffer renderCommandEncoderWithDescriptor:clear] endEncoding];
        copyOutOfTemporary(pass->commandBuffer, temporary, target, place);
        changePass(pass).colorAttachments[i].loadAction = MTLLoadActionLoad;
        report("color target cleared through a temporary texture");
    }
}

// The drivers clear these formats in blocks of 8 or 16 bytes, in a rectangle as many times narrower. They set the rectangle for the first one
// in a pass alone, and targets with the same clear color get its number of texels per block, too: others are cleared in part, or past their
// end. So only the format with the most bytes stays in the pass, and the others are cleared before it. In a layered pass Haswell's driver clears
// only the targets with the first one's color right, the others not from layer 1 on: these are cleared before it, too. (s133)
static NSUInteger bytesClearedInBlocks(MTLRenderPassColorAttachmentDescriptor *a) {
    if (a.loadAction != MTLLoadActionClear) return 0;
    switch (a.texture.pixelFormat) {
        case MTLPixelFormatR8Unorm: return 1;
        case MTLPixelFormatRG8Unorm: return 2;
        case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB: return 4;
        default: return 0;
    }
}
static BOOL isSameColor(MTLClearColor a, MTLClearColor b) { return a.red == b.red && a.green == b.green && a.blue == b.blue && a.alpha == b.alpha; }
static void clearBeforePass(IntelPass *pass, NSUInteger i) {
    MTLRenderPassColorAttachmentDescriptor *a = currentPass(pass).colorAttachments[i];
    MTLRenderPassDescriptor *clear = [MTLRenderPassDescriptor renderPassDescriptor];
    clear.renderTargetArrayLength = pass->asked.renderTargetArrayLength;
    clear.colorAttachments[0].texture = a.texture;
    clear.colorAttachments[0].level = a.level;
    clear.colorAttachments[0].slice = a.slice;
    clear.colorAttachments[0].depthPlane = a.depthPlane;
    clear.colorAttachments[0].loadAction = MTLLoadActionClear;
    clear.colorAttachments[0].storeAction = MTLStoreActionStore;
    clear.colorAttachments[0].clearColor = a.clearColor;
    [driverEncoder(pass->commandBuffer, clear) endEncoding];
    changePass(pass).colorAttachments[i].loadAction = MTLLoadActionLoad;
}
void clearTargetsApart(IntelPass *pass) {
    const BOOL hasSeveral = pass->colors & (pass->colors - 1);
    if (!hasSeveral) return;
    const BOOL isLayered = pass->asked.renderTargetArrayLength > 1;
    if (isLayered && isIvyBridgeDriver()) return;  // it doesn't clear layered passes in blocks, and gets every color right
    NSUInteger sizes = 0;
    for EACH_COLOR(i, pass) sizes |= bytesClearedInBlocks(currentPass(pass).colorAttachments[i]);
    MTLRenderPassColorAttachmentDescriptor *kept = nil;  // the first target that the pass itself clears
    for EACH_COLOR(i, pass) {
        MTLRenderPassColorAttachmentDescriptor *a = currentPass(pass).colorAttachments[i];
        if (a.loadAction != MTLLoadActionClear) continue;
        const NSUInteger bytes = bytesClearedInBlocks(a);
        const BOOL hasSmallerFormat = bytes && 2 * bytes <= sizes, hasOtherColor = isLayered && kept && !isSameColor(kept.clearColor, a.clearColor);
        if (hasSmallerFormat || hasOtherColor) {
            clearBeforePass(pass, i);
            report("color target %s cleared before its pass", hasSmallerFormat ? "of a smaller format" : "of a layered pass with another color");
        } else if (!kept) {
            kept = a;
        }
    }
}

// The driver always resolves into level 0, slice 0, and crashes when the level isn't 0: such resolves go into a temporary texture that
// is copied to its place after the pass. With a store action that comes later, only if that one resolves. (s15a, n61) Ivy Bridge's resolves
// into a texture on a buffer also land at the buffer's start, over what the app has there, wherever the texture starts. (i160)
static BOOL resolves(MTLStoreAction action) {
    return action == MTLStoreActionMultisampleResolve || action == MTLStoreActionStoreAndMultisampleResolve;
}
static BOOL startsInsideBuffer(id<MTLTexture> texture) { return isIvyBridgeDriver() && texture.buffer && texture.bufferOffset; }
static id<MTLTexture> temporaryResolveTarget(id<MTLDevice> device, id<MTLTexture> target, NSUInteger level) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat width:widthAt(target, level)
                                                                                         height:heightAt(target, level) mipmapped:NO];
    descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
    descriptor.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:descriptor];
}
void resolveThroughTemporaries(IntelPass *pass) {
    for EACH_COLOR(i, pass) {
        MTLRenderPassColorAttachmentDescriptor *a = pass->asked.colorAttachments[i];
        BOOL decidedLater = a.storeAction == MTLStoreActionUnknown;
        if (!a.resolveTexture || (!resolves(a.storeAction) && !decidedLater)) continue;
        NSUInteger level = a.resolveLevel, slice = a.resolveSlice, plane = a.resolveDepthPlane;
        id<MTLTexture> target = viewedTexture(a.resolveTexture, &level, &slice);
        if (!level && !slice && !plane && !startsInsideBuffer(target)) continue;
        id<MTLCommandBuffer> commandBuffer = pass->commandBuffer;
        MTLPixelFormat format = a.resolveTexture.pixelFormat;
        id<MTLTexture> temporary = temporaryResolveTarget(commandBuffer.device, target, level);
        id<MTLTexture> resolved = format == target.pixelFormat ? temporary : [temporary newTextureViewWithPixelFormat:format];
        if (!resolved) continue;
        MTLRenderPassColorAttachmentDescriptor *changed = changePass(pass).colorAttachments[i];
        changed.resolveTexture = resolved;
        changed.resolveLevel = changed.resolveSlice = changed.resolveDepthPlane = 0;
        NSDictionary *later = decidedLater ? laterStoreActions(pass) : nil;
        afterPass(pass, ^{
            if (!decidedLater || resolves([later[@(i)] unsignedIntegerValue]))
                copyOutOfTemporary(commandBuffer, temporary, target, (Subresource){level, slice, plane});
        });
        report("resolve into level %lu, slice %lu through a temporary texture", (unsigned long)level, (unsigned long)slice);
    }
}

// Drawing into a plane of a 3D texture's level 1+ writes other planes: it goes through a temporary 2D texture, a layered pass through an array. (s23, s129)
void render3DLevelsThroughTemporaries(IntelPass *pass) {
    for EACH_COLOR(i, pass) {
        MTLRenderPassColorAttachmentDescriptor *a = currentPass(pass).colorAttachments[i];
        if (!a.level && !a.texture.parentTexture) continue;  // most targets
        NSUInteger level = a.level, slice = a.slice, plane = a.depthPlane;
        id<MTLTexture> target = rootTexture(a.texture, &level, &slice);
        if (target.textureType != MTLTextureType3D || !level) continue;
        id<MTLCommandBuffer> commandBuffer = pass->commandBuffer;
        const Subresource place = {level, 0, plane};
        id<MTLTexture> temporary =
            temporaryTarget(commandBuffer.device, target.pixelFormat, widthAt(target, level), heightAt(target, level), 1, layersFrom(pass, target, place));
        if (!temporary) continue;
        if (a.loadAction == MTLLoadActionLoad) copyIntoTemporary(commandBuffer, target, place, temporary);
        if (a.storeAction != MTLStoreActionDontCare) afterPass(pass, ^{ copyOutOfTemporary(commandBuffer, temporary, target, place); });
        MTLRenderPassColorAttachmentDescriptor *changed = changePass(pass).colorAttachments[i];
        changed.texture = temporary;
        changed.level = changed.slice = changed.depthPlane = 0;
        report("3D target (level %lu, plane %lu) rendered through a 2D texture", (unsigned long)level, (unsigned long)plane);
    }
}
