// n80-kepler-huge-vertex-ids: the always-zero index that keeps private array loads apart (NVAIR_PRIVATE_CONSTANT_GRAPHICS_FIX, n31) was
// (vertex_id + k) >> 31, which is 1 for ids of 2^31 and just below, so the load read the next element. OCLP's plugin is right.
// Fix: GeForceAIRCompat, an opaque minimum of the id and 2^30 - 1. Checks: a point's color from such loads for small and huge ids. Argument: GPU name.
#import "repro.h"

static const char *const bug = "n80-kepler-huge-vertex-ids";
enum { kSide = 16 };
// Draws once into a kSide x kSide RGBA32Float target and reads it back
static bool drawAndRead(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, void (^bind)(id<MTLRenderCommandEncoder>), float *pixels) {
    id<MTLDevice> dev = queue.device;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:kSide height:kSide mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> back = [dev newBufferWithLength:kSide * kSide * 16 options:0];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:pass];
    [r setRenderPipelineState:pipeline];
    bind(r);
    [r endEncoding];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
              toBuffer:back destinationOffset:0 destinationBytesPerRow:kSide * 16 destinationBytesPerImage:kSide * kSide * 16];
    [b endEncoding];
    if (!reproRun(cb)) return false;
    memcpy(pixels, back.contents, back.length);
    return true;
}
static id<MTLRenderPipelineState> makePipeline(id<MTLDevice> dev, NSString *body, NSError **err) {
    NSString *src = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n%@", reproUniqueComment(), body];
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:err];
    if (!lib) return nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"v"];
    pd.fragmentFunction = [lib newFunctionWithName:@"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    return [dev newRenderPipelineStateWithDescriptor:pd error:err];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLRenderPipelineState> pipeline = makePipeline(dev, @"struct O { float4 p [[position]]; float size [[point_size]]; float4 c; };\n"
            "vertex O v(uint i [[vertex_id]], constant uint *k [[buffer(0)]]) {\n"
            "    float b[8]; for (int n = 0; n < 8; n++) b[n] = n * 10 + float(k[n]);\n"
            "    float x = b[2]; b[k[3]] = 77; float y = b[2]; b[k[2]] = 55; float z = b[5];\n"
            "    O o; o.p = float4(0, 0, 0, 1); o.size = 16; o.c = float4(x, y, z, b[2]); return o;\n}\n"
            "fragment float4 f(O o [[stage_in]]) { return o.c; }\n", &err);
        if (!pipeline) return FAIL(bug, "%s", err.localizedDescription.UTF8String);
        static const uint32_t k[8] = {0, 0, 6, 2}, start[] = {0, 5, 0x3fffffff, 0x7ffffff0, 0x7fffffff, 0x80000000, 0xc0000000, 0xfffffffe};
        static const float want[4] = {26, 77, 50, 77};
        static float pixels[kSide * kSide * 4];
        for (size_t s = 0; s < sizeof start / sizeof *start; s++) {
            if (!drawAndRead(queue, pipeline, ^(id<MTLRenderCommandEncoder> r) {
                    [r setVertexBytes:k length:sizeof k atIndex:0];
                    [r drawPrimitives:MTLPrimitiveTypePoint vertexStart:start[s] vertexCount:1];
                }, pixels)) return FAIL(bug, "%s: vertex id %#x: the command buffer failed", name, start[s]);
            const float *got = pixels + (kSide / 2 * kSide + kSide / 2) * 4;
            if (memcmp(got, want, sizeof want))
                return FAIL(bug, "%s: vertex id %#x: got %g %g %g %g, want 26 77 50 77", name, start[s], got[0], got[1], got[2], got[3]);
        }
        return PASS(bug, "%s: private array loads are right for vertex ids up to %#x", name, start[sizeof start / sizeof *start - 1]);
    }
}
