// Color attachments that the Haswell and Ivy Bridge drivers clear, resolve or draw into wrong.
#import "IntelDrivers.h"

// Clears that miss texels: of targets at most 2 texels wide below row 16 (with the fast clear, whose channels are 0 or 1), of R8Unorm
// and RG8Unorm at level 1+, and of BGRA8Unorm at levels 2+ whose column in the mip layout (after level 1's width rounded up to 4) isn't
// a multiple of 16. They are cleared in a temporary texture and copied. (s24)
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
    NSUInteger column = (widthAt(texture, 1) + 3) & ~3ul;
    return level >= 2 && texture.textureType != MTLTextureType3D && column % 16 != 0;
}

void clearThroughTemporaries(IntelPass *pass) {
    for (NSUInteger i = 0; i < kColorAttachments; i++) {
        MTLRenderPassColorAttachmentDescriptor *a = pass->asked.colorAttachments[i];
        if (!a.texture || a.loadAction != MTLLoadActionClear || a.texture.sampleCount > 1) continue;
        NSUInteger level = a.level, slice = a.slice;
        id<MTLTexture> target = rootTexture(a.texture, &level, &slice);
        BOOL narrow = isNarrow(target, level) && isFastClear(a.clearColor);
        if (!narrow && !missesFormatAtLevel(target, level)) continue;
        id<MTLTexture> temporary =
            temporaryTarget(pass->commandBuffer.device, target.pixelFormat, narrow ? 4 : widthAt(target, level), heightAt(target, level), 1);
        if (!temporary) continue;
        MTLRenderPassDescriptor *clear = [MTLRenderPassDescriptor renderPassDescriptor];
        clear.colorAttachments[0].texture = temporary;
        clear.colorAttachments[0].loadAction = MTLLoadActionClear;
        clear.colorAttachments[0].storeAction = MTLStoreActionStore;
        clear.colorAttachments[0].clearColor = a.clearColor;
        [[pass->commandBuffer renderCommandEncoderWithDescriptor:clear] endEncoding];
        copyOutOfTemporary(pass->commandBuffer, temporary, target, (Subresource){level, slice, a.depthPlane});
        changePass(pass).colorAttachments[i].loadAction = MTLLoadActionLoad;
        report("color target cleared through a temporary texture");
    }
}

// The driver always resolves into level 0, slice 0, and crashes when the level isn't 0: such resolves go into a temporary texture that
// is copied to its place after the pass. Not for store actions unknown when the pass starts. (s15a)
void resolveThroughTemporaries(IntelPass *pass) {
    for (NSUInteger i = 0; i < kColorAttachments; i++) {
        MTLRenderPassColorAttachmentDescriptor *a = pass->asked.colorAttachments[i];
        BOOL resolves = a.storeAction == MTLStoreActionMultisampleResolve || a.storeAction == MTLStoreActionStoreAndMultisampleResolve;
        if (!a.resolveTexture || !resolves) continue;
        NSUInteger level = a.resolveLevel, slice = a.resolveSlice, plane = a.resolveDepthPlane;
        id<MTLTexture> target = rootTexture(a.resolveTexture, &level, &slice);
        if (!level && !slice && !plane) continue;
        id<MTLCommandBuffer> commandBuffer = pass->commandBuffer;
        id<MTLTexture> temporary =
            temporaryTarget(commandBuffer.device, a.resolveTexture.pixelFormat, widthAt(target, level), heightAt(target, level), 1);
        if (!temporary) continue;
        MTLRenderPassColorAttachmentDescriptor *changed = changePass(pass).colorAttachments[i];
        changed.resolveTexture = temporary;
        changed.resolveLevel = changed.resolveSlice = changed.resolveDepthPlane = 0;
        afterPass(pass, ^{ copyOutOfTemporary(commandBuffer, temporary, target, (Subresource){level, slice, plane}); });
        report("resolve into level %lu, slice %lu through a temporary texture", (unsigned long)level, (unsigned long)slice);
    }
}

// Drawing into a plane of a 3D texture's level 1+ writes other planes: it goes through a temporary 2D texture. (s23)
void render3DLevelsThroughTemporaries(IntelPass *pass) {
    for (NSUInteger i = 0; i < kColorAttachments; i++) {
        MTLRenderPassColorAttachmentDescriptor *a = currentPass(pass).colorAttachments[i];
        NSUInteger level = a.level, slice = a.slice, plane = a.depthPlane;
        id<MTLTexture> target = a.texture ? rootTexture(a.texture, &level, &slice) : nil;
        if (target.textureType != MTLTextureType3D || !level) continue;
        id<MTLCommandBuffer> commandBuffer = pass->commandBuffer;
        id<MTLTexture> temporary = temporaryTarget(commandBuffer.device, target.pixelFormat, widthAt(target, level), heightAt(target, level), 1);
        if (!temporary) continue;
        Subresource place = {level, 0, plane};
        if (a.loadAction == MTLLoadActionLoad) copyIntoTemporary(commandBuffer, target, place, temporary);
        if (a.storeAction == MTLStoreActionStore) afterPass(pass, ^{ copyOutOfTemporary(commandBuffer, temporary, target, place); });
        MTLRenderPassColorAttachmentDescriptor *changed = changePass(pass).colorAttachments[i];
        changed.texture = temporary;
        changed.level = changed.slice = changed.depthPlane = 0;
        report("3D target (level %lu, plane %lu) rendered through a 2D texture", (unsigned long)level, (unsigned long)plane);
    }
}
