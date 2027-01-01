// i162-copies-keep-bits: a copy between a buffer and a texture, or between two textures, must keep every bit, whatever the format. On Ivy Bridge
// larger copies of float and signed normalized textures change bits, on plain rc.6 too: denormals become 0, all NaNs the same one, -128 becomes -127.
// NO FIX YET: the one on the branch i162-experiment hasn't been tested and is the main suspect for a freeze of the whole Mac, don't run it.
// Checks: 39 color formats in several sizes, in textures of all kinds (private, managed, from a heap, on a buffer, a level, a slice, 3D, writable,
// a render target); in by a copy or by the CPU, on to a second texture, out by a copy or by the CPU. ALL=1 lists every failure.
// Argument: GPU name.
#import "repro.h"

#define FORMAT(name, bytes) {MTLPixelFormat##name, #name, bytes}
typedef struct { MTLPixelFormat format; const char *name; NSUInteger bytesPerTexel; } Format;
static const Format kFormats[] = {
    FORMAT(A8Unorm, 1), FORMAT(R8Unorm, 1), FORMAT(R8Snorm, 1), FORMAT(R8Uint, 1), FORMAT(R8Sint, 1), FORMAT(R16Unorm, 2), FORMAT(R16Snorm, 2),
    FORMAT(R16Uint, 2), FORMAT(R16Sint, 2), FORMAT(R16Float, 2), FORMAT(RG8Unorm, 2), FORMAT(RG8Snorm, 2), FORMAT(RG8Uint, 2), FORMAT(R32Uint, 4),
    FORMAT(R32Sint, 4), FORMAT(R32Float, 4), FORMAT(RG16Unorm, 4), FORMAT(RG16Snorm, 4), FORMAT(RG16Uint, 4), FORMAT(RG16Float, 4),
    FORMAT(RGBA8Unorm, 4), FORMAT(RGBA8Unorm_sRGB, 4), FORMAT(RGBA8Snorm, 4), FORMAT(RGBA8Uint, 4), FORMAT(BGRA8Unorm, 4), FORMAT(BGRA8Unorm_sRGB, 4),
    FORMAT(RGB10A2Unorm, 4), FORMAT(RGB10A2Uint, 4), FORMAT(RG11B10Float, 4), FORMAT(RGB9E5Float, 4), FORMAT(RG32Uint, 8), FORMAT(RG32Float, 8),
    FORMAT(RGBA16Unorm, 8), FORMAT(RGBA16Snorm, 8), FORMAT(RGBA16Uint, 8), FORMAT(RGBA16Float, 8), FORMAT(RGBA32Uint, 16), FORMAT(RGBA32Sint, 16),
    FORMAT(RGBA32Float, 16)};
typedef enum { Private, Managed, InHeap, OnBuffer, Level1, Slice1, Volume, Writable, Target, kKinds } Kind;
static const char *const kKindNames[] = {"private", "managed", "from a heap", "on a buffer", "level 1", "slice 1", "3D", "writable", "render target"};
typedef enum { ByCopies, FromCPU, ToCPU, ThroughAnother, kWays } Way;
static const char *const kWayNames[] = {"in and out", "in by the CPU", "out by the CPU", "through a second texture"};
static const struct { NSUInteger w, h; } kSizes[] = {{13, 7}, {128, 64}, {301, 203}};
// Numbers that a detour through float changes: denormals, infinities, and NaNs of both kinds and signs
static const uint32_t kSpecial[] = {0x00000001, 0x00000007, 0x007fffff, 0x7f800001, 0x7fc00000, 0x7fffffff, 0x80000001, 0x807fffff, 0xff800001,
                                    0xffffffff, 0x7f800000, 0x80000000, 0x3f800000, 0x00010001, 0x7c017e00, 0xfc01fe00, 0x80818081};
enum { kSpecials = sizeof kSpecial / sizeof *kSpecial, kFormatCount = sizeof kFormats / sizeof *kFormats };

typedef struct { id<MTLTexture> texture; NSUInteger level, slice; } Image;
static Image newImage(id<MTLDevice> dev, Format format, Kind kind, NSUInteger w, NSUInteger h, NSUInteger bytesPerRow) {
    const NSUInteger scale = kind == Level1 ? 2 : 1;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format.format width:w * scale height:h * scale mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | (kind == Writable ? MTLTextureUsageShaderWrite : kind == Target ? MTLTextureUsageRenderTarget : 0), d.storageMode = kind == Managed ? MTLStorageModeManaged : MTLStorageModePrivate;
    if (kind == Level1) d.mipmapLevelCount = 2;
    if (kind == Slice1) d.textureType = MTLTextureType2DArray, d.arrayLength = 3;
    if (kind == Volume) d.textureType = MTLTextureType3D, d.depth = 2;
    id<MTLTexture> texture;
    if (kind == OnBuffer) {
        d.storageMode = MTLStorageModeShared;
        if (bytesPerRow % [dev minimumLinearTextureAlignmentForPixelFormat:format.format]) return (Image){nil};
        texture = [[dev newBufferWithLength:bytesPerRow * h options:MTLResourceStorageModeShared] newTextureWithDescriptor:d offset:0 bytesPerRow:bytesPerRow];
    } else if (kind == InHeap) {
        MTLHeapDescriptor *heap = [MTLHeapDescriptor new];
        heap.storageMode = MTLStorageModePrivate, heap.hazardTrackingMode = MTLHazardTrackingModeTracked;
        heap.size = [dev heapTextureSizeAndAlignWithDescriptor:d].size;
        d.hazardTrackingMode = MTLHazardTrackingModeTracked;
        texture = [[dev newHeapWithDescriptor:heap] newTextureWithDescriptor:d];
    } else {
        texture = [dev newTextureWithDescriptor:d];
    }
    return (Image){texture, kind == Level1, kind == Slice1};
}
typedef struct { NSUInteger words; uint32_t was, became; BOOL isLeftOut, hasGPUError; } Lost;
static Lost check(id<MTLCommandQueue> queue, Format format, Kind kind, Way way, NSUInteger w, NSUInteger h) {
    id<MTLDevice> dev = queue.device;
    const NSUInteger used = w * format.bytesPerTexel, bytesPerRow = (used + 255) / 256 * 256, length = bytesPerRow * h;
    const Image image = newImage(dev, format, kind, w, h, bytesPerRow);
    if (!image.texture) return (Lost){.isLeftOut = YES};
    const MTLSize size = MTLSizeMake(w, h, 1);
    const MTLRegion region = MTLRegionMake2D(0, 0, w, h);
    const MTLOrigin origin = MTLOriginMake(0, 0, 0);
    id<MTLBuffer> from = [dev newBufferWithLength:length options:MTLResourceStorageModeShared], to = [dev newBufferWithLength:length options:MTLResourceStorageModeShared];
    uint32_t *words = from.contents;
    for (NSUInteger i = 0; i < length / 4; i++) words[i] = i % 3 ? kSpecial[i % kSpecials] : (uint32_t)i * 2654435761u;

    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (way == FromCPU) [image.texture replaceRegion:region mipmapLevel:image.level slice:image.slice withBytes:words bytesPerRow:bytesPerRow bytesPerImage:0];
    else [blit copyFromBuffer:from sourceOffset:0 sourceBytesPerRow:bytesPerRow sourceBytesPerImage:length sourceSize:size toTexture:image.texture
             destinationSlice:image.slice destinationLevel:image.level destinationOrigin:origin];
    Image last = image;
    if (way == ThroughAnother) {
        last = newImage(dev, format, Private, w, h, bytesPerRow);
        [blit copyFromTexture:image.texture sourceSlice:image.slice sourceLevel:image.level sourceOrigin:origin sourceSize:size
                    toTexture:last.texture destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
    }
    if (way == ToCPU) [blit synchronizeResource:image.texture];
    else [blit copyFromTexture:last.texture sourceSlice:last.slice sourceLevel:last.level sourceOrigin:origin sourceSize:size
                      toBuffer:to destinationOffset:0 destinationBytesPerRow:bytesPerRow destinationBytesPerImage:length];
    [blit endEncoding];
    Lost lost = {.hasGPUError = !reproRun(cb)};
    if (way == ToCPU) [image.texture getBytes:to.contents bytesPerRow:bytesPerRow bytesPerImage:0 fromRegion:region mipmapLevel:image.level slice:image.slice];
    for (NSUInteger y = 0; y < h; y++) for (NSUInteger at = y * bytesPerRow; at + 4 <= y * bytesPerRow + used; at += 4) {
        const uint32_t was = words[at / 4], is = ((const uint32_t *)to.contents)[at / 4];
        if (was != is && !lost.words++) lost.was = was, lost.became = is;
    }
    return lost;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "i162-copies-keep-bits";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    NSMutableString *examples = [NSMutableString string];
    int copies = 0, wrong = 0;
    for (int f = 0; f < kFormatCount; f++) for (Kind kind = 0; kind < kKinds; kind++) for (Way way = 0; way < kWays; way++) for (int s = 0; s < 3; s++) @autoreleasepool {
        if ((way == FromCPU || way == ToCPU) && kind != Managed) continue;
        const Lost lost = check(queue, kFormats[f], kind, way, kSizes[s].w, kSizes[s].h);
        if (lost.isLeftOut) continue;
        copies++;
        if (!lost.words && !lost.hasGPUError) continue;
        enum { kExamples = 6 };
        if (wrong++ < kExamples || getenv("ALL"))
            [examples appendFormat:@"%s%s %lux%lu %s, %s: %lu words%s, first %08x became %08x", examples.length ? "; " : "", kFormats[f].name, kSizes[s].w, kSizes[s].h,
                                   kKindNames[kind], kWayNames[way], lost.words, lost.hasGPUError ? " (GPU error)" : "", lost.was, lost.became];
    }
    if (wrong) return FAIL(bug, "%s: %d of %d copies lost bits: %s", dev.name.UTF8String, wrong, copies, examples.UTF8String);
    return PASS(bug, "%s: %d copies kept every bit", dev.name.UTF8String, copies);
}}
