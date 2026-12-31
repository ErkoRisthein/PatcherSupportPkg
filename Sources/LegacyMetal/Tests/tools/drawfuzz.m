// drawfuzz <first seed> <last seed> [GPU name]: passes with random draws, checked against a model kept by the CPU: all vertex formats and step functions,
// instances, indices, indirect arguments, points, lists and strips, viewports, scissors, culling, depth and stencil tests, before and after the shader,
// discarded pixels, sample masks, depths from the shader, one to four color targets with formats and blending of their own, all factors, channel masks,
// 1 to 8 samples, shaded one by one or together, their resolved averages, alpha as coverage and counts of visible samples, into levels, slices, faces and
// planes, whose neighbors must stay as they were, in one or more passes and command buffers, or in parallel. State that a draw doesn't set stays from the
// draw before. Prints a line for each check: seed.number, target | what: right, or what is wrong. Seeds always give the same draws, so
// depthfuzz-compare.py compares two builds. SHOW=1 prints the draws, DRY=1 too, without running them. SAMPLES=n: only passes with n samples. Stops when
// the GPU fails. SECOND_SOURCE=1 also names second sources where blending is off (s131).
#include <float.h>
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

enum { kVertices = 72, kInstances = 12, kMostSide = 48, kMostDraws = 4, kNumbers = 2, kTargets = 4, kMostSamples = 8, kMostPoints = kMostSide * kMostSide * kMostSamples };
// Targets: up to four of colors, or one, two of attributes and one of ids
typedef struct { double lo[4], hi[4]; } Range;  // what a pixel may be: blending rounds
typedef struct { int x0, y0, x1, y1; } Box;
typedef struct { VertexFormat format; uint32_t width, offset, index; } Attribute;  // width: of the shader's type
typedef struct { uint32_t index, stride, offset, rate; MTLVertexStepFunction step; } Layout;
typedef struct { BOOL on; MTLBlendOperation op[2]; MTLBlendFactor from[2], to[2]; MTLColorWriteMask mask; } Blending;
typedef struct { MTLCompareFunction compare; MTLStencilOperation failed, depthFailed, passed; uint8_t readMask, writeMask, reference; } Side;
typedef struct {
    MTLViewport viewport;
    MTLScissorRect scissor;
    MTLCullMode cull;
    MTLWinding front;
    MTLDepthClipMode clip;
    MTLCompareFunction compare;
    BOOL writesDepth;
    Side sides[2];  // front, back
    float constant[4];
    MTLVisibilityResultMode counts;
    NSUInteger countOffset;
} State;
typedef enum { kList, kStrip, kPoints } Primitive;

static uint32_t randomState, width, height, samples, colorCount, seedNow, checksNow;
static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static NSMutableDictionary *made;
static MTLSamplePosition positions[kMostSamples];
static BOOL showsSteps, hasDepth, hasStencil, hasNumbers;
static MTLPixelFormat depthFormat;
static const ColorFormat *format, *formats[kTargets];  // of the target at hand, of all
// What the samples hold, one pixel's after the other
static Range colors[kTargets][kMostPoints];
static uint32_t numbers[kMostPoints][3][4];
static uint8_t numberKinds[kMostPoints][3];  // 0 bits, 1 float with rounding
static float depths[kMostPoints];
static uint8_t stencils[kMostPoints];
static uint64_t counts[kMostDraws], keptCounts[kMostDraws];  // of samples that pass the tests, and without those discarded after early tests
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
static BOOL isNvidia(void) { return [device.name containsString:@"NVIDIA"]; }
static void widen(double *lo, double *hi, int channel, double steps) {  // by the format's precision
    const uint32_t bits = format->bits[channel];
    const BOOL encodes = format->srgb && channel < 3;
    if (encodes && isNvidia()) *lo -= 0x1p-14, *hi += 0x1p-14;  // it blends linear values this exactly, which shows near 0
    *lo = clamped(*lo), *hi = clamped(*hi);
    if (encodes) *lo = encodedForSRGB(*lo), *hi = encodedForSRGB(*hi);
    const double relative = format->kind == kHalf ? 0x1p-10 : format->kind == kFloat ? 0x1p-21 : bits == 10 ? 0x1p-5 : 0x1p-6;
    const double byLo = isFixed() ? 1.0 / ((1u << (bits - (format->kind == kSignedNormalized))) - 1) : fabs(*lo) * relative + 0x1p-20, byHi = isFixed() ? byLo : fabs(*hi) * relative + 0x1p-20;
    *lo -= byLo * steps, *hi += byHi * steps;
    if (encodes) *lo = decodedFromSRGB(fmax(0, *lo)), *hi = decodedFromSRGB(fmin(1, *hi));
    *lo = clamped(*lo), *hi = clamped(*hi);
    const double largest = format->kind == kHalf ? 65504 : format->kind == kSmallFloat ? (channel < 2 ? 65024 : 64512) : format->kind == kFloat ? FLT_MAX : INFINITY;  // beyond it lies infinity
    if (*hi > largest) *lo = fmin(*lo, largest), *hi = INFINITY;
    if (*lo < -largest) *lo = -INFINITY, *hi = fmax(*hi, -largest);
}
static double factorOf(MTLBlendFactor f, int channel, const double *source, const double *second, double own, double alpha) {  // own, alpha: the target's
    const double saturated = channel < 3 ? fmin(source[3], 1 - alpha) : 1;
    const double values[] = {0, 1, source[channel], 1 - source[channel], source[3], 1 - source[3], own, 1 - own, alpha, 1 - alpha, saturated,
                             state.constant[channel], 1 - state.constant[channel], state.constant[3], 1 - state.constant[3], second[channel], 1 - second[channel], second[3], 1 - second[3]};
    return values[f];
}
static void blendAsGiven(Range *pixel, const Blending *b, const double *source, const double *second) {
    const Range before = *pixel;
    for (int c = 0; c < 4; c++) {
        if (!format->bits[c] || !(b->mask & MTLColorWriteMaskRed >> c)) continue;
        double lo = INFINITY, hi = -INFINITY;
        const int part = c == 3;
        BOOL isUnknown = isnan(before.lo[c]);
        const int parts = before.hi[c] - before.lo[c] > 1 / 64.0 && isfinite(before.hi[c] - before.lo[c]) ? 16 : 1;  // own * (1 - own) is largest in between
        for (int i = 0; i < 2 * (parts + 1); i++) {
            const double own = before.lo[c] + (i / 2 == parts ? before.hi[c] - before.lo[c] : (before.hi[c] - before.lo[c]) * (i / 2) / parts), alpha = c == 3 ? own : i & 1 ? before.hi[3] : before.lo[3];
            const double from = source[c] * factorOf(b->from[part], c, source, second, own, alpha), to = own * factorOf(b->to[part], c, source, second, own, alpha);
            const double result = !b->on ? source[c] : b->op[part] == MTLBlendOperationAdd ? from + to : b->op[part] == MTLBlendOperationSubtract ? from - to
                                  : b->op[part] == MTLBlendOperationReverseSubtract ? to - from : b->op[part] == MTLBlendOperationMin ? fmin(source[c], own) : fmax(source[c], own);
            isUnknown |= isnan(result);  // after an overflow
            lo = fmin(lo, result), hi = fmax(hi, result);
        }
        widen(&lo, &hi, c, b->on ? 1.1 : 0.6);
        pixel->lo[c] = isUnknown ? NAN : lo, pixel->hi[c] = isUnknown ? NAN : hi;
    }
}
// Small floats have no sign. Intel's GPUs drop a negative source before blending, NVIDIA's blend with it and drop the sign of the result: both count.
static void blendInto(Range *pixel, const Blending *b, const double *source, const double *second) {
    Range early = *pixel;
    blendAsGiven(pixel, b, source, second);
    if (format->kind != kSmallFloat) return;
    double positive[4], secondPositive[4];
    for (int c = 0; c < 4; c++) positive[c] = clamped(source[c]), secondPositive[c] = clamped(second[c]);
    blendAsGiven(&early, b, positive, secondPositive);
    for (int c = 0; c < 4; c++) {
        const BOOL isUnknown = isnan(pixel->lo[c]) || isnan(early.lo[c]);
        pixel->lo[c] = isUnknown ? NAN : fmin(pixel->lo[c], early.lo[c]), pixel->hi[c] = isUnknown ? NAN : fmax(pixel->hi[c], early.hi[c]);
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
    BOOL indexed, shortIndices, indirect, reversed, discards, second, testsEarly, ownsDepth, perSample, alphaToCoverage, alphaToOne;
    uint32_t sampleMask;
    float w, depth;  // depth: from the shader
    VertexFormat position;
    uint32_t positionOffset, positionIndex, colorIndex, colorOffset, placeIndex, zIndex, uniformIndex;
    Attribute numbers[kNumbers];
    Layout vertices, perInstance, extra;  // positions and colors; places and depths; the numbers
    Blending blending[kTargets];
} Draw;
typedef struct { float size[2], shift, w, pointSize; } Uniforms;
typedef struct { uint32_t sampleMask; float depth; } Shading;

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
    d.second = !hasNumbers && colorCount == 1 && chance(50);
    for (uint32_t i = 0; i < colorCount; i++) d.blending[i] = someBlending(d.second);
    d.testsEarly = chance(15), d.ownsDepth = hasDepth && !d.testsEarly && chance(20), d.depth = below(9) / 8.0f;
    d.sampleMask = !d.testsEarly && chance(20) ? below(256) : UINT32_MAX;
    if (samples > 1) d.perSample = chance(30), d.alphaToCoverage = !d.testsEarly && chance(20), d.alphaToOne = !d.second && !hasNumbers && chance(15);  // integers have no largest alpha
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
    [s appendString:@"    return out;\n}\nstruct Shading { uint sampleMask; float depth; };\nstruct Colors {\n"];
    for (uint32_t i = 0; i < colorCount; i++) [s appendFormat:@"    float4 color%u [[color(%u)%s]];\n", i, i, d->second ? ", index(0)" : ""];
    if (d->second) [s appendString:@"    float4 second [[color(0), index(1)]];\n"];
    if (hasNumbers) [s appendString:@"    uint4 number0 [[color(1)]]; uint4 number1 [[color(2)]]; uint4 ids [[color(3)]];\n"];
    if (d->ownsDepth) [s appendString:@"    float depth [[depth(any)]];\n"];
    if (d->sampleMask != UINT32_MAX) [s appendString:@"    uint sampleMask [[sample_mask]];\n"];
    [s appendFormat:@"};\n%sfragment Colors shade(Corner in [[stage_in]], constant Shading &shading [[buffer(%u)]]%s%s) {\n    Colors out;\n", d->testsEarly ? "[[early_fragment_tests]] " : "", d->uniformIndex,
                    hasNumbers ? ", bool front [[front_facing]]" : "", d->perSample ? ", uint sample [[sample_id]]" : ""];
    if (d->discards) [s appendFormat:@"    if ((uint(in.position.x) ^ uint(in.position.y)%s) & 1) discard_fragment();\n", d->perSample ? " ^ sample" : ""];
    if (d->perSample) [s appendString:@"    if (sample & 1) in.color = in.color.wzyx;\n"];
    static const char *const kTurned[] = {"xyzw", "yzwx", "zwxy", "wxyz"};
    for (uint32_t i = 0; i < colorCount; i++) [s appendFormat:@"    out.color%u = in.color.%s;\n", i, kTurned[i]];
    if (d->second) [s appendString:@"    out.second = in.color.wzyx;\n"];
    if (hasNumbers) [s appendString:@"    out.number0 = in.number0, out.number1 = in.number1, out.ids = uint4(in.ids.xyz, front);\n"];
    if (d->ownsDepth) [s appendString:@"    out.depth = shading.depth;\n"];
    if (d->sampleMask != UINT32_MAX) [s appendString:@"    out.sampleMask = shading.sampleMask;\n"];
    [s appendString:@"    return out;\n}\n"];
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
    if (hasDepth) p.depthAttachmentPixelFormat = depthFormat;
    if (hasStencil) p.stencilAttachmentPixelFormat = hasDepth ? depthFormat : MTLPixelFormatStencil8;
    p.rasterSampleCount = samples, p.alphaToCoverageEnabled = d->alphaToCoverage, p.alphaToOneEnabled = d->alphaToOne;
    for (uint32_t i = 0; i < colorCount; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *c = p.colorAttachments[i];
        const Blending *b = &d->blending[i];
        c.pixelFormat = formats[i]->format, c.blendingEnabled = b->on, c.writeMask = b->mask;
        c.rgbBlendOperation = b->op[0], c.alphaBlendOperation = b->op[1], c.sourceRGBBlendFactor = b->from[0], c.sourceAlphaBlendFactor = b->from[1];
        c.destinationRGBBlendFactor = b->to[0], c.destinationAlphaBlendFactor = b->to[1];
    }
    if (hasNumbers) for (int i = 1; i < kTargets; i++) p.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA32Uint;
    NSError *error;
    return orDie([device newRenderPipelineStateWithDescriptor:p error:&error], error);
}

// State, set for some draws and left alone for others
static Box someBox(void) {
    const int x = below(width), y = below(height);
    return (Box){x, y, x + 1 + below(width - x), y + 1 + below(height - y)};
}
static uint8_t someStencil(void) { return chance(60) ? below(4) : chance(30) ? 255 : below(256); }
static Side someSide(void) {
    return (Side){below(8), below(8), below(8), below(8), chance(50) ? 0xff : below(256), chance(50) ? 0xff : below(256)};
}
static MTLStencilDescriptor *descriptorOf(Side side) {
    MTLStencilDescriptor *d = [MTLStencilDescriptor new];
    d.stencilCompareFunction = side.compare, d.stencilFailureOperation = side.failed, d.depthFailureOperation = side.depthFailed, d.depthStencilPassOperation = side.passed;
    d.readMask = side.readMask, d.writeMask = side.writeMask;
    return d;
}
static void changeState(id<MTLRenderCommandEncoder> encoder, const Draw *drawn, uint32_t draw, BOOL countsAny) {
    const MTLViewport whole = {0, 0, width, height, 0, 1};
    const BOOL drawsPoints = drawn->primitive == kPoints;
    if (drawsPoints || drawn->ownsDepth || chance(40)) {  // points whose middle is outside the viewport aren't tested
        state.viewport = drawsPoints ? whole : (MTLViewport){(int)below(width + 16) - 8, (int)below(height + 16) - 8, 1 + below(2 * width), 1 + below(2 * height), 0, 1};
        if (!drawsPoints && samples == 1 && chance(25)) state.viewport.originX += 0.25, state.viewport.originY += 0.25, state.viewport.width += below(4) / 4.0, state.viewport.height += below(4) / 4.0;
        if (!drawn->ownsDepth && chance(50)) state.viewport.znear = below(5) / 4.0, state.viewport.zfar = below(5) / 4.0;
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
    if ((hasDepth || hasStencil) && chance(60)) {
        MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
        d.depthCompareFunction = state.compare = below(8), d.depthWriteEnabled = state.writesDepth = chance(60);
        const uint8_t references[] = {state.sides[0].reference, state.sides[1].reference};
        for (int i = 0; i < 2; i++) state.sides[i] = (Side){.compare = MTLCompareFunctionAlways};
        if (hasStencil && chance(85)) state.sides[0] = someSide(), d.frontFaceStencil = descriptorOf(state.sides[0]);
        if (hasStencil && chance(85)) state.sides[1] = chance(50) ? state.sides[0] : someSide(), d.backFaceStencil = descriptorOf(state.sides[1]);
        for (int i = 0; i < 2; i++) state.sides[i].reference = references[i];
        [encoder setDepthStencilState:[device newDepthStencilStateWithDescriptor:d]];
        step(@"depth test %d, write %d", (int)state.compare, state.writesDepth);
        for (int i = 0; hasStencil && i < 2; i++) {
            const Side *side = &state.sides[i];
            step(@"  %s stencil: test %d, operations %d %d %d, masks %02x %02x", i ? "back" : "front", (int)side->compare, (int)side->failed, (int)side->depthFailed, (int)side->passed, side->readMask, side->writeMask);
        }
    }
    if (hasStencil && chance(50)) {
        const BOOL isShared = chance(50);
        state.sides[0].reference = someStencil(), state.sides[1].reference = isShared ? state.sides[0].reference : someStencil();
        if (isShared) [encoder setStencilReferenceValue:state.sides[0].reference];
        else [encoder setStencilFrontReferenceValue:state.sides[0].reference backReferenceValue:state.sides[1].reference];
        step(@"stencil references %02x %02x", state.sides[0].reference, state.sides[1].reference);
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
static void changeStencil(uint8_t *stencil, const Side *side, MTLStencilOperation operation) {
    const uint8_t old = *stencil, results[] = {old, 0, side->reference, old == 255 ? 255 : old + 1, old ? old - 1 : 0, ~old, old + 1, old - 1};
    *stencil = (old & ~side->writeMask) | (results[operation] & side->writeMask);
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
static BOOL passesTests(uint32_t i, float depth, const Side *side) {  // and changes depth and stencil
    const BOOL stencilPasses = !hasStencil || passes(side->compare, side->reference & side->readMask, stencils[i] & side->readMask);
    const BOOL depthPasses = !hasDepth || passes(state.compare, depth, depths[i]);
    if (hasStencil) changeStencil(&stencils[i], side, !stencilPasses ? side->failed : !depthPasses ? side->depthFailed : side->passed);
    if (stencilPasses && depthPasses && hasDepth && state.writesDepth) depths[i] = depth;
    return stencilPasses && depthPasses;
}
static float storedDepth(float depth) { return depthFormat == MTLPixelFormatDepth16Unorm ? roundf(depth * 65535) / 65535 : depth; }
static void drawInModel(const Draw *d, Data *data, Box quad, uint32_t vertex, uint32_t instance, uint32_t draw, BOOL clockwise) {
    const uint32_t place = d->baseInstance + instance / d->perInstance.rate;
    const uint8_t *own = elementAt(data->instances, &d->perInstance, place);
    const int dx = ((const int16_t *)own)[0], dy = ((const int16_t *)own)[1];
    const float z = ((const float *)own)[1];
    const MTLViewport *v = &state.viewport;
    const BOOL isFront = d->primitive == kPoints || clockwise == (state.front == MTLWindingClockwise);
    if (d->primitive != kPoints && state.cull == (isFront ? MTLCullModeFront : MTLCullModeBack)) return;
    if (state.clip == MTLDepthClipModeClip && (z < 0 || z > 1)) return;
    const float near = MIN(v->znear, v->zfar), far = MAX(v->znear, v->zfar), depth = storedDepth(d->ownsDepth ? d->depth : MAX(near, MIN(far, v->znear + z * (v->zfar - v->znear))));
    const MTLScissorRect *s = &state.scissor;
    const BOOL isPoint = d->primitive == kPoints;  // these reach over the edges of the viewport
    const double left = MAX(v->originX + quad.x0 + dx, isPoint ? 0 : v->originX), top = MAX(v->originY + quad.y0 + dy, isPoint ? 0 : v->originY);
    const double right = MIN(v->originX + quad.x1 + dx, isPoint ? kMostSide : v->originX + v->width), bottom = MIN(v->originY + quad.y1 + dy, isPoint ? kMostSide : v->originY + v->height);
    float color[4];
    memcpy(color, elementAt(data->vertices, &d->vertices, vertex) + d->colorOffset, 16);
    const uint32_t extra = d->extra.step == MTLVertexStepFunctionPerVertex ? vertex : d->extra.step == MTLVertexStepFunctionPerInstance ? d->baseInstance + instance / d->extra.rate : 0;
    const uint32_t ids[] = {knowsVertex(d) ? vertex : 0, d->baseInstance + instance, (d->indexed ? (uint32_t)d->baseVertex : d->start) * 256 + d->baseInstance, isFront};
    for (uint32_t y = s->y; y < s->y + s->height; y++) for (uint32_t x = s->x; x < s->x + s->width; x++) for (uint32_t sample = 0; sample < samples; sample++) {
        const double sampleX = x + positions[sample].x, sampleY = y + positions[sample].y;
        if (sampleX < left || sampleX >= right || sampleY < top || sampleY >= bottom) continue;
        const uint32_t i = (y * width + x) * samples + sample;
        const BOOL isTurned = d->perSample && (sample & 1), isDiscarded = d->discards && ((x ^ y ^ (d->perSample ? sample : 0)) & 1);
        if (!(d->sampleMask >> sample & 1) || (d->alphaToCoverage && !color[isTurned ? 0 : 3])) continue;
        if (isDiscarded && !d->testsEarly) continue;
        if (!passesTests(i, depth, &state.sides[!isFront])) continue;
        if (state.counts) counts[draw]++;
        if (isDiscarded) continue;
        if (state.counts) keptCounts[draw]++;
        for (uint32_t t = 0; t < colorCount; t++) {
            format = formats[t];
            double source[4], second[4];
            for (uint32_t c = 0; c < 4; c++) {
                const double given = color[isTurned ? 3 - (c + t) % 4 : (c + t) % 4];
                source[c] = format->kind == kSmallFloat ? given : clamped(given);
            }
            for (int c = 0; c < 4; c++) second[c] = source[3 - c];
            if (d->alphaToOne) source[3] = 1;
            blendInto(&colors[t][i], &d->blending[t], source, second);
        }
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
    changeState(encoder, &d, number, countsAny);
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
        for (int i = 0; i < 4; i++) color[i] = d.alphaToCoverage ? below(2) : someChannel();  // how many samples others cover is up to the GPU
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
    const Shading shading = {d.sampleMask, d.depth};
    [encoder setFragmentBytes:&shading length:sizeof shading atIndex:d.uniformIndex];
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
    if (d.testsEarly || d.ownsDepth || d.sampleMask != UINT32_MAX || d.perSample || d.alphaToCoverage || d.alphaToOne)
        step(@"  shader:%s%@%@%s%s%s", d.testsEarly ? " early tests" : "", d.ownsDepth ? [NSString stringWithFormat:@" depth %g", d.depth] : @"", d.sampleMask != UINT32_MAX ? [NSString stringWithFormat:@" sample mask %02x", d.sampleMask] : @"",
             d.perSample ? " for each sample" : "", d.alphaToCoverage ? " alpha to coverage" : "", d.alphaToOne ? " alpha to one" : "");
    for (uint32_t i = 0; i < colorCount; i++) {
        const Blending *b = &d.blending[i];
        if (b->on || d.second) step(@"  color %u %s: rgb %d(%d, %d) alpha %d(%d, %d)%s", i, b->on ? "blended" : "not blended", (int)b->op[0], (int)b->from[0], (int)b->to[0], (int)b->op[1], (int)b->from[1], (int)b->to[1], d.second ? ", second source" : "");
        if (b->mask != MTLColorWriteMaskAll) step(@"  color %u: channels %d", i, (int)b->mask);
    }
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
        if (exponent == 31) return fraction ? NAN : INFINITY;
        return exponent ? ldexp(1 + fraction / (double)(1 << low), (int)exponent - 15) : ldexp(fraction / (double)(1 << low), -14);
    }
    if (format->bits[0] == 10) return c < 3 ? (packed >> (10 * c) & 1023) / 1023.0 : (packed >> 30) / 3.0;
    if (format->bits[0] == 16) return ((const uint16_t *)texel)[c] / 65535.0;
    const int at = format->bgra && c < 3 ? 2 - c : c;
    if (format->kind == kSignedNormalized) return fmax(-1, (int8_t)texel[at] / 127.0);
    return format->srgb && c < 3 ? decodedFromSRGB(texel[at] / 255.0) : texel[at] / 255.0;
}
static NSString *placeOf(uint32_t i) { return [NSString stringWithFormat:samples > 1 ? @"%u,%u sample %u" : @"%u,%u", i / samples % width, i / samples / width, i % samples]; }
static NSString *wrongColors(const uint8_t *found, NSUInteger bytes, const Range *want) {  // bytes: 0 where a shader has read them
    uint32_t wrong = 0;
    NSString *first = nil;
    for (uint32_t i = 0; i < width * height * samples; i++) for (int c = 0; c < 4; c++) {
        if (!format->bits[c] || isnan(want[i].lo[c])) continue;
        double got = bytes ? storedAt(found + i * bytes, c) : ((const float *)found)[i * 4 + c], least = got, most = got;
        if (isinf(got)) least = most = got;
        else if (bytes) least -= 1e-9 + fabs(got) * 1e-9, most += 1e-9 + fabs(got) * 1e-9;
        else widen(&least, &most, c, 0.5);
        if (most >= want[i].lo[c] && least <= want[i].hi[c]) continue;
        if (!wrong++) first = [NSString stringWithFormat:@"%c at %@ is %g, not %g to %g", "rgba"[c], placeOf(i), got, want[i].lo[c], want[i].hi[c]];
        break;
    }
    return wrong ? [NSString stringWithFormat:@"%u of %u wrong, first %@", wrong, width * height * samples, first] : nil;
}
// Kepler's average of 8 samples, as measured: samples 2 and 6 count a little less, and samples 3 and 7 of the neighbors in the row a little instead. At the
// left and right edges the pixel's own samples 0 and 5 take their places. An infinite sample reaches a neighbor's average, too: samples 0 to 3 that of the
// pixel on the left, samples 4 to 7 that of the one on the right.
static void includeKeplerAverage(double *lo, double *hi, const Range *want, uint32_t pixel, int c) {
    enum { kSamples = 8 };
    const uint32_t x = pixel % width;
    const Range *own = &want[pixel * kSamples], *right = x + 1 < width ? own + kSamples + 3 : own + 5, *left = x ? own - kSamples + 7 : own;
    const double least = *lo + (right->lo[c] + left->lo[c] - own[2].hi[c] - own[6].hi[c]) / 512, most = *hi + (right->hi[c] + left->hi[c] - own[2].lo[c] - own[6].lo[c]) / 512;
    *lo = fmin(*lo, least), *hi = fmax(*hi, most);
    for (int k = 0; k < kSamples; k++) {
        if (k < 4 ? x + 1 == width : !x) continue;
        const Range *beside = k < 4 ? own + kSamples + k : own - kSamples + k;
        if (!isfinite(beside->hi[c])) *hi = INFINITY;  // or unknown
    }
}
static NSString *wrongAverages(const uint8_t *found, NSUInteger bytes, const Range *want) {  // of resolved colors: of the stored or of the linear values
    uint32_t wrong = 0;
    NSString *first = nil;
    for (uint32_t i = 0; i < width * height; i++) for (int c = 0; c < 4; c++) {
        if (!format->bits[c]) continue;
        const BOOL encodes = format->srgb && c < 3;
        double lo = 0, hi = 0, encodedLo = 0, encodedHi = 0;
        for (uint32_t k = 0; k < samples; k++) {
            const Range *one = &want[i * samples + k];
            lo += one->lo[c] / samples, hi += one->hi[c] / samples;
            if (encodes) encodedLo += encodedForSRGB(one->lo[c]) / samples, encodedHi += encodedForSRGB(one->hi[c]) / samples;
        }
        if (encodes) lo = fmin(lo, decodedFromSRGB(encodedLo)), hi = fmax(hi, decodedFromSRGB(encodedHi));
        if (isnan(lo)) continue;
        if (samples == 8 && isNvidia()) includeKeplerAverage(&lo, &hi, want, i, c);
        widen(&lo, &hi, c, samples == 8 ? 1.6 : 1.1);  // NVIDIA's GPUs round more than once among eight
        const double got = storedAt(found + i * bytes, c);
        if (got >= lo && got <= hi) continue;
        if (!wrong++) first = [NSString stringWithFormat:@"%c at %u,%u is %g, not %g to %g", "rgba"[c], i % width, i / width, got, lo, hi];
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
    for (uint32_t i = 0; i < width * height * samples; i++) for (int c = 0; c < 4; c++) {
        if (sameNumber(found[i][c], numbers[i][n][c], numberKinds[i][n])) continue;
        if (!wrong++) {
            float got, want;
            memcpy(&got, &found[i][c], 4), memcpy(&want, &numbers[i][n][c], 4);
            first = numberKinds[i][n] ? [NSString stringWithFormat:@"%c at %@ is %g, not %g", "xyzw"[c], placeOf(i), got, want]
                                      : [NSString stringWithFormat:@"%c at %@ is %u, not %u", "xyzw"[c], placeOf(i), found[i][c], numbers[i][n][c]];
        }
        break;
    }
    return wrong ? [NSString stringWithFormat:@"%u of %u wrong, first %@", wrong, width * height * samples, first] : nil;
}
static NSString *wrongDepths(const void *found) {
    uint32_t wrong = 0;
    NSString *first = nil;
    const BOOL isShort = depthFormat == MTLPixelFormatDepth16Unorm && samples == 1;
    for (uint32_t i = 0; i < width * height * samples; i++) {
        const float got = isShort ? ((const uint16_t *)found)[i] / 65535.0f : ((const float *)found)[i];
        if (fabsf(got - depths[i]) > (depthFormat == MTLPixelFormatDepth16Unorm ? 1.6e-5f : 1e-6f) && !wrong++) first = [NSString stringWithFormat:@"at %@ is %g, not %g", placeOf(i), got, depths[i]];
    }
    return wrong ? [NSString stringWithFormat:@"%u of %u wrong, first %@", wrong, width * height * samples, first] : nil;
}
static NSString *wrongStencils(const void *found) {
    uint32_t wrong = 0;
    NSString *first = nil;
    for (uint32_t i = 0; i < width * height * samples; i++) {
        const uint32_t got = samples > 1 ? ((const uint32_t *)found)[i * 4] : ((const uint8_t *)found)[i];
        if (got != stencils[i] && !wrong++) first = [NSString stringWithFormat:@"at %@ is %02x, not %02x", placeOf(i), got, stencils[i]];
    }
    return wrong ? [NSString stringWithFormat:@"%u of %u wrong, first %@", wrong, width * height * samples, first] : nil;
}

typedef struct { id<MTLTexture> texture; NSUInteger level, slice, plane; } Target;  // a place of width x height texels
typedef struct { Target place; NSUInteger bytes; id<MTLBuffer> before, after; NSString *what; } Neighbor;
static Neighbor neighbors[2 * kTargets + 1];
static uint32_t neighborCount;

static NSUInteger sideAt(NSUInteger side, NSUInteger level) { return MAX(side >> level, 1ul); }
static void copyPlace(id<MTLBlitCommandEncoder> blit, Target t, NSUInteger bytes, id<MTLBuffer> buffer, BOOL isIntoTexture, MTLBlitOption options) {
    const NSUInteger w = sideAt(t.texture.width, t.level), h = sideAt(t.texture.height, t.level);
    const MTLOrigin origin = MTLOriginMake(0, 0, t.plane);
    if (isIntoTexture) [blit copyFromBuffer:buffer sourceOffset:0 sourceBytesPerRow:w * bytes sourceBytesPerImage:w * h * bytes sourceSize:MTLSizeMake(w, h, 1) toTexture:t.texture destinationSlice:t.slice
                           destinationLevel:t.level destinationOrigin:origin options:options];
    else [blit copyFromTexture:t.texture sourceSlice:t.slice sourceLevel:t.level sourceOrigin:origin sourceSize:MTLSizeMake(w, h, 1) toBuffer:buffer destinationOffset:0 destinationBytesPerRow:w * bytes
            destinationBytesPerImage:w * h * bytes options:options];
}
static id<MTLBuffer> copied(id<MTLBlitCommandEncoder> blit, Target t, NSUInteger bytes, MTLBlitOption options) {
    id<MTLBuffer> buffer = [device newBufferWithLength:sideAt(t.texture.width, t.level) * sideAt(t.texture.height, t.level) * bytes options:MTLResourceStorageModeShared];
    copyPlace(blit, t, bytes, buffer, NO, options);
    return buffer;
}
static void addNeighbor(Target t, NSUInteger bytes, NSString *what) {  // another slice, plane or level, if there is one
    const NSUInteger planes = sideAt(t.texture.depth, t.level), slices = t.texture.textureType == MTLTextureTypeCube ? 6 : t.texture.arrayLength;
    if (planes > 1) t.plane = (t.plane + 1) % planes;
    else if (slices > 1 && chance(60)) t.slice = (t.slice + 1) % slices;
    else if (t.level && chance(50)) t.level--;
    else if (t.level + 1 < t.texture.mipmapLevelCount) t.level++, t.plane /= 2;
    else return;
    const NSUInteger length = sideAt(t.texture.width, t.level) * sideAt(t.texture.height, t.level) * bytes;
    id<MTLBuffer> before = [device newBufferWithLength:length options:MTLResourceStorageModeShared];
    memset(before.contents, 0x3e, length);  // a number between 0 and 1 for all formats of depth, too
    neighbors[neighborCount++] = (Neighbor){t, bytes, before, nil, [NSString stringWithFormat:@"level %lu, slice %lu, plane %lu beside %@", t.level, t.slice, t.plane, what]};
}
static Target target(MTLPixelFormat f, uint32_t sampleCount, NSUInteger bytes, NSString *what) {  // bytes: 0 without a check of the neighbors
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:width height:height mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    if (sampleCount > 1) {
        d.textureType = MTLTextureType2DMultisample, d.sampleCount = sampleCount, d.usage |= MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        return (Target){[device newTextureWithDescriptor:d], 0, 0, 0};
    }
    if (chance(50)) return (Target){[device newTextureWithDescriptor:d], 0, 0, 0};
    const BOOL isDepth = f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth16Unorm || f == MTLPixelFormatDepth32Float_Stencil8 || f == MTLPixelFormatStencil8;
    const uint32_t kind = below(4), level = kind == 3 ? below(2) : below(4);
    Target t = {.level = level};
    d.width = (width << level) + (level ? below(1 << level) : 0), d.height = (height << level) + (level ? below(1 << level) : 0), d.mipmapLevelCount = level + 1 + below(3);
    if (kind == 1) d.textureType = MTLTextureType2DArray, d.arrayLength = 1 + below(4), t.slice = below((uint32_t)d.arrayLength);
    if (kind == 2 && width == height) d.textureType = MTLTextureTypeCube, d.height = d.width, t.slice = below(6);
    if (kind == 3 && !isDepth) d.textureType = MTLTextureType3D, d.depth = (1 + below(4)) << level, t.plane = below((uint32_t)d.depth >> level);
    t.texture = [device newTextureWithDescriptor:d];
    step(@"%@: %s of %lux%lux%lu, %lu slices, %lu levels; level %lu, slice %lu, plane %lu", what, d.textureType == MTLTextureType3D ? "3D" : d.textureType == MTLTextureTypeCube ? "cube" : d.textureType == MTLTextureType2DArray ? "array" : "2D",
         d.width, d.height, d.depth, d.arrayLength, d.mipmapLevelCount, t.level, t.slice, t.plane);
    if (bytes) addNeighbor(t, bytes, what);
    return t;
}
static void attach(MTLRenderPassAttachmentDescriptor *a, Target t) {
    a.texture = t.texture, a.level = t.level, a.slice = t.slice, a.depthPlane = t.plane;
    a.loadAction = MTLLoadActionClear, a.storeAction = MTLStoreActionStore;
}
static id<MTLBuffer> samplesOf(id<MTLCommandBuffer> commands, id<MTLTexture> texture, const char *type) {  // read by a kernel; depth: one float each, others: four numbers
    const BOOL isDepth = !strcmp(type, "depth");
    NSString *key = [@"samples of " stringByAppendingString:@(type)];
    if (!made[key]) {
        NSString *s = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nkernel void f(%s t [[texture(0)]], device %s *o [[buffer(0)]], uint3 p [[thread_position_in_grid]]) {\n"
            "    o[(p.y * t.get_width() + p.x) * t.get_num_samples() + p.z] = t.read(p.xy, p.z);\n}\n", isDepth ? "depth2d_ms<float>" : !strcmp(type, "uint") ? "texture2d_ms<uint>" : "texture2d_ms<float>",
            isDepth ? "float" : !strcmp(type, "uint") ? "uint4" : "float4"];
        NSError *error;
        id<MTLLibrary> library = orDie([device newLibraryWithSource:s options:nil error:&error], error);
        made[key] = orDie([device newComputePipelineStateWithFunction:[library newFunctionWithName:@"f"] error:&error], error);
    }
    id<MTLBuffer> buffer = [device newBufferWithLength:width * height * samples * (isDepth ? 4 : 16) options:MTLResourceStorageModeShared];
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:made[key]], [encoder setTexture:texture atIndex:0], [encoder setBuffer:buffer offset:0 atIndex:0];
    [encoder dispatchThreads:MTLSizeMake(width, height, samples) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [encoder endEncoding];
    return buffer;
}
static NSUInteger bytesOfFormat(void) { return (format->bits[0] + format->bits[1] + format->bits[2] + format->bits[3]) / 8; }
static uint32_t someSampleCount(void) {
    if (getenv("SAMPLES")) return atoi(getenv("SAMPLES"));
    const uint32_t count = chance(55) ? 1 : 2 << below(3);
    return [device supportsTextureSampleCount:count] ? count : 1;
}
static void report(NSString *what, NSString *wrong) {
    NSMutableString *title = [@(formats[0]->name) mutableCopy];
    for (uint32_t i = 1; i < colorCount; i++) [title appendFormat:@"+%s", formats[i]->name];
    if (samples > 1) [title appendFormat:@" %ux", samples];
    printf("%u.%d %s | %s: %s\n", seedNow, checksNow++, title.UTF8String, what.UTF8String, wrong ? wrong.UTF8String : "right");
}
static void resetState(void) {
    state = (State){.viewport = {0, 0, width, height, 0, 1}, .scissor = {0, 0, width, height}, .compare = MTLCompareFunctionAlways, .sides = {{.compare = MTLCompareFunctionAlways}, {.compare = MTLCompareFunctionAlways}}};
}
static void loadInstead(MTLRenderPassDescriptor *pass) {
    for (uint32_t i = 0; i < kTargets; i++) pass.colorAttachments[i].loadAction = MTLLoadActionLoad;
    pass.depthAttachment.loadAction = pass.stencilAttachment.loadAction = MTLLoadActionLoad;
}
static void resolveToo(MTLRenderPassDescriptor *pass, const Target *averages) {
    for (uint32_t i = 0; i < colorCount; i++) {
        MTLRenderPassColorAttachmentDescriptor *a = pass.colorAttachments[i];
        a.resolveTexture = averages[i].texture, a.resolveLevel = averages[i].level, a.resolveSlice = averages[i].slice, a.resolveDepthPlane = averages[i].plane;
        a.storeAction = MTLStoreActionStoreAndMultisampleResolve;
    }
}
static id<MTLCommandBuffer> sent(id<MTLCommandBuffer> commands) {  // and a new one
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.error) printf("%u: the GPU failed: %s\n", seedNow, commands.error.description.UTF8String), exit(1);
    return [queue commandBuffer];
}
static void run(uint32_t seed) {
    randomState = seed * 2654435761u;
    randomState ^= randomState >> 15, randomState *= 0x85ebca6bu, randomState ^= randomState >> 13;  // neighbors differ at once
    seedNow = seed, checksNow = 0;
    width = 16 + below(kMostSide - 15), height = chance(15) ? width : 16 + below(kMostSide - 15), neighborCount = 0, samples = someSampleCount();
    if (samples > 1) [device getDefaultSamplePositions:positions count:samples];
    else positions[0] = MTLSamplePositionMake(0.5, 0.5);
    hasNumbers = samples < 8 && chance(55), colorCount = hasNumbers || chance(50) ? 1 : 2 + below(3);
    hasDepth = chance(55), hasStencil = chance(40);
    depthFormat = !hasDepth ? MTLPixelFormatInvalid : hasStencil ? MTLPixelFormatDepth32Float_Stencil8 : chance(50) ? MTLPixelFormatDepth32Float : MTLPixelFormatDepth16Unorm;
    const BOOL countsAny = chance(40), resolves = samples > 1 && chance(50);
    const float clearDepth = below(5) / 4.0f;
    const uint8_t clearStencil = someStencil();
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    Target targets[kTargets], averages[kTargets];
    for (uint32_t t = 0; t < colorCount; t++) {
        do format = formats[t] = &kColorFormats[below(COUNT(kColorFormats))]; while (samples == 8 && bytesOfFormat() > 8);
        double clear[4];
        Range cleared;
        for (int c = 0; c < 4; c++) {
            clear[c] = clamped(someChannel());
            cleared.lo[c] = cleared.hi[c] = format->bits[c] ? clear[c] : c == 3;
            if (format->bits[c]) widen(&cleared.lo[c], &cleared.hi[c], c, 0.6);
        }
        for (uint32_t i = 0; i < width * height * samples; i++) colors[t][i] = cleared;
        targets[t] = target(format->format, samples, bytesOfFormat(), [NSString stringWithFormat:@"color %u", t]);
        pass.colorAttachments[t].clearColor = MTLClearColorMake(clear[0], clear[1], clear[2], clear[3]);
        step(@"color %u: %s %ux%u, %u samples, cleared to %g %g %g %g%s", t, format->name, width, height, samples, clear[0], clear[1], clear[2], clear[3], resolves ? ", resolved" : "");
    }
    for (int i = 1; hasNumbers && i < kTargets; i++) targets[i] = target(MTLPixelFormatRGBA32Uint, samples, 16, [NSString stringWithFormat:@"color %d", i]), pass.colorAttachments[i].clearColor = MTLClearColorMake(0, 0, 0, 0);
    const uint32_t targetCount = hasNumbers ? kTargets : colorCount;
    for (uint32_t i = 0; i < targetCount; i++) {
        attach(pass.colorAttachments[i], targets[i]);
        if (!resolves || i >= colorCount) continue;
        format = formats[i], averages[i] = target(format->format, 1, bytesOfFormat(), [NSString stringWithFormat:@"resolved color %u", i]);
    }
    for (uint32_t i = 0; i < width * height * samples; i++) depths[i] = storedDepth(clearDepth), stencils[i] = clearStencil;
    memset(numbers, 0, sizeof numbers), memset(numberKinds, 0, sizeof numberKinds), memset(counts, 0, sizeof counts), memset(keptCounts, 0, sizeof keptCounts);
    const BOOL isCombined = depthFormat == MTLPixelFormatDepth32Float_Stencil8;
    const Target depth = hasDepth ? target(depthFormat, samples, isCombined ? 0 : depthFormat == MTLPixelFormatDepth16Unorm ? 2 : 4, @"depth") : (Target){0};
    const Target stencil = !hasStencil ? (Target){0} : isCombined ? depth : target(MTLPixelFormatStencil8, samples, 1, @"stencil");
    if (hasDepth) attach(pass.depthAttachment, depth), pass.depthAttachment.clearDepth = clearDepth;
    if (hasStencil) attach(pass.stencilAttachment, stencil), pass.stencilAttachment.clearStencil = clearStencil;
    if (hasDepth) step(@"depth: %s, cleared to %g", depthFormat == MTLPixelFormatDepth16Unorm ? "Depth16Unorm" : isCombined ? "Depth32Float_Stencil8" : "Depth32Float", clearDepth);
    if (hasStencil) step(@"stencil: %s, cleared to %02x", isCombined ? "with the depth" : "Stencil8", clearStencil);
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    if (neighborCount) {
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        for (uint32_t i = 0; i < neighborCount; i++) copyPlace(blit, neighbors[i].place, neighbors[i].bytes, neighbors[i].before, YES, 0);
        [blit endEncoding];
    }
    const uint32_t draws = 1 + below(kMostDraws);
    const BOOL isParallel = chance(12), runs = !getenv("DRY");
    MTLVisibilityResultMode modes[kMostDraws] = {0};
    id<MTLBuffer> found[kMostDraws];  // one for each pass, where the draws have the places of their numbers
    for (uint32_t i = 0; i < draws;) {
        uint32_t end = i + 1;
        while (end < draws && !chance(25)) end++;
        id<MTLBuffer> results = countsAny ? [device newBufferWithLength:kMostDraws * 8 options:MTLResourceStorageModeShared] : nil;
        pass.visibilityResultBuffer = results;
        if (i) loadInstead(pass);
        if (end == draws && resolves) resolveToo(pass, averages);
        step(@"%s pass for draws %u to %u", isParallel ? "parallel" : "a", i, end - 1);
        id<MTLParallelRenderCommandEncoder> parts = isParallel ? [commands parallelRenderCommandEncoderWithDescriptor:pass] : nil;
        id<MTLRenderCommandEncoder> encoder = isParallel ? nil : [commands renderCommandEncoderWithDescriptor:pass];
        resetState();
        for (; i < end; i++) {
            if (isParallel) encoder = [parts renderCommandEncoder], resetState();
            encodeDraw(encoder, i, countsAny), modes[i] = state.counts, found[i] = results;
            if (isParallel) [encoder endEncoding];
        }
        [isParallel ? (id<MTLCommandEncoder>)parts : encoder endEncoding];
        if (end < draws && runs && chance(30)) commands = sent(commands), step(@"a new command buffer");
    }
    if (getenv("DRY")) return;
    id<MTLBuffer> copies[kTargets], averageCopies[kTargets], depthCopy = nil, stencilCopy = nil;
    if (samples > 1) {
        for (uint32_t i = 0; i < targetCount; i++) copies[i] = samplesOf(commands, targets[i].texture, i < colorCount ? "float" : "uint");
        if (hasDepth) depthCopy = samplesOf(commands, depth.texture, "depth");
        if (hasStencil) stencilCopy = samplesOf(commands, isCombined ? [stencil.texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8] : stencil.texture, "uint");
    }
    if (samples == 1 || resolves) {
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        for (uint32_t i = 0; i < targetCount; i++) {
            if (i < colorCount) format = formats[i];
            if (samples == 1) copies[i] = copied(blit, targets[i], i < colorCount ? bytesOfFormat() : 16, 0);
            else if (i < colorCount) averageCopies[i] = copied(blit, averages[i], bytesOfFormat(), 0);
        }
        if (samples == 1 && hasDepth) depthCopy = copied(blit, depth, depthFormat == MTLPixelFormatDepth16Unorm ? 2 : 4, isCombined ? MTLBlitOptionDepthFromDepthStencil : 0);
        if (samples == 1 && hasStencil) stencilCopy = copied(blit, stencil, 1, isCombined ? MTLBlitOptionStencilFromDepthStencil : 0);
        for (uint32_t i = 0; i < neighborCount; i++) neighbors[i].after = copied(blit, neighbors[i].place, neighbors[i].bytes, 0);
        [blit endEncoding];
    }
    if (!reproRun(commands)) printf("%u: the GPU failed: %s\n", seed, commands.error.description.UTF8String), exit(1);
    for (uint32_t i = 0; i < colorCount; i++) {
        format = formats[i];
        report([NSString stringWithFormat:@"color %u", i], wrongColors(copies[i].contents, samples > 1 ? 0 : bytesOfFormat(), colors[i]));
        if (resolves) report([NSString stringWithFormat:@"color %u resolved", i], wrongAverages(averageCopies[i].contents, bytesOfFormat(), colors[i]));
    }
    NSString *const kWhats[] = {@"first attribute", @"second attribute", @"ids"};
    for (int i = 0; hasNumbers && i < 3; i++) report(kWhats[i], wrongNumbers(copies[i + 1].contents, i));
    if (hasDepth) report(@"depth", wrongDepths(depthCopy.contents));
    if (hasStencil) report(@"stencil", wrongStencils(stencilCopy.contents));
    for (uint32_t i = 0; i < neighborCount; i++) {
        const Neighbor *n = &neighbors[i];
        const uint8_t *before = n->before.contents, *after = n->after.contents;
        NSUInteger changed = 0, first = 0;
        for (NSUInteger k = 0; k < n->before.length; k++) if (before[k] != after[k] && !changed++) first = k / n->bytes;
        const NSUInteger w = sideAt(n->place.texture.width, n->place.level);
        report(n->what, changed ? [NSString stringWithFormat:@"changed in %lu of %lu bytes, first at %lu,%lu", changed, n->before.length, first % w, first / w] : nil);
    }
    for (uint32_t i = 0; countsAny && i < draws; i++) {
        if (!modes[i]) continue;
        const uint64_t got = ((const uint64_t *)found[i].contents)[i];
        const BOOL isCount = modes[i] == MTLVisibilityResultModeCounting, isRight = isCount ? got == counts[i] || got == keptCounts[i] : !got == !counts[i] || !got == !keptCounts[i];  // which one is up to the GPU
        report([NSString stringWithFormat:@"%@ of draw %u", isCount ? @"visible samples" : @"visibility", i], isRight ? nil : [NSString stringWithFormat:@"wrong, %llu, not %llu", got, counts[i]]);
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
