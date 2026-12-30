// n63-kepler-depth-layer-views: Kepler's driver keeps one ZCULL region (coarse depth test) for a depth texture and all its views, so depth drawn
// into one layer, then into another through a view, then into the first again was tested against the other layer's values: pixels drawn that are
// hidden, or missing. Fix: LegacyMetalCompat/Kepler.m, item 90. Checks: 2D array, cube and cube array textures with the first layer used directly
// or through a view and the other through a 2D or array view, with nearer and farther depth there, with ordinary and parallel encoders and in one
// command buffer or three. (Levels: s105.) Argument: GPU name.
#import "repro.h"

enum { kSize = 64 };
static id<MTLRenderPipelineState> pipeline;
static id<MTLDepthStencilState> less;
static void pass(id<MTLCommandBuffer> cb, id<MTLTexture> target, NSUInteger slice, float clear, float depth, BOOL parallel) {
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    d.depthAttachment.texture = target, d.depthAttachment.slice = slice, d.depthAttachment.storeAction = MTLStoreActionStore;
    d.depthAttachment.loadAction = clear < 0 ? MTLLoadActionLoad : MTLLoadActionClear, d.depthAttachment.clearDepth = MAX(clear, 0);
    id<MTLParallelRenderCommandEncoder> parent = parallel ? [cb parallelRenderCommandEncoderWithDescriptor:d] : nil;
    id<MTLRenderCommandEncoder> encoder = parallel ? [parent renderCommandEncoder] : [cb renderCommandEncoderWithDescriptor:d];
    if (clear < 0) {
        [encoder setRenderPipelineState:pipeline];
        [encoder setDepthStencilState:less];
        [encoder setVertexBytes:&depth length:sizeof depth atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [encoder endEncoding];
    [parent endEncoding];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n63-kepler-depth-layer-views";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 full(uint i [[vertex_id]], constant float &z [[buffer(0)]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, z, 1); }"
                                               options:nil error:&error];
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [library newFunctionWithName:@"full"], p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    pipeline = library ? [dev newRenderPipelineStateWithDescriptor:p error:&error] : nil;
    if (!pipeline) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    MTLDepthStencilDescriptor *state = [MTLDepthStencilDescriptor new];
    state.depthWriteEnabled = YES, state.depthCompareFunction = MTLCompareFunctionLess;
    less = [dev newDepthStencilStateWithDescriptor:state];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    const struct { MTLTextureType type; NSUInteger length, slices; const char *name; } shapes[] = {
        {MTLTextureType2DArray, 4, 4, "2D array"}, {MTLTextureTypeCube, 1, 6, "cube"}, {MTLTextureTypeCubeArray, 2, 12, "cube array"}};
    int checks = 0;
    // bits: 1 the first layer directly, 2 array views, 4 the other layer nearer, 8 parallel encoders, 16 a command buffer for each pass
    for (int s = 0; s < 3; s++) for (int way = 0; way < 32; way++) for (NSUInteger other = 1; other < shapes[s].slices; other += 2, checks++) {
        const BOOL direct = way & 1, nearer = way & 4, parallel = way & 8, each = way & 16;
        const float first = nearer ? 0.5f : 0.25f, second = nearer ? 0.1f : 0.75f, drawn = 0.4f, want = MIN(first, drawn);
        MTLTextureDescriptor *d = [MTLTextureDescriptor new];
        d.textureType = shapes[s].type, d.arrayLength = shapes[s].length, d.pixelFormat = MTLPixelFormatDepth32Float, d.width = d.height = kSize;
        d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> texture = [dev newTextureWithDescriptor:d], views[2];
        for (int i = 0; i < 2; i++)
            views[i] = [texture newTextureViewWithPixelFormat:d.pixelFormat textureType:way & 2 ? MTLTextureType2DArray : MTLTextureType2D
                                                       levels:NSMakeRange(0, 1) slices:NSMakeRange(i ? other : 0, 1)];
        id<MTLTexture> target = direct ? texture : views[0];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        pass(cb, target, 0, first, 0, parallel);
        if (each) [cb commit], cb = [queue commandBuffer];
        pass(cb, views[1], 0, second, 0, parallel);
        if (each) [cb commit], cb = [queue commandBuffer];
        pass(cb, target, 0, -1, drawn, parallel);
        id<MTLBuffer> out = [dev newBufferWithLength:2 * kSize * kSize * 4 options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        for (int i = 0; i < 2; i++)
            [blit copyFromTexture:texture sourceSlice:i ? other : 0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(kSize, kSize, 1) toBuffer:out destinationOffset:i * kSize * kSize * 4
           destinationBytesPerRow:kSize * 4 destinationBytesPerImage:kSize * kSize * 4];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.error) return FAIL(bug, "%s: %s", name, cb.error.localizedDescription.UTF8String);
        const float *got = out.contents;
        for (int i = 0; i < 2 * kSize * kSize; i++)
            if (fabsf(got[i] - (i < kSize * kSize ? want : second)) > 1e-4f)
                return FAIL(bug, "%s: %s: layer 0%s, layer %lu (%s) through a%s view, layer 0 again%s%s: layer %lu holds %.4f, want %.4f", name, shapes[s].name,
                            direct ? "" : " through a view", (unsigned long)other, nearer ? "nearer" : "farther", way & 2 ? "n array" : " 2D",
                            parallel ? ", parallel encoders" : "", each ? ", a command buffer each" : "",
                            (unsigned long)(i < kSize * kSize ? 0 : other), got[i], i < kSize * kSize ? want : second);
    }
    return PASS(bug, "%s: %d orders of passes over layers keep each layer's depth", name, checks);
}}
