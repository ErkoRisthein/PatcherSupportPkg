// i104-intel-vertex-buffer-reads: a vertex function that reads a[i] of a device buffer and c[i] of a constant one must get both.
// iCBE took the second read for a repetition of the first, since both are at the same address, and gave c[i] the value of a[i]. Fix:
// IntelTextureAtomics INTEL_VERTEX_BUFFER_READ_FIX.
// Checks: 9 vertex functions that read two or three buffers at the same index, one point per element, vs the CPU. Argument: GPU name.
#import "repro.h"

static const char *const bug = "i104-intel-vertex-buffer-reads";
enum { kCount = 256, kElements = kCount + 8 };
static uint32_t a(int i) { return 1000 + (uint32_t)i; }  // element i of each buffer
static uint32_t c(int i) { return 50000 + (uint32_t)i; }
static uint32_t d(int i) { return 900000 + (uint32_t)i; }
static uint32_t sumOfTwo(int i) { return a(i) + 3 * c(i); }
static uint32_t sumOfThree(int i) { return a(i) + 3 * c(i) + 5 * d(i); }
static uint32_t sumInLoop(int i) { return sumOfTwo(i) + sumOfTwo(i + 1) + sumOfTwo(i + 2) + sumOfTwo(i + 3); }

typedef struct { const char *name, *buffers, *result; uint32_t (*want)(int i); } Shader;
#define TWO "device const uint *a [[buffer(0)]], constant uint *c [[buffer(1)]]"
static const Shader kShaders[] = {
    {"device and constant", TWO, "a[i] + 3 * c[i]", sumOfTwo},
    {"constant and device", "constant uint *a [[buffer(0)]], device const uint *c [[buffer(1)]]", "a[i] + 3 * c[i]", sumOfTwo},
    {"two device", "device const uint *a [[buffer(0)]], device const uint *c [[buffer(1)]]", "a[i] + 3 * c[i]", sumOfTwo},
    {"two constant", "constant uint *a [[buffer(0)]], constant uint *c [[buffer(1)]]", "a[i] + 3 * c[i]", sumOfTwo},
    {"device and two constant", TWO ", constant uint *d [[buffer(2)]]", "a[i] + 3 * c[i] + 5 * d[i]", sumOfThree},
    {"two device and constant", TWO ", device const uint *d [[buffer(2)]]", "a[i] + 3 * c[i] + 5 * d[i]", sumOfThree},
    {"device float and constant", "device const float *a [[buffer(0)]], constant uint *c [[buffer(1)]]", "as_type<uint>(a[i]) + 3 * c[i]", sumOfTwo},
    {"device and constant structs", "device const One *a [[buffer(0)]], constant One *c [[buffer(1)]]", "a[i].value + 3 * c[i].value", sumOfTwo},
    {"device and constant in a loop", TWO, "sum(a, c, i)", sumInLoop},
};
enum { kShaderCount = sizeof kShaders / sizeof *kShaders };

static id<MTLRenderPipelineState> makePipeline(id<MTLDevice> dev, const Shader *shader, NSError **err) {
    NSString *source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct One { uint value; };\n"
        "static uint sum(device const uint *a, constant uint *c, uint i) { uint r = 0; for (uint k = i; k < i + 4; k++) r += a[k] + 3 * c[k]; return r; }\n"
        "struct Point { float4 at [[position]]; float size [[point_size]]; uint result [[flat]]; };\n"
        "vertex Point v(uint i [[vertex_id]], %s) { return {float4((float(i) + 0.5) / 128 - 1, 0, 0, 1), 1, %s}; }\n"
        "fragment uint f(Point p [[stage_in]]) { return p.result; }\n", reproUniqueComment(), shader->buffers, shader->result];
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:err];
    if (!library) return nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [library newFunctionWithName:@"v"];
    pd.fragmentFunction = [library newFunctionWithName:@"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    return [dev newRenderPipelineStateWithDescriptor:pd error:err];
}
static bool draw(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, NSArray<id<MTLBuffer>> *buffers, id<MTLBuffer> out) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kCount height:1 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [queue.device newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    for (NSUInteger k = 0; k < buffers.count; k++) [encoder setVertexBuffer:buffers[k] offset:0 atIndex:k];
    [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kCount];
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kCount, 1, 1)
                 toBuffer:out destinationOffset:0 destinationBytesPerRow:kCount * 4 destinationBytesPerImage:kCount * 4];
    [blit endEncoding];
    return reproRun(cb);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        uint32_t (*const contents[])(int) = {a, c, d};
        NSMutableArray<id<MTLBuffer>> *buffers = [NSMutableArray array];
        for (int k = 0; k < 3; k++) {
            [buffers addObject:[dev newBufferWithLength:kElements * 4 options:0]];
            for (int i = 0; i < kElements; i++) ((uint32_t *)buffers[k].contents)[i] = contents[k](i);
        }
        id<MTLBuffer> out = [dev newBufferWithLength:kCount * 4 options:0];
        int failed = 0;
        NSString *first = nil;
        for (const Shader *shader = kShaders; shader < kShaders + kShaderCount; shader++) {
            NSError *err = nil;
            id<MTLRenderPipelineState> pipeline = makePipeline(dev, shader, &err);
            if (!pipeline) return FAIL(bug, "%s: %s", shader->name, err.localizedDescription.UTF8String);
            if (!draw(queue, pipeline, buffers, out)) return FAIL(bug, "%s: %s: the command buffer failed", name, shader->name);
            const uint32_t *got = out.contents;
            int wrong = 0, at = 0;
            for (int i = 0; i < kCount; i++)
                if (got[i] != shader->want(i) && !wrong++) at = i;
            if (wrong && !failed++) first = [NSString stringWithFormat:@"%s: %d of %d elements, element %d is %u, want %u", shader->name, wrong, kCount, at, got[at], shader->want(at)];
        }
        if (failed) return FAIL(bug, "%s: %d of %d vertex functions read the wrong buffer, first %s", name, failed, kShaderCount, first.UTF8String);
        return PASS(bug, "%s: %d vertex functions read each buffer at the same index", name, kShaderCount);
    }
}
