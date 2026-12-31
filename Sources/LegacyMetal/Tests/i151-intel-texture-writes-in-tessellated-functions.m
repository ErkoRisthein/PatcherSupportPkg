// A tessellated vertex function that writes to a texture didn't compile on Haswell, on plain rc.6 too ("Compilation failed"): Intel's plugin left the write in
// its copy of the function for the hull shader, which can't write, and gave the domain shader an instruction that only kernels and pixel shaders have.
// Each patch writes the texels of its own column. Argument: GPU name (default: Intel). ONLY=<n>: only that function; BUILD_ONLY=1: nothing is drawn.
#import "repro.h"

enum { kPatches = 64, kRows = 2, kTextures = 4, kSource = 4, kBufferTexture = 5, kSlices = 6, kFloats = 7, kCorners = 4, kValue = 1000, kNotWritten = 77 };
static const char *const kBug = "i151-intel-texture-writes-in-tessellated-functions";
static uint32_t texel(uint32_t i) { return kValue + i; }
static uint32_t same(uint32_t i, uint32_t row) { return row ? kNotWritten : i; }
static uint32_t source(uint32_t i, uint32_t row) { return row ? kNotWritten : texel(i); }
static uint32_t byCorner(uint32_t i, uint32_t row) { return i * 2 + row; }
static uint32_t inBranch(uint32_t i, uint32_t row) { return i & 1 ? same(i, row) : kNotWritten; }
typedef struct { const char *name, *body; int written; uint32_t (*expected)(uint32_t i, uint32_t row); } Way;
static const Way kWays[] = {
    {"a texture", "w[0].write(uint4(i), uint2(i, 0));", 0, same},
    {"the second of an array", "w[1].write(uint4(i), uint2(i, 0));", 1, same},
    {"two of an array", "w[1].write(uint4(5), uint2(i, 0)); w[2].write(uint4(i), uint2(i, 0));", 2, same},
    {"one that the patch picks", "w[i & 1 ? 2 : 3].write(uint4(5), uint2(i, 0)); w[1].write(uint4(i), uint2(i, 0));", 1, same},
    {"a texel that it reads", "w[0].write(source.read(uint2(i, 0)), uint2(i, 0));", 0, source},
    {"a texel for each corner", "const uint row = uint(at.y + 0.5); w[0].write(uint4(i * 2 + row), uint2(i, row));", 0, byCorner},
    {"in a branch", "if (i & 1) w[0].write(uint4(i), uint2(i, 0));", 0, inBranch},
    {"a buffer texture", "b.write(uint4(i), i);", kBufferTexture, same},
    {"a slice of an array texture", "a.write(uint4(i), uint2(i, 0), 1);", kSlices, same},
    {"a texture of floats", "f.write(float4(i), uint2(i, 0));", kFloats, same},
};
static NSString *sourceOf(Way way) {
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct Out { float4 p [[position]]; uint value [[flat]]; };\n"
        "[[patch(quad, 4)]] vertex Out corner(uint i [[patch_id]], float2 at [[position_in_patch]], array<texture2d<uint, access::write>, 4> w [[texture(0)]], texture2d<uint> source [[texture(4)]],\n"
        "    texture_buffer<uint, access::write> b [[texture(5)]], texture2d_array<uint, access::write> a [[texture(6)]], texture2d<float, access::write> f [[texture(7)]]) {\n"
        "    %s\n    return {float4((i + at.x) / 32 - 1, at.y * 2 - 1, 0, 1), i + 1}; }\n"
        "fragment uint4 show(Out in [[stage_in]]) { return in.value; }\n", reproUniqueComment(), way.body];
}
static id<MTLRenderPipelineState> build(id<MTLDevice> device, Way way, NSError **error) {
    id<MTLLibrary> library = [device newLibraryWithSource:sourceOf(way) options:nil error:error];
    if (!library) return nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"corner"], d.fragmentFunction = [library newFunctionWithName:@"show"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    return [device newRenderPipelineStateWithDescriptor:d error:error];
}
static id<MTLTexture> newTexture(id<MTLDevice> device, unsigned slices, MTLPixelFormat format, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kPatches height:kRows mipmapped:NO];
    d.usage = usage, d.storageMode = MTLStorageModeManaged;
    if (slices > 1) d.textureType = MTLTextureType2DArray, d.arrayLength = slices;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    union { uint32_t whole; float fraction; } row[kPatches];
    for (uint32_t x = 0; x < kPatches; x++) {
        const uint32_t value = usage & MTLTextureUsageShaderWrite ? kNotWritten : texel(x);
        if (format == MTLPixelFormatR32Float) row[x].fraction = value;
        else row[x].whole = value;
    }
    for (unsigned slice = 0; slice < slices; slice++)
        for (unsigned y = 0; y < kRows; y++) [texture replaceRegion:MTLRegionMake2D(0, y, kPatches, 1) mipmapLevel:0 slice:slice withBytes:row bytesPerRow:sizeof row bytesPerImage:sizeof row];
    return texture;
}
enum { kRowBytes = 256 };
static id<MTLBuffer> newCopy(id<MTLCommandBuffer> commands, id<MTLTexture> texture, unsigned slice, unsigned rows) {
    id<MTLBuffer> copied = [texture.device newBufferWithLength:kRowBytes * rows options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> copy = [commands blitCommandEncoder];
    [copy copyFromTexture:texture sourceSlice:slice sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kPatches, rows, 1)
        toBuffer:copied destinationOffset:0 destinationBytesPerRow:kRowBytes destinationBytesPerImage:kRowBytes * rows];
    [copy endEncoding];
    return copied;
}
static NSString *faultOf(id<MTLCommandQueue> queue, Way way) {
    id<MTLDevice> device = queue.device;
    NSError *error = nil;
    id<MTLRenderPipelineState> pipeline = build(device, way, &error);
    if (!pipeline) return [@"doesn't build: " stringByAppendingString:error.localizedDescription];
    if (getenv("BUILD_ONLY")) return nil;

    NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
    for (int k = 0; k < kTextures; k++) [textures addObject:newTexture(device, 1, MTLPixelFormatR32Uint, MTLTextureUsageShaderWrite)];
    [textures addObject:newTexture(device, 1, MTLPixelFormatR32Uint, MTLTextureUsageShaderRead)];
    id<MTLBuffer> buffer = [device newBufferWithLength:kPatches * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *t = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kPatches resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderWrite];
    [textures addObject:[buffer newTextureWithDescriptor:t offset:0 bytesPerRow:kPatches * sizeof(uint32_t)]];
    [textures addObject:newTexture(device, 2, MTLPixelFormatR32Uint, MTLTextureUsageShaderWrite)];
    [textures addObject:newTexture(device, 1, MTLPixelFormatR32Float, MTLTextureUsageShaderWrite)];

    MTLTextureDescriptor *c = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kPatches height:1 mipmapped:NO];
    c.usage = MTLTextureUsageRenderTarget, c.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:c], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    static const uint16_t kOnes[6] = {0x3c00, 0x3c00, 0x3c00, 0x3c00, 0x3c00, 0x3c00};  // MTLQuadTessellationFactorsHalf: one quad for each patch
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    [e setTessellationFactorBuffer:[device newBufferWithBytes:kOnes length:sizeof kOnes options:MTLResourceStorageModeShared] offset:0 instanceStride:0];
    [textures enumerateObjectsUsingBlock:^(id<MTLTexture> texture, NSUInteger k, BOOL *stop) { [e setVertexTexture:texture atIndex:k]; }];
    [e drawPatches:kCorners patchStart:0 patchCount:kPatches patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
    [e endEncoding];
    const BOOL isBuffer = way.written == kBufferTexture;
    id<MTLBuffer> pixels = newCopy(commands, pass.colorAttachments[0].texture, 0, 1);
    id<MTLBuffer> written = isBuffer ? buffer : newCopy(commands, textures[way.written], way.written == kSlices, kRows);
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.error) return commands.error.localizedDescription;

    const uint32_t *drawn = pixels.contents;
    for (uint32_t i = 0; i < kPatches; i++) if (drawn[i] != i + 1) return [NSString stringWithFormat:@"pixel %u is %u, not %u", i, drawn[i], i + 1];
    unsigned wrong = 0;
    NSString *first = nil;
    for (uint32_t row = 0; row < (isBuffer ? 1 : kRows); row++)
        for (uint32_t i = 0; i < kPatches; i++) {
            const uint32_t *place = (const uint32_t *)((const char *)written.contents + row * kRowBytes) + i, value = way.written == kFloats ? (uint32_t)*(const float *)place : *place;
            if (value != way.expected(i, row) && !wrong++) first = [NSString stringWithFormat:@"%u, %u is %u, not %u", i, row, value, way.expected(i, row)];
        }
    return wrong ? [NSString stringWithFormat:@"%u texels wrong, %@", wrong, first] : nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(kBug, "no such GPU");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        enum { kCount = sizeof kWays / sizeof *kWays };
        const char *only = getenv("ONLY");
        unsigned faults = 0;
        NSString *first = nil;
        for (unsigned w = 0; w < kCount; w++) @autoreleasepool {
            NSString *fault = only && atoi(only) != w ? nil : faultOf(queue, kWays[w]);
            if (!fault) continue;
            if (getenv("SHOW")) printf("%s: %s\n", kWays[w].name, fault.UTF8String);
            if (!faults++) first = [NSString stringWithFormat:@"%s: %@", kWays[w].name, fault];
        }
        if (faults) return FAIL(kBug, "%s: %u of %d functions wrong, first %s", device.name.UTF8String, faults, kCount, first.UTF8String);
        return PASS(kBug, "%s: %d tessellated functions wrote to their textures", device.name.UTF8String, kCount);
    }
}
