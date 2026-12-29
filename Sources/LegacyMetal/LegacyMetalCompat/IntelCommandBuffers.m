// Command buffers that don't retain what is encoded into them (MoltenVK's) would lose the textures and buffers that the fixes put into them
// before the GPU has run them. These drivers' queues only make ones that do. (s94)
#import "IntelDrivers.h"

static const char kQueue[] = "MTLIGAccelCommandQueue";
static id unretainedCommandBuffer(id self, SEL _cmd) { return [(id<MTLCommandQueue>)self commandBuffer]; }

static id (*originalWithDescriptor)(id, SEL, MTLCommandBufferDescriptor *);
static id commandBufferWithDescriptor(id self, SEL _cmd, MTLCommandBufferDescriptor *descriptor) {
    if (descriptor && !descriptor.retainedReferences && [self isKindOfClass:objc_getClass(kQueue)]) {
        descriptor = [descriptor copy];
        descriptor.retainedReferences = YES;
    }
    return originalWithDescriptor(self, _cmd, descriptor);
}

void installIntelCommandBuffers(void) {
    if (originalWithDescriptor || !objc_getClass(kQueue)) return;
    replaceMethod(kQueue, "commandBufferWithUnretainedReferences", (IMP)unretainedCommandBuffer);
    originalWithDescriptor = (void *)replaceMethod("_MTLCommandQueue", "commandBufferWithDescriptor:", (IMP)commandBufferWithDescriptor);
}
