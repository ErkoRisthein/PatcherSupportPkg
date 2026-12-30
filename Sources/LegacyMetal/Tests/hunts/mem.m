// hunt-k: does memory keep growing with committed passes that have a visibility buffer? 4 rounds of 1500 passes, footprint after each (all waited for)
#import "repro.h"
#import <mach/mach.h>
static double footMB(void) { task_vm_info_data_t i; mach_msg_type_number_t n = TASK_VM_INFO_COUNT; task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&i, &n); return i.phys_footprint / 1048576.0; }
int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA"); id<MTLCommandQueue> q = [dev newCommandQueue]; NSError *e = nil;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO]; td.usage = MTLTextureUsageRenderTarget; id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    id<MTLLibrary> l = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nvertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\nfragment float4 f() { return 1; }" options:nil error:&e];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [l newFunctionWithName:@"v"]; pd.fragmentFunction = [l newFunctionWithName:@"f"]; pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm; id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&e]; if (!pso) return 1;
    id<MTLBuffer> vis = [dev newBufferWithLength:64 options:0];
    for (int mode = 0; mode < 2; mode++) for (int round = 0; round < 4; round++) { double m0 = footMB(), t = CFAbsoluteTimeGetCurrent(); id<MTLCommandBuffer> c = nil;
        for (int p = 0; p < 1500; p++) @autoreleasepool { MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor]; rp.colorAttachments[0].texture = target; rp.visibilityResultBuffer = vis; c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rp]; [r setRenderPipelineState:pso];
            if (mode) [r setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0]; [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [r endEncoding]; [c commit]; if (p % 4 == 3) [c waitUntilCompleted]; }
        [c waitUntilCompleted]; usleep(200000); printf("%s round %d: 1500 passes %.1f ms, footprint %.1f -> %.1f MB\n", mode ? "counting" : "buffer set, no mode", round, (CFAbsoluteTimeGetCurrent() - t) * 1e3 - 200, m0, footMB()); }
    } return 0; }
