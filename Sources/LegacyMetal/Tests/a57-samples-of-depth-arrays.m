// a57-samples-of-depth-arrays: depth2d_ms_array.read has to return the sample of the layer that it's asked for.
// AMD's compiler took the layer for the sample and read layer 0, so an antialiased shadow or reflection with several layers used the wrong depths.
// Each sample of each layer holds another number. Vertex, fragment and compute functions read them, with 32- and 16-bit coordinates, and some read a color
// array as well, which has the other samples. Argument: GPU name.
#import "repro.h"

enum { kSide = 20, kLayers = 4, kMaxSamples = 8, kColorOffset = 100, kResults = kLayers * kMaxSamples, kScale = 256 };
static const MTLPixelFormat kDepthFormats[] = {MTLPixelFormatDepth32Float, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatDepth16Unorm};
static const char *const kFormatNames[] = {"Depth32Float", "Depth32Float_Stencil8", "Depth16Unorm"};
typedef enum { ReadByKernel, ReadByVertices, ReadByPixels, kStages } Stage;
static const char *const kStageNames[] = {"compute", "vertex", "fragment"};
static const char *const kWays[] = {"wide", "narrow", "withColor", "withColorAfter"};
enum { kWayCount = sizeof kWays / sizeof *kWays };

static id<MTLDevice> dev;
static id<MTLLibrary> library;

static NSString *const kShaders =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "typedef depth2d_ms_array<float> Depths;\ntypedef texture2d_ms_array<float> Colors;\n"
     "constant uint way [[function_constant(0)]];\nconstant bool hasColor = way >= 2;\n"
     "struct Painted { float depth [[depth(any)]]; uint samples [[sample_mask]]; };\n"
     "struct PaintedColor { float color [[color(0)]]; uint samples [[sample_mask]]; };\n"
     "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
     "fragment Painted paint(constant float &value [[buffer(0)]], constant uint &samples [[buffer(1)]]) { return {value, samples}; }\n"
     "fragment PaintedColor paintColor(constant float &value [[buffer(0)]], constant uint &samples [[buffer(1)]]) { return {value, samples}; }\n"
     "static float one(Depths depths, Colors colors, uint i) {\n"
     "    const uint layer = i / 8, sample = i % 8 % depths.get_num_samples();\n    const uint2 at = uint2(i % 20, i / 3);\n"
     "    if (way == 0) return depths.read(at, layer, sample);\n    if (way == 1) return depths.read(ushort2(at), ushort(layer), ushort(sample));\n"
     "    if (way == 2) { const float color = colors.read(at, layer, sample).r; return color + depths.read(at, layer, sample); }\n"
     "    const float depth = depths.read(at, layer, sample);\n    return depth + colors.read(at, layer, sample).r;\n}\n"
     "kernel void byKernel(Depths depths [[texture(0)]], Colors colors [[texture(1), function_constant(hasColor)]], device float *found [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
     "    found[i] = one(depths, colors, i);\n}\n"
     "vertex void byVertices(Depths depths [[texture(0)]], Colors colors [[texture(1), function_constant(hasColor)]], device float *found [[buffer(0)]], uint i [[vertex_id]]) {\n"
     "    found[i] = one(depths, colors, i);\n}\n"
     "fragment void byPixels(float4 at [[position]], Depths depths [[texture(0)]], Colors colors [[texture(1), function_constant(hasColor)]], device float *found [[buffer(0)]]) {\n"
     "    const uint i = uint(at.x);\n    found[i] = one(depths, colors, i);\n}\n";

static float value(int layer, int sample) { return (float)(layer * kMaxSamples + sample + 1) / kScale; }

static id<MTLTexture> newSamples(MTLPixelFormat format, NSUInteger samples) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = MTLTextureType2DMultisampleArray, d.arrayLength = kLayers, d.sampleCount = samples, d.pixelFormat = format, d.width = d.height = kSide;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}
static id<MTLFunction> function(NSString *name, uint32_t way) {
    MTLFunctionConstantValues *constants = [MTLFunctionConstantValues new];
    [constants setConstantValue:&way type:MTLDataTypeUInt atIndex:0];
    return [library newFunctionWithName:name constantValues:constants error:nil];
}
static void paintLayers(id<MTLCommandBuffer> cb, id<MTLTexture> texture, BOOL isDepth) {
    const BOOL hasStencil = texture.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"full"], d.fragmentFunction = [library newFunctionWithName:isDepth ? @"paint" : @"paintColor"];
    d.rasterSampleCount = texture.sampleCount;
    if (isDepth) d.depthAttachmentPixelFormat = texture.pixelFormat;
    else d.colorAttachments[0].pixelFormat = texture.pixelFormat;
    if (hasStencil) d.stencilAttachmentPixelFormat = texture.pixelFormat;
    id<MTLRenderPipelineState> painter = [dev newRenderPipelineStateWithDescriptor:d error:nil];
    MTLDepthStencilDescriptor *writes = [MTLDepthStencilDescriptor new];
    writes.depthWriteEnabled = isDepth;
    for (int layer = 0; layer < kLayers; layer++) {
        MTLRenderPassDescriptor *target = [MTLRenderPassDescriptor renderPassDescriptor];
        for (MTLRenderPassAttachmentDescriptor *a in isDepth ? (hasStencil ? @[target.depthAttachment, target.stencilAttachment] : @[target.depthAttachment]) : @[target.colorAttachments[0]])
            a.texture = texture, a.slice = layer, a.loadAction = MTLLoadActionClear, a.storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> pass = [cb renderCommandEncoderWithDescriptor:target];
        [pass setRenderPipelineState:painter];
        [pass setDepthStencilState:[dev newDepthStencilStateWithDescriptor:writes]];
        for (int sample = 0; sample < (int)texture.sampleCount; sample++) {
            const float painted = value(layer, sample) + (isDepth ? 0 : kColorOffset);
            const uint32_t only = 1u << sample;
            [pass setFragmentBytes:&painted length:sizeof painted atIndex:0];
            [pass setFragmentBytes:&only length:sizeof only atIndex:1];
            [pass drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        [pass endEncoding];
    }
}
static BOOL readAll(id<MTLCommandBuffer> cb, id<MTLTexture> depths, id<MTLTexture> colors, uint32_t way, Stage stage, id<MTLBuffer> found) {
    NSError *error = nil;
    if (stage == ReadByKernel) {
        id<MTLComputePipelineState> pipeline = [dev newComputePipelineStateWithFunction:function(@"byKernel", way) error:&error];
        if (!pipeline) return NO;
        id<MTLComputeCommandEncoder> pass = [cb computeCommandEncoder];
        [pass setComputePipelineState:pipeline];
        [pass setTexture:depths atIndex:0], [pass setTexture:colors atIndex:1], [pass setBuffer:found offset:0 atIndex:0];
        [pass dispatchThreadgroups:MTLSizeMake(kResults, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [pass endEncoding];
        return YES;
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = stage == ReadByVertices ? function(@"byVertices", way) : [library newFunctionWithName:@"full"];
    if (stage == ReadByPixels) d.fragmentFunction = function(@"byPixels", way);
    d.rasterizationEnabled = stage == ReadByPixels, d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:d error:&error];
    if (!pipeline) return NO;
    MTLTextureDescriptor *row = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:kResults height:1 mipmapped:NO];
    row.usage = MTLTextureUsageRenderTarget, row.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *target = [MTLRenderPassDescriptor renderPassDescriptor];
    target.colorAttachments[0].texture = [dev newTextureWithDescriptor:row], target.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLRenderCommandEncoder> pass = [cb renderCommandEncoderWithDescriptor:target];
    [pass setRenderPipelineState:pipeline];
    if (stage == ReadByVertices) {
        [pass setVertexTexture:depths atIndex:0], [pass setVertexTexture:colors atIndex:1], [pass setVertexBuffer:found offset:0 atIndex:0];
        [pass drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kResults];
    } else {
        [pass setFragmentTexture:depths atIndex:0], [pass setFragmentTexture:colors atIndex:1], [pass setFragmentBuffer:found offset:0 atIndex:0];
        [pass drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [pass endEncoding];
    return YES;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a57-samples-of-depth-arrays";
    if (!(dev = reproDevice(argc, argv, "AMD"))) return SKIP(bug, "no such GPU");
    if (![dev supportsFamily:MTLGPUFamilyMac2]) return SKIP(bug, "%s has no arrays of multisample textures", dev.name.UTF8String);
    NSError *error = nil;
    library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kShaders] options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int cases = 0, wrongCases = 0;
    NSMutableString *wrongOnes = [NSMutableString string];
    for (size_t format = 0; format < sizeof kDepthFormats / sizeof *kDepthFormats; format++) for (NSUInteger samples = 2; samples <= kMaxSamples; samples *= 2) @autoreleasepool {
        if (![dev supportsTextureSampleCount:samples]) continue;
        id<MTLTexture> depths = newSamples(kDepthFormats[format], samples), colors = newSamples(MTLPixelFormatR32Float, samples);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        paintLayers(cb, depths, YES), paintLayers(cb, colors, NO);
        id<MTLBuffer> found[kWayCount][kStages];
        for (uint32_t way = 0; way < kWayCount; way++) for (Stage stage = 0; stage < kStages; stage++) {
            found[way][stage] = [dev newBufferWithLength:kResults * sizeof(float) options:MTLResourceStorageModeShared];
            if (!readAll(cb, depths, colors, way, stage, found[way][stage])) return FAIL(bug, "%s: no %s pipeline for %s reads", dev.name.UTF8String, kStageNames[stage], kWays[way]);
        }
        if (!reproRun(cb)) return FAIL(bug, "%s: GPU error", dev.name.UTF8String);
        for (uint32_t way = 0; way < kWayCount; way++) for (Stage stage = 0; stage < kStages; stage++) {
            int wrong = 0;
            for (int i = 0; i < kResults; i++) {
                const float depth = value(i / kMaxSamples, i % kMaxSamples % samples), expected = way < 2 ? depth : 2 * depth + kColorOffset;
                wrong += !(fabsf(((const float *)found[way][stage].contents)[i] - expected) < 0.25f / kScale);
            }
            cases++, wrongCases += wrong > 0;
            if (wrong && (getenv("ALL") || wrongCases <= 4))
                [wrongOnes appendFormat:@"\n    %s with %lu samples, %s function, %s: %d of %d reads", kFormatNames[format], samples, kStageNames[stage], kWays[way], wrong, kResults];
        }
    }
    if (wrongCases) return FAIL(bug, "%s: %d of %d functions read wrong samples:%s", dev.name.UTF8String, wrongCases, cases, wrongOnes.UTF8String);
    return PASS(bug, "%s: %d functions read the right samples of all layers", dev.name.UTF8String, cases);
}}
