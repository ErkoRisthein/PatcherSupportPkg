// stages.h: runs the same shader code in a kernel, a vertex and a fragment function. The code is `static void work(uint i, IN in, device ulong *out)`,
// called for i = 0 to kItems - 1, where IN is the type of the input buffer.
#pragma once
#import "repro.h"

enum { kItems = 256, kSide = 16 };
typedef enum { kKernel, kVertex, kFragment, kStages } Stage;
static const char *const kStageNames[] = {"kernel", "vertex function", "fragment function"};

// With a texture or an array of them (`textureType` is its type in Metal, else nil), work() takes it and two of the app's samplers too: t, app and pixels.
static NSString *inEveryStageWith(NSString *work, NSString *textureType) {
    NSString *declared = textureType ? [NSString stringWithFormat:@", %@ t [[texture(0)]], sampler app [[sampler(0)]], sampler pixels [[sampler(1)]]", textureType] : @"";
    NSString *passed = textureType ? @", t, app, pixels" : @"";
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n%@"
        "kernel void inKernel(uint i [[thread_position_in_grid]], IN in [[buffer(0)]], device ulong *out [[buffer(1)]]%@) { work(i, in, out%@); }\n"
        "vertex void inVertex(uint i [[vertex_id]], IN in [[buffer(0)]], device ulong *out [[buffer(1)]]%@) { work(i, in, out%@); }\n"
        "vertex float4 corner(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment void inFragment(float4 at [[position]], IN in [[buffer(0)]], device ulong *out [[buffer(1)]]%@) {\n"
        "    work(uint(at.y) * %d + uint(at.x), in, out%@);\n}\n", reproUniqueComment(), work, declared, passed, declared, passed, declared, kSide, passed];
}
__attribute__((unused)) static NSString *inEveryStage(NSString *work) { return inEveryStageWith(work, nil); }

static id stagePipeline(id<MTLLibrary> library, Stage stage, NSError **error) {
    if (stage == kKernel) return [library.device newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:stage == kVertex ? @"inVertex" : @"corner"];
    if (stage == kFragment) d.fragmentFunction = [library newFunctionWithName:@"inFragment"];
    d.rasterizationEnabled = stage == kFragment;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    return [library.device newRenderPipelineStateWithDescriptor:d error:error];
}
static BOOL runStageWith(id<MTLCommandQueue> queue, id pipeline, Stage stage, id<MTLBuffer> in, id<MTLBuffer> out, NSArray<id<MTLTexture>> *textures,
                         NSArray<id<MTLSamplerState>> *samplers) {
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    if (stage == kKernel) {
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        [e setBuffer:in offset:0 atIndex:0];
        [e setBuffer:out offset:0 atIndex:1];
        for (NSUInteger i = 0; i < textures.count; i++) [e setTexture:textures[i] atIndex:i];
        for (NSUInteger i = 0; i < samplers.count; i++) [e setSamplerState:samplers[i] atIndex:i];
        [e dispatchThreadgroups:MTLSizeMake(kItems / 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
        [e endEncoding];
        return reproRun(commands);
    }
    MTLTextureDescriptor *target = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:kSide height:kSide mipmapped:NO];
    target.usage = MTLTextureUsageRenderTarget;
    target.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [queue.device newTextureWithDescriptor:target];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    if (stage == kVertex) {
        [e setVertexBuffer:in offset:0 atIndex:0];
        [e setVertexBuffer:out offset:0 atIndex:1];
        for (NSUInteger i = 0; i < textures.count; i++) [e setVertexTexture:textures[i] atIndex:i];
        for (NSUInteger i = 0; i < samplers.count; i++) [e setVertexSamplerState:samplers[i] atIndex:i];
        [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kItems];
    } else {
        [e setFragmentBuffer:in offset:0 atIndex:0];
        [e setFragmentBuffer:out offset:0 atIndex:1];
        for (NSUInteger i = 0; i < textures.count; i++) [e setFragmentTexture:textures[i] atIndex:i];
        for (NSUInteger i = 0; i < samplers.count; i++) [e setFragmentSamplerState:samplers[i] atIndex:i];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [e endEncoding];
    return reproRun(commands);
}
__attribute__((unused)) static BOOL runStage(id<MTLCommandQueue> queue, id pipeline, Stage stage, id<MTLBuffer> in, id<MTLBuffer> out) {
    return runStageWith(queue, pipeline, stage, in, out, nil, nil);
}
__attribute__((unused)) static BOOL runInStage(id<MTLCommandQueue> queue, id<MTLLibrary> library, Stage stage, id<MTLBuffer> in, id<MTLBuffer> out, NSError **error) {
    id pipeline = stagePipeline(library, stage, error);
    return pipeline && runStage(queue, pipeline, stage, in, out);
}
