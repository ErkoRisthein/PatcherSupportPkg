// s128-intel-msaa-color-copies: a copy between two multisampled color textures must copy all samples. Ivy Bridge's driver takes the samples of
// 4x textures to lie further apart in memory than they do when the height, rounded up to 4 rows, isn't a multiple of 8: at half of all
// heights some rows of some samples kept what they held. Haswell's mixes up the samples of some pixels, at random. Fix: LegacyMetalCompat, IntelTextures.m
// (Ivy Bridge) and IntelSampleCopies.m (Haswell). Checks: textures of 1 to 40 rows whose
// samples all differ, copied by both of Metal's methods over textures of another color, whole, into a taller one, and in part, then read in a kernel:
// what lies outside the copied part must stay as it was. Of half of the sources the app doesn't say that shaders read them. Argument: GPU name.
#import "repro.h"

enum { kMostRows = 40, kMostSamples = 8, kMoreRows = 9 };
typedef struct { MTLOrigin from, to; MTLSize size; } Part;
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
    "#define KIND(type, value) \\\n"
    "fragment type##4 color_##type(uint sample [[sample_id]]) { return type##4(value); } \\\n"
    "kernel void read_##type(texture2d_ms<type, access::read> t [[texture(0)]], device float *out [[buffer(0)]], uint3 at [[thread_position_in_grid]]) { \\\n"
    "    const uint2 size = uint2(t.get_width(), t.get_height()); \\\n"
    "    if (all(at.xy < size)) out[(at.y * size.x + at.x) * t.get_num_samples() + at.z] = float(t.read(at.xy, at.z).x); }\n"
    "KIND(float, (sample + 1) / 16.0) KIND(uint, sample + 1) KIND(int, -1 - int(sample))\n";

typedef struct { MTLPixelFormat format; const char *name, *type; float firstSample, clear; } Format;  // each sample holds as much more than the one before it
static const Format kFormats[] = {
    {MTLPixelFormatR8Unorm, "R8Unorm", "float", 1 / 16.f, 1}, {MTLPixelFormatRGBA8Unorm, "RGBA8Unorm", "float", 1 / 16.f, 1}, {MTLPixelFormatRGBA32Float, "RGBA32Float", "float", 1 / 16.f, 1},
    {MTLPixelFormatBGRA8Unorm_sRGB, "BGRA8Unorm_sRGB", "float", 1 / 16.f, 1}, {MTLPixelFormatRG16Uint, "RG16Uint", "uint", 1, 100}, {MTLPixelFormatRGBA8Sint, "RGBA8Sint", "int", -1, 100},
};
enum { kFormatCount = sizeof kFormats / sizeof *kFormats };

enum { kWhole, kAsRegion, kIntoTaller, kPart, kWays };

static id<MTLTexture> newTexture(id<MTLDevice> dev, MTLPixelFormat format, NSUInteger samples, NSUInteger width, NSUInteger height, BOOL isRead) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = MTLTextureType2DMultisample, d.sampleCount = samples, d.pixelFormat = format, d.width = width, d.height = height;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | (isRead ? MTLTextureUsageShaderRead : 0);
    return [dev newTextureWithDescriptor:d];
}
static void clearAndDraw(id<MTLCommandBuffer> cb, id<MTLTexture> texture, id<MTLRenderPipelineState> pipeline, float clear) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture, pass.colorAttachments[0].clearColor = MTLClearColorMake(clear, clear, clear, clear);
    pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    if (pipeline) {
        [encoder setRenderPipelineState:pipeline];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [encoder endEncoding];
}
static NSString *whatIsWrong(id<MTLCommandQueue> queue, id<MTLTexture> from, id<MTLTexture> to, id<MTLRenderPipelineState> draw, id<MTLComputePipelineState> readSamples, const Format *format, const Part *part) {  // part: NULL for whole textures
    const NSUInteger width = to.width, height = to.height, samples = to.sampleCount;
    id<MTLBuffer> out = [queue.device newBufferWithLength:width * height * samples * sizeof(float) options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    clearAndDraw(cb, from, draw, format->clear);
    clearAndDraw(cb, to, nil, format->clear);
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (!part) [blit copyFromTexture:from toTexture:to];
    else [blit copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:part->from sourceSize:part->size
                     toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:part->to];
    [blit endEncoding];
    id<MTLComputeCommandEncoder> compute = [cb computeCommandEncoder];
    [compute setComputePipelineState:readSamples];
    [compute setTexture:to atIndex:0];
    [compute setBuffer:out offset:0 atIndex:0];
    [compute dispatchThreadgroups:MTLSizeMake((width + 7) / 8, (height + 7) / 8, samples) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [compute endEncoding];
    if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
    const float *found = out.contents;
    for (NSUInteger i = 0; i < width * height * samples; i++) {
        const NSUInteger sample = i % samples, pixel = i / samples, x = pixel % width, y = pixel / width;
        const BOOL isCopied = !part || (x >= part->to.x && x < part->to.x + part->size.width && y >= part->to.y && y < part->to.y + part->size.height);
        const float want = isCopied ? (sample + 1) * format->firstSample : format->clear;
        if (fabsf(found[i] - want) > 0.004f) return [NSString stringWithFormat:@"sample %lu of (%lu,%lu) is %.4f, want %.4f", sample, x, y, found[i], want];
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s128-intel-msaa-color-copies";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (NSUInteger samples = 2; samples <= kMostSamples; samples *= 2) for (int f = 0; f < kFormatCount && [dev supportsTextureSampleCount:samples]; f++) {
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"], p.fragmentFunction = [library newFunctionWithName:[@"color_" stringByAppendingString:@(kFormats[f].type)]];
        p.colorAttachments[0].pixelFormat = kFormats[f].format, p.rasterSampleCount = samples;
        id<MTLRenderPipelineState> draw = [dev newRenderPipelineStateWithDescriptor:p error:&error];
        id<MTLComputePipelineState> readSamples = draw ? [dev newComputePipelineStateWithFunction:[library newFunctionWithName:[@"read_" stringByAppendingString:@(kFormats[f].type)]] error:&error] : nil;
        if (!readSamples) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        for (NSUInteger height = 1; height <= kMostRows; height++) for (int way = 0; way < kWays; way++, checks++) @autoreleasepool {
            const BOOL isTaller = way >= kIntoTaller;
            const NSUInteger width = 1 + height * 13 % 90;
            id<MTLTexture> from = newTexture(dev, kFormats[f].format, samples, width, height, height % 2), to = newTexture(dev, kFormats[f].format, samples, width, height + (isTaller ? kMoreRows : 0), YES);
            const NSUInteger left = way == kPart ? width / 3 : 0, top = way == kPart ? height / 3 : 0;
            const Part part = {{left, top, 0}, {left / 2, top + (way == kPart ? 2 : 0), 0}, {width - left, height - top, 1}};
            NSString *wrong = from && to ? whatIsWrong(queue, from, to, draw, readSamples, &kFormats[f], way == kWhole ? NULL : &part) : @"no texture";
            if (wrong && !failures++) first = [NSString stringWithFormat:@"%s %lux %lux%lu%s: %@", kFormats[f].name, samples, width, height, way == kPart ? " in part" : isTaller ? " into a taller one" : "", wrong];
        }
    }
    if (failures) return FAIL(bug, "%s: %d of %d copies wrong, first %s", name, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d copies of multisampled textures of 1 to %d rows are right", name, checks, kMostRows);
}}
