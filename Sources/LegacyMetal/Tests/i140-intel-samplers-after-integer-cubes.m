// i140-intel-samplers-after-integer-cubes: on Haswell and Ivy Bridge, a sampler that a kernel used with a cube of integers was changed for good: with a border
// or clamping to zero, it clamped to the edge in all later passes. The driver changes it for the cube's sake, but in the app's sampler object.
// Checks: a kernel and a draw sample inside and outside of 2D textures before and after such a kernel. Fix: LegacyMetalCompat (IntelSamplers.m).
// Argument: GPU name.
#import "repro.h"

enum { kSide = 4, kPlaces = 4 };
static const float kBackground = 0.75;
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "constant float2 kPlaces[] = {float2(0.5, 0.5), float2(1.5, 0.5), float2(0.5, -0.5), float2(-0.5, 1.5)};\n"
    "kernel void samplesCube(texturecube<uint> t [[texture(0)]], sampler s [[sampler(0)]], device uint *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
    "    out[i] = t.sample(s, float3(1, 0.3, 0.3), level(0)).x; }\n"
    "kernel void samples(texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], device float *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
    "    out[i] = t.sample(s, kPlaces[i], level(0)).x; }\n"
    "struct Corner { float4 at [[position]]; };\n"
    "vertex Corner covers(uint i [[vertex_id]]) { return {float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1)}; }\n"
    "fragment float4 draws(Corner in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return t.sample(s, kPlaces[uint(in.at.x)], level(0)).x; }\n";

typedef struct { const char *name; MTLSamplerAddressMode mode; MTLSamplerBorderColor border; float inside, outside; } Way;  // inside: the texture's color
static const Way kWays[] = {
    {"clamping to zero", MTLSamplerAddressModeClampToZero, MTLSamplerBorderColorTransparentBlack, 1, 0},
    {"with a white border", MTLSamplerAddressModeClampToBorderColor, MTLSamplerBorderColorOpaqueWhite, 0, 1},
    {"with a black border", MTLSamplerAddressModeClampToBorderColor, MTLSamplerBorderColorTransparentBlack, 1, 0},
    {"clamping to the edge", MTLSamplerAddressModeClampToEdge, MTLSamplerBorderColorTransparentBlack, 0, 0},
    {"repeating", MTLSamplerAddressModeRepeat, MTLSamplerBorderColorTransparentBlack, 0, 0},
};
static const MTLPixelFormat kFormats[] = {MTLPixelFormatR32Float, MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm};

typedef struct { id<MTLCommandQueue> queue; id<MTLComputePipelineState> samplesCube, samples; id<MTLRenderPipelineState> draws; id<MTLTexture> cube; } Tools;

static id<MTLTexture> filled(id<MTLDevice> device, MTLPixelFormat format, float value) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kSide height:kSide mipmapped:NO];
    d.storageMode = MTLStorageModeManaged;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    uint32_t texels[kSide * kSide];
    for (int i = 0; i < kSide * kSide; i++) {
        if (format == MTLPixelFormatR32Float) memcpy(&texels[i], &value, sizeof value);
        else texels[i] = value ? UINT32_MAX : 0;
    }
    [texture replaceRegion:MTLRegionMake2D(0, 0, kSide, kSide) mipmapLevel:0 withBytes:texels bytesPerRow:kSide * 4];
    return texture;
}
static id<MTLBuffer> dispatch(const Tools *tools, id<MTLComputePipelineState> kernel, id<MTLTexture> texture, id<MTLSamplerState> sampler) {
    id<MTLBuffer> out = [kernel.device newBufferWithLength:kPlaces * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [tools->queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
    [e setComputePipelineState:kernel];
    [e setTexture:texture atIndex:0];
    [e setSamplerState:sampler atIndex:0];
    [e setBuffer:out offset:0 atIndex:0];
    [e dispatchThreads:MTLSizeMake(kPlaces, 1, 1) threadsPerThreadgroup:MTLSizeMake(kPlaces, 1, 1)];
    [e endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    return out;
}
static void draw(const Tools *tools, id<MTLTexture> texture, id<MTLSamplerState> sampler, float *values) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:kPlaces height:1 mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModeManaged;
    id<MTLTexture> target = [texture.device newTextureWithDescriptor:d];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(kBackground, 0, 0, 0);
    id<MTLCommandBuffer> commands = [tools->queue commandBuffer];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:tools->draws];
    [e setFragmentTexture:texture atIndex:0];
    [e setFragmentSamplerState:sampler atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit synchronizeResource:target];
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    [target getBytes:values bytesPerRow:kPlaces * 4 fromRegion:MTLRegionMake2D(0, 0, kPlaces, 1) mipmapLevel:0];
}
static BOOL isRight(const float *values, const Way *way) {
    for (int i = 0; i < kPlaces; i++) if (values[i] != (i == 0 ? way->inside : way->outside)) return NO;
    return YES;
}
static NSString *faultOf(const Tools *tools, const Way *way, MTLPixelFormat format) {
    id<MTLDevice> device = tools->queue.device;
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    d.sAddressMode = d.tAddressMode = d.rAddressMode = way->mode, d.borderColor = way->border;
    id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:d];
    id<MTLTexture> texture = filled(device, format, way->inside);
    for (int after = 0; after < 2; after++) {
        const char *when = after ? "after a cube of integers" : "at first";
        if (after) dispatch(tools, tools->samplesCube, tools->cube, sampler);
        float drawn[kPlaces];
        draw(tools, texture, sampler, drawn);
        if (!isRight(dispatch(tools, tools->samples, texture, sampler).contents, way)) return [NSString stringWithFormat:@"a kernel's sampler %s, %s", way->name, when];
        if (!isRight(drawn, way)) return [NSString stringWithFormat:@"a draw's sampler %s, %s (%g %g %g %g)", way->name, when, drawn[0], drawn[1], drawn[2], drawn[3]];
    }
    return nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i140-intel-samplers-after-integer-cubes";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        const char *name = device.name.UTF8String;
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", name, error.localizedDescription.UTF8String);
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"covers"], d.fragmentFunction = [library newFunctionWithName:@"draws"];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
        MTLTextureDescriptor *cube = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatR32Uint size:kSide mipmapped:NO];
        cube.storageMode = MTLStorageModePrivate;
        const Tools tools = {[device newCommandQueue], [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"samplesCube"] error:&error],
                             [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"samples"] error:&error],
                             [device newRenderPipelineStateWithDescriptor:d error:&error], [device newTextureWithDescriptor:cube]};
        if (!tools.samplesCube || !tools.samples || !tools.draws) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        unsigned checks = 0;
        for (unsigned f = 0; f < sizeof kFormats / sizeof *kFormats; f++) for (unsigned w = 0; w < sizeof kWays / sizeof *kWays; w++) @autoreleasepool {
            NSString *fault = faultOf(&tools, &kWays[w], kFormats[f]);
            checks++;
            if (fault) [faults addObject:[NSString stringWithFormat:@"format %lu: %@", (unsigned long)kFormats[f], fault]];
        }
        if (faults.count) return FAIL(bug, "%s: %lu of %u samplers wrong, first: %s", name, (unsigned long)faults.count, checks, faults[0].UTF8String);
        return PASS(bug, "%s: %u samplers stayed as they were", name, checks);
    }
}
