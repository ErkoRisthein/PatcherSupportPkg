// Encoder calls newer than the drivers, which Metal's own classes answer with an exception ("unrecognized selector"). LEGACY_METAL_ENCODER_CALLS=0
// turns both parts off. (s99)
// - Vertex buffers bound with a stride (macOS 14): MoltenVK 1.4 binds every one so, whatever the GPU, then drops its encoder on the
//   exception and Metal ends the app (RetroArch). They are bound without it: the pipeline's own stride counts, which is the same unless
//   the pipeline asks for a dynamic one, which these devices say they don't support.
// - Bindings for the object and mesh stages (macOS 13): wgpu sets its immediates for every stage. These GPUs have no such pipelines, so
//   there is nothing to bind to. Mesh draws still throw.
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
static void bindNothing(id self, SEL _cmd) {}

typedef struct { const char *selector; IMP implementation; } Call;
static const Call kRenderCalls[] = {
    {"setVertexBuffer:offset:attributeStride:atIndex:", (IMP)setVertexBuffer},
    {"setVertexBufferOffset:attributeStride:atIndex:", (IMP)setVertexBufferOffset},
    {"setVertexBuffers:offsets:attributeStrides:withRange:", (IMP)setVertexBuffers},
    {"setVertexBytes:length:attributeStride:atIndex:", (IMP)setVertexBytes},
    {"setObjectBytes:length:atIndex:", (IMP)bindNothing}, {"setObjectBuffer:offset:atIndex:", (IMP)bindNothing},
    {"setObjectBufferOffset:atIndex:", (IMP)bindNothing}, {"setObjectBuffers:offsets:withRange:", (IMP)bindNothing},
    {"setObjectTexture:atIndex:", (IMP)bindNothing}, {"setObjectTextures:withRange:", (IMP)bindNothing},
    {"setObjectSamplerState:atIndex:", (IMP)bindNothing}, {"setObjectSamplerStates:withRange:", (IMP)bindNothing},
    {"setObjectSamplerState:lodMinClamp:lodMaxClamp:atIndex:", (IMP)bindNothing},
    {"setObjectSamplerStates:lodMinClamps:lodMaxClamps:withRange:", (IMP)bindNothing},
    {"setObjectThreadgroupMemoryLength:atIndex:", (IMP)bindNothing},
    {"setMeshBytes:length:atIndex:", (IMP)bindNothing}, {"setMeshBuffer:offset:atIndex:", (IMP)bindNothing},
    {"setMeshBufferOffset:atIndex:", (IMP)bindNothing}, {"setMeshBuffers:offsets:withRange:", (IMP)bindNothing},
    {"setMeshTexture:atIndex:", (IMP)bindNothing}, {"setMeshTextures:withRange:", (IMP)bindNothing},
    {"setMeshSamplerState:atIndex:", (IMP)bindNothing}, {"setMeshSamplerStates:withRange:", (IMP)bindNothing},
    {"setMeshSamplerState:lodMinClamp:lodMaxClamp:atIndex:", (IMP)bindNothing},
    {"setMeshSamplerStates:lodMinClamps:lodMaxClamps:withRange:", (IMP)bindNothing},
};
static const Call kComputeCalls[] = {
    {"setBuffer:offset:attributeStride:atIndex:", (IMP)setBuffer},
    {"setBufferOffset:attributeStride:atIndex:", (IMP)setBufferOffset},
    {"setBuffers:offsets:attributeStrides:withRange:", (IMP)setBuffers},
    {"setBytes:length:attributeStride:atIndex:", (IMP)setBytes},
};

// Only to the driver's class, over Metal's throwing method, whose type encoding it takes: other GPUs' encoders keep theirs.
static void answerCalls(const char *encoder, const Call *calls, size_t count) {
    Class class = objc_getClass(encoder);
    if (!class) return;
    unsigned added = 0;
    for (size_t i = 0; i < count; i++) {
        SEL selector = sel_registerName(calls[i].selector);
        Method inherited = class_getInstanceMethod(class, selector);
        if (inherited) added += class_addMethod(class, selector, calls[i].implementation, method_getTypeEncoding(inherited));
    }
    if (added) report("%s: %u newer calls answered", encoder, added);
}

void installNewerEncoderCalls(void) {
    if (switchedOff("LEGACY_METAL_ENCODER_CALLS")) return;
    static const char *const kRenderEncoders[] = {"NVMTLRenderCommandEncoder_KEPLER_A", "NVMTLRenderCommandEncoder_KEPLER_B", "MTLIGAccelRenderCommandEncoder"};
    static const char *const kComputeEncoders[] = {"NVMTLComputeCommandEncoder_KEPLER_COMPUTE_A", "NVMTLComputeCommandEncoder_KEPLER_COMPUTE_B", "MTLIGAccelComputeCommandEncoder"};
    for (size_t i = 0; i < sizeof kRenderEncoders / sizeof *kRenderEncoders; i++)
        answerCalls(kRenderEncoders[i], kRenderCalls, sizeof kRenderCalls / sizeof *kRenderCalls);  // adds nothing the second time
    for (size_t i = 0; i < sizeof kComputeEncoders / sizeof *kComputeEncoders; i++)
        answerCalls(kComputeEncoders[i], kComputeCalls, sizeof kComputeCalls / sizeof *kComputeCalls);
}
