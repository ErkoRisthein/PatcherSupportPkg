// writtennumbers.h: shaders and draws shared by a53 and a54, which write numbers into a buffer on the GPU and read them again right away.
// A buffer holds round * 4 + (0, 1, 2, 0, ...), so that three of its numbers, taken as vertex ids, are the corners of a triangle and know the round.
// Functions read the first one, as a place that differs between pixels or vertices isn't read through the cache for constants on the R9.
// From kArguments on, it's the arguments of a draw that starts at vertex round * 4.
#import "repro.h"

enum { kWidth = 64, kArguments = 32, kRow = 256 };
typedef enum { ByFragment, ByVertex, ByKernel, kWriters } Writer;
static const char *const kWriterNames[] = {"fragment function", "vertex function", "kernel"};
typedef enum { ConstantsInFragment, ConstantsInVertex, DeviceInFragment, DeviceInVertex, Attributes, Indices, DrawArguments, kReaders } Reader;
static const char *const kReaderNames[] = {"constants in a fragment function", "constants in a vertex function", "device buffer in a fragment function",
                                           "device buffer in a vertex function", "vertex attributes", "indices", "arguments of a draw"};
static NSString *const kReaderVertices[] = {@"corner", @"cornerConstant", @"corner", @"cornerDevice", @"cornerAttribute", @"cornerOfId", @"cornerOfId"};
static NSString *const kReaderFragments[] = {@"readsConstant", @"passes", @"readsDevice", @"passes", @"passes", @"passes", @"passes"};

static NSString *const kNumbersSource =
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
     "fragment void writes(Corner in [[stage_in]], device uint *numbers [[buffer(0)]], constant uint &round [[buffer(1)]]) {\n"
     "    uint i = uint(in.position.x); numbers[i] = numberAt(i, round); }\n"
     "vertex Corner vertexWrites(uint id [[vertex_id]], device uint *numbers [[buffer(0)]], constant uint &round [[buffer(1)]]) {\n"
     "    numbers[id & 63] = numberAt(id & 63, round); return {float4(-2, -2, 0, 1), 0}; }\n"
     "kernel void kernelWrites(device uint *numbers [[buffer(0)]], constant uint &round [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
     "    numbers[i] = numberAt(i, round); }\n";

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLRenderPipelineState> writers[kWriters], readers[kReaders];
static id<MTLComputePipelineState> kernel;

static BOOL readsInFragment(Reader reader) { return reader == ConstantsInFragment || reader == DeviceInFragment; }
static id<MTLRenderPipelineState> newNumbersPipeline(id<MTLLibrary> library, NSString *vertex, NSString *fragment) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:vertex], d.fragmentFunction = [library newFunctionWithName:fragment];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    if ([fragment isEqual:@"writes"]) d.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
    if ([vertex isEqual:@"cornerAttribute"]) {
        d.vertexDescriptor.attributes[0].format = MTLVertexFormatUInt;
        d.vertexDescriptor.layouts[0].stride = sizeof(uint32_t);
    }
    return [dev newRenderPipelineStateWithDescriptor:d error:nil];
}
static BOOL makeNumbersPipelines(void) {
    id<MTLLibrary> library = [dev newLibraryWithSource:kNumbersSource options:nil error:nil];
    kernel = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"kernelWrites"] error:nil];
    writers[ByFragment] = newNumbersPipeline(library, @"corner", @"writes"), writers[ByVertex] = newNumbersPipeline(library, @"vertexWrites", @"passes");
    for (Reader reader = 0; reader < kReaders; reader++)
        if (!(readers[reader] = newNumbersPipeline(library, kReaderVertices[reader], kReaderFragments[reader]))) return NO;
    return kernel && writers[ByFragment] && writers[ByVertex];
}
// One row of pixels for each round.
static id<MTLTexture> newRows(NSUInteger rounds) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kWidth height:rounds mipmapped:NO];
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget;
    return [dev newTextureWithDescriptor:d];
}
static id<MTLRenderCommandEncoder> newPass(id<MTLCommandBuffer> cb, id<MTLTexture> target, MTLLoadAction load) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = load, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    return [cb renderCommandEncoderWithDescriptor:pass];
}
static void drawThatWrites(id<MTLRenderCommandEncoder> encoder, Writer writer, id<MTLBuffer> numbers, uint32_t round) {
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
}
static void setRow(id<MTLRenderCommandEncoder> encoder, NSUInteger row) { [encoder setViewport:(MTLViewport){0, row, kWidth, 1, 0, 1}]; }
static void drawThatReads(id<MTLRenderCommandEncoder> encoder, Reader reader, id<MTLBuffer> numbers) {
    [encoder setRenderPipelineState:readers[reader]];
    if (readsInFragment(reader)) [encoder setFragmentBuffer:numbers offset:0 atIndex:0];
    else if (reader <= Attributes) [encoder setVertexBuffer:numbers offset:0 atIndex:0];
    if (reader == Indices)
        [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt32 indexBuffer:numbers indexBufferOffset:0];
    else if (reader == DrawArguments)
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:numbers indirectBufferOffset:kArguments * sizeof(uint32_t)];
    else [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}
// Zeros in the numbers, so a draw that gets none of them draws nothing, and in the targets.
static BOOL startWithZeros(id<MTLBuffer> numbers, NSArray<id<MTLTexture>> *targets) {
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit fillBuffer:numbers range:NSMakeRange(0, numbers.length) value:0];
    [blit endEncoding];
    for (id<MTLTexture> target in targets) [newPass(cb, target, MTLLoadActionClear) endEncoding];
    return reproRun(cb);
}
static id<MTLBuffer> copyRows(id<MTLCommandBuffer> cb, id<MTLTexture> rows) {
    id<MTLBuffer> found = [dev newBufferWithLength:rows.height * kRow options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:rows sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kWidth, rows.height, 1)
                 toBuffer:found destinationOffset:0 destinationBytesPerRow:kRow destinationBytesPerImage:rows.height * kRow];
    [blit endEncoding];
    return found;
}
// Rows that hold anything else than firstRound, firstRound + 1, ...
static NSUInteger wrongRows(id<MTLBuffer> found, uint32_t firstRound) {
    const uint32_t *pixels = found.contents;
    const NSUInteger rounds = found.length / kRow;
    NSUInteger wrong = 0;
    for (NSUInteger i = 0; i < rounds; i++) {
        BOOL isRight = YES;
        for (int x = 0; x < kWidth; x++) isRight &= pixels[i * kRow / sizeof(uint32_t) + x] == firstRound + i;
        wrong += !isRight;
    }
    return wrong;
}
