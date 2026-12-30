// a38-amd-unretained-temporaries: what a fix puts into a command buffer has to live until the GPU is done, also in command buffers that
// don't retain their references (MoltenVK's); the AMD driver has no item like Intel's 91 (s94), so the memory could be used again before.
// Fix: BronzeCompat and LegacyMetalCompat, keepUntilCompleted. Checks: sRGB mipmaps, stencil copies into an array, a pass on a small
// depth-stencil level and passes without attachments give what an ordinary command buffer gives, with the freed memory used again before
// the commit. Argument: GPU name.
#import "repro.h"

enum { Rounds = 12, Side = 64, Slices = 2, Levels = 7, PassSizes = 24 };

typedef id<MTLBuffer> (^Work)(id<MTLCommandBuffer>);  // encodes, returns the buffer that the result is copied into
static id<MTLDevice> gpu;
static id<MTLCommandQueue> queue;
static NSMutableArray *kept;  // what an app keeps alive itself: everything that it made

static id keep(id object) { [kept addObject:object]; return object; }

static id<MTLTexture> newTexture(MTLTextureType type, MTLPixelFormat format, NSUInteger levels, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = type;
    td.pixelFormat = format;
    td.width = td.height = Side;
    td.arrayLength = type == MTLTextureType2DArray ? Slices : 1;
    td.mipmapLevelCount = levels;
    td.usage = usage;
    td.storageMode = MTLStorageModePrivate;
    return keep([gpu newTextureWithDescriptor:td]);
}
static id<MTLBuffer> newBuffer(NSUInteger length) { return keep([gpu newBufferWithLength:length options:MTLResourceStorageModeShared]); }

// The memory that was freed since the encoding is handed out again and filled
static void useFreedMemoryAgain(void) {
    static const NSUInteger kLengths[] = {16, 64, 1024, 4096, Side * Side, Side * Side * 4, Side * Side * 8, 65536};
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    for (size_t l = 0; l < sizeof kLengths / sizeof *kLengths; l++)
        for (int i = 0; i < 24; i++) {
            id<MTLBuffer> filler = keep([gpu newBufferWithLength:kLengths[l] options:MTLResourceStorageModePrivate]);
            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            [be fillBuffer:filler range:NSMakeRange(0, kLengths[l]) value:0xB4];
            [be endEncoding];
        }
    static const MTLPixelFormat kFormats[] = {MTLPixelFormatRGBA8Unorm_sRGB, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatR8Unorm};
    for (size_t f = 0; f < sizeof kFormats / sizeof *kFormats; f++)
        for (NSUInteger levels = 1; levels <= Levels; levels += Levels - 1)
            for (int i = 0; i < 8; i++) newTexture(MTLTextureType2D, kFormats[f], levels, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    [cb commit];
    [cb waitUntilCompleted];
}

static id<MTLBuffer> srgbMipmaps(id<MTLCommandBuffer> cb) {
    id<MTLTexture> texture = newTexture(MTLTextureType2D, MTLPixelFormatRGBA8Unorm_sRGB, Levels, MTLTextureUsageShaderRead);
    id<MTLBuffer> pixels = newBuffer(Side * Side * 4), result = newBuffer(Side * Side * 4);
    for (int i = 0; i < Side * Side * 4; i++) ((uint8_t *)pixels.contents)[i] = (uint8_t)(i * 7 + i / 256);
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromBuffer:pixels sourceOffset:0 sourceBytesPerRow:Side * 4 sourceBytesPerImage:Side * Side * 4 sourceSize:MTLSizeMake(Side, Side, 1)
             toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [be generateMipmapsForTexture:texture];
    [be endEncoding];
    be = [cb blitCommandEncoder];
    for (NSUInteger level = 1, offset = 0; level < Levels; offset += (Side >> level) * (Side >> level) * 4, level++)
        [be copyFromTexture:texture sourceSlice:0 sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(Side >> level, Side >> level, 1) toBuffer:result destinationOffset:offset
            destinationBytesPerRow:(Side >> level) * 4 destinationBytesPerImage:(Side >> level) * (Side >> level) * 4];
    [be endEncoding];
    return result;
}

static id<MTLBuffer> stencilIntoArray(id<MTLCommandBuffer> cb) {
    id<MTLTexture> single = newTexture(MTLTextureType2D, MTLPixelFormatStencil8, 1, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> array = newTexture(MTLTextureType2DArray, MTLPixelFormatStencil8, 1, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLBuffer> values = newBuffer(Side * Side), result = newBuffer(Side * Side * Slices);
    for (int i = 0; i < Side * Side; i++) ((uint8_t *)values.contents)[i] = (uint8_t)(i * 3 + 1);
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    MTLSize size = MTLSizeMake(Side, Side, 1);
    MTLOrigin zero = MTLOriginMake(0, 0, 0);
    [be copyFromBuffer:values sourceOffset:0 sourceBytesPerRow:Side sourceBytesPerImage:Side * Side sourceSize:size toTexture:single
        destinationSlice:0 destinationLevel:0 destinationOrigin:zero];
    for (NSUInteger slice = 0; slice < Slices; slice++)
        [be copyFromTexture:single sourceSlice:0 sourceLevel:0 sourceOrigin:zero sourceSize:size toTexture:array destinationSlice:slice
            destinationLevel:0 destinationOrigin:zero];
    for (NSUInteger slice = 0; slice < Slices; slice++)
        [be copyFromTexture:array sourceSlice:slice sourceLevel:0 sourceOrigin:zero sourceSize:size toBuffer:result
            destinationOffset:slice * Side * Side destinationBytesPerRow:Side destinationBytesPerImage:Side * Side];
    [be endEncoding];
    return result;
}

static id<MTLBuffer> smallDepthStencilLevels(id<MTLCommandBuffer> cb) {
    id<MTLTexture> texture = newTexture(MTLTextureType2D, MTLPixelFormatDepth32Float_Stencil8, Levels, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLBuffer> result = newBuffer(Levels * 512);
    for (int pass = 0; pass < 2; pass++)  // cleared, then loaded and stored again
        for (NSUInteger level = 1; level < Levels; level++) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.depthAttachment.texture = rp.stencilAttachment.texture = texture;
            rp.depthAttachment.level = rp.stencilAttachment.level = level;
            rp.depthAttachment.loadAction = rp.stencilAttachment.loadAction = pass ? MTLLoadActionLoad : MTLLoadActionClear;
            rp.depthAttachment.storeAction = rp.stencilAttachment.storeAction = MTLStoreActionStore;
            rp.depthAttachment.clearDepth = level / 8.0;
            rp.stencilAttachment.clearStencil = (uint32_t)level * 20;
            [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
        }
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    for (NSUInteger level = 1; level < Levels; level++) {
        MTLSize corner = MTLSizeMake(1, 1, 1);
        [be copyFromTexture:texture sourceSlice:0 sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:corner toBuffer:result
            destinationOffset:level * 512 destinationBytesPerRow:256 destinationBytesPerImage:256 options:MTLBlitOptionDepthFromDepthStencil];
        [be copyFromTexture:texture sourceSlice:0 sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:corner toBuffer:result
            destinationOffset:level * 512 + 256 destinationBytesPerRow:256 destinationBytesPerImage:256 options:MTLBlitOptionStencilFromDepthStencil];
    }
    [be endEncoding];
    return result;
}

static id<MTLRenderPipelineState> counting;
static id<MTLBuffer> withoutAttachments(id<MTLCommandBuffer> cb) {  // more sizes than the fix keeps targets for
    id<MTLBuffer> result = newBuffer(PassSizes * 4);
    for (NSUInteger i = 0; i < PassSizes; i++) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.renderTargetWidth = rp.renderTargetHeight = 8 + i;
        rp.defaultRasterSampleCount = 1;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:counting];
        [re setFragmentBuffer:result offset:i * 4 atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
    }
    return result;
}

static id<MTLRenderPipelineState> newCountingPipeline(NSError **error) {
    id<MTLLibrary> lib = [gpu newLibraryWithSource:[reproUniqueComment() stringByAppendingString:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2(v & 1, v >> 1) * 4 - 1, 0, 1); }\n"
        "fragment void count(device atomic_uint &fragments [[buffer(0)]]) { atomic_fetch_add_explicit(&fragments, 1, memory_order_relaxed); }\n"]
                                           options:nil error:error];
    if (!lib) return nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"whole"];
    pd.fragmentFunction = [lib newFunctionWithName:@"count"];
    return [gpu newRenderPipelineStateWithDescriptor:pd error:error];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a38-amd-unretained-temporaries";
    if (!(gpu = reproDevice(argc, argv, "AMD"))) return SKIP(bug, "no such GPU");
    const char *name = gpu.name.UTF8String;
    queue = [gpu newCommandQueue];
    kept = [NSMutableArray array];
    NSError *error = nil;
    if (!(counting = newCountingPipeline(&error))) return FAIL(bug, "%s: pipeline without attachments: %s", name, error.localizedDescription.UTF8String);
    static id<MTLBuffer> (*const kWork[])(id<MTLCommandBuffer>) = {srgbMipmaps, stencilIntoArray, smallDepthStencilLevels, withoutAttachments};
    static const char *const kNames[] = {"sRGB mipmaps", "stencil copied into an array", "small depth-stencil levels", "passes without attachments"};
    NSMutableString *problems = [NSMutableString string];
    for (int w = 0; w < 4; w++) {
        int wrong = 0, failed = 0;
        id<MTLBuffer> expected;
        @autoreleasepool {
            id<MTLCommandBuffer> ordinary = [queue commandBuffer];
            expected = kWork[w](ordinary);
            if (!reproRun(ordinary)) return FAIL(bug, "%s: %s: an ordinary command buffer failed", name, kNames[w]);
        }
        for (int round = 0; round < Rounds; round++) {
            id<MTLCommandBuffer> cb;
            id<MTLBuffer> result;
            @autoreleasepool {
                cb = [queue commandBufferWithUnretainedReferences];
                result = kWork[w](cb);
            }
            useFreedMemoryAgain();
            if (!reproRun(cb)) failed++;
            else wrong += memcmp(result.contents, expected.contents, result.length) != 0;
        }
        [kept removeAllObjects];
        if (wrong || failed) [problems appendFormat:@" %s: %d wrong, %d failed;", kNames[w], wrong, failed];
    }
    if (problems.length) return FAIL(bug, "%s, %d rounds without retained references:%s", name, Rounds, problems.UTF8String);
    return PASS(bug, "%s: mipmaps, stencil copies, small depth-stencil levels and passes without attachments are right without retained references", name);
}}
