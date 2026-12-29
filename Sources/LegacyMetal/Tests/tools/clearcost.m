// clearcost [GPU]: GPU time of render passes on a new driver file: only a clear, a clear and one full-screen triangle, and the same with 4 samples.
#import <Metal/Metal.h>
int main(int count, char **arguments) { @autoreleasepool { for (id<MTLDevice> d in MTLCopyAllDevices()) {
    if (count > 1 && ![d.name containsString:@(arguments[1])]) continue;
    id<MTLLibrary> l = [d newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal; vertex float4 v(uint i [[vertex_id]], constant float &s [[buffer(0)]]) { return float4((float2(i == 1, i == 2) * 4 - 1) * s, 0, 1); } fragment float4 f() { return .5; }" options:nil error:nil];
    id<MTLCommandQueue> q = [d newCommandQueue];
    for (int samples = 1; samples <= 4; samples += 3) for (int size = 512; size <= 2048; size *= 4) for (int kind = 0; kind < 3; kind++) {
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:size height:size mipmapped:NO]; t.usage = 5; t.storageMode = MTLStorageModePrivate;
        id<MTLTexture> resolved = [d newTextureWithDescriptor:t], target = resolved; if (samples > 1) { t.textureType = MTLTextureType2DMultisample; t.sampleCount = samples; target = [d newTextureWithDescriptor:t]; }
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new]; p.vertexFunction = [l newFunctionWithName:@"v"]; p.fragmentFunction = [l newFunctionWithName:@"f"]; p.colorAttachments[0].pixelFormat = t.pixelFormat; p.rasterSampleCount = samples; p.colorAttachments[0].blendingEnabled = YES; p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        id<MTLRenderPipelineState> state = [d newRenderPipelineStateWithDescriptor:p error:nil]; double best = 1e9;
        for (int round = 0; round < 8; round++) @autoreleasepool { id<MTLCommandBuffer> c = [q commandBuffer]; for (int i = 0; i < 40; i++) { MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor]; pass.colorAttachments[0].texture = target; pass.colorAttachments[0].loadAction = MTLLoadActionClear; pass.colorAttachments[0].storeAction = samples > 1 ? MTLStoreActionMultisampleResolve : MTLStoreActionStore; if (samples > 1) pass.colorAttachments[0].resolveTexture = resolved;
            id<MTLRenderCommandEncoder> e = [c renderCommandEncoderWithDescriptor:pass]; if (kind) { float scale = kind == 1 ? .1 : 1; [e setRenderPipelineState:state]; [e setVertexBytes:&scale length:4 atIndex:0]; [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; } [e endEncoding]; } [c commit]; [c waitUntilCompleted]; best = MIN(best, (c.GPUEndTime - c.GPUStartTime) * 1e6 / 40); }
        printf("%-10.10s %d samples %4d %-22s %7.1f us\n", d.name.UTF8String, samples, size, kind == 0 ? "clear" : kind == 1 ? "clear + small triangle" : "clear + whole target", best);
    } } } }
