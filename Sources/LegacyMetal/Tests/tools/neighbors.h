// For the random tests: with NEIGHBORS=1 a texture from a heap lies between two others, one on a buffer between bytes of the app, and none of them may
// ever change. Call fillNeighbors with a seed's first command buffer, and changedNeighbors once all of its work is done.
#import <Metal/Metal.h>

enum { kNeighborSide = 64, kNeighborRow = 4 * kNeighborSide, kNeighborBytes = kNeighborRow * kNeighborSide, kNeighborByte = 0x5a };
typedef struct { NSUInteger start, end; } Used;  // by the texture, in its buffer
static NSMutableArray<id<MTLTexture>> *neighborTextures;
static NSMutableArray<id<MTLBuffer>> *neighborBuffers;
static NSMutableArray<NSValue *> *usedInBuffers;
static BOOL hasNeighbors(void) { return getenv("NEIGHBORS") != NULL; }
static void forgetNeighbors(void) {
    neighborTextures = [NSMutableArray new], neighborBuffers = [NSMutableArray new], usedInBuffers = [NSMutableArray new];
}

static id<MTLTexture> newTextureBetweenNeighbors(id<MTLDevice> device, MTLTextureDescriptor *d) {
    MTLTextureDescriptor *neighbor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kNeighborSide height:kNeighborSide mipmapped:NO];
    neighbor.storageMode = MTLStorageModePrivate, neighbor.hazardTrackingMode = MTLHazardTrackingModeTracked;
    const MTLSizeAndAlign own = [device heapTextureSizeAndAlignWithDescriptor:d], beside = [device heapTextureSizeAndAlignWithDescriptor:neighbor];
    MTLHeapDescriptor *h = [MTLHeapDescriptor new];
    h.storageMode = MTLStorageModePrivate, h.hazardTrackingMode = d.hazardTrackingMode = MTLHazardTrackingModeTracked;
    h.size = own.size + own.align + 2 * (beside.size + beside.align);
    id<MTLHeap> heap = [device newHeapWithDescriptor:h];
    id<MTLTexture> before = [heap newTextureWithDescriptor:neighbor], texture = [heap newTextureWithDescriptor:d], after = [heap newTextureWithDescriptor:neighbor];
    if (!before || !texture || !after) return nil;
    [neighborTextures addObjectsFromArray:@[before, after]];
    return texture;
}
__attribute__((unused)) static void hasBytesAround(id<MTLBuffer> buffer, Used used) {
    [neighborBuffers addObject:buffer];
    [usedInBuffers addObject:[NSValue valueWithBytes:&used objCType:@encode(Used)]];
}

static void fillNeighbors(id<MTLCommandBuffer> commands) {
    if (!neighborTextures.count && !neighborBuffers.count) return;
    id<MTLBuffer> bytes = [commands.device newBufferWithLength:kNeighborBytes options:MTLResourceStorageModeShared];
    memset(bytes.contents, kNeighborByte, kNeighborBytes);
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (id<MTLTexture> t in neighborTextures)
        [blit copyFromBuffer:bytes sourceOffset:0 sourceBytesPerRow:kNeighborRow sourceBytesPerImage:kNeighborBytes sourceSize:MTLSizeMake(kNeighborSide, kNeighborSide, 1)
                   toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    for (id<MTLBuffer> b in neighborBuffers) [blit fillBuffer:b range:NSMakeRange(0, b.length) value:kNeighborByte];
    [blit endEncoding];
}
static NSUInteger changedBytes(id<MTLBuffer> copy, NSRange range) {
    const uint8_t *bytes = copy.contents;
    NSUInteger changed = 0;
    for (NSUInteger i = range.location; i < NSMaxRange(range); i++) changed += bytes[i] != kNeighborByte;
    return changed;
}
static NSString *changedNeighbors(id<MTLCommandQueue> queue) {  // what was overwritten; nil if nothing
    if (!neighborTextures.count && !neighborBuffers.count) return nil;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    NSMutableArray<id<MTLBuffer>> *copies = [NSMutableArray new];
    for (id<MTLTexture> t in neighborTextures) {
        [copies addObject:[queue.device newBufferWithLength:kNeighborBytes options:MTLResourceStorageModeShared]];
        [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kNeighborSide, kNeighborSide, 1) toBuffer:copies.lastObject
              destinationOffset:0 destinationBytesPerRow:kNeighborRow destinationBytesPerImage:kNeighborBytes];
    }
    for (id<MTLBuffer> b in neighborBuffers) {
        [copies addObject:[queue.device newBufferWithLength:b.length options:MTLResourceStorageModeShared]];
        [blit copyFromBuffer:b sourceOffset:0 toBuffer:copies.lastObject destinationOffset:0 size:b.length];
    }
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    NSMutableString *changed = [NSMutableString new];
    for (NSUInteger i = 0; i < copies.count; i++) {
        const BOOL isTexture = i < neighborTextures.count;
        Used used = {0, 0};
        if (!isTexture) [usedInBuffers[i - neighborTextures.count] getValue:&used size:sizeof used];
        const NSUInteger before = changedBytes(copies[i], NSMakeRange(0, used.start)), after = changedBytes(copies[i], NSMakeRange(used.end, copies[i].length - used.end));
        if (isTexture && after) [changed appendFormat:@" %lu bytes of the texture %s it in the heap", after, i % 2 ? "after" : "before"];
        if (!isTexture && before + after) [changed appendFormat:@" %lu bytes before and %lu after it in the buffer", before, after];
    }
    return changed.length ? changed : nil;
}
