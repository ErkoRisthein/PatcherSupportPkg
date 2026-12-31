// i130-intel-atomics-of-array-elements: kernels and fragment functions with texture atomics on elements of an array of textures didn't build ("undefined reference to
// air_atomic_fetch_add_explicit_texture_2d..."): only textures that are arguments of their own had them.
// Checks: adds, maxima, exchanges and compare-exchanges on fixed and picked elements of arrays of 2D textures and 2D arrays, also in branches: what the
// texels hold after them, and that the values from before are all different. Fix: IntelTextureAtomics. Argument: GPU name.
#import "repro.h"

enum { kElements = 3, kLayers = 2, kThreads = 1536, kWidth = 48, kFirstSlot = 2 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "typedef array<texture2d<uint, access::read_write>, 3> Flat;\n"
    "typedef array<texture2d_array<int, access::read_write>, 3> Layered;\n"
    "kernel void fixedElement(Flat flat [[texture(2)]], device uint *old [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
    "  old[i] = i % 3 == 0 ? flat[0].atomic_fetch_add(uint2(0), 1u).x : i % 3 == 1 ? flat[1].atomic_fetch_add(uint2(0), 1u).x : flat[2].atomic_fetch_add(uint2(0), 1u).x;\n"
    "}\n"
    "kernel void pickedElement(Flat flat [[texture(2)]], device uint *old [[buffer(0)]], uint i [[thread_position_in_grid]]) { old[i] = flat[i % 3].atomic_fetch_add(uint2(0), 1u).x; }\n"
    "kernel void pickedMaximum(Flat flat [[texture(2)]], device uint *old [[buffer(0)]], uint i [[thread_position_in_grid]]) { flat[i % 3].atomic_fetch_max(uint2(1, 0), i); old[i] = i; }\n"
    "kernel void pickedExchange(Flat flat [[texture(2)]], device uint *old [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
    "  uint4 expected = uint4(7);\n"
    "  old[i] = flat[i % 3].atomic_compare_exchange_weak(uint2(0, 1), &expected, uint4(i + 100)) ? 7 : expected.x;\n"
    "}\n"
    "kernel void pickedLayer(Layered layered [[texture(2)]], device uint *old [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
    "  old[i] = i & 1 ? layered[i / 2 % 3].atomic_fetch_sub(uint2(1), i / 6 % 2, 1).x : 0;\n"
    "}\n"
    "vertex float4 corner(uint i [[vertex_id]]) { return float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1); }\n"
    "fragment float4 pixelsElement(float4 at [[position]], Flat flat [[texture(2)]], device uint *old [[buffer(0)]]) {\n"
    "  const uint i = uint(at.y) * 48 + uint(at.x);\n"
    "  old[i] = flat[i % 3].atomic_fetch_add(uint2(0), 1u).x;\n"
    "  return 1;\n"
    "}\n";

static id<MTLDevice> device;
static id<MTLTexture> textureOf(MTLPixelFormat format, NSUInteger layers, uint32_t value) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:2 height:2 mipmapped:NO];
    if (layers) d.textureType = MTLTextureType2DArray, d.arrayLength = layers;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, d.storageMode = MTLStorageModeManaged;
    if (@available(macOS 14.0, *)) d.usage |= MTLTextureUsageShaderAtomic;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    const uint32_t texels[4] = {value, value, value, value};
    for (NSUInteger layer = 0; layer < MAX(layers, 1u); layer++)
        [texture replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 slice:layer withBytes:texels bytesPerRow:8 bytesPerImage:16];
    return texture;
}
static uint32_t texelOf(id<MTLTexture> texture, NSUInteger layer, NSUInteger x, NSUInteger y) {
    uint32_t texel;
    [texture getBytes:&texel bytesPerRow:4 bytesPerImage:4 fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0 slice:layer];
    return texel;
}
static void compute(id<MTLCommandBuffer> commands, id<MTLComputePipelineState> pipeline, NSArray<id<MTLTexture>> *textures, id<MTLBuffer> old) {
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    for (NSUInteger i = 0; i < kElements; i++) [encoder setTexture:textures[i] atIndex:kFirstSlot + i];
    [encoder setBuffer:old offset:0 atIndex:0];
    [encoder dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    [encoder endEncoding];
}
static void draw(id<MTLCommandBuffer> commands, id<MTLRenderPipelineState> pipeline, NSArray<id<MTLTexture>> *textures, id<MTLBuffer> old) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kWidth height:kThreads / kWidth mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:d];
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    for (NSUInteger i = 0; i < kElements; i++) [encoder setFragmentTexture:textures[i] atIndex:kFirstSlot + i];
    [encoder setFragmentBuffer:old offset:0 atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
static id pipelineOf(id<MTLLibrary> library, NSString *name, NSError **error) {
    id<MTLFunction> function = [library newFunctionWithName:name];
    if (function.functionType == MTLFunctionTypeKernel) return [device newComputePipelineStateWithFunction:function error:error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"corner"], d.fragmentFunction = function;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return [device newRenderPipelineStateWithDescriptor:d error:error];
}
static NSArray<id<MTLTexture>> *run(id pipeline, id<MTLBuffer> old, BOOL layered, uint32_t value) {
    NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
    for (NSUInteger i = 0; i < kElements; i++) [textures addObject:textureOf(layered ? MTLPixelFormatR32Sint : MTLPixelFormatR32Uint, layered ? kLayers : 0, value)];
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    if ([pipeline conformsToProtocol:@protocol(MTLRenderPipelineState)]) draw(commands, pipeline, textures, old);
    else compute(commands, pipeline, textures, old);
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (id<MTLTexture> texture in textures) [blit synchronizeResource:texture];
    [blit endEncoding];
    reproRun(commands);
    return textures;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i130-intel-atomics-of-array-elements";
        device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        NSError *error = nil;
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion3_1;
        id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:options error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
        id<MTLBuffer> old = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
        const uint32_t *before = old.contents;
        for (NSString *name in @[@"fixedElement", @"pickedElement", @"pickedMaximum", @"pickedExchange", @"pickedLayer", @"pixelsElement"]) {
            id pipeline = pipelineOf(library, name, &error);
            if (!pipeline) return FAIL(bug, "%s: %s: %s", device.name.UTF8String, name.UTF8String, error.localizedDescription.UTF8String);
            const BOOL adds = [name hasSuffix:@"Element"], isMaximum = [name isEqual:@"pickedMaximum"], isExchange = [name isEqual:@"pickedExchange"], isLayered = [name isEqual:@"pickedLayer"];
            NSArray<id<MTLTexture>> *textures = run(pipeline, old, isLayered, isExchange ? 7 : isLayered ? 1000 : 0);
            uint32_t exchanged[kElements] = {0};
            NSMutableSet *values = [NSMutableSet set];
            for (uint32_t i = 0; i < kThreads; i++) {
                if (isExchange && before[i] == 7) exchanged[i % 3]++;
                if (adds) [values addObject:@(before[i] * 3 + i % 3)];
                if (isLayered && i & 1) [values addObject:@(before[i] * 6 + i / 2 % 3 * 2 + i / 6 % 2)];
            }
            if ((adds && values.count != kThreads) || (isLayered && values.count != kThreads / 2))
                return FAIL(bug, "%s: %s: only %lu different values from before", device.name.UTF8String, name.UTF8String, values.count);
            for (uint32_t e = 0; e < kElements; e++) {
                const uint32_t got = isExchange ? texelOf(textures[e], 0, 0, 1) : isMaximum ? texelOf(textures[e], 0, 1, 0) : isLayered ? 0 : texelOf(textures[e], 0, 0, 0);
                if (adds && got != kThreads / 3) return FAIL(bug, "%s: %s: element %u counts %u of %u", device.name.UTF8String, name.UTF8String, e, got, kThreads / 3);
                if (isMaximum && got != kThreads - 3 + e) return FAIL(bug, "%s: %s: element %u has %u, not %u", device.name.UTF8String, name.UTF8String, e, got, kThreads - 3 + e);
                if (isExchange && (exchanged[e] != 1 || got < 100 || (got - 100) % 3 != e))
                    return FAIL(bug, "%s: %s: element %u has %u after %u exchanges", device.name.UTF8String, name.UTF8String, e, got, exchanged[e]);
                for (uint32_t layer = 0; isLayered && layer < kLayers; layer++)
                    if (texelOf(textures[e], layer, 1, 1) != 1000 - kThreads / 12)
                        return FAIL(bug, "%s: %s: element %u, layer %u has %u, not %u", device.name.UTF8String, name.UTF8String, e, layer, texelOf(textures[e], layer, 1, 1), 1000 - kThreads / 12);
            }
        }
        return PASS(bug, "%s: atomics on fixed and picked elements of arrays of textures right", device.name.UTF8String);
    }
}
