// The compiler for Haswell, Broadwell and Skylake moves what a tessellated vertex function reads for a whole patch into the hull shader. When the app binds
// another vertex buffer, the driver tells the domain shader only, so the hull shader of later draws with the same pipeline went on reading the first draw's
// buffers. Before each draw of patches the hull shader is told, too, the way the driver does it itself when the app sets another buffer of tessellation
// factors. Measured on Haswell; the other two drivers have the same code at other places, and haven't run with this. (i158)
#import "IntelDrivers.h"

typedef struct { uint64_t stage; uint8_t bits; uint64_t *changedStages; } Marks;  // of what a stage has to write again
typedef struct {  // places in the C++ encoder behind an MTLIGAccelRenderCommandEncoder
    uint32_t vertexBindingBits, hullBindings, hullConstants;
    uint32_t hullConstantCount;  // 0: the driver doesn't ask for it
    uint8_t writeConstants;
} Layout;
static const Layout kLayouts[] = {
    {0x10b70, 0x45c8, 0x11060, 0x10e06, 0x62},  // Haswell
    {0x10c20, 0x45d8, 0x13000, 0, 0x7f},        // Broadwell
    {0xdf20, 0x38b8, 0x11900, 0, 0x7f},         // Skylake
};
enum { kWriteTables = 0x60, kBuffersChanged = 0x04 };
static const Layout *layout;
static ptrdiff_t driverEncoderOffset;

static void mark(char *driverEncoder, ptrdiff_t place, uint8_t bits) {
    Marks *marks = (Marks *)(driverEncoder + place);
    marks->bits |= bits;
    *marks->changedStages |= marks->stage;
}
static void tellHullShader(__unsafe_unretained id encoder) {
    char *driverEncoder = *(char **)((char *)(__bridge void *)encoder + driverEncoderOffset);
    const uint8_t changed = (uint8_t)driverEncoder[layout->vertexBindingBits];
    if (!changed) return;
    mark(driverEncoder, layout->hullBindings, changed | kWriteTables);
    const BOOL hasConstants = !layout->hullConstantCount || *(uint16_t *)(driverEncoder + layout->hullConstantCount);
    if (hasConstants) mark(driverEncoder, layout->hullConstants, layout->writeConstants);
}

typedef __unsafe_unretained id Encoder;
typedef __unsafe_unretained id<MTLBuffer> Buffer;
static void (*originalDraw)(Encoder, SEL, NSUInteger, NSUInteger, NSUInteger, Buffer, NSUInteger, NSUInteger, NSUInteger);
static void draw(Encoder encoder, SEL selector, NSUInteger controlPoints, NSUInteger start, NSUInteger count, Buffer patchIndices, NSUInteger patchIndexOffset, NSUInteger instances, NSUInteger baseInstance) {
    tellHullShader(encoder);
    originalDraw(encoder, selector, controlPoints, start, count, patchIndices, patchIndexOffset, instances, baseInstance);
}
static void (*originalDrawIndexed)(Encoder, SEL, NSUInteger, NSUInteger, NSUInteger, Buffer, NSUInteger, Buffer, NSUInteger, NSUInteger, NSUInteger);
static void drawIndexed(Encoder encoder, SEL selector, NSUInteger controlPoints, NSUInteger start, NSUInteger count, Buffer patchIndices, NSUInteger patchIndexOffset, Buffer indices, NSUInteger indexOffset,
                        NSUInteger instances, NSUInteger baseInstance) {
    tellHullShader(encoder);
    originalDrawIndexed(encoder, selector, controlPoints, start, count, patchIndices, patchIndexOffset, indices, indexOffset, instances, baseInstance);
}
static void (*originalDrawIndirect)(Encoder, SEL, NSUInteger, Buffer, NSUInteger, Buffer, NSUInteger);
static void drawIndirect(Encoder encoder, SEL selector, NSUInteger controlPoints, Buffer patchIndices, NSUInteger patchIndexOffset, Buffer arguments, NSUInteger argumentOffset) {
    tellHullShader(encoder);
    originalDrawIndirect(encoder, selector, controlPoints, patchIndices, patchIndexOffset, arguments, argumentOffset);
}
static void (*originalDrawIndexedIndirect)(Encoder, SEL, NSUInteger, Buffer, NSUInteger, Buffer, NSUInteger, Buffer, NSUInteger);
static void drawIndexedIndirect(Encoder encoder, SEL selector, NSUInteger controlPoints, Buffer patchIndices, NSUInteger patchIndexOffset, Buffer indices, NSUInteger indexOffset, Buffer arguments,
                                NSUInteger argumentOffset) {
    tellHullShader(encoder);
    originalDrawIndexedIndirect(encoder, selector, controlPoints, patchIndices, patchIndexOffset, indices, indexOffset, arguments, argumentOffset);
}

static BOOL usesPlace(Class driverClass, const char *selector, uint32_t place) {
    return containsCode((const void *)class_getMethodImplementation(driverClass, sel_registerName(selector)), (const uint8_t *)&place, sizeof place);
}
static BOOL usesMarks(Class driverClass, const char *selector, uint32_t place) {
    return usesPlace(driverClass, selector, place + offsetof(Marks, stage)) && usesPlace(driverClass, selector, place + offsetof(Marks, bits)) &&
           usesPlace(driverClass, selector, place + offsetof(Marks, changedStages));
}
static const Layout *layoutOf(Class driverClass) {
    static const char kSetFactors[] = "setTessellationFactorBuffer:offset:instanceStride:";
    for (const Layout *known = kLayouts; known < kLayouts + sizeof kLayouts / sizeof *kLayouts; known++) {
        const struct __attribute__((packed)) { uint32_t place; uint8_t bits; } marksBuffers = {known->vertexBindingBits, kBuffersChanged};
        const void *setVertexBuffer = (const void *)class_getMethodImplementation(driverClass, sel_registerName("setVertexBuffer:offset:atIndex:"));
        if (containsCode(setVertexBuffer, (const uint8_t *)&marksBuffers, sizeof marksBuffers) && usesMarks(driverClass, kSetFactors, known->hullBindings) &&
            usesMarks(driverClass, kSetFactors, known->hullConstants) && (!known->hullConstantCount || usesPlace(driverClass, kSetFactors, known->hullConstantCount)))
            return known;
    }
    return NULL;
}
void installIntelPatchBindings(void) {
    if (originalDraw || switchedOff("LEGACY_METAL_INTEL_PATCH_BINDINGS")) return;
    static const char kEncoder[] = "MTLIGAccelRenderCommandEncoder";
    Class driverClass = objc_getClass(kEncoder);
    Ivar driverEncoder = class_getInstanceVariable(driverClass, "_pIGRenderEncoder");
    layout = driverEncoder ? layoutOf(driverClass) : NULL;
    if (!layout) {
        if (isHaswellDriver()) report("the driver's marks for tessellated draws aren't the known ones");
        return;
    }
    driverEncoderOffset = ivar_getOffset(driverEncoder);
    originalDraw = (typeof(originalDraw))replaceMethod(kEncoder, "drawPatches:patchStart:patchCount:patchIndexBuffer:patchIndexBufferOffset:instanceCount:baseInstance:", (IMP)draw);
    originalDrawIndexed = (typeof(originalDrawIndexed))replaceMethod(kEncoder, "drawIndexedPatches:patchStart:patchCount:patchIndexBuffer:patchIndexBufferOffset:controlPointIndexBuffer:"
                                                                               "controlPointIndexBufferOffset:instanceCount:baseInstance:", (IMP)drawIndexed);
    originalDrawIndirect = (typeof(originalDrawIndirect))replaceMethod(kEncoder, "drawPatches:patchIndexBuffer:patchIndexBufferOffset:indirectBuffer:indirectBufferOffset:", (IMP)drawIndirect);
    originalDrawIndexedIndirect = (typeof(originalDrawIndexedIndirect))replaceMethod(kEncoder, "drawIndexedPatches:patchIndexBuffer:patchIndexBufferOffset:controlPointIndexBuffer:"
                                                                                               "controlPointIndexBufferOffset:indirectBuffer:indirectBufferOffset:", (IMP)drawIndexedIndirect);
}
