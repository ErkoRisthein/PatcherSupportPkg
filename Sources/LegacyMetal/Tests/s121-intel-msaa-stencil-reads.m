// s121-intel-msaa-stencil-reads: vertex and fragment functions must see the stencil that passes before them drew into a multisampled texture.
// Ivy Bridge's driver brings it to where shaders read it for compute functions only; the others got what was there before, or 0. Fix:
// LegacyMetalCompat (IntelDepthWriteOut.m), a compute read first.
// Checks: Stencil8 and Depth32Float_Stencil8, 4 and 8 samples, four sizes; cleared, cleared and half drawn over, and drawn over again in a pass that
// loads, into the texture itself and through a view of it; read by a kernel, a vertex and a fragment function in the same command buffer and in the
// next; every sample. Argument: GPU name.
#import "repro.h"

typedef enum { kCleared, kDrawn, kDrawnAgain, kHistories } History;
typedef enum { kKernel, kVertex, kFragment, kReaders } Reader;
static const char *const kHistoryNames[] = {"cleared", "drawn", "drawn over loaded"}, *const kReaderNames[] = {"kernel", "vertex", "fragment"};
static const MTLSize kSizes[] = {{64, 64, 1}, {100, 37, 1}, {33, 18, 1}, {257, 90, 1}};
enum { kValues = 80 };  // for each of the three below
static uint32_t round_;  // of the test: every texture gets other values, so that leftovers of the one before don't look right

static uint32_t clearedTo(void) { return 1 + round_ % kValues; }
static uint32_t firstValue(void) { return clearedTo() + kValues; }
static uint32_t secondValue(void) { return clearedTo() + 2 * kValues; }

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;

static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 fullScreen(uint id [[vertex_id]]) { return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0.5, 1); }\n"
    "static void readAll(texture2d_ms<uint> t, device uint *out, uint2 at) {\n"
    "    const uint samples = t.get_num_samples();\n"
    "    for (uint s = 0; s < samples; s++) out[(at.y * t.get_width() + at.x) * samples + s] = t.read(at, s).x;\n"
    "}\n"
    "kernel void inKernel(texture2d_ms<uint> t [[texture(0)]], device uint *out [[buffer(0)]], uint2 at [[thread_position_in_grid]]) { readAll(t, out, at); }\n"
    "vertex void inVertex(uint id [[vertex_id]], texture2d_ms<uint> t [[texture(0)]], device uint *out [[buffer(0)]]) {\n"
    "    readAll(t, out, uint2(id % t.get_width(), id / t.get_width()));\n"
    "}\n"
    "fragment void inFragment(float4 at [[position]], texture2d_ms<uint> t [[texture(0)]], device uint *out [[buffer(0)]]) { readAll(t, out, uint2(at.xy)); }\n";

static id<MTLRenderPipelineState> newPipeline(NSString *vertex, NSString *fragment, MTLPixelFormat stencil, NSUInteger samples) {  // stencil or a color
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:vertex];
    d.fragmentFunction = fragment ? [library newFunctionWithName:fragment] : nil;
    d.rasterizationEnabled = ![vertex isEqual:@"inVertex"];
    if (stencil) d.stencilAttachmentPixelFormat = stencil;
    else d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    if (stencil == MTLPixelFormatDepth32Float_Stencil8) d.depthAttachmentPixelFormat = stencil;
    d.rasterSampleCount = samples;
    return [dev newRenderPipelineStateWithDescriptor:d error:NULL];
}
static id<MTLTexture> newTarget(MTLPixelFormat format, MTLSize size, NSUInteger samples, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:size.width height:size.height mipmapped:NO];
    if (samples > 1) d.textureType = MTLTextureType2DMultisample, d.sampleCount = samples;
    d.usage = usage;
    d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}
static id<MTLDepthStencilState> replacing(void) {
    MTLStencilDescriptor *stencil = [MTLStencilDescriptor new];
    stencil.depthStencilPassOperation = MTLStencilOperationReplace;
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
    d.frontFaceStencil = d.backFaceStencil = stencil;
    return [dev newDepthStencilStateWithDescriptor:d];
}

// the upper half of the first drawing, the left half of the second
static uint32_t expected(History history, MTLSize size, NSUInteger x, NSUInteger y) {
    if (history == kDrawnAgain && x < size.width / 2) return secondValue();
    return history != kCleared && y < size.height / 2 ? firstValue() : clearedTo();
}
static void drawPass(id<MTLCommandBuffer> commands, id<MTLTexture> texture, BOOL hasDepth, id<MTLRenderPipelineState> pipeline, BOOL loads, MTLScissorRect area, uint32_t value) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.stencilAttachment.texture = texture;
    pass.stencilAttachment.loadAction = loads ? MTLLoadActionLoad : MTLLoadActionClear;
    pass.stencilAttachment.storeAction = MTLStoreActionStore;
    pass.stencilAttachment.clearStencil = clearedTo();
    if (hasDepth) {
        pass.depthAttachment.texture = texture;
        pass.depthAttachment.loadAction = pass.stencilAttachment.loadAction;
        pass.depthAttachment.storeAction = MTLStoreActionStore;
    }
    id<MTLRenderCommandEncoder> render = [commands renderCommandEncoderWithDescriptor:pass];
    if (area.width && area.height) {
        [render setRenderPipelineState:pipeline];
        [render setDepthStencilState:replacing()];
        [render setStencilReferenceValue:value];
        [render setScissorRect:area];
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [render endEncoding];
}
static void encodeRead(id<MTLCommandBuffer> commands, id<MTLTexture> stencil, Reader reader, id<MTLBuffer> out) {
    if (reader == kKernel) {
        id<MTLComputeCommandEncoder> compute = [commands computeCommandEncoder];
        [compute setComputePipelineState:[dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:NULL]];
        [compute setTexture:stencil atIndex:0];
        [compute setBuffer:out offset:0 atIndex:0];
        [compute dispatchThreads:MTLSizeMake(stencil.width, stencil.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        return [compute endEncoding];
    }
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = newTarget(MTLPixelFormatR8Unorm, MTLSizeMake(stencil.width, stencil.height, 1), 1, MTLTextureUsageRenderTarget);
    id<MTLRenderCommandEncoder> render = [commands renderCommandEncoderWithDescriptor:pass];
    if (reader == kVertex) {
        [render setRenderPipelineState:newPipeline(@"inVertex", nil, MTLPixelFormatInvalid, 1)];
        [render setVertexTexture:stencil atIndex:0];
        [render setVertexBuffer:out offset:0 atIndex:0];
        [render drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:stencil.width * stencil.height];
    } else {
        [render setRenderPipelineState:newPipeline(@"fullScreen", @"inFragment", MTLPixelFormatInvalid, 1)];
        [render setFragmentTexture:stencil atIndex:0];
        [render setFragmentBuffer:out offset:0 atIndex:0];
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [render endEncoding];
}

static long wrongSamples(MTLPixelFormat format, NSUInteger samples, MTLSize size, History history, Reader reader, BOOL inNextBuffer, BOOL throughView) {  // -1: the GPU failed
    const MTLTextureUsage usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> texture = newTarget(format, size, samples, usage);
    id<MTLTexture> stencil = format == MTLPixelFormatStencil8 ? texture : [texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    id<MTLTexture> target = throughView ? [texture newTextureViewWithPixelFormat:format] : texture;
    const BOOL hasDepth = format == MTLPixelFormatDepth32Float_Stencil8;
    id<MTLRenderPipelineState> drawing = newPipeline(@"fullScreen", nil, format, samples);
    id<MTLBuffer> out = [dev newBufferWithLength:size.width * size.height * samples * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    drawPass(commands, target, hasDepth, drawing, NO, history == kCleared ? (MTLScissorRect){0} : (MTLScissorRect){0, 0, size.width, size.height / 2}, firstValue());
    if (history == kDrawnAgain) drawPass(commands, target, hasDepth, drawing, YES, (MTLScissorRect){0, 0, size.width / 2, size.height}, secondValue());
    if (inNextBuffer) [commands commit], commands = [queue commandBuffer];
    encodeRead(commands, stencil, reader, out);
    if (!reproRun(commands)) return -1;
    long wrong = 0;
    for (NSUInteger y = 0; y < size.height; y++) for (NSUInteger x = 0; x < size.width; x++) for (NSUInteger s = 0; s < samples; s++)
        wrong += ((uint32_t *)out.contents)[(y * size.width + x) * samples + s] != expected(history, size, x, y);
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "s121-intel-msaa-stencil-reads";
        dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        queue = [dev newCommandQueue];
        NSError *error = nil;
        library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
        int reads = 0, wrongReads = 0;
        NSString *first = nil;
        for (int f = 0; f < 2; f++) for (NSUInteger samples = 4; samples <= 8; samples *= 2) for (int s = 0; s < 4; s++) for (History h = 0; h < kHistories; h++)
            for (Reader r = 0; r < kReaders; r++) for (int next = 0; next < 2; next++) for (int view = 0; view < 2; view++) @autoreleasepool {
                if (![dev supportsTextureSampleCount:samples]) continue;
                const MTLPixelFormat format = f ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatStencil8;
                const long wrong = wrongSamples(format, samples, kSizes[s], h, r, next, view);
                reads++, round_++;
                if (!wrong) continue;
                wrongReads++;
                NSString *what = [NSString stringWithFormat:@"%s with %lu samples, %lux%lu, %s%s, read by a %s function in the %s command buffer: %@", f ? "Depth32Float_Stencil8" : "Stencil8",
                                  samples, kSizes[s].width, kSizes[s].height, kHistoryNames[h], view ? " through a view" : "", kReaderNames[r], next ? "next" : "same", wrong < 0 ? @"the GPU failed" : [NSString stringWithFormat:@"%ld samples wrong", wrong]];
                if (getenv("SHOW")) printf("%s\n", what.UTF8String);
                if (!first) first = what;
            }
        if (wrongReads) return FAIL(bug, "%s: %d of %d reads wrong, first %s", dev.name.UTF8String, wrongReads, reads, first.UTF8String);
        return PASS(bug, "%s: %d reads of multisampled stencil see what was drawn", dev.name.UTF8String, reads);
    }
}
