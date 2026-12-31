// The argument encoders Ivy Bridge's driver lacks. An argument buffer has its struct's C layout; a buffer, texture or sampler in
// it is a token (resource id << 32 | buffer offset) that IvyBridgeArgumentBindings.m turns into a binding at each draw.
#import "IvyBridgeArgumentBuffers.h"
#include <os/lock.h>

@interface _MTLIndirectArgumentBufferLayout : NSObject
- (void)setStructType:(MTLStructType *)structType withDevice:(id<MTLDevice>)device;
@end
@interface _MTLIndirectArgumentEncoder : NSObject
- (instancetype)initWithLayout:(id)layout device:(id<MTLDevice>)device;
@end

static uint32_t abSlotKind(MTLDataType t) {
    return t == MTLDataTypePointer ? kABPointer : t == MTLDataTypeTexture ? kABTexture : t == MTLDataTypeSampler ? kABSampler : kABConstant;
}

static NSUInteger abAlignUp(NSUInteger v, NSUInteger a) { return a > 1 ? (v + a - 1) / a * a : v; }
static void abSizeAlign(MTLDataType t, NSUInteger *size, NSUInteger *align) {
    NSUInteger s = 8, a = 8;  // pointers, textures, samplers and other handles
    switch (t) {
        case MTLDataTypeBool: case MTLDataTypeChar: case MTLDataTypeUChar: s = a = 1; break;
        case MTLDataTypeBool2: case MTLDataTypeChar2: case MTLDataTypeUChar2: case MTLDataTypeShort: case MTLDataTypeUShort:
        case MTLDataTypeHalf: s = a = 2; break;
        case MTLDataTypeBool3: case MTLDataTypeBool4: case MTLDataTypeChar3: case MTLDataTypeChar4: case MTLDataTypeUChar3:
        case MTLDataTypeUChar4: case MTLDataTypeShort2: case MTLDataTypeUShort2: case MTLDataTypeHalf2: case MTLDataTypeFloat:
        case MTLDataTypeInt: case MTLDataTypeUInt: s = a = 4; break;
        case MTLDataTypeShort3: case MTLDataTypeShort4: case MTLDataTypeUShort3: case MTLDataTypeUShort4: case MTLDataTypeHalf3:
        case MTLDataTypeHalf4: case MTLDataTypeFloat2: case MTLDataTypeInt2: case MTLDataTypeUInt2: case MTLDataTypeLong:
        case MTLDataTypeULong: s = a = 8; break;
        case MTLDataTypeFloat3: case MTLDataTypeFloat4: case MTLDataTypeInt3: case MTLDataTypeInt4: case MTLDataTypeUInt3:
        case MTLDataTypeUInt4: case MTLDataTypeLong2: case MTLDataTypeULong2: s = a = 16; break;
        case MTLDataTypeLong3: case MTLDataTypeLong4: case MTLDataTypeULong3: case MTLDataTypeULong4: s = a = 32; break;
        case MTLDataTypeFloat2x2: s = 16; a = 8; break;
        case MTLDataTypeFloat2x3: case MTLDataTypeFloat2x4: s = 32; a = 16; break;
        case MTLDataTypeFloat3x2: s = 24; a = 8; break;
        case MTLDataTypeFloat3x3: case MTLDataTypeFloat3x4: s = 48; a = 16; break;
        case MTLDataTypeFloat4x2: s = 32; a = 8; break;
        case MTLDataTypeFloat4x3: case MTLDataTypeFloat4x4: s = 64; a = 16; break;
        case MTLDataTypeHalf2x2: s = 8; a = 4; break;
        case MTLDataTypeHalf2x3: case MTLDataTypeHalf2x4: s = 16; a = 8; break;
        case MTLDataTypeHalf3x2: s = 12; a = 4; break;
        case MTLDataTypeHalf3x3: case MTLDataTypeHalf3x4: s = 24; a = 8; break;
        case MTLDataTypeHalf4x2: s = 16; a = 4; break;
        case MTLDataTypeHalf4x3: case MTLDataTypeHalf4x4: s = 32; a = 8; break;
        default: break;
    }
    *size = s;
    *align = a;
}

void abFlatten(MTLStructType *type, NSUInteger idBase, NSMutableData *slots, NSUInteger *outSize, NSUInteger *outAlign) {
    NSUInteger offset = 0, maxAlign = 1;
    for (MTLStructMember *m in type.members) {
        NSUInteger size, align, id = idBase + m.argumentIndex;
        if (m.dataType == MTLDataTypeStruct) {
            NSMutableData *inner = [NSMutableData data];
            abFlatten(m.structType, id, inner, &size, &align);
            offset = abAlignUp(offset, align);
            ABSlot *s = inner.mutableBytes;
            for (NSUInteger k = 0; k < inner.length / sizeof(ABSlot); k++) {
                s[k].offset += (uint32_t)offset;
                [slots appendBytes:&s[k] length:sizeof(ABSlot)];
            }
        } else if (m.dataType == MTLDataTypeArray) {
            MTLArrayType *array = m.arrayType;
            NSUInteger elementSize, elementAlign;
            if (array.elementType == MTLDataTypeStruct) {
                NSMutableData *ignored = [NSMutableData data];
                abFlatten(array.elementStructType, id, ignored, &elementSize, &elementAlign);
            } else
                abSizeAlign(array.elementType, &elementSize, &elementAlign);
            elementSize = abAlignUp(elementSize, elementAlign);
            offset = abAlignUp(offset, elementAlign);
            if (array.elementType != MTLDataTypeStruct)
                for (NSUInteger j = 0; j < array.arrayLength; j++) {
                    ABSlot s = {(uint32_t)(id + j * MAX(array.argumentIndexStride, (NSUInteger)1)), (uint32_t)(offset + j * elementSize),
                                abSlotKind(array.elementType)};
                    [slots appendBytes:&s length:sizeof s];
                }
            size = elementSize * array.arrayLength;
            align = elementAlign;
        } else {
            abSizeAlign(m.dataType, &size, &align);
            offset = abAlignUp(offset, align);
            ABSlot s = {(uint32_t)id, (uint32_t)offset, abSlotKind(m.dataType)};
            [slots appendBytes:&s length:sizeof s];
        }
        offset += size;
        maxAlign = MAX(maxAlign, align);
    }
    *outSize = abAlignUp(offset, maxAlign);
    *outAlign = maxAlign;
}

MTLStructType *abInnerArgumentBuffer(MTLStructType *type, NSUInteger memberId) {
    for (MTLStructMember *m in type.members) {
        MTLPointerType *pointer = m.dataType == MTLDataTypePointer && m.argumentIndex == memberId ? m.pointerType : nil;
        MTLStructMember *elements = m.dataType == MTLDataTypeStruct && m.structType.members.count == 1 ? m.structType.members.firstObject : nil;
        if (elements.dataType == MTLDataTypeArray && elements.arrayType.elementType == MTLDataTypePointer) {  // metal::array
            const NSUInteger first = m.argumentIndex + elements.argumentIndex, stride = MAX(elements.arrayType.argumentIndexStride, (NSUInteger)1);
            if (memberId >= first && (memberId - first) / stride < elements.arrayType.arrayLength) pointer = elements.arrayType.elementPointerType;
        }
        if (pointer) return pointer.elementIsArgumentBuffer ? pointer.elementStructType : nil;
    }
    return nil;
}

// Buffers, textures and samplers named by tokens: a weak table, so a token left behind by a freed one names nothing.
static os_unfair_lock resourcesLock = OS_UNFAIR_LOCK_INIT;
static NSPointerArray *resources;  // by id; 0 is none
static const void *kResourceIdKey = &kResourceIdKey;
static uint32_t idOf(id resource) {
    os_unfair_lock_lock(&resourcesLock);
    NSNumber *known = objc_getAssociatedObject(resource, kResourceIdKey);
    if (!known) {
        if (!resources) {
            resources = [NSPointerArray weakObjectsPointerArray];
            [resources addPointer:NULL];
        }
        known = @(resources.count);
        [resources addPointer:(__bridge void *)resource];
        objc_setAssociatedObject(resource, kResourceIdKey, known, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    os_unfair_lock_unlock(&resourcesLock);
    return known.unsignedIntValue;
}
static uint64_t tokenFor(id resource, NSUInteger offset) { return resource ? (uint64_t)idOf(resource) << 32 | (uint32_t)offset : 0; }
id abResourceForToken(uint64_t token) {
    uint32_t i = (uint32_t)(token >> 32);
    os_unfair_lock_lock(&resourcesLock);
    id resource = i && i < resources.count ? (__bridge id)[resources pointerAtIndex:i] : nil;
    os_unfair_lock_unlock(&resourcesLock);
    return resource;
}

NAMED_FOR_DRIVER("IvyBridgeArgumentLayout")
@interface IvyBridgeArgumentLayout : _MTLIndirectArgumentBufferLayout {
  @public
    MTLStructType *type;
    NSData *slots;
    NSUInteger size, align;
}
@end
@implementation IvyBridgeArgumentLayout
- (void)setStructType:(MTLStructType *)structType withDevice:(id<MTLDevice>)device {
    [super setStructType:structType withDevice:device];
    NSMutableData *flat = [NSMutableData data];
    NSUInteger s = 0, a = 1;
    abFlatten(structType, 0, flat, &s, &a);
    type = structType;
    slots = flat;
    size = MAX(s, (NSUInteger)8);
    align = MAX(a, (NSUInteger)8);
}
- (NSUInteger)encodedLength { return size; }
- (NSUInteger)alignment { return align; }
- (BOOL)bufferLayoutMatchesFrontEndLayout { return YES; }
- (const ABSlot *)slotForId:(NSUInteger)i kind:(uint32_t)kind {
    const ABSlot *s = slots.bytes;
    for (NSUInteger k = 0; k < slots.length / sizeof(ABSlot); k++)
        if (s[k].id == i && s[k].kind == kind) return &s[k];
    return NULL;
}
- (NSUInteger)constantOffsetAtIndex:(NSUInteger)i {
    const ABSlot *s = [self slotForId:i kind:kABConstant];
    return s ? s->offset : NSNotFound;
}
@end

static id newEncoderForStruct(id<MTLDevice> device, MTLStructType *type) NS_RETURNS_RETAINED;

NAMED_FOR_DRIVER("IvyBridgeArgumentEncoder")
@interface IvyBridgeArgumentEncoder : _MTLIndirectArgumentEncoder {
    IvyBridgeArgumentLayout *argumentLayout;
    id<MTLBuffer> argumentBuffer;
    NSUInteger argumentOffset;
}
@end
@implementation IvyBridgeArgumentEncoder
- (instancetype)initWithLayout:(id)layout device:(id<MTLDevice>)device {
    if ((self = [super initWithLayout:layout device:device])) argumentLayout = layout;
    return self;
}
- (NSUInteger)encodedLength { return argumentLayout->size; }
- (NSUInteger)alignment { return argumentLayout->align; }
- (void)setArgumentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset {
    argumentBuffer = buffer;
    argumentOffset = offset;
}
- (void)setArgumentBuffer:(id<MTLBuffer>)buffer startOffset:(NSUInteger)start arrayElement:(NSUInteger)element {
    argumentBuffer = buffer;
    argumentOffset = start + element * abAlignUp(argumentLayout->size, argumentLayout->align);
}
- (void)writeToken:(uint64_t)token kind:(uint32_t)kind atIndex:(NSUInteger)index {
    const ABSlot *s = [argumentLayout slotForId:index kind:kind];
    uint8_t *p = argumentBuffer.contents;
    if (!s || !p || argumentOffset + s->offset + 8 > argumentBuffer.length) return;
    memcpy(p + argumentOffset + s->offset, &token, sizeof token);
}
- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    [self writeToken:tokenFor(buffer, offset) kind:kABPointer atIndex:index];
}
- (void)setBuffers:(const id<MTLBuffer> __unsafe_unretained[])buffers offsets:(const NSUInteger[])offsets withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++) [self setBuffer:buffers[i] offset:offsets[i] atIndex:range.location + i];
}
- (void *)constantDataAtIndex:(NSUInteger)index {
    const ABSlot *s = [argumentLayout slotForId:index kind:kABConstant];
    uint8_t *p = argumentBuffer.contents;
    return s && p && argumentOffset + s->offset < argumentBuffer.length ? p + argumentOffset + s->offset : NULL;
}
- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    [self writeToken:tokenFor(texture, 0) kind:kABTexture atIndex:index];
}
- (void)setTextures:(const id<MTLTexture> __unsafe_unretained[])textures withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++) [self setTexture:textures[i] atIndex:range.location + i];
}
- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    [self writeToken:tokenFor(sampler, 0) kind:kABSampler atIndex:index];
}
- (void)setSamplerStates:(const id<MTLSamplerState> __unsafe_unretained[])samplers withRange:(NSRange)range {
    for (NSUInteger i = 0; i < range.length; i++) [self setSamplerState:samplers[i] atIndex:range.location + i];
}
- (id<MTLArgumentEncoder>)newArgumentEncoderForBufferAtIndex:(NSUInteger)index {
    MTLStructType *inner = abInnerArgumentBuffer(argumentLayout->type, index);
    return inner ? newEncoderForStruct([(id<MTLArgumentEncoder>)self device], inner) : nil;
}
@end

static id newLayout(id self, SEL _cmd, MTLStructType *type) NS_RETURNS_RETAINED;
static id newLayout(id self, SEL _cmd, MTLStructType *type) {
    IvyBridgeArgumentLayout *layout = [[IvyBridgeArgumentLayout alloc] init];
    [layout setStructType:type withDevice:self];
    return layout;
}
static id newEncoder(id self, SEL _cmd, id layout) NS_RETURNS_RETAINED;
static id newEncoder(id self, SEL _cmd, id layout) {
    return [layout isKindOfClass:[IvyBridgeArgumentLayout class]] ? [[IvyBridgeArgumentEncoder alloc] initWithLayout:layout device:self] : nil;
}
static id newEncoderForStruct(id<MTLDevice> device, MTLStructType *type) {
    return [[IvyBridgeArgumentEncoder alloc] initWithLayout:newLayout(device, NULL, type) device:device];
}

void installIvyBridgeArgumentEncoders(Class device) {
    class_addMethod(device, sel_registerName("newIndirectArgumentBufferLayoutWithStructType:"), (IMP)newLayout, "@@:@");
    class_addMethod(device, sel_registerName("newArgumentEncoderWithLayout:"), (IMP)newEncoder, "@@:@");
}
