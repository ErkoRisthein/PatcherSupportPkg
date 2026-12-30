// Depth attachments the Ivy Bridge driver, and in one case the Haswell driver, get wrong.
#import "IntelDrivers.h"

static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 fullScreen(uint id [[vertex_id]]) { float2 p = float2((id << 1) & 2, id & 2); return float4(p * 2 - 1, 0, 1); }\n"
    "struct Depth { float value [[depth(any)]]; };\n"
    "fragment Depth clearDepth(constant float &value [[buffer(0)]]) { return { value }; }\n"
    "kernel void touch(texture2d_ms<float> t [[texture(0)]], device float *o [[buffer(0)]]) { o[0] = t.read(uint2(0, 0), 0).r; }\n";

static id<MTLLibrary> library(id<MTLDevice> device) {
    return madeOnce(@"depth targets", ^id { return [device newLibraryWithSource:kSource options:nil error:nil]; });
}

// On Ivy Bridge a clear of a level or slice above 0 of a mipmapped or cube depth texture is lost once that subresource was written, and
// both drivers clear Depth32Float with about 16 bits of mantissa (Haswell: 2D textures with one level). Draws are right, so such a pass
// starts with a full-screen draw of the clear depth. (s71)
static BOOL isCube(id<MTLTexture> texture) { return texture.textureType == MTLTextureTypeCube || texture.textureType == MTLTextureTypeCubeArray; }
static BOOL needsMoreMantissa(double depth) {
    float value = (float)depth;
    uint32_t bits;
    memcpy(&bits, &value, sizeof bits);
    return bits & 0xff;
}
static BOOL clearGoesWrong(MTLRenderPassDescriptor *pass) {
    MTLRenderPassDepthAttachmentDescriptor *depth = pass.depthAttachment;
    if (!depth.texture || depth.loadAction != MTLLoadActionClear || pass.renderTargetArrayLength > 1) return NO;
    NSUInteger level = depth.level, slice = depth.slice;
    id<MTLTexture> target = rootTexture(depth.texture, &level, &slice);
    MTLPixelFormat format = target.pixelFormat;
    BOOL isFloat = format == MTLPixelFormatDepth32Float || format == MTLPixelFormatDepth32Float_Stencil8;
    if (!isFloat && format != MTLPixelFormatDepth16Unorm) return NO;
    if (isIvyBridgeDriver() && (level || slice) && (target.mipmapLevelCount > 1 || isCube(target))) return YES;
    if (!isFloat || !needsMoreMantissa(depth.clearDepth)) return NO;
    BOOL plain = target.textureType == MTLTextureType2D || target.textureType == MTLTextureType2DMultisample;
    return isIvyBridgeDriver() || (target.mipmapLevelCount == 1 && plain);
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

// On Ivy Bridge, after a pass on level 1+ of a mipmapped depth array or cube, functions that sample level 0 read parts of other slices
// wrong. An empty pass on level 0 repairs it. (s72)
void repairDepthLevels(IntelPass *pass) {
    MTLRenderPassDepthAttachmentDescriptor *depth = currentPass(pass).depthAttachment;
    if (!depth.texture || !isIvyBridgeDriver()) return;
    NSUInteger level = depth.level, slice = depth.slice;
    id<MTLTexture> target = rootTexture(depth.texture, &level, &slice);
    MTLPixelFormat format = target.pixelFormat;
    if (!level || target.sampleCount > 1 || (target.textureType != MTLTextureType2DArray && !isCube(target)) ||
        (format != MTLPixelFormatDepth16Unorm && format != MTLPixelFormatDepth32Float))
        return;
    id<MTLCommandBuffer> commandBuffer = pass->commandBuffer;
    afterPass(pass, ^{
        MTLRenderPassDescriptor *empty = [MTLRenderPassDescriptor renderPassDescriptor];
        empty.depthAttachment.texture = target;
        empty.depthAttachment.loadAction = MTLLoadActionLoad;
        empty.depthAttachment.storeAction = MTLStoreActionStore;
        [[commandBuffer renderCommandEncoderWithDescriptor:empty] endEncoding];
        report("empty pass on level 0 after a depth pass on level %lu", (unsigned long)level);
    });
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

// On Ivy Bridge a later pass sees a clear of multisampled depth only in the texture's first quarter. A compute read makes the driver
// write all of it. (s66)
void resolveClearedDepth(IntelPass *pass) {
    MTLRenderPassDepthAttachmentDescriptor *depth = pass->asked.depthAttachment;
    id<MTLTexture> texture = depth.texture;
    if (texture.textureType != MTLTextureType2DMultisample || !(texture.usage & MTLTextureUsageShaderRead) ||
        depth.loadAction != MTLLoadActionClear || !isIvyBridgeDriver())
        return;
    id<MTLCommandBuffer> commandBuffer = pass->commandBuffer;
    id<MTLDevice> device = commandBuffer.device;
    id<MTLComputePipelineState> pipeline = madeOnce(@"touch", ^id {
        return [device newComputePipelineStateWithFunction:[library(device) newFunctionWithName:@"touch"] error:nil];
    });
    id<MTLBuffer> scratch = madeOnce(@"scratch", ^id { return [device newBufferWithLength:16 options:MTLResourceStorageModePrivate]; });
    if (!pipeline || !scratch) return;
    afterPass(pass, ^{
        id<MTLComputeCommandEncoder> compute = [commandBuffer computeCommandEncoder];
        [compute setComputePipelineState:pipeline];
        [compute setTexture:texture atIndex:0];
        [compute setBuffer:scratch offset:0 atIndex:0];
        [compute dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [compute endEncoding];
        report("cleared multisampled depth resolved by a compute read");
    });
}
