// s119-intel-narrow-depth16-copies: a copy out of a Depth16Unorm texture must hold the texels asked for, wherever it starts and however narrow it
// is. Ivy Bridge's driver gets others from an odd column if the region is 8 to 14 wide and holds no whole block of 8 columns. Fix:
// LegacyMetalCompat (IntelCopies.m), two copies.
// Checks: copies to a buffer from every column 0 to 15 with every width 1 to 24, and around them, where nothing may be written; the same into
// the texture. Argument: GPU name.
#import "repro.h"

enum { kWidth = 64, kHeight = 16, kTexelsPerRow = 256, kColumns = 16, kWidths = 24, kTop = 2, kRegionHeight = 12, kUntouched = 0xeeee };

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;

static uint16_t texelOf(BOOL isNew, int x, int y) { return (uint16_t)((y * kWidth + x) * 13 + (isNew ? 30001 : 5)); }
static id<MTLBuffer> newTexels(BOOL isNew) {
    id<MTLBuffer> buffer = [dev newBufferWithLength:kTexelsPerRow * kHeight * sizeof(uint16_t) options:MTLResourceStorageModeShared];
    for (int y = 0; y < kHeight; y++) for (int x = 0; x < kWidth; x++) ((uint16_t *)buffer.contents)[y * kTexelsPerRow + x] = texelOf(isNew, x, y);
    return buffer;
}
static void copyIn(id<MTLBlitCommandEncoder> blit, id<MTLBuffer> texels, id<MTLTexture> texture, int x, int y, int width, int height) {
    const NSUInteger row = kTexelsPerRow * sizeof(uint16_t);
    [blit copyFromBuffer:texels sourceOffset:y * row + x * sizeof(uint16_t) sourceBytesPerRow:row sourceBytesPerImage:row * height
              sourceSize:MTLSizeMake(width, height, 1) toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(x, y, 0)];
}
static id<MTLBuffer> copyOut(id<MTLBlitCommandEncoder> blit, id<MTLTexture> texture, int x, int y, int width, int height) {
    const NSUInteger row = kTexelsPerRow * sizeof(uint16_t);
    id<MTLBuffer> out = [dev newBufferWithLength:row * kHeight options:MTLResourceStorageModeShared];
    for (int i = 0; i < kTexelsPerRow * kHeight; i++) ((uint16_t *)out.contents)[i] = kUntouched;
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, y, 0) sourceSize:MTLSizeMake(width, height, 1)
                 toBuffer:out destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * height];
    return out;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "s119-intel-narrow-depth16-copies";
        dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        queue = [dev newCommandQueue];
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth16Unorm width:kWidth height:kHeight mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModePrivate;
        id<MTLTexture> texture = [dev newTextureWithDescriptor:d];
        id<MTLBuffer> older = newTexels(NO), newer = newTexels(YES);
        int wrongOut = 0, wrongIn = 0;
        NSString *first = nil;
        for (int x = 0; x < kColumns; x++) for (int width = 1; width <= kWidths; width++) @autoreleasepool {
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            copyIn(blit, older, texture, 0, 0, kWidth, kHeight);
            id<MTLBuffer> region = copyOut(blit, texture, x, kTop, width, kRegionHeight);
            copyIn(blit, newer, texture, x, kTop, width, kRegionHeight);
            id<MTLBuffer> all = copyOut(blit, texture, 0, 0, kWidth, kHeight);
            [blit endEncoding];
            if (!reproRun(commands)) return FAIL(bug, "%s: the commands failed", dev.name.UTF8String);
            int badOut = 0, badIn = 0;
            for (int j = 0; j < kHeight; j++) for (int i = 0; i < kTexelsPerRow; i++) {
                const uint16_t got = ((uint16_t *)region.contents)[j * kTexelsPerRow + i];
                badOut += got != (i < width && j < kRegionHeight ? texelOf(NO, x + i, kTop + j) : kUntouched);
                if (i >= kWidth) continue;
                const BOOL isNew = i >= x && i < x + width && j >= kTop && j < kTop + kRegionHeight;
                badIn += ((uint16_t *)all.contents)[j * kTexelsPerRow + i] != texelOf(isNew, i, j);
            }
            wrongOut += badOut != 0, wrongIn += badIn != 0;
            if ((badOut || badIn) && !first)
                first = [NSString stringWithFormat:@"%d wide at column %d %s: %d texels", width, x, badOut ? "to a buffer" : "into the texture", badOut ?: badIn];
        }
        if (first) return FAIL(bug, "%s: %d of %d copies to a buffer wrong, %d into the texture, first %s", dev.name.UTF8String, wrongOut, kColumns * kWidths, wrongIn, first.UTF8String);
        return PASS(bug, "%s: %d copies of 16-bit depth right, each way", dev.name.UTF8String, kColumns * kWidths);
    }
}
