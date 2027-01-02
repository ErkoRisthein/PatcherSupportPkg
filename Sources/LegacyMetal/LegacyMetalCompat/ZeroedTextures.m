// New depth, stencil and 3D textures hold what was in the memory before on the Kepler, Haswell, Ivy Bridge and GCN drivers; Apple's GPUs hand
// out zeroed memory. Safari's WebGPU counts on that: it doesn't clear a new depth or stencil texture that a pass loads, nor every plane of
// a 3D texture, so a web page could read another app's freed memory. In WebKit's GPU process each such texture that can be a render
// target is cleared, every level and slice or plane, before the driver's newTextureWithDescriptor: returns: 1.5-3 ms each, which Chrome,
// Firefox and WebGL don't need. (s89) LEGACY_METAL_ZERO_TEXTURES=1 turns it on in any process, =0 off.
#import "LegacyMetalCompat.h"

static BOOL zeroingOn(void) {
    static dispatch_once_t once;
    static BOOL on;
    dispatch_once(&once, ^{  // at the first texture: a test can still set the variable in main()
        const char *setting = getenv("LEGACY_METAL_ZERO_TEXTURES");
        on = setting ? !strcmp(setting, "1") : !strcmp(getprogname(), "com.apple.WebKit.GPU");
    });
    return on;
}

static BOOL hasDepth(MTLPixelFormat format) {
    return format == MTLPixelFormatDepth16Unorm || format == MTLPixelFormatDepth32Float || format == MTLPixelFormatDepth24Unorm_Stencil8 ||
           format == MTLPixelFormatDepth32Float_Stencil8;
}
static BOOL hasStencil(MTLPixelFormat format) {
    return format == MTLPixelFormatStencil8 || format == MTLPixelFormatDepth24Unorm_Stencil8 || format == MTLPixelFormatDepth32Float_Stencil8;
}

static id<MTLCommandQueue> clearingQueue(id<MTLDevice> device) {
    static const void *kQueueKey = &kQueueKey;
    @synchronized((id)device) {
        id<MTLCommandQueue> queue = objc_getAssociatedObject(device, kQueueKey);
        if (!queue) objc_setAssociatedObject(device, kQueueKey, queue = [device newCommandQueue], OBJC_ASSOCIATION_RETAIN);
        return queue;
    }
}

static MTLRenderPassDescriptor *clearOfPlane(id<MTLTexture> texture, NSUInteger level, NSUInteger plane) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassColorAttachmentDescriptor *color = pass.colorAttachments[0];
    color.texture = texture, color.level = level, color.depthPlane = plane;
    color.loadAction = MTLLoadActionClear, color.clearColor = MTLClearColorMake(0, 0, 0, 0), color.storeAction = MTLStoreActionStore;
    return pass;
}
static MTLRenderPassDescriptor *clearOfSlice(id<MTLTexture> texture, NSUInteger level, NSUInteger slice) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    if (hasDepth(texture.pixelFormat)) {
        pass.depthAttachment.texture = texture, pass.depthAttachment.level = level, pass.depthAttachment.slice = slice;
        pass.depthAttachment.loadAction = MTLLoadActionClear, pass.depthAttachment.clearDepth = 0, pass.depthAttachment.storeAction = MTLStoreActionStore;
    }
    if (hasStencil(texture.pixelFormat)) {
        pass.stencilAttachment.texture = texture, pass.stencilAttachment.level = level, pass.stencilAttachment.slice = slice;
        pass.stencilAttachment.loadAction = MTLLoadActionClear, pass.stencilAttachment.clearStencil = 0, pass.stencilAttachment.storeAction = MTLStoreActionStore;
    }
    return pass;
}

static void clear(id<MTLDevice> device, id<MTLTexture> texture) {
    BOOL cube = texture.textureType == MTLTextureTypeCube || texture.textureType == MTLTextureTypeCubeArray, volume = texture.textureType == MTLTextureType3D;
    id<MTLCommandBuffer> commands = [clearingQueue(device) commandBuffer];
    for (NSUInteger level = 0; level < texture.mipmapLevelCount; level++) {
        NSUInteger parts = volume ? MAX(texture.depth >> level, (NSUInteger)1) : MAX(texture.arrayLength, (NSUInteger)1) * (cube ? 6 : 1);
        for (NSUInteger part = 0; part < parts; part++)
            [[commands renderCommandEncoderWithDescriptor:volume ? clearOfPlane(texture, level, part) : clearOfSlice(texture, level, part)] endEncoding];
    }
    [commands commit];
    [commands waitUntilCompleted];
    report("new texture of format %lu cleared, %lu levels", (unsigned long)texture.pixelFormat, (unsigned long)texture.mipmapLevelCount);
}

static void clearNewTextures(const char *device) {
    static const char kNewTexture[] = "newTextureWithDescriptor:";
    if (!definesMethod(device, kNewTexture)) return;
    id (*original)(id, SEL, id) NS_RETURNS_RETAINED = (void *)method_getImplementation(class_getInstanceMethod(objc_getClass(device), sel_registerName(kNewTexture)));
    id (^newTexture)(id, MTLTextureDescriptor *) NS_RETURNS_RETAINED = ^id(id<MTLDevice> self, MTLTextureDescriptor *descriptor) NS_RETURNS_RETAINED {
        id<MTLTexture> texture = original(self, sel_registerName(kNewTexture), descriptor);
        MTLPixelFormat format = descriptor.pixelFormat;
        if (texture && zeroingOn() && (descriptor.usage & MTLTextureUsageRenderTarget) &&
            (hasDepth(format) || hasStencil(format) || descriptor.textureType == MTLTextureType3D))
            clear(self, texture);
        return texture;
    };
    replaceMethod(device, kNewTexture, imp_implementationWithBlock(newTexture));
}

void installZeroedTextures(void) {
    static const char *const kDevices[] = {"NVMTLDevice", "MTLIGAccelDevice", "BronzeMtlDevice"};
    static BOOL done[sizeof kDevices / sizeof *kDevices];
    if (switchedOff("LEGACY_METAL_ZERO_TEXTURES")) return;
    for (size_t i = 0; i < sizeof kDevices / sizeof *kDevices; i++) {
        if (done[i] || !objc_getClass(kDevices[i])) continue;
        done[i] = YES;
        clearNewTextures(kDevices[i]);
    }
}
