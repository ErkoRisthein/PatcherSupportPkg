// Encoder calls newer than the drivers, which Metal's own classes answer with an exception ("unrecognized selector"). LEGACY_METAL_ENCODER_CALLS=0
// turns all of it off. (s99)
// - Vertex buffers bound with a stride (macOS 14): MoltenVK 1.4 binds every one so, whatever the GPU, then drops its encoder on the
//   exception and Metal ends the app (RetroArch). They are bound without it: the pipeline's own stride counts, which is the same unless
//   the pipeline asks for a dynamic one, which these devices say they don't support.
// - Bindings for the object and mesh stages (macOS 13): wgpu sets its immediates for every stage. These GPUs have no such pipelines, so
//   there is nothing to bind to. Mesh draws still throw.
// - useHeap: and useHeaps:count: of Intel's compute encoder: not new, but missing. The render encoder's do nothing either. (s100)
#import "LegacyMetalCompat.h"

static void setVertexBuffer(id<MTLRenderCommandEncoder> self, SEL _cmd, id<MTLBuffer> buffer, NSUInteger offset, NSUInteger stride, NSUInteger index) {
    [self setVertexBuffer:buffer offset:offset atIndex:index];
}
static void setVertexBufferOffset(id<MTLRenderCommandEncoder> self, SEL _cmd, NSUInteger offset, NSUInteger stride, NSUInteger index) {
    [self setVertexBufferOffset:offset atIndex:index];
}
static void setVertexBuffers(id<MTLRenderCommandEncoder> self, SEL _cmd, const id<MTLBuffer> __unsafe_unretained *buffers, const NSUInteger *offsets,
                             const NSUInteger *strides, NSRange range) {
    [self setVertexBuffers:buffers offsets:offsets withRange:range];
}
static void setVertexBytes(id<MTLRenderCommandEncoder> self, SEL _cmd, const void *bytes, NSUInteger length, NSUInteger stride, NSUInteger index) {
    [self setVertexBytes:bytes length:length atIndex:index];
}
static void setBuffer(id<MTLComputeCommandEncoder> self, SEL _cmd, id<MTLBuffer> buffer, NSUInteger offset, NSUInteger stride, NSUInteger index) {
    [self setBuffer:buffer offset:offset atIndex:index];
}
static void setBufferOffset(id<MTLComputeCommandEncoder> self, SEL _cmd, NSUInteger offset, NSUInteger stride, NSUInteger index) {
    [self setBufferOffset:offset atIndex:index];
}
static void setBuffers(id<MTLComputeCommandEncoder> self, SEL _cmd, const id<MTLBuffer> __unsafe_unretained *buffers, const NSUInteger *offsets,
                       const NSUInteger *strides, NSRange range) {
    [self setBuffers:buffers offsets:offsets withRange:range];
}
static void setBytes(id<MTLComputeCommandEncoder> self, SEL _cmd, const void *bytes, NSUInteger length, NSUInteger stride, NSUInteger index) {
    [self setBytes:bytes length:length atIndex:index];
}
static void doNothing(id self, SEL _cmd) {}

typedef struct { const char *selector; IMP implementation; } Call;
static const Call kRenderCalls[] = {
    {"setVertexBuffer:offset:attributeStride:atIndex:", (IMP)setVertexBuffer},
    {"setVertexBufferOffset:attributeStride:atIndex:", (IMP)setVertexBufferOffset},
    {"setVertexBuffers:offsets:attributeStrides:withRange:", (IMP)setVertexBuffers},
    {"setVertexBytes:length:attributeStride:atIndex:", (IMP)setVertexBytes},
    {"setObjectBytes:length:atIndex:", (IMP)doNothing}, {"setObjectBuffer:offset:atIndex:", (IMP)doNothing},
    {"setObjectBufferOffset:atIndex:", (IMP)doNothing}, {"setObjectBuffers:offsets:withRange:", (IMP)doNothing},
    {"setObjectTexture:atIndex:", (IMP)doNothing}, {"setObjectTextures:withRange:", (IMP)doNothing},
    {"setObjectSamplerState:atIndex:", (IMP)doNothing}, {"setObjectSamplerStates:withRange:", (IMP)doNothing},
    {"setObjectSamplerState:lodMinClamp:lodMaxClamp:atIndex:", (IMP)doNothing},
    {"setObjectSamplerStates:lodMinClamps:lodMaxClamps:withRange:", (IMP)doNothing},
    {"setObjectThreadgroupMemoryLength:atIndex:", (IMP)doNothing},
    {"setMeshBytes:length:atIndex:", (IMP)doNothing}, {"setMeshBuffer:offset:atIndex:", (IMP)doNothing},
    {"setMeshBufferOffset:atIndex:", (IMP)doNothing}, {"setMeshBuffers:offsets:withRange:", (IMP)doNothing},
    {"setMeshTexture:atIndex:", (IMP)doNothing}, {"setMeshTextures:withRange:", (IMP)doNothing},
    {"setMeshSamplerState:atIndex:", (IMP)doNothing}, {"setMeshSamplerStates:withRange:", (IMP)doNothing},
    {"setMeshSamplerState:lodMinClamp:lodMaxClamp:atIndex:", (IMP)doNothing},
    {"setMeshSamplerStates:lodMinClamps:lodMaxClamps:withRange:", (IMP)doNothing},
};
static const Call kComputeCalls[] = {
    {"setBuffer:offset:attributeStride:atIndex:", (IMP)setBuffer},
    {"setBufferOffset:attributeStride:atIndex:", (IMP)setBufferOffset},
    {"setBuffers:offsets:attributeStrides:withRange:", (IMP)setBuffers},
    {"setBytes:length:attributeStride:atIndex:", (IMP)setBytes},
    {"useHeap:", (IMP)doNothing}, {"useHeaps:count:", (IMP)doNothing},
};

// Metal's class throws for some calls and doesn't have the others: then the protocol knows the types.
static const char *typesOf(Class class, SEL selector, Protocol *protocol) {
    Method inherited = class_getInstanceMethod(class, selector);
    return inherited ? method_getTypeEncoding(inherited) : protocol_getMethodDescription(protocol, selector, YES, YES).types;
}

// Only to the driver's class, over Metal's throwing method: other GPUs' encoders keep theirs.
static void answerCalls(const char *encoder, Protocol *protocol, const Call *calls, size_t count) {
    Class class = objc_getClass(encoder);
    if (!class) return;
    unsigned added = 0;
    for (size_t i = 0; i < count; i++) {
        SEL selector = sel_registerName(calls[i].selector);
        const char *types = typesOf(class, selector, protocol);
        if (types) added += class_addMethod(class, selector, calls[i].implementation, types);
    }
    if (added) report("%s: %u missing calls answered", encoder, added);
}

void installNewerEncoderCalls(void) {
    if (switchedOff("LEGACY_METAL_ENCODER_CALLS")) return;
    static const char *const kRenderEncoders[] = {"NVMTLRenderCommandEncoder_KEPLER_A", "NVMTLRenderCommandEncoder_KEPLER_B", "MTLIGAccelRenderCommandEncoder",
                                                  "BronzeMtlRenderCmdEncoder", "GFX9_MtlRenderCmdEncoder", "GFX10_MtlRenderCmdEncoder"};
    static const char *const kComputeEncoders[] = {"NVMTLComputeCommandEncoder_KEPLER_COMPUTE_A", "NVMTLComputeCommandEncoder_KEPLER_COMPUTE_B", "MTLIGAccelComputeCommandEncoder",
                                                   "BronzeMtlComputeCmdEncoder", "GFX9_MtlComputeCmdEncoder", "GFX10_MtlComputeCmdEncoder"};
    for (size_t i = 0; i < sizeof kRenderEncoders / sizeof *kRenderEncoders; i++)
        answerCalls(kRenderEncoders[i], @protocol(MTLRenderCommandEncoder), kRenderCalls, sizeof kRenderCalls / sizeof *kRenderCalls);  // adds nothing the second time
    for (size_t i = 0; i < sizeof kComputeEncoders / sizeof *kComputeEncoders; i++)
        answerCalls(kComputeEncoders[i], @protocol(MTLComputeCommandEncoder), kComputeCalls, sizeof kComputeCalls / sizeof *kComputeCalls);
}
