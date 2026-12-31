// s114-intel-stencil-parts: stencil put into one level and slice (or cube face) must be there for copies and shaders, and leave the stencil
// of the other levels and slices and all depth alone. On Ivy Bridge the driver's copies missed it above level 1 and where a level's sides
// aren't multiples of 8, and passes on small cubes lost it.
// Checks: Stencil8 and Depth32Float_Stencil8, 2D, array and cube, two sizes, all levels; stencil drawn, copied in from a buffer (whole and a
// corner), from a texture of the same kind and from a texture in a heap; read by a copy to a buffer, by a kernel through a view and by a copy
// into a texture with one level. Argument: GPU name.
#import "repro.h"

typedef struct { MTLPixelFormat format; MTLTextureType type; int width, height, levels, slices; const char *name; } Kind;
typedef struct { int level, slice, width, height; } Part;
typedef enum { kDrawn, kCopiedIn, kCornerCopiedIn, kCopiedOver, kCopiedFromHeap, kWays } Way;
static const char *const kWayNames[] = {"drawn", "copied in from a buffer", "a corner copied in from a buffer", "copied in from a texture",
                                        "copied in from a texture in a heap"};
enum { kRowBytes = 256, kPartBytes = 256 * 64 };

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLRenderPipelineState> drawing[2];
static id<MTLComputePipelineState> reading;
static id<MTLDepthStencilState> replacing;

static Part partOf(const Kind *k, int index) {
    int level = index % k->levels;
    return (Part){level, index / k->levels, MAX(1, k->width >> level), MAX(1, k->height >> level)};
}
static BOOL hasDepth(const Kind *k) { return k->format == MTLPixelFormatDepth32Float_Stencil8; }
static MTLBlitOption stencilOnly(const Kind *k) { return hasDepth(k) ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionNone; }
static id<MTLBuffer> buffer(NSUInteger length) { return [dev newBufferWithLength:length options:MTLResourceStorageModeShared]; }

static id<MTLTexture> newWholeTexture(const Kind *k, Part p, MTLTextureUsage usage, id<MTLHeap> heap) {  // with one level and slice, as large as p
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:k->format width:p.width height:p.height mipmapped:NO];
    d.usage = usage;
    d.storageMode = MTLStorageModePrivate;
    return heap ? [heap newTextureWithDescriptor:d] : [dev newTextureWithDescriptor:d];
}
static id<MTLTexture> newTexture(const Kind *k) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:k->format width:k->width height:k->height mipmapped:NO];
    d.textureType = k->type;
    d.mipmapLevelCount = k->levels;
    if (k->type == MTLTextureType2DArray) d.arrayLength = k->slices;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}

// What each part's stencil and depth should be: written by putStencil, compared by check
typedef struct { uint8_t stencil[kPartBytes]; float depth; } Wanted;
static uint8_t pattern(int part, int x, int y, int seed) { return (uint8_t)(part * 29 + x * 3 + y * 7 + seed * 53 + 1); }

static void copyOver(id<MTLCommandBuffer> cb, id<MTLTexture> from, Part p, id<MTLTexture> to, Part q) {  // all of p to the start of q
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:from sourceSlice:p.slice sourceLevel:p.level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(p.width, p.height, 1)
                toTexture:to destinationSlice:q.slice destinationLevel:q.level destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
}
static void copyIn(id<MTLCommandBuffer> cb, const Kind *k, id<MTLTexture> t, Part p, Wanted *w, int part, int seed, BOOL corner) {
    int left = corner ? p.width / 3 : 0, top = corner ? p.height / 3 : 0;
    id<MTLBuffer> rows = buffer(kPartBytes);
    for (int y = top; y < p.height; y++)
        for (int x = left; x < p.width; x++)
            ((uint8_t *)rows.contents)[(y - top) * kRowBytes + x - left] = w->stencil[y * kRowBytes + x] = pattern(part, x, y, seed);
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromBuffer:rows sourceOffset:0 sourceBytesPerRow:kRowBytes sourceBytesPerImage:kPartBytes
              sourceSize:MTLSizeMake(p.width - left, p.height - top, 1) toTexture:t destinationSlice:p.slice destinationLevel:p.level
       destinationOrigin:MTLOriginMake(left, top, 0) options:stencilOnly(k)];
    [blit endEncoding];
}
static void copyDepthIn(id<MTLCommandBuffer> cb, id<MTLTexture> t, Part p, float depth) {
    id<MTLBuffer> rows = buffer(kPartBytes);
    for (int i = 0; i < kPartBytes / 4; i++) ((float *)rows.contents)[i] = depth;
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromBuffer:rows sourceOffset:0 sourceBytesPerRow:kRowBytes sourceBytesPerImage:kPartBytes sourceSize:MTLSizeMake(p.width, p.height, 1)
               toTexture:t destinationSlice:p.slice destinationLevel:p.level destinationOrigin:MTLOriginMake(0, 0, 0)
                 options:MTLBlitOptionDepthFromDepthStencil];
    [blit endEncoding];
}
static void draw(id<MTLCommandBuffer> cb, const Kind *k, id<MTLTexture> t, Part p, Wanted *w, int part, int seed) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    for (int i = 0; i < 1 + hasDepth(k); i++) {
        MTLRenderPassAttachmentDescriptor *a = i ? (id)pass.depthAttachment : (id)pass.stencilAttachment;
        a.texture = t, a.level = p.level, a.slice = p.slice, a.loadAction = MTLLoadActionLoad, a.storeAction = MTLStoreActionStore;
    }
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:drawing[hasDepth(k)]];
    [encoder setDepthStencilState:replacing];
    for (int y = 0; y < p.height; y += MAX(1, p.height / 3)) {
        int height = MIN(MAX(1, p.height / 3), p.height - y);
        uint8_t value = pattern(part, 0, y, seed);
        [encoder setScissorRect:(MTLScissorRect){0, y, p.width, height}];
        [encoder setStencilReferenceValue:value];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        for (int row = y; row < y + height; row++) memset(w->stencil + row * kRowBytes, value, p.width);
    }
    [encoder endEncoding];
}
static void putStencil(id<MTLCommandBuffer> cb, const Kind *k, id<MTLTexture> t, Part p, Wanted *w, int part, int seed, Way way) {
    if (way == kDrawn) return draw(cb, k, t, p, w, part, seed);
    if (way == kCopiedIn || way == kCornerCopiedIn) return copyIn(cb, k, t, p, w, part, seed, way == kCornerCopiedIn);
    MTLHeapDescriptor *d = [MTLHeapDescriptor new];
    d.storageMode = MTLStorageModePrivate;
    d.hazardTrackingMode = MTLHazardTrackingModeTracked;
    d.size = 1 << 20;
    const BOOL inHeap = way == kCopiedFromHeap;
    const Part from = inHeap ? (Part){0, 0, p.width, p.height} : p;
    id<MTLTexture> other = inHeap ? newWholeTexture(k, p, MTLTextureUsageRenderTarget, [dev newHeapWithDescriptor:d]) : newTexture(k);
    copyIn(cb, k, other, from, w, part, seed, NO);
    if (hasDepth(k)) copyDepthIn(cb, other, from, w->depth);
    copyOver(cb, other, from, t, p);
}

typedef enum { kByCopy, kByKernel, kByCopyOfDrawable, kByCopyOfReadable, kReaders } Reader;
static const char *const kReaderNames[] = {"a copy to a buffer", "a kernel", "a copy into a texture for drawing", "a copy into a texture only for reading"};
static void copyOut(id<MTLCommandBuffer> cb, id<MTLTexture> t, Part p, MTLBlitOption options, id<MTLBuffer> to) {
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:t sourceSlice:p.slice sourceLevel:p.level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(p.width, p.height, 1)
                 toBuffer:to destinationOffset:0 destinationBytesPerRow:kRowBytes destinationBytesPerImage:kPartBytes options:options];
    [blit endEncoding];
}
static NSArray<id<MTLBuffer>> *readPart(id<MTLCommandBuffer> cb, const Kind *k, id<MTLTexture> t, Part p) {  // by each reader, then the depth
    NSMutableArray<id<MTLBuffer>> *found = [NSMutableArray array];
    for (int i = 0; i <= kReaders; i++) [found addObject:buffer(kPartBytes)];
    copyOut(cb, t, p, stencilOnly(k), found[kByCopy]);
    if (hasDepth(k)) copyOut(cb, t, p, MTLBlitOptionDepthFromDepthStencil, found[kReaders]);
    for (Reader reader = kByCopyOfDrawable; reader <= kByCopyOfReadable; reader++) {
        const Part whole = {0, 0, p.width, p.height};
        id<MTLTexture> other = newWholeTexture(k, p, reader == kByCopyOfDrawable ? MTLTextureUsageRenderTarget : MTLTextureUsageShaderRead, nil);
        copyOver(cb, t, p, other, whole);
        copyOut(cb, other, whole, stencilOnly(k), found[reader]);
    }
    id<MTLTexture> view = [t newTextureViewWithPixelFormat:hasDepth(k) ? MTLPixelFormatX32_Stencil8 : MTLPixelFormatStencil8
                                               textureType:MTLTextureType2D levels:NSMakeRange(p.level, 1) slices:NSMakeRange(p.slice, 1)];
    id<MTLComputeCommandEncoder> compute = [cb computeCommandEncoder];
    [compute setComputePipelineState:reading];
    [compute setTexture:view atIndex:0];
    [compute setBuffer:found[kByKernel] offset:0 atIndex:0];
    [compute dispatchThreads:MTLSizeMake(p.width, p.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [compute endEncoding];
    return found;
}
static NSString *wrongIn(const Kind *k, Part p, const Wanted *w, NSArray<id<MTLBuffer>> *buffers) {
    for (Reader reader = 0; reader < kReaders; reader++)
        for (int y = 0; y < p.height; y++)
            for (int x = 0; x < p.width; x++) {
                int found = ((uint8_t *)buffers[reader].contents)[y * kRowBytes + x], want = w->stencil[y * kRowBytes + x];
                if (found != want)
                    return [NSString stringWithFormat:@"%s sees stencil %d at (%d,%d), not %d", kReaderNames[reader], found, x, y, want];
            }
    for (int y = 0; hasDepth(k) && y < p.height; y++)
        for (int x = 0; x < p.width; x++) {
            float found = ((float *)((char *)buffers[kReaders].contents + y * kRowBytes))[x];
            if (found != w->depth) return [NSString stringWithFormat:@"depth at (%d,%d) became %g, not %g", x, y, found, w->depth];
        }
    return nil;
}

static NSString *check(const Kind *k, Way way) {
    const int parts = k->levels * k->slices;
    Wanted *wanted = calloc(parts, sizeof *wanted);
    id<MTLTexture> t = newTexture(k);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    for (int i = 0; i < parts; i++) {
        wanted[i].depth = (i + 1) / 64.f;
        if (hasDepth(k)) copyDepthIn(cb, t, partOf(k, i), wanted[i].depth);
        copyIn(cb, k, t, partOf(k, i), &wanted[i], i, 0, NO);
    }
    for (int i = 0; i < parts; i += 2) putStencil(cb, k, t, partOf(k, i), &wanted[i], i, 1, way);  // every other part, to see the rest stay
    NSMutableArray<NSArray<id<MTLBuffer>> *> *found = [NSMutableArray array];
    for (int i = 0; i < parts; i++) [found addObject:readPart(cb, k, t, partOf(k, i))];
    NSString *wrong = reproRun(cb) ? nil : @"command buffer failed";
    for (int i = 0; i < parts && !wrong; i++) {
        Part p = partOf(k, i);
        NSString *what = wrongIn(k, p, &wanted[i], found[i]);
        if (what) wrong = [NSString stringWithFormat:@"%s %dx%d level %d slice %d, %s: %@", k->name, k->width, k->height, p.level, p.slice,
                                                     i % 2 ? "next to the one written" : kWayNames[way], what];
    }
    free(wanted);
    return wrong;
}

static BOOL prepare(void) {
    NSError *error;
    id<MTLLibrary> library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:@
        "#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "vertex float4 whole(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.5, 1); }\n"
        "kernel void readAll(uint2 at [[thread_position_in_grid]], texture2d<uint> t [[texture(0)]], device uchar *to [[buffer(0)]]) {\n"
        "    to[at.y * 256 + at.x] = t.read(at).x;\n"
        "}\n"] options:nil error:&error];
    for (int depth = 0; depth < 2; depth++) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"whole"];
        d.stencilAttachmentPixelFormat = depth ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatStencil8;
        if (depth) d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        drawing[depth] = [dev newRenderPipelineStateWithDescriptor:d error:&error];
    }
    reading = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"readAll"] error:&error];
    MTLStencilDescriptor *replace = [MTLStencilDescriptor new];
    replace.depthStencilPassOperation = MTLStencilOperationReplace;
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
    d.frontFaceStencil = d.backFaceStencil = replace;
    replacing = [dev newDepthStencilStateWithDescriptor:d];
    return drawing[0] && drawing[1] && reading && replacing;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "s114-intel-stencil-parts";
        dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        queue = [dev newCommandQueue];
        if (!prepare()) return FAIL(bug, "%s: no pipelines", dev.name.UTF8String);
        const int sizes[][2] = {{64, 64}, {52, 44}};
        int checked = 0, failed = 0;
        NSString *first;
        for (int s = 0; s < 2; s++)
            for (int f = 0; f < 2; f++) {
                MTLPixelFormat format = f ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatStencil8;
                const int w = sizes[s][0], h = sizes[s][1];
                const Kind kinds[] = {{format, MTLTextureType2D, w, h, 6, 1, f ? "Depth32Float_Stencil8 2D" : "Stencil8 2D"},
                                      {format, MTLTextureType2DArray, w, h, 4, 3, f ? "Depth32Float_Stencil8 array" : "Stencil8 array"},
                                      {format, MTLTextureTypeCube, w, w, 1, 6, f ? "Depth32Float_Stencil8 cube" : "Stencil8 cube"},
                                      {format, MTLTextureTypeCube, w, w, 4, 6, f ? "Depth32Float_Stencil8 mipmapped cube" : "Stencil8 mipmapped cube"}};
                for (int k = 0; k < 4; k++)
                    for (Way way = 0; way < kWays; way++) {
                        @autoreleasepool {
                            NSString *wrong = check(&kinds[k], way);
                            checked++, failed += wrong != nil;
                            if (wrong && !first) first = wrong;
                        }
                    }
            }
        if (failed) return FAIL(bug, "%s: %d of %d: %s", dev.name.UTF8String, failed, checked, first.UTF8String);
        return PASS(bug, "%s: %d textures hold the stencil put into every other level and slice, and nothing else changed", dev.name.UTF8String, checked);
    }
}
