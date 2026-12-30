// s110-amd-parallel-small-stencil: the AMD driver clears for a parallel render pass itself, and its parts only draw. LegacyMetalCompat's fixes
// for stencil on small levels saw nothing but the parts: the clear missed the attached depth (s47), and a part drew into a temporary (s44)
// that never got what the texture held. Fix: BronzeCompat.m changes the parallel pass as a whole. Checks: stencil cleared or loaded, then
// drawn over in the left half, by an ordinary pass and by parallel ones with 0 to 2 sub-encoders, on every level and slice of small
// textures, alone or with depth, readable by shaders or not. On Ivy Bridge only levels 0 and 1: deeper ones hold no stencil (s37).
// Argument: GPU name.
#import "repro.h"

enum { kSmallest = 4, kLargest = 32, kMostLevels = 6, kSlices = 2, kRow = 64, kImage = kRow * kLargest, kMostParts = 2, kOrdinary = -1 };
enum { kHeld = 0x33, kCleared = 0x80, kDrawn = 0x55 };

typedef struct {
    MTLPixelFormat format;
    int withDepth, readable, loads;
    NSUInteger side, level, slice;
    int parts;  // sub-encoders of a parallel pass, or kOrdinary
} Case;

static id<MTLDevice> gpu;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;
static id<MTLDepthStencilState> replaceStencil;
static id<MTLTexture> depthOfAnotherLayout;

static const char *nameOf(MTLPixelFormat format) {
    return format == MTLPixelFormatStencil8 ? "Stencil8" : format == MTLPixelFormatDepth32Float_Stencil8 ? "Depth32Float_Stencil8" : "Depth24Unorm_Stencil8";
}
static NSUInteger levelsOf(NSUInteger side) {
    NSUInteger levels = 0;
    while (side >> levels) levels++;
    return levels;
}
static MTLBlitOption stencilOf(MTLPixelFormat format) {
    return format == MTLPixelFormatStencil8 ? MTLBlitOptionNone : MTLBlitOptionStencilFromDepthStencil;
}

static id<MTLTexture> newTexture(Case c) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType2DArray;
    td.arrayLength = kSlices;
    td.pixelFormat = c.format;
    td.width = td.height = c.side;
    td.mipmapLevelCount = levelsOf(c.side);
    td.usage = MTLTextureUsageRenderTarget | (c.readable ? MTLTextureUsageShaderRead : 0);
    td.storageMode = MTLStorageModePrivate;
    return [gpu newTextureWithDescriptor:td];
}

static id<MTLRenderPipelineState> pipelineFor(MTLPixelFormat format, BOOL withDepth) {
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [library newFunctionWithName:@"full"];
    pd.stencilAttachmentPixelFormat = format;
    if (withDepth) pd.depthAttachmentPixelFormat = format;
    return [gpu newRenderPipelineStateWithDescriptor:pd error:nil];
}

static void fill(id<MTLCommandBuffer> cb, id<MTLTexture> texture, id<MTLBuffer> held) {
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    for (NSUInteger level = 0; level < texture.mipmapLevelCount; level++)
        for (NSUInteger slice = 0; slice < kSlices; slice++)
            [be copyFromBuffer:held sourceOffset:0 sourceBytesPerRow:kRow sourceBytesPerImage:kImage
                    sourceSize:MTLSizeMake(texture.width >> level, texture.height >> level, 1) toTexture:texture destinationSlice:slice
              destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, 0) options:stencilOf(texture.pixelFormat)];
    [be endEncoding];
}

// Leaves the depth unit set up for a large texture.
static void clearAnotherDepth(id<MTLCommandBuffer> cb) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.depthAttachment.texture = depthOfAnotherLayout;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
}

static MTLRenderPassDescriptor *passFor(Case c, id<MTLTexture> texture) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.stencilAttachment.texture = texture;
    rp.stencilAttachment.level = c.level;
    rp.stencilAttachment.slice = c.slice;
    rp.stencilAttachment.loadAction = c.loads ? MTLLoadActionLoad : MTLLoadActionClear;
    rp.stencilAttachment.storeAction = MTLStoreActionStore;
    rp.stencilAttachment.clearStencil = kCleared;
    if (!c.withDepth) return rp;
    rp.depthAttachment.texture = texture;
    rp.depthAttachment.level = c.level;
    rp.depthAttachment.slice = c.slice;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    return rp;
}

static void drawLeftHalf(id<MTLRenderCommandEncoder> re, Case c, id<MTLRenderPipelineState> pipeline) {
    const NSUInteger side = c.side >> c.level;
    [re setRenderPipelineState:pipeline];
    [re setDepthStencilState:replaceStencil];
    [re setStencilReferenceValue:kDrawn];
    [re setScissorRect:(MTLScissorRect){0, 0, MAX(side / 2, 1), side}];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];
}

static void render(id<MTLCommandBuffer> cb, Case c, id<MTLTexture> texture, id<MTLRenderPipelineState> pipeline) {
    MTLRenderPassDescriptor *rp = passFor(c, texture);
    if (c.parts == kOrdinary) {
        drawLeftHalf([cb renderCommandEncoderWithDescriptor:rp], c, pipeline);
        return;
    }
    id<MTLParallelRenderCommandEncoder> pe = [cb parallelRenderCommandEncoderWithDescriptor:rp];
    for (int part = 0; part < c.parts; part++) drawLeftHalf([pe renderCommandEncoder], c, pipeline);
    [pe endEncoding];
}

static uint8_t expected(Case c, NSUInteger x) {
    const NSUInteger drawnWidth = c.parts == 0 ? 0 : MAX((c.side >> c.level) / 2, 1);
    return x < drawnWidth ? kDrawn : c.loads ? kHeld : kCleared;
}

static NSUInteger offsetOf(Case c) { return (c.level * kSlices + c.slice) * kImage; }

static void encode(id<MTLCommandBuffer> cb, Case c, id<MTLRenderPipelineState> pipeline, id<MTLBuffer> held, id<MTLBuffer> out) {
    const NSUInteger side = c.side >> c.level;
    id<MTLTexture> texture = newTexture(c);
    fill(cb, texture, held);
    clearAnotherDepth(cb);
    render(cb, c, texture, pipeline);
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromTexture:texture sourceSlice:c.slice sourceLevel:c.level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(side, side, 1)
               toBuffer:out destinationOffset:offsetOf(c) destinationBytesPerRow:kRow destinationBytesPerImage:kImage options:stencilOf(c.format)];
    [be endEncoding];
}

static int wrongTexels(Case c, id<MTLBuffer> out) {
    const uint8_t *stencil = (const uint8_t *)out.contents + offsetOf(c);
    const NSUInteger side = c.side >> c.level;
    int wrong = 0;
    for (NSUInteger y = 0; y < side; y++)
        for (NSUInteger x = 0; x < side; x++) wrong += stencil[y * kRow + x] != expected(c, x);
    return wrong;
}

static BOOL isIvyBridge(void) { return [gpu.name containsString:@"HD Graphics 4000"]; }
static void eachSubresource(Case c, void (^check)(Case)) {
    const NSUInteger levels = isIvyBridge() ? MIN(levelsOf(c.side), 2) : levelsOf(c.side);
    for (c.level = 0; c.level < levels; c.level++)
        for (c.slice = 0; c.slice < kSlices; c.slice++) check(c);
}

static void prepare(void) {
    queue = [gpu newCommandQueue];
    library = [gpu newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                                         "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.25, 1); }\n"
                                options:nil error:nil];
    MTLDepthStencilDescriptor *sd = [MTLDepthStencilDescriptor new];
    sd.frontFaceStencil.depthStencilPassOperation = sd.backFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
    replaceStencil = [gpu newDepthStencilStateWithDescriptor:sd];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:256 height:256 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    depthOfAnotherLayout = [gpu newTextureWithDescriptor:td];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s110-amd-parallel-small-stencil";
    if (!(gpu = reproDevice(argc, argv, "AMD"))) return SKIP(bug, "no such GPU");
    const char *name = gpu.name.UTF8String;
    prepare();
    id<MTLBuffer> held = [gpu newBufferWithLength:kImage options:MTLResourceStorageModeShared];
    id<MTLBuffer> out = [gpu newBufferWithLength:kImage * kMostLevels * kSlices options:MTLResourceStorageModeShared];
    memset(held.contents, kHeld, held.length);
    const MTLPixelFormat formats[] = {MTLPixelFormatStencil8, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatDepth24Unorm_Stencil8};
    const int formatCount = gpu.depth24Stencil8PixelFormatSupported ? 3 : 2;
    __block int passes = 0, wrong = 0;
    NSMutableString *what = [NSMutableString string];
    Case c = {0};
    for (int f = 0; f < formatCount; f++)
        for (c.format = formats[f], c.withDepth = 0; c.withDepth <= (c.format != MTLPixelFormatStencil8); c.withDepth++) {
            id<MTLRenderPipelineState> pipeline = pipelineFor(c.format, c.withDepth);
            for (c.readable = 0; c.readable <= 1; c.readable++)
                for (c.loads = 0; c.loads <= 1; c.loads++)
                    for (c.parts = kOrdinary; c.parts <= kMostParts; c.parts++)
                        for (c.side = kSmallest; c.side <= kLargest; c.side *= 2) @autoreleasepool {
                            id<MTLCommandBuffer> cb = [queue commandBuffer];
                            eachSubresource(c, ^(Case one) { encode(cb, one, pipeline, held, out); });
                            if (!reproRun(cb)) return FAIL(bug, "%s: command buffer failed", name);
                            eachSubresource(c, ^(Case one) {
                                const int texels = wrongTexels(one, out);
                                passes++;
                                if (!texels || wrong++ > 3) return;
                                [what appendFormat:@" %s%s%s %lux%lu level %lu slice %lu %s by %s pass (%d parts): %d texels;", nameOf(one.format),
                                                   one.withDepth ? " with depth" : "", one.readable ? " for shaders" : "", one.side, one.side, one.level, one.slice,
                                                   one.loads ? "loaded" : "cleared", one.parts == kOrdinary ? "an ordinary" : "a parallel", MAX(one.parts, 0), texels];
                            });
                        }
        }
    if (wrong) return FAIL(bug, "%s: %d of %d passes wrong:%s", name, wrong, passes, what.UTF8String);
    return PASS(bug, "%s: %d ordinary and parallel passes clear, load and draw stencil on small levels right%s", name, passes,
                isIvyBridge() ? " (level 2 and deeper left out: s37)" : "");
}}
