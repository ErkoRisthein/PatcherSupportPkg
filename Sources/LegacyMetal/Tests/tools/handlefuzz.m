// handlefuzz: random ways to get at textures and samplers, in random kernels, vertex and fragment functions, compared with what the CPU put into them.
// Single textures and arrays of them (2D, 2D array, 3D and cube, of integers, floats and depth, some with a second level) at random places, read, sampled,
// gathered, compared or asked for their size at an element that is fixed, that a constant picks, that each thread picks or that a loop counts, in
// branches, in functions that get the array or the texture, and through a choice between two. Shaders only read, and loops have fixed ends, so that a fault shows as a wrong number.
// handlefuzz <first seed> <last seed> [GPU name] [SHOW=1: print the shaders] [BUILD=1: build them without running]
#import "../repro.h"

enum { kSide = 8, kThreads = kSide * kSide, kPick = 1, kMaxPlaces = 31 };
typedef enum { kNumbers, kFloats, kDepth } Holds;
typedef struct { const char *type; MTLTextureType metalType; MTLPixelFormat format; uint32_t side, slices, faces, levels; Holds holds; } Shape;  // slices: layers, or a 3D texture's depth
static const Shape kShapes[] = {
    {"texture2d<uint>", MTLTextureType2D, MTLPixelFormatR32Uint, 8, 1, 1, 2, kNumbers},
    {"texture2d<float>", MTLTextureType2D, MTLPixelFormatR32Float, 8, 1, 1, 2, kFloats},
    {"texture2d<int>", MTLTextureType2D, MTLPixelFormatR32Sint, 8, 1, 1, 1, kNumbers},
    {"texture2d<ushort>", MTLTextureType2D, MTLPixelFormatR16Uint, 8, 1, 1, 2, kNumbers},
    {"texture2d_array<uint>", MTLTextureType2DArray, MTLPixelFormatR32Uint, 4, 3, 1, 1, kNumbers},
    {"texture2d_array<float>", MTLTextureType2DArray, MTLPixelFormatR32Float, 4, 3, 1, 2, kFloats},
    {"texture3d<uint>", MTLTextureType3D, MTLPixelFormatR32Uint, 4, 4, 1, 1, kNumbers},
    {"texture3d<float>", MTLTextureType3D, MTLPixelFormatR32Float, 4, 4, 1, 1, kFloats},
    {"texturecube<float>", MTLTextureTypeCube, MTLPixelFormatR32Float, 4, 1, 6, 1, kFloats},
    {"texturecube<uint>", MTLTextureTypeCube, MTLPixelFormatR32Uint, 4, 1, 6, 1, kNumbers},
    {"depth2d<float>", MTLTextureType2D, MTLPixelFormatDepth32Float, 8, 1, 1, 2, kDepth},
    {"depth2d_array<float>", MTLTextureType2DArray, MTLPixelFormatDepth32Float, 4, 3, 1, 1, kDepth},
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
static uint32_t extraRows(const Shape *shape, uint32_t number) { return shape->metalType == MTLTextureType2D && shape->holds == kNumbers ? 4 * (number % 4) : 0; }  // sizes that differ

static id<MTLDevice> device;
static uint32_t texelBits(const Shape *shape, uint32_t value) {
    const float number = shape->holds == kDepth ? (float)value / kDepthRange : value;
    uint32_t bits = value;
    if (shape->holds != kNumbers) memcpy(&bits, &number, sizeof bits);
    return bits;
}
static id<MTLBuffer> levelTexels(const Shape *shape, uint32_t number, uint32_t level) {  // slices one after the other, rows of 256 bytes
    enum { kRow = 256 };
    const uint32_t side = shape->side >> level, rows = side + (extraRows(shape, number) >> level), size = shape->format == MTLPixelFormatR16Uint ? 2 : 4;
    id<MTLBuffer> buffer = [device newBufferWithLength:kRow * rows * shape->slices * shape->faces options:MTLResourceStorageModeShared];
    for (uint32_t s = 0; s < shape->slices * shape->faces; s++)
        for (uint32_t y = 0; y < side; y++)
            for (uint32_t x = 0; x < side; x++) {
                const uint32_t bits = texelBits(shape, texel(number, level * kSecondLevel + (s * side + y) * side + x));
                memcpy((char *)buffer.contents + (s * rows + y) * kRow + x * size, &bits, size);
            }
    return buffer;
}
static id<MTLTexture> newTexture(const Shape *shape, uint32_t number, id<MTLBlitCommandEncoder> blit) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    const BOOL is3D = shape->metalType == MTLTextureType3D;
    d.textureType = shape->metalType, d.pixelFormat = shape->format, d.width = shape->side, d.height = shape->side + extraRows(shape, number);
    d.mipmapLevelCount = shape->levels, d.storageMode = MTLStorageModePrivate;
    if (is3D) d.depth = shape->slices;
    else d.arrayLength = shape->slices;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    for (uint32_t level = 0; level < shape->levels; level++) {
        id<MTLBuffer> texels = levelTexels(shape, number, level);
        const NSUInteger width = shape->side >> level, height = d.height >> level, slices = is3D ? 1 : shape->slices * shape->faces;
        for (NSUInteger s = 0; s < slices; s++)
            [blit copyFromBuffer:texels sourceOffset:s * 256 * height sourceBytesPerRow:256 sourceBytesPerImage:256 * height sourceSize:MTLSizeMake(width, height, is3D ? shape->slices : 1)
                       toTexture:texture destinationSlice:s destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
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
    uint32_t side, level, step;
} Access;
static BOOL isLayered(const Shape *shape) { return shape->metalType == MTLTextureType2DArray || shape->metalType == MTLTextureTypeCube; }
static uint32_t slicesOf(const Shape *shape) { return shape->slices * shape->faces; }
static NSString *sliceText(const Shape *shape) { return isLayered(shape) ? [NSString stringWithFormat:@", (i >> 1) %% %u", slicesOf(shape)] : @""; }
static NSString *spotText(Access a) { return [NSString stringWithFormat:@"spot(i + %u, %u)", a.step, a.side]; }
static uint32_t placeAt(Access a, uint32_t i, uint32_t x, uint32_t y) { return a.level * kSecondLevel + ((i >> 1) % slicesOf(a.shape) * a.side + y) * a.side + x; }
static uint32_t xAt(Access a, uint32_t i) { return (i + a.step) % a.side; }
static uint32_t yAt(Access a, uint32_t i) { return (i + a.step) / a.side % a.side; }
static NSString *asNumber(const Shape *shape, NSString *value) { return [NSString stringWithFormat:shape->holds == kDepth ? @"uint(%@ * 65536)" : @"uint(%@.x)", value]; }

static Term readOf(Access a) {
    const BOOL is3D = a.shape->metalType == MTLTextureType3D;
    NSString *where = is3D ? [NSString stringWithFormat:@"uint3(%@, (i >> 1) %% %u)", spotText(a), a.shape->slices] : [spotText(a) stringByAppendingString:sliceText(a.shape)];
    NSString *level = a.shape->levels > 1 ? [NSString stringWithFormat:@", %u", a.level] : @"";
    return (Term){asNumber(a.shape, [NSString stringWithFormat:@"%@.read(%@%@)", a.texture, where, level]),
                  ^(uint32_t i) { return texel(a.number(i), placeAt(a, i, xAt(a, i), yAt(a, i))); }};
}
static Term sampleOf(Access a) {  // sampler 1 clamps to zero, so that a place outside tells which sampler was used
    const BOOL isOutside = isChance(25), isFixed = isChance(50);
    const uint32_t sampler = randomBelow(3), used = isFixed ? sampler : (kPick + sampler) % 3, slices = a.shape->slices;
    NSString *how = [NSString stringWithFormat:isFixed ? @"samplers[%u]" : @"samplers[(pick + %u) %% 3]", sampler];
    NSString *where = [NSString stringWithFormat:isOutside ? @"(float2(%@) + 0.5) / %u + 2" : @"(float2(%@) + 0.5) / %u", spotText(a), a.side];
    if (a.shape->metalType == MTLTextureType3D) where = [NSString stringWithFormat:@"float3(%@, (float((i >> 1) %% %u) + 0.5) / %u)", where, slices, slices];
    // gradients that are a texel of the level long, one along each axis, choose exactly that level, too
    const BOOL is3D = a.shape->metalType == MTLTextureType3D, isGradient = isChance(30);
    NSString *gradients = [NSString stringWithFormat:is3D ? @"gradient3d(float3(1.0 / %u, 0, 0), float3(0, 1.0 / %u, 0))" : @"gradient2d(float2(1.0 / %u, 0), float2(0, 1.0 / %u))", a.side, a.side];
    NSString *level = isGradient ? gradients : [NSString stringWithFormat:@"level(%u)", a.level];
    return (Term){asNumber(a.shape, [NSString stringWithFormat:@"%@.sample(%@, %@%@, %@)", a.texture, how, where, sliceText(a.shape), level]), ^(uint32_t i) {
        if (isOutside && used == 1) return 0u;
        return texel(a.number(i), isOutside ? placeAt(a, i, a.side - 1, a.side - 1) : placeAt(a, i, xAt(a, i), yAt(a, i)));
    }};
}
static Term gatherOf(Access a) {  // the 2x2 texels right of and below a texel, or the last ones of the row or column
    static const struct { const char *name; uint32_t x, y; } kParts[] = {{"x", 0, 1}, {"y", 1, 1}, {"z", 1, 0}, {"w", 0, 0}};
    const uint32_t part = randomBelow(4), last = a.side - 1, right = kParts[part].x, below = kParts[part].y;
    NSString *four = [NSString stringWithFormat:@"%@.gather(samplers[2], (float2(%@) + 1) / %u%@)", a.texture, spotText(a), a.side, sliceText(a.shape)];
    NSString *text = [NSString stringWithFormat:a.shape->holds == kDepth ? @"uint(%@.%s * 65536)" : @"uint(%@.%s)", four, kParts[part].name];
    return (Term){text, ^(uint32_t i) { return texel(a.number(i), placeAt(a, i, MIN(xAt(a, i) + right, last), MIN(yAt(a, i) + below, last))); }};
}
static Term comparisonOf(Access a) {  // with a texel of the texture number `limit`
    const uint32_t limit = texel(randomBelow(4), a.level * kSecondLevel + 10);
    NSString *text = [NSString stringWithFormat:@"uint(%@.sample_compare(isBelow, (float2(%@) + 0.5) / %u%@, %u / 65536.0, level(%u)))", a.texture, spotText(a), a.side, sliceText(a.shape), limit, a.level];
    return (Term){text, ^(uint32_t i) { return (uint32_t)(limit < texel(a.number(i), placeAt(a, i, xAt(a, i), yAt(a, i)))); }};
}
static Term heightOf(Access a) {
    return (Term){[NSString stringWithFormat:@"%@.get_height()", a.texture], ^(uint32_t i) { return a.shape->side + extraRows(a.shape, a.number(i)); }};
}
static Term accessTo(const Shape *shape, NSString *texture, Value number) {
    const uint32_t level = randomBelow(shape->levels), side = shape->side >> level;
    const Access a = {shape, texture, number, side, level, randomBelow(5)};
    const BOOL isCube = shape->metalType == MTLTextureTypeCube, is3D = shape->metalType == MTLTextureType3D, isWhole = !extraRows(shape, 1), gathers = !isCube && !is3D && isWhole && !level;
    const uint32_t way = randomBelow(100);
    if (way < 10) return heightOf(a);
    if (way < 25 && gathers) return gatherOf(a);
    if (way < 45 && shape->holds == kDepth) return comparisonOf(a);
    if (way < 75 && shape->holds != kNumbers && !isCube) return sampleOf(a);
    return readOf(a);
}
static NSString *arrayType(Group *g) { return [NSString stringWithFormat:@"array<%s, %u>", g.shape->type, g.count]; }

typedef struct { NSMutableString *helpers, *body; NSMutableArray<Value> *steps; uint32_t helperCount; } Shader;  // steps: what each adds to r
static NSString *maybeNotInlined(void) { return isChance(30) ? @"__attribute__((noinline)) " : @""; }
static Term randomAccess(Shader *shader, NSArray<Group *> *groups, Value *loopNumber) {
    Group *g = groups[randomBelow((uint32_t)groups.count)];
    const uint32_t first = g.firstNumber;
    if (!g.isArray) return accessTo(g.shape, g.name, ^(uint32_t i) { return first; });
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
static void addStep(Shader *shader, NSArray<Group *> *groups) {
    const uint32_t kind = randomBelow(6);
    if (kind == 0) {  // a loop
        Value turn = nil;
        const Term term = randomAccess(shader, groups, &turn);
        [shader->body appendFormat:@"    for (uint n = 0; n < 3; n++) r = r * 7 + %@;\n", term.text];
        for (uint32_t n = 0; n < 3; n++) [shader->steps addObject:^(uint32_t i) { if (turn) turn(n); return term.value(i); }];
        return;
    }
    const Term term = randomAccess(shader, groups, NULL);
    if (kind == 1) {  // branches
        const uint32_t bit = randomBelow(4);
        const Term other = randomAccess(shader, groups, NULL);
        [shader->body appendFormat:@"    if (i >> %u & 1) r = r * 7 + %@; else r = r * 7 + %@;\n", bit, term.text, other.text];
        [shader->steps addObject:^(uint32_t i) { return i >> bit & 1 ? term.value(i) : other.value(i); }];
        return;
    }
    [shader->body appendFormat:@"    r = r * 7 + %@;\n", term.text];
    [shader->steps addObject:term.value];
}

static int runSeed(uint32_t seed) {  // the number of wrong threads, or -1
    state = seed * 2654435761u + 1;
    const int stage = (int)randomBelow(3);
    NSMutableArray<Group *> *groups = [NSMutableArray array];
    NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
    NSMutableString *arguments = [NSMutableString string];
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    uint32_t taken = 0;
    for (uint32_t g = 0, count = 1 + randomBelow(4); g < count; g++) {
        Group *group = [Group new];
        group.shape = &kShapes[randomBelow(kShapeCount)], group.isArray = isChance(70), group.count = group.isArray ? 1 + randomBelow(5) : 1;
        const uint32_t mask = (1u << group.count) - 1;
        do group.place = randomBelow(kMaxPlaces + 1 - group.count); while (taken & mask << group.place);
        taken |= mask << group.place, group.firstNumber = (uint32_t)textures.count, group.name = [NSString stringWithFormat:@"t%u", g];
        for (uint32_t e = 0; e < group.count; e++) [textures addObject:newTexture(group.shape, group.firstNumber + e, blit)];
        [arguments appendFormat:@"%@ %@ [[texture(%u)]], ", group.isArray ? arrayType(group) : @(group.shape->type), group.name, group.place];
        [groups addObject:group];
    }
    [blit endEncoding];
    const uint32_t samplerPlace = randomBelow(14);
    [arguments appendFormat:@"array<sampler, 3> samplers [[sampler(%u)]], device uint *out [[buffer(0)]], constant uint &pick [[buffer(1)]]", samplerPlace];
    Shader shader = {[NSMutableString string], [NSMutableString string], [NSMutableArray array], 0};
    for (uint32_t s = 0, count = 1 + randomBelow(5); s < count; s++) addStep(&shader, groups);
    NSString *format = stage == 0 ? @"kernel void run(uint i [[thread_position_in_grid]], %@) {\n    uint r = 0;\n%@    out[i] = r;\n}\n"
                       : stage == 1 ? @"fragment float4 run(float4 p [[position]], %@) {\n    const uint i = uint(p.y) * 8 + uint(p.x);\n    uint r = 0;\n%@    out[i] = r;\n    return 1;\n}\n"
                       : @"struct Out { float4 p [[position]]; float size [[point_size]]; };\nvertex Out run(uint i [[vertex_id]], %@) {\n    uint r = 0;\n%@    out[i] = r;\n    return {float4(0), 1};\n}\n";
    NSString *source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nconstexpr sampler isBelow(compare_func::less, mip_filter::nearest);\nstatic uint2 spot(uint i, uint side) { return uint2(i %% side, i / side %% side); }\n%@%@"
        "vertex float4 whole(uint i [[vertex_id]]) { return float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1); }\nfragment float4 white() { return 1; }\n",
        reproUniqueComment(), shader.helpers, [NSString stringWithFormat:format, arguments, shader.body]];
    if (getenv("SHOW")) printf("%s\n", source.UTF8String);
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (!library) return printf("%u: %s\n", seed, error.localizedDescription.UTF8String), -1;
    id<MTLFunction> function = [library newFunctionWithName:@"run"];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if (stage) d.vertexFunction = stage == 2 ? function : [library newFunctionWithName:@"whole"], d.fragmentFunction = stage == 2 ? [library newFunctionWithName:@"white"] : function;
    id pipeline = stage ? [device newRenderPipelineStateWithDescriptor:d error:&error] : (id)[device newComputePipelineStateWithFunction:function error:&error];
    if (!pipeline) return printf("%u: not built: %s\n", seed, error.localizedDescription.UTF8String), -1;
    if (getenv("BUILD")) return printf("%u: built\n", seed), 0;
    id<MTLBuffer> out = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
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
