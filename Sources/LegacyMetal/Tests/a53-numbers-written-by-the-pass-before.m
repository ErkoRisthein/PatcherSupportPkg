// a53-numbers-written-by-the-pass-before: what a shader has written into a buffer must be there for the next pass of the same command buffer, whichever way
// that reads it: as constants, as a device buffer, as vertex attributes, as indices or as the arguments of a draw. Each way goes through another cache.
// On the R9 vertex functions got two of three constants wrong that the render pass before had written: no render pass cleared the cache for constants.
// Checks: written by a fragment function, a vertex function and a kernel, in shared and private memory; 16 rounds in each command buffer, in which every
// pass writes new numbers over those that the last one has read. The passes load their targets, since one that clears flushes caches anyway.
// Argument: GPU name.
#import "repro.h"

enum { kWidth = 64, kRounds = 16, kCommandBuffers = 10, kArguments = 32, kRow = 256 };
typedef enum { ByFragment, ByVertex, ByKernel, kWriters } Writer;
static const char *const kWriterNames[] = {"fragment function", "vertex function", "kernel"};
typedef enum { ConstantsInFragment, ConstantsInVertex, DeviceInFragment, DeviceInVertex, Attributes, Indices, DrawArguments, kReaders } Reader;
static const char *const kReaderNames[] = {"constants in a fragment function", "constants in a vertex function", "device buffer in a fragment function",
                                           "device buffer in a vertex function", "vertex attributes", "indices", "arguments of a draw"};
static NSString *const kReaderVertices[] = {@"corner", @"cornerConstant", @"corner", @"cornerDevice", @"cornerAttribute", @"cornerOfId", @"cornerOfId"};
static NSString *const kReaderFragments[] = {@"readsConstant", @"passes", @"readsDevice", @"passes", @"passes", @"passes", @"passes"};

// A buffer holds round * 4 + (0, 1, 2, 0, ...), so that three of its numbers, taken as vertex ids, are the corners of a triangle and know the round.
// Functions read the first one, as a place that differs between pixels or vertices isn't read through the cache for constants on the R9.
// From kArguments on, it's the arguments of a draw that starts at vertex round * 4.
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "struct Corner { float4 position [[position]]; uint round [[flat]]; };\n"
     "struct Attribute { uint number [[attribute(0)]]; };\n"
     "static Corner at(uint id, uint round) { return {float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1), round}; }\n"
     "static uint numberAt(uint i, uint round) { return i == 32 ? 3 : i == 33 ? 1 : i == 34 ? round * 4 : i == 35 ? 0 : round * 4 + i % 3; }\n"
     "vertex Corner corner(uint id [[vertex_id]]) { return at(id, 0); }\n"
     "vertex Corner cornerConstant(uint id [[vertex_id]], constant uint *numbers [[buffer(0)]]) { return at(id, numbers[0] >> 2); }\n"
     "vertex Corner cornerDevice(uint id [[vertex_id]], const device uint *numbers [[buffer(0)]]) { return at(id, numbers[0] >> 2); }\n"
     "vertex Corner cornerAttribute(uint id [[vertex_id]], Attribute in [[stage_in]]) { return at(id, in.number >> 2); }\n"
     "vertex Corner cornerOfId(uint id [[vertex_id]]) { return at(id & 3, id >> 2); }\n"
     "fragment uint passes(Corner in [[stage_in]]) { return in.round; }\n"
     "fragment uint readsConstant(Corner in [[stage_in]], constant uint *numbers [[buffer(0)]]) { return numbers[0] >> 2; }\n"
     "fragment uint readsDevice(Corner in [[stage_in]], const device uint *numbers [[buffer(0)]]) { return numbers[0] >> 2; }\n"
     "fragment uint writes(Corner in [[stage_in]], device uint *numbers [[buffer(0)]], constant uint &round [[buffer(1)]]) {\n"
     "    uint i = uint(in.position.x); numbers[i] = numberAt(i, round); return 0; }\n"
     "vertex Corner vertexWrites(uint id [[vertex_id]], device uint *numbers [[buffer(0)]], constant uint &round [[buffer(1)]]) {\n"
     "    numbers[id & 63] = numberAt(id & 63, round); return {float4(-2, -2, 0, 1), 0}; }\n"
     "kernel void kernelWrites(device uint *numbers [[buffer(0)]], constant uint &round [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
     "    numbers[i] = numberAt(i, round); }\n";

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;
static id<MTLRenderPipelineState> writers[kWriters], readers[kReaders];
static id<MTLComputePipelineState> kernel;

static id<MTLRenderPipelineState> newPipeline(NSString *vertex, NSString *fragment) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:vertex], d.fragmentFunction = [library newFunctionWithName:fragment];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    if ([vertex isEqual:@"cornerAttribute"]) {
        d.vertexDescriptor.attributes[0].format = MTLVertexFormatUInt;
        d.vertexDescriptor.layouts[0].stride = sizeof(uint32_t);
    }
    return [dev newRenderPipelineStateWithDescriptor:d error:nil];
}
static id<MTLTexture> newTarget(void) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kWidth height:1 mipmapped:NO];
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget;
    return [dev newTextureWithDescriptor:d];
}
static id<MTLRenderCommandEncoder> newPass(id<MTLCommandBuffer> cb, id<MTLTexture> target, MTLLoadAction load) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = load, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    return [cb renderCommandEncoderWithDescriptor:pass];
}
static void encodeWrite(id<MTLCommandBuffer> cb, Writer writer, id<MTLBuffer> numbers, uint32_t round, id<MTLTexture> aside) {
    if (writer == ByKernel) {
        id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
        [encoder setComputePipelineState:kernel];
        [encoder setBuffer:numbers offset:0 atIndex:0];
        [encoder setBytes:&round length:sizeof round atIndex:1];
        [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(kWidth, 1, 1)];
        [encoder endEncoding];
        return;
    }
    id<MTLRenderCommandEncoder> encoder = newPass(cb, aside, MTLLoadActionLoad);
    [encoder setRenderPipelineState:writers[writer]];
    if (writer == ByVertex) {
        [encoder setVertexBuffer:numbers offset:0 atIndex:0];
        [encoder setVertexBytes:&round length:sizeof round atIndex:1];
        [encoder drawPrimitives:MTLPrimitiveTypeLine vertexStart:0 vertexCount:kWidth];
    } else {
        [encoder setFragmentBuffer:numbers offset:0 atIndex:0];
        [encoder setFragmentBytes:&round length:sizeof round atIndex:1];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [encoder endEncoding];
}
static void encodeRead(id<MTLCommandBuffer> cb, Reader reader, id<MTLBuffer> numbers, id<MTLTexture> target) {
    id<MTLRenderCommandEncoder> encoder = newPass(cb, target, MTLLoadActionLoad);
    [encoder setRenderPipelineState:readers[reader]];
    if (reader == ConstantsInFragment || reader == DeviceInFragment) [encoder setFragmentBuffer:numbers offset:0 atIndex:0];
    else if (reader <= Attributes) [encoder setVertexBuffer:numbers offset:0 atIndex:0];
    if (reader == Indices)
        [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt32 indexBuffer:numbers indexBufferOffset:0];
    else if (reader == DrawArguments)
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:numbers indirectBufferOffset:kArguments * sizeof(uint32_t)];
    else [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
// How many of the rounds read something else than what the pass before had written; NSNotFound after a GPU error.
static NSUInteger wrongRounds(Writer writer, Reader reader, MTLResourceOptions storage) {
    NSUInteger wrong = 0;
    for (uint32_t k = 0; k < kCommandBuffers; k++) @autoreleasepool {
        id<MTLBuffer> numbers = [dev newBufferWithLength:kRow options:storage];
        id<MTLBuffer> found = [dev newBufferWithLength:kRounds * kRow options:MTLResourceStorageModeShared];
        NSMutableArray<id<MTLTexture>> *targets = [NSMutableArray array];
        id<MTLTexture> aside = newTarget();
        id<MTLCommandBuffer> zero = [queue commandBuffer], cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [zero blitCommandEncoder];
        [blit fillBuffer:numbers range:NSMakeRange(0, kRow) value:0];  // what would be read if nothing arrives: a draw of no vertices, for one
        [blit endEncoding];
        for (int i = 0; i < kRounds; i++) [targets addObject:newTarget()];
        for (id<MTLTexture> target in [targets arrayByAddingObject:aside]) [newPass(zero, target, MTLLoadActionClear) endEncoding];
        if (!reproRun(zero)) return NSNotFound;
        for (uint32_t i = 0; i < kRounds; i++) {
            encodeWrite(cb, writer, numbers, k * kRounds + i + 1, aside);
            encodeRead(cb, reader, numbers, targets[i]);
        }
        blit = [cb blitCommandEncoder];
        for (int i = 0; i < kRounds; i++)
            [blit copyFromTexture:targets[i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kWidth, 1, 1)
                         toBuffer:found destinationOffset:i * kRow destinationBytesPerRow:kRow destinationBytesPerImage:kRow];
        [blit endEncoding];
        if (!reproRun(cb)) return NSNotFound;
        for (uint32_t i = 0; i < kRounds; i++) {
            const uint32_t *row = (const uint32_t *)((const char *)found.contents + i * kRow);
            BOOL isRight = YES;
            for (int x = 0; x < kWidth; x++) isRight &= row[x] == k * kRounds + i + 1;
            wrong += !isRight;
        }
    }
    return wrong;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a53-numbers-written-by-the-pass-before";
    if (!(dev = reproDevice(argc, argv, "AMD"))) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    queue = [dev newCommandQueue];
    library = [dev newLibraryWithSource:kSource options:nil error:nil];
    kernel = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"kernelWrites"] error:nil];
    writers[ByFragment] = newPipeline(@"corner", @"writes"), writers[ByVertex] = newPipeline(@"vertexWrites", @"passes");
    for (Reader reader = 0; reader < kReaders; reader++)
        if (!(readers[reader] = newPipeline(kReaderVertices[reader], kReaderFragments[reader]))) return FAIL(bug, "%s: no pipeline for %s", name, kReaderNames[reader]);
    if (!kernel || !writers[ByFragment] || !writers[ByVertex]) return FAIL(bug, "%s: no pipeline that writes", name);
    NSMutableString *report = [NSMutableString string];
    NSUInteger bad = 0, cases = 0;
    for (int isPrivate = 0; isPrivate < 2; isPrivate++) for (Writer writer = 0; writer < kWriters; writer++) for (Reader reader = 0; reader < kReaders; reader++) {
        const NSUInteger wrong = wrongRounds(writer, reader, isPrivate ? MTLResourceStorageModePrivate : MTLResourceStorageModeShared);
        if (wrong == NSNotFound) return FAIL(bug, "%s: GPU error with %s written by a %s", name, kReaderNames[reader], kWriterNames[writer]);
        cases++;
        if (!wrong) continue;
        bad++;
        [report appendFormat:@"%s%s, written by a %s, %s: %lu", report.length ? "; " : "", kReaderNames[reader], kWriterNames[writer], isPrivate ? "private" : "shared", wrong];
    }
    if (bad) return FAIL(bug, "%s: %lu of %lu ways read other numbers than the pass before wrote (rounds of %d): %s", name, bad, cases, kRounds * kCommandBuffers, report.UTF8String);
    return PASS(bug, "%s: %lu ways to write and read a buffer in neighboring passes, %d rounds each, all right", name, cases, kRounds * kCommandBuffers);
}}
