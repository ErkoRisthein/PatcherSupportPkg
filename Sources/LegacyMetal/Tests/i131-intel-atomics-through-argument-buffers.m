// i131-intel-atomics-through-argument-buffers: texture atomics on textures that a kernel finds in an argument buffer, as MoltenVK's shaders have them.
// Checks: adds on a 2D texture, maxima on a 2D array and compare-exchanges, next to a buffer in the same argument buffer: what the texels hold after them,
// and that the values from before are all different. Fix: IntelTextureAtomics, on Ivy Bridge with its hidden arguments. Argument: GPU name.
#import "repro.h"

enum { kLayers = 3, kThreads = 1536 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Set { texture2d<uint, access::read_write> flat [[id(0)]]; device uint *old [[id(1)]]; texture2d_array<uint, access::read_write> layered [[id(2)]]; };\n"
    "kernel void referred(constant Set &set [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
    "  set.old[i] = set.flat.atomic_fetch_add(uint2(i % 2, 1), 1u).x;\n"
    "  set.layered.atomic_fetch_max(uint2(1, 0), i % 3, i);\n"
    "  uint4 expected = uint4(5);\n"
    "  set.old[1536 + i] = set.layered.atomic_compare_exchange_weak(uint2(0, 1), i % 3, &expected, uint4(i + 100)) ? 1 : 0;\n"
    "}\n";

static id<MTLDevice> device;
static id<MTLTexture> textureOf(NSUInteger layers, uint32_t value) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:2 height:2 mipmapped:NO];
    if (layers) d.textureType = MTLTextureType2DArray, d.arrayLength = layers;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, d.storageMode = MTLStorageModeManaged;
    if (@available(macOS 14.0, *)) d.usage |= MTLTextureUsageShaderAtomic;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    const uint32_t texels[4] = {0, 0, value, value};
    for (NSUInteger layer = 0; layer < MAX(layers, 1u); layer++)
        [texture replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 slice:layer withBytes:texels bytesPerRow:8 bytesPerImage:16];
    return texture;
}
static uint32_t texelOf(id<MTLTexture> texture, NSUInteger layer, NSUInteger x, NSUInteger y) {
    uint32_t texel;
    [texture getBytes:&texel bytesPerRow:4 bytesPerImage:4 fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0 slice:layer];
    return texel;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i131-intel-atomics-through-argument-buffers";
        device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        const char *gpu = device.name.UTF8String;
        NSError *error = nil;
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion3_1;
        id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:options error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", gpu, error.localizedDescription.UTF8String);
        id<MTLFunction> function = [library newFunctionWithName:@"referred"];
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function error:&error];
        if (!pipeline) return FAIL(bug, "%s: pipeline: %s", gpu, error.localizedDescription.UTF8String);
        id<MTLTexture> flat = textureOf(0, 0), layered = textureOf(kLayers, 5);
        id<MTLBuffer> old = [device newBufferWithLength:kThreads * 8 options:MTLResourceStorageModeShared];
        id<MTLArgumentEncoder> arguments = [function newArgumentEncoderWithBufferIndex:0];
        id<MTLBuffer> set = [device newBufferWithLength:arguments.encodedLength options:MTLResourceStorageModeShared];
        [arguments setArgumentBuffer:set offset:0];
        [arguments setTexture:flat atIndex:0], [arguments setBuffer:old offset:0 atIndex:1], [arguments setTexture:layered atIndex:2];
        id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        [encoder setBuffer:set offset:0 atIndex:0];
        [encoder useResource:flat usage:MTLResourceUsageRead | MTLResourceUsageWrite];
        [encoder useResource:layered usage:MTLResourceUsageRead | MTLResourceUsageWrite];
        [encoder useResource:old usage:MTLResourceUsageWrite];
        [encoder dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [encoder endEncoding];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit synchronizeResource:flat], [blit synchronizeResource:layered];
        [blit endEncoding];
        reproRun(commands);
        const uint32_t *before = old.contents;
        NSMutableSet *values = [NSMutableSet set];
        uint32_t exchanges[kLayers] = {0};
        for (uint32_t i = 0; i < kThreads; i++) [values addObject:@(before[i] * 2 + i % 2)], exchanges[i % kLayers] += before[kThreads + i];
        const uint32_t sums[2] = {texelOf(flat, 0, 0, 1), texelOf(flat, 0, 1, 1)};
        if (sums[0] != kThreads / 2 || sums[1] != kThreads / 2 || values.count != kThreads)
            return FAIL(bug, "%s: sums %u and %u of %u, %lu different values from before", gpu, sums[0], sums[1], kThreads / 2, values.count);
        for (uint32_t layer = 0; layer < kLayers; layer++) {
            const uint32_t most = texelOf(layered, layer, 1, 0), exchanged = texelOf(layered, layer, 0, 1);
            if (most != kThreads - 3 + layer) return FAIL(bug, "%s: layer %u: maximum %u, not %u", gpu, layer, most, kThreads - 3 + layer);
            if (exchanges[layer] != 1 || exchanged < 100 || (exchanged - 100) % 3 != layer) return FAIL(bug, "%s: layer %u: %u after %u exchanges", gpu, layer, exchanged, exchanges[layer]);
        }
        return PASS(bug, "%s: atomics on textures in an argument buffer right", gpu);
    }
}
