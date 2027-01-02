// Argument buffers on Ivy Bridge, whose driver has no runtime for them. (s14, s60, s61, s86, s95)
//
// The Intel adapter (../IntelAdapter) makes each buffer, texture and sampler an argument buffer refers to a hidden parameter of the
// function: buffers at free indices counted down from 30 (vertex functions keep 0-16), textures from 30, samplers from 15, in order
// of argument buffer index and id. Arrays of textures and samplers come after them, each at free indices in a row. Here each pipeline works the same indices out from its reflection, and each draw or dispatch binds
// what the tokens in the argument buffers name (IvyBridgeArgumentEncoder.m) there and puts back what the app had bound.
// Then come the members of argument buffers that a member points to, level by level. LEGACY_METAL_ARGUMENT_BUFFERS=0 turns it off.
#import "IvyBridgeArgumentBuffers.h"
#import "IntelDrivers.h"
#include <objc/message.h>
#include <stdatomic.h>

typedef struct {
    uint8_t stage;     // 0 vertex, 1 fragment, 2 compute
    uint8_t argument;  // the index of the argument buffer it is read from: the app's, or a hidden one if isNested
    uint8_t hidden, kind;
    BOOL isNested, isArgumentBuffer;
    uint32_t offset;
} ABBinding;

// A vertex descriptor's buffer in a pipeline's reflection ("vertexBuffer.<n>"; a shader's names have no dot): the adapter
// compiles the function without the vertex descriptor, so its indices don't count as used there
static BOOL abIsVertexDescriptorBuffer(MTLArgument *argument) {
    return argument.type == MTLArgumentTypeBuffer && [argument.name hasPrefix:@"vertexBuffer."];
}

typedef struct {
    NSUInteger kind, buffer, id, offset;
    NSUInteger count;   // of an array of textures or samplers; 0 if it isn't one
    NSUInteger hidden;  // the first index it is bound at
    __unsafe_unretained MTLStructType *inner;  // of the argument buffer that a pointer leads to
} ABMember;
static void abSortMembers(NSMutableData *members) {  // by argument buffer index and id
    qsort_b(members.mutableBytes, members.length / sizeof(ABMember), sizeof(ABMember), ^int(const void *x, const void *y) {
        const ABMember *a = x, *b = y;
        if (a->buffer != b->buffer) return a->buffer < b->buffer ? -1 : 1;
        return a->id < b->id ? -1 : a->id > b->id;
    });
}

// Adds the members of the argument buffer at index `buffer` that the adapter rewrites: pointers, metal::array structs of pointers, textures and
// samplers to `members`, arrays of textures and samplers to `arrays`
static void abCollectMembers(MTLStructType *type, NSUInteger buffer, NSMutableData *members, NSMutableData *arrays) {
    NSMutableData *flat = [NSMutableData data];
    NSUInteger size, align;
    abFlatten(type, 0, flat, &size, &align);
    void (^add)(NSMutableData *, NSUInteger, NSUInteger, NSUInteger) = ^(NSMutableData *list, NSUInteger memberId, NSUInteger kind, NSUInteger count) {
        const ABSlot *s = flat.bytes;
        for (NSUInteger k = 0; k < flat.length / sizeof(ABSlot); k++) {
            if (s[k].id != memberId || s[k].kind != kind) continue;
            ABMember member = {kind, buffer, memberId, s[k].offset, count, 0, kind == kABPointer ? abInnerArgumentBuffer(type, memberId) : nil};
            [list appendBytes:&member length:sizeof member];
            return;
        }
    };
    for (MTLStructMember *m in type.members) {
        MTLArrayType *array = m.arrayType;
        if (m.dataType == MTLDataTypePointer) add(members, m.argumentIndex, kABPointer, 0);
        if (m.dataType == MTLDataTypeTexture) add(members, m.argumentIndex, kABTexture, 0);
        if (m.dataType == MTLDataTypeSampler) add(members, m.argumentIndex, kABSampler, 0);
        if (m.dataType == MTLDataTypeArray && array.elementType == MTLDataTypeTexture) add(arrays, m.argumentIndex, kABTexture, array.arrayLength);
        if (m.dataType == MTLDataTypeArray && array.elementType == MTLDataTypeSampler) add(arrays, m.argumentIndex, kABSampler, array.arrayLength);
        if (m.dataType != MTLDataTypeStruct || m.structType.members.count != 1) continue;
        MTLStructMember *elements = m.structType.members.firstObject;
        array = elements.arrayType;
        if (elements.dataType != MTLDataTypeArray || array.elementType != MTLDataTypePointer) continue;
        for (NSUInteger j = 0; j < array.arrayLength; j++)
            add(members, m.argumentIndex + elements.argumentIndex + j * MAX(array.argumentIndexStride, (NSUInteger)1), kABPointer, 0);
    }
}

typedef struct { BOOL used[4][31]; int next[4], lowest[4]; } ABHiddenIndices;  // by kAB* kind
static BOOL abPlaceMembers(NSMutableData *members, ABHiddenIndices *indices) {  // NO if they don't all fit
    ABMember *m = members.mutableBytes;
    for (NSUInteger k = 0; k < members.length / sizeof(ABMember); k++) {
        int *next = &indices->next[m[k].kind];
        while (*next >= indices->lowest[m[k].kind] && indices->used[m[k].kind][*next]) --*next;
        if (*next < indices->lowest[m[k].kind]) return NO;
        m[k].hidden = (NSUInteger)(*next)--;
    }
    return YES;
}
static BOOL abPlaceArray(ABMember *array, ABHiddenIndices *indices) {  // at the highest free indices in a row
    NSUInteger free = 0;
    for (int n = indices->next[array->kind]; n >= 0; n--) {
        free = indices->used[array->kind][n] ? 0 : free + 1;
        if (free < array->count) continue;
        array->hidden = (NSUInteger)n;
        indices->next[array->kind] = n - 1;
        return YES;
    }
    return NO;
}

// The adapter's hidden indices for one stage, from its reflection arguments: buffers counted down from 30 (17 the
// lowest in a vertex function), textures from 30 and samplers from 15, over the indices the function uses.
static void abStageBindings(NSArray<MTLArgument *> *arguments, uint8_t stage, NSMutableData *out) {
    ABHiddenIndices indices = {.next = {0, 30, 30, 15}, .lowest = {0, stage == 0 ? 17 : 0, 0, 0}};
    NSMutableData *members = [NSMutableData data], *arrays = [NSMutableData data];
    for (MTLArgument *a in arguments) {
        int kind = a.type == MTLArgumentTypeBuffer ? kABPointer : a.type == MTLArgumentTypeTexture ? kABTexture
                   : a.type == MTLArgumentTypeSampler ? kABSampler : kABConstant;
        if (kind == kABConstant || abIsVertexDescriptorBuffer(a)) continue;
        for (NSUInteger k = 0; k < MAX(a.arrayLength, (NSUInteger)1); k++)
            if (a.index + k < 31) indices.used[kind][a.index + k] = YES;
        if (kind == kABPointer && a.bufferStructType && a.index < 31) abCollectMembers(a.bufferStructType, a.index, members, arrays);
    }
    for (BOOL isNested = NO; members.length || arrays.length; isNested = YES) {
        abSortMembers(members);
        abSortMembers(arrays);
        if (!abPlaceMembers(members, &indices)) return;  // the adapter left them alone
        NSMutableData *innerMembers = [NSMutableData data], *innerArrays = [NSMutableData data];
        const ABMember *m = members.bytes;
        for (NSUInteger k = 0; k < members.length / sizeof(ABMember); k++) {
            ABBinding b = {stage, (uint8_t)m[k].buffer, (uint8_t)m[k].hidden, (uint8_t)m[k].kind, isNested, m[k].inner != nil, (uint32_t)m[k].offset};
            [out appendBytes:&b length:sizeof b];
            if (m[k].inner) abCollectMembers(m[k].inner, m[k].hidden, innerMembers, innerArrays);
        }
        ABMember *array = arrays.mutableBytes;
        for (NSUInteger k = 0; k < arrays.length / sizeof(ABMember); k++) {
            if (!abPlaceArray(&array[k], &indices)) continue;
            for (NSUInteger j = 0; j < array[k].count; j++) {
                ABBinding b = {stage, (uint8_t)array[k].buffer, (uint8_t)(array[k].hidden + j), (uint8_t)array[k].kind, isNested, NO,
                               (uint32_t)(array[k].offset + j * sizeof(uint64_t))};
                [out appendBytes:&b length:sizeof b];
            }
        }
        members = innerMembers, arrays = innerArrays;
    }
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

// What one stage of an encoder has bound. `used`: the slots that were ever set, which are all there is to let go of.
typedef struct {
    uint32_t used;
    __strong id buffers[31];
    NSUInteger offsets[31];
    ABBytes bytes[31];
} ABBuffers;
typedef struct {
    uint32_t used;
    __strong id textures[31];
} ABTextures;
typedef struct {
    uint32_t used;
    __strong id samplers[16];
    float lodMin[16], lodMax[16];
    BOOL clamped[16];
} ABSamplers;

// What an encoder has bound, per stage (0 vertex, 1 fragment, 2 compute), and its pipeline's hidden bindings. The tables are made when a
// stage first gets something: most encoders use few, and all of them together take longer to make and let go of than the driver's encoder.
NAMED_FOR_DRIVER("IvyBridgeBoundResources")
@interface IvyBridgeBoundResources : NSObject {
  @public
    ABBuffers *buffers[3];
    ABTextures *textures[3];
    ABSamplers *samplers[3];
    __strong id pipeline;
    __strong NSData *bindings;
    __strong NSData *vertexMoves;
    __strong NSData *cubeSplits;  // of kernels: IvyBridgeCubeViews.m
}
@end
@implementation IvyBridgeBoundResources
- (void)dealloc {  // when its encoder goes, before the encoder's memory is free: a new encoder can get that address, so all threads forget theirs
    atomic_fetch_add_explicit(&abEncodersGone, 1, memory_order_relaxed);
    for (int stage = 0; stage < 3; stage++) {
        for EACH_BIT(slot, buffers[stage] ? buffers[stage]->used : 0) buffers[stage]->buffers[slot] = nil, free(buffers[stage]->bytes[slot].data);
        for EACH_BIT(slot, textures[stage] ? textures[stage]->used : 0) textures[stage]->textures[slot] = nil;
        for EACH_BIT(slot, samplers[stage] ? samplers[stage]->used : 0) samplers[stage]->samplers[slot] = nil;
        free(buffers[stage]);
        free(textures[stage]);
        free(samplers[stage]);
    }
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
// The table to note something at this slot in
#define AB_TABLE_FOR(name, Table, tables)                                 \
    static inline Table *name(Encoder encoder, int stage, NSUInteger slot) { \
        Bound s = abState(encoder);                                       \
        if (!s->tables[stage]) s->tables[stage] = calloc(1, sizeof(Table)); \
        s->tables[stage]->used |= 1u << slot;                             \
        return s->tables[stage];                                          \
    }
AB_TABLE_FOR(abBuffersFor, ABBuffers, buffers)
AB_TABLE_FOR(abTexturesFor, ABTextures, textures)
AB_TABLE_FOR(abSamplersFor, ABSamplers, samplers)
static inline id abBoundTexture(Bound s, int stage, NSUInteger slot) { return s->textures[stage] ? s->textures[stage]->textures[slot] : nil; }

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
    ABBuffers *bound = abBuffersFor(encoder, stage, index);
    bound->buffers[index] = buffer;
    bound->offsets[index] = offset;
    bound->bytes[index].length = 0;
}
static void abRecordBytes(Encoder encoder, int stage, const void *data, NSUInteger length, NSUInteger index) {
    if (index >= 31) return;
    ABBuffers *bound = abBuffersFor(encoder, stage, index);
    ABBytes *bytes = &bound->bytes[index];
    bound->buffers[index] = nil;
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
        if (index < 31) abBuffersFor(self, stage, index)->offsets[index] = offset;                                       \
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
    if (index < 31) abTexturesFor(encoder, stage, index)->textures[index] = texture;
}
static void abRecordSampler(Encoder encoder, int stage, id sampler, BOOL clamped, float min, float max, NSUInteger index) {
    if (index >= 16) return;
    ABSamplers *bound = abSamplersFor(encoder, stage, index);
    bound->samplers[index] = sampler;
    bound->clamped[index] = clamped;
    bound->lodMin[index] = min;
    bound->lodMax[index] = max;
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

// Binds what the app has at `from` at `to`, if anything
static void abBindBuffer(id encoder, Bound s, int stage, NSUInteger from, NSUInteger to) {
    const ABBuffers *bound = s->buffers[stage];
    if (!bound) return;
    if (bound->buffers[from]) abOrigSetBuffer[stage](encoder, abSetBufferSel[stage], bound->buffers[from], bound->offsets[from], to);
    else if (bound->bytes[from].length) abBindBytes(encoder, stage, bound->bytes[from], to);
}
// binds the app's vertex buffers at the indices their layouts moved to (restore NO), or puts back what was there
static void abBindMovedVertexBuffers(id encoder, Bound s, BOOL restore) {
    const ABVertexMove *m = s->vertexMoves.bytes;
    for (NSUInteger k = 0; k < s->vertexMoves.length / sizeof(ABVertexMove); k++) abBindBuffer(encoder, s, 0, restore ? m[k].to : m[k].from, m[k].to);
}

// `referred`: the textures from argument buffers, by the hidden index they are at
static void abBindFlatHalves(id encoder, Bound s, const id __unsafe_unretained *referred, BOOL restore) {
    const CubeSplit *splits = s->cubeSplits.bytes;
    for (NSUInteger k = 0; k < s->cubeSplits.length / sizeof(CubeSplit); k++) {
        const NSUInteger cube = splits[k].cube, flat = splits[k].flat;
        id texture = referred[cube] ?: abBoundTexture(s, 2, cube), half = flatHalf(texture), apps = abBoundTexture(s, 2, flat);
        if (cube == flat && half == texture) continue;
        if (!restore) abOrigSetTexture[2](encoder, abSetTextureSel[2], half, flat);
        else if (apps) abOrigSetTexture[2](encoder, abSetTextureSel[2], apps, flat);
    }
}

typedef struct { const uint8_t *contents; NSUInteger length, offset; } ABArgumentBuffer;
static ABArgumentBuffer abContentsOf(id buffer, NSUInteger offset) { return (ABArgumentBuffer){[buffer contents], [buffer length], offset}; }
static ABArgumentBuffer abAppsArgumentBuffer(Bound s, int stage, NSUInteger index) {
    const ABBuffers *bound = s->buffers[stage];
    if (!bound) return (ABArgumentBuffer){NULL, 0, 0};
    if (bound->buffers[index]) return abContentsOf(bound->buffers[index], bound->offsets[index]);
    return (ABArgumentBuffer){bound->bytes[index].length ? bound->bytes[index].data : NULL, bound->bytes[index].length, 0};
}

// Binds what the bound argument buffers point to (restore NO), or puts back what the app had bound there (YES).
static void abBind(id encoder, Bound s, BOOL restore) {
    id __unsafe_unretained referred[31] = {nil};
    ABArgumentBuffer inner[3][31];  // by stage and hidden index: argument buffers that a member points to, whose bindings come before their members'
    if (s->vertexMoves) abBindMovedVertexBuffers(encoder, s, restore);
    const ABBinding *b = s->bindings.bytes;
    for (NSUInteger k = 0; k < s->bindings.length / sizeof(ABBinding); k++) {
        int st = b[k].stage, h = b[k].hidden;
        if (restore && b[k].kind == kABTexture) {
            id texture = abBoundTexture(s, st, h);
            if (texture) abOrigSetTexture[st](encoder, abSetTextureSel[st], texture, h);
            continue;
        }
        if (restore && b[k].kind == kABSampler) {
            const ABSamplers *bound = s->samplers[st];
            if (bound && bound->samplers[h] && bound->clamped[h])
                abOrigSetSamplerLod[st](encoder, abSetSamplerLodSel[st], bound->samplers[h], bound->lodMin[h], bound->lodMax[h], h);
            else if (bound && bound->samplers[h])
                abOrigSetSampler[st](encoder, abSetSamplerSel[st], bound->samplers[h], h);
            continue;
        }
        if (restore) {
            abBindBuffer(encoder, s, st, h, h);
            continue;
        }
        const ABArgumentBuffer from = b[k].isNested ? inner[st][b[k].argument] : abAppsArgumentBuffer(s, st, b[k].argument);
        uint64_t token = 0;
        if (from.contents && from.offset + b[k].offset + sizeof token <= from.length) memcpy(&token, from.contents + from.offset + b[k].offset, sizeof token);
        id target = token ? abResourceForToken(token) : nil;
        if (b[k].isArgumentBuffer) inner[st][h] = abContentsOf(target, (uint32_t)token);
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
