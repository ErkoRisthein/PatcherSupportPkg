// othercalls.dylib: a test's blit and compute encoders and command buffers are made with the calls that take a descriptor, which apps also use and
// LegacyMetalCompat's changes have to see as well. Says on stderr how many it changed.
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <objc/runtime.h>
static _Atomic int encoders, buffers;
static _Thread_local int inside;
static BOOL isApp(const void *caller) {
    Dl_info image;
    return !dladdr(caller, &image) || !(strstr(image.dli_fname, "LegacyMetalCompat") || strstr(image.dli_fname, "MTLDriver") || strstr(image.dli_fname, "/Metal.framework/") || strstr(image.dli_fname, "MTLIntel"));
}
static void replace(Class class, SEL name, id (^wrapper)(IMP original)) {
    Method method = class_getInstanceMethod(class, name);
    if (!method) return;
    IMP to = imp_implementationWithBlock(wrapper(method_getImplementation(method)));
    if (!class_addMethod(class, name, to, method_getTypeEncoding(method))) method_setImplementation(method, to);
}
static void change(id<MTLDevice> device) {
    static NSMutableSet *done; if (!done) done = [NSMutableSet new];
    @autoreleasepool {
        id<MTLCommandQueue> queue = [device newCommandQueue]; Class q = object_getClass(queue), c = object_getClass([queue commandBuffer]);
        if ([done containsObject:NSStringFromClass(c)]) return; [done addObject:NSStringFromClass(c)];
        replace(c, @selector(blitCommandEncoder), ^id(IMP original) { return ^id(id<MTLCommandBuffer> self) {
            if (inside || !isApp(__builtin_return_address(0))) return ((id (*)(id, SEL))original)(self, @selector(blitCommandEncoder));
            id e; inside++; @autoreleasepool { e = [self blitCommandEncoderWithDescriptor:[MTLBlitPassDescriptor blitPassDescriptor]]; } inside--; encoders++; return e; }; });
        replace(c, @selector(computeCommandEncoder), ^id(IMP original) { return ^id(id<MTLCommandBuffer> self) {
            if (inside || !isApp(__builtin_return_address(0))) return ((id (*)(id, SEL))original)(self, @selector(computeCommandEncoder));
            id e; inside++; @autoreleasepool { e = [self computeCommandEncoderWithDescriptor:[MTLComputePassDescriptor computePassDescriptor]]; } inside--; encoders++; return e; }; });
        replace(q, @selector(commandBuffer), ^id(IMP original) { return ^id(id<MTLCommandQueue> self) {
            if (inside || !isApp(__builtin_return_address(0))) return ((id (*)(id, SEL))original)(self, @selector(commandBuffer));
            id b; inside++; @autoreleasepool { b = [self commandBufferWithDescriptor:[MTLCommandBufferDescriptor new]]; } inside--; buffers++; return b; }; });
    }
}
static void end(void) { fprintf(stderr, "othercalls: %d encoders, %d command buffers\n", encoders, buffers); }
__attribute__((constructor)) static void start(void) { @autoreleasepool { for (id<MTLDevice> d in MTLCopyAllDevices()) change(d); } atexit(end); }
