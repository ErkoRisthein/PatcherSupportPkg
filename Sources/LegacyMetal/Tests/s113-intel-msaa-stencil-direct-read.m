// s113-intel-msaa-stencil-direct-read: shaders given a multisampled Stencil8 texture itself, not a view of it, must read its stencil. The fix for
// s40 makes such textures as Depth32Float_Stencil8 on Intel, and shaders read their depth. Fix: LegacyMetalCompat IntelTextures.m.
// Checks: stencil drawn into one sample at a time, in 4x textures of four sizes, their own and from heaps, read by a kernel, a vertex and a fragment function, through an argument
// buffer, after a pass that loads and tests it, and after a copy into another such texture. Argument: GPU name.
#import "repro.h"

static const char *const bug = "s113-intel-msaa-stencil-direct-read";
enum { kSamples = 4, kClear = 3, kKept = 200 };
static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 fullScreen(uint id [[vertex_id]]) { float2 p = float2((id << 1) & 2, id & 2); return float4(p * 2 - 1, 0, 1); }\n"
    "struct Only { uint mask [[sample_mask]]; };\n"
    "fragment Only drawOneSample(constant uint &sample [[buffer(0)]]) { return { 1u << sample }; }\n"
    "fragment void drawNothing() {}\n"
    "struct Holder { texture2d_ms<uint> stencil [[id(0)]]; };\n"
    "static void store(texture2d_ms<uint> stencil, device uint *read, uint texel) {\n"
    "    uint2 at = uint2(texel % stencil.get_width(), texel / stencil.get_width());\n"
    "    for (uint i = 0; i < stencil.get_num_samples(); i++) read[texel * 4 + i] = stencil.read(at, i).x;\n"
    "}\n"
    "kernel void inKernel(texture2d_ms<uint> stencil [[texture(0)]], device uint *read [[buffer(0)]], uint texel [[thread_position_in_grid]]) { store(stencil, read, texel); }\n"
    "kernel void inArgumentBuffer(constant Holder &holder [[buffer(1)]], device uint *read [[buffer(0)]], uint texel [[thread_position_in_grid]]) { store(holder.stencil, read, texel); }\n"
    "vertex void inVertex(texture2d_ms<uint> stencil [[texture(0)]], device uint *read [[buffer(0)]], uint texel [[vertex_id]]) { store(stencil, read, texel); }\n"
    "fragment void inFragment(float4 at [[position]], texture2d_ms<uint> stencil [[texture(0)]], device uint *read [[buffer(0)]]) {\n"
    "    store(stencil, read, uint(at.y) * stencil.get_width() + uint(at.x));\n"
    "}\n";
static uint32_t drawnStencil(NSUInteger sample) { return (uint32_t)sample * 16 + 1; }  // sample 3 is left to the clear
static uint32_t expectedStencil(NSUInteger sample) { return sample == kSamples - 1 ? kClear : drawnStencil(sample); }

static id<MTLTexture> stencilTexture(id<MTLDevice> device, MTLSize size, BOOL inHeap) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatStencil8 width:size.width height:size.height mipmapped:NO];
    descriptor.textureType = MTLTextureType2DMultisample;
    descriptor.sampleCount = kSamples;
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    if (!inHeap) return [device newTextureWithDescriptor:descriptor];
    MTLHeapDescriptor *heap = [MTLHeapDescriptor new];
    heap.size = [device heapTextureSizeAndAlignWithDescriptor:descriptor].size;
    heap.storageMode = MTLStorageModePrivate;
    heap.hazardTrackingMode = MTLHazardTrackingModeTracked;
    return [[device newHeapWithDescriptor:heap] newTextureWithDescriptor:descriptor];
}
static id<MTLRenderPipelineState> renderPipeline(id<MTLLibrary> library, NSString *vertexName, NSString *fragmentName, BOOL intoStencil) {
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:vertexName];
    descriptor.fragmentFunction = fragmentName ? [library newFunctionWithName:fragmentName] : nil;
    descriptor.rasterizationEnabled = fragmentName != nil;
    if (intoStencil) descriptor.stencilAttachmentPixelFormat = MTLPixelFormatStencil8, descriptor.rasterSampleCount = kSamples;
    else descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;  // written by none; plain rc.6 wants a target
    NSError *error = nil;
    id<MTLRenderPipelineState> state = [library.device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (!state) fprintf(stderr, "%s: %s\n", vertexName.UTF8String, error.localizedDescription.UTF8String);
    return state;
}
static id<MTLDepthStencilState> stencilState(id<MTLDevice> device, MTLCompareFunction compare) {
    MTLDepthStencilDescriptor *descriptor = [MTLDepthStencilDescriptor new];
    descriptor.frontFaceStencil.stencilCompareFunction = compare;
    descriptor.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
    descriptor.backFaceStencil = descriptor.frontFaceStencil;
    return [device newDepthStencilStateWithDescriptor:descriptor];
}
static id<MTLRenderCommandEncoder> stencilPass(id<MTLCommandBuffer> commands, id<MTLTexture> texture, MTLLoadAction load) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.stencilAttachment.texture = texture;
    pass.stencilAttachment.loadAction = load;
    pass.stencilAttachment.clearStencil = kClear;
    pass.stencilAttachment.storeAction = MTLStoreActionStore;
    return [commands renderCommandEncoderWithDescriptor:pass];
}

static NSString *wrongTexel(id<MTLBuffer> buffer, MTLSize size) {
    const uint32_t *read = buffer.contents;
    for (NSUInteger i = 0; i < size.width * size.height * kSamples; i++)
        if (read[i] != expectedStencil(i % kSamples))
            return [NSString stringWithFormat:@"sample %lu at %lu,%lu is %u, not %u", (unsigned long)(i % kSamples), (unsigned long)(i / kSamples % size.width),
                                              (unsigned long)(i / kSamples / size.width), read[i], expectedStencil(i % kSamples)];
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        const char *name = device.name.UTF8String;
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error];
        if (!library) return FAIL(bug, "compile: %s", error.localizedDescription.UTF8String);
        id<MTLRenderPipelineState> drawOneSample = renderPipeline(library, @"fullScreen", @"drawOneSample", YES), drawNothing = renderPipeline(library, @"fullScreen", @"drawNothing", YES);
        id<MTLRenderPipelineState> inVertex = renderPipeline(library, @"inVertex", nil, NO), inFragment = renderPipeline(library, @"fullScreen", @"inFragment", NO);
        id<MTLComputePipelineState> inKernel = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:&error];
        id<MTLFunction> argumentReader = [library newFunctionWithName:@"inArgumentBuffer"];
        id<MTLComputePipelineState> inArgumentBuffer = [device newComputePipelineStateWithFunction:argumentReader error:&error];
        if (!drawOneSample || !drawNothing || !inVertex || !inFragment || !inKernel || !inArgumentBuffer) return FAIL(bug, "%s: no pipeline", name);
        id<MTLCommandQueue> queue = [device newCommandQueue];
        const MTLSize sizes[] = {{16, 16, 1}, {100, 60, 1}, {256, 128, 1}, {37, 90, 1}};
        for (int inHeap = 0; inHeap < 2; inHeap++) for (int s = 0; s < 4; s++) {
            const MTLSize size = sizes[s];
            const char *const where = inHeap ? "from a heap" : "with memory of its own";
            const NSUInteger texels = size.width * size.height;
            id<MTLTexture> texture = stencilTexture(device, size, inHeap), copy = stencilTexture(device, size, inHeap);
            if (!texture || !copy) return FAIL(bug, "%s, %lux%lu, %s: no texture", name, (unsigned long)size.width, (unsigned long)size.height, where);
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLRenderCommandEncoder> drawing = stencilPass(commands, texture, MTLLoadActionClear);
            [drawing setRenderPipelineState:drawOneSample];
            [drawing setDepthStencilState:stencilState(device, MTLCompareFunctionAlways)];
            for (uint32_t sample = 0; sample < kSamples - 1; sample++) {
                [drawing setStencilReferenceValue:drawnStencil(sample)];
                [drawing setFragmentBytes:&sample length:sizeof sample atIndex:0];
                [drawing drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
            [drawing endEncoding];
            id<MTLRenderCommandEncoder> testing = stencilPass(commands, texture, MTLLoadActionLoad);  // passes nowhere: no sample has kKept
            [testing setRenderPipelineState:drawNothing];
            [testing setDepthStencilState:stencilState(device, MTLCompareFunctionEqual)];
            [testing setStencilReferenceValue:kKept];
            [testing drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [testing endEncoding];
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:size toTexture:copy destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            if (!reproRun(commands)) return FAIL(bug, "%s, %lux%lu, %s: drawing failed", name, (unsigned long)size.width, (unsigned long)size.height, where);

            enum Reader { Kernel, CopyInKernel, ViewInKernel, ArgumentBuffer, Vertex, Fragment, Readers };
            static const char *const readers[] = {"a kernel", "a kernel, from a copy,", "a kernel, through a view in the texture's own format,", "a kernel, through an argument buffer,", "a vertex function", "a fragment function"};
            id<MTLTexture> sameFormatView = [texture newTextureViewWithPixelFormat:texture.pixelFormat];
            for (int reader = Kernel; reader < Readers; reader++) {
                id<MTLBuffer> read = [device newBufferWithLength:texels * kSamples * sizeof(uint32_t) options:MTLResourceStorageModeShared];
                memset(read.contents, 0xff, read.length);
                commands = [queue commandBuffer];
                if (reader <= ArgumentBuffer) {
                    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
                    [encoder setComputePipelineState:reader == ArgumentBuffer ? inArgumentBuffer : inKernel];
                    [encoder setTexture:reader == CopyInKernel ? copy : reader == ViewInKernel ? sameFormatView : texture atIndex:0];
                    [encoder setBuffer:read offset:0 atIndex:0];
                    if (reader == ArgumentBuffer) {
                        id<MTLArgumentEncoder> arguments = [argumentReader newArgumentEncoderWithBufferIndex:1];
                        id<MTLBuffer> holder = [device newBufferWithLength:arguments.encodedLength options:MTLResourceStorageModeShared];
                        [arguments setArgumentBuffer:holder offset:0];
                        [arguments setTexture:texture atIndex:0];
                        [encoder setBuffer:holder offset:0 atIndex:1];
                        [encoder useResource:texture usage:MTLResourceUsageRead];
                    }
                    [encoder dispatchThreads:MTLSizeMake(texels, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                    [encoder endEncoding];
                } else {
                    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                    MTLTextureDescriptor *target = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:size.width height:size.height mipmapped:NO];
                    target.usage = MTLTextureUsageRenderTarget;
                    target.storageMode = MTLStorageModePrivate;
                    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:target];
                    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
                    [encoder setRenderPipelineState:reader == Vertex ? inVertex : inFragment];
                    [encoder setVertexTexture:texture atIndex:0];
                    [encoder setVertexBuffer:read offset:0 atIndex:0];
                    [encoder setFragmentTexture:texture atIndex:0];
                    [encoder setFragmentBuffer:read offset:0 atIndex:0];
                    [encoder drawPrimitives:reader == Vertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:reader == Vertex ? texels : 3];
                    [encoder endEncoding];
                }
                if (!reproRun(commands)) return FAIL(bug, "%s, %lux%lu, %s: %s failed", name, (unsigned long)size.width, (unsigned long)size.height, where, readers[reader]);
                NSString *wrong = wrongTexel(read, size);
                if (wrong) return FAIL(bug, "%s, %lux%lu, %s: %s reads the wrong stencil: %s", name, (unsigned long)size.width, (unsigned long)size.height, where, readers[reader], wrong.UTF8String);
            }
        }
        return PASS(bug, "%s: 4x stencil textures of four sizes, their own and from heaps, read right in kernels, vertex and fragment functions, through an argument buffer, a view and after a copy", name);
    }
}
