// 2x MSAA on Ivy Bridge and Haswell, which have only 4x: Metal's validation aborts on a 2x texture (Tahoe's Sequoia wallpaper renders
// into one). A sample count of 2 becomes 4 everywhere it comes in; supportsTextureSampleCount:2 still says no, and shaders see 4
// samples. (s83) LEGACY_METAL_TWO_SAMPLES=0 turns it off.
#import "Descriptors.h"

static BOOL lacksTwoSamples(id<MTLDevice> device) {
    static dispatch_once_t once;
    static BOOL on;
    dispatch_once(&once, ^{ on = !switchedOff("LEGACY_METAL_TWO_SAMPLES"); });
    return on && ![device supportsTextureSampleCount:2] && [device supportsTextureSampleCount:4];
}

MTLRenderPipelineDescriptor *pipelineWithFourSamples(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor) {
    if (descriptor.rasterSampleCount != 2 || !lacksTwoSamples(device)) return descriptor;
    MTLRenderPipelineDescriptor *changed = [descriptor copy];
    changed.rasterSampleCount = 4;
    report("2x render pipeline made 4x");
    return changed;
}

MTLRenderPassDescriptor *passWithFourSamples(id<MTLDevice> device, MTLRenderPassDescriptor *descriptor) {
    if (descriptor.defaultRasterSampleCount != 2 || !lacksTwoSamples(device)) return descriptor;
    MTLRenderPassDescriptor *changed = [descriptor copy];
    changed.defaultRasterSampleCount = 4;
    report("2x render pass made 4x");
    return changed;
}

MTLTextureDescriptor *textureWithFourSamples(id<MTLDevice> device, MTLTextureDescriptor *descriptor) {
    if (descriptor.sampleCount != 2 || !lacksTwoSamples(device)) return descriptor;
    MTLTextureDescriptor *changed = [descriptor copy];
    changed.sampleCount = 4;
    report("2x texture made 4x");
    return changed;
}
