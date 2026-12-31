// Haswell's compiler moves what a tessellated vertex function reads for a whole patch into the hull shader. When the app binds another vertex buffer, the
// driver tells the domain shader only, so the hull shader of later draws with the same pipeline went on reading the first draw's buffers. Before each draw of
// patches the hull shader is told, too, the way the driver does it itself when the app sets another buffer of tessellation factors. (i158)
#import "IntelDrivers.h"

typedef struct { uint64_t stage; uint8_t bits; uint64_t *changedStages; } Marks;  // of what a stage has to write again
// In the C++ encoder behind an MTLIGAccelRenderCommandEncoder
enum { kHullBindings = 0x45c8, kHullConstants = 0x11060, kHullConstantCount = 0x10e06, kVertexBindingBits = 0x10b70 };
enum { kWriteTables = 0x60, kWriteConstants = 0x62 };
static const uint8_t kMarksVertexBindings[] = {0x80, 0x88, 0x70, 0x0b, 0x01, 0x00, 0x04};  // in setVertexBuffer:offset:atIndex:
static const uint8_t kMarksHullBindings[] = {0x80, 0x88, 0xd0, 0x45, 0x00, 0x00, 0x64, 0x48, 0x8b, 0xb0, 0xc8, 0x45, 0x00, 0x00, 0x48, 0x8b, 0xb8, 0xd8, 0x45, 0x00, 0x00},
    kCountsHullConstants[] = {0x0f, 0xb7, 0x88, 0x06, 0x0e, 0x01, 0x00}, kMarksHullConstants[] = {0x80, 0x88, 0x68, 0x10, 0x01, 0x00, 0x62};  // in setTessellationFactorBuffer:offset:instanceStride:
static ptrdiff_t driverEncoderOffset;

static void mark(char *driverEncoder, ptrdiff_t place, uint8_t bits) {
    Marks *marks = (Marks *)(driverEncoder + place);
    marks->bits |= bits;
    *marks->changedStages |= marks->stage;
}
static void tellHullShader(__unsafe_unretained id encoder) {
    char *driverEncoder = *(char **)((char *)(__bridge void *)encoder + driverEncoderOffset);
    const uint8_t changed = (uint8_t)driverEncoder[kVertexBindingBits];
    if (!changed) return;
    mark(driverEncoder, kHullBindings, changed | kWriteTables);
    if (*(uint16_t *)(driverEncoder + kHullConstantCount)) mark(driverEncoder, kHullConstants, kWriteConstants);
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

#define METHOD_HAS(selector, code) containsCode((const void *)class_getMethodImplementation(driverClass, sel_registerName(selector)), code, sizeof code)
void installHaswellPatchBindings(void) {
    if (originalDraw || !isHaswellDriver() || switchedOff("LEGACY_METAL_HASWELL_PATCH_BINDINGS")) return;
    static const char kEncoder[] = "MTLIGAccelRenderCommandEncoder", kSetFactors[] = "setTessellationFactorBuffer:offset:instanceStride:";
    Class driverClass = objc_getClass(kEncoder);
    Ivar driverEncoder = class_getInstanceVariable(driverClass, "_pIGRenderEncoder");
    if (!driverEncoder || !METHOD_HAS("setVertexBuffer:offset:atIndex:", kMarksVertexBindings) || !METHOD_HAS(kSetFactors, kMarksHullBindings) || !METHOD_HAS(kSetFactors, kCountsHullConstants) ||
        !METHOD_HAS(kSetFactors, kMarksHullConstants))
        return report("the driver's marks for tessellated draws aren't the known ones");
    driverEncoderOffset = ivar_getOffset(driverEncoder);
    originalDraw = (typeof(originalDraw))replaceMethod(kEncoder, "drawPatches:patchStart:patchCount:patchIndexBuffer:patchIndexBufferOffset:instanceCount:baseInstance:", (IMP)draw);
    originalDrawIndexed = (typeof(originalDrawIndexed))replaceMethod(kEncoder, "drawIndexedPatches:patchStart:patchCount:patchIndexBuffer:patchIndexBufferOffset:controlPointIndexBuffer:"
                                                                               "controlPointIndexBufferOffset:instanceCount:baseInstance:", (IMP)drawIndexed);
    originalDrawIndirect = (typeof(originalDrawIndirect))replaceMethod(kEncoder, "drawPatches:patchIndexBuffer:patchIndexBufferOffset:indirectBuffer:indirectBufferOffset:", (IMP)drawIndirect);
    originalDrawIndexedIndirect = (typeof(originalDrawIndexedIndirect))replaceMethod(kEncoder, "drawIndexedPatches:patchIndexBuffer:patchIndexBufferOffset:controlPointIndexBuffer:"
                                                                                               "controlPointIndexBufferOffset:indirectBuffer:indirectBufferOffset:", (IMP)drawIndexedIndirect);
}
