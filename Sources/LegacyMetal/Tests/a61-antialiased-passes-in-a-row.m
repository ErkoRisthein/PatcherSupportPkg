// a61-antialiased-passes-in-a-row: a render pass that loads an antialiased texture after a pass that drew into it and resolved it must find all
// samples. AMD's Bronze driver resolves with the texture's compression tables in the GPU's cache and doesn't flush them, so where the second pass
// drew over a part of a tile, the tile's other samples went back to the color of the last clear. With OCLP 3.0.0 alone only on macOS 13 and 14:
// on 15 and 26 its driver doesn't compress such textures. Cured by BronzeCompat.m (item 24); AMD_BRONZE_RESOLVES=0 shows the fault.
// Each case clears or draws a texture in a first pass, loads and draws it in a second one, and reads the samples or the resolved texture.
// Runs on AMD and NVIDIA, ANY_GPU=1 runs it elsewhere too. ALL=1 lists every wrong case, SHOW=1 each one beforehand.
// ONLY_RESOLVED=1 leaves out the shaders that read samples: with OCLP 3.0.0's own files they can hang GCN 1 GPUs.
// Argument: GPU name (default: AMD).
#import "repro.h"

static const struct { MTLPixelFormat format; const char *name; int channels; float tolerance; } kFormats[] = {
    {MTLPixelFormatR8Unorm, "R8Unorm", 1, 0.006f}, {MTLPixelFormatRGBA8Unorm, "RGBA8Unorm", 4, 0.006f}, {MTLPixelFormatRGBA8Unorm_sRGB, "RGBA8Unorm_sRGB", 4, 0.006f},
    {MTLPixelFormatRGB10A2Unorm, "RGB10A2Unorm", 3, 0.0015f}, {MTLPixelFormatRGBA16Float, "RGBA16Float", 4, 0.0005f}, {MTLPixelFormatRG32Float, "RG32Float", 2, 0.0005f},
    {MTLPixelFormatRGBA32Float, "RGBA32Float", 4, 0.0005f}, {MTLPixelFormatDepth32Float, "Depth32Float", 1, 0}};
// NVIDIA's driver resolves 8 samples with filtered reads at coordinates that round: two of a pixel's samples can count 1/512 too little each, and two of its
// neighbors' 1/512 instead of nothing. With colors from 0 to 1 that's up to 1/256 (a known limit in FIXES.md); 2 and 4 samples are averaged exactly.
static const float kRoundedAverage = 0.004f;
static const struct { uint32_t width, height; } kSizes[] = {{9, 11}, {4, 188}, {100, 70}};
typedef enum { kSamplesInFragment, kSamplesInKernel, kResolvedInFragment, kResolvedInKernel, kResolvedCopied, kReaders } Reader;
static const char *const kReaderNames[] = {"samples in a fragment function", "samples in a kernel", "resolved texture in a fragment function", "resolved texture in a kernel", "copy of the resolved texture"};
enum { kFormatCount = sizeof kFormats / sizeof *kFormats, kSizeCount = sizeof kSizes / sizeof *kSizes };
static const float kCleared[4] = {0.25f, 0.5f, 0.75f, 1}, kDrawnFirst[4] = {1, 0.25f, 0, 0.5f}, kDrawnSecond[4] = {0.5f, 0.75f, 0.25f, 0};

typedef struct {
    int format, size;
    uint32_t samples;
    BOOL drawsFirst, partOfChannels, throughView, keepsSamples, resolvesFirst;
    Reader reader;
} Way;

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;
static NSMutableDictionary<NSString *, id> *pipelines;
static id<MTLDepthStencilState> alwaysWritten;

static NSString *const kShaders = @"#include <metal_stdlib>\nusing namespace metal;\n"
"vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
"struct Painted { float4 color [[color(0)]]; uint samples [[sample_mask]]; };\n"
"vertex float4 fullAtDepth(uint i [[vertex_id]], constant float4 &color [[buffer(0)]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, color.x, 1); }\n"
"struct Masked { uint samples [[sample_mask]]; };\n"
"fragment Masked maskSamples(constant uint &samples [[buffer(1)]]) { return {samples}; }\n"
"fragment Painted paint(constant float4 &color [[buffer(0)]], constant uint &samples [[buffer(1)]]) { return {color, samples}; }\n"
"fragment float4 samplesInFragment(float4 at [[position]], texture2d_ms<float> t [[texture(0)]]) { const uint n = t.get_num_samples(), x = at.x; return t.read(uint2(x / n, at.y), x % n); }\n"
"fragment float4 resolvedInFragment(float4 at [[position]], texture2d<float> t [[texture(0)]]) { return t.read(uint2(at.xy)); }\n"
"kernel void samplesInKernel(uint2 at [[thread_position_in_grid]], texture2d_ms<float> t [[texture(0)]], device float4 *out [[buffer(0)]], constant uint &row [[buffer(1)]]) {\n"
"    const uint n = t.get_num_samples(); if (at.x < t.get_width() * n && at.y < t.get_height()) out[at.y * row + at.x] = t.read(uint2(at.x / n, at.y), at.x % n); }\n"
"kernel void resolvedInKernel(uint2 at [[thread_position_in_grid]], texture2d<float> t [[texture(0)]], device float4 *out [[buffer(0)]], constant uint &row [[buffer(1)]]) {\n"
"    if (at.x < t.get_width() && at.y < t.get_height()) out[at.y * row + at.x] = t.read(at); }\n";

static id<MTLRenderPipelineState> drawing(NSString *fragment, MTLPixelFormat format, uint32_t samples, MTLColorWriteMask channels) {
    NSString *key = [NSString stringWithFormat:@"%@ %lu %u %lu", fragment, (unsigned long)format, samples, (unsigned long)channels];
    if (pipelines[key]) return pipelines[key];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    const BOOL isDepth = format == MTLPixelFormatDepth32Float;
    d.vertexFunction = [library newFunctionWithName:isDepth ? @"fullAtDepth" : @"full"], d.fragmentFunction = [library newFunctionWithName:fragment], d.rasterSampleCount = samples;
    if (isDepth) d.depthAttachmentPixelFormat = format;
    else d.colorAttachments[0].pixelFormat = format, d.colorAttachments[0].writeMask = channels;
    return pipelines[key] = [device newRenderPipelineStateWithDescriptor:d error:nil];
}
static id<MTLTexture> newTexture(MTLPixelFormat format, uint32_t width, uint32_t height, uint32_t samples) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    if (samples > 1) d.textureType = MTLTextureType2DMultisample, d.sampleCount = samples;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    return [device newTextureWithDescriptor:d];
}

typedef struct { uint32_t x, y, width, height, samples; } Part;
static void draw(id<MTLRenderCommandEncoder> encoder, Part part, const float color[4]) {
    [encoder setScissorRect:(MTLScissorRect){part.x, part.y, part.width, part.height}];
    [encoder setVertexBytes:color length:16 atIndex:0];
    [encoder setFragmentBytes:color length:16 atIndex:0];
    [encoder setFragmentBytes:&part.samples length:4 atIndex:1];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}
static void expectDrawn(float (*model)[4], uint32_t width, uint32_t samples, Part part, const float color[4], MTLColorWriteMask channels) {
    for (uint32_t y = part.y; y < part.y + part.height; y++) for (uint32_t x = part.x; x < part.x + part.width; x++) for (uint32_t s = 0; s < samples; s++)
        for (int c = 0; c < 4 && part.samples >> s & 1; c++) if (channels & (MTLColorWriteMaskRed >> c)) model[(y * width + x) * samples + s][c] = color[c];
}

// How many of the numbers that were read are wrong, or -1 if the GPU failed
static int wrongIn(Way way, NSString **first) {
    const MTLPixelFormat format = kFormats[way.format].format;
    const uint32_t w = kSizes[way.size].width, h = kSizes[way.size].height, n = way.samples, everySample = (1u << n) - 1;
    const BOOL isDepth = format == MTLPixelFormatDepth32Float;
    const MTLColorWriteMask channels = way.partOfChannels ? MTLColorWriteMaskRed | MTLColorWriteMaskBlue : MTLColorWriteMaskAll;
    const Part firstPart = {w / 4, h / 3, w / 2, h / 3, everySample}, secondPart = {w / 2, h / 2, w - w / 2, h / 4, everySample & 0x55};
    id<MTLTexture> samples = newTexture(format, w, h, n), resolved = newTexture(format, w, h, 1), view = way.throughView ? [samples newTextureViewWithPixelFormat:format] : samples;
    float (*model)[4] = malloc(w * h * n * sizeof *model);
    for (uint32_t i = 0; i < w * h * n; i++) memcpy(model[i], kCleared, sizeof kCleared);

    id<MTLCommandBuffer> commands = [queue commandBuffer];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassAttachmentDescriptor *attachment = isDepth ? (id)pass.depthAttachment : (id)pass.colorAttachments[0];
    if (isDepth) pass.depthAttachment.clearDepth = kCleared[0];
    else pass.colorAttachments[0].clearColor = MTLClearColorMake(kCleared[0], kCleared[1], kCleared[2], kCleared[3]);
    NSString *const painter = isDepth ? @"maskSamples" : @"paint";
    attachment.texture = samples, attachment.loadAction = MTLLoadActionClear;
    attachment.storeAction = way.resolvesFirst ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionStore, attachment.resolveTexture = way.resolvesFirst ? resolved : nil;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    if (way.drawsFirst) {
        [encoder setRenderPipelineState:drawing(painter, format, n, MTLColorWriteMaskAll)];
        [encoder setDepthStencilState:alwaysWritten];
        draw(encoder, firstPart, kDrawnFirst);
        expectDrawn(model, w, n, firstPart, kDrawnFirst, MTLColorWriteMaskAll);
    }
    [encoder endEncoding];
    attachment.texture = view, attachment.loadAction = MTLLoadActionLoad;
    attachment.storeAction = way.keepsSamples ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionMultisampleResolve, attachment.resolveTexture = resolved;
    encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:drawing(painter, format, n, channels)];
    [encoder setDepthStencilState:alwaysWritten];
    draw(encoder, secondPart, kDrawnSecond);
    expectDrawn(model, w, n, secondPart, kDrawnSecond, channels);
    [encoder endEncoding];

    const BOOL readsSamples = way.reader == kSamplesInFragment || way.reader == kSamplesInKernel;
    const uint32_t across = readsSamples ? w * n : w, row = (across + 15) / 16 * 16;
    id<MTLTexture> source = readsSamples ? samples : resolved;
    id<MTLBuffer> out = [device newBufferWithLength:row * h * 16 options:MTLResourceStorageModeShared];
    memset(out.contents, 0xff, out.length);
    if (way.reader == kSamplesInKernel || way.reader == kResolvedInKernel) {
        NSString *name = readsSamples ? @"samplesInKernel" : @"resolvedInKernel";
        if (!pipelines[name]) pipelines[name] = [device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:nil];
        id<MTLComputeCommandEncoder> kernel = [commands computeCommandEncoder];
        [kernel setComputePipelineState:pipelines[name]];
        [kernel setTexture:source atIndex:0];
        [kernel setBuffer:out offset:0 atIndex:0];
        [kernel setBytes:&row length:4 atIndex:1];
        [kernel dispatchThreadgroups:MTLSizeMake((across + 7) / 8, (h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [kernel endEncoding];
    } else {
        id<MTLTexture> target = newTexture(MTLPixelFormatRGBA32Float, across, h, 1);
        if (way.reader == kResolvedCopied) { // into a texture of its own, which a fragment function reads
            id<MTLTexture> copy = newTexture(format, w, h, 1);
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            [blit copyFromTexture:resolved sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toTexture:copy destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            source = copy;
        }
        MTLRenderPassDescriptor *reading = [MTLRenderPassDescriptor renderPassDescriptor];
        reading.colorAttachments[0].texture = target, reading.colorAttachments[0].loadAction = MTLLoadActionDontCare, reading.colorAttachments[0].storeAction = MTLStoreActionStore;
        encoder = [commands renderCommandEncoderWithDescriptor:reading];
        [encoder setRenderPipelineState:drawing(readsSamples ? @"samplesInFragment" : @"resolvedInFragment", MTLPixelFormatRGBA32Float, 1, MTLColorWriteMaskAll)];
        [encoder setFragmentTexture:source atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [encoder endEncoding];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(across, h, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:row * 16 destinationBytesPerImage:row * h * 16];
        [blit endEncoding];
    }
    if (!reproRun(commands)) return free(model), -1;

    int wrong = 0;
    const float (*found)[4] = out.contents;
    const BOOL isRounded = n == 8 && !readsSamples && !isDepth && [device.name containsString:@"NVIDIA"];
    const float tolerance = isRounded ? kRoundedAverage : kFormats[way.format].tolerance;
    for (uint32_t y = 0; y < h; y++) for (uint32_t x = 0; x < across; x++) {
        BOOL same = YES;
        float want[4] = {0, 0, 0, 1};
        for (int c = 0; c < kFormats[way.format].channels; c++) {
            if (readsSamples) want[c] = model[y * w * n + x][c];
            else if (isDepth) want[c] = model[(y * w + x) * n][c];  // the first sample, Metal's default
            else { want[c] = 0; for (uint32_t s = 0; s < n; s++) want[c] += model[(y * w + x) * n + s][c] / n; }
            same &= fabsf(found[y * row + x][c] - want[c]) <= tolerance;
        }
        if (same || wrong++) continue;
        const float *f = found[y * row + x];
        *first = [NSString stringWithFormat:@"at %u,%u %g %g %g %g instead of %g %g %g %g", x, y, f[0], f[1], f[2], f[3], want[0], want[1], want[2], want[3]];
    }
    free(model);
    return wrong;
}

static NSString *nameOf(Way way) {
    return [NSString stringWithFormat:@"%s %ux, %ux%u, %s%s, loaded%s%s, samples %s, %s", kFormats[way.format].name, way.samples, kSizes[way.size].width, kSizes[way.size].height,
        way.drawsFirst ? "cleared and drawn" : "cleared", way.resolvesFirst ? " and resolved" : "", way.throughView ? " through a view" : "", way.partOfChannels ? ", two channels drawn" : "",
        way.keepsSamples ? "kept" : "not kept", kReaderNames[way.reader]];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *test = "a61-antialiased-passes-in-a-row";
    device = reproDevice(argc, argv, "AMD");
    if (!device) return SKIP(test, "no such GPU");
    const char *name = device.name.UTF8String;
    if (![device.name containsString:@"AMD"] && ![device.name containsString:@"NVIDIA"] && !getenv("ANY_GPU")) return SKIP(test, "%s: only for AMD and NVIDIA", name);
    NSError *error = nil;
    library = [device newLibraryWithSource:kShaders options:nil error:&error];
    if (!library) return FAIL(test, "%s: %s", name, error.localizedDescription.UTF8String);
    queue = [device newCommandQueue], pipelines = [NSMutableDictionary dictionary];
    MTLDepthStencilDescriptor *depthState = [MTLDepthStencilDescriptor new];
    depthState.depthCompareFunction = MTLCompareFunctionAlways, depthState.depthWriteEnabled = YES;
    alwaysWritten = [device newDepthStencilStateWithDescriptor:depthState];
    const BOOL showsWays = getenv("SHOW") != NULL;  // before each one, to find what hangs a GPU
    const BOOL onlyResolved = getenv("ONLY_RESOLVED") != NULL;  // no shader reads samples, which hangs GCN 1 GPUs with OCLP 3.0.0's own files
    const int firstWay = getenv("FIRST") ? atoi(getenv("FIRST")) : 0;
    int ways = 0, wrongWays = 0;
    NSMutableString *wrongOnes = [NSMutableString string];
    for (int format = 0; format < kFormatCount; format++) for (int size = 0; size < kSizeCount; size++) for (uint32_t samples = 2; samples <= 8; samples *= 2) {
        if (![device supportsTextureSampleCount:samples]) continue;
        for (int flags = 0; flags < 32; flags++) for (Reader reader = 0; reader < kReaders; reader++) @autoreleasepool {
            const Way way = {format, size, samples, flags & 1, flags & 2, flags & 4, flags & 8, flags & 16, reader};
            if (!way.keepsSamples && reader <= kSamplesInKernel) continue;
            if (way.partOfChannels && kFormats[format].format == MTLPixelFormatDepth32Float) continue;
            if (onlyResolved && (way.reader == kSamplesInFragment || way.reader == kSamplesInKernel)) continue;
            if (ways++ < firstWay) continue;
            if (showsWays) fprintf(stderr, "%d: %s\n", ways - 1, nameOf(way).UTF8String);
            NSString *first = @"";
            const int wrong = wrongIn(way, &first);
            if (wrong < 0) return FAIL(test, "%s: GPU error", name);
            if (!wrong || (wrongWays++ >= 3 && !getenv("ALL"))) continue;
            [wrongOnes appendFormat:@"\n    %@: %d wrong, %@", nameOf(way), wrong, first];
        }
    }
    if (wrongWays) return FAIL(test, "%s: %d of %d ways wrong%s", name, wrongWays, ways, wrongOnes.UTF8String);
    return PASS(test, "%s: a second pass found and left all samples right in %d ways", name, ways);
}}
