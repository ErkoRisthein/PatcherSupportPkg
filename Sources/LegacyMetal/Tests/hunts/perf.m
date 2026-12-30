// hunt-k: CPU time per draw (encode only), before and after a pipeline with a read_write uint texture exists (ktaTracking)
#import "repro.h"
int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA"); id<MTLCommandQueue> q = [dev newCommandQueue]; NSError *e = nil;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO]; td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; id<MTLTexture> target = [dev newTextureWithDescriptor:td], tex = [dev newTextureWithDescriptor:td];
    NSString *head = @"#include <metal_stdlib>\nusing namespace metal;\nvertex float4 v(uint i [[vertex_id]], constant float4 &k [[buffer(1)]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1) + k * 0; }\n";
    id<MTLRenderPipelineState> ps[2]; NSString *fs[2] = {@"fragment float4 f(constant float4 &k [[buffer(0)]], texture2d<float> t [[texture(0)]]) { return k + t.read(uint2(0, 0)); }", @"fragment float4 f(texture2d<uint, access::read_write> img [[texture(0)]]) { return float(img.read(uint2(0, 0)).x); }"};
    id<MTLBuffer> buf = [dev newBufferWithLength:65536 options:0];
    for (int round = 0; round < 3; round++) { if (round < 2) { id<MTLLibrary> l = [dev newLibraryWithSource:[head stringByAppendingString:fs[round]] options:nil error:&e]; MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [l newFunctionWithName:@"v"]; pd.fragmentFunction = [l newFunctionWithName:@"f"]; pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm; ps[round] = [dev newRenderPipelineStateWithDescriptor:pd error:&e]; if (!ps[round]) { puts("no pipeline"); return 1; } }
        if (round == 1) continue; double best = 1e9;
        for (int rep = 0; rep < 5; rep++) { MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor]; rp.colorAttachments[0].texture = target; id<MTLCommandBuffer> c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rp]; [r setRenderPipelineState:ps[0]]; [r setScissorRect:(MTLScissorRect){0, 0, 1, 1}]; [r setFragmentBuffer:buf offset:0 atIndex:0]; [r setVertexBuffer:buf offset:0 atIndex:1];
            double t = CFAbsoluteTimeGetCurrent(); for (int i = 0; i < 20000; i++) { [r setVertexBufferOffset:(i & 255) * 256 atIndex:1]; [r setFragmentBufferOffset:(i & 255) * 256 atIndex:0]; [r setFragmentTexture:tex atIndex:0]; [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; }
            double d = CFAbsoluteTimeGetCurrent() - t; if (d < best) best = d; [r endEncoding]; [c commit]; [c waitUntilCompleted]; }
        printf("%s: %.0f ns per draw (2 offsets, 1 texture, 1 draw; best of 5 x 20000)\n", round ? "after a pipeline with a read_write uint texture exists" : "before", best / 20000 * 1e9); }
    } return 0; }
