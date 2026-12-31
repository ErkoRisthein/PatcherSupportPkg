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

// Passes don't see what copies wrote into the stencil of an array, only the other way round. So a pass on each layer draws the stencil that
// a layered pass loads, a bit at a time, from a buffer. (s135)
static NSString *const kDrawnStencilSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 fullScreen(uint id [[vertex_id]]) { float2 p = float2((id << 1) & 2, id & 2); return float4(p * 2 - 1, 0, 1); }\n"
    "struct Plane { uint bytesPerRow, bit; };\n"
    "fragment void drawBit(float4 position [[position]], constant Plane &plane [[buffer(0)]], const device uchar *stencil [[buffer(1)]]) {\n"
    "    if (!(stencil[uint(position.y) * plane.bytesPerRow + uint(position.x)] >> plane.bit & 1)) discard_fragment();\n"
    "}\n";
enum { kStencilBits = 8, kRowAlignment = 256 };

static id<MTLRenderPipelineState> stencilPipeline(id<MTLDevice> device, MTLPixelFormat format) {
    return madeOnce([NSString stringWithFormat:@"draws stencil %lu", (unsigned long)format], ^id {
        id<MTLLibrary> library = [device newLibraryWithSource:kDrawnStencilSource options:nil error:nil];
        MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.vertexFunction = [library newFunctionWithName:@"fullScreen"];
        descriptor.fragmentFunction = [library newFunctionWithName:@"drawBit"];
        descriptor.stencilAttachmentPixelFormat = format;
        if (format != MTLPixelFormatStencil8) descriptor.depthAttachmentPixelFormat = format;
        return [device newRenderPipelineStateWithDescriptor:descriptor error:nil];
    });
}
static id<MTLDepthStencilState> writesStencilBit(id<MTLDevice> device, uint32_t bit) {
    return madeOnce([NSString stringWithFormat:@"writes stencil bit %u", bit], ^id {
        MTLDepthStencilDescriptor *descriptor = [MTLDepthStencilDescriptor new];
        MTLStencilDescriptor *stencil = [MTLStencilDescriptor new];
        stencil.depthStencilPassOperation = MTLStencilOperationReplace;
        stencil.writeMask = 1u << bit;
        descriptor.frontFaceStencil = descriptor.backFaceStencil = stencil;
        return [device newDepthStencilStateWithDescriptor:descriptor];
    });
}
static void drawStencilIntoLayers(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> source, Subresource from, id<MTLTexture> temporary) {
    id<MTLDevice> device = commandBuffer.device;
    const NSUInteger width = widthAt(source, from.level), height = heightAt(source, from.level), layers = temporary.arrayLength;
    const NSUInteger bytesPerRow = (width + kRowAlignment - 1) / kRowAlignment * kRowAlignment, bytesPerLayer = bytesPerRow * height;
    id<MTLRenderPipelineState> pipeline = stencilPipeline(device, temporary.pixelFormat);
    id<MTLBuffer> rows = [device newBufferWithLength:bytesPerLayer * layers options:MTLResourceStorageModePrivate];
    if (!pipeline || !rows) return;
    const BOOL holdsDepth = temporary.pixelFormat != MTLPixelFormatStencil8;
    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
    for (NSUInteger layer = 0; layer < layers; layer++)
        [blit copyFromTexture:source sourceSlice:from.slice + layer sourceLevel:from.level sourceOrigin:MTLOriginMake(0, 0, 0)
                         sourceSize:MTLSizeMake(width, height, 1) toBuffer:rows destinationOffset:bytesPerLayer * layer
             destinationBytesPerRow:bytesPerRow destinationBytesPerImage:bytesPerLayer
                            options:holdsDepth ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionNone];
    [blit endEncoding];
    for (NSUInteger layer = 0; layer < layers; layer++) {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.stencilAttachment.texture = temporary;
        pass.stencilAttachment.slice = layer;
        pass.stencilAttachment.loadAction = MTLLoadActionClear;
        pass.stencilAttachment.storeAction = MTLStoreActionStore;
        if (holdsDepth) {
            pass.depthAttachment.texture = temporary;
            pass.depthAttachment.slice = layer;
            pass.depthAttachment.loadAction = MTLLoadActionLoad;
            pass.depthAttachment.storeAction = MTLStoreActionStore;
        }
        id<MTLRenderCommandEncoder> encoder = driverEncoder(commandBuffer, pass);
        [encoder setViewport:(MTLViewport){0, 0, (double)width, (double)height, 0, 1}];
        [encoder setScissorRect:(MTLScissorRect){0, 0, width, height}];
        [encoder setRenderPipelineState:pipeline];
        [encoder setStencilReferenceValue:0xff];
        [encoder setFragmentBuffer:rows offset:bytesPerLayer * layer atIndex:1];
        for (uint32_t bit = 0; bit < kStencilBits; bit++) {
            const struct { uint32_t bytesPerRow, bit; } plane = {(uint32_t)bytesPerRow, bit};
            [encoder setFragmentBytes:&plane length:sizeof plane atIndex:0];
            [encoder setDepthStencilState:writesStencilBit(device, bit)];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        [encoder endEncoding];
    }
    report("stencil of %lu layers drawn for a layered pass that loads it", (unsigned long)layers);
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
    if (layers > 1 && stencil.texture && stencil.loadAction == MTLLoadActionLoad) drawStencilIntoLayers(commandBuffer, target, place, temporary);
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
