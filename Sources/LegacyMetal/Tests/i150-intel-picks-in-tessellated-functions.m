// A tessellated vertex function that picks a texture from an array with a variable or a constant ended Haswell's compiler, on plain rc.6 too: Intel's plugin
// moves everything that is the same for a whole patch into the hull shader, also the choice of a texture, which it can't hand over like a number.
// Any array of textures or samplers did the same in such a function that writes to a buffer: the plugin put a copy of the array into private memory.
// Each patch covers one pixel, which gets the number that its vertices worked out; in a second round they also write it to a buffer. Argument: GPU name (default: Intel).
#import "repro.h"

enum { kPatches = 64, kElements = 3, kValue = 1000, kPick = 1, kCorners = 4, kPicked = 0, kSingle = 3, kBuffers = 4, kFloats = 7, kWritten = 2 };
static const char *const kBug = "i150-intel-picks-in-tessellated-functions";
static uint32_t texel(uint32_t element, uint32_t x) { return kValue * (element + 1) + x; }
static uint32_t element(uint32_t i) { return texel(i % kElements, i); }
static uint32_t constant(uint32_t i) { return texel(kPick, i); }
static uint32_t twoElements(uint32_t i) { return texel(i % kElements, i) * 7 + texel((i + 1) % kElements, i); }
static uint32_t withFixed(uint32_t i) { return (texel(i % kElements, i) * 7 + texel(0, i)) * 7 + texel(1, i); }
static uint32_t inBranch(uint32_t i) { return i & 1 ? texel(i % kElements, i) : 5; }
static uint32_t inLoop(uint32_t i) { return texel(i % 3, i) + texel((i + 1) % 3, i) + texel((i + 2) % 3, i); }
static uint32_t orSingle(uint32_t i) { return i & 1 ? texel(i % kElements, i) : texel(kSingle, i); }
static uint32_t patch(uint32_t i) { return i; }
static uint32_t width(uint32_t i) { return kPatches + (i & 0); }
static uint32_t pickedSampler(uint32_t i) { return texel(0, i & 1 ? kPatches - 1 : i); }  // the first repeats, the second clamps
typedef struct { const char *name, *body; uint32_t (*expected)(uint32_t i); } Way;
static const Way kWays[] = {
    {"a constant picks", "return t[pick].read(uint2(i, 0)).x;", constant},
    {"the patch picks", "return t[i % 3].read(uint2(i, 0)).x;", element},
    {"the vertex picks", "return t[(i + v) % 3].read(uint2(i, 0)).x;", element},
    {"two picks", "return t[i % 3].read(uint2(i, 0)).x * 7 + t[(i + pick) % 3].read(uint2(i, 0)).x;", twoElements},
    {"a pick beside fixed ones", "return (t[i % 3].read(uint2(i, 0)).x * 7 + t[0].read(uint2(i, 0)).x) * 7 + t[1].read(uint2(i, 0)).x;", withFixed},
    {"a pick in a branch", "if (i & 1) return t[i % 3].read(uint2(i, 0)).x; return 5;", inBranch},
    {"picks in a loop", "uint sum = 0; for (uint n = 0; n < 3 * pick; n++) sum += t[(i + n) % 3].read(uint2(i, 0)).x; return sum;", inLoop},
    {"a pick or a single texture", "return (i & 1 ? t[i % 3] : single).read(uint2(i, 0)).x;", orSingle},
    {"the width of a picked one", "return t[i % 3].get_width();", width},
    {"a buffer texture that a constant picks", "return b[pick].read(i).x;", constant},
    {"a buffer texture that the patch picks", "return b[i % 3].read(i).x;", element},
    {"two buffer textures at one place", "return b[i % 3].read(i).x * 7 + b[(i + pick) % 3].read(i).x;", twoElements},
    {"a sample of a picked one", "return uint(f[i % 3].sample(s[1], float2((i + 0.5) / 64, 0.5), level(0)).x);", element},
    {"a picked sampler", "return uint(f[0].sample(s[i & 1], float2((i + 0.5) / 64 + 1, 0.5), level(0)).x);", pickedSampler},
    {"a picked texture and sampler", "return uint(f[i % 3].sample(s[(i + v) & 1], float2((i + 0.5) / 64, 0.5), level(0)).x);", element},
    {"an array given to a function", "return other(t, i, pick);", twoElements},
    {"arrays that nothing uses", "return i;", patch},
    {"a fixed element", "return t[1].read(uint2(i, 0)).x;", constant},
    {"a fixed buffer texture", "return b[1].read(i).x;", constant},
    {"a fixed texture and sampler", "return uint(f[1].sample(s[1], float2((i + 0.5) / 64, 0.5), level(0)).x);", constant},
};
static NSString *sourceOf(Way way, BOOL writes) {
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct Out { float4 p [[position]]; uint value [[flat]]; };\n"
        "static uint other(array<texture2d<uint>, 3> t, uint i, uint pick) { return t[i %% 3].read(uint2(i, 0)).x * 7 + t[(i + pick) %% 3].read(uint2(i, 0)).x; }\n"
        "static uint valueOf(array<texture2d<uint>, 3> t, texture2d<uint> single, array<texture_buffer<uint>, 3> b, array<texture2d<float>, 3> f, array<sampler, 2> s, uint i, uint v, uint pick) { %s }\n"
        "[[patch(quad, 4)]] vertex Out corner(uint i [[patch_id]], float2 at [[position_in_patch]], array<texture2d<uint>, 3> t [[texture(0)]], texture2d<uint> single [[texture(3)]],\n"
        "    array<texture_buffer<uint>, 3> b [[texture(4)]], array<texture2d<float>, 3> f [[texture(7)]], array<sampler, 2> s [[sampler(0)]], constant uint &pick [[buffer(0)]], constant float &zero [[buffer(1)]], device uint *written [[buffer(2)]]) {\n"
        "    const uint value = valueOf(t, single, b, f, s, i, uint(at.x * zero), pick);\n    %s\n    return {float4((i + at.x) / 32 - 1, at.y * 2 - 1, 0, 1), value}; }\n"
        "fragment uint4 show(Out in [[stage_in]]) { return in.value; }\n", reproUniqueComment(), way.body, writes ? "written[i] = value;" : ""];
}
static id<MTLRenderPipelineState> build(id<MTLDevice> device, Way way, BOOL writes, NSError **error) {
    id<MTLLibrary> library = [device newLibraryWithSource:sourceOf(way, writes) options:nil error:error];
    if (!library) return nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"corner"], d.fragmentFunction = [library newFunctionWithName:@"show"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    return [device newRenderPipelineStateWithDescriptor:d error:error];
}
static id<MTLTexture> newTexture(id<MTLDevice> device, uint32_t element, BOOL isFloat) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:isFloat ? MTLPixelFormatR32Float : MTLPixelFormatR32Uint width:kPatches height:1 mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead, d.storageMode = MTLStorageModeManaged;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    union { uint32_t whole; float fraction; } row[kPatches];
    for (uint32_t x = 0; x < kPatches; x++) {
        if (isFloat) row[x].fraction = texel(element, x);
        else row[x].whole = texel(element, x);
    }
    [texture replaceRegion:MTLRegionMake2D(0, 0, kPatches, 1) mipmapLevel:0 withBytes:row bytesPerRow:sizeof row];
    return texture;
}
static id<MTLTexture> newBufferTexture(id<MTLDevice> device, uint32_t element) {
    id<MTLBuffer> buffer = [device newBufferWithLength:kPatches * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    for (uint32_t x = 0; x < kPatches; x++) ((uint32_t *)buffer.contents)[x] = texel(element, x);
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kPatches resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
    return [buffer newTextureWithDescriptor:d offset:0 bytesPerRow:kPatches * sizeof(uint32_t)];
}
static id<MTLBuffer> draw(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, id<MTLBuffer> written, NSError **error) {
    id<MTLDevice> device = queue.device;
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kPatches height:1 mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    static const uint16_t kOnes[6] = {0x3c00, 0x3c00, 0x3c00, 0x3c00, 0x3c00, 0x3c00};  // MTLQuadTessellationFactorsHalf: one quad for each patch
    MTLSamplerDescriptor *repeats = [MTLSamplerDescriptor new], *clamps = [MTLSamplerDescriptor new];
    repeats.sAddressMode = MTLSamplerAddressModeRepeat, clamps.sAddressMode = MTLSamplerAddressModeClampToEdge;
    const uint32_t pick = kPick;
    const float zero = 0;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    [e setTessellationFactorBuffer:[device newBufferWithBytes:kOnes length:sizeof kOnes options:MTLResourceStorageModeShared] offset:0 instanceStride:0];
    for (uint32_t k = 0; k < kElements; k++)
        [e setVertexTexture:newTexture(device, k, NO) atIndex:kPicked + k], [e setVertexTexture:newBufferTexture(device, k) atIndex:kBuffers + k], [e setVertexTexture:newTexture(device, k, YES) atIndex:kFloats + k];
    [e setVertexTexture:newTexture(device, kSingle, NO) atIndex:kSingle];
    [e setVertexSamplerState:[device newSamplerStateWithDescriptor:repeats] atIndex:0], [e setVertexSamplerState:[device newSamplerStateWithDescriptor:clamps] atIndex:1];
    [e setVertexBytes:&pick length:sizeof pick atIndex:0], [e setVertexBytes:&zero length:sizeof zero atIndex:1], [e setVertexBuffer:written offset:0 atIndex:kWritten];
    [e drawPatches:kCorners patchStart:0 patchCount:kPatches patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
    [e endEncoding];
    enum { kRowBytes = 256 };
    id<MTLBuffer> out = [device newBufferWithLength:kRowBytes options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> copy = [commands blitCommandEncoder];
    [copy copyFromTexture:pass.colorAttachments[0].texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kPatches, 1, 1)
        toBuffer:out destinationOffset:0 destinationBytesPerRow:kRowBytes destinationBytesPerImage:kRowBytes];
    [copy endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    *error = commands.error;
    return out;
}
static NSString *faultIn(const uint32_t *values, const char *place, Way way) {
    unsigned wrong = 0, first = 0;
    for (uint32_t i = 0; i < kPatches; i++) if (values[i] != way.expected(i) && !wrong++) first = i;
    return wrong ? [NSString stringWithFormat:@"%u of %d %s wrong, number %u is %u, not %u", wrong, kPatches, place, first, values[first], way.expected(first)] : nil;
}
static NSString *faultOf(id<MTLCommandQueue> queue, Way way, BOOL writes) {
    NSError *error = nil;
    id<MTLRenderPipelineState> pipeline = build(queue.device, way, writes, &error);
    if (!pipeline) return [@"doesn't build: " stringByAppendingString:error.localizedDescription];
    if (getenv("BUILD_ONLY")) return nil;
    id<MTLBuffer> written = [queue.device newBufferWithLength:kPatches * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLBuffer> pixels = draw(queue, pipeline, written, &error);
    if (error) return error.localizedDescription;
    return faultIn(pixels.contents, "pixels", way) ?: (writes ? faultIn(written.contents, "written numbers", way) : nil);
}
int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(kBug, "no such GPU");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        enum { kCount = sizeof kWays / sizeof *kWays };
        unsigned faults = 0;
        NSString *first = nil;
        for (unsigned run = 0; run < 2 * kCount; run++) @autoreleasepool {
            const Way way = kWays[run % kCount];
            const BOOL writes = run >= kCount;
            NSString *fault = faultOf(queue, way, writes);
            if (!fault) continue;
            if (getenv("SHOW")) printf("%s%s: %s\n", way.name, writes ? ", written to a buffer" : "", fault.UTF8String);
            if (!faults++) first = [NSString stringWithFormat:@"%s%s: %@", way.name, writes ? ", written to a buffer" : "", fault];
        }
        if (faults) return FAIL(kBug, "%s: %u of %d functions wrong, first %s", device.name.UTF8String, faults, 2 * kCount, first.UTF8String);
        return PASS(kBug, "%s: %d tessellated functions picked the right textures and samplers", device.name.UTF8String, 2 * kCount);
    }
}
