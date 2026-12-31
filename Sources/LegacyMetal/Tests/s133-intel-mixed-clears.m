// s133-intel-mixed-clears: where a pass cleared R8Unorm, RG8Unorm and BGRA8Unorm targets together, only the first columns of some got their color, or
// memory past a target's end did: Intel's driver clears these formats in blocks of 8 or 16 bytes, but sets the rectangle for the first target alone.
// Fix: LegacyMetalCompat, IntelColorTargets.m (LEGACY_METAL_INTEL_PASSES=0 turns off all changes to passes).
// Checks: all pairs of six formats and all orders of the three, of several sizes, cleared to one color or to different ones, in single and layered passes,
// over textures that held something else. Argument: GPU name (default: Intel).
#import "repro.h"

static const char *const bug = "s133-intel-mixed-clears";
enum { kMostTargets = 3, kLayers = 2 };
typedef struct { const char *name; MTLPixelFormat format; NSUInteger bytes; } Format;
static const Format kFormats[] = {{"R8Unorm", MTLPixelFormatR8Unorm, 1}, {"RG8Unorm", MTLPixelFormatRG8Unorm, 2}, {"BGRA8Unorm", MTLPixelFormatBGRA8Unorm, 4},
                                  {"BGRA8Unorm_sRGB", MTLPixelFormatBGRA8Unorm_sRGB, 4}, {"RGBA8Unorm", MTLPixelFormatRGBA8Unorm, 4}, {"RGBA16Float", MTLPixelFormatRGBA16Float, 8}};
enum { kFormatCount = sizeof kFormats / sizeof *kFormats };
typedef struct { NSUInteger width, height, layers; BOOL sameColor; } Way;

static MTLClearColor colorOf(int target, BOOL same) { return same || !target ? MTLClearColorMake(0, 0, 0, 1) : MTLClearColorMake(1, 0.2 * target, 0.4, 0.6); }
static BOOL holdsColor(const uint8_t *texel, const Format *f, MTLClearColor c) {
    const double channels[] = {c.red, c.green, c.blue, c.alpha};
    if (f->format == MTLPixelFormatRGBA16Float) {
        for (int i = 0; i < 4; i++) if (fabs(((const __fp16 *)texel)[i] - channels[i]) > 0.001) return NO;
        return YES;
    }
    const BOOL isBGRA = f->format == MTLPixelFormatBGRA8Unorm || f->format == MTLPixelFormatBGRA8Unorm_sRGB, encodes = f->format == MTLPixelFormatBGRA8Unorm_sRGB;
    for (NSUInteger i = 0; i < f->bytes; i++) {
        const double linear = channels[isBGRA && i < 3 ? 2 - i : i], stored = !encodes || i == 3 ? linear : linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055;
        if (fabs(texel[i] - stored * 255) > 1.01) return NO;
    }
    return YES;
}
// nil: all right
static NSString *whatIsWrong(id<MTLCommandQueue> queue, const Format *const *formats, int count, const Way *way) {
    id<MTLDevice> device = queue.device;
    const NSUInteger texels = way->width * way->height;
    id<MTLTexture> targets[kMostTargets];
    id<MTLBuffer> found[kMostTargets], old = [device newBufferWithLength:texels * 8 options:MTLResourceStorageModeShared];
    memset(old.contents, 0xaa, old.length);
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    if (way->layers > 1) pass.renderTargetArrayLength = way->layers;
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (int i = 0; i < count; i++) {
        const NSUInteger bytesPerRow = way->width * formats[i]->bytes;
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats[i]->format width:way->width height:way->height mipmapped:NO];
        if (way->layers > 1) d.textureType = MTLTextureType2DArray, d.arrayLength = way->layers;
        d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
        targets[i] = [device newTextureWithDescriptor:d];
        found[i] = [device newBufferWithLength:texels * formats[i]->bytes * way->layers options:MTLResourceStorageModeShared];
        for (NSUInteger slice = 0; slice < way->layers; slice++)
            [blit copyFromBuffer:old sourceOffset:0 sourceBytesPerRow:bytesPerRow sourceBytesPerImage:bytesPerRow * way->height sourceSize:MTLSizeMake(way->width, way->height, 1)
                       toTexture:targets[i] destinationSlice:slice destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        pass.colorAttachments[i].texture = targets[i], pass.colorAttachments[i].loadAction = MTLLoadActionClear, pass.colorAttachments[i].storeAction = MTLStoreActionStore;
        pass.colorAttachments[i].clearColor = colorOf(i, way->sameColor);
    }
    [blit endEncoding];
    [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
    blit = [commands blitCommandEncoder];
    for (int i = 0; i < count; i++) for (NSUInteger slice = 0; slice < way->layers; slice++) {
        const NSUInteger bytesPerRow = way->width * formats[i]->bytes, bytesPerImage = bytesPerRow * way->height;
        [blit copyFromTexture:targets[i] sourceSlice:slice sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(way->width, way->height, 1)
                     toBuffer:found[i] destinationOffset:slice * bytesPerImage destinationBytesPerRow:bytesPerRow destinationBytesPerImage:bytesPerImage];
    }
    [blit endEncoding];
    if (!reproRun(commands)) return commands.error.localizedDescription;
    for (int i = 0; i < count; i++) for (NSUInteger t = 0; t < texels * way->layers; t++)
        if (!holdsColor((const uint8_t *)found[i].contents + t * formats[i]->bytes, formats[i], colorOf(i, way->sameColor)))
            return [NSString stringWithFormat:@"target %d isn't cleared at (%lu,%lu), layer %lu", i, t % way->width, t / way->width % way->height, t / texels];
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "Intel");
    if (!device) return SKIP(bug, "no such GPU");
    const char *name = device.name.UTF8String;
    id<MTLCommandQueue> queue = [device newCommandQueue];
    static const NSUInteger kSizes[][2] = {{64, 16}, {40, 47}, {23, 61}, {256, 256}, {640, 360}};
    int checks = 0, wrongCount = 0;
    NSString *first = nil;
    for (int set = 0; set < kFormatCount * kFormatCount + 6; set++) for (size_t size = 0; size < sizeof kSizes / sizeof *kSizes; size++)
        for (int kind = 0; kind < 4; kind++) @autoreleasepool {
            static const int kOrders[6][3] = {{0, 1, 2}, {0, 2, 1}, {1, 0, 2}, {1, 2, 0}, {2, 0, 1}, {2, 1, 0}};
            const int order = set - kFormatCount * kFormatCount, count = order < 0 ? 2 : 3;
            const Format *formats[kMostTargets];
            for (int i = 0; i < count; i++) formats[i] = &kFormats[order >= 0 ? kOrders[order][i] : i ? set % kFormatCount : set / kFormatCount];
            const Way way = {kSizes[size][0], kSizes[size][1], kind & 2 ? kLayers : 1, kind & 1};
            NSString *wrong = whatIsWrong(queue, formats, count, &way);
            checks++;
            if (!wrong || wrongCount++) continue;
            NSMutableString *all = [@(formats[0]->name) mutableCopy];
            for (int i = 1; i < count; i++) [all appendFormat:@", %s", formats[i]->name];
            first = [NSString stringWithFormat:@"%@ of %lux%lu, cleared to %s%s: %@", all, way.width, way.height, way.sameColor ? "one color" : "different colors", way.layers > 1 ? ", layered" : "", wrong];
        }
    if (wrongCount) return FAIL(bug, "%s: %d of %d passes wrong, first %s", name, wrongCount, checks, first.UTF8String);
    return PASS(bug, "%s: %d passes cleared targets of several formats whole", name, checks);
} }
