// Render pipelines the Haswell and Ivy Bridge drivers get wrong.
#import "Descriptors.h"

static BOOL isIntel(id<MTLDevice> device) {
    return [device isKindOfClass:objc_getClass("MTLIGAccelDevice")] && (isHaswellDriver() || isIvyBridgeDriver());
}

// A pipeline without a fragment function leaves a depth attachment that later passes can't use: Equal passes nowhere. With an empty
// fragment function it writes the right depth. (s21, i85) LEGACY_METAL_DEPTH_ONLY=0 turns it off.
static id<MTLFunction> emptyFragmentFunction(id<MTLDevice> device) {
    static const void *kEmptyKey = &kEmptyKey;
    @synchronized((id)device) {
        id<MTLFunction> empty = objc_getAssociatedObject(device, kEmptyKey);
        if (!empty) {
            id<MTLLibrary> library = [device newLibraryWithSource:@"fragment void legacyMetalEmpty() {}" options:nil error:nil];
            empty = [library newFunctionWithName:@"legacyMetalEmpty"];
            objc_setAssociatedObject(device, kEmptyKey, empty, OBJC_ASSOCIATION_RETAIN);
        }
        return empty;
    }
}

MTLRenderPipelineDescriptor *pipelineWithFragmentFunction(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor) {
    if (descriptor.fragmentFunction || !descriptor.rasterizationEnabled || !isIntel(device) || switchedOff("LEGACY_METAL_DEPTH_ONLY") ||
        (descriptor.depthAttachmentPixelFormat == MTLPixelFormatInvalid && descriptor.stencilAttachmentPixelFormat == MTLPixelFormatInvalid))
        return descriptor;
    for (NSUInteger i = 0; i < kColorAttachments; i++)
        if (descriptor.colorAttachments[i].pixelFormat != MTLPixelFormatInvalid) return descriptor;
    id<MTLFunction> empty = emptyFragmentFunction(device);
    if (!empty) return descriptor;
    MTLRenderPipelineDescriptor *changed = [descriptor copy];
    changed.fragmentFunction = empty;
    report("depth-only render pipeline: got an empty fragment function");
    return changed;
}

// WebKit's WebGPU sets the pipeline's sample mask, and the drivers take 0 for no mask: every sample is drawn. A bit past the last sample
// covers none. (s30) LEGACY_METAL_SAMPLE_MASK=0 turns it off.
@interface MTLRenderPipelineDescriptor (LegacyMetalSampleMask)
@property NSUInteger sampleMask;
@end
MTLRenderPipelineDescriptor *pipelineWithSampleMask(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor) {
    enum { kPastLastSample = 0x100 };
    if (![descriptor respondsToSelector:@selector(sampleMask)] || descriptor.sampleMask || !isIntel(device) || switchedOff("LEGACY_METAL_SAMPLE_MASK"))
        return descriptor;
    MTLRenderPipelineDescriptor *changed = [descriptor copy];
    changed.sampleMask = kPastLastSample;
    report("render pipeline with sample mask 0: a mask that covers no sample");
    return changed;
}

// A fragment function's coverage ([[sample_mask]], alpha-to-coverage) travels with the color write: without depth, stencil or a color
// attachment that is written it is dropped, and occlusion queries count every sample. Such pipelines write their first blendable
// attachment through a blend that keeps it. (s38) LEGACY_METAL_COVERAGE=0 turns it off.
static BOOL blendable(MTLPixelFormat format) {
    switch (format) {
    case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint: case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint:
    case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint: case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint:
    case MTLPixelFormatRG16Uint: case MTLPixelFormatRG16Sint: case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA8Sint:
    case MTLPixelFormatRGB10A2Uint: case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRGBA16Uint:
    case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: case MTLPixelFormatInvalid:
        return NO;
    default:
        return YES;
    }
}
static BOOL writesColor(MTLRenderPipelineDescriptor *descriptor) {
    for (NSUInteger i = 0; i < kColorAttachments; i++)
        if (descriptor.colorAttachments[i].pixelFormat != MTLPixelFormatInvalid && descriptor.colorAttachments[i].writeMask != MTLColorWriteMaskNone)
            return YES;
    return NO;
}

// 66. Where a pass or one before it has cleared a compressed color target, Kepler loses samples from the count of a draw of up to 16x16 pixels
// or so that writes no color and has no depth or stencil attachment. Such a draw counts right once it writes through the same blend. Only
// for formats in which that keeps every bit: in a float one it can flush denormals and change a NaN's bits. (n16)
static BOOL keptByBlend(MTLPixelFormat format) {
    switch (format) {
    case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Snorm: case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Snorm:
    case MTLPixelFormatRG8Unorm: case MTLPixelFormatRG8Snorm: case MTLPixelFormatRG16Unorm: case MTLPixelFormatRG16Snorm:
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatRGBA8Snorm: case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatBGRA8Unorm_sRGB: case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatBGR10A2Unorm: case MTLPixelFormatRGBA16Unorm:
    case MTLPixelFormatRGBA16Snorm:
        return YES;
    default:
        return NO;
    }
}
MTLRenderPipelineDescriptor *pipelineWritingCoverage(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor) {
    const BOOL intel = isIntel(device), kepler = !intel && [device isKindOfClass:objc_getClass("NVMTLDevice")];
    if (!descriptor.fragmentFunction || !descriptor.rasterizationEnabled || (!intel && !kepler) ||
        switchedOff(intel ? "LEGACY_METAL_COVERAGE" : "LEGACY_METAL_KEPLER_MASKED_DRAWS") ||
        descriptor.depthAttachmentPixelFormat != MTLPixelFormatInvalid || descriptor.stencilAttachmentPixelFormat != MTLPixelFormatInvalid ||
        (intel && descriptor.rasterSampleCount <= 1 && !descriptor.alphaToCoverageEnabled) || writesColor(descriptor))
        return descriptor;
    BOOL (*const usable)(MTLPixelFormat) = intel ? blendable : keptByBlend;
    NSUInteger target = 0;
    while (target < kColorAttachments && !usable(descriptor.colorAttachments[target].pixelFormat)) target++;
    if (target == kColorAttachments) return descriptor;
    MTLRenderPipelineDescriptor *changed = [descriptor copy];
    MTLRenderPipelineColorAttachmentDescriptor *attachment = changed.colorAttachments[target];
    attachment.writeMask = MTLColorWriteMaskAll;
    attachment.blendingEnabled = YES;
    attachment.rgbBlendOperation = attachment.alphaBlendOperation = MTLBlendOperationAdd;
    attachment.sourceRGBBlendFactor = attachment.sourceAlphaBlendFactor = MTLBlendFactorZero;
    attachment.destinationRGBBlendFactor = attachment.destinationAlphaBlendFactor = MTLBlendFactorOne;
    report("render pipeline without writes: color attachment %lu written through a blend that keeps it", (unsigned long)target);
    return changed;
}
