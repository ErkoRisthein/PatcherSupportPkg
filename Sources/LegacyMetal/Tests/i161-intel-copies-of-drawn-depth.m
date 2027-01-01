// i161-intel-copies-of-drawn-depth: a large copy right after a pass must see the pass's depth, and one into the texture must stay on top of it, whatever
// follows in the command buffer. Haswell's driver hands copies of more than 128 KB to a unit of their own, which waited only for depth textures with
// HiZ. Those with several levels or slices are made without it there (s22, s42), so a copy of a shadow map held the depth from before the pass if the
// app encoded anything after it. Fix: LegacyMetalCompat (IntelCopies.m), overtakesItsDepth. Checks: depth formats and a color one, textures with and
// without levels and slices, copies to a buffer, to a texture and into the drawn texture, and three kinds of work after them. Argument: GPU name.
#import "repro.h"

typedef struct { MTLPixelFormat format; const char *name; NSUInteger bytesPerTexel; BOOL isDepth; } Format;
static const Format kFormats[] = {{MTLPixelFormatDepth32Float, "Depth32Float", 4, YES}, {MTLPixelFormatDepth16Unorm, "Depth16Unorm", 2, YES},
                                  {MTLPixelFormatDepth32Float_Stencil8, "Depth32Float_Stencil8", 4, YES}, {MTLPixelFormatR32Float, "R32Float", 4, NO}};
typedef struct { const char *name; MTLTextureType type; NSUInteger slices, levels; } Shape;
static const Shape kShapes[] = {{"2D", MTLTextureType2D, 1, 1}, {"2D with levels", MTLTextureType2D, 1, 3},
                                {"array of 1", MTLTextureType2DArray, 1, 1}, {"array of 3", MTLTextureType2DArray, 3, 1}};
typedef enum { ToBuffer, ToTexture, IntoDrawn, kCopies } Copy;
static const char *const kCopyNames[] = {"copied to a buffer", "copied to a texture", "copied over"};
typedef enum { UploadOfOneTexel, UploadToAnother, PassThatClears, kLaterWorks } Later;
static const char *const kLaterNames[] = {"an upload of one texel", "an upload to another texture", "a pass"};
enum { kWidth = 601, kHeight = 443, kRowLength = 2560, kUploaded = 0x3e };  // rows of each format, 256 bytes aligned
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "vertex float4 full(uint id [[vertex_id]]) { float2 p = float2((id << 1) & 2, id & 2); return float4(p * 2 - 1, 0, 1); }\n"
     "fragment float4 zero() { return 0; }\n"
     "fragment void depthOnly(float4 p [[position]]) { if (p.x < 0) discard_fragment(); }\n";  // plain OCLP draws no depth without a fragment function (s21)

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;
static id<MTLDepthStencilState> writesDepth;
static const MTLSize kAll = {kWidth, kHeight, 1};
static const MTLOrigin kStart = {0, 0, 0};

static id<MTLRenderPipelineState> newPipeline(Format format) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"full"], d.fragmentFunction = [library newFunctionWithName:format.isDepth ? @"depthOnly" : @"zero"];
    if (format.isDepth) d.depthAttachmentPixelFormat = format.format;
    else d.colorAttachments[0].pixelFormat = format.format;
    if (format.format == MTLPixelFormatDepth32Float_Stencil8) d.stencilAttachmentPixelFormat = format.format;
    return [dev newRenderPipelineStateWithDescriptor:d error:nil];
}
static id<MTLTexture> newTexture(Format format, Shape shape) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format.format width:kWidth height:kHeight mipmapped:NO];
    d.textureType = shape.type, d.mipmapLevelCount = shape.levels;
    if (shape.type == MTLTextureType2DArray) d.arrayLength = shape.slices;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:d];
}
static MTLRenderPassDescriptor *passOn(id<MTLTexture> texture, NSUInteger slice, MTLLoadAction loadAction) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    const BOOL isColor = texture.pixelFormat == MTLPixelFormatR32Float;
    MTLRenderPassAttachmentDescriptor *a = isColor ? (id)pass.colorAttachments[0] : (id)pass.depthAttachment;
    a.texture = texture, a.slice = slice, a.loadAction = loadAction, a.storeAction = MTLStoreActionStore;
    if (isColor) pass.colorAttachments[0].clearColor = MTLClearColorMake(1, 1, 1, 1);
    else pass.depthAttachment.clearDepth = 1;
    if (texture.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
        pass.stencilAttachment.texture = texture, pass.stencilAttachment.slice = slice;
        pass.stencilAttachment.loadAction = loadAction, pass.stencilAttachment.storeAction = MTLStoreActionStore;
    }
    return pass;
}
static MTLBlitOption planeOf(Format format) {
    return format.format == MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone;
}
static void upload(id<MTLCommandBuffer> cb, id<MTLBuffer> from, id<MTLTexture> to, NSUInteger slice, MTLSize size, MTLBlitOption plane) {
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromBuffer:from sourceOffset:0 sourceBytesPerRow:kRowLength sourceBytesPerImage:kRowLength * kHeight sourceSize:size
               toTexture:to destinationSlice:slice destinationLevel:0 destinationOrigin:kStart options:plane];
    [blit endEncoding];
}
static void copyOut(id<MTLCommandBuffer> cb, id<MTLTexture> from, NSUInteger slice, id<MTLBuffer> to, MTLBlitOption plane) {
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:from sourceSlice:slice sourceLevel:0 sourceOrigin:kStart sourceSize:kAll
                 toBuffer:to destinationOffset:0 destinationBytesPerRow:kRowLength destinationBytesPerImage:kRowLength * kHeight options:plane];
    [blit endEncoding];
}
static void copyBetween(id<MTLCommandBuffer> cb, id<MTLTexture> from, id<MTLTexture> to, NSUInteger slice) {
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:from sourceSlice:slice sourceLevel:0 sourceOrigin:kStart sourceSize:kAll
                toTexture:to destinationSlice:slice destinationLevel:0 destinationOrigin:kStart];
    [blit endEncoding];
}
static void drawZeros(id<MTLCommandBuffer> cb, id<MTLRenderPipelineState> pipeline, id<MTLTexture> target, NSUInteger slice) {
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:passOn(target, slice, MTLLoadActionLoad)];
    [encoder setRenderPipelineState:pipeline];
    [encoder setDepthStencilState:writesDepth];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
static void encodeLater(id<MTLCommandBuffer> cb, Later later, id<MTLTexture> drawn, id<MTLTexture> other, NSUInteger slice, id<MTLBuffer> uploaded, MTLBlitOption plane) {
    if (later == PassThatClears) return [[cb renderCommandEncoderWithDescriptor:passOn(other, slice, MTLLoadActionClear)] endEncoding];
    upload(cb, uploaded, later == UploadToAnother ? other : drawn, slice, later == UploadToAnother ? kAll : MTLSizeMake(1, 1, 1), plane);
}
// How many texels are wrong; the first one may be from the later upload of one texel.
static NSUInteger wrongTexels(id<MTLRenderPipelineState> pipeline, Format format, Shape shape, Copy copy, Later later) {
    const NSUInteger slice = shape.slices - 1;
    const MTLBlitOption plane = planeOf(format);
    id<MTLTexture> drawn = newTexture(format, shape), other = newTexture(format, shape), copied = newTexture(format, shape);
    id<MTLBuffer> found = [dev newBufferWithLength:kRowLength * kHeight options:MTLResourceStorageModeShared];
    id<MTLBuffer> uploaded = [dev newBufferWithLength:kRowLength * kHeight options:MTLResourceStorageModeShared];
    memset(uploaded.contents, kUploaded, uploaded.length);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    [[cb renderCommandEncoderWithDescriptor:passOn(drawn, slice, MTLLoadActionClear)] endEncoding];
    if (!reproRun(cb)) return NSNotFound;
    cb = [queue commandBuffer];
    drawZeros(cb, pipeline, drawn, slice);
    if (copy == ToBuffer) copyOut(cb, drawn, slice, found, plane);
    else if (copy == ToTexture) copyBetween(cb, drawn, copied, slice);
    else upload(cb, uploaded, drawn, slice, kAll, plane);
    encodeLater(cb, later, drawn, other, slice, uploaded, plane);
    if (!reproRun(cb)) return NSNotFound;
    if (copy != ToBuffer) {
        cb = [queue commandBuffer];
        copyOut(cb, copy == ToTexture ? copied : drawn, slice, found, plane);
        if (!reproRun(cb)) return NSNotFound;
    }
    const uint32_t want = copy == IntoDrawn ? 0x01010101u * kUploaded : 0;
    NSUInteger wrong = 0;
    for (NSUInteger i = 1; i < kWidth * kHeight; i++) {
        const char *texel = (const char *)found.contents + i / kWidth * kRowLength + i % kWidth * format.bytesPerTexel;
        wrong += memcmp(texel, &want, format.bytesPerTexel) != 0;
    }
    return wrong;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "i161-intel-copies-of-drawn-depth";
    if (!(dev = reproDevice(argc, argv, "Intel"))) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    queue = [dev newCommandQueue];
    library = [dev newLibraryWithSource:kSource options:nil error:nil];
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
    d.depthCompareFunction = MTLCompareFunctionAlways, d.depthWriteEnabled = YES;
    writesDepth = [dev newDepthStencilStateWithDescriptor:d];
    NSMutableString *examples = [NSMutableString string];
    int ways = 0, wrongWays = 0;
    for (size_t f = 0; f < sizeof kFormats / sizeof *kFormats; f++) {
        id<MTLRenderPipelineState> pipeline = newPipeline(kFormats[f]);
        if (!pipeline) return FAIL(bug, "%s: no pipeline for %s", name, kFormats[f].name);
        for (size_t s = 0; s < sizeof kShapes / sizeof *kShapes; s++) for (Copy copy = 0; copy < kCopies; copy++) for (Later later = 0; later < kLaterWorks; later++) @autoreleasepool {
            const NSUInteger wrong = wrongTexels(pipeline, kFormats[f], kShapes[s], copy, later);
            ways++;
            if (wrong == NSNotFound) return FAIL(bug, "%s: GPU error with %s %s", name, kFormats[f].name, kShapes[s].name);
            enum { kExamples = 4 };
            if (!wrong || wrongWays++ >= kExamples) continue;
            [examples appendFormat:@"%s%s %s, %s, then %s: %lu texels", examples.length ? "; " : "", kFormats[f].name, kShapes[s].name, kCopyNames[copy], kLaterNames[later], wrong];
        }
    }
    if (wrongWays) return FAIL(bug, "%s: %d of %d copies right after a pass are wrong: %s", name, wrongWays, ways, examples.UTF8String);
    return PASS(bug, "%s: %d large copies right after a pass see what it drew, or stay on top of it", name, ways);
}}
