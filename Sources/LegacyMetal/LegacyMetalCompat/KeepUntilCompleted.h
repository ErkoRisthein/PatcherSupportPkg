// What a fix puts into a command buffer has to live until the GPU is done with it. Ordinary command buffers see to that themselves, those
// without retained references (MoltenVK's, wgpu's) leave it to the app, which doesn't know about the fix. (a38)
#import <Metal/Metal.h>

static inline void keepUntilCompleted(id<MTLCommandBuffer> commandBuffer, id object) {
    if (!object || commandBuffer.retainedReferences) return;
    [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> completed) { (void)object; }];
}
