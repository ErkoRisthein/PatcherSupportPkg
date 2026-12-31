// drawfuzz <first seed> <last seed> [GPU name]: passes with random draws, checked against a model kept by the CPU: all vertex formats and step functions,
// instances, indices, indirect arguments, points, lists and strips, viewports, scissors, culling, depth tests, discarded pixels, blending with all
// factors, channel masks and counts of visible pixels. State that a draw doesn't set stays from the draw before. Prints a line for each check: seed.number,
// target | what: right, or what is wrong. Seeds always give the same draws, so depthfuzz-compare.py compares two builds. SHOW=1 prints the draws, DRY=1 too,
// without running them. Stops when the GPU fails. SECOND_SOURCE=1 also names second sources where blending is off (s131).
#import "../repro.h"

typedef enum { kNormalized, kSignedNormalized, kHalf, kFloat, kSmallFloat } Kind;
typedef struct { MTLPixelFormat format; const char *name; Kind kind; uint8_t bits[4]; BOOL bgra, srgb; } ColorFormat;  // bits: of r, g, b, a
#define COLOR(name, kind, ...) {MTLPixelFormat##name, #name, kind, __VA_ARGS__}
static const ColorFormat kColorFormats[] = {
    COLOR(R8Unorm, kNormalized, {8}), COLOR(RG8Unorm, kNormalized, {8, 8}), COLOR(RGBA8Unorm, kNormalized, {8, 8, 8, 8}), COLOR(BGRA8Unorm, kNormalized, {8, 8, 8, 8}, YES),
    COLOR(RGBA8Unorm_sRGB, kNormalized, {8, 8, 8, 8}, NO, YES), COLOR(BGRA8Unorm_sRGB, kNormalized, {8, 8, 8, 8}, YES, YES), COLOR(RGB10A2Unorm, kNormalized, {10, 10, 10, 2}),
    COLOR(R16Unorm, kNormalized, {16}), COLOR(RG16Unorm, kNormalized, {16, 16}), COLOR(RGBA16Unorm, kNormalized, {16, 16, 16, 16}), COLOR(RGBA8Snorm, kSignedNormalized, {8, 8, 8, 8}),
    COLOR(R16Float, kHalf, {16}), COLOR(RG16Float, kHalf, {16, 16}), COLOR(RGBA16Float, kHalf, {16, 16, 16, 16}), COLOR(R32Float, kFloat, {32}), COLOR(RG32Float, kFloat, {32, 32}),
    COLOR(RGBA32Float, kFloat, {32, 32, 32, 32}), COLOR(RG11B10Float, kSmallFloat, {11, 11, 10})};

typedef enum { kU8, kS8, kU8N, kS8N, kU16, kS16, kU16N, kS16N, kF16, kF32, kS32, kU32, kS1010102N, kU1010102N, kBGRA8N } Element;
static const char *const kElementNames[] = {"UChar", "Char", "UCharNormalized", "CharNormalized", "UShort", "Short", "UShortNormalized", "ShortNormalized", "Half", "Float", "Int", "UInt", "Int1010102Normalized", "UInt1010102Normalized", "UChar4Normalized_BGRA"};
typedef struct { MTLVertexFormat format; Element element; uint32_t count; } VertexFormat;
#define FOUR(name, e, suffix) {MTLVertexFormat##name##suffix, e, 1}, {MTLVertexFormat##name##2##suffix, e, 2}, {MTLVertexFormat##name##3##suffix, e, 3}, {MTLVertexFormat##name##4##suffix, e, 4}
static const VertexFormat kVertexFormats[] = {
    FOUR(UChar, kU8, ), FOUR(Char, kS8, ), FOUR(UChar, kU8N, Normalized), FOUR(Char, kS8N, Normalized), FOUR(UShort, kU16, ), FOUR(Short, kS16, ), FOUR(UShort, kU16N, Normalized),
    FOUR(Short, kS16N, Normalized), FOUR(Half, kF16, ), FOUR(Float, kF32, ), FOUR(Int, kS32, ), FOUR(UInt, kU32, ),
    {MTLVertexFormatInt1010102Normalized, kS1010102N, 4}, {MTLVertexFormatUInt1010102Normalized, kU1010102N, 4}, {MTLVertexFormatUChar4Normalized_BGRA, kBGRA8N, 4}};
#define COUNT(array) (sizeof array / sizeof *array)

enum { kVertices = 72, kInstances = 12, kMostSide = 48, kMostDraws = 4, kNumbers = 2, kIds = 3, kTargets = 4 };  // targets: color, two of attributes, ids
typedef struct { double lo[4], hi[4]; } Range;  // what a pixel may be: blending rounds
typedef struct { int x0, y0, x1, y1; } Box;
typedef struct { VertexFormat format; uint32_t width, offset, index; } Attribute;  // width: of the shader's type
typedef struct { uint32_t index, stride, offset, rate; MTLVertexStepFunction step; } Layout;
typedef struct { BOOL on; MTLBlendOperation op[2]; MTLBlendFactor from[2], to[2]; MTLColorWriteMask mask; } Blending;
typedef struct {
    MTLViewport viewport;
    MTLScissorRect scissor;
    MTLCullMode cull;
    MTLWinding front;
    MTLDepthClipMode clip;
    MTLCompareFunction compare;
    BOOL writesDepth;
    float constant[4];
    MTLVisibilityResultMode counts;
    NSUInteger countOffset;
} State;
typedef enum { kList, kStrip, kPoints } Primitive;

static uint32_t randomState, width, height;
static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static NSMutableDictionary *made;
static BOOL showsSteps, hasDepth, hasNumbers;
static const ColorFormat *format;
static Range colors[kMostSide * kMostSide];
static uint32_t numbers[kMostSide * kMostSide][3][4];
static uint8_t numberKinds[kMostSide * kMostSide][3];  // 0 bits, 1 float with rounding
static float depths[kMostSide * kMostSide];
static uint64_t counts[kMostDraws];
static State state;

static uint32_t below(uint32_t n) { randomState = randomState * 1664525u + 1013904223u; return (randomState >> 8) % n; }
static BOOL chance(uint32_t percent) { return below(100) < percent; }
static void step(NSString *text, ...) {
    if (!showsSteps) return;
    va_list arguments;
    va_start(arguments, text);
    printf("  %s\n", [[NSString alloc] initWithFormat:text arguments:arguments].UTF8String);
    va_end(arguments);
}

// Vertex formats
static uint32_t elementBytes(Element e) { return e <= kS8N ? 1 : e <= kF16 ? 2 : 4; }
static uint32_t bytesOf(VertexFormat f) { return f.element >= kS1010102N ? 4 : elementBytes(f.element) * f.count; }
static const char *typeOf(Element e) { return e == kU8 || e == kU16 || e == kU32 ? "uint" : e == kS8 || e == kS16 || e == kS32 ? "int" : "float"; }
static NSString *nameOf(VertexFormat f) {
    if (f.element >= kS1010102N) return @(kElementNames[f.element]);
    NSString *name = @(kElementNames[f.element]), *count = f.count > 1 ? @(f.count).stringValue : @"";
    const NSRange at = [name rangeOfString:@"Normalized"];
    return at.length ? [NSString stringWithFormat:@"%@%@Normalized", [name substringToIndex:at.location], count] : [name stringByAppendingString:count];
}
static float niceFloat(void) { return ((int)below(4097) - 2048) / 64.0f; }
static void someElement(VertexFormat f, uint8_t *at) {
    if (f.element == kF16) for (uint32_t i = 0; i < f.count; i++) ((__fp16 *)at)[i] = niceFloat();
    else if (f.element == kF32) for (uint32_t i = 0; i < f.count; i++) ((float *)at)[i] = niceFloat() / 3;
    else for (uint32_t i = 0; i < bytesOf(f); i++) at[i] = below(256);
}
static float normalized(int32_t value, int32_t most) { return MAX((float)value / most, -1); }
static uint32_t bitsOf(float value) { uint32_t bits; memcpy(&bits, &value, 4); return bits; }
static uint32_t fetched(VertexFormat f, const uint8_t *at, uint32_t i) {  // component i as the shader's 32 bits
    const BOOL isFloat = !strcmp(typeOf(f.element), "float");
    if (i >= f.count) return i < 3 ? 0 : isFloat ? bitsOf(1) : 1;
    uint32_t packed;
    memcpy(&packed, at, f.element >= kS1010102N ? 4 : 0);
    const uint32_t field = i < 3 ? packed >> (10 * i) & 1023 : packed >> 30;
    switch (f.element) {
        case kU8: return at[i];
        case kS8: return (int8_t)at[i];
        case kU8N: return bitsOf(normalized(at[i], 255));
        case kS8N: return bitsOf(normalized((int8_t)at[i], 127));
        case kU16: return ((const uint16_t *)at)[i];
        case kS16: return ((const int16_t *)at)[i];
        case kU16N: return bitsOf(normalized(((const uint16_t *)at)[i], 65535));
        case kS16N: return bitsOf(normalized(((const int16_t *)at)[i], 32767));
        case kF16: return bitsOf(((const __fp16 *)at)[i]);
        case kF32: case kS32: case kU32: return ((const uint32_t *)at)[i];
        case kS1010102N: return bitsOf(i < 3 ? normalized((int32_t)(field << 22) >> 22, 511) : normalized((int32_t)(field << 30) >> 30, 1));
        case kU1010102N: return bitsOf(normalized(field, i < 3 ? 1023 : 3));
        case kBGRA8N: return bitsOf(normalized(at[i < 3 ? 2 - i : 3], 255));
    }
}

// Colors: a range for each channel, wider with each rounding
static double encodedForSRGB(double v) { return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055; }
static double decodedFromSRGB(double v) { return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4); }
static BOOL isFixed(void) { return format->kind == kNormalized || format->kind == kSignedNormalized; }
static double clamped(double v) { return isFixed() ? fmin(1, fmax(format->kind == kNormalized ? 0 : -1, v)) : format->kind == kSmallFloat ? fmax(0, v) : v; }
static void widen(double *lo, double *hi, int channel, double steps) {  // by the format's precision
    const uint32_t bits = format->bits[channel];
    const BOOL encodes = format->srgb && channel < 3;
    *lo = clamped(*lo), *hi = clamped(*hi);
    if (encodes) *lo = encodedForSRGB(*lo), *hi = encodedForSRGB(*hi);
    const double relative = format->kind == kHalf ? 0x1p-10 : format->kind == kFloat ? 0x1p-21 : bits == 10 ? 0x1p-5 : 0x1p-6;
    const double byLo = isFixed() ? 1.0 / ((1u << (bits - (format->kind == kSignedNormalized))) - 1) : fabs(*lo) * relative + 0x1p-20, byHi = isFixed() ? byLo : fabs(*hi) * relative + 0x1p-20;
    *lo -= byLo * steps, *hi += byHi * steps;
    if (encodes) *lo = decodedFromSRGB(fmax(0, *lo)), *hi = decodedFromSRGB(fmin(1, *hi));
    *lo = clamped(*lo), *hi = clamped(*hi);
}
static double factorOf(MTLBlendFactor f, int channel, const double *source, const double *second, double own, double alpha) {  // own, alpha: the target's
    const double saturated = channel < 3 ? fmin(source[3], 1 - alpha) : 1;
    const double values[] = {0, 1, source[channel], 1 - source[channel], source[3], 1 - source[3], own, 1 - own, alpha, 1 - alpha, saturated,
                             state.constant[channel], 1 - state.constant[channel], state.constant[3], 1 - state.constant[3], second[channel], 1 - second[channel], second[3], 1 - second[3]};
    return values[f];
}
static void blendInto(Range *pixel, const Blending *b, const double *source, const double *second) {
    const Range before = *pixel;
    for (int c = 0; c < 4; c++) {
        if (!format->bits[c] || !(b->mask & MTLColorWriteMaskRed >> c)) continue;
        double lo = INFINITY, hi = -INFINITY;
        const int part = c == 3;
        for (int i = 0; i < 4; i++) {
            const double alpha = i & 1 ? before.hi[3] : before.lo[3], own = c == 3 ? alpha : i & 2 ? before.hi[c] : before.lo[c];
            const double from = source[c] * factorOf(b->from[part], c, source, second, own, alpha), to = own * factorOf(b->to[part], c, source, second, own, alpha);
            const double result = !b->on ? source[c] : b->op[part] == MTLBlendOperationAdd ? from + to : b->op[part] == MTLBlendOperationSubtract ? from - to
                                  : b->op[part] == MTLBlendOperationReverseSubtract ? to - from : b->op[part] == MTLBlendOperationMin ? fmin(source[c], own) : fmax(source[c], own);
            lo = fmin(lo, result), hi = fmax(hi, result);
        }
        widen(&lo, &hi, c, b->on ? 1.1 : 0.6);
        pixel->lo[c] = lo, pixel->hi[c] = hi;
    }
}
static double someChannel(void) {
    if (format->kind == kSmallFloat) return below(17) / 8.0;
    return chance(80) || format->kind == kSignedNormalized ? below(9) / 8.0 : (int)below(33) / 8.0 - 2;
}

// A draw: quads of triangles, or points. The first vertex of a triangle gives it its color and numbers, and the others' are different.
typedef struct {
    Primitive primitive;
    uint32_t quads, instances, baseInstance, start, pointSize;
    int32_t baseVertex;
    BOOL indexed, shortIndices, indirect, reversed, discards, second;
    float w;
    VertexFormat position;
    uint32_t positionOffset, positionIndex, colorIndex, colorOffset, placeIndex, zIndex, uniformIndex;
    Attribute numbers[kNumbers];
    Layout vertices, perInstance, extra;  // positions and colors; places and depths; the numbers
    Blending blending;
} Draw;
typedef struct { float size[2], shift, w, pointSize; } Uniforms;

static BOOL readsPlace(VertexFormat f) { return f.count >= 2 && f.element != kU8N && f.element != kS8N && f.element != kU16N && f.element != kS16N && f.element < kS1010102N; }
static uint32_t roundedUp(uint32_t n) { return (n + 3) & ~3u; }
static uint32_t distinct(uint32_t *used) {  // an index below 31 that isn't used
    for (;;) { const uint32_t i = below(31); if (!(*used >> i & 1)) return *used |= 1u << i, i; }
}
static Layout someLayout(uint32_t bytes, uint32_t index, MTLVertexStepFunction step) {
    return (Layout){.index = index, .stride = bytes + (chance(50) ? 0 : 4 * below(6)), .offset = 4 * below(20), .rate = step == MTLVertexStepFunctionConstant ? 0 : step == MTLVertexStepFunctionPerInstance ? 1 + below(3) : 1, .step = step};
}
static Blending someBlending(BOOL second) {
    Blending b = {.on = chance(70), .mask = chance(70) ? MTLColorWriteMaskAll : below(16)};
    for (int i = 0; i < 2; i++) {
        b.op[i] = chance(50) ? MTLBlendOperationAdd : below(5);
        b.from[i] = below(second ? 19 : 15);
        do b.to[i] = below(second ? 19 : 15); while (b.to[i] == MTLBlendFactorSourceAlphaSaturated);
        if (b.on || getenv("SECOND_SOURCE")) continue;  // these hang Intel GPUs without the fix of s131
        if (b.from[i] >= MTLBlendFactorSource1Color) b.from[i] = MTLBlendFactorOne;
        if (b.to[i] >= MTLBlendFactorSource1Color) b.to[i] = MTLBlendFactorZero;
    }
    return b;
}
static Draw someDraw(void) {
    Draw d = {.primitive = chance(50) ? kList : chance(70) ? kStrip : kPoints, .quads = 1 + below(4), .instances = 1 + below(4), .baseInstance = chance(50) ? 0 : below(4), .indexed = chance(55),
              .shortIndices = chance(50), .indirect = chance(30), .reversed = chance(40), .discards = chance(20), .w = 0.5f * (1 << below(4)), .pointSize = 1 + below(9)};
    if (chance(30)) d.instances = 1, d.baseInstance = 0;
    if (d.primitive == kStrip && !d.indexed) d.quads = 1;
    d.start = below(8);
    if (d.indexed && chance(50)) d.baseVertex = (int)below(20) - 6;
    d.second = !hasNumbers && chance(50);
    d.blending = someBlending(d.second);
    do d.position = kVertexFormats[below(COUNT(kVertexFormats))]; while (!readsPlace(d.position));
    uint32_t attributes = 0, buffers = 0, at = 4 * below(3);
    d.positionIndex = distinct(&attributes), d.colorIndex = distinct(&attributes), d.placeIndex = distinct(&attributes), d.zIndex = distinct(&attributes);
    d.uniformIndex = distinct(&buffers);
    d.positionOffset = at, at += roundedUp(bytesOf(d.position)) + 4 * below(2);
    d.colorOffset = at, at += 16;
    d.vertices = someLayout(at, distinct(&buffers), MTLVertexStepFunctionPerVertex);
    d.perInstance = someLayout(8, distinct(&buffers), MTLVertexStepFunctionPerInstance);
    at = 4 * below(3);
    for (int i = 0; i < kNumbers; i++) {
        const VertexFormat f = kVertexFormats[below(COUNT(kVertexFormats))];
        d.numbers[i] = (Attribute){f, 1 + below(4), at, distinct(&attributes)};
        at += roundedUp(bytesOf(f)) + 4 * below(2);
    }
    d.extra = someLayout(at, distinct(&buffers), chance(60) ? MTLVertexStepFunctionPerVertex : chance(70) ? MTLVertexStepFunctionPerInstance : MTLVertexStepFunctionConstant);
    return d;
}

// Elsewhere the two triangles of a quad have different first vertices.
static BOOL knowsVertex(const Draw *d) { return d->primitive == kPoints || (d->primitive == kList && d->indexed); }
static id orDie(id object, NSError *error) {
    if (!object) { printf("%s\n", error.description.UTF8String); exit(2); }
    return object;
}
static NSString *asBits(const Attribute *a, NSString *name) {
    return [NSString stringWithFormat:@"uint4(as_type<uint%@>(in.%@)%@)", a->width > 1 ? @(a->width) : @"", name, [@", 0, 0, 0" substringToIndex:3 * (4 - a->width)]];
}
static NSString *typeName(const char *base, uint32_t width) { return width > 1 ? [NSString stringWithFormat:@"%s%u", base, width] : @(base); }
static id<MTLLibrary> functions(const Draw *d) {
    NSMutableString *s = [@"#include <metal_stdlib>\nusing namespace metal;\nstruct Uniforms { packed_float2 size; float shift, w, pointSize; };\nstruct In {\n" mutableCopy];
    [s appendFormat:@"    %s2 position [[attribute(%u)]]; float4 color [[attribute(%u)]]; int2 place [[attribute(%u)]]; float z [[attribute(%u)]];\n", typeOf(d->position.element), d->positionIndex, d->colorIndex, d->placeIndex, d->zIndex];
    if (hasNumbers) for (int i = 0; i < kNumbers; i++) [s appendFormat:@"    %@ number%d [[attribute(%u)]];\n", typeName(typeOf(d->numbers[i].format.element), d->numbers[i].width), i, d->numbers[i].index];
    [s appendFormat:@"};\nstruct Corner { float4 position [[position]]; float4 color [[flat]];%s%s };\n", d->primitive == kPoints ? " float size [[point_size]];" : "",
                    hasNumbers ? " uint4 number0 [[flat]], number1 [[flat]], ids [[flat]];" : ""];
    [s appendFormat:@"vertex Corner corner(In in [[stage_in]], constant Uniforms &u [[buffer(%u)]]%s) {\n    Corner out;\n", d->uniformIndex,
                    hasNumbers ? ", uint v [[vertex_id]], uint i [[instance_id]], uint bv [[base_vertex]], uint bi [[base_instance]]" : ""];
    [s appendString:@"    const float2 at = (float2(in.position) + float2(in.place) + u.shift) / float2(u.size);\n    out.position = float4(at.x * 2 - 1, 1 - at.y * 2, in.z, 1) * u.w;\n    out.color = in.color;\n"];
    if (d->primitive == kPoints) [s appendString:@"    out.size = u.pointSize;\n"];
    if (hasNumbers) [s appendFormat:@"    out.number0 = %@;\n    out.number1 = %@;\n    out.ids = uint4(%s, i, bv * 256 + bi, 0);\n", asBits(&d->numbers[0], @"number0"), asBits(&d->numbers[1], @"number1"), knowsVertex(d) ? "v" : "0"];
    [s appendFormat:@"    return out;\n}\nstruct Colors { float4 color [[color(0)%s]];%s%s };\n", d->second ? ", index(0)" : "", d->second ? " float4 second [[color(0), index(1)]];" : "",
                    hasNumbers ? " uint4 number0 [[color(1)]]; uint4 number1 [[color(2)]]; uint4 ids [[color(3)]];" : ""];
    [s appendFormat:@"fragment Colors shade(Corner in [[stage_in]]%s) {\n", hasNumbers ? ", bool front [[front_facing]]" : ""];
    if (d->discards) [s appendString:@"    if ((uint(in.position.x) ^ uint(in.position.y)) & 1) discard_fragment();\n"];
    [s appendFormat:@"    return {in.color%s%s};\n}\n", d->second ? ", in.color.wzyx" : "", hasNumbers ? ", in.number0, in.number1, uint4(in.ids.xyz, front)" : ""];
    if (!made[s]) {
        NSError *error;
        made[s] = orDie([device newLibraryWithSource:s options:nil error:&error], error);
    }
    return made[s];
}
static id<MTLRenderPipelineState> pipelineFor(const Draw *d) {
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [functions(d) newFunctionWithName:@"corner"], p.fragmentFunction = [functions(d) newFunctionWithName:@"shade"];
    MTLVertexDescriptor *v = [MTLVertexDescriptor new];
    const struct { uint32_t index; MTLVertexFormat format; uint32_t offset; const Layout *layout; } attributes[] = {
        {d->positionIndex, d->position.format, d->positionOffset, &d->vertices}, {d->colorIndex, MTLVertexFormatFloat4, d->colorOffset, &d->vertices}, {d->placeIndex, MTLVertexFormatShort2, 0, &d->perInstance},
        {d->zIndex, MTLVertexFormatFloat, 4, &d->perInstance}, {d->numbers[0].index, d->numbers[0].format.format, d->numbers[0].offset, &d->extra}, {d->numbers[1].index, d->numbers[1].format.format, d->numbers[1].offset, &d->extra}};
    for (size_t i = 0; i < (hasNumbers ? 6 : 4); i++) {
        const Layout *l = attributes[i].layout;
        v.attributes[attributes[i].index].format = attributes[i].format, v.attributes[attributes[i].index].offset = attributes[i].offset, v.attributes[attributes[i].index].bufferIndex = l->index;
        v.layouts[l->index].stride = l->stride, v.layouts[l->index].stepFunction = l->step, v.layouts[l->index].stepRate = l->rate;
    }
    p.vertexDescriptor = v;
    if (hasDepth) p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    MTLRenderPipelineColorAttachmentDescriptor *c = p.colorAttachments[0];
    const Blending *b = &d->blending;
    c.pixelFormat = format->format, c.blendingEnabled = b->on, c.writeMask = b->mask;
    c.rgbBlendOperation = b->op[0], c.alphaBlendOperation = b->op[1], c.sourceRGBBlendFactor = b->from[0], c.sourceAlphaBlendFactor = b->from[1];
    c.destinationRGBBlendFactor = b->to[0], c.destinationAlphaBlendFactor = b->to[1];
    if (hasNumbers) for (int i = 1; i < kTargets; i++) p.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA32Uint;
    NSError *error;
    return orDie([device newRenderPipelineStateWithDescriptor:p error:&error], error);
}

// State, set for some draws and left alone for others
static Box someBox(void) {
    const int x = below(width), y = below(height);
    return (Box){x, y, x + 1 + below(width - x), y + 1 + below(height - y)};
}
static void changeState(id<MTLRenderCommandEncoder> encoder, BOOL drawsPoints, uint32_t draw, BOOL countsAny) {
    const MTLViewport whole = {0, 0, width, height, 0, 1};
    if (drawsPoints || chance(40)) {  // points whose middle is outside the viewport aren't tested
        state.viewport = drawsPoints ? whole : (MTLViewport){(int)below(width + 16) - 8, (int)below(height + 16) - 8, 1 + below(2 * width), 1 + below(2 * height), 0, 1};
        if (!drawsPoints && chance(25)) state.viewport.originX += 0.25, state.viewport.originY += 0.25, state.viewport.width += below(4) / 4.0, state.viewport.height += below(4) / 4.0;
        if (chance(50)) state.viewport.znear = below(5) / 4.0, state.viewport.zfar = below(5) / 4.0;
        [encoder setViewport:state.viewport];
        step(@"viewport %g,%g %gx%g depth %g-%g", state.viewport.originX, state.viewport.originY, state.viewport.width, state.viewport.height, state.viewport.znear, state.viewport.zfar);
    }
    if (chance(30)) {
        const Box b = someBox();
        state.scissor = (MTLScissorRect){b.x0, b.y0, chance(10) ? 0 : b.x1 - b.x0, chance(10) ? 0 : b.y1 - b.y0};  // may be empty
        [encoder setScissorRect:state.scissor];
        step(@"scissor %d,%d %lux%lu", b.x0, b.y0, state.scissor.width, state.scissor.height);
    }
    if (chance(30)) [encoder setCullMode:state.cull = below(3)], step(@"cull mode %d", (int)state.cull);
    if (chance(30)) [encoder setFrontFacingWinding:state.front = below(2)], step(@"front winding %d", (int)state.front);
    if (chance(30)) [encoder setDepthClipMode:state.clip = below(2)], step(@"depth clip mode %d", (int)state.clip);
    if (chance(40)) {
        for (int i = 0; i < 4; i++) state.constant[i] = below(9) / 8.0f;
        [encoder setBlendColorRed:state.constant[0] green:state.constant[1] blue:state.constant[2] alpha:state.constant[3]];
        step(@"blend color %g %g %g %g", state.constant[0], state.constant[1], state.constant[2], state.constant[3]);
    }
    if (hasDepth && chance(60)) {
        MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
        d.depthCompareFunction = state.compare = below(8), d.depthWriteEnabled = state.writesDepth = chance(60);
        [encoder setDepthStencilState:[device newDepthStencilStateWithDescriptor:d]];
        step(@"depth test %d, write %d", (int)state.compare, state.writesDepth);
    }
    if (countsAny) {  // each draw has its own place, or doesn't count
        state.counts = below(3), state.countOffset = draw * 8;
        [encoder setVisibilityResultMode:state.counts offset:state.countOffset];
        step(@"visibility mode %d", (int)state.counts);
    }
}
static BOOL passes(MTLCompareFunction f, float value, float stored) {
    const BOOL results[] = {NO, value < stored, value == stored, value <= stored, value > stored, value != stored, value >= stored, YES};
    return results[f];
}

typedef struct { uint8_t vertices[kVertices * 80], instances[kInstances * 48], extra[kVertices * 80]; } Data;
static uint8_t *elementAt(uint8_t *data, const Layout *l, uint32_t i) { return data + l->offset + l->stride * i; }
static void writePlace(const Draw *d, uint8_t *vertex, int x, int y) {
    uint8_t *at = vertex + d->positionOffset;
    const int values[] = {x, y};
    someElement(d->position, at);  // the components that aren't read
    for (int i = 0; i < 2; i++) switch (d->position.element) {
        case kU8: case kS8: at[i] = values[i]; break;
        case kU16: case kS16: ((int16_t *)at)[i] = values[i]; break;
        case kF16: ((__fp16 *)at)[i] = values[i]; break;
        case kF32: ((float *)at)[i] = values[i]; break;
        default: ((int32_t *)at)[i] = values[i];
    }
}
static void someNumbers(const Draw *d, uint8_t *element) { for (int i = 0; i < kNumbers; i++) someElement(d->numbers[i].format, element + d->numbers[i].offset); }
static int firstPixel(double edge) { return MAX(0, ceil(edge - 0.5)); }  // whose middle lies right of the edge
static void drawInModel(const Draw *d, Data *data, Box quad, uint32_t vertex, uint32_t instance, uint32_t draw, BOOL clockwise) {
    const uint32_t place = d->baseInstance + instance / d->perInstance.rate;
    const uint8_t *own = elementAt(data->instances, &d->perInstance, place);
    const int dx = ((const int16_t *)own)[0], dy = ((const int16_t *)own)[1];
    const float z = ((const float *)own)[1];
    const MTLViewport *v = &state.viewport;
    const BOOL isFront = d->primitive == kPoints || clockwise == (state.front == MTLWindingClockwise);
    if (d->primitive != kPoints && state.cull == (isFront ? MTLCullModeFront : MTLCullModeBack)) return;
    if (state.clip == MTLDepthClipModeClip && (z < 0 || z > 1)) return;
    const float near = MIN(v->znear, v->zfar), far = MAX(v->znear, v->zfar), depth = MAX(near, MIN(far, v->znear + z * (v->zfar - v->znear)));
    const MTLScissorRect *s = &state.scissor;
    const BOOL isPoint = d->primitive == kPoints;  // these reach over the edges of the viewport
    const int left = MAX(firstPixel(MAX(v->originX + quad.x0 + dx, isPoint ? 0 : v->originX)), (int)s->x), top = MAX(firstPixel(MAX(v->originY + quad.y0 + dy, isPoint ? 0 : v->originY)), (int)s->y);
    const int right = MIN(firstPixel(MIN(v->originX + quad.x1 + dx, isPoint ? kMostSide : v->originX + v->width)), (int)(s->x + s->width));
    const int bottom = MIN(firstPixel(MIN(v->originY + quad.y1 + dy, isPoint ? kMostSide : v->originY + v->height)), (int)(s->y + s->height));
    float color[4];
    memcpy(color, elementAt(data->vertices, &d->vertices, vertex) + d->colorOffset, 16);
    double source[4], second[4];
    for (int i = 0; i < 4; i++) source[i] = clamped(color[i]);
    for (int i = 0; i < 4; i++) second[i] = source[3 - i];
    const uint32_t extra = d->extra.step == MTLVertexStepFunctionPerVertex ? vertex : d->extra.step == MTLVertexStepFunctionPerInstance ? d->baseInstance + instance / d->extra.rate : 0;
    const uint32_t ids[] = {knowsVertex(d) ? vertex : 0, d->baseInstance + instance, (d->indexed ? (uint32_t)d->baseVertex : d->start) * 256 + d->baseInstance, isFront};
    for (int y = top; y < bottom; y++) for (int x = left; x < right; x++) {
        const uint32_t i = y * width + x;
        if (d->discards && ((x ^ y) & 1)) continue;
        if (hasDepth && !passes(state.compare, depth, depths[i])) continue;
        if (hasDepth && state.writesDepth) depths[i] = depth;
        if (state.counts) counts[draw]++;
        blendInto(&colors[i], &d->blending, source, second);
        if (!hasNumbers) continue;
        for (int n = 0; n < kNumbers; n++) {
            const Attribute *a = &d->numbers[n];
            for (uint32_t c = 0; c < 4; c++) numbers[i][n][c] = c < a->width ? fetched(a->format, elementAt(data->extra, &d->extra, extra) + a->offset, c) : 0;
            numberKinds[i][n] = strcmp(typeOf(a->format.element), "float") == 0;
        }
        memcpy(numbers[i][2], ids, 16), numberKinds[i][2] = 0;
    }
}

static uint32_t firstVertices(const Draw *d) { return d->primitive == kStrip ? 2 : 1; }  // the ones that count
static id<MTLBuffer> bufferWith(const void *bytes, NSUInteger length) { return [device newBufferWithBytes:bytes length:length options:MTLResourceStorageModeShared]; }
static void encodeDraw(id<MTLRenderCommandEncoder> encoder, uint32_t number, BOOL countsAny) {
    const Draw d = someDraw();
    changeState(encoder, d.primitive == kPoints, number, countsAny);
    static Data data;
    for (size_t i = 0; i < sizeof data; i++) ((uint8_t *)&data)[i] = below(256);
    for (uint32_t i = 0; i < kInstances; i++) {
        uint8_t *own = elementAt(data.instances, &d.perInstance, i);
        ((int16_t *)own)[0] = below(width / 2), ((int16_t *)own)[1] = below(height / 2);
        ((float *)own)[1] = chance(15) ? (chance(50) ? -0.25f : 1.25f) : below(5) / 4.0f;
        if (d.extra.step != MTLVertexStepFunctionPerVertex) someNumbers(&d, elementAt(data.extra, &d.extra, i));
    }
    const uint32_t corners = d.primitive == kPoints ? 1 : 4;
    uint32_t indices[64], order[kVertices], count = 0;
    for (uint32_t i = 0; i < kVertices; i++) order[i] = i;
    for (uint32_t i = 0; i < 40; i++) { const uint32_t j = i + below(40 - i), t = order[i]; order[i] = order[j], order[j] = t; }
    Box quads[4];
    uint32_t first[4];
    for (uint32_t q = 0; q < d.quads; q++) {
        const int side = MIN(width, height) / 2, x0 = below(width / 2), y0 = below(height / 2);
        Box b = {x0, y0, x0 + 1 + below(side), y0 + 1 + below(side)};
        const int half = d.pointSize / 2;
        if (d.primitive == kPoints) quads[q] = (Box){x0 - half, y0 - half, x0 - half + d.pointSize, y0 - half + d.pointSize};
        else quads[q] = b;
        const int right = d.reversed ? b.x0 : b.x1, low = d.reversed ? b.y1 : b.y0, left = d.reversed ? b.x1 : b.x0, high = d.reversed ? b.y0 : b.y1;  // the second corner and its opposite
        const int list[4][2] = {{b.x0, b.y0}, {right, low}, {b.x1, b.y1}, {left, high}}, strip[4][2] = {{b.x0, b.y0}, {right, low}, {left, high}, {b.x1, b.y1}};
        static const uint32_t kListOrder[] = {0, 1, 2, 0, 2, 3}, kStripOrder[] = {0, 1, 2, 3};
        const uint32_t *sequence = d.primitive == kList ? kListOrder : kStripOrder, length = d.primitive == kList ? 6 : corners;
        float color[4];
        for (int i = 0; i < 4; i++) color[i] = someChannel();
        uint8_t shared[40];
        if (d.primitive == kStrip && q && d.indexed) indices[count++] = d.shortIndices ? 0xffff : UINT32_MAX;
        for (uint32_t k = 0; k < length; k++) {
            const uint32_t corner = sequence[k], vertex = d.indexed ? order[q * 4 + corner] + MAX(d.baseVertex, 0) : d.start + count;
            if (d.indexed) indices[count] = vertex - d.baseVertex;
            count++;
            uint8_t *element = elementAt(data.vertices, &d.vertices, vertex);
            const int *at = d.primitive == kStrip ? strip[corner] : list[corner];
            writePlace(&d, element, at[0], at[1]);
            const BOOL counted = corner < firstVertices(&d);
            for (int i = 0; i < 4; i++) ((float *)(element + d.colorOffset))[i] = counted ? color[i] : someChannel();
            if (d.extra.step == MTLVertexStepFunctionPerVertex) {
                uint8_t *extra = elementAt(data.extra, &d.extra, vertex);
                if (corner == 0 && k == 0) someNumbers(&d, shared);
                if (counted) for (int i = 0; i < kNumbers; i++) memcpy(extra + d.numbers[i].offset, shared + d.numbers[i].offset, bytesOf(d.numbers[i].format));
                else someNumbers(&d, extra);
            }
            if (k == 0) first[q] = vertex;
        }
    }
    [encoder setRenderPipelineState:pipelineFor(&d)];
    [encoder setVertexBuffer:bufferWith(data.vertices, sizeof data.vertices) offset:d.vertices.offset atIndex:d.vertices.index];
    [encoder setVertexBuffer:bufferWith(data.instances, sizeof data.instances) offset:d.perInstance.offset atIndex:d.perInstance.index];
    [encoder setVertexBuffer:bufferWith(data.extra, sizeof data.extra) offset:d.extra.offset atIndex:d.extra.index];
    const Uniforms u = {{state.viewport.width, state.viewport.height}, d.primitive == kPoints && (d.pointSize & 1) ? 0.5f : 0, d.w, d.pointSize};
    [encoder setVertexBytes:&u length:sizeof u atIndex:d.uniformIndex];
    const MTLPrimitiveType type = d.primitive == kPoints ? MTLPrimitiveTypePoint : d.primitive == kStrip ? MTLPrimitiveTypeTriangleStrip : MTLPrimitiveTypeTriangle;
    const MTLIndexType indexType = d.shortIndices ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32;
    const uint32_t firstIndex = below(9), indexBytes = d.shortIndices ? 2 : 4, argumentOffset = 4 * below(10);
    NSMutableData *indexData = [NSMutableData dataWithLength:(firstIndex + count) * indexBytes], *arguments = [NSMutableData dataWithLength:argumentOffset + 20];
    for (uint32_t i = 0; i < count; i++)
        if (d.shortIndices) ((uint16_t *)indexData.mutableBytes)[firstIndex + i] = indices[i];
        else ((uint32_t *)indexData.mutableBytes)[firstIndex + i] = indices[i];
    id<MTLBuffer> indexBuffer = d.indexed ? bufferWith(indexData.bytes, indexData.length) : nil;
    const MTLDrawPrimitivesIndirectArguments plain = {count, d.instances, d.start, d.baseInstance};
    const MTLDrawIndexedPrimitivesIndirectArguments withIndices = {count, d.instances, firstIndex, d.baseVertex, d.baseInstance};
    memcpy((char *)arguments.mutableBytes + argumentOffset, d.indexed ? (const void *)&withIndices : &plain, d.indexed ? sizeof withIndices : sizeof plain);
    id<MTLBuffer> argumentBuffer = d.indirect ? bufferWith(arguments.bytes, arguments.length) : nil;
    const BOOL isSimple = d.instances == 1 && !d.baseInstance && !d.baseVertex && chance(70);
    if (d.indirect && d.indexed) [encoder drawIndexedPrimitives:type indexType:indexType indexBuffer:indexBuffer indexBufferOffset:0 indirectBuffer:argumentBuffer indirectBufferOffset:argumentOffset];
    else if (d.indirect) [encoder drawPrimitives:type indirectBuffer:argumentBuffer indirectBufferOffset:argumentOffset];
    else if (d.indexed && isSimple) [encoder drawIndexedPrimitives:type indexCount:count indexType:indexType indexBuffer:indexBuffer indexBufferOffset:firstIndex * indexBytes];
    else if (d.indexed) [encoder drawIndexedPrimitives:type indexCount:count indexType:indexType indexBuffer:indexBuffer indexBufferOffset:firstIndex * indexBytes instanceCount:d.instances baseVertex:d.baseVertex baseInstance:d.baseInstance];
    else if (isSimple) [encoder drawPrimitives:type vertexStart:d.start vertexCount:count];
    else [encoder drawPrimitives:type vertexStart:d.start vertexCount:count instanceCount:d.instances baseInstance:d.baseInstance];
    static const char *const kPrimitives[] = {"lists", "strips", "points"};
    step(@"draw %u %s%s%@%s%s, %u instances from %u, start %u, base vertex %d, position %@, w %g%@", d.quads, kPrimitives[d.primitive], d.reversed ? " reversed" : "", d.indexed ? (d.shortIndices ? @" 16-bit indices" : @" 32-bit indices") : @"",
         d.indirect ? " indirect" : "", d.discards ? " discarding" : "", d.instances, d.baseInstance, d.start, d.baseVertex, nameOf(d.position), d.w, d.primitive == kPoints ? [NSString stringWithFormat:@", size %u", d.pointSize] : @"");
    step(@"  strides %u %u %u, instance rate %u, numbers: step %d rate %u, %@ as %u, %@ as %u", d.vertices.stride, d.perInstance.stride, d.extra.stride, d.perInstance.rate, (int)d.extra.step, d.extra.rate, nameOf(d.numbers[0].format), d.numbers[0].width,
         nameOf(d.numbers[1].format), d.numbers[1].width);
    if (d.blending.on) step(@"  blend rgb %d(%d, %d) alpha %d(%d, %d)%s", (int)d.blending.op[0], (int)d.blending.from[0], (int)d.blending.to[0], (int)d.blending.op[1], (int)d.blending.from[1], (int)d.blending.to[1], d.second ? ", second source" : "");
    if (d.second && !d.blending.on) step(@"  second source, not blended: rgb (%d, %d) alpha (%d, %d)", (int)d.blending.from[0], (int)d.blending.to[0], (int)d.blending.from[1], (int)d.blending.to[1]);
    if (d.blending.mask != MTLColorWriteMaskAll) step(@"  channels %d", (int)d.blending.mask);
    for (uint32_t i = 0; i < d.instances; i++) for (uint32_t q = 0; q < d.quads; q++) {
        const float *c = (const float *)(elementAt(data.vertices, &d.vertices, first[q]) + d.colorOffset);
        const int16_t *own = (const int16_t *)elementAt(data.instances, &d.perInstance, d.baseInstance + i / d.perInstance.rate);
        step(@"  instance %u quad %u: %d,%d-%d,%d moved %d,%d z %g color %g %g %g %g vertex %u", i, q, quads[q].x0, quads[q].y0, quads[q].x1, quads[q].y1, own[0], own[1], ((const float *)own)[1], c[0], c[1], c[2], c[3], first[q]);
        drawInModel(&d, &data, quads[q], first[q], i, number, !d.reversed);
    }
}

static double storedAt(const uint8_t *texel, int c) {  // in linear space
    if (format->kind == kFloat) return ((const float *)texel)[c];
    if (format->kind == kHalf) return ((const __fp16 *)texel)[c];
    const uint32_t packed = *(const uint32_t *)texel;
    if (format->kind == kSmallFloat) {
        const uint32_t field = c < 2 ? packed >> (11 * c) & 2047 : packed >> 22, low = c < 2 ? 6 : 5, exponent = field >> low, fraction = field & ((1 << low) - 1);
        return exponent ? ldexp(1 + fraction / (double)(1 << low), (int)exponent - 15) : ldexp(fraction / (double)(1 << low), -14);
    }
    if (format->bits[0] == 10) return c < 3 ? (packed >> (10 * c) & 1023) / 1023.0 : (packed >> 30) / 3.0;
    if (format->bits[0] == 16) return ((const uint16_t *)texel)[c] / 65535.0;
    const int at = format->bgra && c < 3 ? 2 - c : c;
    if (format->kind == kSignedNormalized) return fmax(-1, (int8_t)texel[at] / 127.0);
    return format->srgb && c < 3 ? decodedFromSRGB(texel[at] / 255.0) : texel[at] / 255.0;
}
static NSString *wrongColors(const uint8_t *found, NSUInteger bytes) {
    uint32_t wrong = 0;
    NSString *first = nil;
    for (uint32_t i = 0; i < width * height; i++) for (int c = 0; c < 4; c++) {
        if (!format->bits[c]) continue;
        const double got = storedAt(found + i * bytes, c), slack = 1e-9 + fabs(got) * 1e-9;
        if (got >= colors[i].lo[c] - slack && got <= colors[i].hi[c] + slack) continue;
        if (!wrong++) first = [NSString stringWithFormat:@"%c at %u,%u is %g, not %g to %g", "rgba"[c], i % width, i / width, got, colors[i].lo[c], colors[i].hi[c]];
        break;
    }
    return wrong ? [NSString stringWithFormat:@"%u of %u wrong, first %@", wrong, width * height, first] : nil;
}
static BOOL sameNumber(uint32_t got, uint32_t want, BOOL isFloat) {
    float a, b;
    memcpy(&a, &got, 4), memcpy(&b, &want, 4);
    return got == want || (isFloat && fabsf(a - b) <= 2e-7f * MAX(1, fabsf(b)));
}
static NSString *wrongNumbers(const uint32_t (*found)[4], int n) {
    uint32_t wrong = 0;
    NSString *first = nil;
    for (uint32_t i = 0; i < width * height; i++) for (int c = 0; c < 4; c++) {
        if (sameNumber(found[i][c], numbers[i][n][c], numberKinds[i][n])) continue;
        if (!wrong++) {
            float got, want;
            memcpy(&got, &found[i][c], 4), memcpy(&want, &numbers[i][n][c], 4);
            first = numberKinds[i][n] ? [NSString stringWithFormat:@"%c at %u,%u is %g, not %g", "xyzw"[c], i % width, i / width, got, want]
                                      : [NSString stringWithFormat:@"%c at %u,%u is %u, not %u", "xyzw"[c], i % width, i / width, found[i][c], numbers[i][n][c]];
        }
        break;
    }
    return wrong ? [NSString stringWithFormat:@"%u of %u wrong, first %@", wrong, width * height, first] : nil;
}
static id<MTLTexture> target(MTLPixelFormat f) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:width height:height mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}
static id<MTLBuffer> copied(id<MTLBlitCommandEncoder> blit, id<MTLTexture> texture, NSUInteger bytes) {
    id<MTLBuffer> buffer = [device newBufferWithLength:width * height * bytes options:MTLResourceStorageModeShared];
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(width, height, 1) toBuffer:buffer destinationOffset:0
        destinationBytesPerRow:width * bytes destinationBytesPerImage:width * height * bytes];
    return buffer;
}
static void run(uint32_t seed) {
    randomState = seed * 2654435761u;
    randomState ^= randomState >> 15, randomState *= 0x85ebca6bu, randomState ^= randomState >> 13;  // neighbors differ at once
    format = &kColorFormats[below(COUNT(kColorFormats))];
    width = 16 + below(kMostSide - 15), height = 16 + below(kMostSide - 15), hasDepth = chance(50), hasNumbers = chance(70);
    const BOOL countsAny = chance(40);
    const NSUInteger bytes = (format->bits[0] + format->bits[1] + format->bits[2] + format->bits[3]) / 8;
    double clear[4];
    for (int c = 0; c < 4; c++) clear[c] = clamped(someChannel());
    Range cleared;
    for (int c = 0; c < 4; c++) {
        cleared.lo[c] = cleared.hi[c] = format->bits[c] ? clear[c] : c == 3;
        if (format->bits[c]) widen(&cleared.lo[c], &cleared.hi[c], c, 0.6);
    }
    const float clearDepth = below(5) / 4.0f;
    for (uint32_t i = 0; i < width * height; i++) colors[i] = cleared, depths[i] = clearDepth;
    memset(numbers, 0, sizeof numbers), memset(numberKinds, 0, sizeof numberKinds), memset(counts, 0, sizeof counts);
    state = (State){.viewport = {0, 0, width, height, 0, 1}, .scissor = {0, 0, width, height}, .compare = MTLCompareFunctionAlways};
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    id<MTLTexture> targets[kTargets], depth = hasDepth ? target(MTLPixelFormatDepth32Float) : nil;
    for (int i = 0; i < (hasNumbers ? kTargets : 1); i++) {
        targets[i] = target(i ? MTLPixelFormatRGBA32Uint : format->format);
        pass.colorAttachments[i].texture = targets[i], pass.colorAttachments[i].loadAction = MTLLoadActionClear, pass.colorAttachments[i].storeAction = MTLStoreActionStore;
        pass.colorAttachments[i].clearColor = MTLClearColorMake(0, 0, 0, 0);
    }
    pass.colorAttachments[0].clearColor = MTLClearColorMake(clear[0], clear[1], clear[2], clear[3]);
    if (hasDepth) pass.depthAttachment.texture = depth, pass.depthAttachment.loadAction = MTLLoadActionClear, pass.depthAttachment.storeAction = MTLStoreActionStore, pass.depthAttachment.clearDepth = clearDepth;
    id<MTLBuffer> found = [device newBufferWithLength:kMostDraws * 8 options:MTLResourceStorageModeShared];
    if (countsAny) pass.visibilityResultBuffer = found;
    step(@"pass on %s %ux%u: clear %g %g %g %g%@", format->name, width, height, clear[0], clear[1], clear[2], clear[3], hasDepth ? [NSString stringWithFormat:@", depth %g", clearDepth] : @"");
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    const uint32_t draws = 1 + below(kMostDraws);
    MTLVisibilityResultMode modes[kMostDraws] = {0};
    for (uint32_t i = 0; i < draws; i++) encodeDraw(encoder, i, countsAny), modes[i] = state.counts;
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    id<MTLBuffer> copies[kTargets], depthCopy = hasDepth ? copied(blit, depth, 4) : nil;
    for (int i = 0; i < (hasNumbers ? kTargets : 1); i++) copies[i] = copied(blit, targets[i], i ? 16 : bytes);
    [blit endEncoding];
    if (getenv("DRY")) return;
    const BOOL ran = reproRun(commands);
    if (!ran) printf("%u: the GPU failed: %s\n", seed, commands.error.description.UTF8String), exit(1);
    static const char *const kWhats[] = {"color", "first attribute", "second attribute", "ids"};
    int check = 0;
    NSString *title = [NSString stringWithFormat:@"%s", format->name];
    for (int i = 0; i < (hasNumbers ? kTargets : 1); i++) {
        NSString *wrong = i ? wrongNumbers(copies[i].contents, i - 1) : wrongColors(copies[0].contents, bytes);
        printf("%u.%d %s | %s: %s\n", seed, check++, title.UTF8String, kWhats[i], wrong ? wrong.UTF8String : "right");
    }
    if (hasDepth) {
        uint32_t wrong = 0, first = 0;
        for (uint32_t i = 0; i < width * height; i++) if (fabsf(((const float *)depthCopy.contents)[i] - depths[i]) > 1e-6f && !wrong++) first = i;
        if (wrong) printf("%u.%d %s | depth: %u of %u wrong, first at %u,%u is %g, not %g\n", seed, check, title.UTF8String, wrong, width * height, first % width, first / width, ((const float *)depthCopy.contents)[first], depths[first]);
        else printf("%u.%d %s | depth: right\n", seed, check, title.UTF8String);
        check++;
    }
    for (uint32_t i = 0; countsAny && i < draws; i++) {
        if (!modes[i]) continue;
        const uint64_t got = ((const uint64_t *)found.contents)[i];
        const BOOL isRight = modes[i] == MTLVisibilityResultModeCounting ? got == counts[i] : !got == !counts[i];
        if (isRight) printf("%u.%d %s | %s of draw %u: right\n", seed, check++, title.UTF8String, modes[i] == MTLVisibilityResultModeCounting ? "visible pixels" : "visibility", i);
        else printf("%u.%d %s | %s of draw %u: wrong, %llu, not %llu\n", seed, check++, title.UTF8String, modes[i] == MTLVisibilityResultModeCounting ? "visible pixels" : "visibility", i, got, counts[i]);
    }
}

int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 3) return printf("usage: drawfuzz <first seed> <last seed> [GPU name]\n"), 64;
    device = reproDevice(argc - 2, argv + 2, "Intel");
    if (!device) return printf("no such GPU\n"), 77;
    setvbuf(stdout, NULL, _IOLBF, 0);
    queue = [device newCommandQueue], made = [NSMutableDictionary dictionary], showsSteps = getenv("SHOW") || getenv("DRY");
    for (uint32_t seed = strtoul(argv[1], NULL, 10); seed <= strtoul(argv[2], NULL, 10); seed++) @autoreleasepool { run(seed); }
    return 0;
}}
