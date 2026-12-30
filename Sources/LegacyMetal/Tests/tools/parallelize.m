// parallelize.dylib: turns every ordinary render pass of a test into a parallel pass with one sub-encoder, on every GPU. The drivers build
// parallel passes out of several parts, which LegacyMetalCompat's changes to passes have to survive.
//   clang -arch x86_64 -dynamiclib -fobjc-arc -O1 -framework Foundation -framework Metal -o parallelize.dylib tools/parallelize.m
//   DYLD_INSERT_LIBRARIES=$PWD/parallelize.dylib build/<test> <GPU name>
// Says on stderr how many passes it changed: none means that the test proves nothing.
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <objc/runtime.h>

static const void *kParallel = &kParallel;  // sub-encoder: the parallel encoder it ends
static _Atomic int changed;
static _Thread_local int inDriver;  // which makes the parts of a parallel pass with the same method

// The passes that LegacyMetalCompat adds stay ordinary, as they are when an app makes a parallel one.
static BOOL isApp(const void *caller) {
    Dl_info image;
    return !dladdr(caller, &image) || !(strstr(image.dli_fname, "LegacyMetalCompat") || strstr(image.dli_fname, "MTLDriver") ||
                                        strstr(image.dli_fname, "/Metal.framework/"));
}
static void replace(Class class, SEL name, id (^wrapper)(IMP original)) {
    Method method = class_getInstanceMethod(class, name);
    if (!method) return;
    IMP changedTo = imp_implementationWithBlock(wrapper(method_getImplementation(method)));
    if (!class_addMethod(class, name, changedTo, method_getTypeEncoding(method))) method_setImplementation(method, changedTo);
}

static void changePasses(Class commandBuffer) {
    const SEL name = @selector(renderCommandEncoderWithDescriptor:);
    replace(commandBuffer, name, ^id(IMP original) {
        return ^id<MTLRenderCommandEncoder>(id<MTLCommandBuffer> self, MTLRenderPassDescriptor *pass) {
            if (inDriver || !pass || !isApp(__builtin_return_address(0))) return ((id (*)(id, SEL, id))original)(self, name, pass);
            id<MTLRenderCommandEncoder> encoder;
            inDriver++;
            @autoreleasepool {  // the parts' command buffers count against the queue's 64
                id<MTLParallelRenderCommandEncoder> parallel = [self parallelRenderCommandEncoderWithDescriptor:pass];
                encoder = [parallel renderCommandEncoder];
                if (encoder) objc_setAssociatedObject(encoder, kParallel, parallel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            inDriver--;
            changed++;
            return encoder;
        };
    });
}
static void endBoth(Class encoder) {
    replace(encoder, @selector(endEncoding), ^id(IMP original) {
        return ^(id self) {
            id<MTLParallelRenderCommandEncoder> parallel = objc_getAssociatedObject(self, kParallel);
            ((void (*)(id, SEL))original)(self, @selector(endEncoding));
            if (!parallel) return;
            objc_setAssociatedObject(self, kParallel, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            inDriver++;
            @autoreleasepool { [parallel endEncoding]; }
            inDriver--;
        };
    });
}
// Store actions given later belong to the parallel encoder. A store action, and for colors the attachment
static void giveToParallel(Class encoder, SEL name) {
    replace(encoder, name, ^id(IMP original) {
        return ^(id self, NSUInteger action, NSUInteger index) {
            id parallel = objc_getAssociatedObject(self, kParallel);
            id target = parallel ?: self;
            ((void (*)(id, SEL, NSUInteger, NSUInteger))(parallel ? [parallel methodForSelector:name] : original))(target, name, action, index);
        };
    });
}

__attribute__((constructor)) static void start(void) {
    @autoreleasepool {
        NSMutableSet<Class> *known = [NSMutableSet set];
        for (id<MTLDevice> device in MTLCopyAllDevices()) {
            id<MTLCommandBuffer> commandBuffer = [[device newCommandQueue] commandBuffer];
            MTLTextureDescriptor *small = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
            small.usage = MTLTextureUsageRenderTarget;
            small.storageMode = MTLStorageModePrivate;
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = [device newTextureWithDescriptor:small];
            id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
            [encoder endEncoding];
            Class buffers = object_getClass(commandBuffer), encoders = object_getClass(encoder);
            if (!encoder || [known containsObject:buffers]) continue;
            [known addObject:buffers];
            changePasses(buffers);
            endBoth(encoders);
            giveToParallel(encoders, @selector(setColorStoreAction:atIndex:));
            giveToParallel(encoders, @selector(setDepthStoreAction:));
            giveToParallel(encoders, @selector(setStencilStoreAction:));
        }
    }
}
__attribute__((destructor)) static void finish(void) { fprintf(stderr, "parallelize: %d passes\n", changed); }
