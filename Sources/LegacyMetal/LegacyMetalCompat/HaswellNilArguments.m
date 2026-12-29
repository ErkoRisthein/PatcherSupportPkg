// Nil buffers in argument buffers on Haswell: the driver's argument encoder reads a nil buffer's GPU address (Blender's Cycles
// encodes nil into the slots it doesn't use, and crashed). Such a slot is cleared instead, which is what it holds before anything
// is encoded. The encoder stores nil textures and samplers without looking into them. (s33) LEGACY_METAL_NIL_ARGUMENTS=0 turns it off.
#import "IntelDrivers.h"
#import <objc/message.h>

static const char kEncoder[] = "MTLIGEmulationIndirectArgumentEncoder";
typedef struct { uint64_t buffer, offset, gpuAddress; } BufferSlot;
static void (*driverSetBuffer)(id, SEL, id, NSUInteger, NSUInteger);
static void (*driverSetBuffers)(id, SEL, const __unsafe_unretained id *, const NSUInteger *, NSRange);
static Ivar destinationVariable, layoutVariable;

static void clearSlot(id encoder, NSUInteger index) {
    char *argumentBuffer = *(char **)((char *)(__bridge void *)encoder + ivar_getOffset(destinationVariable));
    id layout = object_getIvar(encoder, layoutVariable);
    if (!argumentBuffer || !layout) return;  // no argument buffer set: a real buffer would crash here too
    NSUInteger offset = ((NSUInteger (*)(id, SEL, NSUInteger))objc_msgSend)(layout, sel_registerName("offsetForBuffer:"), index);
    memset(argumentBuffer + offset, 0, sizeof(BufferSlot));
    report("nil buffer in argument buffer slot %lu", (unsigned long)index);
}

static void setBuffer(id encoder, SEL selector, id buffer, NSUInteger offset, NSUInteger index) {
    if (buffer) driverSetBuffer(encoder, selector, buffer, offset, index);
    else clearSlot(encoder, index);
}

static BOOL containsNil(const __unsafe_unretained id *buffers, NSUInteger count) {
    for (NSUInteger i = 0; i < count; i++)
        if (!buffers[i]) return YES;
    return NO;
}

static void setBuffers(id encoder, SEL selector, const __unsafe_unretained id *buffers, const NSUInteger *offsets, NSRange range) {
    if (!containsNil(buffers, range.length)) return driverSetBuffers(encoder, selector, buffers, offsets, range);
    for (NSUInteger i = 0; i < range.length; i++) setBuffer(encoder, @selector(setBuffer:offset:atIndex:), buffers[i], offsets[i], range.location + i);
}

static BOOL encoderIsAsExpected(void) {
    Class encoder = objc_getClass(kEncoder);
    destinationVariable = encoder ? class_getInstanceVariable(encoder, "_destination") : NULL;
    layoutVariable = encoder ? class_getInstanceVariable(encoder, "_emulationLayout") : NULL;
    return destinationVariable && layoutVariable && !strcmp(ivar_getTypeEncoding(destinationVariable), "*") &&
           ivar_getTypeEncoding(layoutVariable)[0] == '@' && definesMethod(kEncoder, "setBuffer:offset:atIndex:") &&
           definesMethod(kEncoder, "setBuffers:offsets:withRange:");
}

void installHaswellNilArguments(void) {
    if (driverSetBuffer || !isHaswellDriver() || switchedOff("LEGACY_METAL_NIL_ARGUMENTS")) return;
    if (!encoderIsAsExpected()) return report("%s isn't the known one", kEncoder);
    driverSetBuffer = (void *)replaceMethod(kEncoder, "setBuffer:offset:atIndex:", (IMP)setBuffer);
    driverSetBuffers = (void *)replaceMethod(kEncoder, "setBuffers:offsets:withRange:", (IMP)setBuffers);
}
