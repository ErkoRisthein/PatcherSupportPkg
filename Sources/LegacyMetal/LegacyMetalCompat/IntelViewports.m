// The GPU draws past the edges of a viewport unless a rectangle of pixels stops it, which the driver takes from the viewport and the app's
// scissor. It got that wrong: a viewport entirely outside the target still drew into the target's last column or row or over its whole width,
// one with a fractional size lost its last ones, an empty scissor at 0 left the first, and scissors set before their viewports got lost. The
// rectangles are worked out anew after each change. (s132)
#import "IntelDrivers.h"

// In the C++ encoder behind an MTLIGAccelRenderCommandEncoder, read in the disassembly of the 11.7.10 driver and of the 12.5 and 12.7.6 ones
typedef struct { uint32_t width, height, inViewports, inScissors, drawn, viewportCount, scissored; } Places;
static const Places kIvyBridge = {0xe40, 0xe44, 0x1d60, 0x1de0, 0x119f0, 0x11d64, 0x11d6a};
static const Places kHaswell = {0xee0, 0xee4, 0x1e88, 0x1f08, 0x133b0, 0x136d8, 0x136de};
static Places places;
static BOOL areNamedBy(IMP setsScissor) {  // its machine code, with that of the function it calls right after it, uses every one of them
    enum { kCodeLength = 0x280 };
    uint32_t each[sizeof places / sizeof(uint32_t)];
    memcpy(each, &places, sizeof places);
    for (size_t i = 0; i < sizeof each / sizeof *each; i++)
        if (!memmem((const void *)setsScissor, kCodeLength, &each[i], sizeof each[i])) return NO;
    return YES;
}
enum { kMostViewports = 16 };
typedef struct { uint16_t x0, y0, x1, y1; } Pixels;  // including the last ones
static const Pixels kNone = {1, 0, 0, 0};            // as the driver has it
static uint32_t targetWidth(const char *encoder) { return *(const uint32_t *)(encoder + places.width); }
static uint32_t targetHeight(const char *encoder) { return *(const uint32_t *)(encoder + places.height); }

static double within(double place, uint32_t size) { return place > 0 ? (place < size ? place : size) : 0; }  // NaN: 0, as with fmax, which takes longer
static BOOL span(double from, double to, uint32_t size, uint16_t *first, uint16_t *last) {  // NO: nothing of it is in the target
    from = within(from, size), to = within(to, size);
    *first = (uint16_t)from, *last = (uint16_t)(to - 1);
    return from < to;
}
static Pixels pixelsBetween(const char *encoder, double x0, double y0, double x1, double y1) {
    Pixels pixels;
    const BOOL isInTarget = span(x0, x1, targetWidth(encoder), &pixels.x0, &pixels.x1) && span(y0, y1, targetHeight(encoder), &pixels.y0, &pixels.y1);
    return isInTarget ? pixels : kNone;
}
static Pixels pixelsInViewport(const char *encoder, const MTLViewport *viewport) {
    const double left = fmin(viewport->originX, viewport->originX + viewport->width), right = fmax(viewport->originX, viewport->originX + viewport->width);
    const double top = fmin(viewport->originY, viewport->originY + viewport->height), bottom = fmax(viewport->originY, viewport->originY + viewport->height);
    if (samplesOfPass(encoder) > 1) return pixelsBetween(encoder, floor(left), floor(top), ceil(right), ceil(bottom));  // any sample may be inside
    return pixelsBetween(encoder, ceil(left - 0.5), ceil(top - 0.5), ceil(right - 0.5), ceil(bottom - 0.5));            // the middle is
}
static Pixels pixelsInScissor(const char *encoder, const MTLScissorRect *scissor) {
    return pixelsBetween(encoder, scissor->x, scissor->y, (double)scissor->x + scissor->width, (double)scissor->y + scissor->height);
}

static void drawInsideBoth(char *encoder) {
    const Pixels *inViewports = (const Pixels *)(encoder + places.inViewports), *inScissors = (const Pixels *)(encoder + places.inScissors);
    Pixels *drawn = (Pixels *)(encoder + places.drawn);
    const uint32_t count = MIN(*(const uint32_t *)(encoder + places.viewportCount), (uint32_t)kMostViewports);
    for (uint32_t i = 0; i < count; i++) {
        const Pixels a = inViewports[i], b = inScissors[i];
        drawn[i] = (Pixels){MAX(a.x0, b.x0), MAX(a.y0, b.y0), MIN(a.x1, b.x1), MIN(a.y1, b.y1)};
        const BOOL isWholeTarget = !drawn[i].x0 && !drawn[i].y0 && drawn[i].x1 + 1u == targetWidth(encoder) && drawn[i].y1 + 1u == targetHeight(encoder);
        if (!isWholeTarget) *(uint16_t *)(encoder + places.scissored) |= 1u << i;
    }
}
static char *encoderWithTarget(id<MTLRenderCommandEncoder> self) {
    char *encoder = driverEncoderOf(self);
    return encoder && targetWidth(encoder) && targetHeight(encoder) ? encoder : NULL;
}
static void viewportsChanged(id<MTLRenderCommandEncoder> self, const MTLViewport *viewports, NSUInteger count) {
    char *encoder = encoderWithTarget(self);
    if (!encoder) return;
    for (NSUInteger i = 0; i < MIN(count, (NSUInteger)kMostViewports); i++) ((Pixels *)(encoder + places.inViewports))[i] = pixelsInViewport(encoder, &viewports[i]);
    drawInsideBoth(encoder);
}
static void scissorsChanged(id<MTLRenderCommandEncoder> self, const MTLScissorRect *scissors, NSUInteger count) {
    char *encoder = encoderWithTarget(self);
    if (!encoder || !scissors || !count) return;
    const BOOL isForAll = count == 1;  // viewports, also those set later
    Pixels inScissor = pixelsInScissor(encoder, scissors);
    for (NSUInteger i = 0; i < (isForAll ? kMostViewports : MIN(count, (NSUInteger)kMostViewports)); i++) {
        if (i && !isForAll) inScissor = pixelsInScissor(encoder, &scissors[i]);
        ((Pixels *)(encoder + places.inScissors))[i] = inScissor;
    }
    drawInsideBoth(encoder);
}

static void (*originalSetViewport)(id self, SEL _cmd, MTLViewport viewport);
static void setViewport(__unsafe_unretained id self, SEL _cmd, MTLViewport viewport) {
    originalSetViewport(self, _cmd, viewport);
    viewportsChanged(self, &viewport, 1);
}
static void (*originalSetViewports)(id self, SEL _cmd, const MTLViewport *viewports, NSUInteger count);
static void setViewports(__unsafe_unretained id self, SEL _cmd, const MTLViewport *viewports, NSUInteger count) {
    originalSetViewports(self, _cmd, viewports, count);
    if (viewports) viewportsChanged(self, viewports, count);
}
static void (*originalSetScissor)(id self, SEL _cmd, MTLScissorRect scissor);
static void setScissor(__unsafe_unretained id self, SEL _cmd, MTLScissorRect scissor) {
    originalSetScissor(self, _cmd, scissor);
    scissorsChanged(self, &scissor, 1);
}
static void (*originalSetScissors)(id self, SEL _cmd, const MTLScissorRect *scissors, NSUInteger count);
static void setScissors(__unsafe_unretained id self, SEL _cmd, const MTLScissorRect *scissors, NSUInteger count) {
    originalSetScissors(self, _cmd, scissors, count);
    scissorsChanged(self, scissors, count);
}

void installIntelViewports(void) {
    static const char kEncoder[] = "MTLIGAccelRenderCommandEncoder";
    if (!(isIvyBridgeDriver() || isHaswellDriver()) || switchedOff("LEGACY_METAL_VIEWPORTS")) return;
    places = isIvyBridgeDriver() ? kIvyBridge : kHaswell;
    if (!areNamedBy([objc_getClass(kEncoder) instanceMethodForSelector:@selector(setScissorRect:)])) return report("the Intel driver's viewports aren't at the known places");
    originalSetViewport = (void *)replaceMethod(kEncoder, "setViewport:", (IMP)setViewport);
    originalSetViewports = (void *)replaceMethod(kEncoder, "setViewports:count:", (IMP)setViewports);
    originalSetScissor = (void *)replaceMethod(kEncoder, "setScissorRect:", (IMP)setScissor);
    originalSetScissors = (void *)replaceMethod(kEncoder, "setScissorRects:count:", (IMP)setScissors);
}
