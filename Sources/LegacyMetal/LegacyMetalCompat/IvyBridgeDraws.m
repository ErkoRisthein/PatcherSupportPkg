// Draws the Ivy Bridge driver gets wrong.
#import "IntelDrivers.h"
#include <os/lock.h>

// After an indirect draw the encoder's direct draws keep its base instance, and its base vertex for functions that read [[vertex_id]], or its
// first patch. Indirect draws are right: from the first one on, the encoder gets a subclass of its class that makes the direct ones indirect
// too. (i13, s136)
static const char kEncoder[] = "MTLIGAccelRenderCommandEncoder";
static const void *kArgumentsKey = &kArgumentsKey, *kUsedKey = &kUsedKey;
typedef struct { id<MTLBuffer> buffer; NSUInteger offset; } Arguments;

static Arguments argumentsFor(id<MTLRenderCommandEncoder> encoder, const void *bytes, NSUInteger length) {
    enum { kBufferLength = 4096 };
    id<MTLBuffer> buffer = objc_getAssociatedObject(encoder, kArgumentsKey);
    NSUInteger used = [objc_getAssociatedObject(encoder, kUsedKey) unsignedIntegerValue];
    if (!buffer || used + length > kBufferLength) {
        buffer = [encoder.device newBufferWithLength:kBufferLength options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
        objc_setAssociatedObject(encoder, kArgumentsKey, buffer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);  // the command buffer keeps it too
        used = 0;
    }
    memcpy((char *)buffer.contents + used, bytes, length);
    objc_setAssociatedObject(encoder, kUsedKey, @(used + length), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return (Arguments){buffer, used};
}
static void draw(id self, SEL _cmd, MTLPrimitiveType type, NSUInteger start, NSUInteger count, NSUInteger instances, NSUInteger baseInstance) {
    const MTLDrawPrimitivesIndirectArguments values = {(uint32_t)count, (uint32_t)instances, (uint32_t)start, (uint32_t)baseInstance};
    Arguments arguments = argumentsFor(self, &values, sizeof values);
    [self drawPrimitives:type indirectBuffer:arguments.buffer indirectBufferOffset:arguments.offset];
}
static void drawInstances(id self, SEL _cmd, MTLPrimitiveType type, NSUInteger start, NSUInteger count, NSUInteger instances) {
    draw(self, _cmd, type, start, count, instances, 0);
}
static void drawOnce(id self, SEL _cmd, MTLPrimitiveType type, NSUInteger start, NSUInteger count) { draw(self, _cmd, type, start, count, 1, 0); }
static void drawIndexed(id self, SEL _cmd, MTLPrimitiveType type, NSUInteger count, MTLIndexType indexType, id indexes, NSUInteger offset,
                        NSUInteger instances, NSInteger baseVertex, NSUInteger baseInstance) {
    const MTLDrawIndexedPrimitivesIndirectArguments values = {(uint32_t)count, (uint32_t)instances, 0, (int32_t)baseVertex, (uint32_t)baseInstance};
    Arguments arguments = argumentsFor(self, &values, sizeof values);
    [self drawIndexedPrimitives:type indexType:indexType indexBuffer:indexes indexBufferOffset:offset
                 indirectBuffer:arguments.buffer indirectBufferOffset:arguments.offset];
}
static void drawIndexedInstances(id self, SEL _cmd, MTLPrimitiveType type, NSUInteger count, MTLIndexType indexType, id indexes, NSUInteger offset,
                                 NSUInteger instances) {
    drawIndexed(self, _cmd, type, count, indexType, indexes, offset, instances, 0, 0);
}
static void drawIndexedOnce(id self, SEL _cmd, MTLPrimitiveType type, NSUInteger count, MTLIndexType indexType, id indexes, NSUInteger offset) {
    drawIndexed(self, _cmd, type, count, indexType, indexes, offset, 1, 0, 0);
}
static void drawPatches(id self, SEL _cmd, NSUInteger controlPoints, NSUInteger start, NSUInteger count, id patchIndexes, NSUInteger patchIndexOffset,
                        NSUInteger instances, NSUInteger baseInstance) {
    const MTLDrawPatchIndirectArguments values = {(uint32_t)count, (uint32_t)instances, (uint32_t)start, (uint32_t)baseInstance};
    Arguments arguments = argumentsFor(self, &values, sizeof values);
    [self drawPatches:controlPoints patchIndexBuffer:patchIndexes patchIndexBufferOffset:patchIndexOffset
         indirectBuffer:arguments.buffer indirectBufferOffset:arguments.offset];
}
static void drawIndexedPatches(id self, SEL _cmd, NSUInteger controlPoints, NSUInteger start, NSUInteger count, id patchIndexes, NSUInteger patchIndexOffset,
                               id indexes, NSUInteger indexOffset, NSUInteger instances, NSUInteger baseInstance) {
    const MTLDrawPatchIndirectArguments values = {(uint32_t)count, (uint32_t)instances, (uint32_t)start, (uint32_t)baseInstance};
    Arguments arguments = argumentsFor(self, &values, sizeof values);
    [self drawIndexedPatches:controlPoints patchIndexBuffer:patchIndexes patchIndexBufferOffset:patchIndexOffset controlPointIndexBuffer:indexes
        controlPointIndexBufferOffset:indexOffset indirectBuffer:arguments.buffer indirectBufferOffset:arguments.offset];
}
static Class indirectOnlyClass(void) {
    static Class made;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const struct { const char *selector; IMP draw; } draws[] = {
            {"drawPrimitives:vertexStart:vertexCount:", (IMP)drawOnce},
            {"drawPrimitives:vertexStart:vertexCount:instanceCount:", (IMP)drawInstances},
            {"drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:", (IMP)draw},
            {"drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:", (IMP)drawIndexedOnce},
            {"drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:", (IMP)drawIndexedInstances},
            {"drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:", (IMP)drawIndexed},
            {"drawPatches:patchStart:patchCount:patchIndexBuffer:patchIndexBufferOffset:instanceCount:baseInstance:", (IMP)drawPatches},
            {"drawIndexedPatches:patchStart:patchCount:patchIndexBuffer:patchIndexBufferOffset:controlPointIndexBuffer:"
             "controlPointIndexBufferOffset:instanceCount:baseInstance:", (IMP)drawIndexedPatches},
        };
        Class driver = objc_getClass(kEncoder);
        made = objc_allocateClassPair(driver, "LegacyMetalIndirectRenderCommandEncoder", 0);
        for (size_t i = 0; i < sizeof draws / sizeof *draws; i++) {
            SEL selector = sel_registerName(draws[i].selector);
            class_addMethod(made, selector, draws[i].draw, method_getTypeEncoding(class_getInstanceMethod(driver, selector)));
        }
        objc_registerClassPair(made);
        report("direct draws after an indirect one are made indirect");
    });
    return made;
}

static void (*originalIndirect)(id, SEL, MTLPrimitiveType, id, NSUInteger);
static void drawIndirect(id self, SEL _cmd, MTLPrimitiveType type, id arguments, NSUInteger offset) {
    originalIndirect(self, _cmd, type, arguments, offset);
    object_setClass(self, indirectOnlyClass());
}
static void (*originalIndexedIndirect)(id, SEL, MTLPrimitiveType, MTLIndexType, id, NSUInteger, id, NSUInteger);
static void drawIndexedIndirect(id self, SEL _cmd, MTLPrimitiveType type, MTLIndexType indexType, id indexes, NSUInteger indexOffset, id arguments,
                                NSUInteger offset) {
    originalIndexedIndirect(self, _cmd, type, indexType, indexes, indexOffset, arguments, offset);
    object_setClass(self, indirectOnlyClass());
}
static void (*originalPatchesIndirect)(id, SEL, NSUInteger, id, NSUInteger, id, NSUInteger);
static void drawPatchesIndirect(id self, SEL _cmd, NSUInteger controlPoints, id patchIndexes, NSUInteger patchIndexOffset, id arguments, NSUInteger offset) {
    originalPatchesIndirect(self, _cmd, controlPoints, patchIndexes, patchIndexOffset, arguments, offset);
    object_setClass(self, indirectOnlyClass());
}
static void (*originalIndexedPatchesIndirect)(id, SEL, NSUInteger, id, NSUInteger, id, NSUInteger, id, NSUInteger);
static void drawIndexedPatchesIndirect(id self, SEL _cmd, NSUInteger controlPoints, id patchIndexes, NSUInteger patchIndexOffset, id indexes,
                                       NSUInteger indexOffset, id arguments, NSUInteger offset) {
    originalIndexedPatchesIndirect(self, _cmd, controlPoints, patchIndexes, patchIndexOffset, indexes, indexOffset, arguments, offset);
    object_setClass(self, indirectOnlyClass());
}

// generate3DStateVF: walks a vertex function's inputs while their bit is set in a 32-bit mask that it reads again for each, and with all
// 32 set it never stops: after input 31 it asks for bit 0 again. That bit is cleared once the walk is past the first two inputs, or bit 1 if
// there's an input 32 (31 attributes and both IDs, the most there can be), so that the walk takes it too. (s88)
enum { kInputMask = 0x3d99, kInputs = 0x3d9d };  // in the compiled vertex function
typedef struct __attribute__((packed)) { uint32_t attribute, columns, kind; uint8_t isInteger; } VertexInput;  // attribute and columns are -1 for IDs
static ptrdiff_t vertexStageOffset;
static __thread uint8_t *fullMask, bitToClear;  // of the function this thread's driver is walking
static __thread uint32_t firstAttribute;
static id (*originalAttribute)(id, SEL, NSUInteger);
static id attributeAtIndex(id self, SEL _cmd, NSUInteger index) {
    if (fullMask && index != firstAttribute) {
        *fullMask &= ~bitToClear;
        fullMask = NULL;
    }
    return originalAttribute(self, _cmd, index);
}
static BOOL (*originalVertexFetch)(id, SEL, void *);
static BOOL generateVertexFetch(id self, SEL _cmd, void *state) {
    uint8_t *stage = *(uint8_t **)((char *)(__bridge void *)self + vertexStageOffset), *function = stage ? *(uint8_t **)(stage + 8) : NULL;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;  // pipelines share compiled functions, also while another thread has bit 0 cleared
    uint32_t mask = 0;
    os_unfair_lock_lock(&lock);
    if (function) memcpy(&mask, function + kInputMask, sizeof mask);
    if (mask != UINT32_MAX) {
        os_unfair_lock_unlock(&lock);
        return originalVertexFetch(self, _cmd, state);
    }
    const VertexInput *inputs = (const VertexInput *)(function + kInputs);
    firstAttribute = inputs[0].attribute, bitToClear = inputs[32].columns ? 1 << 1 : 1 << 0;
    fullMask = function + kInputMask;
    BOOL generated = originalVertexFetch(self, _cmd, state);
    fullMask = NULL;
    memcpy(function + kInputMask, &mask, sizeof mask);
    os_unfair_lock_unlock(&lock);
    report("vertex function with 32 or 33 inputs");
    return generated;
}

void installIvyBridgeDraws(void) {
    if (originalIndirect || !isIvyBridgeDriver() || switchedOff("LEGACY_METAL_IVY_BRIDGE_DRAWS")) return;
    originalIndirect = (void *)replaceMethod(kEncoder, "drawPrimitives:indirectBuffer:indirectBufferOffset:", (IMP)drawIndirect);
    originalIndexedIndirect = (void *)replaceMethod(
        kEncoder, "drawIndexedPrimitives:indexType:indexBuffer:indexBufferOffset:indirectBuffer:indirectBufferOffset:", (IMP)drawIndexedIndirect);
    originalPatchesIndirect = (void *)replaceMethod(
        kEncoder, "drawPatches:patchIndexBuffer:patchIndexBufferOffset:indirectBuffer:indirectBufferOffset:", (IMP)drawPatchesIndirect);
    originalIndexedPatchesIndirect = (void *)replaceMethod(
        kEncoder, "drawIndexedPatches:patchIndexBuffer:patchIndexBufferOffset:controlPointIndexBuffer:controlPointIndexBufferOffset:indirectBuffer:"
                  "indirectBufferOffset:", (IMP)drawIndexedPatchesIndirect);
    Ivar vertexStage = class_getInstanceVariable(objc_getClass("MTLIGRenderPipelineState"), "mVS");
    if (!vertexStage) return;
    vertexStageOffset = ivar_getOffset(vertexStage);
    originalAttribute = (void *)replaceMethod("MTLVertexAttributeDescriptorArrayInternal", "objectAtIndexedSubscript:", (IMP)attributeAtIndex);
    originalVertexFetch = (void *)replaceMethod("MTLIGRenderPipelineState", "generate3DStateVF:", (IMP)generateVertexFetch);
}
