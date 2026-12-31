// handlefuzz: random ways to get at textures and samplers, in random kernels, vertex and fragment functions, compared with what the CPU put into them.
// Single textures and arrays of them (1D to 3D, cubes, layers, samples and buffers, of integers, floats and depth, some with a second level) at random places,
// read, sampled, gathered, compared or asked for their size at an element that is fixed, that a constant picks, that each thread picks or that a loop counts, in
// branches, in functions that get the array or the texture, and through a choice between two; some arrays stay unused. Shaders only read, and loops have fixed ends, so that a fault shows as a wrong number.
// handlefuzz <first seed> <last seed> [GPU name] [SHOW=1: print the shaders] [BUILD=1: build them without running] [APART=1: name the wrong steps]
// [OWN=1: samplers that are written in the shader, too; other shaders for the same seeds]
// [TESSELLATED=1: the same shaders as vertex functions of tessellated patches, built without running]
// [MIXED=1: also choices between textures of different arguments, `c ? t[i] : u`; other shaders for the same seeds]
// [NESTED=1: also elements, or their numbers, that a variable gets in branches and loops inside of branches; other shaders for the same seeds]
#import "../repro.h"

enum { kSide = 8, kThreads = kSide * kSide, kPick = 1, kMaxPlaces = 31 };
typedef enum { kNumbers, kFloats, kDepth } Holds;
typedef enum { kLine, kSquare, kVolume, kCube, kSamples, kBuffer } Form;
typedef struct { Form form; const char *type; MTLTextureType metalType; MTLPixelFormat format; uint32_t side, rows, slices, faces, levels; Holds holds; } Shape;  // slices: layers, or a 3D texture's depth
static const Shape kShapes[] = {
    {kSquare, "texture2d<uint>", MTLTextureType2D, MTLPixelFormatR32Uint, 8, 8, 1, 1, 2, kNumbers},
    {kSquare, "texture2d<float>", MTLTextureType2D, MTLPixelFormatR32Float, 8, 8, 1, 1, 2, kFloats},
    {kSquare, "texture2d<int>", MTLTextureType2D, MTLPixelFormatR32Sint, 8, 8, 1, 1, 1, kNumbers},
    {kSquare, "texture2d<ushort>", MTLTextureType2D, MTLPixelFormatR16Uint, 8, 8, 1, 1, 2, kNumbers},
    {kSquare, "texture2d_array<uint>", MTLTextureType2DArray, MTLPixelFormatR32Uint, 4, 4, 3, 1, 1, kNumbers},
    {kSquare, "texture2d_array<float>", MTLTextureType2DArray, MTLPixelFormatR32Float, 4, 4, 3, 1, 2, kFloats},
    {kVolume, "texture3d<uint>", MTLTextureType3D, MTLPixelFormatR32Uint, 4, 4, 4, 1, 1, kNumbers},
    {kVolume, "texture3d<float>", MTLTextureType3D, MTLPixelFormatR32Float, 4, 4, 4, 1, 1, kFloats},
    {kCube, "texturecube<float>", MTLTextureTypeCube, MTLPixelFormatR32Float, 4, 4, 1, 6, 1, kFloats},
    {kCube, "texturecube<uint>", MTLTextureTypeCube, MTLPixelFormatR32Uint, 4, 4, 1, 6, 1, kNumbers},
    {kCube, "texturecube_array<float>", MTLTextureTypeCubeArray, MTLPixelFormatR32Float, 4, 4, 2, 6, 1, kFloats},
    {kCube, "depthcube<float>", MTLTextureTypeCube, MTLPixelFormatDepth32Float, 4, 4, 1, 6, 1, kDepth},
    {kSquare, "depth2d<float>", MTLTextureType2D, MTLPixelFormatDepth32Float, 8, 8, 1, 1, 2, kDepth},
    {kSquare, "depth2d_array<float>", MTLTextureType2DArray, MTLPixelFormatDepth32Float, 4, 4, 3, 1, 1, kDepth},
    {kLine, "texture1d<uint>", MTLTextureType1D, MTLPixelFormatR32Uint, 64, 1, 1, 1, 1, kNumbers},
    {kLine, "texture1d<float>", MTLTextureType1D, MTLPixelFormatR32Float, 64, 1, 1, 1, 1, kFloats},
    {kLine, "texture1d_array<float>", MTLTextureType1DArray, MTLPixelFormatR32Float, 16, 1, 3, 1, 1, kFloats},
    {kSamples, "texture2d_ms<float>", MTLTextureType2DMultisample, MTLPixelFormatR32Float, 8, 8, 1, 1, 1, kFloats},
    {kSamples, "texture2d_ms<uint>", MTLTextureType2DMultisample, MTLPixelFormatR32Uint, 8, 8, 1, 1, 1, kNumbers},
    {kBuffer, "texture_buffer<uint>", MTLTextureTypeTextureBuffer, MTLPixelFormatR32Uint, 64, 1, 1, 1, 1, kNumbers},
    {kBuffer, "texture_buffer<float>", MTLTextureTypeTextureBuffer, MTLPixelFormatR32Float, 64, 1, 1, 1, 1, kFloats},
};
enum { kShapeCount = sizeof kShapes / sizeof *kShapes };

@interface Group : NSObject  // a texture or an array of textures of one shape
@property const Shape *shape;
@property uint32_t count, place, firstNumber;
@property BOOL isArray;
@property NSString *name;
@end
@implementation Group
@end

static uint32_t state;
static uint32_t randomBelow(uint32_t limit) {
    state ^= state << 13, state ^= state >> 17, state ^= state << 5;
    return state % limit;
}
static BOOL isChance(uint32_t percent) { return randomBelow(100) < percent; }
static uint32_t texel(uint32_t number, uint32_t place) { return (number + 1) * 1000 + place; }  // place: the texel's number in the texture
enum { kSecondLevel = 500, kDepthRange = 1 << 16 };  // the first texel's place there; depth values are divided by this
// sizes that differ between textures: more rows, or columns where there is only one row
static uint32_t extraSize(const Shape *shape, uint32_t number) {
    const BOOL isReadOnly = shape->form == kSamples || shape->form == kBuffer || (shape->holds == kNumbers && (shape->form == kLine || shape->metalType == MTLTextureType2D));
    return isReadOnly ? 4 * (number % 4) : 0;
}
static uint32_t heightOf(const Shape *shape, uint32_t number) { return shape->rows > 1 ? shape->rows + extraSize(shape, number) : 1; }
static uint32_t widthOf(const Shape *shape, uint32_t number) { return shape->rows > 1 ? shape->side : shape->side + extraSize(shape, number); }

static id<MTLDevice> device;
static uint32_t texelBits(const Shape *shape, uint32_t value) {
    const float number = shape->holds == kDepth ? (float)value / kDepthRange : value;
    uint32_t bits = value;
    if (shape->holds != kNumbers) memcpy(&bits, &number, sizeof bits);
    return bits;
}
enum { kRow = 512, kSampleCount = 4 };
static id<MTLBuffer> levelTexels(const Shape *shape, uint32_t number, uint32_t level) {  // slices one after the other
    const uint32_t side = shape->side >> level, rows = MAX(shape->rows >> level, 1), height = MAX(heightOf(shape, number) >> level, 1), size = shape->format == MTLPixelFormatR16Uint ? 2 : 4;
    id<MTLBuffer> buffer = [device newBufferWithLength:kRow * height * shape->slices * shape->faces options:MTLResourceStorageModeShared];
    for (uint32_t s = 0; s < shape->slices * shape->faces; s++)
        for (uint32_t y = 0; y < rows; y++)
            for (uint32_t x = 0; x < side; x++) {
                const uint32_t bits = texelBits(shape, texel(number, level * kSecondLevel + (s * rows + y) * side + x));
                memcpy((char *)buffer.contents + (s * height + y) * kRow + x * size, &bits, size);
            }
    return buffer;
}
static void clearSamples(id<MTLTexture> texture, uint32_t value, id<MTLCommandBuffer> commands) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(value, 0, 0, 0);
    [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
}
static void copyLevels(id<MTLTexture> texture, const Shape *shape, uint32_t number, id<MTLCommandBuffer> commands) {
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (uint32_t level = 0; level < shape->levels; level++) {
        const NSUInteger width = texture.width >> level, height = MAX(texture.height >> level, 1), slices = shape->form == kVolume ? 1 : shape->slices * shape->faces;
        id<MTLBuffer> texels = levelTexels(shape, number, level);
        for (NSUInteger s = 0; s < slices; s++)
            [blit copyFromBuffer:texels sourceOffset:s * kRow * height sourceBytesPerRow:kRow sourceBytesPerImage:kRow * height sourceSize:MTLSizeMake(width, height, texture.depth)
                       toTexture:texture destinationSlice:s destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
    [blit endEncoding];
}
static id<MTLTexture> newTexture(const Shape *shape, uint32_t number, id<MTLCommandBuffer> commands) {
    if (shape->form == kBuffer) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:shape->format width:widthOf(shape, number) resourceOptions:MTLResourceStorageModeShared
                                                                                         usage:MTLTextureUsageShaderRead];
        return [levelTexels(shape, number, 0) newTextureWithDescriptor:d offset:0 bytesPerRow:kRow];
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = shape->metalType, d.pixelFormat = shape->format, d.width = widthOf(shape, number), d.height = heightOf(shape, number);
    d.mipmapLevelCount = shape->levels, d.storageMode = MTLStorageModePrivate;
    if (shape->form == kVolume) d.depth = shape->slices;
    else d.arrayLength = shape->slices;
    if (shape->form == kSamples) d.sampleCount = kSampleCount, d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    if (shape->form == kSamples) clearSamples(texture, texel(number, 0), commands);
    else copyLevels(texture, shape, number, commands);
    return texture;
}

typedef uint32_t (^Value)(uint32_t i);
typedef struct { NSString *text; Value value; } Term;
typedef struct { NSString *text; Value at; } Place;  // at: nil if a loop's `n` gives the place
static Place randomPlace(uint32_t count, BOOL isInLoop) {
    const uint32_t fixed = randomBelow(count), step = 1 + randomBelow(3), shift = randomBelow(4);
    switch (randomBelow(isInLoop ? 5 : 4)) {
        case 0: return (Place){[NSString stringWithFormat:@"%u", fixed], ^(uint32_t i) { return fixed; }};
        case 1: return (Place){[NSString stringWithFormat:@"(pick + %u) %% %u", step, count], ^(uint32_t i) { return (kPick + step) % count; }};
        case 2: return (Place){[NSString stringWithFormat:@"(i >> %u) %% %u", shift, count], ^(uint32_t i) { return (i >> shift) % count; }};
        case 3: return (Place){[NSString stringWithFormat:@"(i * %u + pick) %% %u", step, count], ^(uint32_t i) { return (i * step + kPick) % count; }};
        default: return (Place){[NSString stringWithFormat:@"n %% %u", count], nil};
    }
}
typedef struct {  // one access: the texel's x and y come from i + step, its layer, face or z from i / 2
    const Shape *shape;
    NSString *texture;  // an expression of the shape's type
    Value number;       // of the texture that it gives
    uint32_t side, rows, level, step;
} Access;
static uint32_t slicesOf(const Shape *shape) { return shape->slices * shape->faces; }
static NSString *sliceText(const Shape *shape) {  // the layer behind the coordinates
    if (shape->form == kCube) return shape->slices > 1 ? [NSString stringWithFormat:@", (i >> 1) %% %u / 6", slicesOf(shape)] : @"";
    return shape->form != kVolume && shape->slices > 1 ? [NSString stringWithFormat:@", (i >> 1) %% %u", shape->slices] : @"";
}
static NSString *faceText(const Shape *shape) { return [NSString stringWithFormat:@"(i >> 1) %% %u %% 6", slicesOf(shape)]; }
static NSString *spotText(Access a) { return [NSString stringWithFormat:@"spot(i + %u, %u, %u)", a.step, a.side, a.rows]; }
static uint32_t placeAt(Access a, uint32_t i, uint32_t x, uint32_t y) {
    return a.shape->form == kSamples ? 0 : a.level * kSecondLevel + ((i >> 1) % slicesOf(a.shape) * a.rows + y) * a.side + x;
}
static uint32_t xAt(Access a, uint32_t i) { return (i + a.step) % a.side; }
static uint32_t yAt(Access a, uint32_t i) { return (i + a.step) / a.side % a.rows; }
static NSString *asNumber(const Shape *shape, NSString *value) { return [NSString stringWithFormat:shape->holds == kDepth ? @"uint(%@ * 65536)" : @"uint(%@.x)", value]; }

static NSString *texelText(Access a) {
    NSString *spot = spotText(a), *layer = sliceText(a.shape);
    switch (a.shape->form) {
        case kLine: return [NSString stringWithFormat:@"%@.x%@", spot, layer];
        case kBuffer: return [spot stringByAppendingString:@".x"];
        case kSamples: return [spot stringByAppendingFormat:@", i %% %u", kSampleCount];
        case kVolume: return [NSString stringWithFormat:@"uint3(%@, (i >> 1) %% %u)", spot, a.shape->slices];
        case kCube: return [NSString stringWithFormat:@"%@, %@%@", spot, faceText(a.shape), layer];
        case kSquare: return [spot stringByAppendingString:layer];
    }
}
static Term readOf(Access a) {
    NSString *level = a.shape->levels > 1 ? [NSString stringWithFormat:@", %u", a.level] : @"";
    return (Term){asNumber(a.shape, [NSString stringWithFormat:@"%@.read(%@%@)", a.texture, texelText(a), level]),
                  ^(uint32_t i) { return texel(a.number(i), placeAt(a, i, xAt(a, i), yAt(a, i))); }};
}
static NSString *coordinatesText(Access a, BOOL isOutside) {
    NSString *flat = [NSString stringWithFormat:isOutside ? @"(float2(%@) + 0.5) / float2(%u, %u) + 2" : @"(float2(%@) + 0.5) / float2(%u, %u)", spotText(a), a.side, a.rows];
    const uint32_t slices = a.shape->slices;
    if (a.shape->form == kLine) return [NSString stringWithFormat:@"(%@).x", flat];
    if (a.shape->form == kVolume) return [NSString stringWithFormat:@"float3(%@, (float((i >> 1) %% %u) + 0.5) / %u)", flat, slices, slices];
    if (a.shape->form == kCube) return [NSString stringWithFormat:@"towards(%@, %@)", faceText(a.shape), flat];
    return flat;
}
static NSString *levelText(Access a) {  // gradients that are a texel of the level long, one along each axis, choose exactly that level, too
    if (a.shape->form == kLine) return @"";
    if (a.shape->form == kCube || !isChance(30)) return [NSString stringWithFormat:@", level(%u)", a.level];
    return [NSString stringWithFormat:a.shape->form == kVolume ? @", gradient3d(float3(1.0 / %u, 0, 0), float3(0, 1.0 / %u, 0))" : @", gradient2d(float2(1.0 / %u, 0), float2(0, 1.0 / %u))", a.side, a.side];
}
static uint32_t clamped(int64_t place, uint32_t count) { return place < 0 ? 0 : place >= count ? count - 1 : (uint32_t)place; }
static Term sampleOf(Access a) {  // sampler 1 clamps to zero, so that a place outside tells which sampler was used
    const BOOL canLeave = a.shape->holds != kNumbers && a.shape->form != kCube, isOutside = canLeave && isChance(25), isFixed = isChance(50);
    const BOOL isMoved = canLeave && !isOutside && a.shape->form == kSquare && isChance(30);
    uint32_t sampler = randomBelow(3), used = isFixed ? sampler : (kPick + sampler) % 3;
    const BOOL isKnownLimit = used == 1 && a.shape->holds == kNumbers && a.shape->form != kCube;  // borders of integer textures, see FIXES.md
    if (isKnownLimit) sampler = (sampler + 1) % 3, used = 2;
    const int right = isMoved ? (int)randomBelow(4) - 2 : 0, down = isMoved ? (int)randomBelow(4) - 2 : 0;
    NSString *how = [NSString stringWithFormat:isFixed ? @"samplers[%u]" : @"samplers[(pick + %u) %% 3]", sampler];
    NSString *offset = isMoved ? [NSString stringWithFormat:@", int2(%d, %d)", right, down] : @"";
    NSString *text = [NSString stringWithFormat:@"%@.sample(%@, %@%@%@%@)", a.texture, how, coordinatesText(a, isOutside), sliceText(a.shape), levelText(a), offset];
    return (Term){asNumber(a.shape, text), ^(uint32_t i) {
        const int64_t x = isOutside ? a.side : (int64_t)xAt(a, i) + right, y = isOutside ? a.rows : (int64_t)yAt(a, i) + down;
        const uint32_t nearestX = clamped(x, a.side), nearestY = clamped(y, a.rows);
        return used == 1 && (nearestX != x || nearestY != y) ? 0u : texel(a.number(i), placeAt(a, i, nearestX, nearestY));
    }};
}
typedef enum { kEdge, kZero, kSameTexel } Beyond;  // what a sampler gives two whole textures further on
typedef struct { const char *name, *settings; BOOL isSmooth; Beyond beyond; } OwnSampler;
static const OwnSampler kOwnSamplers[] = {
    {"sharp", "mip_filter::nearest", NO, kEdge},
    {"sharpAround", "address::repeat, mip_filter::nearest", NO, kSameTexel},
    {"sharpZero", "address::clamp_to_zero, mip_filter::nearest", NO, kZero},
    {"smooth", "filter::linear, mip_filter::nearest", YES, kEdge},
    {"smoothAround", "address::repeat, filter::linear, mip_filter::nearest", YES, kSameTexel},
    {"smoothMirror", "address::mirrored_repeat, filter::linear, mip_filter::nearest", YES, kSameTexel},
};
enum { kOwnSamplerCount = sizeof kOwnSamplers / sizeof *kOwnSamplers };
static NSString *ownSamplers(void) {
    NSMutableString *text = [NSMutableString string];
    for (int k = 0; k < kOwnSamplerCount; k++) [text appendFormat:@"constexpr sampler %s(%s);\n", kOwnSamplers[k].name, kOwnSamplers[k].settings];
    return text;
}
static BOOL suits(OwnSampler sampler, const Shape *shape) {
    return shape->holds != kNumbers || (!sampler.isSmooth && (sampler.beyond != kZero || shape->form == kCube));  // without FIXES.md's limit, as above
}
static Term ownSampleOf(Access a) {  // with a sampler of the shader; smooth ones give a texel, too, at its center
    const BOOL isOutside = a.shape->holds != kNumbers && a.shape->form != kCube && isChance(40);
    OwnSampler sampler;
    do sampler = kOwnSamplers[randomBelow(kOwnSamplerCount)]; while (!suits(sampler, a.shape));
    const Beyond beyond = sampler.beyond;
    NSString *text = [NSString stringWithFormat:@"%@.sample(%s, %@%@%@)", a.texture, sampler.name, coordinatesText(a, isOutside), sliceText(a.shape), levelText(a)];
    return (Term){asNumber(a.shape, text), ^(uint32_t i) {
        if (isOutside && beyond == kZero) return 0u;
        const BOOL isLast = isOutside && beyond == kEdge;
        return texel(a.number(i), placeAt(a, i, isLast ? a.side - 1 : xAt(a, i), isLast ? a.rows - 1 : yAt(a, i)));
    }};
}
static Term gatherOf(Access a) {  // the 2x2 texels right of and below a texel, or the last ones of the row or column; maybe each compared with a limit
    static const struct { const char *name; uint32_t x, y; } kParts[] = {{"x", 0, 1}, {"y", 1, 1}, {"z", 1, 0}, {"w", 0, 0}};
    const uint32_t part = randomBelow(4), last = a.side - 1, right = kParts[part].x, below = kParts[part].y, limit = texel(randomBelow(4), 10);
    const BOOL isDepth = a.shape->holds == kDepth, isCompared = isDepth && isChance(50);
    NSString *where = [NSString stringWithFormat:@"(float2(%@) + 1) / %u%@", spotText(a), a.side, sliceText(a.shape)];
    NSString *four = isCompared ? [NSString stringWithFormat:@"%@.gather_compare(isBelow, %@, %u / 65536.0)", a.texture, where, limit] : [NSString stringWithFormat:@"%@.gather(samplers[2], %@)", a.texture, where];
    NSString *text = [NSString stringWithFormat:isDepth && !isCompared ? @"uint(%@.%s * 65536)" : @"uint(%@.%s)", four, kParts[part].name];
    return (Term){text, ^(uint32_t i) {
        const uint32_t value = texel(a.number(i), placeAt(a, i, MIN(xAt(a, i) + right, last), MIN(yAt(a, i) + below, last)));
        return isCompared ? (uint32_t)(limit < value) : value;
    }};
}
static Term comparisonOf(Access a) {  // with a texel of the texture number `limit`
    const uint32_t limit = texel(randomBelow(4), a.level * kSecondLevel + 10);
    NSString *text = [NSString stringWithFormat:@"uint(%@.sample_compare(isBelow, %@%@, %u / 65536.0, level(%u)))", a.texture, coordinatesText(a, NO), sliceText(a.shape), limit, a.level];
    return (Term){text, ^(uint32_t i) { return (uint32_t)(limit < texel(a.number(i), placeAt(a, i, xAt(a, i), yAt(a, i)))); }};
}
static Term sizeOf(Access a) {
    const Shape *shape = a.shape;
    const uint32_t way = randomBelow(3);
    if (way == 0 && shape->form == kSamples) return (Term){[a.texture stringByAppendingString:@".get_num_samples()"], ^(uint32_t i) { return (uint32_t)kSampleCount; }};
    if (way == 0 && shape->form != kVolume && shape->slices > 1) return (Term){[a.texture stringByAppendingString:@".get_array_size()"], ^(uint32_t i) { return shape->slices; }};
    if (way == 0 && shape->form == kVolume) return (Term){[a.texture stringByAppendingString:@".get_depth()"], ^(uint32_t i) { return shape->slices; }};
    if (way == 0 && shape->form == kSquare) return (Term){[a.texture stringByAppendingString:@".get_num_mip_levels()"], ^(uint32_t i) { return shape->levels; }};
    if (shape->rows == 1) return (Term){[a.texture stringByAppendingString:@".get_width()"], ^(uint32_t i) { return widthOf(shape, a.number(i)); }};
    return (Term){[a.texture stringByAppendingString:@".get_height()"], ^(uint32_t i) { return heightOf(shape, a.number(i)); }};
}
static Term accessTo(const Shape *shape, NSString *texture, Value number) {
    const uint32_t level = randomBelow(shape->levels), way = randomBelow(100);
    const Access a = {shape, texture, number, shape->side >> level, MAX(shape->rows >> level, 1), level, randomBelow(5)};
    const BOOL isWhole = !extraSize(shape, 1), isSampled = isWhole && shape->form != kSamples && shape->form != kBuffer;
    if (way < 10) return sizeOf(a);
    if (way < 25 && isSampled && shape->form == kSquare && !level) return gatherOf(a);
    if (way < 45 && shape->holds == kDepth) return comparisonOf(a);
    if (way < 75 && isSampled) return getenv("OWN") && isChance(70) ? ownSampleOf(a) : sampleOf(a);
    return readOf(a);
}
static NSString *arrayType(Group *g) { return [NSString stringWithFormat:@"array<%s, %u>", g.shape->type, g.count]; }

typedef struct { NSMutableString *helpers, *body; NSMutableArray<Value> *steps; NSMutableArray<NSString *> *texts; uint32_t helperCount; } Shader;  // steps: what each adds to r
static NSString *maybeNotInlined(void) { return isChance(30) ? @"__attribute__((noinline)) " : @""; }
static Group *partnerOf(Group *g, NSArray<Group *> *groups) {  // another argument with textures of the same shape
    for (Group *other in groups) if (other != g && other.shape == g.shape) return other;
    return nil;
}
static Term choiceBetween(Group *g, Group *partner) {  // each side a texture or an array's element, in either order
    const uint32_t bit = randomBelow(3);
    Group *sides[] = {g, partner};
    NSString *texts[2];
    Value numbers[2];
    for (int k = 0; k < 2; k++) {
        const Place place = sides[k].isArray ? randomPlace(sides[k].count, NO) : (Place){nil, ^(uint32_t i) { return 0u; }};
        const uint32_t first = sides[k].firstNumber;
        texts[k] = sides[k].isArray ? [NSString stringWithFormat:@"%@[%@]", sides[k].name, place.text] : sides[k].name;
        numbers[k] = ^(uint32_t i) { return first + place.at(i); };
    }
    const uint32_t onOne = randomBelow(2);
    const Value one = numbers[onOne], zero = numbers[!onOne];
    return accessTo(g.shape, [NSString stringWithFormat:@"(i >> %u & 1 ? %@ : %@)", bit, texts[onOne], texts[!onOne]], ^(uint32_t i) { return i >> bit & 1 ? one(i) : zero(i); });
}
// A variable that gets one of three values in branches with something else to do; NOTE() keeps the compiler from turning them into plain choices.
static Value setInBranches(Shader *shader, NSString *type, NSString *name, const NSString *__strong texts[3], const Value values[3]) {
    const uint32_t outer = randomBelow(4), inner = randomBelow(4), form = randomBelow(6);
    const Value first = values[0], second = values[1], third = values[2];
    NSString *isOuter = [NSString stringWithFormat:@"i >> %u & 1", outer], *isInner = [NSString stringWithFormat:@"i >> %u & 1", inner];
    [shader->body appendFormat:@"    %@ %@ = %@;\n    ", type, name, texts[0]];
    switch (form) {
        case 0: [shader->body appendFormat:@"if (%@) { %@ = %@; if (%@) NOTE(1); else NOTE(2); }\n", isOuter, name, texts[1], isInner]; break;
        case 1: [shader->body appendFormat:@"if (%@) { %@ = %@; for (uint k = 0; k < (i & 3); k++) NOTE(k); }\n", isOuter, name, texts[1]]; break;
        case 2: [shader->body appendFormat:@"if (%@) { if (%@) %@ = %@; else %@ = %@; NOTE(1); }\n", isOuter, isInner, name, texts[2], name, texts[1]]; break;
        case 3: [shader->body appendFormat:@"if (%@) { %@ = %@; if (%@) { %@ = %@; NOTE(1); } else NOTE(2); }\n", isOuter, name, texts[1], isInner, name, texts[2]]; break;
        case 4: [shader->body appendFormat:@"if (%@) %@ = %@; else if (%@) { %@ = %@; NOTE(1); } else NOTE(2);\n", isOuter, name, texts[1], isInner, name, texts[2]]; break;
        default: [shader->body appendFormat:@"switch (i >> %u & 3) { case 1: %@ = %@; NOTE(1); break; case 2: %@ = %@; break; case 3: NOTE(2); }\n", outer, name, texts[1], name, texts[2]];
    }
    return ^(uint32_t i) {
        const BOOL isIn = i >> outer & 1, isThird = i >> inner & 1;
        if (form < 2) return isIn ? second(i) : first(i);
        if (form < 4) return !isIn ? first(i) : isThird ? third(i) : second(i);
        if (form == 4) return isIn ? second(i) : isThird ? third(i) : first(i);
        const uint32_t side = i >> outer & 3;
        return side == 1 ? second(i) : side == 2 ? third(i) : first(i);
    };
}
static Term nestedAccess(Shader *shader, Group *g) {
    const uint32_t firstNumber = g.firstNumber;
    const BOOL isNumber = isChance(50);
    NSString *name = [NSString stringWithFormat:@"%c%u", isNumber ? 'q' : 'c', shader->helperCount++];
    NSString *texts[3];
    Value values[3];
    for (int k = 0; k < 3; k++) {
        const Place place = randomPlace(g.count, NO);
        texts[k] = isNumber ? place.text : [NSString stringWithFormat:@"%@[%@]", g.name, place.text], values[k] = place.at;
    }
    const Value number = setInBranches(shader, isNumber ? @"uint" : @(g.shape->type), name, texts, values);
    return accessTo(g.shape, isNumber ? [NSString stringWithFormat:@"%@[%@]", g.name, name] : name, ^(uint32_t i) { return firstNumber + number(i); });
}
static Term randomAccess(Shader *shader, NSArray<Group *> *groups, Value *loopNumber) {
    Group *g = groups[randomBelow((uint32_t)groups.count)];
    Group *partner = getenv("MIXED") ? partnerOf(g, groups) : nil;
    if (partner && isChance(60)) return choiceBetween(g, partner);
    const uint32_t first = g.firstNumber;
    if (!g.isArray) return accessTo(g.shape, g.name, ^(uint32_t i) { return first; });
    if (getenv("NESTED") && isChance(70)) return nestedAccess(shader, g);
    const Place place = randomPlace(g.count, loopNumber != NULL);
    const uint32_t count = g.count;
    __block uint32_t turn = 0;
    const Value number = place.at ? ^(uint32_t i) { return first + place.at(i); } : ^(uint32_t i) { return first + turn % count; };
    if (loopNumber) *loopNumber = ^(uint32_t n) { return turn = n; };
    NSString *element = [NSString stringWithFormat:@"%@[%@]", g.name, place.text];
    const uint32_t way = randomBelow(6);
    if (way == 0) {  // a function that gets the texture
        const Term inner = accessTo(g.shape, @"t", number);
        [shader->helpers appendFormat:@"%@static uint helper%u(%s t, thread const array<sampler, 3> &samplers, uint i, uint pick) { return %@; }\n", maybeNotInlined(), shader->helperCount, g.shape->type, inner.text];
        return (Term){[NSString stringWithFormat:@"helper%u(%@, samplers, i, pick)", shader->helperCount++, element], inner.value};
    }
    if (way == 1) {  // a function that gets the array, by reference or by value
        const Term inner = accessTo(g.shape, [NSString stringWithFormat:@"t[%@]", place.text], number);
        [shader->helpers appendString:maybeNotInlined()];
        [shader->helpers appendFormat:isChance(50) ? @"static uint helper%u(thread const %@ &t, " : @"static uint helper%u(%@ t, ", shader->helperCount, arrayType(g)];
        [shader->helpers appendFormat:@"thread const array<sampler, 3> &samplers, uint i, uint pick, uint n) { return %@; }\n", inner.text];
        return (Term){[NSString stringWithFormat:@"helper%u(%@, samplers, i, pick, %@)", shader->helperCount++, g.name, loopNumber ? @"n" : @"0"], inner.value};
    }
    if (way == 2 && place.at) {  // a choice between two elements
        const uint32_t other = randomBelow(count), bit = randomBelow(3);
        NSString *chosen = [NSString stringWithFormat:@"(i >> %u & 1 ? %@ : %@[%u])", bit, element, g.name, other];
        return accessTo(g.shape, chosen, ^(uint32_t i) { return i >> bit & 1 ? number(i) : first + other; });
    }
    return accessTo(g.shape, element, number);
}
static void noteStep(Shader *shader, NSString *text, Value value) { [shader->texts addObject:text], [shader->steps addObject:value]; }
static void addStep(Shader *shader, NSArray<Group *> *groups) {
    const uint32_t kind = randomBelow(6);
    if (kind == 0) {  // a loop
        Value turn = nil;
        const Term term = randomAccess(shader, groups, &turn);
        [shader->body appendFormat:@"    for (uint n = 0; n < 3; n++) STEP(%@);\n", term.text];
        for (uint32_t n = 0; n < 3; n++) noteStep(shader, term.text, ^(uint32_t i) { if (turn) turn(n); return term.value(i); });
        return;
    }
    const Term term = randomAccess(shader, groups, NULL);
    if (kind == 1) {  // branches
        const uint32_t bit = randomBelow(4);
        const Term other = randomAccess(shader, groups, NULL);
        [shader->body appendFormat:@"    if (i >> %u & 1) STEP(%@); else STEP(%@);\n", bit, term.text, other.text];
        noteStep(shader, [NSString stringWithFormat:@"%@ OR %@", term.text, other.text], ^(uint32_t i) { return i >> bit & 1 ? term.value(i) : other.value(i); });
        return;
    }
    [shader->body appendFormat:@"    STEP(%@);\n", term.text];
    noteStep(shader, term.text, term.value);
}

static int wrongSteps(const Shader *shader, const uint32_t *stored) {  // stored: the steps of all threads, one after the other
    int wrongThreads = 0;
    for (uint32_t k = 0; k < shader->steps.count; k++) {
        uint32_t wrong = 0, first = 0, wanted = 0;
        for (uint32_t i = kThreads; i-- > 0;) {
            const uint32_t value = shader->steps[k](i);
            if (stored[k * kThreads + i] != value) wrong++, first = i, wanted = value;
        }
        if (wrong) printf("  step %u: %u wrong, first thread %u: %u, not %u: %s\n", k, wrong, first, stored[k * kThreads + first], wanted, shader->texts[k].UTF8String);
        wrongThreads += wrong;
    }
    return wrongThreads;
}
static NSString *addGroup(NSMutableArray<Group *> *groups, NSMutableArray<id<MTLTexture>> *textures, id<MTLCommandBuffer> commands, const Shape *shape, uint32_t count, BOOL isArray) {
    uint32_t taken = 0;
    for (Group *g in groups) taken |= ((1u << g.count) - 1) << g.place;
    Group *group = [Group new];
    group.shape = shape, group.isArray = isArray, group.count = count;
    const uint32_t mask = (1u << count) - 1;
    do group.place = randomBelow(kMaxPlaces + 1 - count); while (taken & mask << group.place);
    group.firstNumber = (uint32_t)textures.count, group.name = [NSString stringWithFormat:@"t%u", (uint32_t)groups.count];
    for (uint32_t e = 0; e < count; e++) [textures addObject:newTexture(shape, group.firstNumber + e, commands)];
    [groups addObject:group];
    return [NSString stringWithFormat:@"%@ %@ [[texture(%u)]]", isArray ? arrayType(group) : @(shape->type), group.name, group.place];  // its declaration
}
static int runSeed(uint32_t seed) {  // the number of wrong threads, or -1
    state = seed * 2654435761u + 1;
    const int drawn = (int)randomBelow(3), stage = getenv("TESSELLATED") ? 3 : drawn;
    NSMutableArray<Group *> *groups = [NSMutableArray array];
    NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
    NSMutableString *arguments = [NSMutableString string];
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    const BOOL isMixed = getenv("MIXED") != NULL;
    for (uint32_t g = 0, count = 1 + randomBelow(isMixed ? 2 : 4); g < count; g++) {
        const Shape *shape = &kShapes[randomBelow(kShapeCount)];
        const BOOL isArray = isChance(70), isPartnerArray = isMixed && isChance(30);
        [arguments appendFormat:@"%@, ", addGroup(groups, textures, commands, shape, isArray ? 1 + randomBelow(5) : 1, isArray)];
        if (isMixed) [arguments appendFormat:@"%@, ", addGroup(groups, textures, commands, shape, isPartnerArray ? 1 + randomBelow(4) : 1, isPartnerArray)];
    }
    const uint32_t samplerPlace = randomBelow(14);
    [arguments appendFormat:@"array<sampler, 3> samplers [[sampler(%u)]], device uint *out [[buffer(0)]], constant uint &pick [[buffer(1)]]", samplerPlace];
    Shader shader = {[NSMutableString string], [NSMutableString string], [NSMutableArray array], [NSMutableArray array], 0};
    for (uint32_t s = 0, count = 1 + randomBelow(5); s < count; s++) addStep(&shader, groups);
    if (isChance(40)) {  // an array of the same kind that nothing uses, before or after the others; two places are always free
        NSString *unused = addGroup(groups, textures, commands, groups[randomBelow((uint32_t)groups.count)].shape, 1 + randomBelow(2), YES);
        if (isChance(50)) [arguments insertString:[unused stringByAppendingString:@", "] atIndex:0];
        else [arguments appendFormat:@", %@", unused];
    }
    NSString *format = stage == 0 ? @"kernel void run(uint i [[thread_position_in_grid]], %@) {\n    uint r = 0;\n%@    FINISH;\n}\n"
                       : stage == 1 ? @"fragment float4 run(float4 p [[position]], %@) {\n    const uint i = uint(p.y) * 8 + uint(p.x);\n    uint r = 0;\n%@    FINISH;\n    return 1;\n}\n"
                       : stage == 3 ? @"[[patch(triangle, 3)]] vertex float4 run(uint i [[patch_id]], %@) {\n    uint r = 0;\n%@    FINISH;\n    return float4(0, 0, 0, 1);\n}\n"
                       : @"struct Out { float4 p [[position]]; float size [[point_size]]; };\nvertex Out run(uint i [[vertex_id]], %@) {\n    uint r = 0;\n%@    FINISH;\n    return {float4(0), 1};\n}\n";
    const BOOL isApart = getenv("APART") != NULL;
    NSString *store = isApart ? @"#define STEP(...) (out[r++ * 64 + i] = __VA_ARGS__)\n#define FINISH\n" : @"#define STEP(...) (r = r * 7 + __VA_ARGS__)\n#define FINISH out[i] = r\n";
    if (getenv("NESTED")) store = [store stringByAppendingFormat:@"#define NOTE(x) (out[%u + i] = (x))\n", kThreads * (uint32_t)shader.steps.count];
    NSString *source = [NSString stringWithFormat:@"%@%@#include <metal_stdlib>\nusing namespace metal;\nconstexpr sampler isBelow(compare_func::less, mip_filter::nearest);\n%@static uint2 spot(uint i, uint side, uint rows) { return uint2(i %% side, i / side %% rows); }\n"
        "static float3 towards(uint face, float2 at) {\n    const float u = at.x * 2 - 1, v = at.y * 2 - 1;\n    return face < 2 ? (face ? float3(-1, -v, u) : float3(1, -v, -u)) : face < 4 ? (face == 3 ? float3(u, -1, -v) : float3(u, 1, v))\n"
        "        : (face == 5 ? float3(-u, -v, -1) : float3(u, -v, 1));\n}\n%@%@"
        "vertex float4 whole(uint i [[vertex_id]]) { return float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1); }\nfragment float4 white() { return 1; }\n",
        reproUniqueComment(), store, ownSamplers(), shader.helpers, [NSString stringWithFormat:format, arguments, shader.body]];
    if (getenv("SHOW")) printf("%s\n", source.UTF8String);
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (!library) return printf("%u: %s\n", seed, error.localizedDescription.UTF8String), -1;
    id<MTLFunction> function = [library newFunctionWithName:@"run"];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if (stage) d.vertexFunction = stage >= 2 ? function : [library newFunctionWithName:@"whole"], d.fragmentFunction = stage >= 2 ? [library newFunctionWithName:@"white"] : function;
    id pipeline = stage ? [device newRenderPipelineStateWithDescriptor:d error:&error] : (id)[device newComputePipelineStateWithFunction:function error:&error];
    if (!pipeline) return printf("%u: not built: %s\n", seed, error.localizedDescription.UTF8String), -1;
    if (getenv("BUILD") || stage == 3) return printf("%u: built\n", seed), 0;
    id<MTLBuffer> out = [device newBufferWithLength:kThreads * 4 * (shader.steps.count + 1) options:MTLResourceStorageModeShared];
    const uint32_t pick = kPick;
    id<MTLSamplerState> samplers[3];
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.mipFilter = MTLSamplerMipFilterNearest;
    for (int s = 0; s < 3; s++) {
        sd.sAddressMode = sd.tAddressMode = sd.rAddressMode = s == 1 ? MTLSamplerAddressModeClampToZero : MTLSamplerAddressModeClampToEdge;
        samplers[s] = [device newSamplerStateWithDescriptor:sd];
    }
    if (stage) {
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:pipeline];
        for (Group *g in groups)
            for (uint32_t k = 0; k < g.count; k++) stage == 1 ? [e setFragmentTexture:textures[g.firstNumber + k] atIndex:g.place + k] : [e setVertexTexture:textures[g.firstNumber + k] atIndex:g.place + k];
        if (stage == 1) [e setFragmentSamplerStates:samplers withRange:NSMakeRange(samplerPlace, 3)], [e setFragmentBuffer:out offset:0 atIndex:0], [e setFragmentBytes:&pick length:4 atIndex:1];
        else [e setVertexSamplerStates:samplers withRange:NSMakeRange(samplerPlace, 3)], [e setVertexBuffer:out offset:0 atIndex:0], [e setVertexBytes:&pick length:4 atIndex:1];
        [e drawPrimitives:stage == 2 ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:stage == 2 ? kThreads : 3];
        [e endEncoding];
    } else {
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        for (Group *g in groups)
            for (uint32_t k = 0; k < g.count; k++) [e setTexture:textures[g.firstNumber + k] atIndex:g.place + k];
        [e setSamplerStates:samplers withRange:NSMakeRange(samplerPlace, 3)], [e setBuffer:out offset:0 atIndex:0], [e setBytes:&pick length:4 atIndex:1];
        [e dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [e endEncoding];
    }
    reproRun(commands);
    const uint32_t *got = out.contents;
    if (isApart) {
        const int wrong = wrongSteps(&shader, got);
        return printf("%u %s: %s\n", seed, stage == 0 ? "kernel" : stage == 1 ? "fragment" : "vertex", wrong ? "WRONG" : "right"), wrong;
    }
    int wrong = 0;
    NSMutableString *shown = [NSMutableString string];
    for (uint32_t i = 0; i < kThreads; i++) {
        uint32_t wanted = 0;
        for (Value value in shader.steps) wanted = wanted * 7 + value(i);
        if (got[i] == wanted) continue;
        if (wrong++ < 4) [shown appendFormat:@"  thread %u: %u, not %u\n", i, got[i], wanted];
    }
    printf("%u %s, %lu texture(s), %lu step(s): %s", seed, stage == 0 ? "kernel" : stage == 1 ? "fragment" : "vertex", textures.count, shader.steps.count, wrong ? "WRONG" : "right\n");
    if (wrong) printf(" (%d of %d)\n%s", wrong, kThreads, getenv("SHOW") ? shown.UTF8String : "");
    return wrong;
}

int main(int argc, char **argv) {
    if (argc < 3) return printf("handlefuzz <first seed> <last seed> [GPU name]\n"), 64;
    setvbuf(stdout, NULL, _IOLBF, 0);  // a crashed compiler ends the process where it runs in it
    char *name[] = {argv[0], argc > 3 ? argv[3] : NULL, NULL};
    device = reproDevice(argc > 3 ? 2 : 1, name, "Intel");
    if (!device) return printf("no such GPU\n"), 77;
    int faults = 0, count = 0;
    for (uint32_t seed = (uint32_t)atoi(argv[1]); seed <= (uint32_t)atoi(argv[2]); seed++, count++) @autoreleasepool { faults += runSeed(seed) != 0; }
    printf("%d seeds, %d wrong or not built\n", count, faults);
    return faults != 0;
}
