// Memoryless storage, which only Apple's GPUs have: Metal's validation aborts on it, and Safari's WebGPU uses it for transient
// attachments. Such textures become private. (s27)
#import "Descriptors.h"

MTLTextureDescriptor *textureWithMemory(id<MTLDevice> device, MTLTextureDescriptor *descriptor) {
    if (descriptor.storageMode != MTLStorageModeMemoryless || [device supportsFamily:MTLGPUFamilyApple1]) return descriptor;
    MTLTextureDescriptor *changed = [descriptor copy];
    changed.storageMode = MTLStorageModePrivate;
    report("memoryless texture made private");
    return changed;
}
