// The blit encoder's copies, fills and mipmaps on the Haswell and Ivy Bridge drivers.
#import "IntelDrivers.h"
#include <pthread.h>

static const char kEncoder[] = "MTLIGAccelBlitCommandEncoder";
#define BUFFER_TO_TEXTURE "copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:"
#define TEXTURE_TO_BUFFER "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:"
#define TEXTURE_TO_TEXTURE "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:"

void copyToTexture(id<MTLBlitCommandEncoder> blit, Rows from, MTLSize size, Place to, MTLBlitOption options) {
    [blit copyFromBuffer:from.buffer sourceOffset:from.offset sourceBytesPerRow:from.bytesPerRow sourceBytesPerImage:from.bytesPerImage sourceSize:size
               toTexture:to.texture destinationSlice:to.slice destinationLevel:to.level destinationOrigin:to.origin options:options];
}
void copyToBuffer(id<MTLBlitCommandEncoder> blit, Place from, MTLSize size, Rows to, MTLBlitOption options) {
    [blit copyFromTexture:from.texture sourceSlice:from.slice sourceLevel:from.level sourceOrigin:from.origin sourceSize:size
                 toBuffer:to.buffer destinationOffset:to.offset destinationBytesPerRow:to.bytesPerRow destinationBytesPerImage:to.bytesPerImage options:options];
}
void copyBetween(id<MTLBlitCommandEncoder> blit, Place from, MTLSize size, Place to) {
    [blit copyFromTexture:from.texture sourceSlice:from.slice sourceLevel:from.level sourceOrigin:from.origin sourceSize:size
                toTexture:to.texture destinationSlice:to.slice destinationLevel:to.level destinationOrigin:to.origin];
}

// Every fill and copy on Ivy Bridge runs a kernel set up from state that all command buffers share, so two threads that blit at once
// crash (SIGFPE): there the driver gets one at a time. (s87)
// Recursive, as @synchronized is, which takes twice as long as the driver's copy.
static pthread_mutex_t driverLock;
static BOOL driverSharesState;  // on Ivy Bridge
static BOOL enterDriver(void) {
    if (driverSharesState) pthread_mutex_lock(&driverLock);
    return driverSharesState;
}
static void leaveDriver(BOOL *entered) {
    if (*entered) pthread_mutex_unlock(&driverLock);
}
#define ONE_AT_A_TIME __attribute__((cleanup(leaveDriver), unused)) BOOL entered = enterDriver()  // until the end of the scope

static void (*originalToTexture)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin, MTLBlitOption);
static void (*originalToBuffer)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, NSUInteger, MTLBlitOption);
static void (*originalBetween)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin, MTLBlitOption);
// Haswell's driver hands copies of more than 128 KB to a unit of their own. It doesn't wait for depth that the unit for drawing has yet to write
// out into another texture: when that was one from a heap, given up by the app (makeAliasable), its depth landed on top of what such a copy had
// put into the same memory. A small piece of the copy goes through the unit for drawing first: for work on the same target the other waits. (s112)
static BOOL goesToCopyUnit(NSUInteger bytes) {
    enum { kFewestBytes = 0x20001 };
    return bytes >= kFewestBytes && isHaswellDriver() && !switchedOff("LEGACY_METAL_INTEL_COPY_ORDER");
}
static BOOL overtakesDrawing(id<MTLResource> target, NSUInteger bytes) { return target.heap && goesToCopyUnit(bytes); }
static NSUInteger mostBytes(MTLSize texels) {
    enum { kMostBytesPerTexel = 16 };
    return texels.width * texels.height * texels.depth * kMostBytesPerTexel;
}
static id<MTLTexture> ownerOfMemory(id<MTLTexture> texture) {
    while (texture.parentTexture) texture = texture.parentTexture;
    return texture;
}
// Nor does it wait for the last pass on a depth texture without HiZ if more work follows in the command buffer: a copy out of the texture held
// the depth from before the pass, and the pass's depth landed on top of a copy into it. The small piece helps here, too. (i161)
static BOOL overtakesItsDepth(id<MTLTexture> texture, NSUInteger bytes) {
    return isDepth(texture.pixelFormat) && texture.sampleCount == 1 && goesToCopyUnit(bytes) && !hasHiZ(ownerOfMemory(texture));
}
static MTLSize oneBlock(MTLSize size) {
    enum { kSide = 4 };  // of a block in compressed formats
    return MTLSizeMake(MIN(size.width, kSide), MIN(size.height, kSide), 1);
}

// Ivy Bridge's driver only notes an ordinary copy, with a description of each texture, and its kernel extension makes it. A larger one is a draw in
// the texture's own format unless its rows are a multiple of 16 bytes. A float format or one with signs changes bits on the way: denormals become 0,
// all NaNs the same one, and -128 becomes -127. So the note says the format of whole numbers of the same size, and every bit stays. (i162)
enum { kFloat4 = 0x000, kUint4 = 0x002, kSnorm16x4 = 0x081, kUint16x4 = 0x083, kHalf4 = 0x084, kFloat2 = 0x085, kUint2 = 0x087, kSnorm8x4 = 0x0c9,
       kUint8x4 = 0x0cb, kSnorm16x2 = 0x0cd, kUint16x2 = 0x0cf, kHalf2 = 0x0d0, kR11G11B10 = 0x0d3, kUint1 = 0x0d7, kFloat1 = 0x0d8, kSnorm8x2 = 0x107,
       kUint8x2 = 0x109, kSnorm16 = 0x10b, kUint16 = 0x10d, kHalf1 = 0x10e, kSnorm8 = 0x141, kUint8 = 0x143 };  // the GPU's numbers for its formats
static uint32_t withoutNumbers(uint32_t format) {
    switch (format) {
        case kFloat4: return kUint4;
        case kSnorm16x4: case kHalf4: return kUint16x4;
        case kFloat2: return kUint2;
        case kSnorm8x4: return kUint8x4;
        case kSnorm16x2: case kHalf2: return kUint16x2;
        case kR11G11B10: case kFloat1: return kUint1;
        case kSnorm8x2: return kUint8x2;
        case kSnorm16: case kHalf1: return kUint16;
        case kSnorm8: return kUint8;
        default: return format;
    }
}
typedef struct { uint32_t resource; uint8_t isBuffer, unknown[35]; uint32_t surface[8]; } CopiedResource;
typedef struct { uint16_t kind, version; uint32_t size, unknown[4]; CopiedResource from, to; } CopyNote;
_Static_assert(sizeof(CopyNote) == 0xa8, "the driver's own size");
static void keepBits(CopiedResource *resource) {
    enum { kFormatShift = 18, kFormatBits = 0x1ff << kFormatShift };
    if (resource->isBuffer & 1) return;
    const uint32_t description = resource->surface[0];
    resource->surface[0] = (description & ~kFormatBits) | withoutNumbers((description & kFormatBits) >> kFormatShift) << kFormatShift;
}
static ptrdiff_t driversEncoder;  // in the blit encoder; 0: copies stay as they are
static void keepBitsOfLastCopy(__unsafe_unretained id blit) {
    enum { kStart = 0x458, kEnd = 0x460, kCopy = 2 };  // of the notes, in the driver's encoder
    if (!driversEncoder) return;
    const uint8_t *encoder = *(uint8_t **)((uint8_t *)(__bridge void *)blit + driversEncoder);
    uint8_t *start = *(uint8_t **)(encoder + kStart), *end = *(uint8_t **)(encoder + kEnd);
    if (end - start < (ptrdiff_t)sizeof(CopyNote)) return;
    CopyNote *last = (CopyNote *)(end - sizeof(CopyNote));
    if (last->kind != kCopy || last->version != kCopy || last->size != sizeof(CopyNote)) return;  // made by a kernel, which copies bytes
    keepBits(&last->from), keepBits(&last->to);
}

static SEL bufferToTexture, textureToBuffer, textureToTexture;  // with options
static void driverToTexture(id blit, Rows from, MTLSize size, Place to, MTLBlitOption options) {
    ONE_AT_A_TIME;
    const BOOL isEarly = overtakesDrawing(ownerOfMemory(to.texture), mostBytes(size)) || overtakesItsDepth(to.texture, mostBytes(size));
    if (isEarly) driverToTexture(blit, from, oneBlock(size), to, options);
    originalToTexture(blit, bufferToTexture, from.buffer, from.offset, from.bytesPerRow, from.bytesPerImage, size,
                      to.texture, to.slice, to.level, to.origin, options);
    keepBitsOfLastCopy(blit);
}
// On Ivy Bridge a copy of 16-bit depth from an odd column gets other texels if it is at least 8 wide but holds no whole block of 8 columns. It
// is made as two, on either side of the block's edge. (s119)
static NSUInteger columnsToSplitOff(Place from, MTLSize size) {
    enum { kBlock = 8 };
    const NSUInteger inBlock = from.origin.x % kBlock;
    const BOOL goesWrong = inBlock % 2 && size.width >= kBlock && inBlock + size.width < 2 * kBlock;
    return goesWrong && from.texture.pixelFormat == MTLPixelFormatDepth16Unorm && isIvyBridgeDriver() ? kBlock - inBlock : 0;
}
static void driverToBuffer(id blit, Place from, MTLSize size, Rows to, MTLBlitOption options) {
    const NSUInteger columns = columnsToSplitOff(from, size);
    if (columns) {
        driverToBuffer(blit, from, MTLSizeMake(columns, size.height, size.depth), to, options);
        from.origin.x += columns;
        size.width -= columns;
        to.offset += columns * sizeof(uint16_t);
    }
    ONE_AT_A_TIME;
    const BOOL isEarly = overtakesDrawing(to.buffer, mostBytes(size)) || overtakesItsDepth(from.texture, mostBytes(size));
    if (isEarly) driverToBuffer(blit, from, oneBlock(size), to, options);
    originalToBuffer(blit, textureToBuffer, from.texture, from.slice, from.level, from.origin, size, to.buffer,
                     to.offset, to.bytesPerRow, to.bytesPerImage, options);
    keepBitsOfLastCopy(blit);
}
static void driverBetween(id blit, Place from, MTLSize size, Place to, MTLBlitOption options) {
    ONE_AT_A_TIME;
    const BOOL isEarly = overtakesDrawing(ownerOfMemory(to.texture), mostBytes(size) * to.texture.sampleCount) ||
                         overtakesItsDepth(from.texture, mostBytes(size)) || overtakesItsDepth(to.texture, mostBytes(size));
    if (isEarly) driverBetween(blit, from, oneBlock(size), to, options);
    originalBetween(blit, textureToTexture, from.texture, from.slice, from.level, from.origin, size, to.texture,
                    to.slice, to.level, to.origin, options);
    keepBitsOfLastCopy(blit);
}

// Most copies are of color, of whole textures and not of views, with one sample a pixel. None of what follows is for them, but they can overtake
// drawing, too.
static BOOL isOrdinary(__unsafe_unretained id<MTLTexture> texture) {
    return !holdsDepthOrStencil(texture.pixelFormat) && !texture.parentTexture && texture.sampleCount == 1;
}

// On Ivy Bridge a copy from or into a view ignores where the view starts in its texture. (s65) On both, what a copy of depth or stencil needs
// here depends on the texture: ANGLE copies into views only. (s32)
static Place placeInTexture(id<MTLTexture> texture, NSUInteger slice, NSUInteger level, MTLOrigin origin) {
    if (isIvyBridgeDriver() || holdsDepthOrStencil(texture.pixelFormat)) texture = rootTexture(texture, &level, &slice);
    return (Place){texture, slice, level, origin};
}

// The first copy in a level above 0 of a mipmapped depth texture takes its HiZ. That needs encoders of its own, so the copies from this one
// on wait for the encoder's end.
static BOOL waitsForHiZ(id self, Place place) {
    if (!losesHiZ(place.texture, place.level)) return NO;
    afterBlit(self, YES, ^(id<MTLCommandBuffer> commandBuffer) { prepareDepthLevel(commandBuffer, place.texture, place.level, MTLLoadActionLoad); });
    return YES;
}

// Stencil copied between a buffer and a level or slice above 0 gets a neighbour's texels, or none, unless both the offset and the bytes per
// row are a multiple of 256: it goes through a temporary texture, filled first to keep a depth-stencil texture's depth. (s41, s55)
static id<MTLTexture> stencilTemporary(Place place, MTLSize size, Rows rows, MTLBlitOption options) {
    id<MTLTexture> texture = place.texture;
    if (!holdsStencil(texture.pixelFormat, options) || (!place.level && !place.slice) || texture.parentTexture || texture.sampleCount > 1 ||
        size.depth != 1 || (!(rows.offset % 256) && !(rows.bytesPerRow % 256)))
        return nil;
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:texture.pixelFormat width:size.width height:size.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.usage = MTLTextureUsageShaderRead;
    report("stencil of level %lu slice %lu copied through a temporary", (unsigned long)place.level, (unsigned long)place.slice);
    return [texture.device newTextureWithDescriptor:descriptor];
}
static Place startOf(id<MTLTexture> texture) { return (Place){texture, 0, 0, MTLOriginMake(0, 0, 0)}; }

typedef __unsafe_unretained id Given;  // the caller keeps it
static void toTexture(Given self, SEL _cmd, Given buffer, NSUInteger offset, NSUInteger bytesPerRow, NSUInteger bytesPerImage, MTLSize size, Given texture,
                      NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLBlitOption options) {
    if (isOrdinary(texture) && !overtakesDrawing(texture, mostBytes(size))) {
        {
            ONE_AT_A_TIME;
            originalToTexture(self, bufferToTexture, buffer, offset, bytesPerRow, bytesPerImage, size, texture, slice, level, origin, options);
            keepBitsOfLastCopy(self);
        }
        return textureWrittenByBlit(self, texture);
    }
    Rows from = {buffer, offset, bytesPerRow, bytesPerImage};
    Place to = placeInTexture(texture, slice, level, origin);
    if (!holdsDepthOrStencil(to.texture.pixelFormat)) {
        driverToTexture(self, from, size, to, options);
        return textureWrittenByBlit(self, to.texture);
    }
    if (holdsStencil(to.texture.pixelFormat, options) && kernelsCopyStencil(to.texture)) return copyStencilWithKernel(self, to, size, from, YES);
    if (waitsForHiZ(self, to)) return copyToTexture(self, from, size, to, options);
    id<MTLTexture> temporary = stencilTemporary(to, size, from, options);
    if (temporary) {
        copyBetween(self, to, size, startOf(temporary));
        copyToTexture(self, from, size, startOf(temporary), options);  // not driverToTexture: the copy before may have to wait
        return copyBetween(self, startOf(temporary), size, to);
    }
    driverToTexture(self, from, size, to, options);
    rewriteCopied(self, to, size, options);
    textureWrittenByBlit(self, to.texture);
}

// On Ivy Bridge only the first row of stencil arrives in a buffer whose rows are longer than the region's: rows go one by one. (n49, s62)
static void toBufferByRow(id self, Place from, MTLSize size, Rows to, MTLBlitOption options) {
    BOOL byRow = isIvyBridgeDriver() && holdsStencil(from.texture.pixelFormat, options) && size.depth == 1 && to.bytesPerRow != size.width;
    if (!byRow) return driverToBuffer(self, from, size, to, options);
    for (NSUInteger row = 0; row < size.height; row++) {
        driverToBuffer(self, from, MTLSizeMake(size.width, 1, 1), (Rows){to.buffer, to.offset + row * to.bytesPerRow, size.width, size.width}, options);
        from.origin.y++;
    }
}
static void toBuffer(Given self, SEL _cmd, Given texture, NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLSize size, Given buffer,
                     NSUInteger offset, NSUInteger bytesPerRow, NSUInteger bytesPerImage, MTLBlitOption options) {
    if (isOrdinary(texture) && !overtakesDrawing(buffer, mostBytes(size))) {
        ONE_AT_A_TIME;
        originalToBuffer(self, textureToBuffer, texture, slice, level, origin, size, buffer, offset, bytesPerRow, bytesPerImage, options);
        return keepBitsOfLastCopy(self);
    }
    Place from = placeInTexture(texture, slice, level, origin);
    Rows to = {buffer, offset, bytesPerRow, bytesPerImage};
    if (!holdsDepthOrStencil(from.texture.pixelFormat)) return driverToBuffer(self, from, size, to, options);
    if (holdsStencil(from.texture.pixelFormat, options) && kernelsCopyStencil(from.texture)) return copyStencilWithKernel(self, from, size, to, NO);
    if (waitsForHiZ(self, from)) return copyToBuffer(self, from, size, to, options);
    id<MTLTexture> temporary = stencilTemporary(from, size, to, options);
    if (temporary) {
        copyBetween(self, from, size, startOf(temporary));
        return copyToBuffer(self, startOf(temporary), size, to, options);
    }
    toBufferByRow(self, from, size, to, options);
}

// Copies between a format and its sRGB variant convert the texels, or garble BC blocks: the bytes go through a buffer, between the textures
// themselves, since a view of the other format does the same. (s73)
typedef struct { NSUInteger side, bytes; } Block;  // 0, 0: not such a format
static Block srgbVariantBlock(MTLPixelFormat format) {
    switch (format) {
        case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB:
            return (Block){1, 4};
        case MTLPixelFormatBC1_RGBA: case MTLPixelFormatBC1_RGBA_sRGB:
            return (Block){4, 8};
        case MTLPixelFormatBC2_RGBA: case MTLPixelFormatBC2_RGBA_sRGB: case MTLPixelFormatBC3_RGBA: case MTLPixelFormatBC3_RGBA_sRGB:
        case MTLPixelFormatBC7_RGBAUnorm: case MTLPixelFormatBC7_RGBAUnorm_sRGB:
            return (Block){4, 16};
        default:
            return (Block){0, 0};
    }
}
static Place withoutViews(Place place) {
    for (id<MTLTexture> parent; (parent = place.texture.parentTexture); place.texture = parent) {
        place.level += place.texture.parentRelativeLevel;
        place.slice += place.texture.parentRelativeSlice;
    }
    return place;
}
static BOOL copyBetweenVariants(id self, Place from, MTLSize size, Place to) {
    if (from.texture.pixelFormat == to.texture.pixelFormat && !from.texture.parentTexture && !to.texture.parentTexture) return NO;
    Place source = withoutViews(from), target = withoutViews(to);
    MTLPixelFormat formats[] = {from.texture.pixelFormat, to.texture.pixelFormat, source.texture.pixelFormat, target.texture.pixelFormat};
    Block block = srgbVariantBlock(formats[0]);
    BOOL allTheSame = YES;
    for (int i = 1; i < 4; i++) {
        Block other = srgbVariantBlock(formats[i]);
        if (other.side != block.side || other.bytes != block.bytes) return NO;
        allTheSame &= formats[i] == formats[0];
    }
    if (allTheSame || !block.side || from.texture.sampleCount > 1 || !size.width || !size.height || !size.depth) return NO;
    NSUInteger bytesPerRow = (size.width + block.side - 1) / block.side * block.bytes, bytesPerImage = (size.height + block.side - 1) / block.side * bytesPerRow;
    Rows rows = {[to.texture.device newBufferWithLength:bytesPerImage * size.depth options:MTLResourceStorageModePrivate], 0, bytesPerRow, bytesPerImage};
    if (!rows.buffer) return NO;
    copyToBuffer(self, source, size, rows, MTLBlitOptionNone);
    copyToTexture(self, rows, size, target, MTLBlitOptionNone);
    report("copy between a format and its sRGB variant made through a buffer");
    return YES;
}

static void between(Given self, SEL _cmd, Given source, NSUInteger sourceSlice, NSUInteger sourceLevel, MTLOrigin sourceOrigin, MTLSize size, Given target,
                    NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLBlitOption options) {
    if ([source pixelFormat] == [target pixelFormat] && isOrdinary(source) && isOrdinary(target) && !overtakesDrawing(target, mostBytes(size))) {
        {
            ONE_AT_A_TIME;
            originalBetween(self, textureToTexture, source, sourceSlice, sourceLevel, sourceOrigin, size, target, slice, level, origin, options);
            keepBitsOfLastCopy(self);
        }
        return textureWrittenByBlit(self, target);
    }
    Place from = placeInTexture(source, sourceSlice, sourceLevel, sourceOrigin), to = placeInTexture(target, slice, level, origin);
    if (copyBetweenVariants(self, from, size, to)) return;  // through toTexture
    if (!holdsDepthOrStencil(from.texture.pixelFormat) && !holdsDepthOrStencil(to.texture.pixelFormat)) {
        if (from.texture.sampleCount > 1) correctRowsOfSamples(from.texture), correctRowsOfSamples(to.texture);
        if (!copySamplesByDrawing(self, from, size, to)) driverBetween(self, from, size, to, options);
        return textureWrittenByBlit(self, to.texture);
    }
    // Not sent to self again: this method isn't public, so it may not be recorded
    void (^copyInNextEncoder)(id<MTLCommandBuffer>, MTLBlitOption) = ^(id<MTLCommandBuffer> commandBuffer, MTLBlitOption planes) {
        id<MTLBlitCommandEncoder> next = [commandBuffer blitCommandEncoder];
        between(next, _cmd, from.texture, from.slice, from.level, from.origin, size, to.texture, to.slice, to.level, to.origin, planes);
        [next endEncoding];
    };
    const BOOL hasDepth = to.texture.pixelFormat != MTLPixelFormatStencil8, onlyDepth = hasDepth && (options & MTLBlitOptionDepthFromDepthStencil);
    if (!onlyDepth && (kernelsCopyStencil(from.texture) || kernelsCopyStencil(to.texture)))
        return afterBlit(self, YES, ^(id<MTLCommandBuffer> commandBuffer) {
            const BOOL copiesDepth = hasDepth && !(options & MTLBlitOptionStencilFromDepthStencil);
            if (copiesDepth && to.texture.mipmapLevelCount > 1) copyDepthThroughBuffer(commandBuffer, from, size, to);
            else if (copiesDepth) copyInNextEncoder(commandBuffer, MTLBlitOptionDepthFromDepthStencil);
            copyStencilBetween(commandBuffer, from, size, to);
        });
    if (waitsForHiZ(self, from) || waitsForHiZ(self, to))
        return afterBlit(self, YES, ^(id<MTLCommandBuffer> commandBuffer) { copyInNextEncoder(commandBuffer, options); });
    const BOOL onlyStencil = options & MTLBlitOptionStencilFromDepthStencil, isCombined = to.texture.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
    const BOOL depthInRows = !onlyStencil && writesPastDepth(to, size);
    if (depthInRows) copyDepthRows(self, from, size, to);
    if (depthInRows && (onlyDepth || !isCombined)) return;
    const MTLBlitOption planes = depthInRows ? MTLBlitOptionStencilFromDepthStencil : options;
    driverBetween(self, from, size, to, planes);
    rewriteCopied(self, to, size, planes);
    textureWrittenByBlit(self, to.texture);
}

// The methods without options do in the driver what those with options do for MTLBlitOptionNone, so they go there.
static void plainToTexture(Given self, SEL _cmd, Given buffer, NSUInteger offset, NSUInteger bytesPerRow, NSUInteger bytesPerImage, MTLSize size,
                           Given texture, NSUInteger slice, NSUInteger level, MTLOrigin origin) {
    toTexture(self, _cmd, buffer, offset, bytesPerRow, bytesPerImage, size, texture, slice, level, origin, MTLBlitOptionNone);
}
static void plainToBuffer(Given self, SEL _cmd, Given texture, NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLSize size, Given buffer,
                          NSUInteger offset, NSUInteger bytesPerRow, NSUInteger bytesPerImage) {
    toBuffer(self, _cmd, texture, slice, level, origin, size, buffer, offset, bytesPerRow, bytesPerImage, MTLBlitOptionNone);
}
static void plainBetween(Given self, SEL _cmd, Given source, NSUInteger sourceSlice, NSUInteger sourceLevel, MTLOrigin sourceOrigin, MTLSize size,
                         Given target, NSUInteger slice, NSUInteger level, MTLOrigin origin) {
    between(self, _cmd, source, sourceSlice, sourceLevel, sourceOrigin, size, target, slice, level, origin, MTLBlitOptionNone);
}

// A fill of 8 bytes at 4 beyond a multiple of 8 fills the 8 bytes before it as well: it is made as two of 4 bytes. (s20)
static void (*originalFill)(id, SEL, id, NSRange, uint8_t);
static void fill(id self, SEL _cmd, id buffer, NSRange range, uint8_t value) {
    ONE_AT_A_TIME;
    if (range.length != 8 || range.location % 8 != 4) return originalFill(self, _cmd, buffer, range, value);
    originalFill(self, _cmd, buffer, NSMakeRange(range.location, 4), value);
    originalFill(self, _cmd, buffer, NSMakeRange(range.location + 4, 4), value);
}
static void (*originalBufferCopy)(id, SEL, id, NSUInteger, id, NSUInteger, NSUInteger);
static void bufferCopy(id self, SEL _cmd, id from, NSUInteger fromOffset, id to, NSUInteger toOffset, NSUInteger size) {
    ONE_AT_A_TIME;
    if (overtakesDrawing(to, size)) originalBufferCopy(self, _cmd, from, fromOffset, to, toOffset, sizeof(uint32_t));
    originalBufferCopy(self, _cmd, from, fromOffset, to, toOffset, size);
}
static void (*originalMipmaps)(id, SEL, id);
static void mipmaps(id self, SEL _cmd, id texture) {
    {
        ONE_AT_A_TIME;
        originalMipmaps(self, _cmd, texture);
    }
    textureWrittenByBlit(self, texture);
}

void installIntelCopies(void) {
    if (originalFill || !objc_getClass(kEncoder) || switchedOff("LEGACY_METAL_INTEL_COPIES")) return;
    if (isIvyBridgeDriver()) {
        pthread_mutexattr_t recursive;
        pthread_mutexattr_init(&recursive);
        pthread_mutexattr_settype(&recursive, PTHREAD_MUTEX_RECURSIVE);
        pthread_mutex_init(&driverLock, &recursive);
        pthread_mutexattr_destroy(&recursive);
        driverSharesState = YES;
        const Ivar encoder = class_getInstanceVariable(objc_getClass(kEncoder), "_pIGBlitEncoder");
        if (encoder && !switchedOff("LEGACY_METAL_INTEL_COPIED_BITS")) driversEncoder = ivar_getOffset(encoder);
    }
    bufferToTexture = sel_registerName(BUFFER_TO_TEXTURE "options:");
    textureToBuffer = sel_registerName(TEXTURE_TO_BUFFER "options:");
    textureToTexture = sel_registerName(TEXTURE_TO_TEXTURE "options:");
    originalFill = (void *)replaceMethod(kEncoder, "fillBuffer:range:value:", (IMP)fill);
    originalBufferCopy = (void *)replaceMethod(kEncoder, "copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:", (IMP)bufferCopy);
    originalMipmaps = (void *)replaceMethod(kEncoder, "generateMipmapsForTexture:", (IMP)mipmaps);
    originalToTexture = (void *)replaceMethod(kEncoder, BUFFER_TO_TEXTURE "options:", (IMP)toTexture);
    originalToBuffer = (void *)replaceMethod(kEncoder, TEXTURE_TO_BUFFER "options:", (IMP)toBuffer);
    originalBetween = (void *)replaceMethod(kEncoder, TEXTURE_TO_TEXTURE "options:", (IMP)between);
    replaceMethod(kEncoder, BUFFER_TO_TEXTURE, (IMP)plainToTexture);
    replaceMethod(kEncoder, TEXTURE_TO_BUFFER, (IMP)plainToBuffer);
    replaceMethod(kEncoder, TEXTURE_TO_TEXTURE, (IMP)plainBetween);
    installIntelBlitEnds();
}
