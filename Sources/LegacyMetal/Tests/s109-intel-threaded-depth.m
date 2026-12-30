// s109-intel-threaded-depth: on Ivy Bridge a new depth texture could lose its first drawing when several threads draw at once:
// LegacyMetalCompat prepares its HiZ (or writes it out, s105, s107) on a queue of its own, and the app's next command buffer could reach the
// GPU first. Fix: LegacyMetalCompat/IntelTextures.m lets a commit wait for that. Checks: four threads, each with its own queue, that clear
// new and used depth textures with one and three levels and read them back; and that no commit takes long: from inside a completion or
// scheduled handler, beside an enqueued buffer that isn't committed yet, or after a drawing that waits for an event. Argument: GPU name.
#import "repro.h"
#include <pthread.h>

enum { kThreads = 4, kKinds = 3, kPerKind = 1000, kSize = 64, kLimit = 500 /* ms */ };
typedef struct { const char *name; int levels; BOOL used; } Kind;
static const Kind kKindsOf[kKinds] = {{"new", 1, NO}, {"new", 3, NO}, {"used", 3, YES}};
static id<MTLDevice> dev;
static id<MTLRenderPipelineState> show;

static double milliseconds(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }
static id<MTLTexture> newTexture(MTLPixelFormat format, int levels) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kSize height:kSize mipmapped:NO];
    d.mipmapLevelCount = levels, d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:d];
}
static void clear(id<MTLCommandBuffer> cb, id<MTLTexture> texture, NSUInteger level, double depth) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = texture, pass.depthAttachment.level = level;
    pass.depthAttachment.loadAction = MTLLoadActionClear, pass.depthAttachment.clearDepth = depth, pass.depthAttachment.storeAction = MTLStoreActionStore;
    [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
}
static void copyDepth(id<MTLCommandBuffer> cb, id<MTLTexture> depth, id<MTLTexture> color, id<MTLBuffer> out) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = color, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:show];
    [encoder setFragmentTexture:depth atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1)
                 toBuffer:out destinationOffset:0 destinationBytesPerRow:kSize * 4 destinationBytesPerImage:kSize * kSize * 4];
    [blit endEncoding];
}

static void *drawAndRead(void *wrongPerKind) { @autoreleasepool {
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLTexture> color = newTexture(MTLPixelFormatR32Float, 1);
    id<MTLBuffer> out = [dev newBufferWithLength:kSize * kSize * 4 options:MTLResourceStorageModeShared];
    for (int kind = 0; kind < kKinds; kind++) for (int i = 0; i < kPerKind; i++) @autoreleasepool {
        const double old = (50 + i % 13) / 64.0, drawn = (4 + i % 23) / 64.0;
        id<MTLTexture> depth = newTexture(MTLPixelFormatDepth32Float, kKindsOf[kind].levels);
        if (kKindsOf[kind].used) {
            id<MTLCommandBuffer> before = [queue commandBuffer];
            clear(before, depth, 0, old);
            [before commit];
        }
        id<MTLCommandBuffer> first = [queue commandBuffer], second = [queue commandBuffer];
        clear(first, depth, 0, drawn);
        if (depth.mipmapLevelCount > 1) clear(second, depth, 1, 0.5);
        copyDepth(second, depth, color, out);
        [first commit];
        [second commit];
        [second waitUntilCompleted];
        BOOL wrong = second.error != nil;
        for (int p = 0; p < kSize * kSize; p++) wrong |= fabs(((float *)out.contents)[p] - drawn) > 1e-4;
        ((int *)wrongPerKind)[kind] += wrong;
    }
    return NULL;
}}
// Draws into a new depth texture; how long that took
static double drawing(id<MTLCommandQueue> queue, int levels) {
    const double start = milliseconds();
    id<MTLTexture> depth = newTexture(MTLPixelFormatDepth32Float, levels);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    clear(cb, depth, levels - 1, 0.5);
    [cb commit];
    return milliseconds() - start;
}
// The handlers draw on a queue of their own: they run on the thread that gives a queue its used command buffers back, so they'd wait forever for one
// once the loop has taken all 64.
static double slowestInHandlers(id<MTLCommandQueue> queue, BOOL scheduled) {
    id<MTLCommandQueue> handlersQueue = [queue.device newCommandQueue];
    __block double slowest = 0;
    dispatch_group_t group = dispatch_group_create();
    for (int i = 0; i < 50; i++) {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        dispatch_group_enter(group);
        MTLCommandBufferHandler handler = ^(id<MTLCommandBuffer> done) {
            const double took = drawing(handlersQueue, 1 + i % 2 * 2);
            @synchronized(queue) { slowest = MAX(slowest, took); }
            dispatch_group_leave(group);
        };
        if (scheduled) [cb addScheduledHandler:handler]; else [cb addCompletedHandler:handler];
        clear(cb, newTexture(MTLPixelFormatDepth32Float, 1), 0, 0.5);
        [cb commit];
    }
    return dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) ? INFINITY : slowest;
}
static double besideEnqueued(id<MTLCommandQueue> queue) {
    id<MTLCommandBuffer> enqueued = [queue commandBuffer];
    [enqueued enqueue];
    clear(enqueued, newTexture(MTLPixelFormatDepth32Float, 3), 1, 0.5);
    const double took = drawing(queue, 3);
    [enqueued commit];
    return took;
}
static double afterWaitingDrawing(id<MTLCommandQueue> queue) {
    id<MTLSharedEvent> event = [dev newSharedEvent];
    if (!event) return 0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!event.signaledValue) event.signaledValue = 1;  // so that a hang ends
    });
    id<MTLTexture> depth = newTexture(MTLPixelFormatDepth32Float, 3);
    id<MTLCommandBuffer> waiting = [queue commandBuffer], next = [queue commandBuffer];
    [waiting encodeWaitForEvent:event value:1];
    clear(waiting, depth, 0, 0.25);
    [waiting commit];
    const double start = milliseconds();
    clear(next, depth, 1, 0.5);
    [next commit];
    const double took = milliseconds() - start;
    event.signaledValue = 1;
    [next waitUntilCompleted];
    return took;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s109-intel-threaded-depth";
    dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
                        "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.5, 1); }\n"
                        "fragment float depthOf(float4 p [[position]], depth2d<float> t [[texture(0)]]) { return t.read(uint2(p.xy)); }\n";
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:nil];
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [library newFunctionWithName:@"full"], p.fragmentFunction = [library newFunctionWithName:@"depthOf"];
    p.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
    show = [dev newRenderPipelineStateWithDescriptor:p error:nil];
    if (!show) return FAIL(bug, "%s: the pipeline doesn't build", name);

    pthread_t threads[kThreads];
    int wrong[kThreads][kKinds] = {0};
    for (int t = 0; t < kThreads; t++) pthread_create(&threads[t], NULL, drawAndRead, wrong[t]);
    for (int t = 0; t < kThreads; t++) pthread_join(threads[t], NULL);
    for (int kind = 0; kind < kKinds; kind++) {
        int sum = 0;
        for (int t = 0; t < kThreads; t++) sum += wrong[t][kind];
        if (sum) return FAIL(bug, "%s: %d of %d %s depth textures with %d level(s) lost what one of %d threads drew", name, sum, kThreads * kPerKind,
                             kKindsOf[kind].name, kKindsOf[kind].levels, kThreads);
    }
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    drawing(queue, 1), drawing(queue, 3);  // the first ones make pipelines
    const double took[] = {slowestInHandlers(queue, NO), slowestInHandlers(queue, YES), besideEnqueued(queue), afterWaitingDrawing(queue)};
    const char *const cases[] = {"inside a completion handler", "inside a scheduled handler", "beside an enqueued buffer", "after a drawing that waits for an event"};
    if (getenv("VERBOSE")) for (int i = 0; i < 4; i++) printf("%s: %.2f ms\n", cases[i], took[i]);
    for (int i = 0; i < 4; i++)
        if (took[i] > kLimit) return FAIL(bug, "%s: drawing into a new depth texture %s took %.0f ms", name, cases[i], took[i]);
    return PASS(bug, "%s: %d depth textures hold what %d threads drew, and no commit had to wait long", name, kThreads * kKinds * kPerKind, kThreads);
}}
