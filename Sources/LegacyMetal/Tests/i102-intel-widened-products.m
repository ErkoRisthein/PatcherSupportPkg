// i102-intel-widened-products: `long(x) * 3 + n` of a 32-bit x must be right above 32 bits too.
// Of a 32 x 32-bit product with a constant below 65536, iCBE takes the high half for 0. INTEL_MUL64_FIX (i27) builds 64-bit products from
// smaller ones, but left out widened 32-bit factors, for the sake of buffer indices.
// Checks: widened signed and unsigned values times 10 constants, alone and in a sum, in kernel, vertex and fragment functions, vs the CPU.
// Argument: GPU name.
#import "repro.h"

static const char *const bug = "i102-intel-widened-products";
enum { kCount = 256 };
typedef enum { kKernel, kVertex, kFragment, kStages } Stage;
static const char *const kStageNames[kStages] = {"kernel", "vertex", "fragment"};
static const int64_t kFactors[] = {3, 100, 255, 0xffff, 0x10000, 0x10001, 0x7fffffff, 0x80000003, 0x100000003, -3};
typedef struct { uint32_t u, s; } Input;
typedef struct { uint64_t product, sum; } Output;

static Output expected(Input in, int64_t factor) {
    return (Output){(uint64_t)in.u * (uint64_t)factor, (uint64_t)(int64_t)(int32_t)in.s * (uint64_t)factor + in.u};
}
static id<MTLLibrary> makeLibrary(id<MTLDevice> dev, int64_t factor, NSError **err) {
    NSString *source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n"
        "uint4 products(device const uint2 *in, uint i) {\n"
        "    ulong product = ulong(in[i].x) * ulong(%lldl);\n"
        "    long sum = long(int(in[i].y)) * %lldl + long(in[i].x);\n"
        "    return uint4(uint(product), uint(product >> 32), uint(sum), uint(ulong(sum) >> 32));\n"
        "}\n"
        "kernel void k(uint i [[thread_position_in_grid]], device const uint2 *in [[buffer(0)]], device uint4 *out [[buffer(1)]]) { out[i] = products(in, i); }\n"
        "struct Point { float4 at [[position]]; float size [[point_size]]; uint4 products [[flat]]; };\n"
        "vertex Point v(uint i [[vertex_id]], device const uint2 *in [[buffer(0)]]) { return {float4((float(i) + 0.5) / 128 - 1, 0, 0, 1), 1, products(in, i)}; }\n"
        "fragment uint4 given(Point p [[stage_in]]) { return p.products; }\n"
        "vertex float4 all(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment uint4 f(float4 at [[position]], device const uint2 *in [[buffer(0)]]) { return products(in, uint(at.x)); }\n",
        reproUniqueComment(), factor, factor];
    return [dev newLibraryWithSource:source options:nil error:err];
}
static bool runKernel(id<MTLCommandQueue> queue, id<MTLLibrary> library, id<MTLBuffer> in, id<MTLBuffer> out, NSError **err) {
    id<MTLComputePipelineState> pipeline = [queue.device newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:err];
    return pipeline && reproDispatch(queue, pipeline, @[in, out], MTLSizeMake(kCount / 32, 1, 1), MTLSizeMake(32, 1, 1));
}
static bool runDraw(id<MTLCommandQueue> queue, id<MTLLibrary> library, Stage stage, id<MTLBuffer> in, id<MTLBuffer> out, NSError **err) {
    id<MTLDevice> dev = queue.device;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [library newFunctionWithName:stage == kVertex ? @"v" : @"all"];
    pd.fragmentFunction = [library newFunctionWithName:stage == kVertex ? @"given" : @"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Uint;
    id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:pd error:err];
    if (!pipeline) return false;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Uint width:kCount height:1 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    if (stage == kVertex) [encoder setVertexBuffer:in offset:0 atIndex:0];
    else [encoder setFragmentBuffer:in offset:0 atIndex:0];
    [encoder drawPrimitives:stage == kVertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:stage == kVertex ? kCount : 3];
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kCount, 1, 1)
                 toBuffer:out destinationOffset:0 destinationBytesPerRow:kCount * sizeof(Output) destinationBytesPerImage:kCount * sizeof(Output)];
    [blit endEncoding];
    return reproRun(cb);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> in = [dev newBufferWithLength:kCount * sizeof(Input) options:0], out = [dev newBufferWithLength:kCount * sizeof(Output) options:0];
        Input *inputs = in.contents;
        const Output *got = out.contents;
        srandom(7);
        for (int i = 0; i < kCount; i++) inputs[i] = (Input){(uint32_t)random() << 1, i < 16 ? (uint32_t)(i - 8) : (uint32_t)random() << 1};
        int tried = 0, wrong = 0;
        NSString *first = nil;
        for (size_t k = 0; k < sizeof kFactors / sizeof *kFactors; k++) {
            NSError *err = nil;
            id<MTLLibrary> library = makeLibrary(dev, kFactors[k], &err);
            if (!library) return FAIL(bug, "%s", err.localizedDescription.UTF8String);
            for (int stage = 0; stage < kStages; stage++) @autoreleasepool {
                bool ran = stage == kKernel ? runKernel(queue, library, in, out, &err) : runDraw(queue, library, stage, in, out, &err);
                if (!ran) return FAIL(bug, "%s: x * %lld in a %s function: %s", name, kFactors[k], kStageNames[stage], err ? err.localizedDescription.UTF8String : "the command buffer failed");
                for (int i = 0; i < kCount; i++) {
                    Output want = expected(inputs[i], kFactors[k]);
                    tried++;
                    if (!memcmp(&got[i], &want, sizeof want) || wrong++) continue;
                    first = [NSString stringWithFormat:@"x * %lld in a %s function: %u -> %llx, want %llx; %d + %u -> %llx, want %llx", kFactors[k], kStageNames[stage],
                             inputs[i].u, got[i].product, want.product, (int)inputs[i].s, inputs[i].u, got[i].sum, want.sum];
                }
            }
        }
        if (wrong) return FAIL(bug, "%s: %d of %d products wrong, first %s", name, wrong, tried, first.UTF8String);
        return PASS(bug, "%s: %d products of widened values and constants match the CPU", name, tried);
    }
}
