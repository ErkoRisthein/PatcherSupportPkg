// i116-intel-short-integer-samples: samples from short and ushort textures lost their texel offset, and with gradients in a kernel they
// crashed the compiler service: i04's and i08's rewrites looked for 32-bit results only.
// Fix: IntelTextureAtomics INTEL_INTEGER_OFFSET_FIX, INTEL_KERNEL_GRADIENT_FIX. Checks: offsets, levels and gradients on 2D, 2D-array and
// 3D textures, in a kernel and in a fragment function (int as the control). Argument: GPU name.
#import "repro.h"

static NSString *const kSamples = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "static float sampled(int which, texture2d<T> flat, texture2d_array<T> layered, texture3d<T> volume, sampler s) {\n"
    "    const float2 middle = 2.5 / 8.0; const float3 deep = float3(middle, 0.25);\n"
    "    const float2 half2 = float2(0.25, 0); const float3 half3 = float3(0.25, 0, 0);\n"
    "    switch (which) {\n"
    "        case 0: return flat.sample(s, middle, level(0), int2(1, 0)).x;\n"
    "        case 1: return flat.sample(s, middle, level(1), int2(1, 1)).x;\n"
    "        case 2: return layered.sample(s, middle, 1, level(0), int2(-2, 1)).x;\n"
    "        case 3: return volume.sample(s, deep, level(0), int3(1, 1, 1)).x;\n"
    "        case 4: return flat.sample(s, middle, gradient2d(half2, half2.yx)).x;\n"
    "        case 5: return flat.sample(s, middle, gradient2d(half2, half2.yx), int2(1, 1)).x;\n"
    "        case 6: return layered.sample(s, middle, 1, gradient2d(float2(0), float2(0)), int2(1, 2)).x;\n"
    "        default: return volume.sample(s, deep, gradient3d(half3 * 0, half3 * 0), int3(-1, 1, 1)).x;\n"
    "    }\n"
    "}\n"
    "kernel void k(texture2d<T> flat [[texture(0)]], texture2d_array<T> layered [[texture(1)]], texture3d<T> volume [[texture(2)]],\n"
    "              sampler s [[sampler(0)]], device float *out [[buffer(0)]], uint id [[thread_position_in_grid]]) {\n"
    "    out[id] = sampled(id, flat, layered, volume, s);\n"
    "}\n"
    "vertex float4 v(uint id [[vertex_id]]) { float2 p = float2((id << 1) & 2, id & 2); return float4(p * 2 - 1, 0, 1); }\n"
    "fragment float4 f(texture2d<T> flat [[texture(0)]], texture2d_array<T> layered [[texture(1)]], texture3d<T> volume [[texture(2)]],\n"
    "                  sampler s [[sampler(0)]], float4 position [[position]]) {\n"
    "    return sampled(int(position.x), flat, layered, volume, s);\n"
    "}\n";
enum { kSampleCount = 8 };
static const char *const kNames[kSampleCount] = {"2D, level 0, +(1,0)", "2D, level 1, +(1,1)", "2D array, layer 1, +(-2,1)", "3D, +(1,1,1)",
                                                 "2D, level 1 by gradients", "2D, level 1 by gradients, +(1,1)",
                                                 "2D array, layer 1, gradients, +(1,2)", "3D, gradients, +(-1,1,1)"};
// a texel is 1000 * level + 100 * layer or slice + 10 * y + x
static const float kWant[kSampleCount] = {23, 1022, 130, 133, 1011, 1022, 143, 131};

static short texelValue(NSUInteger level, NSUInteger slice, NSUInteger y, NSUInteger x) { return (short)(1000 * level + 100 * slice + 10 * y + x); }

static id<MTLTexture> filledTexture(id<MTLDevice> device, MTLTextureType type, MTLPixelFormat format, bool isMipmapped) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:8 height:8 mipmapped:isMipmapped];
    descriptor.usage = MTLTextureUsageShaderRead;
    descriptor.storageMode = MTLStorageModeManaged;
    descriptor.textureType = type;
    if (type == MTLTextureType2DArray) descriptor.arrayLength = 2;
    if (type == MTLTextureType3D) descriptor.depth = 2;
    id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
    const bool isInt = format == MTLPixelFormatR32Sint;
    const NSUInteger sliceCount = type == MTLTextureType2D ? 1 : 2, texelSize = isInt ? 4 : 2;
    for (NSUInteger level = 0; level < texture.mipmapLevelCount; level++) {
        const NSUInteger size = 8 >> level;
        for (NSUInteger slice = 0; slice < sliceCount; slice++) {
            int32_t ints[64];
            int16_t shorts[64];
            for (NSUInteger i = 0; i < size * size; i++) ints[i] = shorts[i] = texelValue(level, slice, i / size, i % size);
            const bool isVolume = type == MTLTextureType3D;
            [texture replaceRegion:MTLRegionMake3D(0, 0, isVolume ? slice : 0, size, size, 1) mipmapLevel:level slice:isVolume ? 0 : slice
                         withBytes:isInt ? (void *)ints : (void *)shorts bytesPerRow:texelSize * size bytesPerImage:texelSize * size * size];
        }
    }
    return texture;
}

static NSString *failureWithType(id<MTLDevice> device, NSString *type, MTLPixelFormat format) {
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.preprocessorMacros = @{@"T": type};
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:[kSamples stringByAppendingString:reproUniqueComment()] options:options error:&error];
    if (!library) return [NSString stringWithFormat:@"%@: no library: %@", type, error.localizedDescription];
    id<MTLComputePipelineState> compute = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:&error];
    if (!compute) return [NSString stringWithFormat:@"%@: the kernel doesn't compile: %@", type, error.localizedDescription];
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:@"v"];
    descriptor.fragmentFunction = [library newFunctionWithName:@"f"];
    descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> render = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (!render) return [NSString stringWithFormat:@"%@: the fragment function doesn't compile: %@", type, error.localizedDescription];

    MTLSamplerDescriptor *nearest = [MTLSamplerDescriptor new];
    nearest.mipFilter = MTLSamplerMipFilterNearest;
    id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:nearest];
    id<MTLTexture> textures[3] = {filledTexture(device, MTLTextureType2D, format, true), filledTexture(device, MTLTextureType2DArray, format, false),
                                  filledTexture(device, MTLTextureType3D, format, false)};
    id<MTLBuffer> fromKernel = [device newBufferWithLength:kSampleCount * sizeof(float) options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *row = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:kSampleCount height:1 mipmapped:NO];
    row.usage = MTLTextureUsageRenderTarget;
    row.storageMode = MTLStorageModeManaged;
    id<MTLTexture> target = [device newTextureWithDescriptor:row];

    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> dispatch = [commands computeCommandEncoder];
    [dispatch setComputePipelineState:compute];
    [dispatch setTextures:textures withRange:NSMakeRange(0, 3)];
    [dispatch setSamplerState:sampler atIndex:0];
    [dispatch setBuffer:fromKernel offset:0 atIndex:0];
    [dispatch dispatchThreads:MTLSizeMake(kSampleCount, 1, 1) threadsPerThreadgroup:MTLSizeMake(kSampleCount, 1, 1)];
    [dispatch endEncoding];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> draw = [commands renderCommandEncoderWithDescriptor:pass];
    [draw setRenderPipelineState:render];
    [draw setFragmentTextures:textures withRange:NSMakeRange(0, 3)];
    [draw setFragmentSamplerState:sampler atIndex:0];
    [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [draw endEncoding];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit synchronizeResource:target];
    [blit endEncoding];
    if (!reproRun(commands)) return [type stringByAppendingString:@": command buffer failed"];

    float pixels[kSampleCount][4];
    [target getBytes:pixels bytesPerRow:sizeof pixels fromRegion:MTLRegionMake2D(0, 0, kSampleCount, 1) mipmapLevel:0];
    for (int i = 0; i < kSampleCount; i++) {
        const float inKernel = ((float *)fromKernel.contents)[i], inFragment = pixels[i][0];
        if (inKernel != kWant[i]) return [NSString stringWithFormat:@"%@, kernel, %s: read %g, want %g", type, kNames[i], inKernel, kWant[i]];
        if (inFragment != kWant[i]) return [NSString stringWithFormat:@"%@, fragment, %s: read %g, want %g", type, kNames[i], inFragment, kWant[i]];
    }
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i116-intel-short-integer-samples";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        NSString *failure = failureWithType(device, @"int", MTLPixelFormatR32Sint) ?: failureWithType(device, @"short", MTLPixelFormatR16Sint)
                                ?: failureWithType(device, @"ushort", MTLPixelFormatR16Uint);
        if (failure) return FAIL(bug, "%s: %s", device.name.UTF8String, failure.UTF8String);
        return PASS(bug, "%s: offsets, levels and gradients right on int, short and ushort textures", device.name.UTF8String);
    }
}
