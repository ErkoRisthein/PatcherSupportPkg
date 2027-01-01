// n118-kepler-uploads-on-another-queue: what the CPU wrote must be there for every command buffer committed afterwards, whichever queue it is in.
// The Kepler driver collects uploads (managed textures and buffers, and the code of new shaders) in one command buffer of the device's own, and hangs
// it onto the next command buffer that is committed, in that one's queue. If that queue is still busy, a second queue could run ahead of the upload.
// Here the first queue waits for an event, takes the upload, and the second one reads meanwhile. New shader code isn't tested, since a draw without
// its code loses the GPU. Checks: textures and buffers, with the upload in the reader's own queue (the control) and in the other one.
// Argument: GPU name.
#import "repro.h"

typedef enum { Texture, Buffer, kKinds } Kind;
static const char *const kKindNames[] = {"texture", "buffer"};
typedef enum { UploadInReadersQueue, UploadInOtherQueue, kWays } Way;
static const char *const kWayNames[] = {"its own queue has the upload", "the other queue has the upload"};
typedef struct { BOOL hasGPUError, waitedForOtherQueue, wasOtherQueueBlocked; NSUInteger oldTexels; } Outcome;
enum { kSize = 256, kBytesPerTexel = 4, kRowLength = kSize * kBytesPerTexel, kBytes = kRowLength * kSize, kOld = 0x11, kNew = 0x77, kRounds = 8 };
static const int64_t kReaderMayTake = 200 * NSEC_PER_MSEC;  // far below the time after which a GPU counts as hung

static id<MTLDevice> dev;
static id<MTLCommandQueue> readersQueue, otherQueue;
static id<MTLBuffer> scratch;

static id<MTLResource> newResource(Kind kind) {
    if (kind == Buffer) return [dev newBufferWithLength:kBytes options:MTLResourceStorageModeManaged];
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSize height:kSize mipmapped:NO];
    d.storageMode = MTLStorageModeManaged, d.usage = MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:d];
}
static void writeFromCPU(Kind kind, id<MTLResource> resource, int value) {
    if (kind == Buffer) {
        id<MTLBuffer> buffer = (id<MTLBuffer>)resource;
        memset(buffer.contents, value, kBytes);
        return [buffer didModifyRange:NSMakeRange(0, kBytes)];
    }
    NSMutableData *texels = [NSMutableData dataWithLength:kBytes];
    memset(texels.mutableBytes, value, kBytes);
    [(id<MTLTexture>)resource replaceRegion:MTLRegionMake2D(0, 0, kSize, kSize) mipmapLevel:0 withBytes:texels.bytes bytesPerRow:kRowLength];
}
static id<MTLCommandBuffer> newReader(Kind kind, id<MTLResource> resource, id<MTLBuffer> found) {
    id<MTLCommandBuffer> cb = [readersQueue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (kind == Buffer) [blit copyFromBuffer:(id<MTLBuffer>)resource sourceOffset:0 toBuffer:found destinationOffset:0 size:kBytes];
    else [blit copyFromTexture:(id<MTLTexture>)resource sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1)
                      toBuffer:found destinationOffset:0 destinationBytesPerRow:kRowLength destinationBytesPerImage:kBytes];
    [blit endEncoding];
    return cb;
}
static id<MTLCommandBuffer> commitWait(id<MTLCommandQueue> queue, id<MTLSharedEvent> event, uint64_t value) {
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    [cb encodeWaitForEvent:event value:value];
    [cb commit];
    return cb;
}
static id<MTLCommandBuffer> commitSmallWork(id<MTLCommandQueue> queue) {
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit fillBuffer:scratch range:NSMakeRange(0, scratch.length) value:0];
    [blit endEncoding];
    [cb commit];
    return cb;
}
static BOOL isCompleted(id<MTLCommandBuffer> cb) {
    [cb waitUntilCompleted];
    return cb.status == MTLCommandBufferStatusCompleted;
}
static Outcome readWhileOtherQueueWaits(Kind kind, Way way) {
    Outcome outcome = {0};
    id<MTLResource> resource = newResource(kind);
    id<MTLBuffer> found = [dev newBufferWithLength:kBytes options:MTLResourceStorageModeShared];
    writeFromCPU(kind, resource, kOld);
    if (!reproRun(newReader(kind, resource, found))) return (Outcome){.hasGPUError = YES};

    id<MTLSharedEvent> event = [dev newSharedEvent];
    id<MTLCommandBuffer> blocked = commitWait(otherQueue, event, 1);
    writeFromCPU(kind, resource, kNew);
    id<MTLCommandBuffer> carrier = way == UploadInOtherQueue ? commitSmallWork(otherQueue) : nil;

    id<MTLCommandBuffer> reader = newReader(kind, resource, found);
    dispatch_semaphore_t isRead = dispatch_semaphore_create(0);
    [reader addCompletedHandler:^(id<MTLCommandBuffer> cb) { dispatch_semaphore_signal(isRead); }];
    [reader commit];
    outcome.waitedForOtherQueue = dispatch_semaphore_wait(isRead, dispatch_time(DISPATCH_TIME_NOW, kReaderMayTake)) != 0;
    outcome.wasOtherQueueBlocked = (carrier ?: blocked).status < MTLCommandBufferStatusCompleted;
    event.signaledValue = 1;

    const BOOL areAllCompleted = isCompleted(reader) & isCompleted(blocked) & (!carrier || isCompleted(carrier));
    outcome.hasGPUError = !areAllCompleted;
    for (NSUInteger i = 0; i < kBytes; i += kBytesPerTexel) outcome.oldTexels += ((const uint8_t *)found.contents)[i] != kNew;
    return outcome;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n118-kepler-uploads-on-another-queue";
    if (!(dev = reproDevice(argc, argv, "NVIDIA"))) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    if (dev.hasUnifiedMemory) return SKIP(bug, "%s: no uploads, it shares the CPU's memory", name);
    readersQueue = [dev newCommandQueue], otherQueue = [dev newCommandQueue];
    scratch = [dev newBufferWithLength:kBytesPerTexel options:MTLResourceStorageModePrivate];
    NSMutableString *report = [NSMutableString string];
    int wrongReads = 0;
    for (Kind kind = 0; kind < kKinds; kind++) for (Way way = 0; way < kWays; way++) @autoreleasepool {
        int oldReads = 0, waits = 0;
        for (int round = 0; round < kRounds; round++) {
            const Outcome outcome = readWhileOtherQueueWaits(kind, way);
            if (outcome.hasGPUError) return FAIL(bug, "%s: GPU error with a %s, %s", name, kKindNames[kind], kWayNames[way]);
            if (!outcome.wasOtherQueueBlocked) return FAIL(bug, "%s: the other queue didn't wait for its event, so this test shows nothing", name);
            oldReads += outcome.oldTexels != 0, waits += outcome.waitedForOtherQueue;
        }
        wrongReads += oldReads;
        [report appendFormat:@"%s%s, %s: %d of %d reads old, %d waited", report.length ? "; " : "", kKindNames[kind], kWayNames[way], oldReads, kRounds, waits];
    }
    if (wrongReads) return FAIL(bug, "%s: a queue ran ahead of an upload: %s", name, report.UTF8String);
    return PASS(bug, "%s: %s", name, report.UTF8String);
}}
