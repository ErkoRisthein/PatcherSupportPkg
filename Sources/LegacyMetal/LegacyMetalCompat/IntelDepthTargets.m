// Depth attachments the Ivy Bridge driver, and in one case the Haswell driver, get wrong.
#import "IntelDrivers.h"

static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 fullScreen(uint id [[vertex_id]]) { float2 p = float2((id << 1) & 2, id & 2); return float4(p * 2 - 1, 0, 1); }\n"
    "struct Depth { float value [[depth(any)]]; };\n"
    "fragment Depth clearDepth(constant float &value [[buffer(0)]]) { return { value }; }\n";

static id<MTLLibrary> library(id<MTLDevice> device) {
    return madeOnce(@"depth targets", ^id { return [device newLibraryWithSource:kSource options:nil error:nil]; });
}

// With HiZ both drivers clear Depth32Float with about 16 bits of mantissa, and Ivy Bridge's loses a clear of a slice above 0: of a cube
// once that was written, of a mipmapped array when a later pass is encoded before it. Draws are right, so such a pass starts with a
// full-screen draw of the clear depth. (s71)
static BOOL needsMoreMantissa(double depth) {
    float value = (float)depth;
    uint32_t bits;
    memcpy(&bits, &value, sizeof bits);
    return bits & 0xff;
}
static BOOL clearGoesWrong(MTLRenderPassDescriptor *pass) {
    MTLRenderPassDepthAttachmentDescriptor *depth = pass.depthAttachment;
    if (depth.loadAction != MTLLoadActionClear) return NO;
    const BOOL needsMore = needsMoreMantissa(depth.clearDepth);
    if (!needsMore && !depth.slice && !depth.texture.parentTexture) return NO;  // most clears
    if (pass.renderTargetArrayLength > 1) return NO;
    NSUInteger level = depth.level, slice = depth.slice;
    id<MTLTexture> target = rootTexture(depth.texture, &level, &slice);
    MTLPixelFormat format = target.pixelFormat;
    BOOL isFloat = format == MTLPixelFormatDepth32Float || format == MTLPixelFormatDepth32Float_Stencil8;
    if ((!isFloat && format != MTLPixelFormatDepth16Unorm) || !hasHiZ(target)) return NO;
    BOOL losesClear = isIvyBridgeDriver() && slice && (isCube(target) || target.mipmapLevelCount > 1);
    return losesClear || (isFloat && needsMore);
}

static id<MTLRenderPipelineState> clearPipeline(id<MTLDevice> device, MTLRenderPassDescriptor *pass) {
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.depthAttachmentPixelFormat = pass.depthAttachment.texture.pixelFormat;
    descriptor.stencilAttachmentPixelFormat = pass.stencilAttachment.texture.pixelFormat;
    descriptor.rasterSampleCount = pass.depthAttachment.texture.sampleCount;
    NSMutableString *key = [NSMutableString stringWithFormat:@"clear %lu %lu %lu", (unsigned long)descriptor.depthAttachmentPixelFormat,
                                            (unsigned long)descriptor.stencilAttachmentPixelFormat, (unsigned long)descriptor.rasterSampleCount];
    for (NSUInteger i = 0; i < kColorAttachments; i++) {
        descriptor.colorAttachments[i].pixelFormat = pass.colorAttachments[i].texture.pixelFormat;
        descriptor.colorAttachments[i].writeMask = MTLColorWriteMaskNone;
        [key appendFormat:@" %lu", (unsigned long)descriptor.colorAttachments[i].pixelFormat];
    }
    return madeOnce(key, ^id {
        descriptor.vertexFunction = [library(device) newFunctionWithName:@"fullScreen"];
        descriptor.fragmentFunction = [library(device) newFunctionWithName:@"clearDepth"];
        return [device newRenderPipelineStateWithDescriptor:descriptor error:nil];
    });
}
static id<MTLDepthStencilState> depthState(id<MTLDevice> device, BOOL writes) {
    return madeOnce(writes ? @"writes depth" : @"default", ^id {
        MTLDepthStencilDescriptor *descriptor = [MTLDepthStencilDescriptor new];
        descriptor.depthCompareFunction = MTLCompareFunctionAlways;
        descriptor.depthWriteEnabled = writes;
        return [device newDepthStencilStateWithDescriptor:descriptor];
    });
}

void clearDepthWithDraw(IntelPass *pass, id<MTLRenderCommandEncoder> encoder) {
    if (!clearGoesWrong(pass->asked)) return;
    MTLRenderPassDescriptor *current = currentPass(pass);
    id<MTLTexture> target = current.depthAttachment.texture;
    id<MTLRenderPipelineState> pipeline = clearPipeline(encoder.device, current);
    if (!pipeline) return;
    NSUInteger level = current.depthAttachment.level;
    float value = (float)current.depthAttachment.clearDepth;
    [encoder setViewport:(MTLViewport){0, 0, (double)widthAt(target, level), (double)heightAt(target, level), 0, 1}];
    [encoder setRenderPipelineState:pipeline];
    [encoder setDepthStencilState:depthState(encoder.device, YES)];
    [encoder setFragmentBytes:&value length:sizeof value atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder setDepthStencilState:depthState(encoder.device, NO)];  // what a new encoder has
    report("depth cleared to %.9g with a draw", value);
}

// Ivy Bridge's driver takes a view's first level and slice for the texture's, and clears it the fast way that works only there: the clear
// is lost. The texture itself is attached instead. (s105)
static void attachOwner(MTLRenderPassAttachmentDescriptor *attachment) {
    NSUInteger level = attachment.level, slice = attachment.slice;
    id<MTLTexture> owner = rootTexture(attachment.texture, &level, &slice);
    if (owner == attachment.texture) return;
    attachment.texture = owner;
    attachment.level = level;
    attachment.slice = slice;
}
void attachOwnersOfViews(IntelPass *pass) {
    MTLRenderPassDescriptor *current = currentPass(pass);
    if (!current.depthAttachment.texture.parentTexture || current.renderTargetArrayLength > 1 || !isIvyBridgeDriver()) return;
    MTLRenderPassDescriptor *changed = changePass(pass);
    attachOwner(changed.depthAttachment);
    if (pass->hasStencil) attachOwner(changed.stencilAttachment);
    report("depth attached as the texture that a view shows");
}

// On Ivy Bridge copies and kernels find a depth cube as it was before, unless its first face was drawn since the last of them: only then does
// the kernel driver write out what is still in the HiZ. So the first face gets an empty pass before a pass on another. (s104)
static const void *kFirstFaceDrawnKey = &kFirstFaceDrawnKey;  // of a command buffer: the cubes, since its last copy or compute encoder
static _Atomic BOOL anyDepthCubes;  // most apps never have any
void drawFirstFaceBefore(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture, NSUInteger level, NSUInteger slice) {
    id<MTLTexture> cube = rootTexture(texture, &level, &slice);
    if (!isIvyBridgeDriver() || !isCube(cube) || cube.pixelFormat == MTLPixelFormatStencil8 || !hasHiZ(cube)) return;
    NSHashTable *drawn = objc_getAssociatedObject(commandBuffer, kFirstFaceDrawnKey);
    if (slice && ![drawn containsObject:cube]) {
        report("empty pass on a depth cube's first face before one on another");
        return emptyPassOnFirstSlice(commandBuffer, cube);  // comes here, too
    }
    if (slice) return;
    if (!drawn) drawn = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    [drawn addObject:cube];
    objc_setAssociatedObject(commandBuffer, kFirstFaceDrawnKey, drawn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    anyDepthCubes = YES;
}
static void forgetFirstFacesAt(const char *selector) {
    Method method = class_getInstanceMethod(objc_getClass("MTLIGAccelCommandBuffer"), sel_registerName(selector));
    if (!method) return;
    SEL _cmd = method_getName(method);
    id (*original)(id, SEL) = (void *)method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(id self) {
        if (anyDepthCubes) objc_setAssociatedObject(self, kFirstFaceDrawnKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return original(self, _cmd);
    }));
}
void installIntelDepthTargets(void) {
    forgetFirstFacesAt("blitCommandEncoder");
    forgetFirstFacesAt("computeCommandEncoder");
}
