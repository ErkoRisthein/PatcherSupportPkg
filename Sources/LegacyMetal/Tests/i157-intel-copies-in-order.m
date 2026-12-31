// i157-intel-copies-in-order: the copies of a blit encoder must happen in the order they were made in. On Haswell and Ivy Bridge some copies of depth need
// encoders of their own, and those after them in the same encoder wait with them; copies of ordinary color textures go straight to the driver
// (LegacyMetalCompat, IntelCopies.m, IntelBlitEnds.m), but not past one that waits.
// Checks: encoders with 60 random copies: a buffer into a texture, between textures, into a buffer, also through views of a level and slice, plain and
// compressed formats, 2 slices, all levels down to 1x1, and in every other encoder new depth textures with levels in between, whose depth is then copied
// into a color texture. Each copy into a buffer must hold what the copies before it made. Arguments: GPU name, first seed, last seed.
#import "repro.h"

static const char *const kBug = "i157-intel-copies-in-order";
enum { kSide = 64, kLevels = 7, kSlices = 2, kTextures = 3, kCopies = 60, kPool = 1 << 17, kDepthSide = 32 };
typedef struct { MTLPixelFormat format; NSUInteger side, bytes; const char *name; } Format;  // of a block
static const Format kFormats[] = {{MTLPixelFormatRGBA8Unorm, 1, 4, "RGBA8Unorm"}, {MTLPixelFormatR8Unorm, 1, 1, "R8Unorm"}, {MTLPixelFormatRGBA32Uint, 1, 16, "RGBA32Uint"},
                                  {MTLPixelFormatBC1_RGBA, 4, 8, "BC1"}, {MTLPixelFormatBC3_RGBA, 4, 16, "BC3"}};
enum { kFormatCount = sizeof kFormats / sizeof *kFormats };
typedef struct { NSUInteger texture, slice, level, x, y; } Spot;  // x and y in blocks

static uint32_t state;
static uint32_t below(uint32_t limit) {  // xorshift
    state ^= state << 13, state ^= state >> 17, state ^= state << 5;
    return state % limit;
}
static NSUInteger sideAt(NSUInteger level) { return MAX((NSUInteger)kSide >> level, 1ul); }
static NSUInteger blocksAt(const Format *f, NSUInteger level) { return (sideAt(level) + f->side - 1) / f->side; }

static id<MTLDevice> dev;
static id<MTLTexture> textures[kTextures];
static uint8_t *held[kTextures][kSlices][kLevels];  // what each part should hold by now

static id<MTLTexture> newTexture(MTLPixelFormat format, MTLTextureType type, NSUInteger side, NSUInteger levels, NSUInteger slices) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:side height:side mipmapped:YES];
    d.textureType = type, d.arrayLength = slices, d.mipmapLevelCount = levels, d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView | (type == MTLTextureType2D ? MTLTextureUsageRenderTarget : 0);
    return [dev newTextureWithDescriptor:d];
}
static Spot anySpot(void) { return (Spot){below(kTextures), below(kSlices), below(kLevels), 0, 0}; }
static uint8_t *blockAt(const Format *f, Spot s, NSUInteger x, NSUInteger y) {
    return held[s.texture][s.slice][s.level] + ((s.y + y) * blocksAt(f, s.level) + s.x + x) * f->bytes;
}
static NSUInteger texelsFrom(const Format *f, NSUInteger level, NSUInteger start, NSUInteger blocks) {  // up to the level's edge for its last, partial block
    return MIN(blocks * f->side, sideAt(level) - start * f->side);
}
// The texture and place to give to Metal: every third time a view of this level and slice alone.
static id<MTLTexture> given(const Format *f, Spot s, NSUInteger *slice, NSUInteger *level) {
    *slice = s.slice, *level = s.level;
    if (below(3)) return textures[s.texture];
    *slice = *level = 0;
    return [textures[s.texture] newTextureViewWithPixelFormat:f->format textureType:MTLTextureType2D levels:NSMakeRange(s.level, 1) slices:NSMakeRange(s.slice, 1)];
}
static MTLOrigin originOf(const Format *f, Spot s) { return MTLOriginMake(s.x * f->side, s.y * f->side, 0); }

// contents: what the buffer will hold at the offset by then
static void copyInFrom(id<MTLBlitCommandEncoder> blit, const Format *f, id<MTLBuffer> buffer, NSUInteger offset, const uint8_t *contents, Spot to, NSUInteger wide, NSUInteger high) {
    const NSUInteger bytesPerRow = wide * f->bytes;
    NSUInteger slice, level;
    id<MTLTexture> texture = given(f, to, &slice, &level);
    [blit copyFromBuffer:buffer sourceOffset:offset sourceBytesPerRow:bytesPerRow sourceBytesPerImage:bytesPerRow * high
              sourceSize:MTLSizeMake(texelsFrom(f, to.level, to.x, wide), texelsFrom(f, to.level, to.y, high), 1)
               toTexture:texture destinationSlice:slice destinationLevel:level destinationOrigin:originOf(f, to)];
    for (NSUInteger y = 0; y < high; y++) memcpy(blockAt(f, to, 0, y), contents + y * bytesPerRow, bytesPerRow);
}
static void copyIn(id<MTLBlitCommandEncoder> blit, const Format *f, id<MTLBuffer> pool, Spot to, NSUInteger wide, NSUInteger high) {
    const NSUInteger offset = below((uint32_t)((kPool - wide * high * f->bytes) / 16)) * 16;
    copyInFrom(blit, f, pool, offset, (uint8_t *)pool.contents + offset, to, wide, high);
}
static void copyBetween(id<MTLBlitCommandEncoder> blit, const Format *f, Spot from, Spot to, NSUInteger wide, NSUInteger high) {
    NSUInteger slice, level, toSlice, toLevel;
    id<MTLTexture> source = given(f, from, &slice, &level), target = given(f, to, &toSlice, &toLevel);
    [blit copyFromTexture:source sourceSlice:slice sourceLevel:level sourceOrigin:originOf(f, from)
               sourceSize:MTLSizeMake(texelsFrom(f, from.level, from.x, wide), texelsFrom(f, from.level, from.y, high), 1)
                toTexture:target destinationSlice:toSlice destinationLevel:toLevel destinationOrigin:originOf(f, to)];
    for (NSUInteger y = 0; y < high; y++) memcpy(blockAt(f, to, 0, y), blockAt(f, from, 0, y), wide * f->bytes);
}
static void copyOut(id<MTLBlitCommandEncoder> blit, const Format *f, Spot from, id<MTLBuffer> out, NSUInteger offset, NSMutableData *want) {
    const NSUInteger blocks = blocksAt(f, from.level), bytesPerRow = blocks * f->bytes;
    NSUInteger slice, level;
    id<MTLTexture> texture = given(f, from, &slice, &level);
    [blit copyFromTexture:texture sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(sideAt(from.level), sideAt(from.level), 1)
                 toBuffer:out destinationOffset:offset destinationBytesPerRow:bytesPerRow destinationBytesPerImage:bytesPerRow * blocks];
    memcpy((uint8_t *)want.mutableBytes + offset, held[from.texture][from.slice][from.level], bytesPerRow * blocks);
}
// Depth copied into level 1 of a new texture and out again: what follows in this encoder waits with it. The first copy after it reads that depth, as color.
static void copyDepth(id<MTLBlitCommandEncoder> blit, const Format *f, id<MTLBuffer> depths, id<MTLBuffer> out, NSUInteger offset, NSMutableData *want, Spot to) {
    enum { kLevelSide = kDepthSide / 2, kRow = kLevelSide * 4 };
    id<MTLTexture> texture = newTexture(MTLPixelFormatDepth32Float, MTLTextureType2D, kDepthSide, 3, 1);
    const MTLSize size = MTLSizeMake(kLevelSide, kLevelSide, 1);
    const MTLOrigin corner = MTLOriginMake(0, 0, 0);
    const NSUInteger from = below(8) * 256;
    [blit copyFromBuffer:depths sourceOffset:from sourceBytesPerRow:kRow sourceBytesPerImage:kRow * kLevelSide sourceSize:size toTexture:texture destinationSlice:0 destinationLevel:1
        destinationOrigin:corner];
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:1 sourceOrigin:corner sourceSize:size toBuffer:out destinationOffset:offset destinationBytesPerRow:kRow
        destinationBytesPerImage:kRow * kLevelSide];
    memcpy((uint8_t *)want.mutableBytes + offset, (uint8_t *)depths.contents + from, kRow * kLevelSide);
    while (blocksAt(f, to.level) * blocksAt(f, to.level) * f->bytes > kRow * kLevelSide) to.level++;
    copyInFrom(blit, f, out, offset, (uint8_t *)want.mutableBytes + offset, to, blocksAt(f, to.level), blocksAt(f, to.level));
}

static NSString *wrongIn(uint32_t seed) {  // nil: right
    state = seed * 2654435761u | 1;
    const Format *f = &kFormats[seed % kFormatCount];
    const BOOL hasDepth = seed / kFormatCount % 2;
    enum { kResult = kSide * kSide * 16 };
    id<MTLBuffer> pool = [dev newBufferWithLength:kPool options:MTLResourceStorageModeShared], depths = [dev newBufferWithLength:kPool options:MTLResourceStorageModeShared];
    id<MTLBuffer> out = [dev newBufferWithLength:kResult * kCopies options:MTLResourceStorageModeShared];
    NSMutableData *want = [NSMutableData dataWithLength:out.length];
    for (int i = 0; i < kPool / 4; i++) ((uint32_t *)pool.contents)[i] = below(0xffffffff), ((float *)depths.contents)[i] = below(1 << 20) / (float)(1 << 20);
    for (int t = 0; t < kTextures; t++) textures[t] = newTexture(f->format, MTLTextureType2DArray, kSide, kLevels, kSlices);
    id<MTLCommandBuffer> commands = [[dev newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (NSUInteger t = 0; t < kTextures; t++) for (NSUInteger slice = 0; slice < kSlices; slice++) for (NSUInteger level = 0; level < kLevels; level++) {
        const NSUInteger blocks = blocksAt(f, level);
        held[t][slice][level] = calloc(blocks * blocks, f->bytes);
        copyIn(blit, f, pool, (Spot){t, slice, level, 0, 0}, blocks, blocks);
    }
    const char *kinds[kCopies] = {0};
    for (int i = 0; i < kCopies; i++) {
        Spot from = anySpot(), to = anySpot();
        const uint32_t kind = below(hasDepth ? 10 : 9);
        if (kind == 9) {
            copyDepth(blit, f, depths, out, i * kResult, want, to);
            kinds[i] = "depth";
        } else if (kind < 3) {
            copyOut(blit, f, from, out, i * kResult, want);
            kinds[i] = "color";
        } else {
            const NSUInteger blocks = blocksAt(f, to.level);
            const NSUInteger wide = 1 + below((uint32_t)blocks), high = 1 + below((uint32_t)blocks);
            to.x = below((uint32_t)(blocks - wide + 1)), to.y = below((uint32_t)(blocks - high + 1));
            // Between textures the levels are the same: where one ends within a block, the other would have to as well
            from.level = to.level, from.x = to.x, from.y = to.y;
            if (from.texture == to.texture) from.slice = !to.slice;
            if (kind < 6) copyIn(blit, f, pool, to, wide, high);
            else copyBetween(blit, f, from, to, wide, high);
        }
    }
    [blit endEncoding];
    NSString *wrong = reproRun(commands) ? nil : @"the GPU failed";
    for (int i = 0; i < kCopies && !wrong; i++)
        if (memcmp((uint8_t *)out.contents + i * kResult, (uint8_t *)want.bytes + i * kResult, kResult)) wrong = [NSString stringWithFormat:@"copy %d (%s) of %d", i, kinds[i], kCopies];
    for (int t = 0; t < kTextures; t++) for (int slice = 0; slice < kSlices; slice++) for (int level = 0; level < kLevels; level++) free(held[t][slice][level]);
    return wrong ? [NSString stringWithFormat:@"seed %u, %s%s: %@", seed, f->name, hasDepth ? " with depth in between" : "", wrong] : nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(kBug, "no such GPU");
    const int first = argc > 2 ? atoi(argv[2]) : 1, last = argc > 3 ? atoi(argv[3]) : 60;
    int wrong = 0;
    NSString *firstWrong = nil;
    for (int seed = first; seed <= last; seed++) @autoreleasepool {
        NSString *what = wrongIn(seed);
        if (!what) continue;
        wrong++;
        if (getenv("SHOW")) printf("%s\n", what.UTF8String);
        if (!firstWrong) firstWrong = what;
    }
    if (wrong) return FAIL(kBug, "%s: %d of %d encoders wrong, first %s", dev.name.UTF8String, wrong, last - first + 1, firstWrong.UTF8String);
    return PASS(kBug, "%s: %d encoders with %d copies each made them in order", dev.name.UTF8String, last - first + 1, kCopies);
} }
