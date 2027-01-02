// Rendering without attachments (MoltenVK's subpasses, Safari's WebGPU, ANGLE's pixel local storage): Metal's validation aborts on such
// a pipeline ("No valid pixelFormats set") where the GPU isn't of family 2. The pipeline gets a color attachment 0 of R8Unorm that is
// never written, the pass a private texture for it. Pipelines without rasterization too: Safari's WebGPU has vertex-only ones, and
// they draw in passes of any format. (s79, s85) LEGACY_METAL_NO_ATTACHMENTS=0 turns it off.
#import "Descriptors.h"
#import "KeepUntilCompleted.h"

static BOOL needsAttachment(id<MTLDevice> device) {
    static dispatch_once_t once;
    static BOOL on;
    dispatch_once(&once, ^{ on = !switchedOff("LEGACY_METAL_NO_ATTACHMENTS"); });
    return on && ![device supportsFamily:MTLGPUFamilyMac2];
}

MTLRenderPipelineDescriptor *pipelineWithAttachment(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor) {
    if (descriptor.depthAttachmentPixelFormat != MTLPixelFormatInvalid || descriptor.stencilAttachmentPixelFormat != MTLPixelFormatInvalid)
        return descriptor;
    for (NSUInteger i = 0; i < kColorAttachments; i++)
        if (descriptor.colorAttachments[i].pixelFormat != MTLPixelFormatInvalid) return descriptor;
    if (!needsAttachment(device)) return descriptor;
    MTLRenderPipelineDescriptor *changed = [descriptor copy];
    changed.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    changed.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
    report("render pipeline without attachments: got a masked one");
    return changed;
}

static NSCache *targetsOf(id<MTLDevice> device) {
    static const void *kTargetsKey = &kTargetsKey;
    @synchronized((id)device) {
        NSCache *targets = objc_getAssociatedObject(device, kTargetsKey);
        if (!targets) {
            targets = [NSCache new];
            targets.countLimit = 8;
            objc_setAssociatedObject(device, kTargetsKey, targets, OBJC_ASSOCIATION_RETAIN);
        }
        return targets;
    }
}

static MTLTextureType targetType(NSUInteger layers, NSUInteger samples) {
    if (samples > 1) return layers > 1 ? MTLTextureType2DMultisampleArray : MTLTextureType2DMultisample;
    return layers > 1 ? MTLTextureType2DArray : MTLTextureType2D;
}

static id<MTLTexture> targetFor(id<MTLDevice> device, MTLRenderPassDescriptor *pass) {
    NSUInteger layers = MAX(pass.renderTargetArrayLength, 1ul), samples = MAX(pass.defaultRasterSampleCount, 1ul);
    NSArray *size = @[@(pass.renderTargetWidth), @(pass.renderTargetHeight), @(layers), @(samples)];
    id<MTLTexture> target = [targetsOf(device) objectForKey:size];
    if (target) return target;
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor new];
    descriptor.textureType = targetType(layers, samples);
    descriptor.pixelFormat = MTLPixelFormatR8Unorm;
    descriptor.width = pass.renderTargetWidth;
    descriptor.height = pass.renderTargetHeight;
    descriptor.arrayLength = layers;
    descriptor.sampleCount = samples;
    descriptor.usage = MTLTextureUsageRenderTarget;
    descriptor.storageMode = MTLStorageModePrivate;
    target = [device newTextureWithDescriptor:descriptor];
    if (target) [targetsOf(device) setObject:target forKey:size];
    return target;
}

MTLRenderPassDescriptor *passWithAttachment(id<MTLCommandBuffer> commandBuffer, MTLRenderPassDescriptor *descriptor) {
    if (!descriptor.renderTargetWidth || !descriptor.renderTargetHeight || descriptor.depthAttachment.texture ||
        descriptor.stencilAttachment.texture)
        return descriptor;
    for (NSUInteger i = 0; i < kColorAttachments; i++)
        if (descriptor.colorAttachments[i].texture) return descriptor;
    id<MTLDevice> device = commandBuffer.device;
    id<MTLTexture> target = needsAttachment(device) ? targetFor(device, descriptor) : nil;
    if (!target) return descriptor;
    keepUntilCompleted(commandBuffer, target);  // the cache lets go of it when other sizes come
    MTLRenderPassDescriptor *changed = [descriptor copy];
    changed.colorAttachments[0].texture = target;
    changed.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    changed.colorAttachments[0].storeAction = MTLStoreActionDontCare;
    report("render pass without attachments: got one of its size");
    return changed;
}
