// Runs the changes of Descriptors.h where Metal and the GPU drivers take descriptors in.
#import "Descriptors.h"

static MTLRenderPipelineDescriptor *changedPipeline(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor) {
    if (!descriptor) return nil;
    descriptor = pipelineWithFourSamples(device, descriptor);
    descriptor = pipelineWithAttachment(device, descriptor);
    descriptor = pipelineWithFragmentFunction(device, descriptor);
    descriptor = pipelineWithoutUnusedSecondSource(device, descriptor);
    descriptor = pipelineWithSampleMask(device, descriptor);
    return pipelineWritingCoverage(device, descriptor);
}
static BOOL isOrdinaryPass(__unsafe_unretained MTLRenderPassDescriptor *pass) {  // nothing for any of the changes below, as in nearly every pass
    return pass.defaultRasterSampleCount != 2 && !(pass.renderTargetWidth && pass.renderTargetHeight) && pass.stencilAttachment.clearStencil <= 0xff;
}
static MTLRenderPassDescriptor *changedPass(id<MTLCommandBuffer> commandBuffer, MTLRenderPassDescriptor *descriptor) {
    if (!descriptor) return nil;
    descriptor = passWithFourSamples(commandBuffer.device, descriptor);
    descriptor = passWithAttachment(commandBuffer, descriptor);
    return passWithStencilClearIn8Bits(descriptor);
}
static MTLTextureDescriptor *changedTexture(id<MTLDevice> device, MTLTextureDescriptor *descriptor) {
    if (!descriptor) return nil;
    return textureWithMemory(device, textureWithFourSamples(device, descriptor));
}

static id (*originalPipeline)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
static id (*originalPipelineReflection)(id, SEL, id, MTLPipelineOption, void *, NSError **) NS_RETURNS_RETAINED;
static void (*originalPipelineAsync)(id, SEL, id, id);
static void (*originalPipelineReflectionAsync)(id, SEL, id, MTLPipelineOption, id);

static id newPipeline(id self, SEL _cmd, id descriptor, NSError **error) NS_RETURNS_RETAINED;
static id newPipeline(id self, SEL _cmd, id descriptor, NSError **error) {
    return originalPipeline(self, _cmd, changedPipeline(self, descriptor), error);
}
static id newPipelineReflection(id self, SEL _cmd, id descriptor, MTLPipelineOption options, void *reflection, NSError **error) NS_RETURNS_RETAINED;
static id newPipelineReflection(id self, SEL _cmd, id descriptor, MTLPipelineOption options, void *reflection, NSError **error) {
    return originalPipelineReflection(self, _cmd, changedPipeline(self, descriptor), options, reflection, error);
}
static void newPipelineAsync(id self, SEL _cmd, id descriptor, id handler) {
    originalPipelineAsync(self, _cmd, changedPipeline(self, descriptor), handler);
}
static void newPipelineReflectionAsync(id self, SEL _cmd, id descriptor, MTLPipelineOption options, id handler) {
    originalPipelineReflectionAsync(self, _cmd, changedPipeline(self, descriptor), options, handler);
}

static void changePipelines(void) {
    static const char kDevice[] = "_MTLDevice";
    if (originalPipeline) return;
    originalPipeline = (void *)replaceMethod(kDevice, "newRenderPipelineStateWithDescriptor:error:", (IMP)newPipeline);
    originalPipelineReflection =
        (void *)replaceMethod(kDevice, "newRenderPipelineStateWithDescriptor:options:reflection:error:", (IMP)newPipelineReflection);
    originalPipelineAsync = (void *)replaceMethod(kDevice, "newRenderPipelineStateWithDescriptor:completionHandler:", (IMP)newPipelineAsync);
    originalPipelineReflectionAsync =
        (void *)replaceMethod(kDevice, "newRenderPipelineStateWithDescriptor:options:completionHandler:", (IMP)newPipelineReflectionAsync);
}

// Passes, textures and heap sizes are the driver's own methods, so each driver keeps its originals.
static Method driverMethod(const char *className, const char *selector) {
    return definesMethod(className, selector) ? class_getInstanceMethod(objc_getClass(className), sel_registerName(selector)) : NULL;
}
static void changePasses(const char *commandBuffer, const char *selector) {
    Method method = driverMethod(commandBuffer, selector);
    if (!method) return;
    SEL _cmd = method_getName(method);
    id (*original)(id, SEL, id) = (void *)method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^id(__unsafe_unretained id<MTLCommandBuffer> self, __unsafe_unretained MTLRenderPassDescriptor *descriptor) {
        if (isOrdinaryPass(descriptor)) return original(self, _cmd, descriptor);
        return original(self, _cmd, changedPass(self, descriptor));
    }));
}
static void changeHeapSizes(const char *device) {
    Method method = driverMethod(device, "heapTextureSizeAndAlignWithDescriptor:");
    if (!method) return;
    SEL _cmd = method_getName(method);
    MTLSizeAndAlign (*original)(id, SEL, id) = (void *)method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^MTLSizeAndAlign(id self, MTLTextureDescriptor *descriptor) {
        return original(self, _cmd, changedTexture(self, descriptor));
    }));
}

// Metal validates the app's own texture descriptor and the driver makes the texture from it: changed in place, as the app sees.
static BOOL (*originalValidate)(id, SEL, id);
static BOOL validateTexture(MTLTextureDescriptor *self, SEL _cmd, id<MTLDevice> device) {
    MTLTextureDescriptor *changed = changedTexture(device, self);
    self.sampleCount = changed.sampleCount;
    self.storageMode = changed.storageMode;
    return originalValidate(self, _cmd, device);
}

void installDescriptorChanges(void) {
    static struct { const char *device, *commandBuffer; BOOL done; } drivers[] = {
        {"MTLIGAccelDevice", "MTLIGAccelCommandBuffer", NO}, {"NVMTLDevice", "NVMTLCommandBuffer", NO}};
    changePipelines();
    if (!originalValidate) originalValidate = (void *)replaceMethod("MTLTextureDescriptorInternal", "validateWithDevice:", (IMP)validateTexture);
    for (size_t i = 0; i < sizeof drivers / sizeof *drivers; i++) {
        if (drivers[i].done || !objc_getClass(drivers[i].device)) continue;
        drivers[i].done = YES;
        changePasses(drivers[i].commandBuffer, "renderCommandEncoderWithDescriptor:");
        changePasses(drivers[i].commandBuffer, "parallelRenderCommandEncoderWithDescriptor:");
        changeHeapSizes(drivers[i].device);
    }
}
