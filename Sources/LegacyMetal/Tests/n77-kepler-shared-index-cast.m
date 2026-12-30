// n77-kepler-shared-index-cast: the guard for buffer reads at a negative index in fragment functions (NVAIR_FRAGMENT_LOAD_GUARD, n07) changed the
// index's 32- to 64-bit cast itself, so a shader that used the cast for anything else got 0 there for a negative one. OCLP's plugin is right.
// And from a pointer into a buffer (row[x - 1]) a negative index is right, but read element 0 too. OCLP's plugin has both right.
// Fix: GeForceAIRCompat, a cast of its own for the address, and signed indices guarded only from the start of a buffer argument.
// Checks: every pixel's value for indices from -8 on. Argument: GPU name.
#import "repro.h"

static const char *const bug = "n77-kepler-shared-index-cast";
enum { kSide = 64, kKinds = 9 };
static const struct { const char *name, *body; } kKind[kKinds] = {  // a[i] = 1000 + i, b[i] = i, n = 100
    {"two buffers, ?:", "int got = i >= 0 ? a[i] : b[(long)i + n]; float want = i >= 0 ? 1000 + i : 100 + i;"},
    {"two buffers, if", "long l = i; int got; if (i >= 0) got = a[l]; else got = b[l + n]; float want = i >= 0 ? 1000 + i : 100 + i;"},
    {"the cast as a value", "long l = i; float got = i >= 0 ? float(a[l]) : float(l); float want = i >= 0 ? 1000 + i : i;"},
    {"the cast in a sum", "long l = i; float got = i >= 0 ? float(a[l]) : float(l * 3 + n); float want = i >= 0 ? 1000 + i : 100 + i * 3;"},
    {"from inside the buffer", "device const int *q = a + 512; int got = q[i]; float want = 1512 + i;"},
    {"from a row", "device const int *q = &a[(int(p.y) & 7) * 64 + 64]; int got = q[i]; float want = 1064 + (int(p.y) & 7) * 64 + i;"},
    {"from where a buffer says", "device const int *q = a + b[300]; int got = q[i]; float want = 1300 + i;"},
    {"from one of two", "device const int *q = int(p.y) & 1 ? a + 512 : b + 256; int got = q[i]; float want = (int(p.y) & 1 ? 1512 : 256) + i;"},
    {"in a function that isn't inlined", "int got = at(a + 512, i); float want = 1512 + i;"},
};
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
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> a = [dev newBufferWithLength:4096 options:0], b = [dev newBufferWithLength:4096 options:0];
        for (int i = 0; i < 1024; i++) ((int *)a.contents)[i] = 1000 + i, ((int *)b.contents)[i] = i;
        static float pixels[kSide * kSide * 4];
        for (int k = 0; k < kKinds; k++) {
            NSError *err = nil;
            id<MTLRenderPipelineState> pipeline = makePipeline(dev, [NSString stringWithFormat:@"vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
                "__attribute__((noinline)) int at(device const int *q, int i) { return q[i]; }\n"
                "fragment float4 f(float4 p [[position]], device const int *a [[buffer(0)]], device const int *b [[buffer(1)]], constant long &n [[buffer(2)]]) {\n"
                "    int i = int(p.x) - 8;\n    %s\n    return float4(got, want, 0, 1);\n}\n", kKind[k].body], &err);
            if (!pipeline) return FAIL(bug, "%s: %s", kKind[k].name, err.localizedDescription.UTF8String);
            if (!drawAndRead(queue, pipeline, ^(id<MTLRenderCommandEncoder> r) {
                    int64_t n = 100;
                    [r setFragmentBuffer:a offset:0 atIndex:0];
                    [r setFragmentBuffer:b offset:0 atIndex:1];
                    [r setFragmentBytes:&n length:8 atIndex:2];
                    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }, pixels)) return FAIL(bug, "%s: the command buffer failed", kKind[k].name);
            int wrong = 0, first = 0;
            for (int i = 0; i < kSide * kSide; i++) if (pixels[i * 4] != pixels[i * 4 + 1] && !wrong++) first = i;
            if (wrong) return FAIL(bug, "%s: %s: %d of %d pixels wrong, the first at index %d: got %g, want %g", name, kKind[k].name, wrong, kSide * kSide,
                                   first % kSide - 8, pixels[first * 4], pixels[first * 4 + 1]);
        }
        return PASS(bug, "%s: negative indices are right where the shader means them, %d shaders", name, kKinds);
    }
}
