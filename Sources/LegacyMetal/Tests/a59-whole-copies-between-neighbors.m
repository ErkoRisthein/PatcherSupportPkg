// a59-whole-copies-between-neighbors: copies of whole slices have to arrive when both textures share their memory or lie next to each other.
// AMD's driver looked whether two such textures overlap, with the address of each texture but the size of all the memory behind it, a whole buffer or
// surface. If it thought so, it moved all of that memory instead, past the end of the target. Between two slices of one texture it copied nothing.
// Each way also checks the memory behind the target. ALL=1 lists every wrong way. Argument: GPU name.
#import "repro.h"
#import <IOSurface/IOSurface.h>

enum { kWidth = 13, kHeight = 6, kOld = 0xee, kGuard = 0xa5, kPlace = 0x4000, kGuardSize = 0x8000 };
typedef enum { BySlices, ByTexture, kCalls } Call;
static const char *const kCallNames[] = {"by slices", "by texture"};
typedef struct { MTLPixelFormat format; const char *name; NSUInteger bytes; } Format;
static const Format kFormats[] = {{MTLPixelFormatR8Uint, "R8Uint", 1}, {MTLPixelFormatRG8Uint, "RG8Uint", 2}, {MTLPixelFormatRGBA8Unorm, "RGBA8Unorm", 4}, {MTLPixelFormatRGBA32Float, "RGBA32Float", 16}};

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static int ways, wrongWays;
static NSMutableString *wrongOnes;

static NSUInteger rowOf(const Format *f) {
    const NSUInteger alignment = [dev minimumLinearTextureAlignmentForPixelFormat:f->format];
    return (kWidth * f->bytes + alignment - 1) / alignment * alignment;
}
static uint8_t byteAt(NSUInteger x, NSUInteger y) { return (uint8_t)(x * 7 + y * 29 + 1) & 0x3f; }
static id<MTLBuffer> texels(const Format *f, NSUInteger row, BOOL old) {
    id<MTLBuffer> b = [dev newBufferWithLength:row * kHeight options:MTLResourceStorageModeShared];
    for (NSUInteger y = 0; y < kHeight; y++) for (NSUInteger x = 0; x < row; x++) ((uint8_t *)b.contents)[y * row + x] = old ? 0x2e : byteAt(x, y);
    return b;
}
static void upload(id<MTLBlitCommandEncoder> blit, id<MTLTexture> t, NSUInteger slice, const Format *f, BOOL old) {
    const NSUInteger row = rowOf(f);
    [blit copyFromBuffer:texels(f, row, old) sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:row * kHeight sourceSize:MTLSizeMake(kWidth, kHeight, 1)
               toTexture:t destinationSlice:slice destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
}
static void copy(id<MTLBlitCommandEncoder> blit, Call call, id<MTLTexture> from, NSUInteger slice, id<MTLTexture> to, NSUInteger toSlice) {
    if (call == ByTexture) [blit copyFromTexture:from toTexture:to];
    else [blit copyFromTexture:from sourceSlice:slice sourceLevel:0 toTexture:to destinationSlice:toSlice destinationLevel:0 sliceCount:1 levelCount:1];
}
// Copies, reads the target back and counts the wrong bytes there and in the memory behind it.
static void check(NSString *what, const Format *f, Call call, id<MTLTexture> from, NSUInteger slice, id<MTLTexture> to, NSUInteger toSlice, id<MTLBuffer> guard) {
    const NSUInteger row = rowOf(f);
    id<MTLBuffer> found = [dev newBufferWithLength:row * kHeight options:MTLResourceStorageModeShared], behind = guard ? [dev newBufferWithLength:guard.length options:MTLResourceStorageModeShared] : nil;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (guard) [blit fillBuffer:guard range:NSMakeRange(0, guard.length) value:kGuard];
    upload(blit, from, slice, f, NO), upload(blit, to, toSlice, f, YES);
    [blit endEncoding], blit = [cb blitCommandEncoder];
    copy(blit, call, from, slice, to, toSlice);
    [blit endEncoding], blit = [cb blitCommandEncoder];
    [blit copyFromTexture:to sourceSlice:toSlice sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kWidth, kHeight, 1)
                 toBuffer:found destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * kHeight];
    if (guard) [blit copyFromBuffer:guard sourceOffset:0 toBuffer:behind destinationOffset:0 size:guard.length];
    [blit endEncoding];
    const BOOL ran = reproRun(cb);
    int wrong = 0, spoiled = 0;
    for (NSUInteger y = 0; y < kHeight; y++) for (NSUInteger x = 0; x < kWidth * f->bytes; x++) wrong += ((const uint8_t *)found.contents)[y * row + x] != byteAt(x, y);
    for (NSUInteger i = 0; i < behind.length; i++) spoiled += ((const uint8_t *)behind.contents)[i] != kGuard;
    ways++;
    if (ran && !wrong && !spoiled) return;
    if (wrongWays++ < 4 || getenv("ALL"))
        [wrongOnes appendFormat:@"\n    %@, %s, %s: %@%d of %lu bytes wrong, %d behind the target overwritten", what, f->name, kCallNames[call], ran ? @"" : @"GPU error, ", wrong, kWidth * kHeight * f->bytes, spoiled];
}
static MTLTextureDescriptor *descriptor(const Format *f, MTLStorageMode storage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f->format width:kWidth height:kHeight mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, d.storageMode = storage, d.hazardTrackingMode = MTLHazardTrackingModeTracked;
    return d;
}
static id<MTLTexture> textureOn(id<MTLBuffer> buffer, NSUInteger offset, const Format *f) {
    return [buffer newTextureWithDescriptor:descriptor(f, buffer.storageMode) offset:offset bytesPerRow:rowOf(f)];
}
static id<MTLBuffer> bufferAt(id<MTLHeap> heap, NSUInteger offset, NSUInteger size) {
    if (!heap) return [dev newBufferWithLength:size options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked];
    return [heap newBufferWithLength:size options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked offset:offset];
}
static void onBuffers(const Format *f, Call call) {
    const NSUInteger size = rowOf(f) * kHeight, aligned = (size + 0xfff) / 0x1000 * 0x1000;
    MTLHeapDescriptor *d = [MTLHeapDescriptor new];
    d.type = MTLHeapTypePlacement, d.size = kPlace + 4 * aligned + kGuardSize, d.storageMode = MTLStorageModePrivate, d.hazardTrackingMode = MTLHazardTrackingModeTracked;
    id<MTLHeap> heap = [dev supportsFamily:MTLGPUFamilyMac2] ? [dev newHeapWithDescriptor:d] : nil;  // others have no placement heaps
    for (int backwards = 0; backwards < 2; backwards++) {
        id<MTLBuffer> both = bufferAt(heap, kPlace, 2 * aligned), guard = bufferAt(heap, kPlace + 2 * aligned, kGuardSize);
        id<MTLTexture> first = textureOn(both, 0, f), second = textureOn(both, aligned, f);
        check(backwards ? @"two textures on a buffer, backwards" : @"two textures on a buffer", f, call, backwards ? second : first, 0, backwards ? first : second, 0, guard);
        // A buffer whose texture starts late, and another one right behind it.
        const NSUInteger late = rowOf(f);
        id<MTLBuffer> one = bufferAt(heap, kPlace, late + aligned), two = bufferAt(heap, kPlace + late + aligned, aligned);
        first = textureOn(one, late, f), second = textureOn(two, 0, f), guard = bufferAt(heap, kPlace + late + 2 * aligned, kGuardSize);
        check(backwards ? @"neighboring buffers, backwards" : @"neighboring buffers", f, call, backwards ? second : first, 0, backwards ? first : second, 0, guard);
    }
}
static void onPlanes(const Format *f, Call call) {
    const size_t row = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, kWidth * f->bytes), size = IOSurfaceAlignProperty(kIOSurfacePlaneSize, row * kHeight);
    NSMutableArray *planes = [NSMutableArray array];
    for (int i = 0; i < 2; i++) [planes addObject:@{(id)kIOSurfacePlaneWidth: @(kWidth), (id)kIOSurfacePlaneHeight: @(kHeight), (id)kIOSurfacePlaneBytesPerElement: @(f->bytes),
                                                    (id)kIOSurfacePlaneBytesPerRow: @(row), (id)kIOSurfacePlaneOffset: @(i * size), (id)kIOSurfacePlaneSize: @(size)}];
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)@{(id)kIOSurfaceWidth: @(kWidth), (id)kIOSurfaceHeight: @(kHeight), (id)kIOSurfaceAllocSize: @(2 * size), (id)kIOSurfacePlaneInfo: planes});
    if (!surface) return;
    id<MTLTexture> first = [dev newTextureWithDescriptor:descriptor(f, MTLStorageModeManaged) iosurface:surface plane:0], second = [dev newTextureWithDescriptor:descriptor(f, MTLStorageModeManaged) iosurface:surface plane:1];
    if (first && second) check(@"two planes of a surface", f, call, first, 0, second, 0, nil), check(@"two planes of a surface, backwards", f, call, second, 0, first, 0, nil);
    CFRelease(surface);
}
static void inOneTexture(const Format *f) {
    MTLTextureDescriptor *d = descriptor(f, MTLStorageModePrivate);
    d.textureType = MTLTextureType2DArray, d.arrayLength = 4;
    id<MTLTexture> array = [dev newTextureWithDescriptor:d];
    id<MTLTexture> views[2];
    for (int i = 0; i < 2; i++) views[i] = [array newTextureViewWithPixelFormat:f->format textureType:MTLTextureType2D levels:NSMakeRange(0, 1) slices:NSMakeRange(1 + i, 1)];
    check(@"two slices of an array", f, BySlices, array, 0, array, 2, nil);
    check(@"two slices of an array, backwards", f, BySlices, array, 3, array, 1, nil);
    for (Call call = 0; call < kCalls; call++) check(@"two views of an array", f, call, views[0], 0, views[1], 0, nil);
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a59-whole-copies-between-neighbors";
    if (!(dev = reproDevice(argc, argv, "Intel"))) return SKIP(bug, "no such GPU");
    queue = [dev newCommandQueue], wrongOnes = [NSMutableString string];
    for (size_t i = 0; i < sizeof kFormats / sizeof *kFormats; i++) @autoreleasepool {
        for (Call call = 0; call < kCalls; call++) onBuffers(&kFormats[i], call), onPlanes(&kFormats[i], call);
        inOneTexture(&kFormats[i]);
    }
    if (wrongWays) return FAIL(bug, "%s: %d of %d copies went wrong:%s", dev.name.UTF8String, wrongWays, ways, wrongOnes.UTF8String);
    return PASS(bug, "%s: %d copies of whole slices arrived, and nothing behind them changed", dev.name.UTF8String, ways);
}}
