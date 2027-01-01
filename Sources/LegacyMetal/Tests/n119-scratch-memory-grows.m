// n119-scratch-memory-grows: a function that is running must keep its numbers when the next draw needs more scratch memory than any before.
// Arrays that don't fit into registers live in a scratch buffer that all functions on the GPU share. When a draw needs more per thread, the driver makes a
// larger buffer and gives the GPU its address, perhaps while earlier vertices or pixels still run with the old one. Here each command buffer draws slow
// vertices or pixels with a small array, and right after them pixels with an array that is one number larger than in the command buffer before.
// Every function compares its whole array at the end, and the larger one its constants, too: a wrong number could as well have been an address.
// The buffer never shrinks, so each case runs in a process of its own. Argument: GPU name.
#import "repro.h"

typedef enum { PixelsSamePass, VerticesSamePass, VerticesPassBefore, VerticesDepthPassBefore, kCases } Case;
static const char *const kCaseNames[] = {"pixels in the same pass", "vertices in the same pass", "vertices in the pass before", "vertices in a pass before with depth only"};
typedef struct { uint32_t isWrittenBy, wrongNumbers, wrongConstants, unused; } Result;  // what the shaders write for each pixel
enum { NoDraw, SlowDraw, LargeDraw };
typedef struct { uint32_t loops, step, zero, unused, constants[28]; } Arguments;  // the compiler doesn't know that zero is 0
enum { kSize = 256, kSmallArray = 4, kSteps = 28, kLoops = 150, kLargeDraws = 16, kLargePerRow = 4, kLargeSize = 32, kConstants = 28, kArgumentsStride = 256 };
static const float kRightDepth = 0.75f;  // a vertex with a wrong number is at 0.25

static id<MTLDevice> dev;
static id<MTLLibrary> library;

// Fills an array with numbers made from `seed`, reads and writes them back in an order that is only known at run time, and counts the wrong ones.
static NSString *useArray(int count) {
    return [NSString stringWithFormat:
        @"    uint a[%d], state = seed, wrong = 0;\n"
         "    for (uint i = 0; i < %d; i++) a[i] = seed ^ (i * 2654435761u);\n"
         "    for (uint n = 0; n < args.loops; n++) {\n"
         "        const uint i = (state >> 7) %% %d, was = a[i];\n"
         "        state = state * 1664525u + 1013904223u + (was ^ seed ^ (i * 2654435761u));\n"
         "        a[i] = was + args.zero; }\n"
         "    for (uint i = 0; i < %d; i++) wrong += uint(a[i] != (seed ^ (i * 2654435761u)));\n"
         "    wrong += state & args.zero;\n", count, count, count, count];
}
static NSString *shaderSource(void) {
    NSMutableString *s = [NSMutableString stringWithFormat:
        @"#include <metal_stdlib>\nusing namespace metal;\n"
         "struct Arguments { uint loops, step, zero, unused, constants[%d]; };\n"
         "struct Point { float4 position [[position]]; float size [[point_size]]; uint4 result [[flat]]; };\n"
         "struct Corner { float4 position [[position]]; uint draw [[flat]]; };\n"
         "vertex Point slowPoint(uint id [[vertex_id]], constant Arguments &args [[buffer(0)]]) {\n"
         "    const uint seed = id * 7919u + args.step * 104729u + 977u;\n%@"
         "    const float2 at = (float2(id %% %d, id / %d) + 0.5) / %d * 2 - 1;\n"
         "    return {float4(at.x, -at.y, wrong ? 0.25 : 0.75, 1), 1, uint4(1, wrong, 0, 0)};\n}\n"
         "fragment uint4 pointResult(Point in [[stage_in]]) { return in.result; }\n"
         "vertex Corner square(uint id [[vertex_id]], uint draw [[instance_id]], constant float &size [[buffer(1)]]) {\n"
         "    const float2 at = (float2(draw %% %d, draw / %d) + float2(id & 1, id >> 1)) * size - 1;\n"
         "    return {float4(at.x, -at.y, 0.9, 1), draw};\n}\n"
         "fragment uint4 slowPixel(Corner in [[stage_in]], constant Arguments &args [[buffer(0)]]) {\n"
         "    const uint seed = uint(in.position.x) * 7919u + uint(in.position.y) * 104729u + args.step * 31337u;\n%@"
         "    return uint4(1, wrong, 0, 0);\n}\n"
         "static uint wrongIn(constant Arguments &args, uint want) { uint n = 0; for (uint i = 0; i < %d; i++) n += uint(args.constants[i] != want + i); return n; }\n",
        kConstants, useArray(kSmallArray), kSize, kSize, kSize, kLargePerRow, kLargePerRow, useArray(kSmallArray), kConstants];
    for (int step = 1; step <= kSteps; step++) [s appendFormat:
        @"fragment uint4 largePixel%d(Corner in [[stage_in]], constant Arguments &args [[buffer(0)]], constant Arguments &more [[buffer(1)]]) {\n"
         "    const uint seed = uint(in.position.x) * 7919u + uint(in.position.y) * 104729u + %du, want = in.draw * 7368787u + args.step * 15485863u + 1u;\n"
         "    const uint before = wrongIn(args, want) + wrongIn(more, ~want);\n%@"
         "    return uint4(2, wrong, before + wrongIn(args, want) + wrongIn(more, ~want), 0);\n}\n", step, step, useArray(kSmallArray + step)];
    return s;
}
static id<MTLRenderPipelineState> newPipeline(NSString *vertexName, NSString *fragmentName, NSError **error) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:vertexName];
    d.inputPrimitiveTopology = [vertexName isEqual:@"slowPoint"] ? MTLPrimitiveTopologyClassPoint : MTLPrimitiveTopologyClassTriangle;
    if (fragmentName) d.fragmentFunction = [library newFunctionWithName:fragmentName], d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Uint;
    else d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    return [dev newRenderPipelineStateWithDescriptor:d error:error];
}
static id<MTLTexture> newTarget(MTLPixelFormat format) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kSize height:kSize mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}
static id<MTLRenderCommandEncoder> newPass(id<MTLCommandBuffer> cb, id<MTLTexture> target) {
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    const BOOL isDepth = target.pixelFormat == MTLPixelFormatDepth32Float;
    MTLRenderPassAttachmentDescriptor *attachment = isDepth ? d.depthAttachment : d.colorAttachments[0];
    attachment.texture = target, attachment.loadAction = MTLLoadActionClear, attachment.storeAction = MTLStoreActionStore;
    if (isDepth) d.depthAttachment.clearDepth = 1;
    else d.colorAttachments[0].clearColor = MTLClearColorMake(NoDraw, 0, 0, 0);
    return [cb renderCommandEncoderWithDescriptor:d];
}
static void setSquareSize(id<MTLRenderCommandEncoder> pass, float pixels) {
    const float size = pixels / kSize * 2;
    [pass setVertexBytes:&size length:sizeof size atIndex:1];
}
static void drawSlowly(id<MTLRenderCommandEncoder> pass, id<MTLRenderPipelineState> pipeline, Case which, uint32_t step) {
    const Arguments args = {.loops = kLoops, .step = step};
    [pass setRenderPipelineState:pipeline];
    [pass setVertexBytes:&args length:sizeof args atIndex:0];
    if (which != PixelsSamePass) return [pass drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kSize * kSize];
    [pass setFragmentBytes:&args length:sizeof args atIndex:0];
    setSquareSize(pass, kSize);
    [pass drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}
static void drawLarge(id<MTLRenderCommandEncoder> pass, id<MTLRenderPipelineState> pipeline, id<MTLBuffer> moreArguments, uint32_t step) {
    [pass setRenderPipelineState:pipeline];
    setSquareSize(pass, kLargeSize);
    for (uint32_t draw = 0; draw < kLargeDraws; draw++) {
        const uint32_t want = draw * 7368787u + step * 15485863u + 1u;
        const NSUInteger offset = (step * kLargeDraws + draw) * kArgumentsStride;
        Arguments args = {.loops = kLoops, .step = step}, *more = (Arguments *)((char *)moreArguments.contents + offset);
        for (uint32_t i = 0; i < kConstants; i++) args.constants[i] = want + i, more->constants[i] = ~want + i;
        [pass setFragmentBytes:&args length:sizeof args atIndex:0];
        [pass setFragmentBuffer:moreArguments offset:offset atIndex:1];
        [pass drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1 baseInstance:draw];
    }
}
static id<MTLBuffer> newReadBuffer(id<MTLTexture> target) {
    const size_t texel = target.pixelFormat == MTLPixelFormatDepth32Float ? sizeof(float) : sizeof(Result);
    return [dev newBufferWithLength:kSize * kSize * texel options:MTLResourceStorageModeShared];
}
static void copyTexels(id<MTLBlitCommandEncoder> blit, id<MTLTexture> target, id<MTLBuffer> buffer) {
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1)
                 toBuffer:buffer destinationOffset:0 destinationBytesPerRow:buffer.length / kSize destinationBytesPerImage:buffer.length];
}
static BOOL isInLargeDraw(int pixel) { return pixel % kSize < kLargePerRow * kLargeSize && pixel / kSize < kLargeDraws / kLargePerRow * kLargeSize; }
static long wrongPixels(const Result *results, uint32_t (^wantedDraw)(int pixel)) {
    long wrong = 0;
    for (int i = 0; i < kSize * kSize; i++) wrong += results[i].isWrittenBy != wantedDraw(i) || results[i].wrongNumbers || results[i].wrongConstants;
    return wrong;
}
static int runCase(const char *bug, Case which) {
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:shaderSource()] options:nil error:&error];
    if (!library) return FAIL(bug, "%s: compile: %s", name, error.localizedDescription.UTF8String);
    const BOOL isDepthOnly = which == VerticesDepthPassBefore, hasPassBefore = which == VerticesPassBefore || isDepthOnly;
    NSMutableArray<id<MTLRenderPipelineState>> *pipelines = [NSMutableArray array];
    for (int step = 0; step <= kSteps; step++) {
        NSString *vertexName = step || which == PixelsSamePass ? @"square" : @"slowPoint";
        NSString *fragmentName = step ? [NSString stringWithFormat:@"largePixel%d", step] : which == PixelsSamePass ? @"slowPixel" : isDepthOnly ? nil : @"pointResult";
        id<MTLRenderPipelineState> p = newPipeline(vertexName, fragmentName, &error);
        if (!p) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);
        [pipelines addObject:p];
    }
    MTLDepthStencilDescriptor *depth = [MTLDepthStencilDescriptor new];
    depth.depthWriteEnabled = YES;
    id<MTLDepthStencilState> writesDepth = [dev newDepthStencilStateWithDescriptor:depth];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLTexture> first = newTarget(isDepthOnly ? MTLPixelFormatDepth32Float : MTLPixelFormatRGBA32Uint), second = hasPassBefore ? newTarget(MTLPixelFormatRGBA32Uint) : first;
    id<MTLBuffer> firstRead = newReadBuffer(first), secondRead = newReadBuffer(second);
    id<MTLBuffer> moreArguments = [dev newBufferWithLength:(kSteps + 1) * kLargeDraws * kArgumentsStride options:MTLResourceStorageModeShared];

    for (uint32_t step = 1; step <= kSteps; step++) @autoreleasepool {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> pass = newPass(cb, first);
        if (isDepthOnly) [pass setDepthStencilState:writesDepth];
        drawSlowly(pass, pipelines[0], which, step);
        if (hasPassBefore) [pass endEncoding], pass = newPass(cb, second);
        drawLarge(pass, pipelines[step], moreArguments, step);
        [pass endEncoding];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        copyTexels(blit, first, firstRead);
        if (hasPassBefore) copyTexels(blit, second, secondRead);
        [blit endEncoding];
        if (!reproRun(cb)) return FAIL(bug, "%s: %s: GPU error at step %u of %d", name, kCaseNames[which], step, kSteps);

        long wrong = 0;
        if (isDepthOnly) for (int i = 0; i < kSize * kSize; i++) wrong += ((const float *)firstRead.contents)[i] != kRightDepth;
        else wrong += wrongPixels(firstRead.contents, ^uint32_t(int pixel) { return !hasPassBefore && isInLargeDraw(pixel) ? LargeDraw : SlowDraw; });
        if (hasPassBefore) wrong += wrongPixels(secondRead.contents, ^uint32_t(int pixel) { return isInLargeDraw(pixel) ? LargeDraw : NoDraw; });
        if (wrong) return FAIL(bug, "%s: %s: %ld pixels with wrong numbers when the scratch memory grows for the %u. time", name, kCaseNames[which], wrong, step);
    }
    return 0;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n119-scratch-memory-grows", *mode = reproChildMode(argc, argv);
    if (!(dev = reproDevice(argc, argv, "NVIDIA"))) return SKIP(bug, "no such GPU");
    if (mode) return runCase(bug, (Case)atoi(mode));
    for (Case which = 0; which < kCases; which++) {
        const int status = reproRunChild(argc, argv, [NSString stringWithFormat:@"%d", which].UTF8String);
        if (status == 1) return 1;  // the child has printed why
        if (status) return FAIL(bug, "%s: %s: %s", dev.name.UTF8String, kCaseNames[which], reproChildStatus(status));
    }
    return PASS(bug, "%s: vertices and pixels keep their numbers while the scratch memory grows %d times, in %d orders of draws and passes", dev.name.UTF8String, kSteps, kCases);
}}
