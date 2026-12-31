// s126-intel-depth16-half-blocks: the last rows of a depth texture must be depth-tested against its depth. Ivy Bridge GPUs write a block of 8x4
// texels of the coarse depth (HiZ) only when a draw covers more than its first two rows: always with 16-bit depth, with 32-bit depth where the
// HiZ holds the byte 0xfe. In a texture whose height leaves one or two rows over, those were tested against what the memory held before. Fix:
// LegacyMetalCompat/IntelTextures.m and IntelDepthCopies.m. Checks: textures of 13 to 16 rows, cleared or filled by a copy, then one draw that
// passes or fails everywhere; in memory of a heap filled with a byte before the first pass, or after it, one slice or the last of three, and
// textures without a heap. Only for Intel GPUs. Textures that had a pass before, Depth32Float_Stencil8 and the byte 0xfe are only
// for Ivy Bridge: a Haswell GPU hung soon after the first of these. Argument: GPU name.
#import "repro.h"

enum { kBytesPerRow = 256, kMostRows = 16, kUntilReused = 600 };
static const float kBefore = 0.75f;
static const uint8_t kFillings[] = {0x05, 0x46, 0x7d, 0xff, 0xfe};  // HiZ that says nearer, two kinds of it, one that says nothing, and one that 32-bit draws leave
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 full(uint i [[vertex_id]], constant float &z [[buffer(0)]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, z, 1); }\n";

typedef struct { MTLCompareFunction test; float depth, want; } Draw;
static const Draw kDraws[] = {
    {MTLCompareFunctionLess, 0.5f, 0.5f}, {MTLCompareFunctionGreater, 0.5f, kBefore}, {MTLCompareFunctionLess, 0.875f, kBefore}, {MTLCompareFunctionGreater, 0.875f, 0.875f}};
enum { kDrawCount = sizeof kDraws / sizeof *kDraws };
typedef struct { MTLPixelFormat format; const char *name; NSUInteger bytes; id<MTLRenderPipelineState> pipeline; } Format;
typedef struct { NSUInteger width, height, slices; BOOL isCopied; const Draw *draw; } Case;
static BOOL hasStencil(MTLPixelFormat format) { return format == MTLPixelFormatDepth32Float_Stencil8; }
static MTLBlitOption depthOf(MTLPixelFormat format) { return hasStencil(format) ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone; }

static float depthAt(const Format *format, id<MTLBuffer> texels, NSUInteger x, NSUInteger y) {
    const char *at = (const char *)texels.contents + y * kBytesPerRow + x * format->bytes;
    return format->bytes == 2 ? *(const uint16_t *)at / 65535.f : *(const float *)at;
}
static id<MTLBuffer> filledTexels(id<MTLDevice> dev, const Format *format, float depth) {
    id<MTLBuffer> texels = [dev newBufferWithLength:kBytesPerRow * kMostRows options:MTLResourceStorageModeShared];
    for (NSUInteger i = 0; i < texels.length / format->bytes; i++)
        format->bytes == 2 ? (((uint16_t *)texels.contents)[i] = lrintf(depth * 65535)) : (((float *)texels.contents)[i] = depth);
    return texels;
}
static MTLTextureDescriptor *descriptorOf(const Format *format, const Case *c) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format->format width:c->width height:c->height mipmapped:NO];
    if (c->slices > 1) d.textureType = MTLTextureType2DArray, d.arrayLength = c->slices;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return d;
}
static MTLRenderPassDescriptor *passOn(id<MTLTexture> texture, NSUInteger slice, MTLLoadAction depthLoadAction) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = texture, pass.depthAttachment.slice = slice, pass.depthAttachment.clearDepth = kBefore;
    pass.depthAttachment.loadAction = depthLoadAction, pass.depthAttachment.storeAction = MTLStoreActionStore;
    if (!hasStencil(texture.pixelFormat)) return pass;
    pass.stencilAttachment.texture = texture, pass.stencilAttachment.slice = slice;
    pass.stencilAttachment.loadAction = MTLLoadActionClear, pass.stencilAttachment.storeAction = MTLStoreActionStore;
    return pass;
}
// The heap has to live as long as its texture is used: the caller keeps it. A used one had a pass before the memory was filled.
static id<MTLTexture> textureInFilledMemory(id<MTLCommandQueue> queue, MTLTextureDescriptor *descriptor, uint8_t filling, BOOL isUsed, id<MTLHeap> *heap) {
    MTLHeapDescriptor *d = [MTLHeapDescriptor new];
    d.size = [queue.device heapTextureSizeAndAlignWithDescriptor:descriptor].size, d.storageMode = MTLStorageModePrivate, d.hazardTrackingMode = MTLHazardTrackingModeTracked;
    *heap = [queue.device newHeapWithDescriptor:d];
    id<MTLTexture> used = isUsed ? [*heap newTextureWithDescriptor:descriptor] : nil;
    if (used) {
        id<MTLCommandBuffer> before = [queue commandBuffer];
        [[before renderCommandEncoderWithDescriptor:passOn(used, 0, MTLLoadActionClear)] endEncoding];
        if (!reproRun(before)) return nil;
        [used makeAliasable];
    }
    id<MTLBuffer> memory = [*heap newBufferWithLength:d.size options:MTLResourceStorageModePrivate];
    if (!memory) return nil;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit fillBuffer:memory range:NSMakeRange(0, memory.length) value:filling];
    [blit endEncoding];
    if (!reproRun(cb)) return nil;
    if (used) return used;
    [memory makeAliasable];
    return [*heap newTextureWithDescriptor:descriptor];
}

static NSString *whatIsWrong(id<MTLCommandQueue> queue, const Format *format, id<MTLTexture> texture, const Case *c, id<MTLBuffer> before, id<MTLDepthStencilState> test) {
    const MTLOrigin origin = MTLOriginMake(0, 0, 0);
    const MTLSize size = MTLSizeMake(c->width, c->height, 1);
    const NSUInteger slice = c->slices - 1, bytes = kBytesPerRow * c->height;
    id<MTLBuffer> out = [queue.device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    if (c->isCopied) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromBuffer:before sourceOffset:0 sourceBytesPerRow:kBytesPerRow sourceBytesPerImage:bytes sourceSize:size toTexture:texture
            destinationSlice:slice destinationLevel:0 destinationOrigin:origin options:depthOf(format->format)];
        [blit endEncoding];
    }
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:passOn(texture, slice, c->isCopied ? MTLLoadActionLoad : MTLLoadActionClear)];
    [encoder setRenderPipelineState:format->pipeline];
    [encoder setDepthStencilState:test];
    [encoder setVertexBytes:&c->draw->depth length:sizeof(float) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:texture sourceSlice:slice sourceLevel:0 sourceOrigin:origin sourceSize:size toBuffer:out destinationOffset:0
        destinationBytesPerRow:kBytesPerRow destinationBytesPerImage:bytes options:depthOf(format->format)];
    [blit endEncoding];
    if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
    for (NSUInteger y = 0; y < c->height; y++) for (NSUInteger x = 0; x < c->width; x++) {
        const float got = depthAt(format, out, x, y);
        if (fabsf(got - c->draw->want) > 1e-4f)
            return [NSString stringWithFormat:@"%.3f drawn over %.3f if %s: (%lu,%lu) is %.4f, want %.4f", c->draw->depth, kBefore,
                                              c->draw->test == MTLCompareFunctionLess ? "less" : "greater", x, y, got, c->draw->want];
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s126-intel-depth16-half-blocks";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    if (![dev.name containsString:@"Intel"]) return SKIP(bug, "%s: leftovers in the coarse depth can hang a GPU, this is only for Intel ones", name);
    const BOOL isIvyBridge = [dev.name containsString:@"HD Graphics 4000"];
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLDepthStencilState> tests[kDrawCount];
    for (int i = 0; i < kDrawCount; i++) {
        MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
        d.depthCompareFunction = kDraws[i].test, d.depthWriteEnabled = YES;
        tests[i] = [dev newDepthStencilStateWithDescriptor:d];
    }
    Format formats[] = {{MTLPixelFormatDepth16Unorm, "Depth16Unorm", 2, nil}, {MTLPixelFormatDepth32Float, "Depth32Float", 4, nil},
                        {MTLPixelFormatDepth32Float_Stencil8, "Depth32Float_Stencil8", 4, nil}};
    const int formatCount = isIvyBridge ? 3 : 2;
    int inHeaps = 0;
    for (int f = 0; f < formatCount; f++) {
        Format *format = &formats[f];
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"], p.depthAttachmentPixelFormat = format->format;
        if (hasStencil(format->format)) p.stencilAttachmentPixelFormat = format->format;
        format->pipeline = [dev newRenderPipelineStateWithDescriptor:p error:&error];
        if (!format->pipeline) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        id<MTLBuffer> before = filledTexels(dev, format, kBefore);
        for (NSUInteger height = 13; height <= kMostRows; height++) for (NSUInteger width = 24; width <= 27; width += 3) for (NSUInteger slices = 1; slices <= 3; slices += 2)
        for (int isCopied = 0; isCopied < 2; isCopied++) for (int i = 0; i < kDrawCount; i++) for (size_t b = 0; b < sizeof kFillings - !isIvyBridge; b++)
        for (int isUsed = 0; isUsed <= (isIvyBridge && slices == 1); isUsed++) @autoreleasepool {
            const Case c = {width, height, slices, isCopied, &kDraws[i]};
            id<MTLHeap> heap;
            id<MTLTexture> texture = textureInFilledMemory(queue, descriptorOf(format, &c), kFillings[b], isUsed, &heap);
            if (!texture) continue;
            NSString *wrong = whatIsWrong(queue, format, texture, &c, before, tests[i]);
            if (wrong) return FAIL(bug, "%s: %s %lux%lu, slice %lu, in a heap's memory that held 0x%02x%s, %s, %s", name, format->name, width, height, slices - 1,
                                   kFillings[b], isUsed ? " after its first pass" : "", isCopied ? "filled by a copy" : "cleared", wrong.UTF8String);
            inHeaps++;
        }
        for (int n = 0; n < kUntilReused; n++) @autoreleasepool {
            const Case c = {1 + n * 7 % 60, 13 + n % 2, 1, n / 2 % 2, &kDraws[n / 4 % kDrawCount]};
            NSString *wrong = whatIsWrong(queue, format, [dev newTextureWithDescriptor:descriptorOf(format, &c)], &c, before, tests[n / 4 % kDrawCount]);
            if (wrong) return FAIL(bug, "%s: %s %lux%lu, the %d. texture without a heap, %s, %s", name, format->name, c.width, c.height, n + 1,
                                   c.isCopied ? "filled by a copy" : "cleared", wrong.UTF8String);
        }
    }
    return PASS(bug, "%s: %d depth textures in heaps and %d others are tested against their depth in all rows", name, inHeaps, formatCount * kUntilReused);
}}
