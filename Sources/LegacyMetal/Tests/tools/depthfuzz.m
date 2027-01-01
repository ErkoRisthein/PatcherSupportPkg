// depthfuzz <first seed> <last seed> [GPU name]: random drawings, uploads, copies and reads of two depth or stencil textures, checked against a
// model kept by the CPU. Prints a line for each check: seed.number, texture | how it was read: right, or what is wrong. Many are wrong with
// any driver, so compare two builds with depthfuzz-compare.py, which lists what only the second gets wrong. Seeds always give the same steps.
// SHOW=1 prints the steps, ONLY=<text> keeps to seeds whose textures' descriptions contain it, ARGUMENTS=1 reads through argument buffers too
// (plain OCLP 3.0.0 aborts on those), EARLY=1 makes all views with their texture, not when they're used, and the first passes use them, too, NEIGHBORS=1 also checks
// that the textures beside one from a heap never change. Passes have one or several layers, all planes of the format or one, may draw through a view, beside a color
// target, or in parts (a parallel encoder).
#import "../repro.h"
#import "neighbors.h"

typedef enum { k2D, kArray, kCube, kMultisampled } Shape;
typedef enum { kDrawnAndRead, kOnlyDrawn, kOnlyRead } Use;
typedef enum { kKernel, kArgumentBuffer, kFragment, kVertex, kCopyOut, kReaders } Reader;
typedef struct { uint32_t level, slice, x, y, w, h; } Region;
typedef struct { BOOL depth, stencil, color; uint32_t layers; } Attached;  // to a pass
static const char *const kShapeNames[] = {"2D", "array", "cube", "antialiased"};
static const char *const kReaderNames[] = {"kernel", "argument buffer", "fragment", "vertex", "copy to a buffer"};

@interface Texture : NSObject {
    @public
    id<MTLTexture> texture;
    id<MTLHeap> heap;
    Shape shape;
    Use use;
    uint32_t w, h, levels, slices;
    BOOL viewable;
    NSMutableDictionary<NSNumber *, NSMutableData *> *depth, *stencil;  // by part: a float, a byte for each sample
    NSMutableDictionary<NSString *, id<MTLTexture>> *earlyViews;
    NSString *name;
}
@end
@implementation Texture
@end
@interface Check : NSObject {
    @public
    id<MTLBuffer> found;
    NSData *want;  // floats
    NSString *how;
    NSUInteger stride;
    uint32_t samplesPerRow, rows;
    BOOL stencil, copied;
}
@end
@implementation Check
@end

static uint32_t randomState;
static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLCommandBuffer> commands;
static MTLPixelFormat format;
static const char *formatName;
static uint32_t samples;
static BOOL failedOnGPU;
static NSMutableDictionary *made;  // libraries and pipeline states
static NSMutableArray<Check *> *checks;
static NSMutableString *steps;

static uint32_t pick(uint32_t n) { return ((randomState = randomState * 1664525u + 1013904223u) >> 8) % n; }
static BOOL chance(int percent) { return pick(100) < (uint32_t)percent; }
static BOOL hasDepth(void) { return format != MTLPixelFormatStencil8; }
static BOOL hasStencil(void) { return format == MTLPixelFormatStencil8 || format == MTLPixelFormatDepth32Float_Stencil8; }
static BOOL pickPlane(void) { return hasStencil() && (!hasDepth() || chance(50)); }  // whether it's stencil
static uint32_t widthAt(Texture *t, uint32_t level) { return MAX(1u, t->w >> level); }
static uint32_t heightAt(Texture *t, uint32_t level) { return MAX(1u, t->h >> level); }
static NSUInteger bytesPerTexel(BOOL stencil) { return stencil ? 1 : format == MTLPixelFormatDepth16Unorm ? 2 : 4; }
static NSUInteger aligned(NSUInteger bytes) { return (bytes + 255) & ~255ul; }
static Region wholePart(Texture *t, uint32_t level, uint32_t slice) { return (Region){level, slice, 0, 0, widthAt(t, level), heightAt(t, level)}; }
static Region pickPart(Texture *t) {
    uint32_t level = pick(t->levels);
    return wholePart(t, level, pick(t->slices));
}
static NSNumber *partKey(uint32_t level, uint32_t slice) { return @(level * 100 + slice); }
static float *depthOf(Texture *t, Region r) { return t->depth[partKey(r.level, r.slice)].mutableBytes; }
static uint8_t *stencilOf(Texture *t, Region r) { return t->stencil[partKey(r.level, r.slice)].mutableBytes; }
static NSString *text(Region r) { return [NSString stringWithFormat:@"level %u slice %u (%u,%u %ux%u)", r.level, r.slice, r.x, r.y, r.w, r.h]; }
static void step(NSString *line, ...) __attribute__((format(__NSString__, 1, 2)));
static void step(NSString *line, ...) {
    va_list values;
    va_start(values, line);
    [steps appendFormat:@"  %@\n", [[NSString alloc] initWithFormat:line arguments:values]];
    va_end(values);
}
static id orDie(id object, NSError *error) {
    if (object) return object;
    printf("%s\n", error.description.UTF8String ?: "a texture, buffer or heap couldn't be made");
    exit(2);
}

// Textures

static BOOL makesViewsEarly(void) { return getenv("EARLY") != NULL; }
static id<MTLTexture> viewOf(Texture *t, MTLPixelFormat shown, MTLTextureType type, NSRange levels, NSRange slices) {
    NSString *key = [NSString stringWithFormat:@"%lu %lu %@ %@", (unsigned long)shown, (unsigned long)type, NSStringFromRange(levels), NSStringFromRange(slices)];
    id<MTLTexture> view = t->earlyViews[key] ?: orDie([t->texture newTextureViewWithPixelFormat:shown textureType:type levels:levels slices:slices], nil);
    if (makesViewsEarly()) t->earlyViews[key] = view;
    return view;
}
static id<MTLTexture> viewOfPart(Texture *t, uint32_t level, uint32_t slice, BOOL alone) {  // one level and slice, or all from there on
    return viewOf(t, format, samples > 1 ? MTLTextureType2DMultisample : alone ? MTLTextureType2D : MTLTextureType2DArray,
                  NSMakeRange(level, alone ? 1 : t->levels - level), NSMakeRange(slice, alone ? 1 : t->slices - slice));
}
static id<MTLTexture> viewOfAll(Texture *t, MTLPixelFormat shown) {
    return viewOf(t, shown, t->texture.textureType, NSMakeRange(0, t->levels), NSMakeRange(0, t->slices));
}
static void makeViews(Texture *t) {
    viewOfAll(t, format);
    if (hasDepth() && hasStencil()) viewOfAll(t, MTLPixelFormatX32_Stencil8);
    for (uint32_t level = 0; level < t->levels; level++)
        for (uint32_t slice = 0; slice < t->slices; slice++)
            for (int alone = samples > 1; alone < 2; alone++) viewOfPart(t, level, slice, alone);
}
static Texture *newTexture(void) {
    Texture *t = [Texture new];
    t->shape = samples > 1 ? kMultisampled : (Shape)pick(3);
    t->w = 4 + pick(chance(30) ? 500 : 120);
    t->h = 4 + pick(chance(30) ? 300 : 120);
    if (t->shape == kCube) t->h = t->w = MIN(t->w, 128u);
    t->slices = t->shape == kCube ? 6 : t->shape == kArray ? 1 + pick(4) : 1;
    t->levels = samples == 1 && chance(50) ? MIN(1 + pick(4), 32u - (uint32_t)__builtin_clz(MAX(t->w, t->h))) : 1;
    t->use = samples > 1 || chance(70) ? kDrawnAndRead : chance(50) ? kOnlyDrawn : kOnlyRead;
    t->viewable = chance(60);
    BOOL inHeap = chance(20);
    static const MTLTextureType types[] = {MTLTextureType2D, MTLTextureType2DArray, MTLTextureTypeCube, MTLTextureType2DMultisample};
    static const MTLTextureUsage usages[] = {MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, MTLTextureUsageRenderTarget, MTLTextureUsageShaderRead};
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = types[t->shape];
    d.pixelFormat = format;
    d.width = t->w;
    d.height = t->h;
    d.mipmapLevelCount = t->levels;
    d.sampleCount = samples;
    if (t->shape == kArray) d.arrayLength = t->slices;
    d.usage = usages[t->use] | (t->viewable ? MTLTextureUsagePixelFormatView : 0);
    d.storageMode = MTLStorageModePrivate;
    if (inHeap && !hasNeighbors()) {
        MTLHeapDescriptor *h = [MTLHeapDescriptor new];
        h.storageMode = MTLStorageModePrivate;
        h.hazardTrackingMode = MTLHazardTrackingModeTracked;  // untracked by default: then the app has to keep passes and shaders in order
        h.size = [device heapTextureSizeAndAlignWithDescriptor:d].size + 65536;
        t->heap = orDie([device newHeapWithDescriptor:h], nil);
    }
    t->texture = orDie(!inHeap ? [device newTextureWithDescriptor:d] : hasNeighbors() ? newTextureBetweenNeighbors(device, d) : [t->heap newTextureWithDescriptor:d], nil);
    static const char *const uses[] = {"", " only drawn", " only read"};
    t->name = [NSString stringWithFormat:@"%s %s%s %ux%u levels %u slices %u%s%s%s", formatName, kShapeNames[t->shape], samples == 8 ? " 8x" : "", t->w, t->h, t->levels, t->slices,
                                         uses[t->use], inHeap ? " in a heap" : "", t->viewable ? " viewable" : ""];
    t->earlyViews = [NSMutableDictionary new];
    if (t->viewable && makesViewsEarly()) makeViews(t);
    t->depth = [NSMutableDictionary new];
    t->stencil = [NSMutableDictionary new];
    for (uint32_t level = 0; level < t->levels; level++)
        for (uint32_t slice = 0; slice < t->slices; slice++) {
            NSUInteger n = widthAt(t, level) * heightAt(t, level) * samples;
            t->depth[partKey(level, slice)] = [NSMutableData dataWithLength:n * sizeof(float)];
            t->stencil[partKey(level, slice)] = [NSMutableData dataWithLength:n];
        }
    return t;
}

// Shaders and states

static id<MTLLibrary> library(NSString *key, NSString *source) {
    if (made[key]) return made[key];
    NSError *error;
    return made[key] = orDie([device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error], error);
}
static id<MTLLibrary> readerLibrary(Shape shape, BOOL stencil) {
    static const char *const depthTypes[] = {"depth2d<float>", "depth2d_array<float>", "depthcube<float>", "depth2d_ms<float>"};
    static const char *const stencilTypes[] = {"texture2d<uint>", "texture2d_array<uint>", "texturecube<uint>", "texture2d_ms<uint>"};
    static const char *const reads[] = {"t.read(at, p.y)", "t.read(at, p.z, p.y)", "t.read(at, p.z, p.y)", "t.read(at, sample)"};
    return library([NSString stringWithFormat:@"read %d %d", shape, stencil], [NSString stringWithFormat:@  // p: width, level, slice, samples
        "#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "typedef %s T;\n"
        "static float value(T t, uint2 at, uint sample, constant uint4 &p) { return float(%s%s); }\n"
        "struct Arguments { T t [[id(0)]]; };\n"
        "kernel void direct(T t [[texture(0)]], device float *to [[buffer(0)]], constant uint4 &p [[buffer(1)]], uint3 i [[thread_position_in_grid]]) {\n"
        "    to[(i.y * p.x + i.x) * p.w + i.z] = value(t, i.xy, i.z, p);\n"
        "}\n"
        "kernel void argument(constant Arguments &a [[buffer(2)]], device float *to [[buffer(0)]], constant uint4 &p [[buffer(1)]],\n"
        "                     uint3 i [[thread_position_in_grid]]) {\n"
        "    to[(i.y * p.x + i.x) * p.w + i.z] = value(a.t, i.xy, i.z, p);\n"
        "}\n"
        "struct Point { float4 at [[position]]; float size [[point_size]]; float value [[flat]]; };\n"
        "vertex Point points(uint i [[vertex_id]], T t [[texture(0)]], constant uint4 &p [[buffer(1)]], constant float2 &size [[buffer(2)]]) {\n"
        "    uint2 at = uint2(i %% (p.x * p.w), i / (p.x * p.w));\n"
        "    float2 place = (float2(at) + 0.5) / size * float2(2, -2) + float2(-1, 1);\n"
        "    return {float4(place, 0, 1), 1, value(t, uint2(at.x / p.w, at.y), at.x %% p.w, p)};\n"
        "}\n"
        "fragment float shown(Point in [[stage_in]]) { return in.value; }\n"
        "vertex float4 whole(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment float pixel(float4 at [[position]], T t [[texture(0)]], constant uint4 &p [[buffer(1)]]) {\n"
        "    return value(t, uint2(uint(at.x) / p.w, uint(at.y)), uint(at.x) %% p.w, p);\n"
        "}\n", stencil ? stencilTypes[shape] : depthTypes[shape], reads[shape], stencil ? ".x" : ""]);
}
static id<MTLComputePipelineState> readingKernel(Shape shape, BOOL stencil, NSString *function) {
    NSString *key = [NSString stringWithFormat:@"%@ %d %d", function, shape, stencil];
    if (made[key]) return made[key];
    NSError *error;
    id<MTLFunction> f = [readerLibrary(shape, stencil) newFunctionWithName:function];
    return made[key] = orDie([device newComputePipelineStateWithFunction:f error:&error], error);
}
static id<MTLRenderPipelineState> readingPass(Shape shape, BOOL stencil, BOOL inVertices) {
    NSString *key = [NSString stringWithFormat:@"pass %d %d %d", inVertices, shape, stencil];
    if (made[key]) return made[key];
    NSError *error;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [readerLibrary(shape, stencil) newFunctionWithName:inVertices ? @"points" : @"whole"];
    d.fragmentFunction = [readerLibrary(shape, stencil) newFunctionWithName:inVertices ? @"shown" : @"pixel"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
    if (inVertices) d.inputPrimitiveTopology = MTLPrimitiveTopologyClassPoint;
    return made[key] = orDie([device newRenderPipelineStateWithDescriptor:d error:&error], error);
}
static id<MTLRenderPipelineState> drawing(Attached to) {
    NSString *key = [NSString stringWithFormat:@"draw %lu %u %d%d%d %d", (unsigned long)format, samples, to.depth, to.stencil, to.color, to.layers > 1];
    if (made[key]) return made[key];
    id<MTLLibrary> functions = library(@"draw", @
        "#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "struct Corner { float4 position [[position]]; uint layer [[render_target_array_index]]; };\n"
        "static float4 corner(uint i, float z) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, z, 1); }\n"
        "vertex float4 whole(uint i [[vertex_id]], constant float &z [[buffer(0)]]) { return corner(i, z); }\n"
        "vertex Corner layered(uint i [[vertex_id]], uint layer [[instance_id]], constant float &z [[buffer(0)]]) { return {corner(i, z), layer}; }\n"
        "struct Samples { uint mask [[sample_mask]]; };\n"
        "struct Colored { float4 color [[color(0)]]; uint mask [[sample_mask]]; };\n"
        "fragment Samples masked(constant uint &mask [[buffer(0)]]) { return {mask}; }\n"
        "fragment Colored coloredAndMasked(constant uint &mask [[buffer(0)]]) { return {float4(1), mask}; }\n"
        "fragment float4 colored() { return float4(1); }\n");
    NSError *error;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [functions newFunctionWithName:to.layers > 1 ? @"layered" : @"whole"];
    if (to.layers > 1) d.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
    if (samples > 1 || to.color) d.fragmentFunction = [functions newFunctionWithName:samples == 1 ? @"colored" : to.color ? @"coloredAndMasked" : @"masked"];
    d.rasterSampleCount = samples;
    if (to.color) d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if (to.depth) d.depthAttachmentPixelFormat = format;
    if (to.stencil) d.stencilAttachmentPixelFormat = format;
    return made[key] = orDie([device newRenderPipelineStateWithDescriptor:d error:&error], error);
}

// Steps, each also done to the model

static BOOL passes(MTLCompareFunction f, float a, float b) {
    return ((f & 1) && a < b) || ((f & 2) && a == b) || ((f & 4) && a > b);  // the functions' numbers are made of these bits
}
static uint8_t applied(MTLStencilOperation operation, uint8_t value, uint8_t reference) {
    switch (operation) {
        case MTLStencilOperationZero: return 0;
        case MTLStencilOperationReplace: return reference;
        case MTLStencilOperationIncrementClamp: return value == 255 ? value : value + 1;
        case MTLStencilOperationDecrementClamp: return value ? value - 1 : 0;
        case MTLStencilOperationInvert: return ~value;
        case MTLStencilOperationIncrementWrap: return value + 1;
        case MTLStencilOperationDecrementWrap: return value - 1;
        default: return value;
    }
}
static void drawOnce(id<MTLRenderCommandEncoder> encoder, Texture *t, Region part, Attached to, uint8_t cleared) {
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
    MTLStencilDescriptor *s = [MTLStencilDescriptor new];
    d.depthCompareFunction = to.depth && chance(60) ? pick(8) : MTLCompareFunctionAlways;
    d.depthWriteEnabled = to.depth && chance(75);
    BOOL tested = to.stencil && chance(80);
    if (tested) {
        s.stencilCompareFunction = chance(50) ? MTLCompareFunctionAlways : pick(8);
        s.depthStencilPassOperation = pick(8);
        s.depthFailureOperation = pick(8);
        s.stencilFailureOperation = pick(8);
        d.frontFaceStencil = d.backFaceStencil = s;
    }
    uint32_t left = pick(part.w), top = pick(part.h), right = left + 1 + pick(part.w - left), bottom = top + 1 + pick(part.h - top);
    uint8_t reference = chance(75) ? pick(256) : cleared;
    uint32_t mask = samples > 1 ? pick((1u << samples) - 1) + 1 : 1;
    float z = pick(5) * 0.25f;
    [encoder setRenderPipelineState:drawing(to)];
    [encoder setDepthStencilState:[device newDepthStencilStateWithDescriptor:d]];
    [encoder setStencilReferenceValue:reference];
    [encoder setScissorRect:(MTLScissorRect){left, top, right - left, bottom - top}];
    [encoder setVertexBytes:&z length:sizeof z atIndex:0];
    if (samples > 1) [encoder setFragmentBytes:&mask length:sizeof mask atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:to.layers];
    step(@"  draw %u,%u-%u,%u z %g, depth test %lu write %d, stencil %d test %lu pass %lu depth fail %lu fail %lu ref %u, samples %x", left, top, right, bottom, z,
         (unsigned long)d.depthCompareFunction, d.depthWriteEnabled, tested, (unsigned long)s.stencilCompareFunction, (unsigned long)s.depthStencilPassOperation,
         (unsigned long)s.depthFailureOperation, (unsigned long)s.stencilFailureOperation, reference, mask);
    for (const uint32_t end = part.slice + to.layers; part.slice < end; part.slice++) {
        float *depth = depthOf(t, part);
        uint8_t *stencil = stencilOf(t, part);
        for (uint32_t y = top; y < bottom; y++)
            for (uint32_t i = (y * part.w + left) * samples; i < (y * part.w + right) * samples; i++) {
                if (!(mask >> i % samples & 1)) continue;
                if (tested && !passes(s.stencilCompareFunction, reference, stencil[i])) {
                    stencil[i] = applied(s.stencilFailureOperation, stencil[i], reference);
                    continue;
                }
                BOOL visible = !to.depth || passes(d.depthCompareFunction, z, depth[i]);
                if (tested) stencil[i] = applied(visible ? s.depthStencilPassOperation : s.depthFailureOperation, stencil[i], reference);
                if (visible && d.depthWriteEnabled) depth[i] = z;
            }
    }
}
static Attached pickAttached(Texture *t) {
    Attached to = {.depth = hasDepth(), .stencil = hasStencil(), .color = chance(25), .layers = 1};
    if (to.depth && to.stencil && chance(30)) *(chance(50) ? &to.depth : &to.stencil) = NO;
    if (t->slices > 1 && !to.color && chance(30)) to.layers = t->slices;
    return to;
}
static id<MTLTexture> colorTarget(Region part) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:part.w height:part.h mipmapped:NO];
    if (samples > 1) d.textureType = MTLTextureType2DMultisample, d.sampleCount = samples;
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}
static id<MTLTexture> viewForPass(Texture *t, Region *part) {  // of one level and slice, or of all from there on; the part's place in it
    const BOOL alone = samples > 1 || chance(50);
    id<MTLTexture> view = viewOfPart(t, part->level, part->slice, alone);
    part->level = part->slice = 0;
    return view;
}
static void drawSome(MTLRenderPassDescriptor *pass, Texture *t, Region part, Attached to, uint32_t draws, uint8_t cleared) {
    const uint32_t parts = chance(15) ? 1 + pick(3) : 0;
    if (!parts) {
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        for (; draws; draws--) drawOnce(encoder, t, part, to, cleared);
        return [encoder endEncoding];
    }
    id<MTLParallelRenderCommandEncoder> parallel = [commands parallelRenderCommandEncoderWithDescriptor:pass];
    for (uint32_t i = 0; i < parts; i++) {
        step(@"  part %u", i);
        id<MTLRenderCommandEncoder> encoder = [parallel renderCommandEncoder];
        for (uint32_t n = pick(draws + 1); n; n--) drawOnce(encoder, t, part, to, cleared);
        [encoder endEncoding];
    }
    [parallel endEncoding];
}
static void pass(Texture *t, Region part, BOOL first) {
    const NSUInteger n = part.w * part.h * samples;
    const BOOL clearsDepth = first || chance(25), clearsStencil = first || chance(25);
    const float depth = pick(5) * 0.25f;
    const uint8_t stencil = pick(256);
    const Attached to = first ? (Attached){hasDepth(), hasStencil(), NO, 1} : pickAttached(t);
    if (to.layers > 1) part.slice = 0;
    Region place = part;
    const BOOL throughView = (!first || makesViewsEarly()) && t->viewable && chance(30);
    id<MTLTexture> target = throughView ? viewForPass(t, &place) : t->texture;
    if (to.layers > 1 && target.textureType == MTLTextureType2D) target = t->texture, place = part;
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    for (int i = 0; i < 2; i++) {
        if (i ? !to.stencil : !to.depth) continue;
        MTLRenderPassAttachmentDescriptor *attachment = i ? (id)d.stencilAttachment : (id)d.depthAttachment;
        attachment.texture = target;
        attachment.level = place.level;
        attachment.slice = place.slice;
        attachment.loadAction = (i ? clearsStencil : clearsDepth) ? MTLLoadActionClear : MTLLoadActionLoad;
        attachment.storeAction = MTLStoreActionStore;
    }
    d.depthAttachment.clearDepth = depth;
    d.stencilAttachment.clearStencil = stencil;
    if (to.color) d.colorAttachments[0].texture = colorTarget(part), d.colorAttachments[0].loadAction = MTLLoadActionClear;
    if (to.layers > 1) d.renderTargetArrayLength = to.layers;
    for (Region layer = part; layer.slice < part.slice + to.layers; layer.slice++) {
        if (to.depth && clearsDepth) for (NSUInteger i = 0; i < n; i++) depthOf(t, layer)[i] = depth;
        if (to.stencil && clearsStencil) memset(stencilOf(t, layer), stencil, n);
    }
    step(@"pass on %@ %@: depth %@, stencil %@%@%@%@", t->name, text(part), !to.depth ? @"not attached" : clearsDepth ? @(depth) : @"loaded",
         !to.stencil ? @"not attached" : clearsStencil ? @(stencil) : @"loaded", to.layers > 1 ? [NSString stringWithFormat:@", %u layers", to.layers] : @"",
         target == t->texture ? @"" : @", through a view", to.color ? @", with color" : @"");
    drawSome(d, t, part, to, pick(first ? 2 : 4), stencil);
}
static Region pickRegion(Region part, uint32_t w, uint32_t h) {  // not larger than w x h; half of them as large as possible
    BOOL whole = chance(50);
    Region r = part;
    r.w = MIN(w, whole ? part.w : 1 + pick(part.w));
    r.h = MIN(h, whole ? part.h : 1 + pick(part.h));
    r.x = pick(part.w - r.w + 1);
    r.y = pick(part.h - r.h + 1);
    return r;
}
static MTLBlitOption onlyPlane(BOOL stencil) {
    if (format != MTLPixelFormatDepth32Float_Stencil8) return MTLBlitOptionNone;
    return stencil ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil;
}
static void upload(Texture *t, Region part, BOOL stencil, BOOL whole) {
    const Region r = whole ? part : pickRegion(part, part.w, part.h);
    const uint32_t shift = pick(5);
    const NSUInteger bytes = bytesPerTexel(stencil), stride = aligned(r.w * bytes);
    id<MTLBuffer> rows = [device newBufferWithLength:stride * r.h options:MTLResourceStorageModeShared];
    for (uint32_t y = 0; y < r.h; y++)
        for (uint32_t x = 0; x < r.w; x++) {
            void *to = (char *)rows.contents + y * stride + x * bytes;
            uint32_t i = (r.y + y) * part.w + r.x + x;
            float z = (x / 3 + y / 5 + shift) % 5 * 0.25f;
            if (stencil) stencilOf(t, part)[i] = *(uint8_t *)to = x * 7 + y * 3 + shift;
            else depthOf(t, part)[i] = z;
            if (!stencil && bytes == 2) *(uint16_t *)to = z * 65535 + 0.5f;
            if (!stencil && bytes == 4) *(float *)to = z;
        }
    step(@"upload %s to %@ %@", stencil ? "stencil" : "depth", t->name, text(r));
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromBuffer:rows sourceOffset:0 sourceBytesPerRow:stride sourceBytesPerImage:stride * r.h sourceSize:MTLSizeMake(r.w, r.h, 1)
               toTexture:t->texture destinationSlice:r.slice destinationLevel:r.level destinationOrigin:MTLOriginMake(r.x, r.y, 0)
                 options:onlyPlane(stencil)];
    [blit endEncoding];
}
static void copy(Texture *from, Texture *to) {
    Region source = pickPart(from), target = pickPart(to);
    const uint32_t sourceWidth = source.w, targetWidth = target.w;
    if (samples > 1 && (from->w != to->w || from->h != to->h)) return;  // only copied whole
    source = pickRegion(source, target.w, target.h);
    if (samples > 1) source = wholePart(from, 0, 0);
    target.x = pick(target.w - source.w + 1);
    target.y = pick(target.h - source.h + 1);
    target.w = source.w;
    target.h = source.h;
    step(@"copy %@ %@ to %@ %@", from->name, text(source), to->name, text(target));
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:from->texture sourceSlice:source.slice sourceLevel:source.level sourceOrigin:MTLOriginMake(source.x, source.y, 0)
               sourceSize:MTLSizeMake(source.w, source.h, 1) toTexture:to->texture destinationSlice:target.slice destinationLevel:target.level
        destinationOrigin:MTLOriginMake(target.x, target.y, 0)];
    [blit endEncoding];
    for (uint32_t y = 0; y < source.h; y++) {
        uint32_t in = ((source.y + y) * sourceWidth + source.x) * samples, out = ((target.y + y) * targetWidth + target.x) * samples;
        memcpy(depthOf(to, target) + out, depthOf(from, source) + in, source.w * samples * sizeof(float));
        memcpy(stencilOf(to, target) + out, stencilOf(from, source) + in, source.w * samples);
    }
}
static void commit(BOOL wait) {
    [commands commit];
    if (wait) [commands waitUntilCompleted];
    failedOnGPU |= wait && commands.error;
    step(wait ? @"-- waited" : @"-- committed");
    commands = [queue commandBuffer];
}

// Reads

static void readWithKernel(id<MTLTexture> t, Shape shape, BOOL stencil, BOOL throughArguments, id<MTLBuffer> to, const uint32_t place[4], uint32_t rows) {
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:readingKernel(shape, stencil, throughArguments ? @"argument" : @"direct")];
    if (throughArguments) {
        id<MTLArgumentEncoder> arguments = [[readerLibrary(shape, stencil) newFunctionWithName:@"argument"] newArgumentEncoderWithBufferIndex:2];
        id<MTLBuffer> buffer = [device newBufferWithLength:arguments.encodedLength options:MTLResourceStorageModeShared];
        [arguments setArgumentBuffer:buffer offset:0];
        [arguments setTexture:t atIndex:0];
        [encoder useResource:t usage:MTLResourceUsageRead];
        [encoder setBuffer:buffer offset:0 atIndex:2];
    } else {
        [encoder setTexture:t atIndex:0];
    }
    [encoder setBuffer:to offset:0 atIndex:0];
    [encoder setBytes:place length:16 atIndex:1];
    [encoder dispatchThreads:MTLSizeMake(place[0], rows, samples) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [encoder endEncoding];
}
static void readWithPass(id<MTLTexture> t, Shape shape, BOOL stencil, BOOL inVertices, id<MTLBuffer> to, const uint32_t place[4], uint32_t rows) {
    const uint32_t w = place[0] * samples;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:w height:rows mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = orDie([device newTextureWithDescriptor:d], nil);
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(-7, 0, 0, 0);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:readingPass(shape, stencil, inVertices)];
    if (inVertices) {
        const float size[2] = {w, rows};
        [encoder setVertexTexture:t atIndex:0];
        [encoder setVertexBytes:place length:16 atIndex:1];
        [encoder setVertexBytes:size length:sizeof size atIndex:2];
        [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:w * rows];
    } else {
        [encoder setFragmentTexture:t atIndex:0];
        [encoder setFragmentBytes:place length:16 atIndex:1];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, rows, 1) toBuffer:to
           destinationOffset:0 destinationBytesPerRow:aligned(w * 4) destinationBytesPerImage:aligned(w * 4) * rows];
    [blit endEncoding];
}
static void readByCopy(Texture *t, Region part, BOOL stencil, Check *check) {
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:t->texture sourceSlice:part.slice sourceLevel:part.level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(part.w, part.h, 1)
                 toBuffer:check->found destinationOffset:0 destinationBytesPerRow:check->stride destinationBytesPerImage:check->stride * part.h
                  options:onlyPlane(stencil)];
    [blit endEncoding];
}
static Reader pickReader(Texture *t, Region part, BOOL stencil) {
    Reader reader = pick(kReaders);
    if (t->use == kOnlyDrawn) reader = kCopyOut;
    if (stencil && hasDepth() && !t->viewable) reader = kCopyOut;  // shaders only see that stencil through a view
    if (reader == kCopyOut && samples > 1) return t->use == kOnlyDrawn || (stencil && hasDepth() && !t->viewable) ? kReaders : kKernel;
    if (reader == kArgumentBuffer && !getenv("ARGUMENTS")) return kKernel;
    if (reader == kVertex && (part.level || part.w * part.h * samples > 60000)) return kFragment;
    return reader;
}
static void check(Texture *t, Region part) {
    const BOOL stencil = pickPlane();
    const Reader reader = pickReader(t, part, stencil);
    if (reader == kReaders) return;  // nothing can read it
    const BOOL stencilView = stencil && hasDepth() && reader != kCopyOut, throughView = reader != kCopyOut && t->viewable && (stencilView || chance(50));
    id<MTLTexture> read = throughView ? viewOfAll(t, stencilView ? MTLPixelFormatX32_Stencil8 : format) : t->texture;
    Check *c = [Check new];
    c->stencil = stencil;
    c->copied = reader == kCopyOut;
    c->samplesPerRow = part.w * samples;
    c->rows = part.h;
    NSUInteger bytesPerRow = c->samplesPerRow * (c->copied ? bytesPerTexel(stencil) : sizeof(float));
    c->stride = reader == kKernel || reader == kArgumentBuffer ? bytesPerRow : aligned(bytesPerRow);
    c->found = orDie([device newBufferWithLength:c->stride * c->rows options:MTLResourceStorageModeShared], nil);
    memset(c->found.contents, 0xee, c->found.length);
    NSMutableData *want = [NSMutableData dataWithLength:c->samplesPerRow * c->rows * sizeof(float)];
    for (uint32_t i = 0; i < c->samplesPerRow * c->rows; i++) ((float *)want.mutableBytes)[i] = stencil ? stencilOf(t, part)[i] : depthOf(t, part)[i];
    c->want = want;
    c->how = [NSString stringWithFormat:@"%@ | %s%s level %u slice %u, %s", t->name, kReaderNames[reader], throughView ? " through a view" : "", part.level,
                                        part.slice, stencil ? "stencil" : "depth"];
    step(@"check %lu: %@", (unsigned long)checks.count, c->how);
    [checks addObject:c];
    const uint32_t place[4] = {part.w, part.level, part.slice, samples};
    if (reader == kCopyOut) readByCopy(t, part, stencil, c);
    else if (reader == kFragment || reader == kVertex) readWithPass(read, t->shape, stencil, reader == kVertex, c->found, place, part.h);
    else readWithKernel(read, t->shape, stencil, reader == kArgumentBuffer, c->found, place, part.h);
}
static NSString *resultOf(Check *c) {
    uint32_t wrong = 0;
    NSString *first;
    for (uint32_t y = 0; y < c->rows; y++)
        for (uint32_t x = 0; x < c->samplesPerRow; x++) {
            const char *row = (const char *)c->found.contents + y * c->stride;
            float found = ((const float *)row)[c->copied && bytesPerTexel(c->stencil) < 4 ? 0 : x], want = ((const float *)c->want.bytes)[y * c->samplesPerRow + x];
            if (c->copied && c->stencil) found = ((const uint8_t *)row)[x];
            else if (c->copied && bytesPerTexel(NO) == 2) found = ((const uint16_t *)row)[x] / 65535.f;
            if (fabsf(found - want) < 1e-4) continue;
            if (!wrong++) first = [NSString stringWithFormat:@"first at %u,%u sample %u: %g, not %g", x / samples, y, x % samples, found, want];
        }
    return wrong ? [NSString stringWithFormat:@"%u of %u wrong, %@", wrong, c->samplesPerRow * c->rows, first] : @"right";
}

static void run(uint32_t seed) {
    static const MTLPixelFormat formats[] = {MTLPixelFormatDepth32Float, MTLPixelFormatDepth16Unorm, MTLPixelFormatStencil8, MTLPixelFormatDepth32Float_Stencil8};
    static const char *const names[] = {"Depth32Float", "Depth16Unorm", "Stencil8", "Depth32Float_Stencil8"};
    randomState = seed * 2654435761u;
    for (int i = 0; i < 4; i++) pick(2);
    const uint32_t f = pick(4);
    format = formats[f], formatName = names[f];
    samples = chance(80) ? 1 : chance(75) ? 4 : 8;
    failedOnGPU = NO;
    checks = [NSMutableArray new];
    steps = [NSMutableString new];
    forgetNeighbors();
    NSArray<Texture *> *textures = @[newTexture(), newTexture()];
    const char *only = getenv("ONLY");
    if (only && !strstr(textures[0]->name.UTF8String, only) && !strstr(textures[1]->name.UTF8String, only)) return;
    commands = [queue commandBuffer];
    fillNeighbors(commands);
    for (Texture *t in textures)
        for (uint32_t level = 0; level < t->levels; level++)
            for (uint32_t slice = 0; slice < t->slices; slice++) {
                Region part = wholePart(t, level, slice);
                BOOL drawn = samples > 1 || (t->use != kOnlyRead && chance(65));
                if (drawn) pass(t, part, YES);
                if (!drawn && hasDepth()) upload(t, part, NO, YES);
                if (!drawn && hasStencil()) upload(t, part, YES, YES);
            }
    if (chance(50)) commit(chance(50));
    for (uint32_t n = 3 + pick(8); n; n--) {
        Texture *t = textures[pick(2)];
        const Region part = pickPart(t);
        const uint32_t what = pick(100);
        if (what < 40 && t->use != kOnlyRead) pass(t, part, NO);
        else if (what < 55) copy(t, textures[t == textures[0]]);
        else if (what < 65 && samples == 1) upload(t, part, pickPlane(), NO);
        else check(t, part);
        if (chance(35)) commit(chance(50));
    }
    for (Texture *t in textures)
        for (uint32_t level = 0; level < t->levels; level++) check(t, wholePart(t, level, pick(t->slices)));
    commit(YES);
    if (getenv("SHOW")) printf("%s", steps.UTF8String);
    for (NSUInteger i = 0; i < checks.count; i++) printf("%u.%lu %s: %s\n", seed, (unsigned long)i, checks[i]->how.UTF8String, resultOf(checks[i]).UTF8String);
    NSString *changed = changedNeighbors(queue);
    if (changed) printf("%u.n %s, %s | around them: changed%s\n", seed, textures[0]->name.UTF8String, textures[1]->name.UTF8String, changed.UTF8String);
    if (failedOnGPU) printf("%u GPU error\n", seed);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) return fprintf(stderr, "usage: depthfuzz <first seed> <last seed> [GPU name]\n"), 2;
        device = reproDevice(argc - 2, argv + 2, "Intel");
        if (!device) return puts("no such GPU"), 77;
        queue = [device newCommandQueue];
        made = [NSMutableDictionary new];
        for (uint32_t seed = (uint32_t)atoi(argv[1]); seed <= (uint32_t)atoi(argv[2]); seed++) @autoreleasepool { run(seed); }
    }
    return 0;
}
