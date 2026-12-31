// colorfuzz <first seed> <last seed> [GPU name]: random clears, drawings, uploads, copies, shader writes, resolves and reads of two color
// textures, checked against a model kept by the CPU. Prints a line for each check: seed.number, texture | how it was read: right, or what is
// wrong. Compare two builds with depthfuzz-compare.py, which lists what only the second gets wrong. Seeds always give the same steps.
// SHOW=1 prints the steps, ONLY=<text> keeps to seeds whose textures' descriptions contain it.
#import "../repro.h"

typedef enum { k2D, kArray, kCube, k3D, kMultisampled, kShapes } Shape;
typedef enum { kKernel, kView, kRawView, kFragment, kCopyOut, kReaders } Reader;
typedef enum { kNormalized, kFloat, kUnsigned, kSigned } Kind;
typedef struct { uint32_t level, slice, x, y, w, h; } Region;
static const char *const kShapeNames[] = {"2D", "array", "cube", "3D", "4x"};
static const char *const kReaderNames[] = {"kernel", "kernel through a view", "kernel through an integer view", "fragment", "copy to a buffer"};
static const char *const kTextureTypes[] = {"texture2d", "texture2d_array", "texturecube", "texture3d", "texture2d_ms"};

typedef struct { MTLPixelFormat format, raw; const char *name; Kind kind; uint8_t bits[4]; BOOL bgra, srgb; } Format;
#define FORMAT(name, raw, kind, ...) {MTLPixelFormat##name, MTLPixelFormat##raw, #name, kind, __VA_ARGS__}
static const Format kFormats[] = {
    FORMAT(R8Unorm, R8Uint, kNormalized, {8}), FORMAT(RG8Unorm, R16Uint, kNormalized, {8, 8}), FORMAT(RGBA8Unorm, R32Uint, kNormalized, {8, 8, 8, 8}),
    FORMAT(RGBA8Unorm_sRGB, R32Uint, kNormalized, {8, 8, 8, 8}, NO, YES), FORMAT(BGRA8Unorm, R32Uint, kNormalized, {8, 8, 8, 8}, YES),
    FORMAT(BGRA8Unorm_sRGB, R32Uint, kNormalized, {8, 8, 8, 8}, YES, YES), FORMAT(RGB10A2Unorm, R32Uint, kNormalized, {10, 10, 10, 2}),
    FORMAT(R16Unorm, R16Uint, kNormalized, {16}), FORMAT(RG16Unorm, R32Uint, kNormalized, {16, 16}), FORMAT(RGBA16Unorm, RG32Uint, kNormalized, {16, 16, 16, 16}),
    FORMAT(R16Float, R16Uint, kFloat, {16}), FORMAT(RG16Float, R32Uint, kFloat, {16, 16}), FORMAT(RGBA16Float, RG32Uint, kFloat, {16, 16, 16, 16}),
    FORMAT(R32Float, R32Uint, kFloat, {32}), FORMAT(RG32Float, RG32Uint, kFloat, {32, 32}), FORMAT(RGBA32Float, RGBA32Uint, kFloat, {32, 32, 32, 32}),
    FORMAT(R8Uint, R8Uint, kUnsigned, {8}), FORMAT(RG8Uint, R16Uint, kUnsigned, {8, 8}), FORMAT(RGBA8Uint, R32Uint, kUnsigned, {8, 8, 8, 8}),
    FORMAT(RGB10A2Uint, R32Uint, kUnsigned, {10, 10, 10, 2}), FORMAT(R16Uint, R16Uint, kUnsigned, {16}), FORMAT(RGBA16Uint, RG32Uint, kUnsigned, {16, 16, 16, 16}),
    FORMAT(R32Uint, R32Uint, kUnsigned, {32}), FORMAT(RG32Uint, RG32Uint, kUnsigned, {32, 32}), FORMAT(RGBA32Uint, RGBA32Uint, kUnsigned, {32, 32, 32, 32}),
    FORMAT(RGBA8Sint, R32Uint, kSigned, {8, 8, 8, 8}), FORMAT(RG16Sint, R32Uint, kSigned, {16, 16}), FORMAT(R32Sint, R32Uint, kSigned, {32})};

// The model holds for each sample a color of this palette, whose channels are 0 to 3: 0, 1 and two other values of the format's kind.
enum { kColors = 8, kUnknown = 0xff };
static const uint8_t kPalette[kColors][4] = {{0, 0, 0, 0}, {1, 1, 1, 1}, {0, 0, 0, 1}, {1, 0, 1, 0}, {2, 3, 0, 1}, {3, 2, 1, 0}, {2, 2, 2, 2}, {3, 1, 2, 3}};
static const double kValues[][4] = {[kNormalized] = {0, 1, 0.2, 0.6}, [kFloat] = {0, 1, 0.25, 0.625}, [kUnsigned] = {0, 1, 2, 3}, [kSigned] = {0, 1, -5, 100}};

@interface Texture : NSObject {
    @public
    id<MTLTexture> texture;
    id<MTLHeap> heap;
    const Format *format;
    Shape shape;
    uint32_t w, h, levels, slices;  // of a 3D texture: its depth
    BOOL writable, viewable, managed;
    NSMutableDictionary<NSNumber *, NSMutableData *> *model;  // by part: a color for each sample
    NSString *name;
}
@end
@implementation Texture
@end
@interface Check : NSObject {
    @public
    id<MTLBuffer> found;
    NSData *want;  // colors
    NSString *how;
    const Format *format;
    NSUInteger stride;
    uint32_t samplesPerRow, rows;
    Reader reader;
}
@end
@implementation Check
@end

static uint32_t randomState;
static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLCommandBuffer> commands;
static NSMutableArray<id<MTLCommandBuffer>> *committed;
static NSMutableArray<Check *> *checks;
static BOOL showsSteps;
static NSMutableDictionary *made;  // libraries and pipelines by key

static uint32_t below(uint32_t n) { randomState = randomState * 1664525u + 1013904223u; return (randomState >> 8) % n; }
static BOOL chance(uint32_t percent) { return below(100) < percent; }
static void step(NSString *format, ...) {
    if (!showsSteps) return;
    va_list arguments;
    va_start(arguments, format);
    printf("  %s\n", [[NSString alloc] initWithFormat:format arguments:arguments].UTF8String);
    va_end(arguments);
}
static id makeOnce(NSString *key, id (^make)(void)) {
    id object = made[key] ?: make() ?: NSNull.null;
    made[key] = object;
    return object == NSNull.null ? nil : object;
}

static uint32_t samplesOf(const Texture *t) { return t->shape == kMultisampled ? 4 : 1; }
static uint32_t widthOf(const Texture *t, uint32_t level) { return MAX(t->w >> level, 1u); }
static uint32_t heightOf(const Texture *t, uint32_t level) { return MAX(t->h >> level, 1u); }
static uint32_t slicesOf(const Texture *t, uint32_t level) { return t->shape == k3D ? MAX(t->slices >> level, 1u) : t->slices; }
static NSUInteger bytesOf(const Format *f) { return (f->bits[0] + f->bits[1] + f->bits[2] + f->bits[3]) / 8; }
static uint8_t *modelOf(Texture *t, uint32_t level, uint32_t slice) {
    NSNumber *part = @(level * 1000 + slice);
    NSMutableData *data = t->model[part];
    if (!data) {
        t->model[part] = data = [NSMutableData dataWithLength:widthOf(t, level) * heightOf(t, level) * samplesOf(t)];
        memset(data.mutableBytes, kUnknown, data.length);
    }
    return data.mutableBytes;
}

static double channelOf(const Format *f, uint8_t color, int channel) { return kValues[f->kind][kPalette[color][channel]]; }
static uint16_t halfOf(float value) { __fp16 half = value; uint16_t bits; memcpy(&bits, &half, 2); return bits; }
static double encodedForSRGB(double v) { return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055; }
static uint32_t channelBits(const Format *f, uint8_t color, int channel) {
    const double value = channelOf(f, color, channel);
    const uint32_t bits = f->bits[channel], mask = bits == 32 ? UINT32_MAX : (1u << bits) - 1;
    if (f->kind == kNormalized) return (uint32_t)lrint((f->srgb && channel < 3 ? encodedForSRGB(value) : value) * mask);
    if (f->kind == kUnsigned) return (uint32_t)value & mask;
    if (f->kind == kSigned) return (uint32_t)(int32_t)value & mask;
    const float number = value;
    uint32_t whole;
    memcpy(&whole, &number, 4);
    return bits == 16 ? halfOf(number) : whole;
}
static void encode(const Format *f, uint8_t color, uint8_t *bytes) {
    unsigned __int128 all = 0;
    uint32_t shift = 0;
    for (int i = 0; i < 4; i++) {
        const int channel = f->bgra && i < 3 ? 2 - i : i;
        if (!f->bits[channel]) continue;
        all |= (unsigned __int128)channelBits(f, color, channel) << shift;
        shift += f->bits[channel];
    }
    memcpy(bytes, &all, bytesOf(f));
}

static NSString *numberType(const Format *f) { return f->kind == kUnsigned ? @"uint" : f->kind == kSigned ? @"int" : @"float"; }
static NSString *readCall(Shape shape) {
    switch (shape) {
        case k2D: return @"t.read(at, p.x)";
        case k3D: return @"t.read(uint3(at, p.y), p.x)";
        case kMultisampled: return @"t.read(at, sample)";
        default: return @"t.read(at, p.y, p.x)";
    }
}
static NSString *writeCall(Shape shape) {
    switch (shape) {
        case k2D: return @"t.write(c, at, p.x)";
        case k3D: return @"t.write(c, uint3(at, p.y), p.x)";
        default: return @"t.write(c, at, p.y, p.x)";
    }
}
static id<MTLLibrary> libraryFrom(NSString *key, NSString *source) {
    return makeOnce(key, ^id {
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[@"#include <metal_stdlib>\nusing namespace metal;\n" stringByAppendingString:source] options:nil error:&error];
        if (!library) printf("%s: %s\n", key.UTF8String, error.localizedDescription.UTF8String);
        return library;
    });
}
// p: level, slice, width, samples
static id<MTLLibrary> readers(Shape shape, NSString *type) {
    return libraryFrom([NSString stringWithFormat:@"read %d %@", shape, type], [NSString stringWithFormat:
        @"typedef %s<%@, access::read> T;\nstatic uint4 value(T t, uint2 at, uint sample, constant uint4 &p) { return as_type<uint4>(%@); }\n"
         "kernel void read(T t [[texture(0)]], device uint4 *out [[buffer(0)]], constant uint4 &p [[buffer(1)]], constant uint &h [[buffer(2)]], uint3 i [[thread_position_in_grid]]) {\n"
         "    if (i.x < p.z && i.y < h) out[(i.y * p.z + i.x) * p.w + i.z] = value(t, i.xy, i.z, p);\n}\n"
         "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
         "fragment uint4 pixel(float4 position [[position]], T t [[texture(0)]], constant uint4 &p [[buffer(1)]]) {\n"
         "    const uint2 at = uint2(position.xy);\n    return value(t, uint2(at.x / p.w, at.y), at.x %% p.w, p);\n}\n", kTextureTypes[shape], type, readCall(shape)]);
}
static id<MTLComputePipelineState> kernelNamed(NSString *name, id<MTLLibrary> library, NSString *key) {
    return makeOnce([@"kernel " stringByAppendingString:key], ^id { return [device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:nil]; });
}

static void commit(BOOL wait) {
    [commands commit];
    [committed addObject:commands];
    if (wait) [commands waitUntilCompleted];
    commands = [queue commandBuffer];
    step(wait ? @"-- waited" : @"-- committed");
}

static Texture *newTexture(const Format *format, const Texture *like) {
    Texture *t = [Texture new];
    t->format = format;
    t->shape = like && chance(50) ? like->shape : below(kShapes);
    const BOOL sameSize = like && chance(60);
    t->w = sameSize ? like->w : 1 + below(chance(30) ? 200 : 40);
    t->h = sameSize ? like->h : 1 + below(chance(30) ? 200 : 40);
    if (t->shape == kCube) t->h = t->w;
    t->slices = t->shape == kArray || t->shape == k3D ? 2 + below(5) : t->shape == kCube ? 6 : 1;
    const uint32_t most = t->shape == kMultisampled ? 1 : 32 - __builtin_clz(MAX(t->w, t->h));
    t->levels = chance(50) ? 1 : 1 + below(most);
    t->writable = !format->srgb && t->shape != kMultisampled && chance(50);
    t->viewable = chance(50);
    t->managed = t->shape != kMultisampled && chance(15);
    t->model = [NSMutableDictionary dictionary];
    static const MTLTextureType kTypes[] = {MTLTextureType2D, MTLTextureType2DArray, MTLTextureTypeCube, MTLTextureType3D, MTLTextureType2DMultisample};
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = kTypes[t->shape], d.pixelFormat = format->format, d.width = t->w, d.height = t->h, d.mipmapLevelCount = t->levels, d.sampleCount = samplesOf(t);
    if (t->shape == kArray) d.arrayLength = t->slices;
    if (t->shape == k3D) d.depth = t->slices;
    d.storageMode = t->managed ? MTLStorageModeManaged : MTLStorageModePrivate;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | (t->writable ? MTLTextureUsageShaderWrite : 0) | (t->viewable ? MTLTextureUsagePixelFormatView : 0);
    if (!t->managed && chance(25)) {
        MTLHeapDescriptor *heap = [MTLHeapDescriptor new];
        heap.size = [device heapTextureSizeAndAlignWithDescriptor:d].size, heap.storageMode = MTLStorageModePrivate;
        t->heap = [device newHeapWithDescriptor:heap];
        t->texture = [t->heap newTextureWithDescriptor:d];
    } else {
        t->texture = [device newTextureWithDescriptor:d];
    }
    t->name = [NSString stringWithFormat:@"%s %s %ux%u levels %u slices %u%s%s%s%s", format->name, kShapeNames[t->shape], t->w, t->h, t->levels, t->slices,
                                         t->writable ? " writable" : "", t->viewable ? " viewable" : "", t->managed ? " managed" : "", t->heap ? " in a heap" : ""];
    return t;
}
static Region somePart(const Texture *t, BOOL whole) {
    Region r = {.level = below(t->levels)};
    r.slice = below(slicesOf(t, r.level));
    const uint32_t w = widthOf(t, r.level), h = heightOf(t, r.level);
    if (whole) return (Region){r.level, r.slice, 0, 0, w, h};
    r.x = below(w), r.y = below(h);
    r.w = 1 + below(w - r.x), r.h = 1 + below(h - r.y);
    return r;
}
static NSString *describe(const Texture *t, Region r) {
    return [NSString stringWithFormat:@"%@ level %u slice %u (%u,%u %ux%u)", t->name, r.level, r.slice, r.x, r.y, r.w, r.h];
}
static void fillModel(Texture *t, Region r, uint32_t mask, uint8_t color) {
    uint8_t *model = modelOf(t, r.level, r.slice);
    const uint32_t samples = samplesOf(t), w = widthOf(t, r.level);
    for (uint32_t y = r.y; y < r.y + r.h; y++) for (uint32_t x = r.x; x < r.x + r.w; x++) for (uint32_t s = 0; s < samples; s++)
        if (mask >> s & 1) model[(y * w + x) * samples + s] = color;
}

static void bindColor(id<MTLRenderCommandEncoder> encoder, const Format *f, uint8_t color, uint32_t mask) {
    uint32_t bits[4];
    for (int i = 0; i < 4; i++) {
        const double value = channelOf(f, color, i);
        const float number = value;
        f->kind == kUnsigned || f->kind == kSigned ? (void)(bits[i] = (uint32_t)(int32_t)value) : (void)memcpy(&bits[i], &number, 4);
    }
    [encoder setFragmentBytes:bits length:sizeof bits atIndex:0];
    [encoder setFragmentBytes:&mask length:sizeof mask atIndex:1];
}
static id<MTLRenderPipelineState> drawer(const Texture *t) {
    NSString *type = numberType(t->format);
    const BOOL masks = t->shape == kMultisampled;
    id<MTLLibrary> library = libraryFrom([NSString stringWithFormat:@"draw %@ %d", type, masks], [NSString stringWithFormat:
        @"vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\nstruct Out { %@4 color [[color(0)]]; %s };\n"
         "fragment Out draw(constant uint4 &color [[buffer(0)]], constant uint &mask [[buffer(1)]]) { return {as_type<%@4>(color)%s}; }\n",
        type, masks ? "uint mask [[sample_mask]];" : "", type, masks ? ", mask" : ""]);
    return makeOnce([NSString stringWithFormat:@"drawer %lu %d", t->format->format, masks], ^id {
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"], p.fragmentFunction = [library newFunctionWithName:@"draw"];
        p.colorAttachments[0].pixelFormat = t->format->format, p.rasterSampleCount = samplesOf(t);
        return [device newRenderPipelineStateWithDescriptor:p error:nil];
    });
}
// The samples' colors where all four agree.
static void resolveModel(Texture *t, Texture *into, Region to) {
    const uint8_t *from = modelOf(t, 0, 0);
    uint8_t *model = modelOf(into, to.level, to.slice);
    for (uint32_t i = 0; i < t->w * t->h; i++) {
        const uint8_t *s = from + i * 4;
        model[i] = s[0] == s[1] && s[0] == s[2] && s[0] == s[3] ? s[0] : kUnknown;
    }
}
static void pass(Texture *t, Texture *other) {
    const Region r = somePart(t, YES);
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[0];
    a.texture = t->texture, a.level = r.level;
    t->shape == k3D ? (a.depthPlane = r.slice) : (a.slice = r.slice);
    const BOOL clears = chance(50);
    const uint8_t clear = below(kColors);
    a.loadAction = clears ? MTLLoadActionClear : MTLLoadActionLoad, a.storeAction = MTLStoreActionStore;
    a.clearColor = MTLClearColorMake(channelOf(t->format, clear, 0), channelOf(t->format, clear, 1), channelOf(t->format, clear, 2), channelOf(t->format, clear, 3));
    step(@"pass on %@: %@", describe(t, r), clears ? [NSString stringWithFormat:@"color %d", clear] : @"loaded");
    if (clears) fillModel(t, r, 0xf, clear);
    const BOOL averages = t->format->kind == kNormalized || t->format->kind == kFloat;
    Region to = {0};
    BOOL resolves = NO;
    if (t->shape == kMultisampled && averages && other->shape != kMultisampled && other->format == t->format && chance(60)) {
        to = somePart(other, YES);
        resolves = to.w == t->w && to.h == t->h;
    }
    if (resolves) {
        a.storeAction = MTLStoreActionStoreAndMultisampleResolve;
        a.resolveTexture = other->texture, a.resolveLevel = to.level;
        other->shape == k3D ? (a.resolveDepthPlane = to.slice) : (a.resolveSlice = to.slice);
        step(@"  resolved into %@", describe(other, to));
    }
    id<MTLRenderPipelineState> pipeline = drawer(t);
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:d];
    if (pipeline) [encoder setRenderPipelineState:pipeline];
    for (uint32_t n = pipeline ? below(4) : 0; n; n--) {
        Region draw = {r.level, r.slice, below(r.w), below(r.h)};
        const BOOL whole = chance(30);
        if (whole) draw.x = draw.y = 0;
        draw.w = whole ? r.w : 1 + below(r.w - draw.x), draw.h = whole ? r.h : 1 + below(r.h - draw.y);
        const uint32_t mask = t->shape != kMultisampled || chance(50) ? 0xf : 1 + below(15);
        const uint8_t color = below(kColors);
        bindColor(encoder, t->format, color, mask);
        [encoder setScissorRect:(MTLScissorRect){draw.x, draw.y, draw.w, draw.h}];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        fillModel(t, draw, mask, color);
        step(@"  draw %u,%u %ux%u color %d samples %x", draw.x, draw.y, draw.w, draw.h, color, mask);
    }
    [encoder endEncoding];
    if (resolves) resolveModel(t, other, to);
}

// Texels for a region, each with a color of its own, and the model's.
static NSData *someTexels(Texture *t, Region r, NSUInteger bytesPerRow) {
    NSMutableData *data = [NSMutableData dataWithLength:bytesPerRow * r.h];
    uint8_t *model = modelOf(t, r.level, r.slice);
    const uint8_t first = below(kColors), stepX = below(3), stepY = below(3);
    for (uint32_t y = 0; y < r.h; y++) for (uint32_t x = 0; x < r.w; x++) {
        const uint8_t color = (first + x * stepX + y * stepY) % kColors;
        encode(t->format, color, (uint8_t *)data.mutableBytes + y * bytesPerRow + x * bytesOf(t->format));
        model[(r.y + y) * widthOf(t, r.level) + r.x + x] = color;
    }
    return data;
}
static MTLOrigin originOf(const Texture *t, Region r) { return MTLOriginMake(r.x, r.y, t->shape == k3D ? r.slice : 0); }
static NSUInteger arraySliceOf(const Texture *t, Region r) { return t->shape == k3D ? 0 : r.slice; }
static void upload(Texture *t) {
    if (t->shape == kMultisampled) return;
    const Region r = somePart(t, chance(40));
    const BOOL byCPU = t->managed && chance(50);
    const NSUInteger row = byCPU || chance(50) ? r.w * bytesOf(t->format) : (r.w * bytesOf(t->format) + 255) / 256 * 256;
    NSData *texels = someTexels(t, r, row);
    step(@"%s %@, %lu bytes per row", byCPU ? "replaceRegion" : "upload", describe(t, r), row);
    if (byCPU) {
        commit(YES);
        [t->texture replaceRegion:(MTLRegion){originOf(t, r), MTLSizeMake(r.w, r.h, 1)} mipmapLevel:r.level slice:arraySliceOf(t, r) withBytes:texels.bytes bytesPerRow:row
                    bytesPerImage:t->shape == k3D ? row * r.h : 0];
        return;
    }
    id<MTLBuffer> buffer = [device newBufferWithBytes:texels.bytes length:texels.length options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromBuffer:buffer sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:row * r.h sourceSize:MTLSizeMake(r.w, r.h, 1) toTexture:t->texture
        destinationSlice:arraySliceOf(t, r) destinationLevel:r.level destinationOrigin:originOf(t, r)];
    [blit endEncoding];
}
static void copyBetween(Texture *from, Texture *to) {
    if (from->format != to->format || samplesOf(from) != samplesOf(to)) return;
    const BOOL whole = from->shape == kMultisampled;
    if (whole && (from->w != to->w || from->h != to->h)) return;
    Region a = somePart(from, whole || chance(30)), b = somePart(to, whole);
    if (!whole) {
        a.w = MIN(a.w, widthOf(to, b.level)), a.h = MIN(a.h, heightOf(to, b.level));
        b.x = below(widthOf(to, b.level) - a.w + 1), b.y = below(heightOf(to, b.level) - a.h + 1);
    }
    b.w = a.w, b.h = a.h;
    if (from == to && a.level == b.level && a.slice == b.slice) return;
    step(@"copy %@ to %@", describe(from, a), describe(to, b));
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:from->texture sourceSlice:arraySliceOf(from, a) sourceLevel:a.level sourceOrigin:originOf(from, a) sourceSize:MTLSizeMake(a.w, a.h, 1)
                toTexture:to->texture destinationSlice:arraySliceOf(to, b) destinationLevel:b.level destinationOrigin:originOf(to, b)];
    [blit endEncoding];
    const uint8_t *source = modelOf(from, a.level, a.slice);
    uint8_t *target = modelOf(to, b.level, b.slice);
    const uint32_t samples = samplesOf(from);
    for (uint32_t y = 0; y < a.h; y++)
        memmove(target + ((b.y + y) * widthOf(to, b.level) + b.x) * samples, source + ((a.y + y) * widthOf(from, a.level) + a.x) * samples, a.w * samples);
}
static id<MTLTexture> viewOfPart(const Texture *t, MTLPixelFormat format, Region r) {
    const MTLTextureType type = t->shape == k3D ? MTLTextureType3D : t->shape == kMultisampled ? MTLTextureType2DMultisample : MTLTextureType2D;
    return [t->texture newTextureViewWithPixelFormat:format textureType:type levels:NSMakeRange(r.level, 1) slices:NSMakeRange(arraySliceOf(t, r), 1)];
}
static void writeInKernel(Texture *t) {
    if (!t->writable) return;
    const Region r = somePart(t, chance(40));
    const BOOL throughView = t->viewable && chance(50);
    const Shape shape = throughView && t->shape != k3D ? k2D : t->shape;
    const uint8_t color = below(kColors);
    NSString *type = numberType(t->format), *key = [NSString stringWithFormat:@"write %d %@", shape, type];
    id<MTLLibrary> library = libraryFrom(key, [NSString stringWithFormat:
        @"kernel void fill(%s<%@, access::write> t [[texture(0)]], constant uint4 &color [[buffer(0)]], constant uint4 &p [[buffer(1)]], constant uint2 &size [[buffer(2)]],\n"
         "                 uint2 i [[thread_position_in_grid]]) {\n    if (any(i >= size)) return;\n    const uint2 at = i + p.zw;\n    const %@4 c = as_type<%@4>(color);\n    %@;\n}\n",
        kTextureTypes[shape], type, type, type, writeCall(shape)]);
    id<MTLComputePipelineState> pipeline = kernelNamed(@"fill", library, key);
    if (!pipeline) return;
    uint32_t bits[4];
    for (int i = 0; i < 4; i++) {
        const double value = channelOf(t->format, color, i);
        const float number = value;
        t->format->kind == kUnsigned || t->format->kind == kSigned ? (void)(bits[i] = (uint32_t)(int32_t)value) : (void)memcpy(&bits[i], &number, 4);
    }
    const uint32_t place[4] = {throughView ? 0 : r.level, throughView && t->shape != k3D ? 0 : r.slice, r.x, r.y}, size[2] = {r.w, r.h};
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    [encoder setTexture:throughView ? viewOfPart(t, t->format->format, r) : t->texture atIndex:0];
    [encoder setBytes:bits length:sizeof bits atIndex:0];
    [encoder setBytes:place length:sizeof place atIndex:1];
    [encoder setBytes:size length:sizeof size atIndex:2];
    [encoder dispatchThreadgroups:MTLSizeMake((r.w + 3) / 4, (r.h + 3) / 4, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
    [encoder endEncoding];
    fillModel(t, r, 1, color);
    step(@"kernel writes color %d%s to %@", color, throughView ? " through a view" : "", describe(t, r));
}
// Known only where the first level is of one color: that is what all others get.
static void makeMipmaps(Texture *t) {
    const BOOL averages = t->format->kind == kNormalized || t->format->kind == kFloat;
    if (t->levels == 1 || !averages || bytesOf(t->format) / MAX(1, (t->format->bits[0] == 32) * 4) >= 4) return;
    for (uint32_t slice = 0; slice < t->slices; slice++) {
        const uint8_t *first = modelOf(t, 0, slice);
        BOOL uniform = t->shape != k3D;
        for (uint32_t i = 1; i < t->w * t->h; i++) uniform = uniform && first[i] == first[0];
        for (uint32_t level = 1; level < t->levels; level++) {
            if (slice >= slicesOf(t, level)) continue;
            const Region all = {level, slice, 0, 0, widthOf(t, level), heightOf(t, level)};
            fillModel(t, all, 1, uniform ? first[0] : kUnknown);
        }
    }
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit generateMipmapsForTexture:t->texture];
    [blit endEncoding];
    step(@"mipmaps of %@", t->name);
}

static void check(Texture *t) {
    Reader reader = below(kReaders);
    if (reader == kView && !t->viewable) reader = kKernel;
    if (reader == kRawView && !t->viewable) reader = kFragment;
    if (reader == kCopyOut && t->shape == kMultisampled) reader = kFragment;
    const Region r = somePart(t, YES);
    Check *c = [Check new];
    c->want = [NSData dataWithBytes:modelOf(t, r.level, r.slice) length:r.w * r.h * samplesOf(t)];
    c->format = t->format, c->reader = reader, c->samplesPerRow = r.w * samplesOf(t), c->rows = r.h;
    c->how = [NSString stringWithFormat:@"%@ | %s level %u slice %u", t->name, kReaderNames[reader], r.level, r.slice];
    step(@"check %lu: %@", checks.count, c->how);
    const BOOL throughView = reader == kView || reader == kRawView;
    const Shape shape = throughView && t->shape != k3D && t->shape != kMultisampled ? k2D : t->shape;
    NSString *type = reader == kRawView ? @"uint" : numberType(t->format);
    id<MTLTexture> source = throughView ? viewOfPart(t, reader == kRawView ? t->format->raw : t->format->format, r) : t->texture;
    const uint32_t place[4] = {throughView ? 0 : r.level, throughView && t->shape != k3D ? 0 : r.slice, r.w, samplesOf(t)}, h = r.h;
    if (reader == kCopyOut) {
        c->stride = (r.w * bytesOf(t->format) + 255) / 256 * 256;
        c->found = [device newBufferWithLength:c->stride * r.h options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromTexture:t->texture sourceSlice:arraySliceOf(t, r) sourceLevel:r.level sourceOrigin:originOf(t, r) sourceSize:MTLSizeMake(r.w, r.h, 1) toBuffer:c->found
            destinationOffset:0 destinationBytesPerRow:c->stride destinationBytesPerImage:c->stride * r.h];
        [blit endEncoding];
    } else if (reader == kFragment) {
        id<MTLLibrary> library = readers(shape, type);
        id<MTLRenderPipelineState> pipeline = makeOnce([NSString stringWithFormat:@"pixel %d %@", shape, type], ^id {
            MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
            p.vertexFunction = [library newFunctionWithName:@"full"], p.fragmentFunction = [library newFunctionWithName:@"pixel"];
            p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Uint;
            return [device newRenderPipelineStateWithDescriptor:p error:nil];
        });
        if (!pipeline) return;
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Uint width:c->samplesPerRow height:r.h mipmapped:NO];
        d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [device newTextureWithDescriptor:d];
        MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
        p.colorAttachments[0].texture = target, p.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:p];
        [encoder setRenderPipelineState:pipeline];
        [encoder setFragmentTexture:source atIndex:0];
        [encoder setFragmentBytes:place length:sizeof place atIndex:1];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [encoder endEncoding];
        c->stride = (c->samplesPerRow * 16 + 255) / 256 * 256;
        c->found = [device newBufferWithLength:c->stride * r.h options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(c->samplesPerRow, r.h, 1) toBuffer:c->found
            destinationOffset:0 destinationBytesPerRow:c->stride destinationBytesPerImage:c->stride * r.h];
        [blit endEncoding];
    } else {
        id<MTLComputePipelineState> pipeline = kernelNamed(@"read", readers(shape, type), [NSString stringWithFormat:@"read %d %@", shape, type]);
        if (!pipeline || !source) return;
        c->stride = c->samplesPerRow * 16;
        c->found = [device newBufferWithLength:c->stride * r.h options:MTLResourceStorageModeShared];
        id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        [encoder setTexture:source atIndex:0];
        [encoder setBuffer:c->found offset:0 atIndex:0];
        [encoder setBytes:place length:sizeof place atIndex:1];
        [encoder setBytes:&h length:sizeof h atIndex:2];
        [encoder dispatchThreadgroups:MTLSizeMake((r.w + 3) / 4, (r.h + 3) / 4, samplesOf(t)) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
        [encoder endEncoding];
    }
    [checks addObject:c];
}

static BOOL sameBytes(const Format *f, const uint8_t *got, const uint8_t *want) {
    for (NSUInteger i = 0; i < bytesOf(f); i++) if (abs(got[i] - want[i]) > f->srgb) return NO;
    return YES;
}
static BOOL sameNumbers(const Format *f, const uint32_t got[4], uint8_t color) {
    for (int i = 0; i < 4; i++) {
        const double want = f->bits[i] ? channelOf(f, color, i) : i == 3;
        if (f->kind == kUnsigned ? got[i] != (uint32_t)want : f->kind == kSigned ? (int32_t)got[i] != (int32_t)want : NO) return NO;
        if (f->kind == kUnsigned || f->kind == kSigned) continue;
        float number;
        memcpy(&number, &got[i], 4);
        const double step = f->bits[i] == 2 ? 0.17 : f->kind == kNormalized ? 0.006 : 1e-6;
        if (!(fabs(number - want) <= step)) return NO;
    }
    return YES;
}
static NSString *resultOf(const Check *c) {
    const uint8_t *want = c->want.bytes;
    uint32_t wrong = 0, known = 0;
    NSString *first = @"";
    for (uint32_t y = 0; y < c->rows; y++) for (uint32_t x = 0; x < c->samplesPerRow; x++) {
        const uint8_t color = want[y * c->samplesPerRow + x];
        if (color == kUnknown) continue;
        known++;
        uint8_t bytes[16] = {0};
        encode(c->format, color, bytes);
        const uint8_t *row = (const uint8_t *)c->found.contents + y * c->stride;
        const uint8_t *got = row + x * (c->reader == kCopyOut ? bytesOf(c->format) : 16);
        uint8_t raw[16];
        if (c->reader == kRawView) {  // R8Uint and R16Uint give one word each, the others whole words
            memcpy(raw, got, 16);
            got = raw;
        }
        const BOOL same = c->reader == kCopyOut || c->reader == kRawView ? sameBytes(c->format, got, bytes) : sameNumbers(c->format, (const uint32_t *)got, color);
        if (same || wrong++) continue;
        const uint32_t *w = (const uint32_t *)got;
        first = [NSString stringWithFormat:@"%u,%u: color %d expected, %08x", x, y, color, w[0]];
        if (c->reader != kCopyOut) first = [first stringByAppendingFormat:@" %08x %08x %08x", w[1], w[2], w[3]];
    }
    return wrong ? [NSString stringWithFormat:@"%u of %u wrong, first at %@", wrong, known, first] : @"right";
}

static void run(uint32_t seed) {
    randomState = seed * 7919u;
    (void)below(2);
    checks = [NSMutableArray array], committed = [NSMutableArray array];
    commands = [queue commandBuffer];
    enum { kFormatCount = sizeof kFormats / sizeof *kFormats };
    const Format *format = &kFormats[below(kFormatCount)];
    Texture *textures[2];
    textures[0] = newTexture(format, nil);
    textures[1] = newTexture(chance(75) ? format : &kFormats[below(kFormatCount)], textures[0]);
    const char *only = getenv("ONLY");
    if (only && !strstr(textures[0]->name.UTF8String, only) && !strstr(textures[1]->name.UTF8String, only)) return;
    if (!textures[0]->texture || !textures[1]->texture) return (void)printf("%u | no texture %s, %s\n", seed, textures[0]->name.UTF8String, textures[1]->name.UTF8String);
    for (uint32_t n = 6 + below(20); n; n--) {
        const uint32_t which = below(2), kind = below(100);
        Texture *t = textures[which], *other = textures[!which];
        if (kind < 38) pass(t, other);
        else if (kind < 52) upload(t);
        else if (kind < 66) copyBetween(t, chance(75) ? other : t);
        else if (kind < 78) writeInKernel(t);
        else if (kind < 82) makeMipmaps(t);
        else if (kind < 90) check(t);
        else commit(chance(40));
    }
    for (int n = 0; n < 6; n++) check(textures[n & 1]);
    commit(YES);
    for (id<MTLCommandBuffer> each in committed) if (each.error) printf("%u | GPU error: %s\n", seed, each.error.localizedDescription.UTF8String);
    [checks enumerateObjectsUsingBlock:^(Check *c, NSUInteger i, BOOL *stop) { printf("%u.%lu %s: %s\n", seed, i, c->how.UTF8String, resultOf(c).UTF8String); }];
}

int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 3) return printf("usage: colorfuzz <first seed> <last seed> [GPU name]\n"), 64;
    device = reproDevice(argc - 2, argv + 2, "Intel");
    if (!device) return printf("no such GPU\n"), 77;
    setvbuf(stdout, NULL, _IOLBF, 0);
    queue = [device newCommandQueue], made = [NSMutableDictionary dictionary], showsSteps = getenv("SHOW") != NULL;
    for (uint32_t seed = strtoul(argv[1], NULL, 10); seed <= strtoul(argv[2], NULL, 10); seed++) @autoreleasepool { run(seed); }
    return 0;
}}
