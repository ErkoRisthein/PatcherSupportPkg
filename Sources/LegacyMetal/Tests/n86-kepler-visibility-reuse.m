// n86-kepler-visibility-reuse: the library's buffers behind visibility results (items 59 and 99) are used again by later
// passes, so passes that wait for the GPU together must not share them. Checks: 100 command buffers encoded before the
// first is committed, with and without retained references; ordinary and parallel passes, ones that never count, more
// draws than a kept buffer has records for, result buffers of 512 bytes to 256 KB, command buffers thrown away, and four
// threads. Every slot must be the sum of its draws. Argument: GPU name (default: NVIDIA).
#import "repro.h"
#import <objc/runtime.h>
#import <pthread.h>

static NSString *const src = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "vertex float4 vs(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
    "fragment float4 fs() { return 1; }\n";
enum { kSize = 64, kMostDraws = 700 };
static id<MTLDevice> dev;
static id<MTLRenderPipelineState> pipeline;

typedef struct { uint32_t seed; int wrong, slots; char first[200]; } Tally;
static uint32_t rnd(Tally *t, uint32_t n) { t->seed = t->seed * 1664525u + 1013904223u; return (t->seed >> 8) % n; }

// One pass into its own result buffer; want: what its slots must hold (~0: never set, so the app's own value stays).
static void encodePass(Tally *t, id<MTLCommandBuffer> cb, id<MTLTexture> target, id<MTLBuffer> vis, uint64_t *want, int kind) {
    const uint32_t slots = (uint32_t)MIN(vis.length / 8, 32768);
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.visibilityResultBuffer = vis;
    id<MTLParallelRenderCommandEncoder> parallel = kind == 1 ? [cb parallelRenderCommandEncoderWithDescriptor:rp] : nil;
    for (int part = 0; part < (parallel ? 2 : 1); part++) {
        id<MTLRenderCommandEncoder> re = parallel ? [parallel renderCommandEncoder] : [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:pipeline];
        const int draws = kind == 3 ? kMostDraws : 1 + (int)rnd(t, 12);
        for (int d = 0; d < draws; d++) {
            const uint32_t slot = rnd(t, 4) ? rnd(t, 8) : slots - 1 - rnd(t, 8), width = 1 + rnd(t, kSize);
            if (kind != 2) {  // 2: the buffer is set and nothing counts
                [re setVisibilityResultMode:MTLVisibilityResultModeCounting offset:slot * 8];
                want[slot] = (want[slot] == ~0ull ? 0 : want[slot]) + width;
            }
            [re setScissorRect:(MTLScissorRect){0, 0, width, 1}];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        [re endEncoding];
    }
    [parallel endEncoding];
}

// Command buffers that are all encoded before the first is committed.
static void together(Tally *t, id<MTLCommandQueue> queue, id<MTLTexture> target, int count, const char *what) {
    static const NSUInteger lengths[] = {512, 8192, 262144};
    NSMutableArray<id<MTLCommandBuffer>> *buffers = [NSMutableArray array];
    NSMutableArray<id<MTLBuffer>> *results = [NSMutableArray array];
    NSMutableArray<NSMutableData *> *wants = [NSMutableArray array];
    for (int i = 0; i < count; i++) @autoreleasepool {
        id<MTLBuffer> vis = [dev newBufferWithLength:lengths[rnd(t, 3)] options:MTLResourceStorageModeShared];
        NSMutableData *want = [NSMutableData dataWithLength:vis.length];
        memset(want.mutableBytes, 0xff, want.length);
        memset(vis.contents, 0xff, vis.length);
        id<MTLCommandBuffer> cb = i % 3 ? [queue commandBuffer] : [queue commandBufferWithUnretainedReferences];
        encodePass(t, cb, target, vis, want.mutableBytes, i % 5 == 4 ? 3 : (int)rnd(t, 3));
        if (i % 11 == 10) continue;  // thrown away
        [buffers addObject:cb];
        [results addObject:vis];
        [wants addObject:want];
    }
    for (id<MTLCommandBuffer> cb in buffers) [cb commit];
    for (NSUInteger i = 0; i < buffers.count; i++) {
        [buffers[i] waitUntilCompleted];
        const uint64_t *got = results[i].contents, *want = wants[i].bytes;
        for (NSUInteger s = 0; s < results[i].length / 8; s++) {
            t->slots += want[s] != ~0ull;
            if (got[s] != want[s] && !t->wrong++)
                snprintf(t->first, sizeof t->first, "%s: command buffer %lu, slot %lu: %llu, want %llu%s", what, (unsigned long)i,
                         (unsigned long)s, got[s], want[s], buffers[i].error ? " (the command buffer failed)" : "");
        }
    }
}
static id<MTLTexture> newTarget(void) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSize height:kSize mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget;
    return [dev newTextureWithDescriptor:td];
}
static void *thread(void *tally) {
    @autoreleasepool {
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLTexture> target = newTarget();
        for (int round = 0; round < 6; round++) @autoreleasepool { together(tally, queue, target, 20, "four threads"); }
    }
    return NULL;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n86-kepler-visibility-reuse";
    dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    if (strncmp(object_getClassName(dev), "NVMTL", 5)) return SKIP(bug, "Kepler only: a pass comes back to a slot here, which Metal's validation forbids; the Kepler fix sums those draws too");
    const char *name = dev.name.UTF8String;
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
    if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    pipeline = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pipeline) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
    Tally all = {.seed = 86};
    id<MTLCommandQueue> queue = [dev newCommandQueueWithMaxCommandBufferCount:256];
    id<MTLTexture> target = newTarget();
    for (int round = 0; round < 6; round++) @autoreleasepool { together(&all, queue, target, 100, "100 command buffers together"); }
    Tally each[4];
    pthread_t threads[4];
    for (int i = 0; i < 4; i++) {
        each[i] = (Tally){.seed = 1000u + (uint32_t)i};
        pthread_create(&threads[i], NULL, thread, &each[i]);
    }
    for (int i = 0; i < 4; i++) {
        pthread_join(threads[i], NULL);
        if (!all.wrong) memcpy(all.first, each[i].first, sizeof all.first);
        all.wrong += each[i].wrong;
        all.slots += each[i].slots;
    }
    if (all.wrong) return FAIL(bug, "%s: %d slots wrong (%d were set), first %s", name, all.wrong, all.slots, all.first);
    return PASS(bug, "%s: %d slots of passes that were waiting together hold the sums of their draws", name, all.slots);
} }
