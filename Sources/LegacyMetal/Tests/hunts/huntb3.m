// hunt-b: A pointer + negative index (guardFragmentLoads), C loop left only by discard, E compile time, B load behind a discard's bounds check (demoteDiscards)
#import "repro.h"
#include <mach/mach_time.h>
enum { S = 64 };
static id<MTLDevice> dev; static id<MTLCommandQueue> q; static id<MTLTexture> target;
static double now(void) { static mach_timebase_info_data_t t; if (!t.denom) mach_timebase_info(&t); return mach_absolute_time() * 1e-9 * t.numer / t.denom; }
static id<MTLRenderPipelineState> makePipe(NSString *src) {
    NSError *e = nil; id<MTLLibrary> l = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&e]; if (!l) { printf("   compile: %s\n", e.localizedDescription.UTF8String); return nil; }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [l newFunctionWithName:@"v"]; pd.fragmentFunction = [l newFunctionWithName:@"f"]; pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:pd error:&e]; if (!p) printf("   pipeline: %s\n", e.localizedDescription.UTF8String); return p; }
static NSString *const head = @"#include <metal_stdlib>\nusing namespace metal;\nvertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n";
static bool draw(id<MTLRenderPipelineState> p, NSArray<id<MTLBuffer>> *bufs, float *back) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor]; rp.colorAttachments[0].texture = target; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].clearColor = MTLClearColorMake(-9, -9, -9, -9); rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> c = [q commandBuffer]; id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rp]; [r setRenderPipelineState:p]; for (NSUInteger i = 0; i < bufs.count; i++) [r setFragmentBuffer:bufs[i] offset:0 atIndex:i];
    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [r endEncoding]; id<MTLBuffer> b = [dev newBufferWithLength:S * S * 16 options:0]; id<MTLBlitCommandEncoder> bl = [c blitCommandEncoder];
    [bl copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(S, S, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:S * 16 destinationBytesPerImage:S * S * 16]; [bl endEncoding]; [c commit]; [c waitUntilCompleted]; memcpy(back, b.contents, S * S * 16); if (c.error) printf("   %s\n", c.error.localizedDescription.UTF8String); return !c.error; }
int main(int argc, char **argv) { @autoreleasepool {
    dev = reproDevice(argc, argv, "NVIDIA"); q = [dev newCommandQueue]; static float back[S * S * 4]; const char *only = getenv("ONLY"); only = "M";
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:S height:S mipmapped:NO]; td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate; target = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> a = [dev newBufferWithLength:1048576 options:0], k = [dev newBufferWithLength:64 options:0]; for (int i = 0; i < 262144; i++) ((int *)a.contents)[i] = 1000 + i;
    uint32_t *u = k.contents; u[0] = 0x30000000; u[1] = 8; u[2] = getenv("N") ? atoi(getenv("N")) : 100000; u[3] = 512;
    // name, letter, body (sets g and w; pixels with odd x + y must stay clear when "odd" is in the body)
    const char *cs[][3] = {
        {"M", "select of two addresses", "const constant int *q = (int(p.x) & 1) ? a + 3 : a + 5; float g = q[int(p.y)]; float w = 1000 + ((int(p.x) & 1) ? 3 : 5) + int(p.y);"},
        {"M", "pointer walked in a loop, compared", "float g = 0; for (const constant int *q = a; q != a + k[1]; q++) g += *q - 1000; float w = 28;"},
        {"M", "read up to 1 MB in", "int i = int(p.x) + int(p.y) * 4000; float g = a[i]; float w = 1000 + i;"},
        {"M", "q = a + 512; q[x - 8] on a constant buffer", "const constant int *q = a + 512; float g = q[int(p.x) - 8]; float w = 1504 + int(p.x);"},
        {"M", "address kept in a struct", "struct H { const constant int *q; int n; }; H h = {a + int(p.x), int(p.y)}; H h2[2] = {h, h}; float g = h2[int(p.x) & 1].q[h2[int(p.y) & 1].n]; float w = 1000 + int(p.x) + int(p.y);"},
        {"M", "small, constant places only", "float g = a[5] + a[7]; float w = 2012;"}};
    for (int c = 0; c < 6; c++) { if (!strstr(only, cs[c][0])) continue; double t0 = now(); id<MTLRenderPipelineState> p = makePipe([NSString stringWithFormat:@"%@fragment float4 f(float4 p [[position]], constant int *a [[buffer(0)]], constant uint *k [[buffer(1)]]) { %s return float4(g, w, 0, 1); }", head, cs[c][2]]); if (!p) continue;
        double t1 = now(); bool ok = draw(p, @[a, k], back); double t2 = now(); bool disc = strstr(cs[c][2], "odd") != NULL; int wrong = 0, at = -1, kept = 0;
        for (int i = 0; i < S * S; i++) { bool gone = disc && (((i % S) + (i / S)) & 1); if (gone) kept += back[i * 4] != -9; else if (back[i * 4] != back[i * 4 + 1] && !wrong++) at = i; }
        printf("%s %-44s %s %d pixels wrong, %d discarded ones drawn", cs[c][0], cs[c][1], ok ? "" : "FAILED", wrong, kept); if (wrong) printf(", first x %d y %d: got %g want %g", at % S, at / S, back[at * 4], back[at * 4 + 1]); printf("  [compile %.2f s, draw %.3f s]\n", t1 - t0, t2 - t1); fflush(stdout); }
    // E: compile time with many discards and stores
    if (strstr(only, "E")) for (int n = getenv("M") ? atoi(getenv("M")) : 50; n <= (getenv("M") ? atoi(getenv("M")) : 400); n *= 2) { NSMutableString *s = [NSMutableString stringWithFormat:@"%@fragment float4 f(float4 p [[position]], device int *o [[buffer(0)]], device const uint *k [[buffer(1)]]) { uint i = uint(p.x) & 7; float g = 0;", head];
        for (int j = 0; j < n; j++) [s appendFormat:@" if (k[%d] == 77) discard_fragment(); o[i + %d] = %d;", j & 7, j, j]; [s appendString:@" return float4(dfdx(p.x), g, 0, 1); }"]; id<MTLBuffer> o = [dev newBufferWithLength:8192 options:0];
        double t0 = now(); id<MTLRenderPipelineState> p = makePipe(s); double t1 = now(); bool ok = p && draw(p, @[o, k], back); int bad = 0; for (int j = 0; j < n; j++) bad += ((int *)o.contents)[j + 7] != j && j + 7 < n; printf("E %d discards and stores: compile %.2f s, %s, %d wrong stores, dfdx %g\n", n, t1 - t0, ok ? "drawn" : "FAILED", bad, back[0]); fflush(stdout); }
    } }
