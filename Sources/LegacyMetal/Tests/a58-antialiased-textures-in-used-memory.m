// a58-antialiased-textures-in-used-memory: an antialiased texture from a heap has to take drawings and copies right whatever its memory held before.
// AMD's GPUs keep tables beside such a texture that say which of a pixel's samples have which color. Nobody filled them for a texture from a heap, so
// a first pass that neither cleared nor loaded it drew into tables made of old bytes. Here the heap's memory is filled with a pattern, a texture takes
// its place, and the first thing that happens to it is a drawing or a copy. Only the pixels that were drawn or copied count.
// Runs on AMD only: other GPUs may hang on such memory without their own cure. ANY_GPU=1 runs it there too. ALL=1 lists every wrong way. Argument: GPU name.
#import "repro.h"

enum { kWidth = 70, kHeight = 36, kLayers = 3, kPatterns = 4 };
typedef enum { Drawn, DrawnInHalves, DrawnInPart, DrawnInLayers, CopiedInto, kFirstUses } FirstUse;
static const char *const kUseNames[] = {"drawn over", "drawn in two halves of the samples", "drawn in part", "drawn in all layers at once", "copied into"};
static const int kFills[kPatterns] = {0x00, 0x5a, 0xff, -1};  // -1: a pattern that differs everywhere
static const struct { MTLPixelFormat format; const char *name; } kFormats[] = {
    {MTLPixelFormatR8Unorm, "R8Unorm"}, {MTLPixelFormatBGRA8Unorm, "BGRA8Unorm"}, {MTLPixelFormatRGBA16Float, "RGBA16Float"}, {MTLPixelFormatRGBA32Float, "RGBA32Float"}};
static const float kDrawn = 0.75f, kFirstHalf = 0.25f, kTolerance = 0.005f;
typedef struct { int format; NSUInteger samples; BOOL isArray; } Kind;

static id<MTLDevice> dev;
static id<MTLLibrary> library;
static NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *pipelines;

static NSString *const kShaders =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "struct Corner { float4 position [[position]]; uint layer [[render_target_array_index]]; };\n"
     "struct Painted { float4 color [[color(0)]]; uint samples [[sample_mask]]; };\n"
     "vertex Corner layered(uint i [[vertex_id]], uint layer [[instance_id]]) { return {float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1), layer}; }\n"
     "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
     "fragment Painted paint(constant float &value [[buffer(0)]], constant uint &samples [[buffer(1)]]) { return {float4(value), samples}; }\n"
     "#define READER(name, type, ...) fragment float name(float4 at [[position]], type t [[texture(0)]], constant uint &layer [[buffer(0)]]) {\\\n"
     "    const uint n = t.get_num_samples(), x = at.x; return t.read(uint2(x / n, at.y) __VA_ARGS__, x % n).r; }\n"
     "READER(plain, texture2d_ms<float>)\nREADER(array, texture2d_ms_array<float>, , layer)\n";

static id<MTLRenderPipelineState> pipeline(NSString *vertexName, NSString *fragmentName, MTLPixelFormat format, NSUInteger samples) {
    NSString *key = [NSString stringWithFormat:@"%@ %@ %lu %lu", vertexName, fragmentName, format, samples];
    if (pipelines[key]) return pipelines[key];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:vertexName], d.fragmentFunction = [library newFunctionWithName:fragmentName];
    d.colorAttachments[0].pixelFormat = format, d.rasterSampleCount = samples;
    d.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
    return pipelines[key] = [dev newRenderPipelineStateWithDescriptor:d error:nil];
}
static MTLTextureDescriptor *descriptor(Kind kind) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = kind.isArray ? MTLTextureType2DMultisampleArray : MTLTextureType2DMultisample, d.arrayLength = kind.isArray ? kLayers : 1;
    d.pixelFormat = kFormats[kind.format].format, d.width = kWidth, d.height = kHeight, d.sampleCount = kind.samples;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, d.storageMode = MTLStorageModePrivate;
    d.hazardTrackingMode = MTLHazardTrackingModeTracked;
    return d;
}
static id<MTLTexture> textureInUsedMemory(id<MTLCommandQueue> queue, Kind kind, int fill) {
    MTLTextureDescriptor *d = descriptor(kind);
    MTLHeapDescriptor *h = [MTLHeapDescriptor new];
    h.size = [dev heapTextureSizeAndAlignWithDescriptor:d].size, h.storageMode = MTLStorageModePrivate, h.hazardTrackingMode = MTLHazardTrackingModeTracked;
    id<MTLHeap> heap = [dev newHeapWithDescriptor:h];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBuffer> before = [heap newBufferWithLength:h.size options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked];
    if (!before) return nil;
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (fill >= 0) [blit fillBuffer:before range:NSMakeRange(0, h.size) value:fill];
    else {
        id<MTLBuffer> numbers = [dev newBufferWithLength:h.size options:MTLResourceStorageModeShared];
        for (NSUInteger i = 0; i < h.size / 4; i++) ((uint32_t *)numbers.contents)[i] = (uint32_t)(i + 1) * 2654435761u;
        [blit copyFromBuffer:numbers sourceOffset:0 toBuffer:before destinationOffset:0 size:h.size];
    }
    [blit endEncoding];
    if (!reproRun(cb)) return nil;
    [before makeAliasable];
    return [heap newTextureWithDescriptor:d];
}
static void drawOnce(id<MTLRenderCommandEncoder> pass, MTLScissorRect part, float value, uint32_t samples, NSUInteger layers) {
    [pass setScissorRect:part];
    [pass setFragmentBytes:&value length:sizeof value atIndex:0];
    [pass setFragmentBytes:&samples length:sizeof samples atIndex:1];
    [pass drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:layers];
}
static MTLScissorRect drawnPart(FirstUse use) { return use == DrawnInPart ? (MTLScissorRect){9, 5, 37, 22} : (MTLScissorRect){0, 0, kWidth, kHeight}; }
static uint32_t firstSamples(Kind kind) { return 0x55 & ((1u << kind.samples) - 1); }
static void draw(id<MTLCommandBuffer> cb, id<MTLTexture> texture, Kind kind, NSUInteger layer, FirstUse use) {
    const BOOL allLayers = use == DrawnInLayers;
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    d.colorAttachments[0].texture = texture, d.colorAttachments[0].slice = allLayers ? 0 : layer, d.colorAttachments[0].storeAction = MTLStoreActionStore;
    d.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    if (allLayers) d.renderTargetArrayLength = kLayers;
    id<MTLRenderCommandEncoder> pass = [cb renderCommandEncoderWithDescriptor:d];
    [pass setRenderPipelineState:pipeline(allLayers ? @"layered" : @"full", @"paint", texture.pixelFormat, kind.samples)];
    if (use == DrawnInHalves) drawOnce(pass, drawnPart(use), kFirstHalf, firstSamples(kind), 1), drawOnce(pass, drawnPart(use), kDrawn, ~firstSamples(kind), 1);
    else drawOnce(pass, drawnPart(use), kDrawn, UINT32_MAX, allLayers ? kLayers : 1);
    [pass endEncoding];
}
static id<MTLBuffer> samplesOf(id<MTLCommandBuffer> cb, id<MTLTexture> texture, Kind kind, uint32_t layer) {
    const NSUInteger width = kWidth * kind.samples, row = width * sizeof(float);
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:width height:kHeight mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *target = [MTLRenderPassDescriptor renderPassDescriptor];
    target.colorAttachments[0].texture = [dev newTextureWithDescriptor:d];
    target.colorAttachments[0].loadAction = MTLLoadActionClear, target.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> pass = [cb renderCommandEncoderWithDescriptor:target];
    [pass setRenderPipelineState:pipeline(@"full", kind.isArray ? @"array" : @"plain", MTLPixelFormatR32Float, 1)];
    [pass setFragmentTexture:texture atIndex:0];
    [pass setFragmentBytes:&layer length:sizeof layer atIndex:0];
    [pass drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [pass endEncoding];
    id<MTLBuffer> samples = [dev newBufferWithLength:row * kHeight options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:target.colorAttachments[0].texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(width, kHeight, 1)
                 toBuffer:samples destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * kHeight];
    [blit endEncoding];
    return samples;
}
static int wrongSamples(id<MTLCommandQueue> queue, Kind kind, int fill, FirstUse use) {
    const uint32_t layer = kind.isArray ? 2 : 0;
    id<MTLTexture> texture = textureInUsedMemory(queue, kind, fill);
    if (!texture) return -1;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    if (use == CopiedInto) {
        id<MTLTexture> source = [dev newTextureWithDescriptor:descriptor(kind)];
        draw(cb, source, kind, layer, DrawnInHalves);
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:source sourceSlice:layer sourceLevel:0 toTexture:texture destinationSlice:layer destinationLevel:0 sliceCount:1 levelCount:1];
        [blit endEncoding];
    } else draw(cb, texture, kind, layer, use);
    id<MTLBuffer> samples = samplesOf(cb, texture, kind, layer);
    if (!reproRun(cb)) return -1;
    const MTLScissorRect part = drawnPart(use);
    const BOOL inHalves = use == DrawnInHalves || use == CopiedInto;
    int wrong = 0;
    for (NSUInteger y = part.y; y < part.y + part.height; y++) for (NSUInteger x = part.x; x < part.x + part.width; x++) for (NSUInteger s = 0; s < kind.samples; s++) {
        const float expected = inHalves && (firstSamples(kind) >> s & 1) ? kFirstHalf : kDrawn;
        wrong += !(fabsf(((const float *)samples.contents)[(y * kWidth + x) * kind.samples + s] - expected) <= kTolerance);
    }
    return wrong;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a58-antialiased-textures-in-used-memory";
    if (!(dev = reproDevice(argc, argv, "AMD"))) return SKIP(bug, "no such GPU");
    if (![dev.name containsString:@"AMD"] && !getenv("ANY_GPU")) return SKIP(bug, "%s: only for AMD", dev.name.UTF8String);
    NSError *error = nil;
    library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kShaders] options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
    pipelines = [NSMutableDictionary dictionary];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int ways = 0, wrongWays = 0;
    NSMutableString *wrongOnes = [NSMutableString string];
    for (int format = 0; format < (int)(sizeof kFormats / sizeof *kFormats); format++) for (NSUInteger samples = 2; samples <= 8; samples *= 2)
        for (int isArray = 0; isArray < ([dev supportsFamily:MTLGPUFamilyMac2] ? 2 : 1); isArray++) for (int pattern = 0; pattern < kPatterns; pattern++)
            for (FirstUse use = 0; use < kFirstUses; use++) @autoreleasepool {
                if (![dev supportsTextureSampleCount:samples] || (use == DrawnInLayers && !isArray)) continue;
                const int wrong = wrongSamples(queue, (Kind){format, samples, isArray}, kFills[pattern], use);
                if (wrong < 0) return FAIL(bug, "%s: no texture or a GPU error with %s", dev.name.UTF8String, kFormats[format].name);
                ways++, wrongWays += wrong > 0;
                if (wrong && (getenv("ALL") || wrongWays <= 3))
                    [wrongOnes appendFormat:@"\n    %s%s with %lu samples over %02x, %s: %d samples", kFormats[format].name, isArray ? " array" : "", samples, kFills[pattern] & 0xff, kUseNames[use], wrong];
            }
    if (wrongWays) return FAIL(bug, "%s: %d of %d first uses gave wrong samples:%s", dev.name.UTF8String, wrongWays, ways, wrongOnes.UTF8String);
    return PASS(bug, "%s: %d first uses gave the right samples", dev.name.UTF8String, ways);
}}
