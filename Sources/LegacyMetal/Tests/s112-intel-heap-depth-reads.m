// s112-intel-heap-depth-reads: on Ivy Bridge shaders don't see what passes drew into a depth texture from a heap, with the driver's own code
// too: it stays in the HiZ, which the kernel driver writes out only for textures with memory of their own. Fix: LegacyMetalCompat/
// IntelDepthWriteOut.m copies a texel out, which makes it do that, before other work. Checks, for five shapes of Depth32Float and Depth16Unorm:
// depth read by a fragment function in the next pass and in the next command buffer, by a compute function, and by the pass that tests it; and
// that a buffer in the memory of a depth texture that is done with (makeAliasable) keeps what a copy writes there. Argument: GPU name.
#import "repro.h"

static const char *const bug = "s112-intel-heap-depth-reads";
enum { kSize = 64 };
enum { NextPass, NextBuffer, ByCompute, SamePass, Reads };
static const char *const kReads[Reads] = {"the next pass", "the next command buffer", "a compute function", "the pass that tests it"};
typedef struct { const char *name; MTLTextureType type; NSUInteger slices, levels, samples; } Shape;
static const Shape kShapes[] = {{"2D", MTLTextureType2D, 1, 1, 1}, {"mipmapped 2D", MTLTextureType2D, 1, 3, 1}, {"2D array", MTLTextureType2DArray, 3, 1, 1},
                                {"cube", MTLTextureTypeCube, 6, 1, 1}, {"multisampled", MTLTextureType2DMultisample, 1, 1, 4}};
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 full(uint i [[vertex_id]], constant float &z [[buffer(0)]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, z, 1); }\n"
    "fragment float show(float4 p [[position]], depth2d_array<float> t [[texture(0)]], constant uint &slice [[buffer(0)]]) { return t.read(uint2(p.xy), slice); }\n"
    "fragment float showSample(float4 p [[position]], depth2d_ms<float> t [[texture(0)]]) { return t.read(uint2(p.xy), 3); }\n"
    "kernel void look(uint2 at [[thread_position_in_grid]], depth2d_array<float> t [[texture(0)]], constant uint &slice [[buffer(0)]], device float *o [[buffer(1)]]) {\n"
    "    o[at.y * 64 + at.x] = t.read(at, slice); }\n"
    "kernel void lookAtSample(uint2 at [[thread_position_in_grid]], depth2d_ms<float> t [[texture(0)]], device float *o [[buffer(1)]]) { o[at.y * 64 + at.x] = t.read(at, 3); }\n";
typedef struct { id<MTLRenderPipelineState> draw, show, showTesting; id<MTLComputePipelineState> look; id<MTLDepthStencilState> less, only; } States;
typedef struct { float cleared, drawn; } Depths;

static id<MTLHeap> heapFor(id<MTLDevice> dev, MTLTextureDescriptor *d) {
    MTLHeapDescriptor *h = [MTLHeapDescriptor new];
    h.size = [dev heapTextureSizeAndAlignWithDescriptor:d].size, h.storageMode = MTLStorageModePrivate, h.hazardTrackingMode = MTLHazardTrackingModeTracked;
    return [dev newHeapWithDescriptor:h];
}
static MTLTextureDescriptor *depthTexture(Shape shape, MTLPixelFormat format) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = shape.type, d.pixelFormat = format, d.width = d.height = kSize, d.mipmapLevelCount = shape.levels, d.sampleCount = shape.samples;
    d.arrayLength = shape.type == MTLTextureType2DArray ? shape.slices : 1;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return d;
}
static void triangle(id<MTLRenderCommandEncoder> encoder, float depth) {
    [encoder setVertexBytes:&depth length:sizeof depth atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
static MTLRenderPassDescriptor *passOn(id<MTLTexture> texture, NSUInteger slice, MTLLoadAction load, float clear) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = texture, pass.depthAttachment.slice = slice, pass.depthAttachment.clearDepth = clear;
    pass.depthAttachment.loadAction = load, pass.depthAttachment.storeAction = MTLStoreActionStore;
    return pass;
}
// The left half gets nearer depth than the clear, in a pass that loads it: multisampled depth is lost there
static void drawHalf(id<MTLCommandBuffer> cb, States s, id<MTLTexture> texture, NSUInteger slice, Depths depths) {
    [[cb renderCommandEncoderWithDescriptor:passOn(texture, slice, MTLLoadActionClear, depths.cleared)] endEncoding];
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:passOn(texture, slice, MTLLoadActionLoad, 0)];
    [encoder setRenderPipelineState:s.draw];
    [encoder setDepthStencilState:s.less];
    [encoder setScissorRect:(MTLScissorRect){0, 0, kSize / 2, kSize}];
    triangle(encoder, depths.drawn);
}
static BOOL isRight(const float *got, Depths depths) {
    for (int i = 0; i < kSize * kSize; i++)
        if (fabsf(got[i] - (i % kSize < kSize / 2 ? depths.drawn : depths.cleared)) > 1e-4f) return NO;
    return YES;
}
static NSString *wrongRead(id<MTLCommandQueue> queue, States s, Shape shape, id<MTLTexture> texture, NSUInteger slice, int read, Depths depths) {
    id<MTLDevice> dev = queue.device;
    const BOOL multisampled = shape.samples > 1;
    id<MTLTexture> view = multisampled ? texture : [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2DArray
                                                                                   levels:NSMakeRange(0, 1) slices:NSMakeRange(0, shape.slices)];
    const uint32_t index = (uint32_t)slice;
    id<MTLBuffer> out = [dev newBufferWithLength:kSize * kSize * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    for (NSUInteger i = 0; i < shape.slices; i++) drawHalf(cb, s, texture, i, i == slice ? depths : (Depths){depths.drawn, depths.cleared / 2});
    if (read == NextBuffer) { [cb commit]; cb = [queue commandBuffer]; }
    if (read == ByCompute) {
        id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
        [encoder setComputePipelineState:s.look];
        [encoder setTexture:view atIndex:0];
        [encoder setBytes:&index length:sizeof index atIndex:0];
        [encoder setBuffer:out offset:0 atIndex:1];
        [encoder dispatchThreadgroups:MTLSizeMake(kSize / 8, kSize / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [encoder endEncoding];
    } else {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:kSize height:kSize mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = read == SamePass ? passOn(texture, slice, MTLLoadActionLoad, 0) : [MTLRenderPassDescriptor renderPassDescriptor];
        id<MTLTexture> target = pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:d];
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
        [encoder setRenderPipelineState:read == SamePass ? s.showTesting : s.show];
        if (read == SamePass) [encoder setDepthStencilState:s.only];
        [encoder setFragmentTexture:view atIndex:0];
        [encoder setFragmentBytes:&index length:sizeof index atIndex:0];
        triangle(encoder, 0);
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1)
                     toBuffer:out destinationOffset:0 destinationBytesPerRow:kSize * 4 destinationBytesPerImage:kSize * kSize * 4];
        [blit endEncoding];
    }
    if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
    return isRight(out.contents, depths) ? nil : [NSString stringWithFormat:@"%s doesn't see the depth drawn into slice %lu", kReads[read], slice];
}
// A depth texture is drawn and given up; then a buffer takes its memory. Nothing of the depth may land there afterwards.
static NSString *overwritten(id<MTLCommandQueue> queue, States s, Shape shape, MTLPixelFormat format, Depths depths) {
    MTLTextureDescriptor *d = depthTexture(shape, format);
    id<MTLHeap> heap = heapFor(queue.device, d);
    const NSUInteger length = heap.size;
    id<MTLBuffer> wanted = [queue.device newBufferWithLength:length options:0], got = [queue.device newBufferWithLength:length options:0];
    memset(wanted.contents, 0x5a, length);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLTexture> texture = [heap newTextureWithDescriptor:d];
    drawHalf(cb, s, texture, 0, depths);
    [texture makeAliasable];
    id<MTLBuffer> next = [heap newBufferWithLength:length options:MTLResourceStorageModePrivate];
    if (!next) return @"no buffer in the memory of a texture that was given up";
    for (int out = 0; out < 2; out++) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromBuffer:out ? next : wanted sourceOffset:0 toBuffer:out ? got : next destinationOffset:0 size:length];
        [blit endEncoding];
    }
    if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
    return memcmp(got.contents, wanted.contents, length) ? @"the buffer that took its memory was written over" : nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    MTLDepthStencilDescriptor *test = [MTLDepthStencilDescriptor new];
    test.depthCompareFunction = MTLCompareFunctionLess;
    id<MTLDepthStencilState> only = [dev newDepthStencilStateWithDescriptor:test];
    test.depthWriteEnabled = YES;
    id<MTLDepthStencilState> less = [dev newDepthStencilStateWithDescriptor:test];
    int count = 0;
    for (int f = 0; f < 2; f++) for (size_t n = 0; n < sizeof kShapes / sizeof *kShapes; n++) {
        const Shape shape = kShapes[n];
        const MTLPixelFormat format = f ? MTLPixelFormatDepth16Unorm : MTLPixelFormatDepth32Float;
        const BOOL multisampled = shape.samples > 1;
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"], p.depthAttachmentPixelFormat = format, p.rasterSampleCount = shape.samples;
        States s = {.less = less, .only = only};
        s.draw = [dev newRenderPipelineStateWithDescriptor:p error:&error];
        p.fragmentFunction = [library newFunctionWithName:multisampled ? @"showSample" : @"show"], p.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
        p.rasterSampleCount = 1;
        s.showTesting = [dev newRenderPipelineStateWithDescriptor:p error:&error];
        p.depthAttachmentPixelFormat = MTLPixelFormatInvalid;
        s.show = [dev newRenderPipelineStateWithDescriptor:p error:&error];
        s.look = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:multisampled ? @"lookAtSample" : @"look"] error:&error];
        if (!s.draw || !s.show || !s.showTesting || !s.look) return FAIL(bug, "%s: no pipeline: %s", name, error.localizedDescription.UTF8String);
        MTLTextureDescriptor *d = depthTexture(shape, format);
        for (int read = 0; read < Reads; read++) for (NSUInteger slice = 0; slice < shape.slices; slice++) @autoreleasepool {
            if (read == SamePass && multisampled) continue;  // its samples would need a target of as many
            const Depths depths = {(40 + count % 13) / 64.f, (4 + count % 23) / 64.f};
            count++;
            NSString *wrong = wrongRead(queue, s, shape, [heapFor(dev, d) newTextureWithDescriptor:d], slice, read, depths);
            if (wrong) return FAIL(bug, "%s: %s %s from a heap: %s", name, shape.name, f ? "Depth16Unorm" : "Depth32Float", wrong.UTF8String);
        }
        NSString *wrong = overwritten(queue, s, shape, format, (Depths){0.75, 0.25});
        if (wrong) return FAIL(bug, "%s: %s %s from a heap: %s", name, shape.name, f ? "Depth16Unorm" : "Depth32Float", wrong.UTF8String);
    }
    return PASS(bug, "%s: %d reads of depth textures from heaps see what was drawn, and their memory can be used again", name, count);
}}
