// hunt-k: visibility results, one draw per slot (where plain rc.6 is right), in orders and sizes the hook may not expect
#import "repro.h"
#import <mach/mach.h>
#import <pthread.h>
enum { S = 64 };
static id<MTLDevice> dev; static id<MTLCommandQueue> q; static id<MTLTexture> target; static id<MTLRenderPipelineState> pso;
static double now(void) { return CFAbsoluteTimeGetCurrent(); }
static double footMB(void) { task_vm_info_data_t i; mach_msg_type_number_t n = TASK_VM_INFO_COUNT; task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&i, &n); return i.phys_footprint / 1048576.0; }
static MTLRenderPassDescriptor *rpd(id<MTLBuffer> vis) { MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor]; rp.colorAttachments[0].texture = target; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore; rp.visibilityResultBuffer = vis; return rp; }
static void one(id<MTLRenderCommandEncoder> r, int slot, int w) { [r setVisibilityResultMode:MTLVisibilityResultModeCounting offset:slot * 8]; [r setScissorRect:(MTLScissorRect){0, 0, w, 1}]; [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; }
static void *thread(void *arg) { @autoreleasepool { long id_ = (long)arg; int bad = 0; id<MTLCommandQueue> q2 = [dev newCommandQueue];
    for (int it = 0; it < 40; it++) { id<MTLBuffer> vis = [dev newBufferWithLength:512 options:0]; memset(vis.contents, 0xee, 512); id<MTLCommandBuffer> c = [q2 commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rpd(vis)]; [r setRenderPipelineState:pso];
        for (int s = 0; s < 64; s++) one(r, s, 1 + (s + (int)id_) % 60); [r endEncoding]; [c commit]; [c waitUntilCompleted]; uint64_t *u = vis.contents; for (int s = 0; s < 64; s++) bad += u[s] != (uint64_t)(1 + (s + id_) % 60); }
    return (void *)(long)bad; } }
int main(int argc, char **argv) { @autoreleasepool {
    dev = reproDevice(argc, argv, "NVIDIA"); q = [dev newCommandQueue]; NSError *e = nil;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:S height:S mipmapped:NO]; td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate; target = [dev newTextureWithDescriptor:td];
    id<MTLLibrary> l = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nvertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\nfragment float4 f() { return 1; }" options:nil error:&e];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [l newFunctionWithName:@"v"]; pd.fragmentFunction = [l newFunctionWithName:@"f"]; pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm; pso = [dev newRenderPipelineStateWithDescriptor:pd error:&e]; if (!pso) { puts("no pipeline"); return 1; }
    { id<MTLBuffer> vis = [dev newBufferWithLength:64 options:0]; id<MTLCommandBuffer> c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rpd(vis)]; [r setRenderPipelineState:pso]; one(r, 0, 3); [r endEncoding]; [c commit]; [c waitUntilCompleted]; }  // warm up
    // A: 300 passes in one command buffer, one draw each, slot = pass; a blit copies the results right after each pass
    { id<MTLBuffer> vis = [dev newBufferWithLength:300 * 8 options:0], copy = [dev newBufferWithLength:300 * 8 options:0]; memset(vis.contents, 0xee, 2400); double t = now(); id<MTLCommandBuffer> c = [q commandBuffer];
      for (int p = 0; p < 300; p++) { id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rpd(vis)]; [r setRenderPipelineState:pso]; one(r, p, 1 + p % 60); [r endEncoding];
          id<MTLBlitCommandEncoder> b = [c blitCommandEncoder]; [b copyFromBuffer:vis sourceOffset:p * 8 toBuffer:copy destinationOffset:p * 8 size:8]; [b endEncoding]; }
      double te = now(); [c commit]; [c waitUntilCompleted]; double td2 = now(); int bad = 0, badc = 0; uint64_t *u = vis.contents, *k = copy.contents; for (int p = 0; p < 300; p++) bad += u[p] != (uint64_t)(1 + p % 60), badc += k[p] != (uint64_t)(1 + p % 60);
      printf("A 300 passes, one command buffer: %d wrong, %d wrong in the blit copy; encode %.1f ms, run %.1f ms%s\n", bad, badc, (te - t) * 1e3, (td2 - te) * 1e3, c.error ? " ERROR" : ""); }
    // B: 300 command buffers, one pass each
    { id<MTLBuffer> vis = [dev newBufferWithLength:300 * 8 options:0]; memset(vis.contents, 0xee, 2400); double t = now(); id<MTLCommandBuffer> c = nil;
      for (int p = 0; p < 300; p++) @autoreleasepool { c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rpd(vis)]; [r setRenderPipelineState:pso]; one(r, p, 1 + p % 60); [r endEncoding]; [c commit]; }
      [c waitUntilCompleted]; double t2 = now(); int bad = 0; uint64_t *u = vis.contents; for (int p = 0; p < 300; p++) bad += u[p] != (uint64_t)(1 + p % 60); printf("B 300 command buffers of one pass: %d wrong; %.1f ms\n", bad, (t2 - t) * 1e3); }
    // C: one pass, 20000 draws, each its own slot
    { enum { N = 20000 }; id<MTLBuffer> vis = [dev newBufferWithLength:N * 8 options:0]; memset(vis.contents, 0xee, N * 8); double t = now(); id<MTLCommandBuffer> c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rpd(vis)]; [r setRenderPipelineState:pso];
      for (int s = 0; s < N; s++) one(r, s, 1 + s % 60); [r endEncoding]; double te = now(); [c commit]; [c waitUntilCompleted]; double t2 = now(); int bad = 0, first = -1; uint64_t *u = vis.contents; for (int s = 0; s < N; s++) if (u[s] != (uint64_t)(1 + s % 60) && !bad++) first = s;
      printf("C 20000 draws with a slot each: %d wrong (first %d: %llu); encode %.1f ms, run %.1f ms%s\n", bad, first, first >= 0 ? u[first] : 0, (te - t) * 1e3, (t2 - te) * 1e3, c.error ? " ERROR" : ""); }
    // D: every draw call kind, mode switched off and on between, slots in falling order, last slot of the buffer
    { id<MTLBuffer> vis = [dev newBufferWithLength:80 options:0], ib = [dev newBufferWithLength:64 options:0], ind = [dev newBufferWithLength:64 options:0]; memset(vis.contents, 0xee, 80); uint16_t *x = ib.contents; x[0] = 0, x[1] = 1, x[2] = 2; uint32_t *a = ind.contents; a[0] = 3, a[1] = 1, a[2] = 0, a[3] = 0; a[8] = 3, a[9] = 1, a[10] = 0, a[11] = 0, a[12] = 0;
      id<MTLCommandBuffer> c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rpd(vis)]; [r setRenderPipelineState:pso];
      #define SL(s, w) [r setVisibilityResultMode:MTLVisibilityResultModeCounting offset:(s) * 8]; [r setScissorRect:(MTLScissorRect){0, 0, w, 1}];
      #define OFF [r setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0]; [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      SL(9, 10) [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; OFF SL(8, 9) [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:1]; OFF
      SL(7, 8) [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:1 baseInstance:0]; SL(6, 7) [r drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:ind indirectBufferOffset:0]; OFF
      SL(5, 6) [r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16 indexBuffer:ib indexBufferOffset:0]; SL(4, 5) [r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16 indexBuffer:ib indexBufferOffset:0 instanceCount:1];
      SL(3, 4) [r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16 indexBuffer:ib indexBufferOffset:0 instanceCount:1 baseVertex:0 baseInstance:0]; OFF SL(2, 3) [r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt16 indexBuffer:ib indexBufferOffset:0 indirectBuffer:ind indirectBufferOffset:32];
      SL(1, 2) [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:2]; SL(0, 1) [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; OFF [r endEncoding]; [c commit]; [c waitUntilCompleted];
      uint64_t *u = vis.contents; printf("D draw kinds, want 1 4 3 4 5 6 7 8 9 10:"); for (int s = 0; s < 10; s++) printf(" %llu", u[s]); puts(""); }
    // E: 4 threads, 40 passes of 64 slots each
    { pthread_t th[4]; double t = now(); for (long i = 0; i < 4; i++) pthread_create(&th[i], NULL, thread, (void *)i); long bad = 0; for (int i = 0; i < 4; i++) { void *r; pthread_join(th[i], &r); bad += (long)r; } printf("E 4 threads x 40 passes x 64 slots: %ld wrong; %.1f ms\n", bad, (now() - t) * 1e3); }
    // F: passes whose command buffer is never committed; and ones committed, over many frames: memory
    { id<MTLBuffer> vis = [dev newBufferWithLength:64 options:0]; double m0 = footMB(), t = now();
      for (int p = 0; p < 1500; p++) @autoreleasepool { id<MTLCommandBuffer> c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rpd(vis)]; [r setRenderPipelineState:pso]; one(r, 0, 3); [r endEncoding]; }
      double m1 = footMB(), t1 = now(); id<MTLCommandBuffer> c = nil;
      for (int p = 0; p < 1500; p++) @autoreleasepool { c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rpd(vis)]; [r setRenderPipelineState:pso]; one(r, 0, 3); [r endEncoding]; [c commit]; if (p % 50 == 49) [c waitUntilCompleted]; }
      [c waitUntilCompleted]; printf("F 1500 uncommitted: +%.1f MB, %.1f ms; 1500 committed: +%.1f MB, %.1f ms; slot %llu (want 3)\n", m1 - m0, (t1 - t) * 1e3, footMB() - m1, (now() - t1) * 1e3, *(uint64_t *)vis.contents); }
    // G: a pass with the buffer set and no mode ever set (what engines do on every pass), 1500 of them
    { id<MTLBuffer> vis = [dev newBufferWithLength:64 options:0]; double t = now(); id<MTLCommandBuffer> c = nil;
      for (int p = 0; p < 1500; p++) @autoreleasepool { c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rpd(vis)]; [r setRenderPipelineState:pso]; [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [r endEncoding]; [c commit]; if (p % 50 == 49) [c waitUntilCompleted]; }
      [c waitUntilCompleted]; double t1 = now(); for (int p = 0; p < 1500; p++) @autoreleasepool { c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rpd(nil)]; [r setRenderPipelineState:pso]; [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [r endEncoding]; [c commit]; if (p % 50 == 49) [c waitUntilCompleted]; }
      [c waitUntilCompleted]; printf("G 1500 passes with the buffer set, no mode: %.1f ms; the same without the buffer: %.1f ms\n", (t1 - t) * 1e3, (now() - t1) * 1e3); }
    } return 0; }
