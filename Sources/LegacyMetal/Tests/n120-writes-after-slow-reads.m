// n120-writes-after-slow-reads: functions of a render pass must not write into a buffer or texture while those of the pass before still read it.
// Kepler's driver lets a pass begin while the last one still runs, and only orders reads after writes. So slow functions read the numbers of the next round.
// Here slow pixels read their number at their very end, and the next pass writes the next one: from pixels, vertices and tessellated vertices, into buffers and
// textures, with atomics and through an argument buffer, in ordinary and indirect draws, in a parallel encoder and with a pipeline that isn't the pass's first.
// The GPU also writes depth before the pixels of earlier draws are done, so the next pass draws into a depth texture, or clears it, while pixels still read it.
// Nothing but numbers depends on them, so a wrong one does no harm. a53 tests the other ways to read, with functions that take no time.
// Argument: GPU name.
#import "repro.h"

enum { kWidth = 64, kRounds = 16, kCommandBuffers = 5, kLoops = 2000 };
typedef struct { uint32_t loops, zero, round; } Settings;
typedef enum {
    PixelsToBuffer, PixelsToTexture, PixelAtomics, PixelsByArgument, VerticesToBuffer, VerticesToTexture, TessellatedToBuffer, kFunctions,
    DrawnDepth = kFunctions, ClearedDepth, kWriters
} Writer;
static const char *const kWriterNames[] = {"pixels into a buffer", "pixels into a texture", "pixels with atomics", "pixels through an argument buffer", "vertices into a buffer",
                                           "vertices into a texture", "tessellated vertices into a buffer", "a draw into a depth texture", "a clear of a depth texture"};
static NSString *const kWriterFunctions[][2] = {{@"corner", @"toBuffer"}, {@"corner", @"toTexture"}, {@"corner", @"adds"}, {@"corner", @"byArgument"},
                                                {@"vertexToBuffer", @"nothing"}, {@"vertexToTexture", @"nothing"}, {@"tessellatedToBuffer", @"nothing"}};
typedef enum { OrdinaryDraw, IndirectDraw, ParallelEncoder, SecondPipeline, kWays } Way;
static const char *const kWayNames[] = {"ordinary draw", "indirect draw", "parallel encoder", "second pipeline of its pass"};

static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "struct Settings { uint loops, zero, round; };\n"
     "struct Corner { float4 position [[position]]; };\n"
     "struct Arguments { device uint *numbers [[id(0)]]; };\n"
     "static uint slowly(uint i, constant Settings &s) {\n"
     "    uint n = i; for (uint k = 0; k < s.loops; k++) n = n * 1664525 + 1013904223 + (n >> 3); return i + (n & s.zero); }\n"
     "vertex Corner corner(uint id [[vertex_id]]) { return {float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1)}; }\n"
     "fragment uint readsBuffer(Corner in [[stage_in]], const device uint *numbers [[buffer(0)]], constant Settings &s [[buffer(1)]]) {\n"
     "    return numbers[slowly(uint(in.position.x), s)]; }\n"
     "fragment uint readsTexture(Corner in [[stage_in]], texture2d<uint> numbers [[texture(0)]], constant Settings &s [[buffer(1)]]) {\n"
     "    return numbers.read(uint2(slowly(uint(in.position.x), s), 0)).r; }\n"
     "fragment uint readsDepth(Corner in [[stage_in]], depth2d<float> numbers [[texture(0)]], constant Settings &s [[buffer(1)]]) {\n"
     "    return uint(numbers.read(uint2(slowly(uint(in.position.x), s), 0)) * 65536 + 0.5); }\n"
     "vertex Corner atDepth(uint id [[vertex_id]], constant Settings &s [[buffer(1)]]) { return {float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, s.round / 65536.0, 1)}; }\n"
     "fragment void nothing() {}\n"
     "fragment void toBuffer(Corner in [[stage_in]], device uint *numbers [[buffer(0)]], constant Settings &s [[buffer(1)]]) { numbers[uint(in.position.x)] = s.round; }\n"
     "fragment void toTexture(Corner in [[stage_in]], texture2d<uint, access::write> numbers [[texture(0)]], constant Settings &s [[buffer(1)]]) {\n"
     "    numbers.write(uint4(s.round), uint2(uint(in.position.x), 0)); }\n"
     "fragment void adds(Corner in [[stage_in]], device atomic_uint *numbers [[buffer(0)]]) { atomic_fetch_add_explicit(&numbers[uint(in.position.x)], 1, memory_order_relaxed); }\n"
     "fragment void byArgument(Corner in [[stage_in]], constant Arguments &a [[buffer(0)]], constant Settings &s [[buffer(1)]]) { a.numbers[uint(in.position.x)] = s.round; }\n"
     "vertex Corner vertexToBuffer(uint id [[vertex_id]], device uint *numbers [[buffer(0)]], constant Settings &s [[buffer(1)]]) {\n"
     "    numbers[id & 63] = s.round; return {float4(-2, -2, 0, 1)}; }\n"
     "vertex Corner vertexToTexture(uint id [[vertex_id]], texture2d<uint, access::write> numbers [[texture(0)]], constant Settings &s [[buffer(1)]]) {\n"
     "    numbers.write(uint4(s.round), uint2(id & 63, 0)); return {float4(-2, -2, 0, 1)}; }\n"
     "[[patch(triangle, 3)]] vertex Corner tessellatedToBuffer(uint id [[patch_id]], device uint *numbers [[buffer(0)]], constant Settings &s [[buffer(1)]]) {\n"
     "    numbers[id & 63] = s.round; return {float4(-2, -2, 0, 1)}; }\n";

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLRenderPipelineState> bufferReader, textureReader, depthReader, depthWriter, idle, writers[kFunctions];
static id<MTLDepthStencilState> writesDepth;
static id<MTLArgumentEncoder> argumentEncoder;
static id<MTLBuffer> factors;

static BOOL isToTexture(Writer writer) { return writer == PixelsToTexture || writer == VerticesToTexture; }
static id<MTLRenderPipelineState> pipeline(id<MTLLibrary> library, NSString *vertexName, NSString *fragmentName, BOOL hasColor, NSError **error) {
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:vertexName];
    descriptor.fragmentFunction = [library newFunctionWithName:fragmentName];
    descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    descriptor.colorAttachments[0].writeMask = hasColor ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
    return [dev newRenderPipelineStateWithDescriptor:descriptor error:error];
}
static id<MTLTexture> newTarget(NSUInteger height) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kWidth height:height mipmapped:NO];
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    return [dev newTextureWithDescriptor:descriptor];
}
static MTLRenderPassDescriptor *passInto(id<MTLTexture> texture, MTLLoadAction load, uint32_t value) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture;
    pass.colorAttachments[0].loadAction = load;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(value, 0, 0, 0);
    return pass;
}
static id<MTLTexture> newDepth(void) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:kWidth height:1 mipmapped:NO];
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:descriptor];
}
static MTLRenderPassDescriptor *passIntoDepth(id<MTLTexture> depth, MTLLoadAction load, uint32_t value) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = depth;
    pass.depthAttachment.loadAction = load;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.depthAttachment.clearDepth = value / 65536.0;
    return pass;
}
static void encodeDepth(id<MTLCommandBuffer> cb, Writer writer, Way way, id<MTLTexture> depth, Settings settings) {
    MTLRenderPassDescriptor *pass = passIntoDepth(depth, writer == ClearedDepth ? MTLLoadActionClear : MTLLoadActionLoad, settings.round);
    id<MTLParallelRenderCommandEncoder> parallel = way == ParallelEncoder ? [cb parallelRenderCommandEncoderWithDescriptor:pass] : nil;
    id<MTLRenderCommandEncoder> encoder = parallel ? [parallel renderCommandEncoder] : [cb renderCommandEncoderWithDescriptor:pass];
    if (writer == DrawnDepth) {
        [encoder setRenderPipelineState:depthWriter];
        [encoder setDepthStencilState:writesDepth];
        [encoder setVertexBytes:&settings length:sizeof settings atIndex:1];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [encoder endEncoding];
    [parallel endEncoding];
}
static void encodeWrite(id<MTLCommandBuffer> cb, Writer writer, Way way, id<MTLTexture> aside, id<MTLBuffer> buffer, id<MTLTexture> texture,
                        id<MTLBuffer> arguments, id<MTLBuffer> draw, Settings settings) {
    const BOOL isByVertices = writer >= VerticesToBuffer;
    MTLRenderPassDescriptor *pass = passInto(aside, MTLLoadActionLoad, 0);
    id<MTLParallelRenderCommandEncoder> parallel = way == ParallelEncoder ? [cb parallelRenderCommandEncoderWithDescriptor:pass] : nil;
    id<MTLRenderCommandEncoder> encoder = parallel ? [parallel renderCommandEncoder] : [cb renderCommandEncoderWithDescriptor:pass];
    if (way == SecondPipeline) {
        [encoder setRenderPipelineState:idle];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [encoder setRenderPipelineState:writers[writer]];
    if (isByVertices) {
        [encoder setVertexBytes:&settings length:sizeof settings atIndex:1];
        if (isToTexture(writer)) [encoder setVertexTexture:texture atIndex:0];
        else [encoder setVertexBuffer:buffer offset:0 atIndex:0];
    } else {
        [encoder setFragmentBytes:&settings length:sizeof settings atIndex:1];
        if (isToTexture(writer)) [encoder setFragmentTexture:texture atIndex:0];
        else [encoder setFragmentBuffer:writer == PixelsByArgument ? arguments : buffer offset:0 atIndex:0];
        if (writer == PixelsByArgument) [encoder useResource:buffer usage:MTLResourceUsageWrite];
    }
    const MTLPrimitiveType primitive = isByVertices ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle;
    if (writer == TessellatedToBuffer) {
        [encoder setTessellationFactorBuffer:factors offset:0 instanceStride:0];
        [encoder drawPatches:3 patchStart:0 patchCount:kWidth patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
    } else if (way == IndirectDraw) [encoder drawPrimitives:primitive indirectBuffer:draw indirectBufferOffset:0];
    else [encoder drawPrimitives:primitive vertexStart:0 vertexCount:isByVertices ? kWidth : 3];
    [encoder endEncoding];
    [parallel endEncoding];
}
// How many of the rounds read another number than the one that was there when their pass was encoded; -1 after a GPU error.
static int wrongRounds(Writer writer, Way way) {
    int wrong = 0;
    for (uint32_t k = 0; k < kCommandBuffers; k++) @autoreleasepool {
        const uint32_t first = k * 20 + 1;
        id<MTLBuffer> buffer = [dev newBufferWithLength:kWidth * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> out = [dev newBufferWithLength:kRounds * kWidth * 4 options:MTLResourceStorageModeShared];
        for (int i = 0; i < kWidth; i++) ((uint32_t *)buffer.contents)[i] = first;
        const BOOL isDepth = writer >= kFunctions;
        id<MTLTexture> texture = isDepth ? newDepth() : newTarget(1), aside = newTarget(1), rows = newTarget(kRounds);
        id<MTLBuffer> arguments = [dev newBufferWithLength:argumentEncoder.encodedLength options:MTLResourceStorageModeShared];
        [argumentEncoder setArgumentBuffer:arguments offset:0];
        [argumentEncoder setBuffer:buffer offset:0 atIndex:0];
        const MTLDrawPrimitivesIndirectArguments drawn = {.vertexCount = writer >= VerticesToBuffer ? kWidth : 3, .instanceCount = 1};
        id<MTLBuffer> draw = [dev newBufferWithBytes:&drawn length:sizeof drawn options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        [[cb renderCommandEncoderWithDescriptor:isDepth ? passIntoDepth(texture, MTLLoadActionClear, first) : passInto(texture, MTLLoadActionClear, first)] endEncoding];
        [[cb renderCommandEncoderWithDescriptor:passInto(aside, MTLLoadActionClear, 0)] endEncoding];
        [[cb renderCommandEncoderWithDescriptor:passInto(rows, MTLLoadActionClear, 0)] endEncoding];
        for (uint32_t round = 0; round < kRounds; round++) {
            Settings settings = {kLoops, 0, first + round + 1};
            id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:passInto(rows, MTLLoadActionLoad, 0)];
            [encoder setRenderPipelineState:isDepth ? depthReader : isToTexture(writer) ? textureReader : bufferReader];
            [encoder setViewport:(MTLViewport){0, round, kWidth, 1, 0, 1}];
            if (isDepth || isToTexture(writer)) [encoder setFragmentTexture:texture atIndex:0];
            else [encoder setFragmentBuffer:buffer offset:0 atIndex:0];
            [encoder setFragmentBytes:&settings length:sizeof settings atIndex:1];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [encoder endEncoding];
            if (isDepth) encodeDepth(cb, writer, way, texture, settings);
            else encodeWrite(cb, writer, way, aside, buffer, texture, arguments, draw, settings);
        }
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:rows sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kWidth, kRounds, 1) toBuffer:out destinationOffset:0
            destinationBytesPerRow:kWidth * 4 destinationBytesPerImage:kRounds * kWidth * 4];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.error) return -1;
        const uint32_t *numbers = out.contents;
        for (uint32_t round = 0; round < kRounds; round++) {
            int others = 0;
            for (int i = 0; i < kWidth; i++) others += numbers[round * kWidth + i] != first + round;
            wrong += others > 0;
        }
    }
    return wrong;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n120-writes-after-slow-reads";
    if (!(dev = reproDevice(argc, argv, "NVIDIA"))) return SKIP(bug, "no such GPU");
    queue = [dev newCommandQueue];
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
    bufferReader = pipeline(library, @"corner", @"readsBuffer", YES, &error);
    textureReader = pipeline(library, @"corner", @"readsTexture", YES, &error);
    idle = pipeline(library, @"corner", @"nothing", NO, &error);
    depthReader = pipeline(library, @"corner", @"readsDepth", YES, &error);
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:@"atDepth"];
    descriptor.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    depthWriter = [dev newRenderPipelineStateWithDescriptor:descriptor error:&error];
    MTLDepthStencilDescriptor *depthState = [MTLDepthStencilDescriptor new];
    depthState.depthWriteEnabled = YES;
    writesDepth = [dev newDepthStencilStateWithDescriptor:depthState];
    if (!bufferReader || !textureReader || !depthReader || !depthWriter || !idle) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
    for (int i = 0; i < kFunctions; i++)
        if (!(writers[i] = pipeline(library, kWriterFunctions[i][0], kWriterFunctions[i][1], NO, &error)))
            return FAIL(bug, "%s: %s: %s", dev.name.UTF8String, kWriterNames[i], error.localizedDescription.UTF8String);
    argumentEncoder = [[library newFunctionWithName:@"byArgument"] newArgumentEncoderWithBufferIndex:0];
    factors = [dev newBufferWithLength:kWidth * sizeof(MTLTriangleTessellationFactorsHalf) options:MTLResourceStorageModeShared];
    for (NSUInteger i = 0; i < factors.length / 2; i++) ((uint16_t *)factors.contents)[i] = 0x3c00;  // 1.0
    int cases = 0, wrongCases = 0;
    NSMutableString *wrong = [NSMutableString string];
    for (Writer writer = 0; writer < kWriters; writer++)
        for (Way way = 0; way < kWays; way++) {
            if ((writer == TessellatedToBuffer && way == IndirectDraw) || (writer >= kFunctions && way != OrdinaryDraw && way != ParallelEncoder)) continue;
            const int rounds = wrongRounds(writer, way);
            if (rounds < 0) return FAIL(bug, "%s: GPU error: %s, %s", dev.name.UTF8String, kWriterNames[writer], kWayNames[way]);
            cases++;
            if (!rounds) continue;
            if (wrongCases++ < 4) [wrong appendFormat:@"%s%s, %s (%d)", wrong.length ? "; " : "", kWriterNames[writer], kWayNames[way], rounds];
        }
    if (wrongCases) return FAIL(bug, "%s: in %d of %d ways to write, slow pixels of the pass before read the new number (of %d rounds each): %s%s", dev.name.UTF8String, wrongCases, cases,
                                kCommandBuffers * kRounds, wrong.UTF8String, wrongCases > 4 ? "; ..." : "");
    return PASS(bug, "%s: slow pixels read their numbers before the next pass writes new ones, in %d ways, %d rounds each", dev.name.UTF8String, cases, kCommandBuffers * kRounds);
}}
