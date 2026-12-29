// callcost [GPU]: what common Metal calls cost the CPU, in microseconds each (the best of 5 rounds), to compare driver files:
// tools/load-build.sh <build> callcost, or DYLD_LIBRARY_PATH=<folder> callcost.
#import <Metal/Metal.h>
#include <time.h>
static double now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e3; }
static void cost(const char *what, int times, void (^prepare)(void), void (^call)(int), void (^finish)(void)) {
    double best = 1e18;
    for (int round = 0; round < 5; round++) @autoreleasepool {
        if (prepare) prepare();
        double start = now();
        for (int i = 0; i < times; i++) call(i);
        best = MIN(best, (now() - start) / times);
        if (finish) finish();
    }
    printf("%-34s %8.3f\n", what, best);
}
int main(int count, char **arguments) { @autoreleasepool {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        if (count > 1 && ![d.name containsString:@(arguments[1])]) continue;
        printf("== %s\n", d.name.UTF8String);
        id<MTLLibrary> l = [d newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal; struct V { float4 at [[position]]; float2 uv; }; vertex V v(uint i [[vertex_id]], constant float4 *a [[buffer(0)]]) { V o; o.at = a[i & 3]; o.uv = o.at.xy; return o; } fragment float4 f(V i [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 &c [[buffer(0)]]) { return t.sample(s, i.uv) * c; } kernel void k(device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i; }" options:nil error:nil];
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new]; p.vertexFunction = [l newFunctionWithName:@"v"]; p.fragmentFunction = [l newFunctionWithName:@"f"]; p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm; p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        id<MTLRenderPipelineState> state = [d newRenderPipelineStateWithDescriptor:p error:nil]; id<MTLComputePipelineState> kernel = [d newComputePipelineStateWithFunction:[l newFunctionWithName:@"k"] error:nil];
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:256 height:256 mipmapped:NO]; t.usage = 5; t.storageMode = MTLStorageModePrivate; id<MTLTexture> a = [d newTextureWithDescriptor:t], b = [d newTextureWithDescriptor:t];
        t.pixelFormat = MTLPixelFormatDepth32Float; id<MTLTexture> depth = [d newTextureWithDescriptor:t]; t.pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLBuffer> buffer = [d newBufferWithLength:1 << 20 options:0]; id<MTLCommandQueue> q = [d newCommandQueue]; MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new]; id<MTLSamplerState> sampler = [d newSamplerStateWithDescriptor:sd];
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new]; dd.depthCompareFunction = MTLCompareFunctionLess; dd.depthWriteEnabled = YES; id<MTLDepthStencilState> ds = [d newDepthStencilStateWithDescriptor:dd];
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor]; pass.colorAttachments[0].texture = a; pass.colorAttachments[0].loadAction = MTLLoadActionClear; pass.depthAttachment.texture = depth; pass.depthAttachment.loadAction = MTLLoadActionClear;
        __block id<MTLCommandBuffer> c; __block id<MTLRenderCommandEncoder> e; __block id<MTLBlitCommandEncoder> w; __block id<MTLComputeCommandEncoder> m;
        void (^begin)(void) = ^{ c = [q commandBuffer]; }, (^end)(void) = ^{ [c commit]; [c waitUntilCompleted]; if (c.error) printf("error: %s\n", c.error.localizedDescription.UTF8String); };
        void (^beginPass)(void) = ^{ begin(); e = [c renderCommandEncoderWithDescriptor:pass]; [e setRenderPipelineState:state]; [e setDepthStencilState:ds]; [e setVertexBuffer:buffer offset:0 atIndex:0]; [e setFragmentBuffer:buffer offset:0 atIndex:0]; [e setFragmentTexture:b atIndex:0]; [e setFragmentSamplerState:sampler atIndex:0]; }, (^endPass)(void) = ^{ [e endEncoding]; end(); };
        void (^draw)(void) = ^{ [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; };
        cost("empty command buffer, committed", 500, nil, ^(int i) { @autoreleasepool { begin(); [c commit]; } }, ^{ [c waitUntilCompleted]; });
        cost("render pass", 500, begin, ^(int i) { @autoreleasepool { id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:pass]; [r endEncoding]; } }, end);
        cost("draw", 5000, beginPass, ^(int i) { draw(); }, endPass);
        cost("draw + setFragmentBufferOffset", 5000, beginPass, ^(int i) { [e setFragmentBufferOffset:(i & 255) * 256 atIndex:0]; draw(); }, endPass);
        cost("draw + setVertexBuffer", 5000, beginPass, ^(int i) { [e setVertexBuffer:buffer offset:(i & 255) * 256 atIndex:0]; draw(); }, endPass);
        cost("draw + setFragmentBytes", 5000, beginPass, ^(int i) { float x[4] = {i}; [e setFragmentBytes:x length:16 atIndex:0]; draw(); }, endPass);
        cost("draw + setFragmentTexture", 5000, beginPass, ^(int i) { [e setFragmentTexture:i & 1 ? b : nil atIndex:0]; [e setFragmentTexture:b atIndex:0]; draw(); }, endPass);
        cost("draw + sampler with LOD clamps", 5000, beginPass, ^(int i) { [e setFragmentSamplerState:sampler lodMinClamp:i & 7 lodMaxClamp:1000 atIndex:0]; draw(); }, endPass);
        cost("draw + pipeline, depth, scissor", 5000, beginPass, ^(int i) { [e setRenderPipelineState:state]; [e setDepthStencilState:ds]; [e setScissorRect:(MTLScissorRect){0, 0, 64 + (i & 63), 64}]; draw(); }, endPass);
        cost("indexed draw", 5000, beginPass, ^(int i) { [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16 indexBuffer:buffer indexBufferOffset:4096]; }, endPass);
        cost("dispatch", 5000, ^{ begin(); m = [c computeCommandEncoder]; [m setComputePipelineState:kernel]; [m setBuffer:buffer offset:0 atIndex:0]; }, ^(int i) { [m setBufferOffset:(i & 15) * 256 atIndex:0]; [m dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)]; }, ^{ [m endEncoding]; end(); });
        void (^beginCopies)(void) = ^{ begin(); w = [c blitCommandEncoder]; }, (^endCopies)(void) = ^{ [w endEncoding]; end(); };
        cost("copy buffer to buffer", 1000, beginCopies, ^(int i) { [w copyFromBuffer:buffer sourceOffset:0 toBuffer:buffer destinationOffset:524288 size:256]; }, endCopies);
        cost("copy buffer to texture", 1000, beginCopies, ^(int i) { [w copyFromBuffer:buffer sourceOffset:0 sourceBytesPerRow:1024 sourceBytesPerImage:0 sourceSize:MTLSizeMake(64, 64, 1) toTexture:b destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)]; }, endCopies);
        cost("copy texture to texture", 1000, beginCopies, ^(int i) { [w copyFromTexture:a sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(64, 64, 1) toTexture:b destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)]; }, endCopies);
        cost("new texture", 1000, nil, ^(int i) { @autoreleasepool { (void)[d newTextureWithDescriptor:t]; } }, nil);
        cost("new texture view", 1000, nil, ^(int i) { @autoreleasepool { (void)[a newTextureViewWithPixelFormat:MTLPixelFormatBGRA8Unorm]; } }, nil);
        cost("new buffer, 4 KB", 1000, nil, ^(int i) { @autoreleasepool { (void)[d newBufferWithLength:4096 options:0]; } }, nil);
        cost("new sampler", 1000, nil, ^(int i) { @autoreleasepool { sd.lodMaxClamp = i & 7; (void)[d newSamplerStateWithDescriptor:sd]; } }, nil);
        cost("new depth state", 1000, nil, ^(int i) { @autoreleasepool { dd.depthCompareFunction = i & 7; (void)[d newDepthStencilStateWithDescriptor:dd]; } }, nil);
        cost("same render pipeline again", 200, nil, ^(int i) { @autoreleasepool { (void)[d newRenderPipelineStateWithDescriptor:p error:nil]; } }, nil);
    }
} }
