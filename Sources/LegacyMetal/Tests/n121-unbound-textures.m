// n121-unbound-textures: a function that reads a texture nobody has bound gets 0, and the GPU goes on.
// Metal leaves it open what such a read gives, and apps do it by mistake, or for a texture that a switch in their shader leaves unused. In the Kepler
// driver's table of textures, number 0 stands for "none" and its entry was all zeros, so the GPU read at address 0 and was lost.
// Checks: textures of all kinds, read, sampled and gathered by pixels, vertices and a kernel, never bound, unbound again with nil, and nil in an argument
// buffer; a real texture beside them must keep its value. On a Kepler without the fix this would end in a GPU error, so it SKIPs there, and on all other
// GPUs as well, unless N121_ANY_GPU=1 is set. Argument: GPU name.
#import "repro.h"

enum { kKinds = 9, kWays = 3, kValue = 77 };
static NSString *const kKindTypes[kKinds] = {@"texture1d<float>", @"texture2d<float>", @"texture2d_array<float>", @"texture3d<float>", @"texturecube<float>",
                                             @"depth2d<float>", @"texture2d_ms<float>", @"texture2d<uint>", @"texture_buffer<float>"};
static NSString *const kKindReads[kKinds] = {
    @"t.read(at.x) + t.sample(s, 0.5)",
    @"t.read(at) + t.sample(s, float2(0.5)) + t.sample(s, float2(0.3), level(0)) + t.gather(s, float2(0.5)) + t.read(at, 1)",
    @"t.read(at, 0) + t.sample(s, float2(0.5), 1)",
    @"t.read(uint3(at, 0)) + t.sample(s, float3(0.5))",
    @"t.sample(s, float3(1, 0.1, 0.2))",
    @"float4(t.read(at) + t.sample(s, float2(0.5))) + t.gather(s, float2(0.5)) + t.sample_compare(c, float2(0.5), 0.5)",
    @"t.read(at, 0)",
    @"float4(t.read(at))",
    @"t.read(at.x)"};
static const char *const kKindNames[kKinds] = {"1D", "2D", "2D array", "3D", "cube", "depth", "multisample", "integer", "buffer"};
static const char *const kWayNames[kWays] = {"never bound", "unbound with nil", "nil in an argument buffer"};

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;

// Whether LegacyMetalCompat with item 122 is loaded and it isn't switched off; only asked on a Kepler.
static BOOL hasEmptyTexture(void) {
    static const char kSwitch[] = "LEGACY_METAL_KEPLER_EMPTY_TEXTURE";
    const char *set = getenv(kSwitch);
    if (set && !strcmp(set, "0")) return NO;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        if (!strstr(_dyld_get_image_name(i) ?: "", "LegacyMetalCompat")) continue;
        unsigned long size = 0;
        const uint8_t *strings = getsectiondata((const struct mach_header_64 *)_dyld_get_image_header(i), "__TEXT", "__cstring", &size);
        if (strings && memmem(strings, size, kSwitch, sizeof kSwitch)) return YES;
    }
    return NO;
}
static id<MTLTexture> newTexture(MTLPixelFormat format, uint32_t value) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:4 height:4 mipmapped:NO];
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [dev newTextureWithDescriptor:descriptor];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(value, 0, 0, 0);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
    [cb commit];
    return texture;
}
static NSString *sourceOf(int kind) {
    return [NSString stringWithFormat:
        @"#include <metal_stdlib>\nusing namespace metal;\n"
         "constexpr sampler s(filter::linear, mip_filter::none); constexpr sampler c(compare_func::less);\n"
         "struct Corner { float4 position [[position]]; float4 read [[flat]]; };\n"
         "struct Arguments { %1$@ t [[id(0)]]; };\n"
         "static float4 get(%1$@ t, uint2 at) { return %2$@; }\n"
         "static uint4 result(float4 read, uint real) { return uint4(any(read != 0), real, as_type<uint>(read.x), 1); }\n"
         "vertex Corner plain(uint id [[vertex_id]]) { return {float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1), 0}; }\n"
         "vertex Corner reads(uint id [[vertex_id]], %1$@ t [[texture(0)]]) { return {float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1), get(t, uint2(0))}; }\n"
         "fragment uint4 passes(Corner in [[stage_in]], texture2d<uint> real [[texture(1)]]) { return result(in.read, real.read(uint2(0)).r); }\n"
         "fragment uint4 pixels(Corner in [[stage_in]], %1$@ t [[texture(0)]], texture2d<uint> real [[texture(1)]]) { return result(get(t, uint2(0)), real.read(uint2(1)).r); }\n"
         "kernel void kernels(%1$@ t [[texture(0)]], texture2d<uint> real [[texture(1)]], device uint4 *out [[buffer(0)]]) { *out = result(get(t, uint2(0)), real.read(uint2(1)).r); }\n"
         "#ifdef ARGUMENTS\n"
         "fragment uint4 argument(Corner in [[stage_in]], constant Arguments &a [[buffer(0)]], texture2d<uint> real [[texture(1)]]) {\n"
         "    return result(get(a.t, uint2(0)), real.read(uint2(1)).r); }\n"
         "#endif\n", kKindTypes[kind], kKindReads[kind]];
}
static id<MTLRenderPipelineState> pipeline(id<MTLLibrary> library, NSString *vertexName, NSString *fragmentName, NSError **error) {
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:vertexName];
    descriptor.fragmentFunction = [library newFunctionWithName:fragmentName];
    descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Uint;
    return [dev newRenderPipelineStateWithDescriptor:descriptor error:error];
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n121-unbound-textures";
    if (!(dev = reproDevice(argc, argv, "NVIDIA"))) return SKIP(bug, "no such GPU");
    const char *gpu = dev.name.UTF8String;
    const BOOL isKepler = [dev.name containsString:@"NVIDIA"];
    if (!isKepler && !getenv("N121_ANY_GPU")) return SKIP(bug, "%s: only runs there with N121_ANY_GPU=1", gpu);
    if (isKepler && (reproIsKeplerWithoutFixes(dev) || !hasEmptyTexture())) return SKIP(bug, "%s: would end in a GPU error without item 122", gpu);
    queue = [dev newCommandQueue];
    const BOOL hasArguments = dev.argumentBuffersSupport >= MTLArgumentBuffersTier1;
    id<MTLTexture> real = newTexture(MTLPixelFormatR32Uint, kValue), other = newTexture(MTLPixelFormatRGBA8Unorm, 1);
    int reads = 0;
    for (int kind = 0; kind < kKinds; kind++) @autoreleasepool {
        MTLCompileOptions *options = [MTLCompileOptions new];
        if (hasArguments) options.preprocessorMacros = @{@"ARGUMENTS": @1};
        NSError *error = nil;
        id<MTLLibrary> library = [dev newLibraryWithSource:sourceOf(kind) options:options error:&error];
        if (!library) return FAIL(bug, "%s: %s: %s", gpu, kKindNames[kind], error.localizedDescription.UTF8String);
        id<MTLRenderPipelineState> pixels = pipeline(library, @"plain", @"pixels", &error), vertices = pipeline(library, @"reads", @"passes", &error);
        id<MTLRenderPipelineState> byArgument = hasArguments ? pipeline(library, @"plain", @"argument", &error) : nil;
        id<MTLComputePipelineState> kernel = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"kernels"] error:&error];
        if (!pixels || !vertices || !kernel || (hasArguments && !byArgument)) return FAIL(bug, "%s: %s: %s", gpu, kKindNames[kind], error.localizedDescription.UTF8String);
        for (int way = 0; way < (hasArguments ? kWays : kWays - 1); way++) {
            id<MTLBuffer> out = [dev newBufferWithLength:3 * 256 options:MTLResourceStorageModeShared];
            MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Uint width:1 height:1 mipmapped:NO];
            descriptor.storageMode = MTLStorageModePrivate;
            descriptor.usage = MTLTextureUsageRenderTarget;
            id<MTLTexture> targets[2] = {[dev newTextureWithDescriptor:descriptor], [dev newTextureWithDescriptor:descriptor]};
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            const BOOL isArgument = way == 2, isUnbound = way == 1 && kind == 1;  // only a 2D texture can be bound first
            for (int i = 0; i < (isArgument ? 1 : 2); i++) {
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = targets[i];
                pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
                [encoder setRenderPipelineState:isArgument ? byArgument : i ? vertices : pixels];
                if (isArgument) {
                    id<MTLArgumentEncoder> arguments = [[library newFunctionWithName:@"argument"] newArgumentEncoderWithBufferIndex:0];
                    id<MTLBuffer> buffer = [dev newBufferWithLength:arguments.encodedLength options:MTLResourceStorageModeShared];
                    [arguments setArgumentBuffer:buffer offset:0];
                    [arguments setTexture:nil atIndex:0];
                    [encoder setFragmentBuffer:buffer offset:0 atIndex:0];
                }
                if (isUnbound) [encoder setFragmentTexture:other atIndex:0], [encoder setVertexTexture:other atIndex:0];
                if (way == 1) [encoder setFragmentTexture:nil atIndex:0], [encoder setVertexTexture:nil atIndex:0];
                [encoder setFragmentTexture:real atIndex:1];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [encoder endEncoding];
            }
            if (!isArgument) {
                id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
                [encoder setComputePipelineState:kernel];
                if (isUnbound) [encoder setTexture:other atIndex:0];
                if (way == 1) [encoder setTexture:nil atIndex:0];
                [encoder setTexture:real atIndex:1];
                [encoder setBuffer:out offset:2 * 256 atIndex:0];
                [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                [encoder endEncoding];
            }
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            for (int i = 0; i < (isArgument ? 1 : 2); i++)
                [blit copyFromTexture:targets[i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:out destinationOffset:i * 256
                    destinationBytesPerRow:256 destinationBytesPerImage:256];
            [blit endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            static const char *const kStages[] = {"pixels", "vertices", "a kernel"};
            if (cb.error) return FAIL(bug, "%s: %s texture, %s: GPU error: %s", gpu, kKindNames[kind], kWayNames[way], cb.error.localizedDescription.UTF8String);
            for (int i = 0; i < (isArgument ? 1 : 3); i++) {
                const uint32_t *result = (const uint32_t *)((const char *)out.contents + i * 256);
                if (result[3] != 1 || result[1] != kValue) return FAIL(bug, "%s: %s texture, %s, read by %s: the real texture beside it gave %u, not %d", gpu, kKindNames[kind], kWayNames[way],
                                                                      kStages[i], result[1], kValue);
                if (result[0]) return FAIL(bug, "%s: %s texture, %s, read by %s: %g, not 0", gpu, kKindNames[kind], kWayNames[way], kStages[i], *(const float *)&result[2]);
                reads++;
            }
        }
    }
    return PASS(bug, "%s: textures that aren't bound read as 0 in %d cases (%d kinds of textures), and a real one beside them keeps its value", gpu, reads, kKinds);
}}
