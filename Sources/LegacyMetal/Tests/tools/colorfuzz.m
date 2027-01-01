// colorfuzz <first seed> <last seed> [GPU name]: random clears, drawings, uploads, copies, shader writes, resolves and reads of two color
// textures, checked against a model kept by the CPU. Prints a line for each check: seed.number, texture | how it was read: right, or what is
// wrong. Compare two builds with depthfuzz-compare.py, which lists what only the second gets wrong. Seeds always give the same steps.
// SHOW=1 prints the steps, ONLY=<text> keeps to seeds whose textures' descriptions contain it, EARLY=1 makes all views with their texture,
// NEIGHBORS=1 also checks that the memory around textures from heaps and on buffers never changes,
// MEMORY=own|heap|surface|buffer puts all textures there that can be there (surfaces and buffers: 2D ones). Covered: 45 formats; 2D, arrays, cubes, 3D and 4x and 8x
// antialiased; memory of their own, of heaps, IOSurfaces and buffers; passes with two targets, with several layers, with only some channels
// written, through views and with resolves; copies of parts, of several slices and levels; reads and sampling, directly and through views.
#import "../repro.h"
#import "neighbors.h"
#import <IOSurface/IOSurface.h>

typedef enum { k2D, kArray, kCube, k3D, kMultisampled, kShapes } Shape;
typedef enum { kKernel, kKernelSampling, kFragment, kFragmentSampling, kCopyOut, kReaders } Reader;
typedef enum { kNoView, kView, kRawView, kViews } View;  // a raw view has an integer format
typedef enum { kNormalized, kSignedNormalized, kFloat, kUnsigned, kSigned } Kind;
typedef enum { kOwnMemory, kInHeap, kOnSurface, kOnBuffer } Memory;
typedef struct { uint32_t level, slice, x, y, w, h, slices; } Region;
static const char *const kShapeNames[] = {"2D", "array", "cube", "3D", "antialiased"};
static const char *const kReaderNames[] = {"kernel", "sampled in a kernel", "fragment", "sampled in a fragment", "copy to a buffer"};
static const char *const kViewNames[] = {"", " through a view", " through an integer view"};
static const char *const kMemoryNames[] = {"", " in a heap", " on an IOSurface", " on a buffer"};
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
    FORMAT(RGBA8Sint, R32Uint, kSigned, {8, 8, 8, 8}), FORMAT(RG16Sint, R32Uint, kSigned, {16, 16}), FORMAT(R32Sint, R32Uint, kSigned, {32}),
    FORMAT(A8Unorm, R8Uint, kNormalized, {0, 0, 0, 8}), FORMAT(BGR10A2Unorm, R32Uint, kNormalized, {10, 10, 10, 2}, YES),
    FORMAT(R8Snorm, R8Uint, kSignedNormalized, {8}), FORMAT(RG8Snorm, R16Uint, kSignedNormalized, {8, 8}), FORMAT(RGBA8Snorm, R32Uint, kSignedNormalized, {8, 8, 8, 8}),
    FORMAT(R16Snorm, R16Uint, kSignedNormalized, {16}), FORMAT(RG16Snorm, R32Uint, kSignedNormalized, {16, 16}),
    FORMAT(RGBA16Snorm, RG32Uint, kSignedNormalized, {16, 16, 16, 16}), FORMAT(RG11B10Float, R32Uint, kFloat, {11, 11, 10}), FORMAT(R8Sint, R8Uint, kSigned, {8}),
    FORMAT(RG8Sint, R16Uint, kSigned, {8, 8}), FORMAT(R16Sint, R16Uint, kSigned, {16}), FORMAT(RG16Uint, R32Uint, kUnsigned, {16, 16}),
    FORMAT(RGBA16Sint, RG32Uint, kSigned, {16, 16, 16, 16}), FORMAT(RG32Sint, RG32Uint, kSigned, {32, 32}), FORMAT(RGBA32Sint, RGBA32Uint, kSigned, {32, 32, 32, 32})};

// The model holds a color for each sample: two bits for each channel, the number of its value among those of the format's kind.
typedef uint16_t Color;
enum { kColors = 256, kUnknown = 0xffff, kAllChannels = MTLColorWriteMaskAll };
static const double kValues[][4] = {[kNormalized] = {0, 1, 0.2, 0.6}, [kSignedNormalized] = {0, 1, -1, 0.6}, [kFloat] = {0, 1, 0.25, 0.625}, [kUnsigned] = {0, 1, 2, 3}, [kSigned] = {0, 1, -5, 100}};

@interface Texture : NSObject {
    @public
    id<MTLTexture> texture;
    const Format *format;
    Shape shape;
    Memory memory;
    uint32_t w, h, levels, slices, samples;  // slices of a 3D texture: its depth
    BOOL writable, viewable, managed;
    NSMutableDictionary<NSNumber *, NSMutableData *> *model;  // by part: a color for each sample
    NSMutableDictionary<NSString *, id<MTLTexture>> *earlyViews;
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
    NSUInteger offset, stride;
    uint32_t samplesPerRow, rows;
    Reader reader;
    View view;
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

static uint32_t widthOf(const Texture *t, uint32_t level) { return MAX(t->w >> level, 1u); }
static uint32_t heightOf(const Texture *t, uint32_t level) { return MAX(t->h >> level, 1u); }
static uint32_t slicesOf(const Texture *t, uint32_t level) { return t->shape == k3D ? MAX(t->slices >> level, 1u) : t->slices; }
static NSUInteger bytesOf(const Format *f) { return (f->bits[0] + f->bits[1] + f->bits[2] + f->bits[3]) / 8; }
static Color *modelOf(Texture *t, uint32_t level, uint32_t slice) {
    NSNumber *part = @(level * 1000 + slice);
    NSMutableData *data = t->model[part];
    if (!data) {
        t->model[part] = data = [NSMutableData dataWithLength:widthOf(t, level) * heightOf(t, level) * t->samples * sizeof(Color)];
        memset(data.mutableBytes, 0xff, data.length);  // kUnknown
    }
    return data.mutableBytes;
}

static double channelOf(const Format *f, Color color, int channel) { return kValues[f->kind][color >> channel * 2 & 3]; }
static BOOL isNormalized(const Format *f) { return f->kind == kNormalized || f->kind == kSignedNormalized; }
static BOOL holdsIntegers(const Format *f) { return f->kind == kUnsigned || f->kind == kSigned; }
static uint32_t mostOf(const Format *f, int channel) { return ((1u << f->bits[channel]) - 1) >> (f->kind == kSignedNormalized); }  // the integer that stands for 1
static uint16_t halfOf(float value) { __fp16 half = value; uint16_t bits; memcpy(&bits, &half, 2); return bits; }
static double encodedForSRGB(double v) { return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055; }
static uint32_t channelBits(const Format *f, Color color, int channel) {
    const double value = channelOf(f, color, channel);
    const uint32_t bits = f->bits[channel], mask = bits == 32 ? UINT32_MAX : (1u << bits) - 1;
    if (isNormalized(f)) return (uint32_t)lrint((f->srgb && channel < 3 ? encodedForSRGB(value) : value) * mostOf(f, channel)) & mask;
    if (f->kind == kUnsigned) return (uint32_t)value & mask;
    if (f->kind == kSigned) return (uint32_t)(int32_t)value & mask;
    const float number = value;
    uint32_t whole;
    memcpy(&whole, &number, 4);
    return bits == 32 ? whole : bits == 16 ? halfOf(number) : halfOf(number) >> (15 - bits);  // the small ones have no sign
}
static void encode(const Format *f, Color color, uint8_t *bytes) {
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
static NSString *readCall(Shape shape, BOOL samples) {  // p: level, slice, width, samples
    switch (shape) {
        case k2D: return samples ? @"t.sample(nearest, place, level(p.x))" : @"t.read(at, p.x)";
        case k3D: return samples ? @"t.sample(nearest, float3(place, (p.y + 0.5) / t.get_depth(p.x)), level(p.x))" : @"t.read(uint3(at, p.y), p.x)";
        case kMultisampled: return @"t.read(at, sample)";
        default: return samples ? @"t.sample(nearest, place, p.y, level(p.x))" : @"t.read(at, p.y, p.x)";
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
static id<MTLLibrary> readers(Shape shape, NSString *type, BOOL samples) {
    return libraryFrom([NSString stringWithFormat:@"read %d %@ %d", shape, type, samples], [NSString stringWithFormat:
        @"typedef %s<%@, access::%s> T;\nconstexpr sampler nearest(filter::nearest, mip_filter::nearest, address::clamp_to_edge);\n"
         "static uint4 value(T t, uint2 at, uint sample, constant uint4 &p) {\n%s    return as_type<uint4>(%@);\n}\n"
         "kernel void read(T t [[texture(0)]], device uint4 *out [[buffer(0)]], constant uint4 &p [[buffer(1)]], constant uint &h [[buffer(2)]], uint3 i [[thread_position_in_grid]]) {\n"
         "    if (i.x < p.z && i.y < h) out[(i.y * p.z + i.x) * p.w + i.z] = value(t, i.xy, i.z, p);\n}\n"
         "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
         "fragment uint4 pixel(float4 position [[position]], T t [[texture(0)]], constant uint4 &p [[buffer(1)]]) {\n"
         "    const uint2 at = uint2(position.xy);\n    return value(t, uint2(at.x / p.w, at.y), at.x %% p.w, p);\n}\n",
        kTextureTypes[shape], type, samples ? "sample" : "read", samples ? "    const float2 place = (float2(at) + 0.5) / float2(t.get_width(p.x), t.get_height(p.x));\n" : "",
        readCall(shape, samples)]);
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

static BOOL isFlat(const Texture *t) { return t->shape != k3D && t->shape != kMultisampled; }
static id<MTLTexture> textureInMemory(MTLTextureDescriptor *d, const Format *f, Memory memory) {
    if (memory == kInHeap && hasNeighbors()) return newTextureBetweenNeighbors(device, d);
    if (memory == kInHeap) {
        MTLHeapDescriptor *heap = [MTLHeapDescriptor new];
        d.hazardTrackingMode = heap.hazardTrackingMode = MTLHazardTrackingModeTracked;  // heaps leave the order of passes to the app otherwise
        heap.size = [device heapTextureSizeAndAlignWithDescriptor:d].size, heap.storageMode = MTLStorageModePrivate;
        return [[device newHeapWithDescriptor:heap] newTextureWithDescriptor:d];
    }
    if (memory == kOnSurface) {
        const size_t row = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, d.width * bytesOf(f));
        NSDictionary *properties = @{(id)kIOSurfaceWidth: @(d.width), (id)kIOSurfaceHeight: @(d.height), (id)kIOSurfaceBytesPerElement: @(bytesOf(f)), (id)kIOSurfaceBytesPerRow: @(row)};
        IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
        id<MTLTexture> texture = [device newTextureWithDescriptor:d iosurface:surface plane:0];
        CFRelease(surface);
        return texture;
    }
    if (memory == kOnBuffer) {
        const NSUInteger alignment = [device minimumLinearTextureAlignmentForPixelFormat:d.pixelFormat], row = (d.width * bytesOf(f) + alignment - 1) / alignment * alignment;
        id<MTLBuffer> buffer = [device newBufferWithLength:row * (d.height + 1) options:d.resourceOptions];
        const NSUInteger offset = alignment * below(2);
        if (hasNeighbors()) hasBytesAround(buffer, (Used){offset, offset + row * d.height});
        return [buffer newTextureWithDescriptor:d offset:offset bytesPerRow:row];
    }
    return [device newTextureWithDescriptor:d];
}
static NSString *viewKey(BOOL raw, MTLTextureType type, NSRange levels, NSRange slices) {
    return [NSString stringWithFormat:@"%d %lu %@ %@", raw, (unsigned long)type, NSStringFromRange(levels), NSStringFromRange(slices)];
}
static id<MTLTexture> viewOf(const Texture *t, BOOL raw, MTLTextureType type, NSRange levels, NSRange slices) {
    return t->earlyViews[viewKey(raw, type, levels, slices)] ?: [t->texture newTextureViewWithPixelFormat:raw ? t->format->raw : t->format->format textureType:type levels:levels slices:slices];
}
static void makeViewsEarly(Texture *t) {  // all that placeOf can ask for
    NSMutableDictionary *views = [NSMutableDictionary dictionary];
    const uint32_t layers = isFlat(t) ? t->slices : 1;
    for (int raw = 0; raw < 2; raw++) for (uint32_t level = 0; level < t->levels; level++) for (uint32_t levels = 1; levels <= t->levels - level; levels++)
        for (uint32_t slice = 0; slice < layers; slice++) for (uint32_t slices = 1; slices <= layers - slice; slices++) for (int alone = 0; alone < 2; alone++) {
            if (alone && (slices > 1 || !isFlat(t))) continue;
            const MTLTextureType type = !isFlat(t) ? t->texture.textureType : alone ? MTLTextureType2D : MTLTextureType2DArray;
            const NSRange levelRange = NSMakeRange(level, levels), sliceRange = NSMakeRange(slice, slices);
            id<MTLTexture> view = viewOf(t, raw, type, levelRange, sliceRange);
            if (!view) printf("a view couldn't be made\n"), exit(2);
            views[viewKey(raw, type, levelRange, sliceRange)] = view;
        }
    t->earlyViews = views;
}
static Memory memoryAskedFor(Memory otherwise, Shape shape) {
    static const char *const kNames[] = {[kOwnMemory] = "own", [kInHeap] = "heap", [kOnSurface] = "surface", [kOnBuffer] = "buffer"};
    const char *name = getenv("MEMORY");
    for (Memory m = kOwnMemory; name && m <= kOnBuffer; m++) if (!strcmp(name, kNames[m])) return m <= kInHeap || shape == k2D ? m : otherwise;
    return otherwise;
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
    t->samples = t->shape != kMultisampled ? 1 : chance(70) ? 4 : 8;
    t->memory = t->shape == k2D && chance(35) ? (chance(70) ? kOnSurface : kOnBuffer) : chance(25) ? kInHeap : kOwnMemory;
    t->memory = memoryAskedFor(t->memory, t->shape);
    const BOOL isLinear = t->memory == kOnSurface || t->memory == kOnBuffer;
    const uint32_t most = t->shape == kMultisampled || isLinear ? 1 : 32 - __builtin_clz(MAX(t->w, t->h));
    t->levels = chance(50) ? 1 : 1 + below(most);
    t->writable = !format->srgb && t->shape != kMultisampled && chance(50);
    t->viewable = chance(50);
    t->managed = t->memory == kOnSurface || (t->shape != kMultisampled && t->memory != kInHeap && chance(15));
    t->model = [NSMutableDictionary dictionary];
    static const MTLTextureType kTypes[] = {MTLTextureType2D, MTLTextureType2DArray, MTLTextureTypeCube, MTLTextureType3D, MTLTextureType2DMultisample};
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = kTypes[t->shape], d.pixelFormat = format->format, d.width = t->w, d.height = t->h, d.mipmapLevelCount = t->levels, d.sampleCount = t->samples;
    if (t->shape == kArray) d.arrayLength = t->slices;
    if (t->shape == k3D) d.depth = t->slices;
    d.storageMode = t->managed ? MTLStorageModeManaged : MTLStorageModePrivate;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | (t->writable ? MTLTextureUsageShaderWrite : 0) | (t->viewable ? MTLTextureUsagePixelFormatView : 0);
    t->texture = textureInMemory(d, format, t->memory);
    if (t->viewable && getenv("EARLY")) makeViewsEarly(t);
    t->name = [NSString stringWithFormat:@"%s %s%s %ux%u levels %u slices %u%s%s%s%s", format->name, kShapeNames[t->shape], t->samples == 8 ? " 8x" : "", t->w, t->h, t->levels, t->slices,
                                         t->writable ? " writable" : "", t->viewable ? " viewable" : "", t->managed ? " managed" : "", kMemoryNames[t->memory]];
    return t;
}
static Region somePart(const Texture *t, BOOL whole) {
    Region r = {.level = below(t->levels), .slices = 1};
    r.slice = below(slicesOf(t, r.level));
    const uint32_t w = widthOf(t, r.level), h = heightOf(t, r.level);
    if (whole) return (Region){r.level, r.slice, 0, 0, w, h, 1};
    r.x = below(w), r.y = below(h);
    r.w = 1 + below(w - r.x), r.h = 1 + below(h - r.y);
    return r;
}
static NSString *describe(const Texture *t, Region r) {
    return [NSString stringWithFormat:@"%@ level %u slice %u to %u (%u,%u %ux%u)", t->name, r.level, r.slice, r.slice + r.slices - 1, r.x, r.y, r.w, r.h];
}
static Color mixed(Color old, Color color, MTLColorWriteMask channels) {  // what a drawing leaves that writes these channels
    if (channels == kAllChannels || color == kUnknown) return color;
    if (old == kUnknown) return kUnknown;
    Color bits = 0;
    for (int i = 0; i < 4; i++) if (channels & MTLColorWriteMaskRed >> i) bits |= 3 << i * 2;
    return (old & ~bits) | (color & bits);
}
static void drawInModel(Texture *t, Region r, uint32_t mask, MTLColorWriteMask channels, Color color) {
    const uint32_t samples = t->samples, w = widthOf(t, r.level);
    for (uint32_t slice = r.slice; slice < r.slice + r.slices; slice++) {
        Color *model = modelOf(t, r.level, slice);
        for (uint32_t y = r.y; y < r.y + r.h; y++) for (uint32_t x = r.x; x < r.x + r.w; x++) for (uint32_t s = 0; s < samples; s++)
            if (mask >> s & 1) model[(y * w + x) * samples + s] = mixed(model[(y * w + x) * samples + s], color, channels);
    }
}
static void fillModel(Texture *t, Region r, Color color) { drawInModel(t, r, UINT32_MAX, kAllChannels, color); }

typedef struct { id<MTLTexture> texture; Shape shape; uint32_t level, slice; } Place;  // where a part of a texture is found: in the texture or in a view
static uint32_t someFirst(uint32_t at) { return chance(50) ? at : below(at + 1); }
static uint32_t someCount(uint32_t first, uint32_t at, uint32_t all) { return at - first + 1 + (chance(50) ? 0 : below(all - at)); }
static Place placeOf(const Texture *t, View view, Region r) {  // a view may hold more levels and slices than the part's
    if (view == kNoView) return (Place){t->texture, t->shape, r.level, r.slice};
    const BOOL raw = view == kRawView;
    const uint32_t level = someFirst(r.level), levels = someCount(level, r.level, t->levels);
    if (!isFlat(t)) return (Place){viewOf(t, raw, t->texture.textureType, NSMakeRange(level, levels), NSMakeRange(0, 1)), t->shape, r.level - level, r.slice};
    const uint32_t slice = someFirst(r.slice), slices = someCount(slice, r.slice, t->slices);
    const Shape shape = slices > 1 || chance(30) ? kArray : k2D;
    return (Place){viewOf(t, raw, shape == kArray ? MTLTextureType2DArray : MTLTextureType2D, NSMakeRange(level, levels), NSMakeRange(slice, slices)), shape, r.level - level, r.slice - slice};
}
static View someView(const Texture *t) { return t->viewable ? below(kViews) : kNoView; }
static View someViewOfSameFormat(const Texture *t) { return t->viewable && chance(50) ? kView : kNoView; }

static void colorAsNumbers(const Format *f, Color color, uint32_t bits[4]) {  // as a shader's float4, int4 or uint4
    for (int i = 0; i < 4; i++) {
        const double value = channelOf(f, color, i);
        const float number = value;
        holdsIntegers(f) ? (void)(bits[i] = (uint32_t)(int32_t)value) : (void)memcpy(&bits[i], &number, 4);
    }
}
enum { kMostTargets = 2 };
typedef struct { Texture *t; Region r; View view; MTLColorWriteMask channels; } Target;
static id<MTLRenderPipelineState> drawer(const Target *targets, int count, BOOL layered) {
    const uint32_t samples = targets[0].t->samples;
    NSMutableString *outputs = [NSMutableString string], *colors = [NSMutableString string], *key = [NSMutableString stringWithFormat:@"%d %d", samples > 1, layered];
    for (int i = 0; i < count; i++) {
        NSString *type = numberType(targets[i].t->format);
        [outputs appendFormat:@"%@4 color%d [[color(%d)]]; ", type, i, i];
        [colors appendFormat:@"%sas_type<%@4>(colors[%d])", i ? ", " : "", type, i];
        [key appendFormat:@" %@", type];
    }
    id<MTLLibrary> library = libraryFrom([@"draw " stringByAppendingString:key], [NSString stringWithFormat:
        @"struct Corner { float4 position [[position]];%s };\n"
         "vertex Corner full(uint i [[vertex_id]], uint layer [[instance_id]]) { return {float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1)%s}; }\nstruct Out { %@%s };\n"
         "fragment Out draw(constant uint4 *colors [[buffer(0)]], constant uint &mask [[buffer(1)]]) { return {%@%s}; }\n",
        layered ? " uint layer [[render_target_array_index]];" : "", layered ? ", layer" : "", outputs, samples > 1 ? "uint mask [[sample_mask]];" : "", colors, samples > 1 ? ", mask" : ""]);
    [key appendFormat:@" %u", samples];
    for (int i = 0; i < count; i++) [key appendFormat:@" %lu %lu", targets[i].t->format->format, targets[i].channels];
    return makeOnce([@"drawer " stringByAppendingString:key], ^id {
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"], p.fragmentFunction = [library newFunctionWithName:@"draw"];
        for (int i = 0; i < count; i++) p.colorAttachments[i].pixelFormat = targets[i].t->format->format, p.colorAttachments[i].writeMask = targets[i].channels;
        p.rasterSampleCount = samples;
        if (layered) p.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
        return [device newRenderPipelineStateWithDescriptor:p error:nil];
    });
}
// The samples' colors where all of them agree.
static void resolveModel(Texture *t, Texture *into, Region to) {
    const Color *from = modelOf(t, 0, 0);
    Color *model = modelOf(into, to.level, to.slice);
    for (uint32_t i = 0; i < t->w * t->h; i++) {
        const Color *s = from + i * t->samples;
        model[i] = s[0];
        for (uint32_t k = 1; k < t->samples; k++) if (s[k] != s[0]) model[i] = kUnknown;
    }
}
static void resolveInto(MTLRenderPassColorAttachmentDescriptor *a, Texture *other, Region to, BOOL keeps) {
    const Place place = placeOf(other, someViewOfSameFormat(other), to);
    a.storeAction = keeps ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionMultisampleResolve;
    a.resolveTexture = place.texture, a.resolveLevel = place.level;
    place.shape == k3D ? (a.resolveDepthPlane = place.slice) : (a.resolveSlice = place.slice);
    step(@"  resolved into %@%s", describe(other, to), keeps ? "" : ", samples not kept");
}
static void attach(MTLRenderPassColorAttachmentDescriptor *a, const Target *target) {
    Texture *t = target->t;
    const Place place = placeOf(t, target->view, target->r);
    a.texture = place.texture, a.level = place.level;
    place.shape == k3D ? (a.depthPlane = place.slice) : (a.slice = place.slice);
    const BOOL clears = chance(50);
    const Color clear = below(kColors);
    a.loadAction = clears ? MTLLoadActionClear : MTLLoadActionLoad, a.storeAction = MTLStoreActionStore;
    a.clearColor = MTLClearColorMake(channelOf(t->format, clear, 0), channelOf(t->format, clear, 1), channelOf(t->format, clear, 2), channelOf(t->format, clear, 3));
    step(@"pass on %@%s: %@, writes %lx", describe(t, target->r), kViewNames[target->view], clears ? [NSString stringWithFormat:@"color %02x", clear] : @"loaded", target->channels);
    if (clears) fillModel(t, target->r, clear);
}
static Target someTarget(Texture *t) {
    static const MTLColorWriteMask kChannels[] = {MTLColorWriteMaskAlpha, kAllChannels & ~MTLColorWriteMaskAlpha, MTLColorWriteMaskRed | MTLColorWriteMaskBlue};
    return (Target){t, somePart(t, YES), someViewOfSameFormat(t), chance(60) ? kAllChannels : kChannels[below(3)]};
}
static void pass(Texture *t, Texture *other) {
    Target targets[kMostTargets] = {someTarget(t)};
    Region *r = &targets[0].r;
    int count = 1;
    if (t->samples == other->samples && chance(40)) {
        targets[1] = someTarget(other);
        count += targets[1].r.w == r->w && targets[1].r.h == r->h;
    }
    const BOOL layered = count == 1 && t->slices > 1 && chance(30);
    if (layered) r->slice = 0, r->slices = slicesOf(t, r->level), targets[0].view = kNoView;
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    if (layered) d.renderTargetArrayLength = r->slices;
    for (int i = 0; i < count; i++) attach(d.colorAttachments[i], &targets[i]);
    Region to = {0};
    BOOL resolves = NO, keeps = YES;
    if (t->samples > 1 && count == 1 && !holdsIntegers(t->format) && other->samples == 1 && other->format == t->format && chance(60)) {
        to = somePart(other, YES);
        resolves = to.w == t->w && to.h == t->h;
    }
    if (resolves) resolveInto(d.colorAttachments[0], other, to, keeps = chance(70));
    id<MTLRenderPipelineState> pipeline = drawer(targets, count, layered);
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:d];
    if (pipeline) [encoder setRenderPipelineState:pipeline];
    for (uint32_t n = pipeline ? below(4) : 0; n; n--) {
        const BOOL whole = chance(30);
        const uint32_t x = whole ? 0 : below(r->w), y = whole ? 0 : below(r->h), w = whole ? r->w : 1 + below(r->w - x), h = whole ? r->h : 1 + below(r->h - y);
        const uint32_t all = (1u << t->samples) - 1, mask = t->samples == 1 || chance(50) ? all : 1 + below(all);
        uint32_t colors[kMostTargets][4] = {0};
        for (int i = 0; i < count; i++) {
            const Color color = below(kColors);
            colorAsNumbers(targets[i].t->format, color, colors[i]);
            drawInModel(targets[i].t, (Region){targets[i].r.level, targets[i].r.slice, x, y, w, h, targets[i].r.slices}, mask, targets[i].channels, color);
            step(@"  draw %u,%u %ux%u color %02x samples %x", x, y, w, h, color, mask);
        }
        [encoder setFragmentBytes:colors length:sizeof colors atIndex:0];
        [encoder setFragmentBytes:&mask length:sizeof mask atIndex:1];
        [encoder setScissorRect:(MTLScissorRect){x, y, w, h}];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:r->slices];
    }
    [encoder endEncoding];
    if (resolves) resolveModel(t, other, to);
    if (!keeps) fillModel(t, *r, kUnknown);
}

// Texels for a region, each with a color of its own, and the model's.
static NSData *someTexels(Texture *t, Region r, NSUInteger bytesPerRow, NSUInteger bytesPerImage) {
    NSMutableData *data = [NSMutableData dataWithLength:bytesPerImage * r.slices];
    const Color first = below(kColors), stepX = below(kColors), stepY = below(kColors);
    for (uint32_t slice = 0; slice < r.slices; slice++) {
        Color *model = modelOf(t, r.level, r.slice + slice);
        for (uint32_t y = 0; y < r.h; y++) for (uint32_t x = 0; x < r.w; x++) {
            const Color color = (first + x * stepX + y * stepY + slice) % kColors;
            encode(t->format, color, (uint8_t *)data.mutableBytes + slice * bytesPerImage + y * bytesPerRow + x * bytesOf(t->format));
            model[(r.y + y) * widthOf(t, r.level) + r.x + x] = color;
        }
    }
    return data;
}
static MTLOrigin originOf(const Texture *t, Region r) { return MTLOriginMake(r.x, r.y, t->shape == k3D ? r.slice : 0); }
static NSUInteger arraySliceOf(const Texture *t, Region r) { return t->shape == k3D ? 0 : r.slice; }
static void upload(Texture *t) {
    if (t->shape == kMultisampled) return;
    Region r = somePart(t, chance(40));
    if (t->shape == k3D) r.slices = 1 + below(slicesOf(t, r.level) - r.slice);
    const BOOL byCPU = t->managed && chance(50);
    const NSUInteger row = byCPU || chance(50) ? r.w * bytesOf(t->format) : (r.w * bytesOf(t->format) + 255) / 256 * 256;
    const NSUInteger image = row * (r.h + (t->shape == k3D ? below(3) : 0));
    NSData *texels = someTexels(t, r, row, image);
    step(@"%s %@, %lu bytes per row", byCPU ? "replaceRegion" : "upload", describe(t, r), row);
    if (byCPU) {
        commit(YES);
        [t->texture replaceRegion:(MTLRegion){originOf(t, r), MTLSizeMake(r.w, r.h, r.slices)} mipmapLevel:r.level slice:arraySliceOf(t, r) withBytes:texels.bytes bytesPerRow:row
                    bytesPerImage:t->shape == k3D ? image : 0];
        return;
    }
    id<MTLBuffer> buffer = [device newBufferWithBytes:texels.bytes length:texels.length options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromBuffer:buffer sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:image sourceSize:MTLSizeMake(r.w, r.h, r.slices) toTexture:t->texture
        destinationSlice:arraySliceOf(t, r) destinationLevel:r.level destinationOrigin:originOf(t, r)];
    [blit endEncoding];
}
static void copyModel(Texture *from, Region a, Texture *to, Region b) {
    const uint32_t samples = from->samples;
    for (uint32_t slice = 0; slice < a.slices; slice++) {
        const Color *source = modelOf(from, a.level, a.slice + slice);
        Color *target = modelOf(to, b.level, b.slice + slice);
        for (uint32_t y = 0; y < a.h; y++)
            memmove(target + ((b.y + y) * widthOf(to, b.level) + b.x) * samples, source + ((a.y + y) * widthOf(from, a.level) + a.x) * samples, a.w * samples * sizeof(Color));
    }
}
static void copyBetween(Texture *from, Texture *to) {
    if (from->format != to->format || from->samples != to->samples) return;
    const BOOL whole = from->shape == kMultisampled;
    if (whole && (from->w != to->w || from->h != to->h)) return;
    Region a = somePart(from, whole || chance(30)), b = somePart(to, whole);
    if (!whole) {
        a.w = MIN(a.w, widthOf(to, b.level)), a.h = MIN(a.h, heightOf(to, b.level));
        b.x = below(widthOf(to, b.level) - a.w + 1), b.y = below(heightOf(to, b.level) - a.h + 1);
    }
    if (from != to && from->shape == k3D && to->shape == k3D) a.slices = 1 + below(MIN(slicesOf(from, a.level) - a.slice, slicesOf(to, b.level) - b.slice));
    b.w = a.w, b.h = a.h, b.slices = a.slices;
    if (from == to && a.level == b.level && a.slice == b.slice) return;
    step(@"copy %@ to %@", describe(from, a), describe(to, b));
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:from->texture sourceSlice:arraySliceOf(from, a) sourceLevel:a.level sourceOrigin:originOf(from, a) sourceSize:MTLSizeMake(a.w, a.h, a.slices)
                toTexture:to->texture destinationSlice:arraySliceOf(to, b) destinationLevel:b.level destinationOrigin:originOf(to, b)];
    [blit endEncoding];
    copyModel(from, a, to, b);
}
static void copySlices(Texture *from, Texture *to) {  // whole slices and levels, with one call
    Region a = somePart(from, YES), b = somePart(to, YES);
    if (from == to || from->format != to->format || from->samples != to->samples || from->shape == k3D || to->shape == k3D || a.w != b.w || a.h != b.h) return;
    const uint32_t slices = 1 + below(MIN(from->slices - a.slice, to->slices - b.slice)), levels = 1 + below(MIN(from->levels - a.level, to->levels - b.level));
    step(@"copy %u slices and %u levels of %@ to %@", slices, levels, describe(from, a), describe(to, b));
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:from->texture sourceSlice:a.slice sourceLevel:a.level toTexture:to->texture destinationSlice:b.slice destinationLevel:b.level sliceCount:slices levelCount:levels];
    [blit endEncoding];
    for (uint32_t i = 0; i < levels; i++) {
        const uint32_t w = widthOf(from, a.level + i), h = heightOf(from, a.level + i);
        copyModel(from, (Region){a.level + i, a.slice, 0, 0, w, h, slices}, to, (Region){b.level + i, b.slice, 0, 0, w, h, slices});
    }
}
static void writeInKernel(Texture *t) {
    if (!t->writable) return;
    const Region r = somePart(t, chance(40));
    const View view = someViewOfSameFormat(t);
    const Place at = placeOf(t, view, r);
    const Shape shape = at.shape;
    const Color color = below(kColors);
    NSString *type = numberType(t->format), *key = [NSString stringWithFormat:@"write %d %@", shape, type];
    id<MTLLibrary> library = libraryFrom(key, [NSString stringWithFormat:
        @"kernel void fill(%s<%@, access::write> t [[texture(0)]], constant uint4 &color [[buffer(0)]], constant uint4 &p [[buffer(1)]], constant uint2 &size [[buffer(2)]],\n"
         "                 uint2 i [[thread_position_in_grid]]) {\n    if (any(i >= size)) return;\n    const uint2 at = i + p.zw;\n    const %@4 c = as_type<%@4>(color);\n    %@;\n}\n",
        kTextureTypes[shape], type, type, type, writeCall(shape)]);
    id<MTLComputePipelineState> pipeline = kernelNamed(@"fill", library, key);
    if (!pipeline) return;
    uint32_t bits[4];
    colorAsNumbers(t->format, color, bits);
    const uint32_t place[4] = {at.level, at.slice, r.x, r.y}, size[2] = {r.w, r.h};
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    [encoder setTexture:at.texture atIndex:0];
    [encoder setBytes:bits length:sizeof bits atIndex:0];
    [encoder setBytes:place length:sizeof place atIndex:1];
    [encoder setBytes:size length:sizeof size atIndex:2];
    [encoder dispatchThreadgroups:MTLSizeMake((r.w + 3) / 4, (r.h + 3) / 4, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
    [encoder endEncoding];
    fillModel(t, r, color);
    step(@"kernel writes color %02x%s to %@", color, kViewNames[view], describe(t, r));
}
// Known only where the first level is of one color: that is what all others get.
static void makeMipmaps(Texture *t) {
    if (t->levels == 1 || holdsIntegers(t->format) || bytesOf(t->format) / MAX(1, (t->format->bits[0] == 32) * 4) >= 4) return;
    for (uint32_t slice = 0; slice < t->slices; slice++) {
        const Color *first = modelOf(t, 0, slice);
        BOOL uniform = t->shape != k3D;
        for (uint32_t i = 1; i < t->w * t->h; i++) uniform = uniform && first[i] == first[0];
        for (uint32_t level = 1; level < t->levels; level++) {
            if (slice >= slicesOf(t, level)) continue;
            const Region all = {level, slice, 0, 0, widthOf(t, level), heightOf(t, level), 1};
            fillModel(t, all, uniform ? first[0] : kUnknown);
        }
    }
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit generateMipmapsForTexture:t->texture];
    [blit endEncoding];
    step(@"mipmaps of %@", t->name);
}

static NSData *modelOfPart(Texture *t, Region r) {
    NSMutableData *part = [NSMutableData data];
    for (uint32_t y = r.y; y < r.y + r.h; y++) [part appendBytes:modelOf(t, r.level, r.slice) + (y * widthOf(t, r.level) + r.x) * t->samples length:r.w * t->samples * sizeof(Color)];
    return part;
}
static void check(Texture *t) {
    Reader reader = below(kReaders);
    const View view = reader == kCopyOut ? kNoView : someView(t);
    if (reader == kCopyOut && t->samples > 1) reader = kFragment;
    const Region r = somePart(t, reader != kCopyOut || chance(50));
    const Place at = placeOf(t, view, r);
    const Shape shape = at.shape;
    if (shape == kCube || shape == kMultisampled) reader = reader == kKernelSampling ? kKernel : reader == kFragmentSampling ? kFragment : reader;
    const BOOL samples = reader == kKernelSampling || reader == kFragmentSampling;
    Check *c = [Check new];
    c->want = modelOfPart(t, r);
    c->format = t->format, c->reader = reader, c->view = view, c->samplesPerRow = r.w * t->samples, c->rows = r.h;
    c->how = [NSString stringWithFormat:@"%@ | %s%s level %u slice %u (%u,%u %ux%u)", t->name, kReaderNames[reader], kViewNames[view], r.level, r.slice, r.x, r.y, r.w, r.h];
    step(@"check %lu: %@", checks.count, c->how);
    NSString *type = view == kRawView ? @"uint" : numberType(t->format);
    const uint32_t place[4] = {at.level, at.slice, r.w, t->samples}, h = r.h;
    if (reader == kCopyOut) {
        const NSUInteger texel = bytesOf(t->format);
        c->stride = chance(50) ? r.w * texel : (r.w * texel + 255) / 256 * 256, c->offset = below(5) * texel;
        c->found = [device newBufferWithLength:c->offset + c->stride * r.h options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromTexture:t->texture sourceSlice:arraySliceOf(t, r) sourceLevel:r.level sourceOrigin:originOf(t, r) sourceSize:MTLSizeMake(r.w, r.h, 1) toBuffer:c->found
            destinationOffset:c->offset destinationBytesPerRow:c->stride destinationBytesPerImage:c->stride * r.h];
        [blit endEncoding];
    } else if (reader == kFragment || reader == kFragmentSampling) {
        id<MTLLibrary> library = readers(shape, type, samples);
        id<MTLRenderPipelineState> pipeline = makeOnce([NSString stringWithFormat:@"pixel %d %@ %d", shape, type, samples], ^id {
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
        [encoder setFragmentTexture:at.texture atIndex:0];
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
        id<MTLComputePipelineState> pipeline = kernelNamed(@"read", readers(shape, type, samples), [NSString stringWithFormat:@"read %d %@ %d", shape, type, samples]);
        if (!pipeline) return;
        c->stride = c->samplesPerRow * 16;
        c->found = [device newBufferWithLength:c->stride * r.h options:MTLResourceStorageModeShared];
        id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        [encoder setTexture:at.texture atIndex:0];
        [encoder setBuffer:c->found offset:0 atIndex:0];
        [encoder setBytes:place length:sizeof place atIndex:1];
        [encoder setBytes:&h length:sizeof h atIndex:2];
        [encoder dispatchThreadgroups:MTLSizeMake((r.w + 3) / 4, (r.h + 3) / 4, t->samples) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
        [encoder endEncoding];
    }
    [checks addObject:c];
}

static BOOL sameBytes(const Format *f, const uint8_t *got, const uint8_t *want) {
    for (NSUInteger i = 0; i < bytesOf(f); i++) if (abs(got[i] - want[i]) > f->srgb) return NO;
    return YES;
}
static double storedValue(const Format *f, Color color, int channel) {  // the nearest one that the format has
    const double value = channelOf(f, color, channel);
    return isNormalized(f) && !f->srgb ? lrint(value * mostOf(f, channel)) / (double)mostOf(f, channel) : value;
}
static BOOL sameNumbers(const Format *f, const uint32_t got[4], Color color) {
    for (int i = 0; i < 4; i++) {
        const double want = f->bits[i] ? storedValue(f, color, i) : i == 3;
        if (f->kind == kUnsigned ? got[i] != (uint32_t)want : f->kind == kSigned ? (int32_t)got[i] != (int32_t)want : NO) return NO;
        if (holdsIntegers(f)) continue;
        float number;
        memcpy(&number, &got[i], 4);
        const double tolerance = f->srgb ? 0.006 : isNormalized(f) && f->bits[i] ? 0.25 / mostOf(f, i) : 1e-6;
        if (!(fabs(number - want) <= tolerance)) return NO;
    }
    return YES;
}
static NSString *resultOf(const Check *c) {
    const Color *want = c->want.bytes;
    uint32_t wrong = 0, known = 0;
    NSString *first = @"";
    for (uint32_t y = 0; y < c->rows; y++) for (uint32_t x = 0; x < c->samplesPerRow; x++) {
        const Color color = want[y * c->samplesPerRow + x];
        if (color == kUnknown) continue;
        known++;
        uint8_t bytes[16] = {0};
        encode(c->format, color, bytes);
        const uint8_t *row = (const uint8_t *)c->found.contents + c->offset + y * c->stride;
        const uint8_t *got = row + x * (c->reader == kCopyOut ? bytesOf(c->format) : 16);
        uint8_t raw[16];
        if (c->view == kRawView) {  // R8Uint and R16Uint give one word each, the others whole words
            memcpy(raw, got, 16);
            got = raw;
        }
        const BOOL same = c->reader == kCopyOut || c->view == kRawView ? sameBytes(c->format, got, bytes) : sameNumbers(c->format, (const uint32_t *)got, color);
        if (same || wrong++) continue;
        const uint32_t *w = (const uint32_t *)got;
        first = [NSString stringWithFormat:@"%u,%u: color %02x expected, %08x", x, y, color, w[0]];
        if (c->reader != kCopyOut) first = [first stringByAppendingFormat:@" %08x %08x %08x", w[1], w[2], w[3]];
    }
    return wrong ? [NSString stringWithFormat:@"%u of %u wrong, first at %@", wrong, known, first] : @"right";
}

static void run(uint32_t seed) {
    randomState = seed * 7919u;
    (void)below(2);
    checks = [NSMutableArray array], committed = [NSMutableArray array];
    commands = [queue commandBuffer];
    forgetNeighbors();
    enum { kFormatCount = sizeof kFormats / sizeof *kFormats };
    const Format *format = &kFormats[below(kFormatCount)];
    Texture *textures[2];
    textures[0] = newTexture(format, nil);
    textures[1] = newTexture(chance(75) ? format : &kFormats[below(kFormatCount)], textures[0]);
    const char *only = getenv("ONLY");
    if (only && !strstr(textures[0]->name.UTF8String, only) && !strstr(textures[1]->name.UTF8String, only)) return;
    if (!textures[0]->texture || !textures[1]->texture) return (void)printf("%u | no texture %s, %s\n", seed, textures[0]->name.UTF8String, textures[1]->name.UTF8String);
    fillNeighbors(commands);
    for (uint32_t n = 6 + below(20); n; n--) {
        const uint32_t which = below(2), kind = below(100);
        Texture *t = textures[which], *other = textures[!which];
        if (kind < 38) pass(t, other);
        else if (kind < 52) upload(t);
        else if (kind < 63) copyBetween(t, chance(75) ? other : t);
        else if (kind < 67) copySlices(t, other);
        else if (kind < 78) writeInKernel(t);
        else if (kind < 82) makeMipmaps(t);
        else if (kind < 90) check(t);
        else commit(chance(40));
    }
    for (int n = 0; n < 6; n++) check(textures[n & 1]);
    commit(YES);
    for (id<MTLCommandBuffer> each in committed) if (each.error) printf("%u | GPU error: %s\n", seed, each.error.localizedDescription.UTF8String);
    [checks enumerateObjectsUsingBlock:^(Check *c, NSUInteger i, BOOL *stop) { printf("%u.%lu %s: %s\n", seed, i, c->how.UTF8String, resultOf(c).UTF8String); }];
    NSString *changed = changedNeighbors(queue);
    if (changed) printf("%u.n %s, %s | around them: changed%s\n", seed, textures[0]->name.UTF8String, textures[1]->name.UTF8String, changed.UTF8String);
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
