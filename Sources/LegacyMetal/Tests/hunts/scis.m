// hunt-k: viewports larger than / outside the target, with and without an app scissor; pixels counted through a visibility slot and read back
#import "repro.h"
enum { S = 64 };
int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA"); id<MTLCommandQueue> q = [dev newCommandQueue]; NSError *e = nil;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:S height:S mipmapped:NO]; td.usage = MTLTextureUsageRenderTarget; id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    id<MTLLibrary> l = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nvertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\nfragment float4 f() { return 1; }" options:nil error:&e];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [l newFunctionWithName:@"v"]; pd.fragmentFunction = [l newFunctionWithName:@"f"]; pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm; id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&e]; if (!pso) return 1;
    struct { const char *name; MTLViewport vp; int sc; MTLScissorRect r; int order; int want; } cases[] = {
        {"viewport 4096x4096 at 0,0, no scissor", {0, 0, 4096, 4096, 0, 1}, 0, {0}, 0, 4096},
        {"viewport 4096x4096 at -2000,-2000, no scissor", {-2000, -2000, 4096, 4096, 0, 1}, 0, {0}, 0, 4096},
        {"viewport 100x100 at 32,32 (half outside)", {32, 32, 100, 100, 0, 1}, 0, {0}, 0, 1024},
        {"viewport 20000x20000 at -10000,-10000", {-10000, -10000, 20000, 20000, 0, 1}, 0, {0}, 0, 4096},
        {"scissor 8,8 16x16 then viewport 4096", {0, 0, 4096, 4096, 0, 1}, 1, {8, 8, 16, 16}, 0, 256},
        {"viewport 4096 then scissor 8,8 16x16", {0, 0, 4096, 4096, 0, 1}, 1, {8, 8, 16, 16}, 1, 256},
        {"viewport 16x16 at 0,0 then scissor 32,32 32x32 (disjoint)", {0, 0, 16, 16, 0, 1}, 1, {32, 32, 32, 32}, 1, 0},
        {"viewport 10.5x10.5 at 0.25,0.25", {0.25, 0.25, 10.5, 10.5, 0, 1}, 0, {0}, 0, -1},
        {"viewport 64x64 at 63.6,0 (sliver)", {63.6, 0, 64, 64, 0, 1}, 0, {0}, 0, -1},
        {"viewport full, scissor full", {0, 0, 64, 64, 0, 1}, 1, {0, 0, 64, 64}, 1, 4096},
    };
    for (unsigned k = 0; k < sizeof cases / sizeof *cases; k++) { id<MTLBuffer> vis = [dev newBufferWithLength:8 options:0]; MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor]; rp.colorAttachments[0].texture = target; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore; rp.visibilityResultBuffer = vis;
        id<MTLCommandBuffer> c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rp]; [r setRenderPipelineState:pso]; [r setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0];
        if (cases[k].sc && !cases[k].order) [r setScissorRect:cases[k].r]; [r setViewport:cases[k].vp]; if (cases[k].sc && cases[k].order) [r setScissorRect:cases[k].r];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [r endEncoding]; id<MTLBlitCommandEncoder> b = [c blitCommandEncoder]; [b synchronizeResource:target]; [b endEncoding]; [c commit]; [c waitUntilCompleted];
        static uint8_t px[S * S * 4]; [target getBytes:px bytesPerRow:S * 4 fromRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0]; int lit = 0, x0 = 99, x1 = -1, y0 = 99, y1 = -1; for (int i = 0; i < S * S; i++) if (px[i * 4]) { lit++; int x = i % S, y = i / S; if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y; }
        printf("%-58s counted %llu, lit %d (x %d..%d, y %d..%d), want %d%s\n", cases[k].name, *(uint64_t *)vis.contents, lit, x0, x1, y0, y1, cases[k].want, c.error ? " ERROR" : ""); fflush(stdout); }
    } return 0; }
