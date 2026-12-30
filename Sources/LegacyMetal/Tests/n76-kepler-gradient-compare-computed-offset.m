// n76-kepler-gradient-compare-computed-offset: a depth comparison with gradients and a computed texel offset (sample_compare(s, uv, [slice,] ref, gradient2d(..),
// offset) with an offset that isn't a constant) had no body on Kepler, so the pipeline failed to compile. Checks 2D and
// 2D-array depth textures (Depth32Float, Depth16Unorm; one level) against values worked out on the CPU, for the eight
// compare functions, nearest and linear filters, offsets from -2 to 2 (clamped at the edges) and three slices.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
enum { W = 8, H = 4, SLICES = 3, N = 240 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Case { float u, v, ref, slice; int ox, oy, pad0, pad1; };\n"
    "kernel void flat(device Case *in [[buffer(0)]], device float *o [[buffer(1)]], uint i [[thread_position_in_grid]], depth2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
    "  Case c = in[i]; o[i] = t.sample_compare(s, float2(c.u, c.v), c.ref, gradient2d(float2(c.u * 0.01f, 0), float2(0, c.v * 0.01f)), int2(c.ox, c.oy)); }\n"
    "kernel void layered(device Case *in [[buffer(0)]], device float *o [[buffer(1)]], uint i [[thread_position_in_grid]], depth2d_array<float> t [[texture(0)]], sampler s [[sampler(0)]]) {\n"
    "  Case c = in[i]; o[i] = t.sample_compare(s, float2(c.u, c.v), uint(c.slice), c.ref, gradient2d(float2(c.u * 0.01f, 0), float2(0, c.v * 0.01f)), int2(c.ox, c.oy)); }\n";
typedef struct { float u, v, ref, slice; int ox, oy, pad0, pad1; } Case;
static unsigned texel16(int x, int y, int slice) { return 2000u * (unsigned)(1 + x + W * y) + 300u * (unsigned)slice; }  // distinct, 16-bit
static int clampi(int v, int hi) { return v < 0 ? 0 : v > hi ? hi : v; }
static float compare(int function, float ref, float d) {
    switch (function) { case 0: return 0; case 1: return ref < d; case 2: return ref == d; case 3: return ref <= d;
                        case 4: return ref > d; case 5: return ref != d; case 6: return ref >= d; default: return 1; }
}
int main(void) { @autoreleasepool {
    id<MTLDevice> dev = nil;
    for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@"GeForce"] || [x.name containsString:@"NVIDIA"]) dev = x;
    if (!dev) { printf("SKIP n76-kepler-gradient-compare-computed-offset: no NVIDIA GPU\n"); return 0; }
    NSError *error = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!lib) { printf("FAIL n76-kepler-gradient-compare-computed-offset: %s\n", error.localizedDescription.UTF8String); return 1; }
    id<MTLComputePipelineState> pipelines[2];
    for (int layered = 0; layered < 2; layered++) {
        pipelines[layered] = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:layered ? @"layered" : @"flat"] error:&error];
        if (!pipelines[layered]) { printf("FAIL n76-kepler-gradient-compare-computed-offset: the %s kernel doesn't compile on %s: %s\n", layered ? "2D-array" : "2D", dev.name.UTF8String, error.localizedDescription.UTF8String); return 1; }
    }
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> in = [dev newBufferWithLength:N * sizeof(Case) options:MTLResourceStorageModeShared], out = [dev newBufferWithLength:N * 4 options:MTLResourceStorageModeShared];
    int wrong = 0, checked = 0;
    for (int format = 0; format < 2; format++) for (int layered = 0; layered < 2; layered++) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format ? MTLPixelFormatDepth16Unorm : MTLPixelFormatDepth32Float width:W height:H mipmapped:NO];
        td.textureType = layered ? MTLTextureType2DArray : MTLTextureType2D; td.arrayLength = layered ? SLICES : 1;
        td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> texture = [dev newTextureWithDescriptor:td];
        int slices = layered ? SLICES : 1, bytes = format ? 2 : 4;
        id<MTLBuffer> data = [dev newBufferWithLength:slices * W * H * 4 options:MTLResourceStorageModeShared];
        for (int s = 0; s < slices; s++) for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            int k = (s * H + y) * W + x;
            if (format) ((uint16_t *)data.contents)[k] = (uint16_t)texel16(x, y, s); else ((float *)data.contents)[k] = texel16(x, y, s) / 65535.0f;
        }
        id<MTLCommandBuffer> cb = [queue commandBuffer]; id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        for (int s = 0; s < slices; s++)
            [be copyFromBuffer:data sourceOffset:s * W * H * bytes sourceBytesPerRow:W * bytes sourceBytesPerImage:W * H * bytes sourceSize:MTLSizeMake(W, H, 1)
                     toTexture:texture destinationSlice:s destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [be endEncoding]; [cb commit];
        for (int linear = 0; linear < 2; linear++) for (int function = 0; function < 8; function++) {
            MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
            sd.minFilter = sd.magFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest; sd.compareFunction = function;
            id<MTLSamplerState> sampler = [dev newSamplerStateWithDescriptor:sd];
            Case *c = in.contents; float expected[N];
            for (int i = 0; i < N; i++) {
                int x = i % W, y = (i / W) % H, s = (i / 7) % slices, ox = i % 5 - 2, oy = (i / 5) % 5 - 2, between = linear && i % 3 == 0;  // between: half-way to the next texel in x
                int tx = clampi(x + ox, W - 1), tx2 = clampi(x + 1 + ox, W - 1), ty = clampi(y + oy, H - 1);
                unsigned q = texel16(tx, ty, s), q2 = texel16(tx2, ty, s);
                // the reference: the texel itself (32-bit float only: equal), or half a step below or above it
                int kind = format ? 1 + (i / 2) % 2 : (i / 2) % 3;
                float ref = kind == 0 ? q / 65535.0f : (q + (kind == 1 ? -150.0f : 150.0f)) / 65535.0f;
                c[i] = (Case){(x + (between ? 1.0f : 0.5f)) / W, (y + 0.5f) / H, ref, (float)s, ox, oy, 0, 0};
                expected[i] = between ? 0.5f * (compare(function, ref, q / 65535.0f) + compare(function, ref, q2 / 65535.0f)) : compare(function, ref, q / 65535.0f);
            }
            memset(out.contents, 0xff, N * 4);
            cb = [queue commandBuffer]; id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:pipelines[layered]]; [ce setBuffer:in offset:0 atIndex:0]; [ce setBuffer:out offset:0 atIndex:1];
            [ce setTexture:texture atIndex:0]; [ce setSamplerState:sampler atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(N / 8, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)]; [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
            const float *o = out.contents;
            for (int i = 0; i < N; i++, checked++)
                if (!(fabsf(o[i] - expected[i]) <= 1.0f / 64)) {
                    if (wrong++ < 8) printf("  %s %s %s function %d case %d (uv %.4f %.4f slice %g offset %d %d ref %.6f): %.4f, expected %.4f\n", format ? "Depth16Unorm" : "Depth32Float", layered ? "2D array" : "2D",
                                            linear ? "linear" : "nearest", function, i, c[i].u, c[i].v, c[i].slice, c[i].ox, c[i].oy, c[i].ref, o[i], expected[i]);
                }
        }
    }
    if (wrong) { printf("FAIL n76-kepler-gradient-compare-computed-offset: %d of %d depth comparisons with gradients and a computed texel offset differ from the CPU's on %s\n", wrong, checked, dev.name.UTF8String); return 1; }
    printf("PASS n76-kepler-gradient-compare-computed-offset: %d depth comparisons with gradients and a computed texel offset match the CPU's on %s (2D and 2D array, two formats, 8 functions, nearest and linear)\n", checked, dev.name.UTF8String);
    return 0;
} }
