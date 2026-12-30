// n87-kepler-short-coordinates: read(ushort) of a texture buffer and read(ushort2, ushort) of a multisampled integer texture are
// functions the plugin's library lacks, and unlike the other textures' it doesn't make them the 32-bit ones, so the pipelines failed with
// "Compilation failed"; write(color, ushort) to a texture buffer did nothing. Fix: GeForceAIRCompat NVAIR_SHORT_COORDINATES.
// Intel's library lacks the integer reads and the write of half: IntelTextureAtomics, INTEL_SHORT_COORDINATE_FIX. Checks: values
// read (float, half, uint) and written (uint, ushort, half) near the end of 40,000-element texture buffers, so at indices above 32,767, and all
// samples of 4x textures (uint, int, float). Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kElements = 40000, kReads = 256, kSide = 16, kSamples = 4 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void readBuffers(texture_buffer<float> f [[texture(0)]], texture_buffer<half> h [[texture(1)]], texture_buffer<uint> u [[texture(2)]],\n"
    "                        device float4 *out [[buffer(0)]], constant uint &first [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
    "    ushort at = ushort(first + i);\n"
    "    out[i * 3] = f.read(at); out[i * 3 + 1] = float4(h.read(at)); out[i * 3 + 2] = float4(u.read(at));\n}\n"
    "kernel void writeBuffer(texture_buffer<T, access::write> t [[texture(0)]], constant uint &first [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
    "    t.write(vec<T, 4>(T(i + 1)), ushort(first + i));\n}\n"
    "kernel void readSamples(texture2d_ms<T, access::read> t [[texture(0)]], device float4 *out [[buffer(0)]], uint3 p [[thread_position_in_grid]]) {\n"
    "    out[(p.y * 16 + p.x) * 4 + p.z] = float4(t.read(ushort2(p.xy), ushort(p.z)));\n}\n"
    "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"
    "fragment vec<T, 4> numbers(float4 at [[position]], uint s [[sample_id]]) { return vec<T, 4>(T(floor(at.x)), T(floor(at.y)), T(s), T(7)); }\n";

static id<MTLFunction> function(id<MTLDevice> dev, const char *type, NSString *name, NSError **err) {
    NSString *source = [NSString stringWithFormat:@"%@typedef %s T;\n%@", reproUniqueComment(), type, kSource];
    return [[dev newLibraryWithSource:source options:nil error:err] newFunctionWithName:name];
}
static id<MTLTexture> textureBuffer(id<MTLDevice> dev, MTLPixelFormat format, NSUInteger bytes, void (^fill)(void *element, uint32_t i)) {
    id<MTLBuffer> data = [dev newBufferWithLength:kElements * bytes options:MTLResourceStorageModeShared];
    for (uint32_t i = 0; i < kElements; i++) fill((char *)data.contents + i * bytes, i);
    MTLTextureDescriptor *td = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:format width:kElements resourceOptions:MTLResourceStorageModeShared
                                                                                      usage:MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite];
    return [data newTextureWithDescriptor:td offset:0 bytesPerRow:kElements * bytes];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n87-kepler-short-coordinates";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        NSError *err = nil;

        id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:function(dev, "uint", @"readBuffers", &err) error:&err];
        if (!ps) return FAIL(bug, "%s: texture buffers: %s", name, err.localizedDescription.UTF8String);
        {
            id<MTLTexture> textures[3] = {
                textureBuffer(dev, MTLPixelFormatRGBA32Float, 16, ^(void *e, uint32_t i) { for (int c = 0; c < 4; c++) ((float *)e)[c] = (float)(i * 4 + (uint32_t)c); }),
                textureBuffer(dev, MTLPixelFormatRGBA8Unorm, 4, ^(void *e, uint32_t i) { for (int c = 0; c < 4; c++) ((uint8_t *)e)[c] = (i * 7 + (uint32_t)c) & 1 ? 255 : 0; }),
                textureBuffer(dev, MTLPixelFormatR32Uint, 4, ^(void *e, uint32_t i) { *(uint32_t *)e = i * 3; })};
            id<MTLBuffer> out = [dev newBufferWithLength:kReads * 3 * 16 options:MTLResourceStorageModeShared];
            uint32_t first = kElements - kReads;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps];
            [ce setTextures:textures withRange:NSMakeRange(0, 3)];
            [ce setBuffer:out offset:0 atIndex:0];
            [ce setBytes:&first length:4 atIndex:1];
            [ce dispatchThreads:MTLSizeMake(kReads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            [ce endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: texture buffers: command buffer failed", name);
            const float *o = out.contents;
            int wrong = 0;
            for (uint32_t i = 0; i < kReads; i++)
                for (uint32_t c = 0; c < 4; c++) {
                    uint32_t at = first + i;
                    float want[3] = {(float)(at * 4 + c), (float)((at * 7 + c) & 1), c == 0 ? (float)(at * 3) : c == 3 ? 1.f : 0.f};
                    for (uint32_t k = 0; k < 3; k++) wrong += o[(i * 3 + k) * 4 + c] != want[k];
                }
            if (wrong) return FAIL(bug, "%s: texture buffers: %d of %d values wrong", name, wrong, kReads * 12);
        }

        const char *const written[] = {"uint", "ushort", "half"};  // the color of a 16-bit texture isn't a coordinate
        for (int k = 0; k < 3; k++) {
            const char *type = written[k];
            const bool isHalf = k == 2;
            ps = [dev newComputePipelineStateWithFunction:function(dev, type, @"writeBuffer", &err) error:&err];
            if (!ps) return FAIL(bug, "%s: a write to a texture buffer of %s: %s", name, type, err.localizedDescription.UTF8String);
            id<MTLTexture> t = textureBuffer(dev, isHalf ? MTLPixelFormatR32Float : MTLPixelFormatR32Uint, 4, ^(void *e, uint32_t i) { *(uint32_t *)e = 0; });
            uint32_t first = kElements - kReads;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps];
            [ce setTexture:t atIndex:0];
            [ce setBytes:&first length:4 atIndex:0];
            [ce dispatchThreads:MTLSizeMake(kReads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            [ce endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: a write to a texture buffer of %s: command buffer failed", name, type);
            const void *elements = (const char *)t.buffer.contents + t.bufferOffset;
            int wrong = 0;
            for (uint32_t i = 0; i < kElements; i++) {
                const uint32_t want = i < first ? 0 : i - first + 1;
                wrong += isHalf ? ((const float *)elements)[i] != (float)want : ((const uint32_t *)elements)[i] != want;
            }
            if (wrong) return FAIL(bug, "%s: %d of %d values written to a texture buffer of %s are wrong", name, wrong, kReads, type);
        }

        const struct { const char *type; MTLPixelFormat format; } kinds[] = {{"uint", MTLPixelFormatRGBA8Uint}, {"int", MTLPixelFormatRGBA8Sint}, {"float", MTLPixelFormatRGBA32Float}};
        for (int k = 0; k < 3; k++) {
            MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
            rd.vertexFunction = function(dev, kinds[k].type, @"whole", &err);
            rd.fragmentFunction = function(dev, kinds[k].type, @"numbers", &err);
            rd.colorAttachments[0].pixelFormat = kinds[k].format;
            rd.rasterSampleCount = kSamples;
            id<MTLRenderPipelineState> draw = [dev newRenderPipelineStateWithDescriptor:rd error:&err];
            if (!draw) return FAIL(bug, "%s: render pipeline: %s", name, err.localizedDescription.UTF8String);
            ps = [dev newComputePipelineStateWithFunction:function(dev, kinds[k].type, @"readSamples", &err) error:&err];
            if (!ps) return FAIL(bug, "%s: 4x %s: %s", name, kinds[k].type, err.localizedDescription.UTF8String);
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kinds[k].format width:kSide height:kSide mipmapped:NO];
            td.textureType = MTLTextureType2DMultisample;
            td.sampleCount = kSamples;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModePrivate;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td];
            id<MTLBuffer> out = [dev newBufferWithLength:kSide * kSide * kSamples * 16 options:MTLResourceStorageModeShared];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = t;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setRenderPipelineState:draw];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps];
            [ce setTexture:t atIndex:0];
            [ce setBuffer:out offset:0 atIndex:0];
            [ce dispatchThreads:MTLSizeMake(kSide, kSide, kSamples) threadsPerThreadgroup:MTLSizeMake(8, 4, 1)];
            [ce endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: 4x %s: command buffer failed", name, kinds[k].type);
            const float *o = out.contents;
            int wrong = 0;
            for (int i = 0; i < kSide * kSide * kSamples; i++) {
                float want[4] = {(float)(i / kSamples % kSide), (float)(i / kSamples / kSide), (float)(i % kSamples), 7};
                wrong += memcmp(o + i * 4, want, 16) != 0;
            }
            if (wrong) return FAIL(bug, "%s: 4x %s: %d of %d samples wrong", name, kinds[k].type, wrong, kSide * kSide * kSamples);
        }
        return PASS(bug, "%s: texture buffers read and written and 4x textures read with 16-bit coordinates", name);
    }
}
