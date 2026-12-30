// s115-stencil-parts-from-heaps: a Stencil8 texture must hold what passes draw and copies put into each level and slice (or cube face), also
// when it comes from a heap. The AMD driver gives such textures a layout that only one level and slice survive, and the Haswell driver's passes
// and copies disagree on cubes. Fixes: AMDBronzeCompat item 11 (AMD_BRONZE_HEAP_TEXTURES), LegacyMetalCompat's IntelStencilTargets.m.
// Checks: 2D, array and cube with 1 to 3 levels, from the device and from a heap of the size the driver asks for; each part cleared and half of it
// drawn over, read by copies and a kernel; then copied into and read by copies. Then a heap with room for the texels only, where the
// texture may be refused but not be wrong. Argument: GPU name.
#import "repro.h"

static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 fullScreen(uint id [[vertex_id]]) { return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1); }\n"
    "kernel void readPart(texture2d_array<uint> t [[texture(0)]], device uchar *out [[buffer(0)]], constant uint2 &part [[buffer(1)]],\n"
    "                     uint2 at [[thread_position_in_grid]]) { out[at.y * 64 + at.x] = t.read(at, part.x, part.y).x; }\n";

enum { kSize = 64, kPartBytes = kSize * kSize, kCopiedMargin = 8 };
typedef struct { MTLTextureType type; int slices; const char *name; } Shape;
static const Shape kShapes[] = {{MTLTextureType2D, 1, "2D"}, {MTLTextureType2DArray, 3, "array"}, {MTLTextureTypeCube, 6, "cube"}};

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLRenderPipelineState> drawing;
static id<MTLComputePipelineState> reading;
static id<MTLDepthStencilState> incrementing;

static uint8_t clearedTo(int level, int slice) { return (uint8_t)(10 + level * 10 + slice); }
static uint8_t copiedIn(int level, int slice, int x, int y) { return (uint8_t)(1 + level * 40 + slice * 17 + x * 3 + y * 5); }
static NSUInteger partOffset(const Shape *shape, int level, int slice) { return (NSUInteger)(level * shape->slices + slice) * kPartBytes; }
static int copiedSize(int level) { return (kSize >> level) - (level ? 0 : kCopiedMargin); }

static MTLTextureDescriptor *described(const Shape *shape, int levels) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatStencil8 width:kSize height:kSize mipmapped:NO];
    d.textureType = shape->type;
    d.mipmapLevelCount = levels;
    if (shape->type == MTLTextureType2DArray) d.arrayLength = shape->slices;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    return d;
}
static id<MTLTexture> fromHeap(MTLTextureDescriptor *d, NSUInteger size) {
    MTLHeapDescriptor *h = [MTLHeapDescriptor new];
    h.size = size;
    h.storageMode = MTLStorageModePrivate;
    h.hazardTrackingMode = MTLHazardTrackingModeTracked;
    return [[dev newHeapWithDescriptor:h] newTextureWithDescriptor:d];
}

static void eachPart(const Shape *shape, int levels, void (^body)(int level, int slice, int size)) {
    for (int level = 0; level < levels; level++)
        for (int slice = 0; slice < shape->slices; slice++) body(level, slice, kSize >> level);
}
static void drawPart(id<MTLCommandBuffer> cb, id<MTLTexture> texture, int level, int slice, int size) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.stencilAttachment.texture = texture;
    pass.stencilAttachment.level = level;
    pass.stencilAttachment.slice = slice;
    pass.stencilAttachment.clearStencil = clearedTo(level, slice);
    pass.stencilAttachment.loadAction = MTLLoadActionClear;
    pass.stencilAttachment.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:drawing];
    [encoder setDepthStencilState:incrementing];
    [encoder setScissorRect:(MTLScissorRect){0, 0, size, size / 2}];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
static id<MTLBuffer> copyOut(id<MTLCommandBuffer> cb, id<MTLTexture> texture, const Shape *shape, int levels) {
    id<MTLBuffer> parts = [dev newBufferWithLength:partOffset(shape, levels, 0) options:0];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    eachPart(shape, levels, ^(int level, int slice, int size) {
        [blit copyFromTexture:texture sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(size, size, 1)
                     toBuffer:parts destinationOffset:partOffset(shape, level, slice) destinationBytesPerRow:kSize destinationBytesPerImage:kPartBytes];
    });
    [blit endEncoding];
    return parts;
}
static void copyIn(id<MTLCommandBuffer> cb, id<MTLTexture> texture, const Shape *shape, int levels) {
    id<MTLBuffer> parts = [dev newBufferWithLength:partOffset(shape, levels, 0) options:0];
    uint8_t *texels = parts.contents;
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    eachPart(shape, levels, ^(int level, int slice, int size) {
        for (int at = 0; at < kPartBytes; at++) texels[partOffset(shape, level, slice) + at] = copiedIn(level, slice, at % kSize, at / kSize);
        [blit copyFromBuffer:parts sourceOffset:partOffset(shape, level, slice) sourceBytesPerRow:kSize sourceBytesPerImage:kPartBytes
                  sourceSize:MTLSizeMake(copiedSize(level), copiedSize(level), 1) toTexture:texture destinationSlice:slice destinationLevel:level
           destinationOrigin:MTLOriginMake(0, 0, 0)];
    });
    [blit endEncoding];
}
static id<MTLBuffer> readWithKernel(id<MTLCommandBuffer> cb, id<MTLTexture> texture, const Shape *shape, int levels) {
    id<MTLBuffer> parts = [dev newBufferWithLength:partOffset(shape, levels, 0) options:0];
    id<MTLTexture> slices = [texture newTextureViewWithPixelFormat:MTLPixelFormatStencil8 textureType:MTLTextureType2DArray
                                                            levels:NSMakeRange(0, levels) slices:NSMakeRange(0, shape->slices)];
    if (!slices) return nil;
    id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
    [encoder setComputePipelineState:reading];
    [encoder setTexture:slices atIndex:0];
    eachPart(shape, levels, ^(int level, int slice, int size) {
        const uint32_t part[] = {(uint32_t)slice, (uint32_t)level};
        [encoder setBuffer:parts offset:partOffset(shape, level, slice) atIndex:0];
        [encoder setBytes:part length:sizeof part atIndex:1];
        [encoder dispatchThreads:MTLSizeMake(size, size, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    });
    [encoder endEncoding];
    return parts;
}

static NSString *difference(id<MTLBuffer> parts, const Shape *shape, int levels, NSString *what, BOOL afterCopy) {
    __block NSString *found = nil;
    eachPart(shape, levels, ^(int level, int slice, int size) {
        const uint8_t *texels = (const uint8_t *)parts.contents + partOffset(shape, level, slice);
        const int checked = afterCopy ? copiedSize(level) : size;
        for (int y = 0; y < checked; y++)
            for (int x = 0; x < checked && !found; x++) {
                const uint8_t drawn = (uint8_t)(clearedTo(level, slice) + (y < size / 2)), want = afterCopy ? copiedIn(level, slice, x, y) : drawn;
                const uint8_t got = texels[y * kSize + x];
                if (got != want) found = [NSString stringWithFormat:@"%@, level %d slice %d (%d,%d): %d instead of %d", what, level, slice, x, y, got, want];
            }
    });
    return found;
}
static NSString *fault(id<MTLTexture> texture, const Shape *shape, int levels) {
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    eachPart(shape, levels, ^(int level, int slice, int size) { drawPart(cb, texture, level, slice, size); });
    id<MTLBuffer> drawn = copyOut(cb, texture, shape, levels), read = readWithKernel(cb, texture, shape, levels);
    copyIn(cb, texture, shape, levels);
    id<MTLBuffer> copied = copyOut(cb, texture, shape, levels);
    if (!read) return @"no view for the kernel";
    if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
    return difference(drawn, shape, levels, @"drawn, then copied out", NO) ?: difference(read, shape, levels, @"drawn, then read by a kernel", NO)
               ?: difference(copied, shape, levels, @"copied in, then out", YES);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "s115-stencil-parts-from-heaps";
        dev = reproDevice(argc, argv, "AMD");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        queue = [dev newCommandQueue];
        NSError *error = nil;
        id<MTLLibrary> library = [dev newLibraryWithSource:[source stringByAppendingString:reproUniqueComment()] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", name, error.localizedDescription.UTF8String);
        MTLRenderPipelineDescriptor *pipeline = [MTLRenderPipelineDescriptor new];
        pipeline.vertexFunction = [library newFunctionWithName:@"fullScreen"];
        pipeline.stencilAttachmentPixelFormat = MTLPixelFormatStencil8;
        drawing = [dev newRenderPipelineStateWithDescriptor:pipeline error:&error];
        reading = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"readPart"] error:&error];
        if (!drawing || !reading) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);
        MTLDepthStencilDescriptor *state = [MTLDepthStencilDescriptor new];
        state.frontFaceStencil.depthStencilPassOperation = state.backFaceStencil.depthStencilPassOperation = MTLStencilOperationIncrementClamp;
        incrementing = [dev newDepthStencilStateWithDescriptor:state];

        int checked = 0, wrong = 0;
        NSString *first = nil;
        for (size_t s = 0; s < sizeof kShapes / sizeof *kShapes; s++)
            for (int levels = 1; levels <= 3; levels++) {
                const Shape *shape = &kShapes[s];
                MTLTextureDescriptor *d = described(shape, levels);
                const NSUInteger asked = [dev heapTextureSizeAndAlignWithDescriptor:d].size;
                NSUInteger texels = 0;
                for (int level = 0; level < levels; level++) texels += (NSUInteger)shape->slices * (kSize >> level) * (kSize >> level);
                for (int from = 0; from < 3; from++)
                    @autoreleasepool {
                        static const char *const kFrom[] = {"the device", "a heap", "a tight heap"};
                        id<MTLTexture> texture = from == 0 ? [dev newTextureWithDescriptor:d] : fromHeap(d, from == 1 ? asked : texels);
                        if (!texture && from == 2) continue;
                        NSString *found = !texture ? @"no texture" : from == 2 ? nil : fault(texture, shape, levels);
                        checked++;
                        if (!found) continue;
                        wrong++;
                        if (!first) first = [NSString stringWithFormat:@"%s with %d level(s) from %s: %@", shape->name, levels, kFrom[from], found];
                    }
            }
        if (wrong) return FAIL(bug, "%s: %d of %d stencil textures wrong, first a %s", name, wrong, checked, first.UTF8String);
        return PASS(bug, "%s: %d stencil textures, their own and from heaps, hold what is drawn and copied into every level and slice", name, checked);
    }
}
