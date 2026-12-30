// hunt-b 2: writes in loops after a discard, loops that end on an atomic's result, a writing function that returns, two fragment functions in one library
#import "repro.h"
#include <mach/mach_time.h>
enum { S = 64 };
static id<MTLDevice> dev; static id<MTLCommandQueue> q; static id<MTLTexture> target;
static double now(void) { static mach_timebase_info_data_t t; if (!t.denom) mach_timebase_info(&t); return mach_absolute_time() * 1e-9 * t.numer / t.denom; }
static id<MTLRenderPipelineState> makePipe(id<MTLLibrary> l, NSString *name) { NSError *e = nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [l newFunctionWithName:@"v"]; pd.fragmentFunction = [l newFunctionWithName:name]; pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:pd error:&e]; if (!p) printf("   pipeline: %s\n", e.localizedDescription.UTF8String); return p; }
static NSString *const head = @"#include <metal_stdlib>\nusing namespace metal;\nvertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n";
static bool draw(id<MTLRenderPipelineState> p, NSArray<id<MTLBuffer>> *bufs, float *back) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor]; rp.colorAttachments[0].texture = target; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].clearColor = MTLClearColorMake(-9, -9, -9, -9); rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rp]; [r setRenderPipelineState:p]; for (NSUInteger i = 0; i < bufs.count; i++) [r setFragmentBuffer:bufs[i] offset:0 atIndex:i];
    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [r endEncoding]; id<MTLBuffer> b = [dev newBufferWithLength:S * S * 16 options:0]; id<MTLBlitCommandEncoder> bl = [c blitCommandEncoder];
    [bl copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(S, S, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:S * 16 destinationBytesPerImage:S * S * 16]; [bl endEncoding]; [c commit]; [c waitUntilCompleted]; memcpy(back, b.contents, S * S * 16); if (c.error) printf("   %s\n", c.error.localizedDescription.UTF8String); return !c.error; }
int main(int argc, char **argv) { @autoreleasepool {
    dev = reproDevice(argc, argv, "NVIDIA"); q = [dev newCommandQueue]; static float back[S * S * 4];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:S height:S mipmapped:NO]; td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate; target = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> k = [dev newBufferWithLength:64 options:0]; uint32_t *u = k.contents; u[1] = 4; u[2] = getenv("N") ? atoi(getenv("N")) : 20000;
    // name, fragment function to use, expected first word in written pixels, helpers, body of f
    const char *cs[][5] = {
        {"stores in a loop", "f", "1", "", "if (odd) discard_fragment(); for (uint j = 0; j < k[1]; j++) o[i * 4 + (j & 3)] = 1;"},
        {"loop until compare-exchange succeeds", "f", "1", "", "if (odd) discard_fragment(); uint n = 0; for (; n < k[2]; n++) { uint e = 0; if (atomic_compare_exchange_weak_explicit((device atomic_uint *)&o[i * 4], &e, 1u, memory_order_relaxed, memory_order_relaxed)) break; }"},
        {"loop while fetch_add gives < 3", "f", "4", "", "if (odd) discard_fragment(); uint n = 0; while (atomic_fetch_add_explicit((device atomic_uint *)&o[i * 4], 1u, memory_order_relaxed) < 3 && n++ < k[2]);"},
        {"function that writes and returns", "f", "1", "__attribute__((noinline)) int put2(device uint *o, uint i) { o[i * 4] = 1; return 3; }\n", "if (odd) discard_fragment(); int z = put2(o, i); o[i * 4 + 1] = z;"},
        {"two functions, shared helper: f", "f", "1", "__attribute__((noinline)) void put(device uint *o, uint i) { o[i * 4] = 1; }\nfragment float4 g(float4 p [[position]], device uint *o [[buffer(0)]]) { put(o, uint(p.x) + uint(p.y) * 64); return float4(2, 1, 1, 1); }\n", "if (odd) discard_fragment(); put(o, i);"},
        {"two functions, shared helper: g (no discard)", "g", "1", "__attribute__((noinline)) void put(device uint *o, uint i) { o[i * 4] = 1; }\nfragment float4 g(float4 p [[position]], device uint *o [[buffer(0)]]) { put(o, uint(p.x) + uint(p.y) * 64); return float4(2, 1, 1, 1); }\n", "if (odd) discard_fragment(); put(o, i);"}};
    for (int c = 0; c < 6; c++) { NSError *e = nil; double t0 = now();
        id<MTLLibrary> l = [dev newLibraryWithSource:[NSString stringWithFormat:@"%@%@%sfragment float4 f(float4 p [[position]], device uint *o [[buffer(0)]], device const uint *k [[buffer(1)]]) { uint i = uint(p.x) + uint(p.y) * 64; bool odd = (uint(p.x) + uint(p.y)) & 1; %s return float4(dfdx(p.x * 2), 1, 1, 1); }", reproUniqueComment(), head, cs[c][3], cs[c][4]] options:nil error:&e]; if (!l) { printf("%s: %s\n", cs[c][0], e.localizedDescription.UTF8String); continue; }
        id<MTLRenderPipelineState> p = makePipe(l, @(cs[c][1])); if (!p) continue; id<MTLBuffer> o = [dev newBufferWithLength:S * S * 16 options:0]; double t1 = now(); bool ok = draw(p, @[o, k], back); double t2 = now();
        bool isG = cs[c][1][0] == 'g'; uint32_t want = atoi(cs[c][2]), *w = o.contents; int extra = 0, missing = 0, deriv = 0, drawn = 0;
        for (int i = 0; i < S * S; i++) { bool gone = !isG && (((i % S) + (i / S)) & 1); bool wrote = w[i * 4] || w[i * 4 + 1] || w[i * 4 + 2] || w[i * 4 + 3]; extra += gone && wrote; missing += !gone && w[i * 4] != want; deriv += !gone && back[i * 4] != 2; drawn += gone && back[i * 4] != -9; }
        printf("%-46s %s %d discarded pixels wrote, %d drawn, %d others have the wrong word, %d wrong derivatives  [compile %.2f s, draw %.3f s]\n", cs[c][0], ok ? "" : "FAILED", extra, drawn, missing, deriv, t1 - t0, t2 - t1); fflush(stdout); }
    } }
