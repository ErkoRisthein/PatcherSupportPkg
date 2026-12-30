// s111-intel-heap-depth-cubes: work on faces 1 to 5 of a depth or stencil cube from a heap ends in a GPU error on Ivy Bridge, with the
// driver's own code too. Fix: LegacyMetalCompat/IntelTextures.m makes such a cube as a view of an array. Checks, for four formats and one
// and two levels (Ivy Bridge's copies lose stencil in deeper ones): every face can be cleared by a pass, copied out and copied in; the cube looks like a cube; its memory comes back with
// makeAliasable and with its release; and it may be released before its commands have run. Argument: GPU name.
#import "repro.h"

static const char *const bug = "s111-intel-heap-depth-cubes";
enum { kSize = 32, kFaces = 6, kRow = kSize * 4, kImage = kRow * kSize };
typedef struct { MTLPixelFormat format; const char *name; NSUInteger bytes; } Format;
static const Format kFormats[] = {{MTLPixelFormatDepth32Float, "Depth32Float", 4}, {MTLPixelFormatDepth16Unorm, "Depth16Unorm", 2},
                                  {MTLPixelFormatStencil8, "Stencil8", 1}, {MTLPixelFormatDepth32Float_Stencil8, "Depth32Float_Stencil8", 4}};
static float depthOf(NSUInteger face) { return (face + 1) / 8.f; }
static BOOL holds(const void *texel, Format format, NSUInteger face) {
    if (format.bytes == 1) return *(const uint8_t *)texel == face + 1;
    if (format.bytes == 2) return abs(*(const uint16_t *)texel - (int)lroundf(depthOf(face) * 65535)) <= 1;
    return *(const float *)texel == depthOf(face);
}
static MTLBlitOption depthPart(Format format) { return format.format == MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone; }
static void clearFace(id<MTLCommandBuffer> cb, id<MTLTexture> cube, Format format, NSUInteger face, NSUInteger level) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.clearDepth = depthOf(face), pass.stencilAttachment.clearStencil = (uint32_t)face + 1;
    MTLRenderPassAttachmentDescriptor *target = format.bytes == 1 ? (id)pass.stencilAttachment : (id)pass.depthAttachment;
    target.texture = cube, target.slice = face, target.level = level, target.loadAction = MTLLoadActionClear, target.storeAction = MTLStoreActionStore;
    [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
}
static BOOL isOrStandsInFor(MTLPixelFormat made, MTLPixelFormat asked) {  // AMDBronzeCompat makes Stencil8 with several parts as the other
    return made == asked || (asked == MTLPixelFormatStencil8 && made == MTLPixelFormatDepth32Float_Stencil8);
}
static NSUInteger freeIn(id<MTLHeap> heap) { return [heap maxAvailableSizeWithAlignment:4096]; }

static NSString *fault(id<MTLDevice> dev, Format format, NSUInteger levels) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:format.format size:kSize mipmapped:NO];
    d.mipmapLevelCount = levels, d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    MTLHeapDescriptor *h = [MTLHeapDescriptor new];
    h.size = [dev heapTextureSizeAndAlignWithDescriptor:d].size, h.storageMode = MTLStorageModePrivate, h.hazardTrackingMode = MTLHazardTrackingModeTracked;
    id<MTLHeap> heap = [dev newHeapWithDescriptor:h];
    const NSUInteger empty = freeIn(heap), last = levels - 1, size = kSize >> last;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> drawn = [dev newBufferWithLength:kImage * kFaces options:0], copied = [dev newBufferWithLength:kImage * kFaces options:0];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    @autoreleasepool {
        id<MTLTexture> cube = [heap newTextureWithDescriptor:d];
        if (cube.textureType != MTLTextureTypeCube || cube.arrayLength != 1 || cube.mipmapLevelCount != levels || !isOrStandsInFor(cube.pixelFormat, format.format) || cube.heap != heap)
            return @"it isn't the cube asked for";
        for (NSUInteger face = 0; face < kFaces; face++) clearFace(cb, cube, format, face, last);
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        void (^copyFaces)(BOOL, id<MTLBuffer>) = ^(BOOL in, id<MTLBuffer> buffer) {
            for (NSUInteger face = 0; face < kFaces; face++) {
                const NSUInteger to = in ? kFaces - 1 - face : face;  // back in another order
                if (in) [blit copyFromBuffer:buffer sourceOffset:face * kImage sourceBytesPerRow:kRow sourceBytesPerImage:kImage sourceSize:MTLSizeMake(size, size, 1)
                                   toTexture:cube destinationSlice:to destinationLevel:last destinationOrigin:MTLOriginMake(0, 0, 0) options:depthPart(format)];
                else [blit copyFromTexture:cube sourceSlice:to sourceLevel:last sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(size, size, 1)
                                  toBuffer:buffer destinationOffset:face * kImage destinationBytesPerRow:kRow destinationBytesPerImage:kImage options:depthPart(format)];
            }
        };
        copyFaces(NO, drawn), copyFaces(YES, drawn), copyFaces(NO, copied);
        [blit endEncoding];
    }  // the cube is released before its commands run
    if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
    for (NSUInteger face = 0; face < kFaces; face++) for (NSUInteger texel = 0; texel < size * size; texel++) {
        const NSUInteger at = face * kImage + texel / size * kRow + texel % size * format.bytes;
        if (!holds((char *)drawn.contents + at, format, face)) return [NSString stringWithFormat:@"face %lu doesn't hold what the pass cleared it to", face];
        if (!holds((char *)copied.contents + at, format, kFaces - 1 - face)) return [NSString stringWithFormat:@"face %lu doesn't hold what was copied in", face];
    }
    cb = nil;
    for (int tries = 0; freeIn(heap) != empty && tries < 100; tries++) usleep(10000);  // Metal may still be letting go of the commands
    if (freeIn(heap) != empty) return @"its memory doesn't come back with its release";
    @autoreleasepool {
        id<MTLTexture> cube = [heap newTextureWithDescriptor:d];
        if (cube.isAliasable) return @"a new one is aliasable";
        [cube makeAliasable];
        if (!cube.isAliasable || freeIn(heap) != empty) return @"its memory doesn't come back with makeAliasable";
    }
    return freeIn(heap) == empty ? nil : @"the heap isn't empty after the release of an aliasable one";
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    for (int f = 0; f < 4; f++) for (NSUInteger levels = 1; levels <= 2; levels++) {
        NSString *wrong = fault(dev, kFormats[f], levels);
        if (wrong) return FAIL(bug, "%s: %s cube with %lu level(s) from a heap: %s", dev.name.UTF8String, kFormats[f].name, levels, wrong.UTF8String);
    }
    return PASS(bug, "%s: all faces of depth and stencil cubes from heaps can be drawn into and copied", dev.name.UTF8String);
}}
