// Changes to the descriptors that pipelines, passes and textures are made from. Each function returns the descriptor as it is, or a
// changed copy; Descriptors.m lists them in the order they run.
#import "LegacyMetalCompat.h"

enum { kColorAttachments = 8 };

// PassAttachments.m: the attachments of a pass, colors first, not retained. NULL: not made yet, so it has no texture
enum { kPassDepth = kColorAttachments, kPassStencil, kPassAttachments };
void passAttachments(const void *pass, const void *attachments[kPassAttachments]);
// WithoutAttachments.m
MTLRenderPipelineDescriptor *pipelineWithAttachment(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor);
MTLRenderPassDescriptor *passWithAttachment(id<MTLCommandBuffer> commandBuffer, MTLRenderPassDescriptor *descriptor);
// TwoSamples.m
MTLRenderPipelineDescriptor *pipelineWithFourSamples(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor);
MTLRenderPassDescriptor *passWithFourSamples(id<MTLDevice> device, MTLRenderPassDescriptor *descriptor);
MTLTextureDescriptor *textureWithFourSamples(id<MTLDevice> device, MTLTextureDescriptor *descriptor);
// MemorylessTextures.m
MTLTextureDescriptor *textureWithMemory(id<MTLDevice> device, MTLTextureDescriptor *descriptor);
// StencilClearValue.m
MTLRenderPassDescriptor *passWithStencilClearIn8Bits(MTLRenderPassDescriptor *descriptor);
// IntelPipelines.m
MTLRenderPipelineDescriptor *pipelineWithFragmentFunction(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor);
MTLRenderPipelineDescriptor *pipelineWithoutUnusedSecondSource(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor);
MTLRenderPipelineDescriptor *pipelineWithSampleMask(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor);
MTLRenderPipelineDescriptor *pipelineWritingCoverage(id<MTLDevice> device, MTLRenderPipelineDescriptor *descriptor);
