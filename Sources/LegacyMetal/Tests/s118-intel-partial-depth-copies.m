// s118-intel-partial-depth-copies: a copy of part of a depth texture into another must write that part only. Ivy Bridge's driver writes twice
// as many columns, over what is to the right of the region; beyond the edge of level 1 that's the smaller levels. Fix: LegacyMetalCompat
// (IntelCopies.m), through a buffer.
// Checks: Depth32Float, Depth16Unorm and both planes of Depth32Float_Stencil8, 2D, array and cube textures. With one and two levels, 40 regions
// of any place and size: every texel of the target, in the region and around it. With four levels, a copy of each whole level: every texel of
// the others. Argument: GPU name.
#import "repro.h"

typedef struct { const char *name; MTLPixelFormat format; int bytes; MTLBlitOption plane; } Plane;
static const Plane kPlanes[] = {{"Depth32Float", MTLPixelFormatDepth32Float, 4, MTLBlitOptionNone},
                                {"Depth16Unorm", MTLPixelFormatDepth16Unorm, 2, MTLBlitOptionNone},
                                {"the depth of Depth32Float_Stencil8", MTLPixelFormatDepth32Float_Stencil8, 4, MTLBlitOptionDepthFromDepthStencil},
                                {"the stencil of Depth32Float_Stencil8", MTLPixelFormatDepth32Float_Stencil8, 1, MTLBlitOptionStencilFromDepthStencil}};
static const MTLTextureType kTypes[] = {MTLTextureType2D, MTLTextureType2DArray, MTLTextureTypeCube};
static const char *const kTypeNames[] = {"2D", "2D array", "cube"};
enum { kSize = 96, kRow = 512, kRegions = 40, kNoise = 97 };
#define COUNT(array) ((int)(sizeof array / sizeof *array))

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;

static uint32_t texelBits(const Plane *p, BOOL isNew, int x, int y) {  // of the plane: source and target share no value
    const int n = (x * 7 + y * 3) % kNoise + (isNew ? kNoise + 1 : 1);
    const float depth = n / 256.0f;
    uint32_t bits = n;
    if (p->bytes == 4) memcpy(&bits, &depth, sizeof bits);
    if (p->bytes == 2) bits = n * 256;
    return bits;
}
static id<MTLBuffer> newTexels(const Plane *p, BOOL isNew) {
    id<MTLBuffer> buffer = [dev newBufferWithLength:kRow * kSize options:MTLResourceStorageModeShared];
    for (int y = 0; y < kSize; y++) for (int x = 0; x < kSize; x++) {
        const uint32_t bits = texelBits(p, isNew, x, y);
        memcpy((char *)buffer.contents + y * kRow + x * p->bytes, &bits, p->bytes);
    }
    return buffer;
}
static id<MTLTexture> newTexture(const Plane *p, MTLTextureType type, int levels) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:p->format width:kSize height:kSize mipmapped:NO];
    d.textureType = type;
    d.mipmapLevelCount = levels;
    if (type == MTLTextureType2DArray) d.arrayLength = 3;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}

static NSString *fault(const Plane *p, MTLTextureType type, int levels) {
    const int level = levels - 1, slice = type == MTLTextureType2D ? 0 : 1, side = kSize >> level;
    const MTLSize all = MTLSizeMake(side, side, 1);
    const MTLOrigin corner = MTLOriginMake(0, 0, 0);
    id<MTLBuffer> older = newTexels(p, NO), newer = newTexels(p, YES), out = [dev newBufferWithLength:kRow * kSize options:MTLResourceStorageModeShared];
    id<MTLTexture> source = newTexture(p, MTLTextureType2D, 1), target = newTexture(p, type, levels);
    for (int n = 0; n < kRegions; n++) {
        const int width = 1 + random() % side, height = 1 + random() % side, x = random() % (side - width + 1), y = random() % (side - height + 1);
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromBuffer:newer sourceOffset:0 sourceBytesPerRow:kRow sourceBytesPerImage:kRow * kSize sourceSize:MTLSizeMake(kSize, kSize, 1)
                   toTexture:source destinationSlice:0 destinationLevel:0 destinationOrigin:corner options:p->plane];
        [blit copyFromBuffer:older sourceOffset:0 sourceBytesPerRow:kRow sourceBytesPerImage:kRow * kSize sourceSize:all
                   toTexture:target destinationSlice:slice destinationLevel:level destinationOrigin:corner options:p->plane];
        [blit copyFromTexture:source sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, y, 0) sourceSize:MTLSizeMake(width, height, 1)
                    toTexture:target destinationSlice:slice destinationLevel:level destinationOrigin:MTLOriginMake(x, y, 0)];  // both planes, where there are two
        [blit copyFromTexture:target sourceSlice:slice sourceLevel:level sourceOrigin:corner sourceSize:all toBuffer:out destinationOffset:0
            destinationBytesPerRow:kRow destinationBytesPerImage:kRow * kSize options:p->plane];
        [blit endEncoding];
        if (!reproRun(commands)) return commands.error.localizedDescription ?: @"the commands failed";
        int wrongInside = 0, wrongAround = 0;
        for (int j = 0; j < side; j++) for (int i = 0; i < side; i++) {
            const BOOL isInside = i >= x && i < x + width && j >= y && j < y + height;
            const uint32_t want = texelBits(p, isInside, i, j);
            if (memcmp((char *)out.contents + j * kRow + i * p->bytes, &want, p->bytes)) isInside ? wrongInside++ : wrongAround++;
        }
        if (wrongInside || wrongAround)
            return [NSString stringWithFormat:@"%dx%d copied to (%d,%d): %d texels wrong in the region, %d around it", width, height, x, y, wrongInside, wrongAround];
    }
    return nil;
}

// A whole level copied: what the others hold then.
static NSString *faultInOtherLevels(const Plane *p, MTLTextureType type) {
    enum { kLevels = 4 };
    const int slice = type == MTLTextureType2D ? 0 : 1;
    const MTLOrigin corner = MTLOriginMake(0, 0, 0);
    id<MTLBuffer> older = newTexels(p, NO), newer = newTexels(p, YES), out = [dev newBufferWithLength:kRow * kSize * kLevels options:MTLResourceStorageModeShared];
    for (int copied = 0; copied < kLevels; copied++) {
        id<MTLTexture> source = newTexture(p, MTLTextureType2D, 1), target = newTexture(p, type, kLevels);
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromBuffer:newer sourceOffset:0 sourceBytesPerRow:kRow sourceBytesPerImage:kRow * kSize sourceSize:MTLSizeMake(kSize, kSize, 1)
                   toTexture:source destinationSlice:0 destinationLevel:0 destinationOrigin:corner options:p->plane];
        for (int level = 0; level < kLevels; level++)
            [blit copyFromBuffer:older sourceOffset:0 sourceBytesPerRow:kRow sourceBytesPerImage:kRow * kSize sourceSize:MTLSizeMake(kSize >> level, kSize >> level, 1)
                       toTexture:target destinationSlice:slice destinationLevel:level destinationOrigin:corner options:p->plane];
        [blit copyFromTexture:source sourceSlice:0 sourceLevel:0 sourceOrigin:corner sourceSize:MTLSizeMake(kSize >> copied, kSize >> copied, 1)
                    toTexture:target destinationSlice:slice destinationLevel:copied destinationOrigin:corner];
        for (int level = 0; level < kLevels; level++)
            [blit copyFromTexture:target sourceSlice:slice sourceLevel:level sourceOrigin:corner sourceSize:MTLSizeMake(kSize >> level, kSize >> level, 1)
                         toBuffer:out destinationOffset:level * kRow * kSize destinationBytesPerRow:kRow destinationBytesPerImage:kRow * kSize options:p->plane];
        [blit endEncoding];
        if (!reproRun(commands)) return commands.error.localizedDescription ?: @"the commands failed";
        for (int level = 0; level < kLevels; level++) {
            int wrong = 0;
            for (int y = 0; y < kSize >> level; y++) for (int x = 0; x < kSize >> level; x++) {
                const uint32_t want = texelBits(p, level == copied, x, y);
                wrong += memcmp((char *)out.contents + (level * kSize + y) * kRow + x * p->bytes, &want, p->bytes) != 0;
            }
            if (wrong) return [NSString stringWithFormat:@"level %d copied: %d texels wrong in level %d", copied, wrong, level];
        }
    }
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "s118-intel-partial-depth-copies";
        dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        queue = [dev newCommandQueue];
        srandom(1);
        int textures = 0, wrong = 0;
        NSString *first = nil;
        for (int p = 0; p < COUNT(kPlanes); p++) for (int t = 0; t < COUNT(kTypes); t++) for (int levels = 1; levels <= 3; levels++) @autoreleasepool {
            NSString *why = levels < 3 ? fault(&kPlanes[p], kTypes[t], levels) : faultInOtherLevels(&kPlanes[p], kTypes[t]);
            textures++;
            if (!why) continue;
            wrong++;
            NSString *what = [NSString stringWithFormat:@"%s, %s with %d level(s): %@", kPlanes[p].name, kTypeNames[t], levels < 3 ? levels : 4, why];
            if (getenv("SHOW")) printf("%s\n", what.UTF8String);
            if (!first) first = what;
        }
        if (wrong) return FAIL(bug, "%s: %d of %d kinds of copies wrong, first %s", dev.name.UTF8String, wrong, textures, first.UTF8String);
        return PASS(bug, "%s: %d regions or whole levels in each of %d kinds of copies written, and nothing around them", dev.name.UTF8String, kRegions, textures);
    }
}
