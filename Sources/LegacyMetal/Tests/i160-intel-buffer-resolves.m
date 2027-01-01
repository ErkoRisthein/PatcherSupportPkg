// i160-intel-buffer-resolves: a pass that resolves into a texture on a buffer must write where the texture starts. Ivy Bridge's driver wrote to the
// start of the buffer instead: the texture kept its old picture, or got one moved by some rows, and what the app had before it in the buffer was
// overwritten. Fix: LegacyMetalCompat (IntelColorTargets.m), startsInsideBuffer. Checks: five formats, 4 and 8 samples, several sizes and offsets,
// resolved in the pass that draws, in a later empty one, through a view and with a store action that comes last; every texel and every byte before the
// texture. Don't run it on a Kepler without our fixes: it ended in a GPU error there on a GTX 770, so the test leaves that out. Argument: GPU name.
#import "repro.h"
#import <mach-o/dyld.h>

typedef enum { AtOnce, InEmptyPass, ThroughView, DecidedLast, kHows } How;
typedef struct { MTLPixelFormat format; const char *name; NSUInteger bytesPerTexel; } Format;
static const Format kFormats[] = {{MTLPixelFormatRG8Unorm, "RG8Unorm", 2}, {MTLPixelFormatRG8Snorm, "RG8Snorm", 2}, {MTLPixelFormatRGBA8Unorm, "RGBA8Unorm", 4},
                                  {MTLPixelFormatRG16Float, "RG16Float", 4}, {MTLPixelFormatRG32Float, "RG32Float", 8}};
static const struct { NSUInteger w, h; } kSizes[] = {{1, 2}, {2, 32}, {17, 9}, {64, 64}, {100, 51}};
static const NSUInteger kOffsets[] = {0, 256, 1024, 4096, 5120};
static const char *const kHowNames[] = {"", ", by an empty pass", ", through a view", ", decided last"};
enum { kBytesPerRow = 1024, kBefore = 0x5a };
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "vertex float4 full(uint id [[vertex_id]]) { float2 p = float2((id << 1) & 2, id & 2); return float4(p * 2 - 1, 0, 1); }\n"
     "fragment float4 place(float4 p [[position]]) { return float4(floor(p.xy) / 100, 0, 1); }\n";  // a color of its own for each texel

static BOOL isKeplerWithoutFixes(id<MTLDevice> dev) {
    if (![dev.name containsString:@"NVIDIA"]) return NO;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) if (strstr(_dyld_get_image_name(i), "/LegacyMetalCompa")) return NO;
    return YES;
}
static id<MTLRenderPipelineState> newPipeline(id<MTLDevice> dev, id<MTLLibrary> library, MTLPixelFormat format, NSUInteger samples) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"full"], d.fragmentFunction = [library newFunctionWithName:@"place"];
    d.colorAttachments[0].pixelFormat = format, d.rasterSampleCount = samples;
    return [dev newRenderPipelineStateWithDescriptor:d error:nil];
}
static MTLTextureDescriptor *descriptor(MTLPixelFormat format, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView, d.storageMode = MTLStorageModePrivate;
    return d;
}
static void fill(id<MTLCommandBuffer> cb, id<MTLBuffer> buffer) {
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit fillBuffer:buffer range:NSMakeRange(0, buffer.length) value:kBefore];
    [blit endEncoding];
}
static void drawAndResolve(id<MTLCommandBuffer> cb, id<MTLRenderPipelineState> pipeline, id<MTLTexture> drawn, id<MTLTexture> target, How how) {
    for (int pass = how != InEmptyPass; pass < 2; pass++) {
        MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
        MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[0];
        const BOOL draws = pass == 0 || how != InEmptyPass;
        a.texture = drawn, a.loadAction = draws ? MTLLoadActionClear : MTLLoadActionLoad;
        a.storeAction = !pass ? MTLStoreActionStore : how == DecidedLast ? MTLStoreActionUnknown : MTLStoreActionStoreAndMultisampleResolve;
        if (pass) a.resolveTexture = how == ThroughView ? [target newTextureViewWithPixelFormat:target.pixelFormat] : target;
        id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:d];
        if (draws) {
            [encoder setRenderPipelineState:pipeline];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        if (pass && how == DecidedLast) [encoder setColorStoreAction:MTLStoreActionMultisampleResolve atIndex:0];
        [encoder endEncoding];
    }
}
static float channelAt(const void *texel, MTLPixelFormat format, int channel) {
    switch (format) {
        case MTLPixelFormatRG8Snorm: return ((const int8_t *)texel)[channel] / 127.f;
        case MTLPixelFormatRG16Float: return ((const __fp16 *)texel)[channel];
        case MTLPixelFormatRG32Float: return ((const float *)texel)[channel];
        default: return ((const uint8_t *)texel)[channel] / 255.f;
    }
}
typedef struct { NSUInteger texels, before; BOOL hasGPUError; } Wrong;
static Wrong check(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, Format format, NSUInteger samples, NSUInteger w, NSUInteger h, NSUInteger offset, How how) {
    id<MTLDevice> dev = queue.device;
    id<MTLBuffer> buffer = [dev newBufferWithLength:offset + kBytesPerRow * h options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *d = descriptor(format.format, w, h);
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> target = [buffer newTextureWithDescriptor:d offset:offset bytesPerRow:kBytesPerRow];
    d = descriptor(format.format, w, h);
    d.textureType = MTLTextureType2DMultisample, d.sampleCount = samples;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    fill(cb, buffer);
    drawAndResolve(cb, pipeline, [dev newTextureWithDescriptor:d], target, how);
    Wrong wrong = {.hasGPUError = !reproRun(cb)};
    const uint8_t *bytes = buffer.contents;
    for (NSUInteger i = 0; i < offset; i++) wrong.before += bytes[i] != kBefore;
    for (NSUInteger y = 0; y < h; y++) for (NSUInteger x = 0; x < w; x++) {
        const uint8_t *texel = bytes + offset + y * kBytesPerRow + x * format.bytesPerTexel;
        const BOOL isRight = fabsf(channelAt(texel, format.format, 0) * 100 - x) < 0.45f && fabsf(channelAt(texel, format.format, 1) * 100 - y) < 0.45f;
        wrong.texels += !isRight;
    }
    return wrong;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "i160-intel-buffer-resolves";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    if (isKeplerWithoutFixes(dev)) return SKIP(bug, "%s: a GPU error without our fixes", name);
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:nil];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    NSMutableString *examples = [NSMutableString string];
    int ways = 0, wrongWays = 0;
    for (int f = 0; f < 5; f++) for (NSUInteger samples = 4; samples <= 8; samples *= 2) {
        if (![dev supportsTextureSampleCount:samples]) continue;
        id<MTLRenderPipelineState> pipeline = newPipeline(dev, library, kFormats[f].format, samples);
        if (!pipeline) continue;  // not every GPU has 8 samples of 64 bits
        for (int s = 0; s < 5; s++) for (int o = 0; o < 5; o++) for (How how = 0; how < kHows; how++) @autoreleasepool {
            const Wrong wrong = check(queue, pipeline, kFormats[f], samples, kSizes[s].w, kSizes[s].h, kOffsets[o], how);
            ways++;
            if (!wrong.texels && !wrong.before && !wrong.hasGPUError) continue;
            enum { kExamples = 4 };
            if (wrongWays++ < kExamples)
                [examples appendFormat:@"%s%s %lux%lu, %lu samples, at byte %lu%s: %lu texels%s, %lu bytes before it", examples.length ? "; " : "", kFormats[f].name,
                                       kSizes[s].w, kSizes[s].h, samples, kOffsets[o], kHowNames[how], wrong.texels, wrong.hasGPUError ? " (GPU error)" : "", wrong.before];
        }
    }
    if (!ways) return SKIP(bug, "%s has no multisampled textures", name);
    if (wrongWays) return FAIL(bug, "%s: %d of %d resolves into textures on buffers are wrong: %s", name, wrongWays, ways, examples.UTF8String);
    return PASS(bug, "%s: %d resolves into textures on buffers land where the texture starts", name, ways);
}}
