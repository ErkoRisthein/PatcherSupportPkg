// i133-intel-constant-vectors: where a vertex function stores a vector of constants in a buffer, only its first number got there on Ivy Bridge: uint4(5, 6, 7, 8)
// came as 5, 0, 0, 0. A writable texture was written and read in row 0 of layer 0 where the place is a constant. Floats that fit iCBE's short form were right.
// Checks: stores of 2, 3 and 4 numbers of several types at fixed, constant and own places, a long, a struct, stores in a branch; writes and reads at
// constant places of 2D textures and arrays; a function without inputs, one with attributes and one after tessellation. Fix: IntelTextureAtomics.
// These last three run on the HD 4000 only with I133_ANY_GPU=1: without the fixes one of them hung its GPU. Argument: GPU name.
#import "repro.h"

enum { kVertices = 3, kWords = 64, kNothing = 0xAAAAAAAA };
typedef struct { const char *name, *body; uint32_t stride, count, words[4]; BOOL once, odd; } Store;  // once: at one place, the third; odd: by vertex 1 alone
static const Store kStores[] = {
    {"each4", "o[i] = uint4(5, 6, 7, 8);", 4, 4, {5, 6, 7, 8}},
    {"fixed4", "o[2] = uint4(5, 6, 7, 8);", 4, 4, {5, 6, 7, 8}, .once = YES},
    {"constant4", "o[two] = uint4(5, 6, 7, 8);", 4, 4, {5, 6, 7, 8}, .once = YES},
    {"branch4", "if (i & 1) o[i] = uint4(5, 6, 7, 8);", 4, 4, {5, 6, 7, 8}, .odd = YES},
    {"last4", "o[i] = uint4(0, 0, 0, 1);", 4, 4, {0, 0, 0, 1}},
    {"same4", "o[i] = uint4(9);", 4, 4, {9, 9, 9, 9}},
    {"large4", "o[i] = uint4(70001, 70002, 70003, 70004);", 4, 4, {70001, 70002, 70003, 70004}},
    {"negative4", "((device int4 *)o)[i] = int4(-1, 2, -3, 4);", 4, 4, {-1u, 2, -3u, 4}},
    {"floats4", "((device float4 *)o)[i] = float4(1, 2, 3, 4);", 4, 4, {0x3F800000, 0x40000000, 0x40400000, 0x40800000}},
    {"fractions4", "((device float4 *)o)[i] = float4(0.1, 0.2, 0.3, 0.7);", 4, 4, {0x3DCCCCCD, 0x3E4CCCCD, 0x3E99999A, 0x3F333333}},
    {"each3", "((device packed_uint3 *)o)[i] = packed_uint3(5, 6, 7);", 3, 3, {5, 6, 7}},
    {"each2", "((device uint2 *)o)[i] = uint2(5, 6);", 2, 2, {5, 6}},
    {"shorts4", "((device ushort4 *)o)[i] = ushort4(5, 6, 7, 8);", 2, 2, {0x60005, 0x80007}},
    {"long1", "((device ulong *)o)[i] = 0x500000006ul;", 2, 2, {6, 5}},
    {"pair", "((device Pair *)o)[i] = Pair{uint2(5, 6), uint2(7, 8)};", 4, 4, {5, 6, 7, 8}},
    {"written", "flat.write(uint4(5, 6, 7, 8), uint2(3, 2)); o[i] = 1;", 4, 4, {1, 1, 1, 1}},
    {"writtenLayer", "layered.write(uint4(5, 6, 7, 8), uint2(3, 2), 1); o[i] = 1;", 4, 4, {1, 1, 1, 1}},
    {"read", "o[i] = flat.read(uint2(1, 3));", 4, 4, {131, 132, 133, 134}},
};
static NSString *const kHead = @"#include <metal_stdlib>\nusing namespace metal;\nstruct Pair { uint2 a, b; };\nstruct In { float4 a [[attribute(0)]]; };\n"
    "struct Out { float4 at [[position]]; float size [[point_size]]; };\nstruct Patch { float4 at [[position]]; };\nfragment float4 white() { return 1; }\n"
    "vertex void withoutInputs(device uint4 *o [[buffer(0)]]) { o[2] = uint4(5, 6, 7, 8); }\n"
    "vertex void withAttributes(In in [[stage_in]], device uint4 *o [[buffer(0)]]) { o[uint(in.a.x)] = uint4(5, 6, 7, 8); }\n"
    "[[patch(triangle, 3)]] vertex Patch afterTessellation(uint patch [[patch_id]], device uint4 *o [[buffer(0)]]) { o[patch] = uint4(5, 6, 7, 8); return {float4(0, 0, 0, 1)}; }\n";

static id<MTLDevice> device;
static id<MTLLibrary> library;
static id<MTLBuffer> out;
static id<MTLTexture> flat, layered;

static NSString *source(void) {
    NSMutableString *text = [NSMutableString stringWithString:kHead];
    for (size_t k = 0; k < sizeof kStores / sizeof *kStores; k++)
        [text appendFormat:@"vertex Out %s(uint i [[vertex_id]], device uint4 *o [[buffer(0)]], constant uint &two [[buffer(1)]], texture2d<uint, access::read_write> flat [[texture(0)]], "
                            "texture2d_array<uint, access::write> layered [[texture(1)]]) { %s return {float4(0, 0, 0, 1), 1}; }\n", kStores[k].name, kStores[k].body];
    return text;
}
static id<MTLTexture> textureOf(NSUInteger layers) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Uint width:4 height:4 mipmapped:NO];
    if (layers > 1) d.textureType = MTLTextureType2DArray, d.arrayLength = layers;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, d.storageMode = MTLStorageModeManaged;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    uint32_t texels[64];
    for (uint32_t n = 0; n < 64; n++) texels[n] = 100 * (n / 16 == 3 && n / 4 % 4 == 1) + 10 * (n / 16) + n % 4 + 1;
    for (NSUInteger layer = 0; layer < layers; layer++) [texture replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 slice:layer withBytes:texels bytesPerRow:64 bytesPerImage:256];
    return texture;
}
static void run(NSString *name) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    const BOOL isPatch = [name isEqual:@"afterTessellation"], isVoid = [name hasPrefix:@"with"];
    d.vertexFunction = [library newFunctionWithName:name], d.fragmentFunction = isVoid ? nil : [library newFunctionWithName:@"white"];
    d.rasterizationEnabled = !isVoid, d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    d.vertexDescriptor.attributes[0].format = MTLVertexFormatFloat4, d.vertexDescriptor.attributes[0].bufferIndex = 2, d.vertexDescriptor.layouts[2].stride = 16;
    if (isPatch) d.vertexDescriptor = nil, d.maxTessellationFactor = 1;
    NSError *error = nil;
    id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:d error:&error];
    memset(out.contents, 0xAA, out.length);
    flat = textureOf(1), layered = textureOf(2);
    if (!pipeline) return;
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    static const uint32_t kTwo = 2;
    static const float kPlaces[kVertices][4] = {{0}, {1}, {2}};
    static const uint16_t kFactors[kVertices][4] = {{0x3C00, 0x3C00, 0x3C00, 0x3C00}, {0x3C00, 0x3C00, 0x3C00, 0x3C00}, {0x3C00, 0x3C00, 0x3C00, 0x3C00}};
    [encoder setRenderPipelineState:pipeline];
    [encoder setVertexBuffer:out offset:0 atIndex:0], [encoder setVertexBytes:&kTwo length:4 atIndex:1], [encoder setVertexBytes:kPlaces length:sizeof kPlaces atIndex:2];
    [encoder setVertexTexture:flat atIndex:0], [encoder setVertexTexture:layered atIndex:1];
    if (isPatch) {
        [encoder setTessellationFactorBuffer:[device newBufferWithBytes:kFactors length:sizeof kFactors options:MTLResourceStorageModeShared] offset:0 instanceStride:0];
        [encoder drawPatches:3 patchStart:0 patchCount:kVertices patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
    } else {
        [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kVertices];
    }
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit synchronizeResource:flat], [blit synchronizeResource:layered];
    [blit endEncoding];
    reproRun(commands);
}
static NSString *wrongWords(const Store *store) {
    const uint32_t *found = out.contents;
    for (uint32_t w = 0; w < kWords; w++) {
        const uint32_t place = w / store->stride, part = w % store->stride;
        const BOOL isStored = place < kVertices && part < store->count && (!store->once || place == 2) && (!store->odd || place == 1);
        const uint32_t want = isStored ? store->words[part] : kNothing;
        if (found[w] != want) return [NSString stringWithFormat:@"%s: word %u is 0x%x, not 0x%x", store->name, w, found[w], want];
    }
    return nil;
}
static NSString *wrongWrite(const char *name, id<MTLTexture> texture, NSUInteger layer) {
    uint32_t texel[4];
    [texture getBytes:texel bytesPerRow:64 bytesPerImage:256 fromRegion:MTLRegionMake2D(3, 2, 1, 1) mipmapLevel:0 slice:layer];
    if (texel[0] == 5 && texel[1] == 6 && texel[2] == 7 && texel[3] == 8) return nil;
    return [NSString stringWithFormat:@"%s: the texel at (3,2) is %u, %u, %u, %u", name, texel[0], texel[1], texel[2], texel[3]];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i133-intel-constant-vectors";
        device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        NSError *error = nil;
        library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source()] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
        out = [device newBufferWithLength:kWords * 4 options:MTLResourceStorageModeShared];
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        uint32_t ways = 0;
        for (size_t k = 0; k < sizeof kStores / sizeof *kStores; k++, ways++) {
            const Store *store = &kStores[k];
            run(@(store->name));
            NSString *fault = wrongWords(store);
            if (!fault && !strcmp(store->name, "written")) fault = wrongWrite(store->name, flat, 0);
            if (!fault && !strcmp(store->name, "writtenLayer")) fault = wrongWrite(store->name, layered, 1);
            if (fault) [faults addObject:fault];
        }
        static const Store kOthers[] = {{"withoutInputs", "", 4, 4, {5, 6, 7, 8}, .once = YES}, {"withAttributes", "", 4, 4, {5, 6, 7, 8}}, {"afterTessellation", "", 4, 4, {5, 6, 7, 8}}};
        const BOOL runsOthers = ![device.name containsString:@"HD Graphics 4000"] || getenv("I133_ANY_GPU");
        for (size_t k = 0; runsOthers && k < sizeof kOthers / sizeof *kOthers; k++, ways++) {
            run(@(kOthers[k].name));
            NSString *fault = wrongWords(&kOthers[k]);
            if (fault) [faults addObject:fault];
        }
        if (faults.count) return FAIL(bug, "%s: %lu of %u ways wrong, first %s", device.name.UTF8String, faults.count, ways, faults[0].UTF8String);
        return PASS(bug, "%s: %u ways to store, write and read with vectors of constants right", device.name.UTF8String, ways);
    }
}
