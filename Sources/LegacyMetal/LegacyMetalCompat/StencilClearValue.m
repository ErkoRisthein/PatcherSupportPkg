// Stencil clear values above 255, which Safari's WebGPU passes through: on Kepler the stencil stays unwritten or the command buffer
// fails. Only the 8 bits a stencil has are kept. (n49)
#import "Descriptors.h"

MTLRenderPassDescriptor *passWithStencilClearIn8Bits(MTLRenderPassDescriptor *descriptor) {
    if (descriptor.stencilAttachment.clearStencil <= 0xff) return descriptor;
    MTLRenderPassDescriptor *changed = [descriptor copy];
    changed.stencilAttachment.clearStencil &= 0xff;
    return changed;
}
