// s99-newer-encoder-calls: vertex buffers bound with an attributeStride (macOS 14; MoltenVK 1.4 does it on every GPU, RetroArch) and
// bindings for the object and mesh stages (macOS 13; wgpu) threw "unrecognized selector" on the old drivers' encoders.
// Fix: LegacyMetalCompat's NewerEncoderCalls.m (LEGACY_METAL_ENCODER_CALLS=0). Checks that a quad drawn from buffers bound through each of
// the four vertex calls covers the target, that a kernel reads what the four compute calls bind, and that object / mesh bindings
// don't throw. Argument: GPU name.
#import "repro.h"

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct In { float2 p [[attribute(0)]]; float4 c [[attribute(1)]]; }; struct Out { float4 p [[position]]; float4 c; };\n"
    "vertex Out v(In in [[stage_in]]) { return {float4(in.p, 0, 1), in.c}; }\nfragment float4 f(Out in [[stage_in]]) { return in.c; }\n"
    "kernel void k(device const uint *a [[buffer(0)]], device uint *o [[buffer(1)]], uint i [[thread_position_in_grid]]) { o[i] = a[i] + 1; }\n";

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s99-newer-encoder-calls";
    id<MTLDevice> dev = argc > 1 ? reproDevice(argc, argv, "") : MTLCreateSystemDefaultDevice();
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    if (@available(macOS 14.0, *)) {} else return SKIP(bug, "these calls came with macOS 14");
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) return FAIL(bug, "%s: compile: %s", name, err.localizedDescription.UTF8String);
    enum { W = 16, POSITIONS = 5, COLORS = 6, STRIDE = 12 };
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"v"], pd.fragmentFunction = [lib newFunctionWithName:@"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    vd.attributes[0].format = MTLVertexFormatFloat2, vd.attributes[0].bufferIndex = POSITIONS;
    vd.attributes[1].format = MTLVertexFormatFloat4, vd.attributes[1].bufferIndex = COLORS;
    vd.layouts[POSITIONS].stride = STRIDE, vd.layouts[COLORS].stride = 16;
    pd.vertexDescriptor = vd;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    id<MTLComputePipelineState> ks = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err];
    if (!ps || !ks) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
    static const float corners[4][2] = {{-1, -1}, {1, -1}, {-1, 1}, {1, 1}};
    uint8_t quad[4 * STRIDE] = {0};
    float green[4][4];
    for (int i = 0; i < 4; i++) {
        memcpy(quad + i * STRIDE, corners[i], 8);
        green[i][0] = green[i][2] = 0, green[i][1] = green[i][3] = 1;
    }
    enum { AT = 256 };
    id<MTLBuffer> positions = [dev newBufferWithLength:AT + sizeof quad options:MTLResourceStorageModeShared];
    id<MTLBuffer> colors = [dev newBufferWithLength:AT + sizeof green options:MTLResourceStorageModeShared];
    memcpy((char *)positions.contents + AT, quad, sizeof quad), memcpy((char *)colors.contents + AT, green, sizeof green);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:W mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget, td.storageMode = MTLStorageModePrivate;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    const char *ways[] = {"setVertexBuffer:", "setVertexBufferOffset:", "setVertexBuffers:", "setVertexBytes:"};
    for (int way = 0; way < 4; way++) {
        id<MTLTexture> target = [dev newTextureWithDescriptor:td];
        id<MTLBuffer> out = [dev newBufferWithLength:W * W * 4 options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = target, rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
        NSString *thrown = nil;
        @try {
            [e setRenderPipelineState:ps];
            [e setObjectBytes:green length:16 atIndex:0], [e setMeshBytes:green length:16 atIndex:0], [e setObjectBuffer:colors offset:0 atIndex:1];
            [e setMeshBuffer:colors offset:0 atIndex:1], [e setObjectTexture:nil atIndex:0], [e setMeshSamplerState:nil atIndex:0];
            if (way == 0 || way == 1) {
                NSUInteger first = way ? 0 : AT;
                [e setVertexBuffer:positions offset:first attributeStride:STRIDE atIndex:POSITIONS];
                [e setVertexBuffer:colors offset:first attributeStride:16 atIndex:COLORS];
                if (way) [e setVertexBufferOffset:AT attributeStride:STRIDE atIndex:POSITIONS], [e setVertexBufferOffset:AT attributeStride:16 atIndex:COLORS];
            } else if (way == 2) {
                const id<MTLBuffer> both[] = {positions, colors};
                const NSUInteger offsets[] = {AT, AT}, strides[] = {STRIDE, 16};
                [e setVertexBuffers:both offsets:offsets attributeStrides:strides withRange:NSMakeRange(POSITIONS, 2)];
            } else {
                [e setVertexBytes:quad length:sizeof quad attributeStride:STRIDE atIndex:POSITIONS];
                [e setVertexBytes:green length:sizeof green attributeStride:16 atIndex:COLORS];
            }
            [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        } @catch (NSException *x) { thrown = x.reason; }
        [e endEncoding];
        if (thrown) return FAIL(bug, "%s: %s", name, thrown.UTF8String);
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, W, 1)
                     toBuffer:out destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:W * W * 4];
        [blit endEncoding];
        if (!reproRun(cb)) return FAIL(bug, "%s: command buffer failed", name);
        for (int i = 0; i < W * W; i++)
            if (((uint32_t *)out.contents)[i] != 0xff00ff00)
                return FAIL(bug, "%s: %s with a stride: pixel %d is %08x, want ff00ff00", name, ways[way], i, ((uint32_t *)out.contents)[i]);
    }
    for (int way = 0; way < 4; way++) {
        enum { N = 32 };
        id<MTLBuffer> in = [dev newBufferWithLength:AT + N * 4 options:MTLResourceStorageModeShared], out = [dev newBufferWithLength:N * 4 options:MTLResourceStorageModeShared];
        uint32_t *values = (uint32_t *)((char *)in.contents + AT);
        for (uint32_t i = 0; i < N; i++) values[i] = i * 7;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        NSString *thrown = nil;
        @try {
            [e setComputePipelineState:ks];
            const id<MTLBuffer> one[] = {in};
            const NSUInteger offset = AT, stride = 4;
            if (way == 0) [e setBuffer:in offset:AT attributeStride:4 atIndex:0];
            if (way == 1) [e setBuffer:in offset:0 atIndex:0], [e setBufferOffset:AT attributeStride:4 atIndex:0];
            if (way == 2) [e setBuffers:one offsets:&offset attributeStrides:&stride withRange:NSMakeRange(0, 1)];
            if (way == 3) [e setBytes:values length:N * 4 attributeStride:4 atIndex:0];
            [e setBuffer:out offset:0 atIndex:1];
            [e dispatchThreadgroups:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        } @catch (NSException *x) { thrown = x.reason; }
        [e endEncoding];
        if (thrown) return FAIL(bug, "%s: %s", name, thrown.UTF8String);
        if (!reproRun(cb)) return FAIL(bug, "%s: command buffer failed", name);
        for (uint32_t i = 0; i < N; i++)
            if (((uint32_t *)out.contents)[i] != i * 7 + 1) return FAIL(bug, "%s: compute call %d with a stride: thread %u wrong", name, way, i);
    }
    return PASS(bug, "%s: buffers bound with an attribute stride are read (4 vertex and 4 compute calls), and object / mesh bindings are ignored", name);
}}
