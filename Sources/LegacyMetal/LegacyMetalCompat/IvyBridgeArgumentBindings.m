// Argument buffers on Ivy Bridge, whose driver has no runtime for them. (s14, s60, s61, s86, s95)
//
// The Intel adapter (../IntelAdapter) makes each buffer, texture and sampler an argument buffer refers to a hidden parameter of the
// function: buffers at free indices counted down from 30 (vertex functions keep 0-16), textures from 30, samplers from 15, in order
// of argument buffer index and id. Arrays of textures and samplers come after them, each at free indices in a row. Here each pipeline works the same indices out from its reflection, and each draw or dispatch binds
// what the tokens in the argument buffers name (IvyBridgeArgumentEncoder.m) there and puts back what the app had bound.
// Not covered: nested argument buffers. LEGACY_METAL_ARGUMENT_BUFFERS=0 turns it off.
#import "IvyBridgeArgumentBuffers.h"
#import "IntelDrivers.h"
#include <objc/message.h>
#include <stdatomic.h>

typedef struct { uint8_t stage, argument, hidden, kind; uint32_t offset; } ABBinding;  // stage: 0 vertex, 1 fragment, 2 compute

// A vertex descriptor's buffer in a pipeline's reflection ("vertexBuffer.<n>"; a shader's names have no dot): the adapter
// compiles the function without the vertex descriptor, so its indices don't count as used there
static BOOL abIsVertexDescriptorBuffer(MTLArgument *argument) {
    return argument.type == MTLArgumentTypeBuffer && [argument.name hasPrefix:@"vertexBuffer."];
}

typedef struct { NSUInteger kind, buffer, id, offset, count; } ABMember;  // count: of an array of textures or samplers, 0 if it isn't one
static void abSortMembers(NSMutableData *members) {  // by argument buffer index and id
    qsort_b(members.mutableBytes, members.length / sizeof(ABMember), sizeof(ABMember), ^int(const void *x, const void *y) {
        const ABMember *a = x, *b = y;
        if (a->buffer != b->buffer) return a->buffer < b->buffer ? -1 : 1;
        return a->id < b->id ? -1 : a->id > b->id;
    });
}
static const ABSlot *abSlotOf(NSData *slots, NSUInteger memberId, NSUInteger kind) {
    const ABSlot *s = slots.bytes;
    for (NSUInteger k = 0; k < slots.length / sizeof(ABSlot); k++)
        if (s[k].id == memberId && s[k].kind == kind) return &s[k];
    return NULL;
}
// The highest free indices in a row for an array, from *next down, which then stands below them; -1 if there are none
static int abPlaceForArray(const BOOL *used, int *next, NSUInteger count) {
    NSUInteger free = 0;
    for (int n = *next; n >= 0; n--) {
        free = used[n] ? 0 : free + 1;
        if (free == count) return *next = n - 1, n;
    }
    return -1;
}

// The adapter's hidden indices for one stage, from its reflection arguments: buffers counted down from 30 (17 the
// lowest in a vertex function), textures from 30 and samplers from 15, over the indices the function uses.
static void abStageBindings(NSArray<MTLArgument *> *arguments, uint8_t stage, NSMutableData *out) {
    BOOL used[4][31] = {{NO}};  // by kAB* kind
    NSMutableData *pointers = [NSMutableData data], *arrays = [NSMutableData data];
    for (MTLArgument *a in arguments) {
        int kind = a.type == MTLArgumentTypeBuffer ? kABPointer : a.type == MTLArgumentTypeTexture ? kABTexture
                   : a.type == MTLArgumentTypeSampler ? kABSampler : kABConstant;
        if (kind == kABConstant || abIsVertexDescriptorBuffer(a)) continue;
        for (NSUInteger k = 0; k < MAX(a.arrayLength, (NSUInteger)1); k++)
            if (a.index + k < 31) used[kind][a.index + k] = YES;
        MTLStructType *type = kind == kABPointer ? a.bufferStructType : nil;
        if (!type || a.index >= 31) continue;
        // the members the adapter rewrites: pointers, metal::array structs of pointers, and textures and samplers
        NSMutableIndexSet *ids = [NSMutableIndexSet indexSet], *handles = [NSMutableIndexSet indexSet];
        NSMutableArray<MTLStructMember *> *handleArrays = [NSMutableArray array];
        for (MTLStructMember *m in type.members) {
            if (m.dataType == MTLDataTypePointer) [ids addIndex:m.argumentIndex];
            if (m.dataType == MTLDataTypeTexture || m.dataType == MTLDataTypeSampler) [handles addIndex:m.argumentIndex];
            if (m.dataType == MTLDataTypeArray && (m.arrayType.elementType == MTLDataTypeTexture || m.arrayType.elementType == MTLDataTypeSampler))
                [handleArrays addObject:m];
            if (m.dataType != MTLDataTypeStruct || m.structType.members.count != 1) continue;
            MTLStructMember *inner = m.structType.members.firstObject;
            if (inner.dataType != MTLDataTypeArray || inner.arrayType.elementType != MTLDataTypePointer) continue;
            for (NSUInteger j = 0; j < inner.arrayType.arrayLength; j++)
                [ids addIndex:m.argumentIndex + inner.argumentIndex + j * MAX(inner.arrayType.argumentIndexStride, (NSUInteger)1)];
        }
        if (!ids.count && !handles.count && !handleArrays.count) continue;
        NSMutableData *flat = [NSMutableData data];
        NSUInteger size, align;
        abFlatten(type, 0, flat, &size, &align);
        const ABSlot *s = flat.bytes;
        for (NSUInteger k = 0; k < flat.length / sizeof(ABSlot); k++)
            if ((s[k].kind == kABPointer && [ids containsIndex:s[k].id]) ||
                ((s[k].kind == kABTexture || s[k].kind == kABSampler) && [handles containsIndex:s[k].id])) {
                ABMember p = {s[k].kind, a.index, s[k].id, s[k].offset, 0};
                [pointers appendBytes:&p length:sizeof p];
            }
        for (MTLStructMember *m in handleArrays) {
            const NSUInteger handle = m.arrayType.elementType == MTLDataTypeTexture ? kABTexture : kABSampler;
            const ABSlot *first = abSlotOf(flat, m.argumentIndex, handle);
            if (!first) continue;
            ABMember array = {handle, a.index, m.argumentIndex, first->offset, m.arrayType.arrayLength};
            [arrays appendBytes:&array length:sizeof array];
        }
    }
    abSortMembers(pointers);
    abSortMembers(arrays);
    const ABMember *p = pointers.bytes;
    int next[4] = {0, 30, 30, 15}, lowest[4] = {0, stage == 0 ? 17 : 0, 0, 0};
    NSMutableData *bindings = [NSMutableData data];
    for (NSUInteger k = 0; k < pointers.length / sizeof(ABMember); k++) {
        NSUInteger kind = p[k].kind;
        while (next[kind] >= lowest[kind] && used[kind][next[kind]]) next[kind]--;
        if (next[kind] < lowest[kind]) return;  // the adapter left this function alone
        ABBinding b = {stage, (uint8_t)p[k].buffer, (uint8_t)next[kind]--, (uint8_t)kind, (uint32_t)p[k].offset};
        [bindings appendBytes:&b length:sizeof b];
    }
    const ABMember *array = arrays.bytes;
    for (NSUInteger k = 0; k < arrays.length / sizeof(ABMember); k++) {
        const int first = abPlaceForArray(used[array[k].kind], &next[array[k].kind], array[k].count);
        for (NSUInteger j = 0; first >= 0 && j < array[k].count; j++) {
            ABBinding b = {stage, (uint8_t)array[k].buffer, (uint8_t)(first + j), (uint8_t)array[k].kind, (uint32_t)(array[k].offset + j * sizeof(uint64_t))};
            [bindings appendBytes:&b length:sizeof b];
        }
    }
    [out appendData:bindings];
}

static const void *kABBindingsKey = &kABBindingsKey, *kABCubeSplitsKey = &kABCubeSplitsKey;
static void abAttach(id pipeline, NSArray *vertex, NSArray *fragment, NSArray *compute) {
    if (!pipeline) return;
    NSMutableData *bindings = [NSMutableData data];
    abStageBindings(vertex, 0, bindings);
    abStageBindings(fragment, 1, bindings);
    abStageBindings(compute, 2, bindings);
    if (compute && !objc_getAssociatedObject(pipeline, kABCubeSplitsKey))  // the driver makes some pipelines through another of these methods
        objc_setAssociatedObject(pipeline, kABCubeSplitsKey, splitCubes(pipeline), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!bindings.length) return;
    objc_setAssociatedObject(pipeline, kABBindingsKey, bindings, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    report("pipeline with %lu argument-buffer pointer(s)/handle(s) bound at hidden indices",
           (unsigned long)(bindings.length / sizeof(ABBinding)));
}

static Class ivyBridgeDevice;
static BOOL isIvyBridge(id device) { return [device isKindOfClass:ivyBridgeDevice]; }
static const MTLPipelineOption kABReflection = MTLPipelineOptionArgumentInfo | MTLPipelineOptionBufferTypeInfo;

// MoltenVK fills the vertex descriptor's buffers from index 30 down, where the adapter puts its hidden buffers too, as it doesn't
// see the descriptor (Godot's Mobile renderer drew nothing). A pipeline whose vertex descriptor uses a hidden index is made again
// with that layout at a free index, and each draw binds the app's vertex buffer there too, then puts back what was there. (s95)
enum { kABBufferSlots = 31 };
typedef struct { uint8_t from, to; } ABVertexMove;
static const void *kABVertexMovesKey = &kABVertexMovesKey;

static NSIndexSet *abHiddenVertexBuffers(NSArray<MTLArgument *> *vertexArguments) {
    NSMutableData *bindings = [NSMutableData data];
    abStageBindings(vertexArguments, 0, bindings);
    NSMutableIndexSet *hidden = [NSMutableIndexSet indexSet];
    const ABBinding *b = bindings.bytes;
    for (NSUInteger k = 0; k < bindings.length / sizeof(ABBinding); k++)
        if (b[k].kind == kABPointer) [hidden addIndex:b[k].hidden];
    return hidden;
}
static NSIndexSet *abBufferArguments(NSArray<MTLArgument *> *arguments) {
    NSMutableIndexSet *indices = [NSMutableIndexSet indexSet];
    for (MTLArgument *a in arguments)
        if (a.type == MTLArgumentTypeBuffer && !abIsVertexDescriptorBuffer(a))
            [indices addIndexesInRange:NSMakeRange(a.index, MAX(a.arrayLength, (NSUInteger)1))];
    return indices;
}
static NSIndexSet *abVertexLayoutsInUse(MTLVertexDescriptor *vertexDescriptor) {
    NSMutableIndexSet *layouts = [NSMutableIndexSet indexSet];
    for (NSUInteger a = 0; a < kABBufferSlots; a++) {
        MTLVertexAttributeDescriptor *attribute = vertexDescriptor.attributes[a];
        if (attribute.format != MTLVertexFormatInvalid && attribute.bufferIndex < kABBufferSlots) [layouts addIndex:attribute.bufferIndex];
    }
    return layouts;
}
static BOOL abSharesAnIndex(NSIndexSet *a, NSIndexSet *b) {
    for (NSUInteger i = a.firstIndex; i != NSNotFound; i = [a indexGreaterThanIndex:i])
        if ([b containsIndex:i]) return YES;
    return NO;
}
static NSUInteger abFreeBufferIndex(NSIndexSet *taken) {
    for (NSUInteger i = kABBufferSlots; i-- > 0;)
        if (![taken containsIndex:i]) return i;
    return NSNotFound;
}

// The descriptor with each vertex layout at a hidden index moved to a free index (the moves in *moves), or nil
static MTLRenderPipelineDescriptor *abWithVertexLayoutsMoved(MTLRenderPipelineDescriptor *d, NSArray<MTLArgument *> *vertexArguments,
                                                            NSData **moves) {
    MTLVertexDescriptor *vertexDescriptor = d.vertexDescriptor;
    if (!vertexDescriptor) return nil;
    NSIndexSet *hidden = abHiddenVertexBuffers(vertexArguments), *layouts = abVertexLayoutsInUse(vertexDescriptor);
    if (!abSharesAnIndex(layouts, hidden)) return nil;
    NSMutableIndexSet *taken = [abBufferArguments(vertexArguments) mutableCopy];
    [taken addIndexes:hidden];
    [taken addIndexes:layouts];
    MTLVertexDescriptor *moved = [vertexDescriptor copy];
    NSMutableData *table = [NSMutableData data];
    for (NSUInteger from = 0; from < kABBufferSlots; from++) {
        if (![layouts containsIndex:from] || ![hidden containsIndex:from]) continue;
        NSUInteger to = abFreeBufferIndex(taken);
        if (to == NSNotFound) return nil;
        [taken addIndex:to];
        moved.layouts[to] = vertexDescriptor.layouts[from];
        moved.layouts[from] = nil;
        for (NSUInteger a = 0; a < kABBufferSlots; a++)
            if (moved.attributes[a].format != MTLVertexFormatInvalid && vertexDescriptor.attributes[a].bufferIndex == from)
                moved.attributes[a].bufferIndex = to;
        ABVertexMove move = {(uint8_t)from, (uint8_t)to};
        [table appendBytes:&move length:sizeof move];
    }
    MTLRenderPipelineDescriptor *descriptor = [d copy];
    descriptor.vertexDescriptor = moved;
    *moves = table;
    return descriptor;
}

typedef id (*ABReflMsgIMP)(id, SEL, id, MTLPipelineOption, id *, NSError **) NS_RETURNS_RETAINED;  // the reflection variants, by message
typedef id (*ABRenderReflIMP)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, MTLAutoreleasedRenderPipelineReflection *, NSError **) NS_RETURNS_RETAINED;
typedef void (*ABRenderOptAsyncIMP)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, MTLNewRenderPipelineStateWithReflectionCompletionHandler);
typedef id (*ABComputeFnReflIMP)(id, SEL, id<MTLFunction>, MTLPipelineOption, MTLAutoreleasedComputePipelineReflection *, NSError **) NS_RETURNS_RETAINED;
typedef id (*ABComputeDescReflIMP)(id, SEL, MTLComputePipelineDescriptor *, MTLPipelineOption, MTLAutoreleasedComputePipelineReflection *, NSError **) NS_RETURNS_RETAINED;
typedef void (*ABComputeFnOptAsyncIMP)(id, SEL, id<MTLFunction>, MTLPipelineOption, MTLNewComputePipelineStateWithReflectionCompletionHandler);
typedef void (*ABComputeDescOptAsyncIMP)(id, SEL, MTLComputePipelineDescriptor *, MTLPipelineOption, MTLNewComputePipelineStateWithReflectionCompletionHandler);
static ABRenderReflIMP abOrigRenderRefl;
static ABRenderOptAsyncIMP abOrigRenderOptAsync;
static ABComputeFnReflIMP abOrigComputeFnRefl;
static ABComputeDescReflIMP abOrigComputeDescRefl;
static ABComputeFnOptAsyncIMP abOrigComputeFnOptAsync;
static ABComputeDescOptAsyncIMP abOrigComputeDescOptAsync;

// Attaches the hidden bindings, after making the pipeline again if vertex layouts move (if that fails, the first)
static id abFinishRenderPipeline(id device, MTLRenderPipelineDescriptor *d, MTLPipelineOption options, id pipeline,
                                 MTLRenderPipelineReflection *__strong *reflection, NSError *__strong *error) NS_RETURNS_RETAINED;
static id abFinishRenderPipeline(id device, MTLRenderPipelineDescriptor *d, MTLPipelineOption options, id pipeline,
                                 MTLRenderPipelineReflection *__strong *reflection, NSError *__strong *error) {
    NSData *moves = nil;
    MTLRenderPipelineDescriptor *moved = pipeline ? abWithVertexLayoutsMoved(d, (*reflection).vertexArguments, &moves) : nil;
    if (moved) {
        MTLAutoreleasedRenderPipelineReflection again = nil;
        NSError *failure = nil;
        id remade = abOrigRenderRefl(device, @selector(newRenderPipelineStateWithDescriptor:options:reflection:error:), moved,
                                     options | kABReflection, &again, &failure);
        if (remade) pipeline = remade, *reflection = again, *error = failure;
        else moves = nil;
        report("vertex buffers at hidden indices: %lu moved%s", (unsigned long)(moves.length / sizeof(ABVertexMove)),
               remade ? "" : ", but the pipeline failed: kept as it was");
    }
    abAttach(pipeline, (*reflection).vertexArguments, (*reflection).fragmentArguments, nil);
    if (moves) objc_setAssociatedObject(pipeline, kABVertexMovesKey, moves, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return pipeline;
}

static id abRenderRefl(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, MTLPipelineOption options,
                       MTLAutoreleasedRenderPipelineReflection *reflection, NSError **error) NS_RETURNS_RETAINED;
static id abRenderRefl(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, MTLPipelineOption options,
                       MTLAutoreleasedRenderPipelineReflection *reflection, NSError **error) {
    if (!isIvyBridge(self)) return abOrigRenderRefl(self, _cmd, d, options, reflection, error);
    MTLRenderPipelineReflection *r = nil;
    NSError *failure = nil;
    id pipeline = abOrigRenderRefl(self, _cmd, d, options | kABReflection, &r, &failure);
    if (!pipeline)
        report("render pipeline failed (vertex %s, fragment %s): %.600s", d.vertexFunction.name.UTF8String ?: "-",
               d.fragmentFunction.name.UTF8String ?: "-", failure.localizedDescription.UTF8String ?: "?");
    pipeline = abFinishRenderPipeline(self, d, options, pipeline, &r, &failure);
    if (error) *error = failure;
    if (reflection) *reflection = r;
    return pipeline;
}
static id abRender(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, NSError **error) NS_RETURNS_RETAINED;
static id abRender(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, NSError **error) {
    return ((ABReflMsgIMP)objc_msgSend)(
        self, sel_registerName("newRenderPipelineStateWithDescriptor:options:reflection:error:"), d, MTLPipelineOptionNone, NULL, error);
}
static void abRenderOptAsync(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, MTLPipelineOption options,
                             MTLNewRenderPipelineStateWithReflectionCompletionHandler handler) {
    if (!isIvyBridge(self)) return abOrigRenderOptAsync(self, _cmd, d, options, handler);
    abOrigRenderOptAsync(self, _cmd, d, options | kABReflection, ^(id<MTLRenderPipelineState> p, MTLRenderPipelineReflection *r, NSError *e) {
        MTLRenderPipelineReflection *reflection = r;
        NSError *failure = e;
        id pipeline = abFinishRenderPipeline(self, d, options, p, &reflection, &failure);
        handler(pipeline, reflection, failure);
    });
}
static void abRenderAsync(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, MTLNewRenderPipelineStateCompletionHandler handler) {
    ((void (*)(id, SEL, id, MTLPipelineOption, id))objc_msgSend)(
        self, sel_registerName("newRenderPipelineStateWithDescriptor:options:completionHandler:"), d, MTLPipelineOptionNone,
        ^(id<MTLRenderPipelineState> p, MTLRenderPipelineReflection *r, NSError *e) { handler(p, e); });
}
static id abComputeFnRefl(id self, SEL _cmd, id<MTLFunction> f, MTLPipelineOption options,
                          MTLAutoreleasedComputePipelineReflection *reflection, NSError **error) NS_RETURNS_RETAINED;
static id abComputeFnRefl(id self, SEL _cmd, id<MTLFunction> f, MTLPipelineOption options,
                          MTLAutoreleasedComputePipelineReflection *reflection, NSError **error) {
    if (!isIvyBridge(self)) return abOrigComputeFnRefl(self, _cmd, f, options, reflection, error);
    MTLAutoreleasedComputePipelineReflection r = nil;
    id pipeline = abOrigComputeFnRefl(self, _cmd, f, options | kABReflection, &r, error);
    abAttach(pipeline, nil, nil, r.arguments);
    if (reflection) *reflection = r;
    return pipeline;
}
static id abComputeFn(id self, SEL _cmd, id<MTLFunction> f, NSError **error) NS_RETURNS_RETAINED;
static id abComputeFn(id self, SEL _cmd, id<MTLFunction> f, NSError **error) {
    return ((ABReflMsgIMP)objc_msgSend)(
        self, sel_registerName("newComputePipelineStateWithFunction:options:reflection:error:"), f, MTLPipelineOptionNone, NULL, error);
}
static id abComputeDescRefl(id self, SEL _cmd, MTLComputePipelineDescriptor *d, MTLPipelineOption options,
                            MTLAutoreleasedComputePipelineReflection *reflection, NSError **error) NS_RETURNS_RETAINED;
static id abComputeDescRefl(id self, SEL _cmd, MTLComputePipelineDescriptor *d, MTLPipelineOption options,
                            MTLAutoreleasedComputePipelineReflection *reflection, NSError **error) {
    if (!isIvyBridge(self)) return abOrigComputeDescRefl(self, _cmd, d, options, reflection, error);
    MTLAutoreleasedComputePipelineReflection r = nil;
    id pipeline = abOrigComputeDescRefl(self, _cmd, d, options | kABReflection, &r, error);
    abAttach(pipeline, nil, nil, r.arguments);
    if (reflection) *reflection = r;
    return pipeline;
}
static void abComputeFnOptAsync(id self, SEL _cmd, id<MTLFunction> f, MTLPipelineOption options,
                                MTLNewComputePipelineStateWithReflectionCompletionHandler handler) {
    if (!isIvyBridge(self)) return abOrigComputeFnOptAsync(self, _cmd, f, options, handler);
    abOrigComputeFnOptAsync(self, _cmd, f, options | kABReflection, ^(id<MTLComputePipelineState> p, MTLComputePipelineReflection *r, NSError *e) {
        abAttach(p, nil, nil, r.arguments);
        handler(p, r, e);
    });
}
static void abComputeFnAsync(id self, SEL _cmd, id<MTLFunction> f, MTLNewComputePipelineStateCompletionHandler handler) {
    ((void (*)(id, SEL, id, MTLPipelineOption, id))objc_msgSend)(
        self, sel_registerName("newComputePipelineStateWithFunction:options:completionHandler:"), f, MTLPipelineOptionNone,
        ^(id<MTLComputePipelineState> p, MTLComputePipelineReflection *r, NSError *e) { handler(p, e); });
}
static void abComputeDescOptAsync(id self, SEL _cmd, MTLComputePipelineDescriptor *d, MTLPipelineOption options,
                                  MTLNewComputePipelineStateWithReflectionCompletionHandler handler) {
    if (!isIvyBridge(self)) return abOrigComputeDescOptAsync(self, _cmd, d, options, handler);
    abOrigComputeDescOptAsync(self, _cmd, d, options | kABReflection, ^(id<MTLComputePipelineState> p, MTLComputePipelineReflection *r, NSError *e) {
        abAttach(p, nil, nil, r.arguments);
        handler(p, r, e);
    });
}

typedef struct { void *data; NSUInteger length, room; } ABBytes;  // a copy of what setBytes got; length 0: nothing
static _Atomic uint64_t abEncodersGone;

// What an encoder has bound, per stage (0 vertex, 1 fragment, 2 compute), and its pipeline's hidden bindings.
NAMED_FOR_DRIVER("IvyBridgeBoundResources")
@interface IvyBridgeBoundResources : NSObject {
  @public
    __strong id buffers[3][31];
    NSUInteger offsets[3][31];
    ABBytes bytes[3][31];
    __strong id textures[3][31], samplers[3][16];
    float lodMin[3][16], lodMax[3][16];
    BOOL clamped[3][16];
    __strong id pipeline;
    __strong NSData *bindings;
    __strong NSData *vertexMoves;
    __strong NSData *cubeSplits;  // of kernels: IvyBridgeCubeViews.m
}
@end
@implementation IvyBridgeBoundResources
- (void)dealloc {  // when its encoder goes, before the encoder's memory is free: a new encoder can get that address, so all threads forget theirs
    atomic_fetch_add_explicit(&abEncodersGone, 1, memory_order_relaxed);
    for (int stage = 0; stage < 3; stage++)
        for (int index = 0; index < 31; index++) free(bytes[stage][index].data);
}
@end
// Not retained for the length of a call, which would take longer than the rest of it
typedef __unsafe_unretained id Encoder;
typedef __unsafe_unretained IvyBridgeBoundResources *Bound;
static const void *kABStateKey = &kABStateKey;

// Every setter and draw asks for its encoder's state, and an associated object takes longer to find than the driver needs for a draw:
// each thread remembers its last encoder.
static __thread struct { const void *encoder, *state; uint64_t gone; } abLast;

static __attribute__((noinline)) void abFindState(id encoder, uint64_t gone) {
    IvyBridgeBoundResources *s = objc_getAssociatedObject(encoder, kABStateKey);
    if (!s) {
        s = [IvyBridgeBoundResources new];
        objc_setAssociatedObject(encoder, kABStateKey, s, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    abLast.encoder = (__bridge const void *)encoder;
    abLast.state = (__bridge const void *)s;
    abLast.gone = gone;
}
static inline Bound abState(Encoder encoder) {
    const uint64_t gone = atomic_load_explicit(&abEncodersGone, memory_order_relaxed);
    if (abLast.encoder != (__bridge const void *)encoder || abLast.gone != gone) abFindState(encoder, gone);
    return (__bridge Bound)abLast.state;
}

typedef void (*ABSetBufferIMP)(id, SEL, id, NSUInteger, NSUInteger);
typedef void (*ABSetOffsetIMP)(id, SEL, NSUInteger, NSUInteger);
typedef void (*ABSetBuffersIMP)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange);
typedef void (*ABSetBytesIMP)(id, SEL, const void *, NSUInteger, NSUInteger);
typedef void (*ABSetPipelineIMP)(id, SEL, id);
static ABSetBufferIMP abOrigSetBuffer[3];
static ABSetOffsetIMP abOrigSetOffset[3];
static ABSetBuffersIMP abOrigSetBuffers[3];
static ABSetBytesIMP abOrigSetBytes[3];
static ABSetPipelineIMP abOrigSetRenderPipeline, abOrigSetComputePipeline;
static SEL abSetBufferSel[3], abSetBytesSel[3];

static void abRecordBuffer(Encoder encoder, int stage, id buffer, NSUInteger offset, NSUInteger index) {
    if (index >= 31) return;
    Bound s = abState(encoder);
    s->buffers[stage][index] = buffer;
    s->offsets[stage][index] = offset;
    s->bytes[stage][index].length = 0;
}
static void abRecordBytes(Encoder encoder, int stage, const void *data, NSUInteger length, NSUInteger index) {
    if (index >= 31) return;
    Bound s = abState(encoder);
    ABBytes *bytes = &s->bytes[stage][index];
    s->buffers[stage][index] = nil;
    bytes->length = 0;
    if (!data || length > 4096) return;
    if (length > bytes->room) {
        free(bytes->data);
        bytes->data = malloc(length);
        bytes->room = bytes->data ? length : 0;
        if (!bytes->data) return;
    }
    memcpy(bytes->data, data, length);
    bytes->length = length;
}
static void abBindBytes(id encoder, int stage, ABBytes bytes, NSUInteger index) {
    abOrigSetBytes[stage](encoder, abSetBytesSel[stage], bytes.data, bytes.length, index);
}
#define AB_STAGE_HOOKS(name, stage)                                                                                      \
    static void abSetBuffer##name(Encoder self, SEL _cmd, id buffer, NSUInteger offset, NSUInteger index) {              \
        abRecordBuffer(self, stage, buffer, offset, index);                                                              \
        abOrigSetBuffer[stage](self, _cmd, buffer, offset, index);                                                       \
    }                                                                                                                    \
    static void abSetOffset##name(Encoder self, SEL _cmd, NSUInteger offset, NSUInteger index) {                         \
        if (index < 31) abState(self)->offsets[stage][index] = offset;                                                   \
        abOrigSetOffset[stage](self, _cmd, offset, index);                                                               \
    }                                                                                                                    \
    static void abSetBuffers##name(Encoder self, SEL _cmd, const id __unsafe_unretained *buffers, const NSUInteger *offsets, \
                                   NSRange range) {                                                                      \
        for (NSUInteger i = 0; i < range.length; i++) abRecordBuffer(self, stage, buffers[i], offsets[i], range.location + i); \
        abOrigSetBuffers[stage](self, _cmd, buffers, offsets, range);                                                    \
    }                                                                                                                    \
    static void abSetBytes##name(Encoder self, SEL _cmd, const void *bytes, NSUInteger length, NSUInteger index) {       \
        abRecordBytes(self, stage, bytes, length, index);                                                                \
        abOrigSetBytes[stage](self, _cmd, bytes, length, index);                                                         \
    }
AB_STAGE_HOOKS(Vertex, 0)
AB_STAGE_HOOKS(Fragment, 1)
AB_STAGE_HOOKS(Compute, 2)

// what the app binds at texture and sampler indices, to put back after a draw that borrowed them
typedef void (*ABSetTextureIMP)(id, SEL, id, NSUInteger);
typedef void (*ABSetTexturesIMP)(id, SEL, const id __unsafe_unretained *, NSRange);
typedef void (*ABSetSamplerLodIMP)(id, SEL, id, float, float, NSUInteger);
typedef void (*ABSetSamplersLodIMP)(id, SEL, const id __unsafe_unretained *, const float *, const float *, NSRange);
static ABSetTextureIMP abOrigSetTexture[3], abOrigSetSampler[3];
static ABSetTexturesIMP abOrigSetTextures[3], abOrigSetSamplers[3];
static ABSetSamplerLodIMP abOrigSetSamplerLod[3];
static ABSetSamplersLodIMP abOrigSetSamplersLod[3];
static SEL abSetTextureSel[3], abSetSamplerSel[3], abSetSamplerLodSel[3];
static void abRecordTexture(Encoder encoder, int stage, id texture, NSUInteger index) {
    if (index < 31) abState(encoder)->textures[stage][index] = texture;
}
static void abRecordSampler(Encoder encoder, int stage, id sampler, BOOL clamped, float min, float max, NSUInteger index) {
    if (index >= 16) return;
    Bound s = abState(encoder);
    s->samplers[stage][index] = sampler;
    s->clamped[stage][index] = clamped;
    s->lodMin[stage][index] = min;
    s->lodMax[stage][index] = max;
}
#define AB_HANDLE_HOOKS(name, stage)                                                                                     \
    static void abSetTexture##name(Encoder self, SEL _cmd, id texture, NSUInteger index) {                               \
        abRecordTexture(self, stage, texture, index);                                                                    \
        abOrigSetTexture[stage](self, _cmd, texture, index);                                                             \
    }                                                                                                                    \
    static void abSetTextures##name(Encoder self, SEL _cmd, const id __unsafe_unretained *textures, NSRange range) {     \
        for (NSUInteger i = 0; i < range.length; i++) abRecordTexture(self, stage, textures[i], range.location + i);     \
        abOrigSetTextures[stage](self, _cmd, textures, range);                                                           \
    }                                                                                                                    \
    static void abSetSampler##name(Encoder self, SEL _cmd, id sampler, NSUInteger index) {                               \
        abRecordSampler(self, stage, sampler, NO, 0, 0, index);                                                          \
        abOrigSetSampler[stage](self, _cmd, sampler, index);                                                             \
    }                                                                                                                    \
    static void abSetSamplers##name(Encoder self, SEL _cmd, const id __unsafe_unretained *samplers, NSRange range) {     \
        for (NSUInteger i = 0; i < range.length; i++) abRecordSampler(self, stage, samplers[i], NO, 0, 0, range.location + i); \
        abOrigSetSamplers[stage](self, _cmd, samplers, range);                                                           \
    }                                                                                                                    \
    static void abSetSamplerLod##name(Encoder self, SEL _cmd, id sampler, float min, float max, NSUInteger index) {      \
        abRecordSampler(self, stage, sampler, YES, min, max, index);                                                     \
        abOrigSetSamplerLod[stage](self, _cmd, sampler, min, max, index);                                                \
    }                                                                                                                    \
    static void abSetSamplersLod##name(Encoder self, SEL _cmd, const id __unsafe_unretained *samplers, const float *mins, \
                                       const float *maxs, NSRange range) {                                               \
        for (NSUInteger i = 0; i < range.length; i++)                                                                    \
            abRecordSampler(self, stage, samplers[i], mins != NULL, mins ? mins[i] : 0, maxs ? maxs[i] : 0, range.location + i); \
        abOrigSetSamplersLod[stage](self, _cmd, samplers, mins, maxs, range);                                            \
    }
AB_HANDLE_HOOKS(Vertex, 0)
AB_HANDLE_HOOKS(Fragment, 1)
AB_HANDLE_HOOKS(Compute, 2)

static void abRecordPipeline(Encoder encoder, id pipeline) {
    Bound s = abState(encoder);
    if (s->pipeline == pipeline) return;
    s->pipeline = pipeline;
    s->bindings = objc_getAssociatedObject(pipeline, kABBindingsKey);
    s->vertexMoves = s->bindings ? objc_getAssociatedObject(pipeline, kABVertexMovesKey) : nil;  // only made with bindings
}
static void abSetRenderPipeline(Encoder self, SEL _cmd, id pipeline) {
    abRecordPipeline(self, pipeline);
    abOrigSetRenderPipeline(self, _cmd, pipeline);
}
static void abSetComputePipeline(Encoder self, SEL _cmd, id pipeline) {
    abState(self)->cubeSplits = objc_getAssociatedObject(pipeline, kABCubeSplitsKey);
    abRecordPipeline(self, pipeline);
    abOrigSetComputePipeline(self, _cmd, pipeline);
}

// binds the app's vertex buffers at the indices their layouts moved to (restore NO), or puts back what was there
static void abBindMovedVertexBuffers(id encoder, IvyBridgeBoundResources *s, BOOL restore) {
    const ABVertexMove *m = s->vertexMoves.bytes;
    for (NSUInteger k = 0; k < s->vertexMoves.length / sizeof(ABVertexMove); k++) {
        NSUInteger source = restore ? m[k].to : m[k].from;
        if (s->buffers[0][source])
            abOrigSetBuffer[0](encoder, abSetBufferSel[0], s->buffers[0][source], s->offsets[0][source], m[k].to);
        else if (s->bytes[0][source].length)
            abBindBytes(encoder, 0, s->bytes[0][source], m[k].to);
    }
}

// `referred`: the textures from argument buffers, by the hidden index they are at
static void abBindFlatHalves(id encoder, Bound s, const id __unsafe_unretained *referred, BOOL restore) {
    const CubeSplit *splits = s->cubeSplits.bytes;
    for (NSUInteger k = 0; k < s->cubeSplits.length / sizeof(CubeSplit); k++) {
        const NSUInteger cube = splits[k].cube, flat = splits[k].flat;
        id texture = referred[cube] ?: s->textures[2][cube], half = flatHalf(texture), apps = s->textures[2][flat];
        if (cube == flat && half == texture) continue;
        if (!restore) abOrigSetTexture[2](encoder, abSetTextureSel[2], half, flat);
        else if (apps) abOrigSetTexture[2](encoder, abSetTextureSel[2], apps, flat);
    }
}

// Binds what the bound argument buffers point to (restore NO), or puts back what the app had bound there (YES).
static void abBind(id encoder, Bound s, BOOL restore) {
    id __unsafe_unretained referred[31] = {nil};
    if (s->vertexMoves) abBindMovedVertexBuffers(encoder, s, restore);
    const ABBinding *b = s->bindings.bytes;
    for (NSUInteger k = 0; k < s->bindings.length / sizeof(ABBinding); k++) {
        int st = b[k].stage, h = b[k].hidden;
        if (restore && b[k].kind == kABTexture) {
            if (s->textures[st][h]) abOrigSetTexture[st](encoder, abSetTextureSel[st], s->textures[st][h], h);
            continue;
        }
        if (restore && b[k].kind == kABSampler) {
            if (s->samplers[st][h] && s->clamped[st][h])
                abOrigSetSamplerLod[st](encoder, abSetSamplerLodSel[st], s->samplers[st][h], s->lodMin[st][h], s->lodMax[st][h], h);
            else if (s->samplers[st][h])
                abOrigSetSampler[st](encoder, abSetSamplerSel[st], s->samplers[st][h], h);
            continue;
        }
        if (restore) {
            if (s->buffers[st][b[k].hidden])
                abOrigSetBuffer[st](encoder, abSetBufferSel[st], s->buffers[st][b[k].hidden], s->offsets[st][b[k].hidden], b[k].hidden);
            else if (s->bytes[st][b[k].hidden].length)
                abBindBytes(encoder, st, s->bytes[st][b[k].hidden], b[k].hidden);
            continue;
        }
        id argumentBuffer = s->buffers[st][b[k].argument];
        const uint8_t *p = NULL;
        NSUInteger length = 0, base = 0;
        if (argumentBuffer) {
            p = [argumentBuffer contents];
            length = [argumentBuffer length];
            base = s->offsets[st][b[k].argument];
        } else if (s->bytes[st][b[k].argument].length) {
            p = s->bytes[st][b[k].argument].data;
            length = s->bytes[st][b[k].argument].length;
        }
        if (!p || base + b[k].offset + 8 > length) continue;
        uint64_t token;
        memcpy(&token, p + base + b[k].offset, sizeof token);
        id target = abResourceForToken(token);
        if (!target) continue;
        if (b[k].kind == kABTexture) referred[h] = target, abOrigSetTexture[st](encoder, abSetTextureSel[st], target, h);
        else if (b[k].kind == kABSampler) abOrigSetSampler[st](encoder, abSetSamplerSel[st], target, h);
        else abOrigSetBuffer[st](encoder, abSetBufferSel[st], target, (uint32_t)token, h);
    }
    if (s->cubeSplits) abBindFlatHalves(encoder, s, referred, restore);
}

#define AB_DRAW(name, params, args)                                                                                      \
    typedef void (*ABDraw##name##IMP) params;                                                                            \
    static ABDraw##name##IMP abOrigDraw##name;                                                                           \
    static void abDraw##name params {                                                                                    \
        Bound bound = abState(self);                                                                                     \
        if (!bound->bindings && !bound->cubeSplits) return abOrigDraw##name args;                                        \
        abBind(self, bound, NO);                                                                                         \
        abOrigDraw##name args;                                                                                           \
        abBind(self, bound, YES);                                                                                        \
    }
AB_DRAW(P, (Encoder self, SEL _cmd, NSUInteger t, NSUInteger s, NSUInteger c), (self, _cmd, t, s, c))
AB_DRAW(PI, (Encoder self, SEL _cmd, NSUInteger t, NSUInteger s, NSUInteger c, NSUInteger i), (self, _cmd, t, s, c, i))
AB_DRAW(PIB, (Encoder self, SEL _cmd, NSUInteger t, NSUInteger s, NSUInteger c, NSUInteger i, NSUInteger b), (self, _cmd, t, s, c, i, b))
AB_DRAW(PInd, (Encoder self, SEL _cmd, NSUInteger t, id ib, NSUInteger o), (self, _cmd, t, ib, o))
AB_DRAW(X, (Encoder self, SEL _cmd, NSUInteger t, NSUInteger c, NSUInteger it, id ib, NSUInteger io), (self, _cmd, t, c, it, ib, io))
AB_DRAW(XI, (Encoder self, SEL _cmd, NSUInteger t, NSUInteger c, NSUInteger it, id ib, NSUInteger io, NSUInteger i), (self, _cmd, t, c, it, ib, io, i))
AB_DRAW(XIB, (Encoder self, SEL _cmd, NSUInteger t, NSUInteger c, NSUInteger it, id ib, NSUInteger io, NSUInteger i, NSInteger bv, NSUInteger bi),
        (self, _cmd, t, c, it, ib, io, i, bv, bi))
AB_DRAW(XInd, (Encoder self, SEL _cmd, NSUInteger t, NSUInteger it, id ib, NSUInteger io, id indirect, NSUInteger o), (self, _cmd, t, it, ib, io, indirect, o))
AB_DRAW(T, (Encoder self, SEL _cmd, NSUInteger cp, NSUInteger s, NSUInteger c, id pib, NSUInteger po, NSUInteger i, NSUInteger bi),
        (self, _cmd, cp, s, c, pib, po, i, bi))
AB_DRAW(TInd, (Encoder self, SEL _cmd, NSUInteger cp, id pib, NSUInteger po, id indirect, NSUInteger o), (self, _cmd, cp, pib, po, indirect, o))
AB_DRAW(TX, (Encoder self, SEL _cmd, NSUInteger cp, NSUInteger s, NSUInteger c, id pib, NSUInteger po, id ib, NSUInteger io, NSUInteger i, NSUInteger bi),
        (self, _cmd, cp, s, c, pib, po, ib, io, i, bi))
AB_DRAW(TXInd, (Encoder self, SEL _cmd, NSUInteger cp, id pib, NSUInteger po, id ib, NSUInteger io, id indirect, NSUInteger o),
        (self, _cmd, cp, pib, po, ib, io, indirect, o))
AB_DRAW(DG, (Encoder self, SEL _cmd, MTLSize g, MTLSize t), (self, _cmd, g, t))
AB_DRAW(DT, (Encoder self, SEL _cmd, MTLSize g, MTLSize t), (self, _cmd, g, t))
AB_DRAW(DInd, (Encoder self, SEL _cmd, id indirect, NSUInteger o, MTLSize t), (self, _cmd, indirect, o, t))

#define AB_STAGE(prefix, name, stage, cls)                                                                                          \
    abSetBufferSel[stage] = sel_registerName("set" prefix "Buffer:offset:atIndex:");                                               \
    abSetBytesSel[stage] = sel_registerName("set" prefix "Bytes:length:atIndex:");                                                 \
    abSetTextureSel[stage] = sel_registerName("set" prefix "Texture:atIndex:");                                                    \
    abSetSamplerSel[stage] = sel_registerName("set" prefix "SamplerState:atIndex:");                                               \
    abSetSamplerLodSel[stage] = sel_registerName("set" prefix "SamplerState:lodMinClamp:lodMaxClamp:atIndex:");                    \
    abOrigSetBuffer[stage] = (ABSetBufferIMP)replaceMethod(cls, "set" prefix "Buffer:offset:atIndex:", (IMP)abSetBuffer##name);     \
    abOrigSetOffset[stage] = (ABSetOffsetIMP)replaceMethod(cls, "set" prefix "BufferOffset:atIndex:", (IMP)abSetOffset##name);      \
    abOrigSetBuffers[stage] = (ABSetBuffersIMP)replaceMethod(cls, "set" prefix "Buffers:offsets:withRange:", (IMP)abSetBuffers##name); \
    abOrigSetBytes[stage] = (ABSetBytesIMP)replaceMethod(cls, "set" prefix "Bytes:length:atIndex:", (IMP)abSetBytes##name);         \
    abOrigSetTexture[stage] = (ABSetTextureIMP)replaceMethod(cls, "set" prefix "Texture:atIndex:", (IMP)abSetTexture##name);        \
    abOrigSetTextures[stage] = (ABSetTexturesIMP)replaceMethod(cls, "set" prefix "Textures:withRange:", (IMP)abSetTextures##name);  \
    abOrigSetSampler[stage] = (ABSetTextureIMP)replaceMethod(cls, "set" prefix "SamplerState:atIndex:", (IMP)abSetSampler##name);   \
    abOrigSetSamplers[stage] = (ABSetTexturesIMP)replaceMethod(cls, "set" prefix "SamplerStates:withRange:", (IMP)abSetSamplers##name); \
    abOrigSetSamplerLod[stage] = (ABSetSamplerLodIMP)replaceMethod(                                                                 \
        cls, "set" prefix "SamplerState:lodMinClamp:lodMaxClamp:atIndex:", (IMP)abSetSamplerLod##name);                            \
    abOrigSetSamplersLod[stage] = (ABSetSamplersLodIMP)replaceMethod(                                                               \
        cls, "set" prefix "SamplerStates:lodMinClamps:lodMaxClamps:withRange:", (IMP)abSetSamplersLod##name);

static const char kRender[] = "MTLIGAccelRenderCommandEncoder", kCompute[] = "MTLIGAccelComputeCommandEncoder";

static void hookEncoders(void) {
    AB_STAGE("Vertex", Vertex, 0, kRender)
    AB_STAGE("Fragment", Fragment, 1, kRender)
    AB_STAGE("", Compute, 2, kCompute)
    abOrigSetRenderPipeline = (ABSetPipelineIMP)replaceMethod(kRender, "setRenderPipelineState:", (IMP)abSetRenderPipeline);
    abOrigSetComputePipeline = (ABSetPipelineIMP)replaceMethod(kCompute, "setComputePipelineState:", (IMP)abSetComputePipeline);
    const struct { const char *cls, *sel; IMP imp; IMP *orig; } draws[] = {
        {kRender, "drawPrimitives:vertexStart:vertexCount:", (IMP)abDrawP, (IMP *)&abOrigDrawP},
        {kRender, "drawPrimitives:vertexStart:vertexCount:instanceCount:", (IMP)abDrawPI, (IMP *)&abOrigDrawPI},
        {kRender, "drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:", (IMP)abDrawPIB, (IMP *)&abOrigDrawPIB},
        {kRender, "drawPrimitives:indirectBuffer:indirectBufferOffset:", (IMP)abDrawPInd, (IMP *)&abOrigDrawPInd},
        {kRender, "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:", (IMP)abDrawX, (IMP *)&abOrigDrawX},
        {kRender, "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:", (IMP)abDrawXI, (IMP *)&abOrigDrawXI},
        {kRender, "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:",
         (IMP)abDrawXIB, (IMP *)&abOrigDrawXIB},
        {kRender, "drawIndexedPrimitives:indexType:indexBuffer:indexBufferOffset:indirectBuffer:indirectBufferOffset:", (IMP)abDrawXInd,
         (IMP *)&abOrigDrawXInd},
        {kRender, "drawPatches:patchStart:patchCount:patchIndexBuffer:patchIndexBufferOffset:instanceCount:baseInstance:", (IMP)abDrawT, (IMP *)&abOrigDrawT},
        {kRender, "drawPatches:patchIndexBuffer:patchIndexBufferOffset:indirectBuffer:indirectBufferOffset:", (IMP)abDrawTInd, (IMP *)&abOrigDrawTInd},
        {kRender, "drawIndexedPatches:patchStart:patchCount:patchIndexBuffer:patchIndexBufferOffset:controlPointIndexBuffer:controlPointIndexBufferOffset:"
                  "instanceCount:baseInstance:", (IMP)abDrawTX, (IMP *)&abOrigDrawTX},
        {kRender, "drawIndexedPatches:patchIndexBuffer:patchIndexBufferOffset:controlPointIndexBuffer:controlPointIndexBufferOffset:indirectBuffer:"
                  "indirectBufferOffset:", (IMP)abDrawTXInd, (IMP *)&abOrigDrawTXInd},
        {kCompute, "dispatchThreadgroups:threadsPerThreadgroup:", (IMP)abDrawDG, (IMP *)&abOrigDrawDG},
        {kCompute, "dispatchThreads:threadsPerThreadgroup:", (IMP)abDrawDT, (IMP *)&abOrigDrawDT},
        {kCompute, "dispatchThreadgroupsWithIndirectBuffer:indirectBufferOffset:threadsPerThreadgroup:", (IMP)abDrawDInd, (IMP *)&abOrigDrawDInd},
    };
    for (size_t i = 0; i < sizeof draws / sizeof *draws; i++)
        if (definesMethod(draws[i].cls, draws[i].sel)) *draws[i].orig = replaceMethod(draws[i].cls, draws[i].sel, draws[i].imp);
}

static void hookPipelines(void) {
    const struct { const char *sel; IMP imp; IMP *orig; } pipelines[] = {
        {"newRenderPipelineStateWithDescriptor:options:reflection:error:", (IMP)abRenderRefl, (IMP *)&abOrigRenderRefl},
        {"newRenderPipelineStateWithDescriptor:options:completionHandler:", (IMP)abRenderOptAsync, (IMP *)&abOrigRenderOptAsync},
        {"newComputePipelineStateWithFunction:options:reflection:error:", (IMP)abComputeFnRefl, (IMP *)&abOrigComputeFnRefl},
        {"newComputePipelineStateWithDescriptor:options:reflection:error:", (IMP)abComputeDescRefl, (IMP *)&abOrigComputeDescRefl},
        {"newComputePipelineStateWithFunction:options:completionHandler:", (IMP)abComputeFnOptAsync, (IMP *)&abOrigComputeFnOptAsync},
        {"newComputePipelineStateWithDescriptor:options:completionHandler:", (IMP)abComputeDescOptAsync, (IMP *)&abOrigComputeDescOptAsync},
    };
    for (size_t i = 0; i < sizeof pipelines / sizeof *pipelines; i++)
        *pipelines[i].orig = replaceMethod("_MTLDevice", pipelines[i].sel, pipelines[i].imp);
    // the variants without reflection go through the ones above
    replaceMethod("_MTLDevice", "newRenderPipelineStateWithDescriptor:error:", (IMP)abRender);
    replaceMethod("_MTLDevice", "newRenderPipelineStateWithDescriptor:completionHandler:", (IMP)abRenderAsync);
    replaceMethod("_MTLDevice", "newComputePipelineStateWithFunction:error:", (IMP)abComputeFn);
    replaceMethod("_MTLDevice", "newComputePipelineStateWithFunction:completionHandler:", (IMP)abComputeFnAsync);
}

void installIvyBridgeArgumentBuffers(void) {
    if (ivyBridgeDevice || switchedOff("LEGACY_METAL_ARGUMENT_BUFFERS") || !comesFromDriver("MTLIGAccelDevice", "AppleIntelHD4000GraphicsMTLDriver")) return;
    ivyBridgeDevice = objc_getClass("MTLIGAccelDevice");
    installIvyBridgeArgumentEncoders(ivyBridgeDevice);
    hookEncoders();
    hookPipelines();
    report("argument buffers on Ivy Bridge");
}
