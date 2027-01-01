// i159-intel-early-depth-views: depth must survive a pass that loads it through a view made before the texture's first pass, or through the texture when
// the first pass went through such a view. The Intel drivers prepare the coarse depth (HiZ) in a texture's first pass, but a view has a flag of its own
// for that, from when it was made: on Ivy Bridge a pass over several slices through an early view prepared it again, and all depth was gone. Cubes from
// heaps are such views there from the start (s111). On Haswell the second of texture and view prepared it again. Fix: LegacyMetalCompat (IntelTextures.m),
// prepareOnce and lendNeedForHiZ. Checks: 2D textures, arrays and cubes, their
// own and from heaps; cleared slice by slice, some after a pass over all slices, then loaded by a pass over all; in both orders of texture and view, in one
// command buffer or two. Argument: GPU name.
#import "repro.h"

enum { kSide = 72, kSlices = 6, kBytesPerRow = 512, kBytesPerSlice = kBytesPerRow * kSide };
typedef enum { NoView, EarlyView, LateView, EarlyViewOfRest, kViewKinds } ViewKind;  // the last: from slice 1 on
typedef struct { MTLPixelFormat format; MTLTextureType type; ViewKind view; BOOL inHeap, startsWithAll, clearsThroughView, inTwo; } Way;
static const double kDepthOfAll = 0.875;
static double depthOf(NSUInteger slice) { return (slice + 1) / 8.0; }

static NSUInteger sliceCount(Way way) { return way.type == MTLTextureType2D ? 1 : kSlices; }
static NSUInteger firstInView(Way way) { return way.view == EarlyViewOfRest; }
static id<MTLTexture> newDepth(id<MTLDevice> dev, Way way, id<MTLHeap> *heap) {  // the caller keeps the heap
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = way.type, d.pixelFormat = way.format, d.width = d.height = kSide;
    if (way.type == MTLTextureType2DArray) d.arrayLength = kSlices;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    if (!way.inHeap) return [dev newTextureWithDescriptor:d];
    MTLHeapDescriptor *h = [MTLHeapDescriptor new];
    h.size = [dev heapTextureSizeAndAlignWithDescriptor:d].size, h.storageMode = MTLStorageModePrivate, h.hazardTrackingMode = MTLHazardTrackingModeTracked;
    *heap = [dev newHeapWithDescriptor:h];
    return [*heap newTextureWithDescriptor:d];
}
static id<MTLTexture> newView(id<MTLTexture> texture, Way way) {
    const NSUInteger first = firstInView(way);
    return [texture newTextureViewWithPixelFormat:way.format textureType:way.type levels:NSMakeRange(0, 1) slices:NSMakeRange(first, sliceCount(way) - first)];
}
static void pass(id<MTLCommandBuffer> cb, id<MTLTexture> target, NSUInteger slice, NSUInteger layers, MTLLoadAction loadAction, double depth) {
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    d.depthAttachment.texture = target, d.depthAttachment.slice = slice, d.depthAttachment.clearDepth = depth;
    d.depthAttachment.loadAction = loadAction, d.depthAttachment.storeAction = MTLStoreActionStore;
    if (layers > 1) d.renderTargetArrayLength = layers;
    [[cb renderCommandEncoderWithDescriptor:d] endEncoding];
}
static float depthAt(const char *row, MTLPixelFormat format, NSUInteger x) {
    return format == MTLPixelFormatDepth16Unorm ? ((const uint16_t *)row)[x] / 65535.f : ((const float *)row)[x];
}

// How many texels are wrong, -1 if the GPU reports an error
static long wrongTexels(id<MTLCommandQueue> queue, Way way) {
    const NSUInteger slices = sliceCount(way), first = firstInView(way), step = way.startsWithAll ? 2 : 1;
    id<MTLHeap> heap;
    id<MTLTexture> texture = newDepth(queue.device, way, &heap);
    id<MTLTexture> view = way.view == EarlyView || way.view == EarlyViewOfRest ? newView(texture, way) : nil;
    double want[kSlices];
    for (NSUInteger s = 0; s < slices; s++) want[s] = kDepthOfAll;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    if (way.startsWithAll) {
        if (first) pass(cb, texture, 0, 1, MTLLoadActionClear, kDepthOfAll);
        pass(cb, view ?: texture, 0, slices - first, MTLLoadActionClear, kDepthOfAll);
    }
    for (NSUInteger s = step - 1; s < slices; s += step) {
        const BOOL throughView = way.clearsThroughView && view && s >= first;
        pass(cb, throughView ? view : texture, throughView ? s - first : s, 1, MTLLoadActionClear, want[s] = depthOf(s));
    }
    if (way.inTwo) [cb commit], cb = [queue commandBuffer];
    if (way.view == LateView) view = newView(texture, way);
    id<MTLTexture> loaded = view && !way.clearsThroughView ? view : texture;
    pass(cb, loaded, 0, loaded == texture ? slices : slices - first, MTLLoadActionLoad, 0);
    id<MTLBuffer> out = [queue.device newBufferWithLength:kBytesPerSlice * slices options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    for (NSUInteger s = 0; s < slices; s++)
        [blit copyFromTexture:texture sourceSlice:s sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1) toBuffer:out
              destinationOffset:kBytesPerSlice * s destinationBytesPerRow:kBytesPerRow destinationBytesPerImage:kBytesPerSlice
                      options:way.format == MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone];
    [blit endEncoding];
    if (!reproRun(cb)) return -1;
    long wrong = 0;
    for (NSUInteger s = 0; s < slices; s++) for (NSUInteger y = 0; y < kSide; y++) for (NSUInteger x = 0; x < kSide; x++)
        wrong += !(fabs(depthAt((const char *)out.contents + kBytesPerSlice * s + kBytesPerRow * y, way.format, x) - want[s]) < 1e-4);
    return wrong;
}

static const struct { MTLPixelFormat format; const char *name; } kFormats[] = {
    {MTLPixelFormatDepth16Unorm, "Depth16Unorm"}, {MTLPixelFormatDepth32Float, "Depth32Float"}, {MTLPixelFormatDepth32Float_Stencil8, "Depth32Float_Stencil8"}};
static const struct { MTLTextureType type; const char *name; } kTypes[] = {{MTLTextureType2D, "2D"}, {MTLTextureType2DArray, "array"}, {MTLTextureTypeCube, "cube"}};
static BOOL isWay(Way way) {
    if (way.type == MTLTextureType2D && way.startsWithAll) return NO;               // the same as without
    if (way.type != MTLTextureType2DArray && way.view == EarlyViewOfRest) return NO;  // there is no such view
    return !way.clearsThroughView || way.view == EarlyView || way.view == EarlyViewOfRest;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "i159-intel-early-depth-views";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    static const char *const kViews[] = {"without a view", "a view made first", "a view made later", "a view of slices 1 to 5 made first"};
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    NSMutableString *examples = [NSMutableString string];
    int ways = 0, wrongWays = 0;
    enum { kSwitches = 4, kExamples = 6 };
    for (int f = 0; f < 3; f++) for (int t = 0; t < 3; t++) for (int v = 0; v < kViewKinds; v++) for (int bits = 0; bits < 1 << kSwitches; bits++) @autoreleasepool {
        const Way way = {kFormats[f].format, kTypes[t].type, v, bits & 1, bits >> 1 & 1, bits >> 2 & 1, bits >> 3 & 1};
        if (!isWay(way)) continue;
        ways++;
        const long wrong = wrongTexels(queue, way);
        if (!wrong || wrongWays++ >= kExamples) continue;
        [examples appendFormat:@"%s%s %s%s, %s%s%s%s: ", examples.length ? "; " : "", kFormats[f].name, kTypes[t].name, way.inHeap ? " from a heap" : "", kViews[v],
                               way.clearsThroughView ? ", cleared through it" : "", way.startsWithAll ? ", after a pass over all slices" : "", way.inTwo ? ", in two command buffers" : ""];
        if (wrong < 0) [examples appendString:@"GPU error"];
        else [examples appendFormat:@"%ld texels", wrong];
    }
    if (wrongWays) return FAIL(bug, "%s: %d of %d ways lose depth: %s", name, wrongWays, ways, examples.UTF8String);
    return PASS(bug, "%s: depth stays with views made before and after the first pass, in %d ways", name, ways);
}}
