// a56-copies-of-antialiased-textures: a drawing that reads a copy of an antialiased texture right after the copy has to find every sample right.
// AMD's GPUs keep tables beside such a texture that say which of a pixel's samples have which color. AMD's driver draws the copy, in two wrong ways:
// it left the new tables in a cache, so the first render pass after it looked samples up in the old ones, unless that pass cleared its target, which happens
// to empty the cache; and for the layers of an array with 8 samples of one byte it read the source's tables in the wrong place.
// Each texture has pixels whose samples all differ from their neighbours': a clear, a drawing into some samples, and one into all of them.
// The copy goes over a texture that had another picture. Argument: GPU name. CONTROL=1 draws the picture instead of copying it, ALL=1 lists every wrong copy.
#import "repro.h"

enum { kSlices = 3, kFromSlice = 2, kToSlice = 1, kSamplesOfCopied = 0xaa, kSamplesOfOverwritten = 0x36 };
typedef enum { CopyRegion, CopySlices, CopyWhole, kCalls } CopyCall;
typedef struct { float background, someSamples, allSamples; uint32_t samples; BOOL isUpsideDown; } Picture;  // other shapes need other tables
static const char *const kCallNames[] = {"a region", "slices and levels", "the whole texture"};
static const Picture kCopied = {0.6f, 0.2f, 0.8f, kSamplesOfCopied, NO}, kOverwritten = {0.4f, 1.f, 0.f, kSamplesOfOverwritten, YES};
static const float kTolerance = 0.005f;
static const struct { MTLPixelFormat format; const char *name; BOOL isDepth, hasOnlyAlpha; } kFormats[] = {
    {MTLPixelFormatR8Unorm, "R8Unorm"}, {MTLPixelFormatA8Unorm, "A8Unorm", NO, YES}, {MTLPixelFormatBGRA8Unorm, "BGRA8Unorm"}, {MTLPixelFormatRGB10A2Unorm, "RGB10A2Unorm"},
    {MTLPixelFormatRGBA16Float, "RGBA16Float"}, {MTLPixelFormatR32Float, "R32Float"}, {MTLPixelFormatRGBA32Float, "RGBA32Float"}, {MTLPixelFormatDepth32Float, "Depth32Float", YES}};
enum { kFormatCount = sizeof kFormats / sizeof *kFormats };
static const struct { NSUInteger width, height; } kSizes[] = {{3, 32}, {48, 32}, {130, 70}};
enum { kSizeCount = sizeof kSizes / sizeof *kSizes };
typedef struct { int format; NSUInteger samples, width, height; BOOL isArray; } Kind;

static id<MTLDevice> dev;
static id<MTLLibrary> library;
static NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *pipelines;

static NSString *const kShaders =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "struct Painted { float4 color [[color(0)]]; uint samples [[sample_mask]]; };\n"
     "struct Covered { uint samples [[sample_mask]]; };\n"
     "vertex float4 full(uint i [[vertex_id]], constant float &depth [[buffer(0)]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, depth, 1); }\n"
     "fragment Painted paint(constant float &value [[buffer(0)]], constant uint &samples [[buffer(1)]]) { return {float4(value), samples}; }\n"
     "fragment Covered cover(constant uint &samples [[buffer(1)]]) { return {samples}; }\n"
     "constant uint slice [[function_constant(0)]];\nconstant bool alpha [[function_constant(1)]];\n"
     "static float one(float4 color) { return alpha ? color.a : color.r; }\nstatic float one(float depth) { return depth; }\n"
     "#define READER(name, type, ...) fragment float name(float4 at [[position]], type t [[texture(0)]]) {\\\n"
     "    const uint n = t.get_num_samples(), x = at.x; return one(t.read(uint2(x / n, at.y) __VA_ARGS__, x % n)); }\n"
     "READER(color, texture2d_ms<float>)\nREADER(colorArray, texture2d_ms_array<float>, , slice)\n"
     "READER(depth, depth2d_ms<float>)\nREADER(depthArray, depth2d_ms_array<float>, , slice)\n";

static id<MTLRenderPipelineState> painter(Kind kind) {
    NSString *key = [NSString stringWithFormat:@"paint %d %lu", kind.format, kind.samples];
    if (pipelines[key]) return pipelines[key];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    const BOOL isDepth = kFormats[kind.format].isDepth;
    d.vertexFunction = [library newFunctionWithName:@"full"], d.fragmentFunction = [library newFunctionWithName:isDepth ? @"cover" : @"paint"];
    if (isDepth) d.depthAttachmentPixelFormat = kFormats[kind.format].format;
    else d.colorAttachments[0].pixelFormat = kFormats[kind.format].format;
    d.rasterSampleCount = kind.samples;
    return pipelines[key] = [dev newRenderPipelineStateWithDescriptor:d error:nil];
}
static id<MTLRenderPipelineState> reader(Kind kind) {
    NSString *name = [kFormats[kind.format].isDepth ? @"depth" : @"color" stringByAppendingString:kind.isArray ? @"Array" : @""];
    bool hasOnlyAlpha = kFormats[kind.format].hasOnlyAlpha;
    NSString *key = [NSString stringWithFormat:@"%@ %d", name, hasOnlyAlpha];
    if (pipelines[key]) return pipelines[key];
    const uint32_t slice = kToSlice;
    MTLFunctionConstantValues *constants = [MTLFunctionConstantValues new];
    [constants setConstantValue:&slice type:MTLDataTypeUInt atIndex:0];
    [constants setConstantValue:&hasOnlyAlpha type:MTLDataTypeBool atIndex:1];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"full"], d.fragmentFunction = [library newFunctionWithName:name constantValues:constants error:nil];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
    return pipelines[key] = [dev newRenderPipelineStateWithDescriptor:d error:nil];
}
static id<MTLTexture> newTexture(Kind kind) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = kind.isArray ? MTLTextureType2DMultisampleArray : MTLTextureType2DMultisample, d.arrayLength = kind.isArray ? kSlices : 1;
    d.pixelFormat = kFormats[kind.format].format, d.width = kind.width, d.height = kind.height, d.sampleCount = kind.samples;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}
static void drawPart(id<MTLRenderCommandEncoder> pass, MTLScissorRect part, float value, uint32_t samples) {
    [pass setScissorRect:part];
    [pass setVertexBytes:&value length:sizeof value atIndex:0];
    [pass setFragmentBytes:&value length:sizeof value atIndex:0];
    [pass setFragmentBytes:&samples length:sizeof samples atIndex:1];
    [pass drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}
static void paintSlice(id<MTLCommandBuffer> cb, id<MTLTexture> texture, Kind kind, NSUInteger slice, Picture picture) {
    const BOOL isDepth = kFormats[kind.format].isDepth;
    const float background = picture.background;
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassAttachmentDescriptor *target = isDepth ? d.depthAttachment : d.colorAttachments[0];
    target.texture = texture, target.slice = slice, target.loadAction = MTLLoadActionClear, target.storeAction = MTLStoreActionStore;
    d.depthAttachment.clearDepth = background;
    d.colorAttachments[0].clearColor = MTLClearColorMake(background, background, background, background);
    id<MTLRenderCommandEncoder> pass = [cb renderCommandEncoderWithDescriptor:d];
    [pass setRenderPipelineState:painter(kind)];
    if (isDepth) {
        MTLDepthStencilDescriptor *writes = [MTLDepthStencilDescriptor new];
        writes.depthWriteEnabled = YES;
        [pass setDepthStencilState:[dev newDepthStencilStateWithDescriptor:writes]];
    }
    const NSUInteger w = kind.width, h = kind.height;
    drawPart(pass, (MTLScissorRect){picture.isUpsideDown ? 0 : w / 3, 0, w - w / 3, h}, picture.someSamples, picture.samples);
    drawPart(pass, (MTLScissorRect){0, picture.isUpsideDown ? 0 : h - h / 4, (w + 1) / 2, h / 4}, picture.allSamples, UINT32_MAX);
    [pass endEncoding];
}
static float expected(Kind kind, NSUInteger x, NSUInteger y, NSUInteger sample) {
    if (x < (kind.width + 1) / 2 && y >= kind.height - kind.height / 4) return kCopied.allSamples;
    return x >= kind.width / 3 && (kCopied.samples >> sample & 1) ? kCopied.someSamples : kCopied.background;
}
static void copy(id<MTLCommandBuffer> cb, id<MTLTexture> from, id<MTLTexture> to, Kind kind, CopyCall call) {
    const NSUInteger fromSlice = kind.isArray ? kFromSlice : 0, toSlice = kind.isArray ? kToSlice : 0;
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (call == CopyWhole) [blit copyFromTexture:from toTexture:to];
    else if (call == CopySlices) [blit copyFromTexture:from sourceSlice:fromSlice sourceLevel:0 toTexture:to destinationSlice:toSlice destinationLevel:0 sliceCount:1 levelCount:1];
    else [blit copyFromTexture:from sourceSlice:fromSlice sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kind.width, kind.height, 1)
                     toTexture:to destinationSlice:toSlice destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
}
// The target of this pass must not be cleared.
static id<MTLBuffer> readInPass(id<MTLCommandBuffer> cb, id<MTLTexture> texture, Kind kind) {
    const NSUInteger width = kind.width * kind.samples, row = width * sizeof(float);
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:width height:kind.height mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *target = [MTLRenderPassDescriptor renderPassDescriptor];
    target.colorAttachments[0].texture = [dev newTextureWithDescriptor:d];
    target.colorAttachments[0].loadAction = MTLLoadActionDontCare, target.colorAttachments[0].storeAction = MTLStoreActionStore;
    const float depth = 0;
    id<MTLRenderCommandEncoder> pass = [cb renderCommandEncoderWithDescriptor:target];
    [pass setRenderPipelineState:reader(kind)];
    [pass setVertexBytes:&depth length:sizeof depth atIndex:0];
    [pass setFragmentTexture:texture atIndex:0];
    [pass drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [pass endEncoding];
    id<MTLBuffer> samples = [dev newBufferWithLength:row * kind.height options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:target.colorAttachments[0].texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(width, kind.height, 1)
                 toBuffer:samples destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * kind.height];
    [blit endEncoding];
    return samples;
}
static int wrongSamples(id<MTLCommandQueue> queue, Kind kind, CopyCall call) {
    id<MTLTexture> from = newTexture(kind), to = newTexture(kind);
    id<MTLCommandBuffer> before = [queue commandBuffer], cb = [queue commandBuffer];
    for (NSUInteger slice = 0; slice < (kind.isArray ? kSlices : 1); slice++) {
        const BOOL isCopied = call == CopyWhole || !kind.isArray || slice == kFromSlice;
        paintSlice(before, from, kind, slice, isCopied ? kCopied : kOverwritten), paintSlice(before, to, kind, slice, kOverwritten);
    }
    readInPass(before, to, kind);
    if (!reproRun(before)) return -1;
    if (getenv("CONTROL")) paintSlice(before = [queue commandBuffer], to, kind, kind.isArray ? kToSlice : 0, kCopied), reproRun(before);
    else copy(cb, from, to, kind, call);
    id<MTLBuffer> samples = readInPass(cb, to, kind);
    if (!reproRun(cb)) return -1;
    int wrong = 0;
    const float *found = samples.contents;
    for (NSUInteger y = 0; y < kind.height; y++) for (NSUInteger x = 0; x < kind.width; x++) for (NSUInteger s = 0; s < kind.samples; s++)
        wrong += !(fabsf(found[(y * kind.width + x) * kind.samples + s] - expected(kind, x, y, s)) <= kTolerance);
    return wrong;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a56-copies-of-antialiased-textures";
    if (!(dev = reproDevice(argc, argv, "AMD"))) return SKIP(bug, "no such GPU");
    NSError *error = nil;
    library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kShaders] options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
    pipelines = [NSMutableDictionary dictionary];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int ways = 0, wrongWays = 0;
    NSMutableString *wrongOnes = [NSMutableString string];
    for (int format = 0; format < kFormatCount; format++) for (NSUInteger samples = 2; samples <= 8; samples *= 2) for (int isArray = 0; isArray < ([dev supportsFamily:MTLGPUFamilyMac2] ? 2 : 1); isArray++) for (int size = 0; size < kSizeCount; size++)
        for (CopyCall call = 0; call < kCalls; call++) @autoreleasepool {
        const Kind kind = {format, samples, kSizes[size].width, kSizes[size].height, isArray};
        if (![dev supportsTextureSampleCount:samples]) continue;
        if (!painter(kind) || !reader(kind)) return FAIL(bug, "%s: no pipeline for %s with %lu samples", dev.name.UTF8String, kFormats[format].name, samples);
        const int wrong = wrongSamples(queue, kind, call);
        if (wrong < 0) return FAIL(bug, "%s: GPU error with %s", dev.name.UTF8String, kFormats[format].name);
        ways++, wrongWays += wrong > 0;
        if (wrong && (getenv("ALL") || wrongWays <= 3)) [wrongOnes appendFormat:@"\n    %s%s, %lux%lu with %lu samples, %s: %d of %lu samples", kFormats[format].name, isArray ? " array" : "", kind.width, kind.height, samples, kCallNames[call], wrong, kind.width * kind.height * samples];
    }
    if (wrongWays) return FAIL(bug, "%s: %d of %d copies have wrong samples for the next drawing:%s", dev.name.UTF8String, wrongWays, ways, wrongOnes.UTF8String);
    return PASS(bug, "%s: the next drawing finds all samples right in %d copies", dev.name.UTF8String, ways);
}}
