// s24-intel-narrow-mip-clear: clears of R8Unorm / RG8Unorm at level 1+ and of BGRA8Unorm at level 1+ must reach every texel. The 11.x and
// 12.x Intel drivers skip whole levels, and of BGRA8Unorm also the columns past the last multiple of 4.
// Checks: levels 1-3 of textures of many sizes, filled with ones and cleared to zeros. Argument: GPU name.
#import "repro.h"

typedef struct { MTLPixelFormat pixelFormat; const char *name; NSUInteger bytesPerTexel; } Format;
static const Format kFormats[] = {{MTLPixelFormatR8Unorm, "R8Unorm", 1},
                                  {MTLPixelFormatRG8Unorm, "RG8Unorm", 2},
                                  {MTLPixelFormatBGRA8Unorm, "BGRA8Unorm", 4},
                                  {MTLPixelFormatBGRA8Unorm_sRGB, "BGRA8Unorm_sRGB", 4}};
static const NSUInteger kSizes[] = {14, 15, 32, 33, 40, 42, 45, 62, 66, 250, 511};
enum { kLevels = 4 };

static id<MTLTexture> textureOfOnes(id<MTLDevice> device, Format format, NSUInteger size) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format.pixelFormat width:size height:size mipmapped:YES];
    descriptor.mipmapLevelCount = MIN(descriptor.mipmapLevelCount, (NSUInteger)kLevels);
    descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    descriptor.storageMode = MTLStorageModeManaged;
    id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
    NSMutableData *ones = [NSMutableData dataWithLength:size * size * format.bytesPerTexel];
    memset(ones.mutableBytes, 0xff, ones.length);
    for (NSUInteger level = 0; level < texture.mipmapLevelCount; level++) {
        NSUInteger width = size >> level;
        [texture replaceRegion:MTLRegionMake2D(0, 0, width, width) mipmapLevel:level withBytes:ones.bytes bytesPerRow:width * format.bytesPerTexel];
    }
    return texture;
}

static void clearToZeros(id<MTLCommandQueue> queue, id<MTLTexture> texture, NSUInteger level) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture;
    pass.colorAttachments[0].level = level;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> commandBuffer = [queue commandBuffer];
    [[commandBuffer renderCommandEncoderWithDescriptor:pass] endEncoding];
    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
    [blit synchronizeResource:texture];
    [blit endEncoding];
    reproRun(commandBuffer);
}

static NSUInteger bytesNotCleared(id<MTLTexture> texture, Format format, NSUInteger level) {
    NSUInteger width = texture.width >> level, bytesPerRow = width * format.bytesPerTexel, notCleared = 0;
    NSMutableData *texels = [NSMutableData dataWithLength:bytesPerRow * width];
    [texture getBytes:texels.mutableBytes bytesPerRow:bytesPerRow fromRegion:MTLRegionMake2D(0, 0, width, width) mipmapLevel:level];
    const uint8_t *bytes = texels.bytes;
    for (NSUInteger i = 0; i < texels.length; i++) notCleared += bytes[i] != 0;
    return notCleared;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "s24-intel-narrow-mip-clear";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        char firstMiss[128] = "";
        int misses = 0, clears = 0;
        for (size_t f = 0; f < sizeof kFormats / sizeof *kFormats; f++)
            for (size_t s = 0; s < sizeof kSizes / sizeof *kSizes; s++)
                for (NSUInteger level = 1; level < kLevels; level++) @autoreleasepool {
                    id<MTLTexture> texture = textureOfOnes(device, kFormats[f], kSizes[s]);
                    clearToZeros(queue, texture, level);
                    NSUInteger notCleared = bytesNotCleared(texture, kFormats[f], level);
                    clears++;
                    if (notCleared && !misses++)
                        snprintf(firstMiss, sizeof firstMiss, "%s %lux%lu level %lu: %lu bytes", kFormats[f].name, (unsigned long)kSizes[s],
                                 (unsigned long)kSizes[s], (unsigned long)level, (unsigned long)notCleared);
                }
        if (misses) return FAIL(bug, "%s: %d of %d clears of mip levels miss texels (first: %s)", device.name.UTF8String, misses, clears, firstMiss);
        return PASS(bug, "%s: %d clears of mip levels, R8Unorm, RG8Unorm and BGRA8Unorm(_sRGB), reach every texel", device.name.UTF8String, clears);
    }
}
