// What Ivy Bridge's passes draw into some depth textures stays in the HiZ, where shaders don't see it, until something makes the driver write
// it out: with multisampled ones a compute read (a clear reaches only the texture's first quarter, what is drawn over loaded depth nothing;
// s66, s108), with ones from a heap a copy (the kernel driver knows a heap only as a whole, not the textures in it; s112). That takes about as
// long as a pass, so it waits for something that may read the texture or, in a heap, use its memory for another; or for the commit.
#import "IntelDrivers.h"

static const void *kInHiZKey = &kInHiZKey;
static _Atomic BOOL anyInHiZ;  // most apps never have any
static BOOL staysInHiZ(id<MTLTexture> texture) {
    return texture.textureType == MTLTextureType2DMultisample || (texture.heap && texture.pixelFormat != MTLPixelFormatStencil8 && holdsDepthOrStencil(texture.pixelFormat) && hasHiZ(texture));
}
void depthStored(id<MTLCommandBuffer> commandBuffer, MTLRenderPassDepthAttachmentDescriptor *depth) {
    if (!depth.texture || depth.storeAction == MTLStoreActionDontCare || !isIvyBridgeDriver()) return;
    NSUInteger level = depth.level, slice = depth.slice;
    id<MTLTexture> texture = rootTexture(depth.texture, &level, &slice);
    if (!(texture.usage & MTLTextureUsageShaderRead) || !staysInHiZ(texture)) return;
    anyInHiZ = YES;
    objc_setAssociatedObject(commandBuffer, kInHiZKey, texture, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void touch(texture2d_ms<float> t [[texture(0)]], device float *o [[buffer(0)]]) { o[0] = t.read(uint2(0, 0), 0).r; }\n";
static void readByCompute(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture) {
    id<MTLDevice> device = commandBuffer.device;
    id<MTLComputePipelineState> pipeline = madeOnce(@"touch", ^id {
        id<MTLLibrary> library = [device newLibraryWithSource:kSource options:nil error:nil];
        return [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"touch"] error:nil];
    });
    id<MTLBuffer> scratch = madeOnce(@"scratch", ^id { return [device newBufferWithLength:16 options:MTLResourceStorageModePrivate]; });
    if (!pipeline || !scratch) return;
    id<MTLComputeCommandEncoder> compute = [commandBuffer computeCommandEncoder];
    [compute setComputePipelineState:pipeline];
    [compute setTexture:texture atIndex:0];
    [compute setBuffer:scratch offset:0 atIndex:0];
    [compute dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [compute endEncoding];
    report("multisampled depth written out by a compute read");
}
static id<MTLTexture> depthInHiZ(id<MTLCommandBuffer> commandBuffer) {
    return anyInHiZ ? objc_getAssociatedObject(commandBuffer, kInHiZKey) : nil;
}
static void writeOut(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture) {
    objc_setAssociatedObject(commandBuffer, kInHiZKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!texture.heap) return readByCompute(commandBuffer, texture);
    settleDepth(commandBuffer, texture);
    report("depth in a heap written out by a copy");
}
void writeOutDepth(id<MTLCommandBuffer> commandBuffer) {
    id<MTLTexture> texture = depthInHiZ(commandBuffer);
    if (texture) writeOut(commandBuffer, texture);
}
void writeOutDepthBeforePass(id<MTLCommandBuffer> commandBuffer, MTLRenderPassDescriptor *next) {
    id<MTLTexture> texture = depthInHiZ(commandBuffer);
    if (!texture) return;
    MTLRenderPassDepthAttachmentDescriptor *depth = next.depthAttachment;
    NSUInteger level = depth.level, slice = depth.slice;
    const BOOL goesOn = depth.texture && rootTexture(depth.texture, &level, &slice) == texture;
    const BOOL mayBeRead = texture.heap && depth.loadAction == MTLLoadActionLoad;  // by the pass itself, if it only tests the depth
    if (!goesOn || mayBeRead) writeOut(commandBuffer, texture);
}

// Compute reads and copies write multisampled depth out by themselves, but not depth from a heap, whose memory they may also use for another
static id<MTLCommandBuffer> readyForOtherWork(id<MTLCommandBuffer> commandBuffer) {
    id<MTLTexture> texture = depthInHiZ(commandBuffer);
    if (texture.heap) writeOut(commandBuffer, texture);
    return commandBuffer;
}
typedef id (*MakeEncoder)(id, SEL);
typedef id (*MakeEncoderWith)(id, SEL, id);
typedef id (*MakeEncoderOfType)(id, SEL, MTLDispatchType);
static MakeEncoder originalCompute, originalBlit;
static MakeEncoderWith originalComputeWith, originalBlitWith;
static MakeEncoderOfType originalComputeOfType;
static id computeEncoder(id self, SEL _cmd) { return originalCompute(readyForOtherWork(self), _cmd); }
static id computeEncoderWith(id self, SEL _cmd, id descriptor) { return originalComputeWith(readyForOtherWork(self), _cmd, descriptor); }
static id computeEncoderOfType(id self, SEL _cmd, MTLDispatchType type) { return originalComputeOfType(readyForOtherWork(self), _cmd, type); }
static id blitEncoder(id self, SEL _cmd) { return originalBlit(readyForOtherWork(self), _cmd); }
static id blitEncoderWith(id self, SEL _cmd, id descriptor) { return originalBlitWith(readyForOtherWork(self), _cmd, descriptor); }
void installIntelDepthWriteOut(void) {
    static const char kCommandBuffer[] = "MTLIGAccelCommandBuffer";
    if (originalCompute || !isIvyBridgeDriver()) return;
    originalCompute = (MakeEncoder)replaceMethod(kCommandBuffer, "computeCommandEncoder", (IMP)computeEncoder);
    originalComputeWith = (MakeEncoderWith)replaceMethod(kCommandBuffer, "computeCommandEncoderWithDescriptor:", (IMP)computeEncoderWith);
    originalComputeOfType = (MakeEncoderOfType)replaceMethod(kCommandBuffer, "computeCommandEncoderWithDispatchType:", (IMP)computeEncoderOfType);
    originalBlit = (MakeEncoder)replaceMethod(kCommandBuffer, "blitCommandEncoder", (IMP)blitEncoder);
    originalBlitWith = (MakeEncoderWith)replaceMethod(kCommandBuffer, "blitCommandEncoderWithDescriptor:", (IMP)blitEncoderWith);
}
