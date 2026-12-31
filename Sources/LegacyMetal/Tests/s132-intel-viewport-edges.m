// s132-intel-viewport-edges: a viewport entirely outside the target still drew into it (its last column or row, or its whole width), a viewport with a
// fractional size lost its last ones, a scissor without width at 0 left the first column, and scissors set before their viewports got lost.
// AMD's driver drew into the first pixels for viewports beyond the left or top edge, and lost the last ones of fractional sizes, too.
// Fix: LegacyMetalCompat/IntelViewports.m, AMDBronzeCompat item 19 (AMD_BRONZE_VIEWPORT_EDGES=0). Checks: a triangle much larger than the viewport may only reach the pixels whose middle is inside
// viewport and scissor; with 4 samples those entirely inside, and none entirely outside. Argument: GPU name.
#import "repro.h"

enum { kWidth = 40, kHeight = 24, kViewports = 3 };
static const double kStarts[] = {-70, -30, -12.75, -1, 0, 0.5, 6.25, 23.5, 24, 39, 40, 41.5, 70};
static const double kSizes[] = {0.25, 1, 7.5, 12.75, 30, 50, 71};
static const MTLScissorRect kScissors[] = {{0, 0, kWidth, kHeight}, {0, 0, 0, 0}, {0, 3, 0, 9}, {5, 0, 9, 0}, {0, 0, 1, 1}, {3, 5, 20, 11}, {39, 23, 1, 1}, {40, 24, 0, 0},
    {5, 22, 9, 2}, {33, 5, 7, 9}};  // the last two beside the viewport in one direction only
#define COUNT(array) (int)(sizeof array / sizeof *array)
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 position [[position]]; uint viewport [[viewport_array_index]]; };\n"
    "vertex V large(uint i [[vertex_id]], uint n [[instance_id]]) { return {float4(i == 1 ? 60 : -30, i == 2 ? 60 : -30, 0.5, 1), n}; }\n"
    "fragment float4 white() { return 1; }\n";

// Beyond or across two edges at once, reported for a FirePro D300: the first never came back from endEncoding there while its rectangle was empty at 0,0
static const MTLViewport kCorners[] = {{-8, 2, 4, 4, 0, 1}, {2, -8, 4, 4, 0, 1}, {-8, -8, 4, 4, 0, 1}, {-2, -3, 6, 5, 0, 1}, {-4, 2, 4, 4, 0, 1}, {kWidth, 2, 4, 4, 0, 1},
    {kWidth - 2, kHeight - 3, 6, 5, 0, 1}, {-8, 2, 8.25, 4, 0, 1}, {3, 3, 0, 0, 0, 1}};
static id<MTLRenderPipelineState> pipelines[2];  // 1 sample, 4 samples
static id<MTLTexture> target(id<MTLDevice> dev, NSUInteger samples) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:kWidth height:kHeight mipmapped:NO];
    d.textureType = samples > 1 ? MTLTextureType2DMultisample : MTLTextureType2D, d.sampleCount = samples;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget;
    return [dev newTextureWithDescriptor:d];
}
// The red of all pixels after a draw into each viewport; `set` gives the encoder its viewports and scissors.
static NSData *drawn(id<MTLCommandQueue> queue, NSUInteger samples, int viewports, void (^set)(id<MTLRenderCommandEncoder> encoder)) {
    id<MTLTexture> image = target(queue.device, 1);
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassColorAttachmentDescriptor *color = pass.colorAttachments[0];
    color.texture = image, color.loadAction = MTLLoadActionClear, color.storeAction = MTLStoreActionStore;
    if (samples > 1) color.texture = target(queue.device, samples), color.resolveTexture = image, color.storeAction = MTLStoreActionMultisampleResolve;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipelines[samples > 1]];
    set(encoder);
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:(NSUInteger)viewports];
    [encoder endEncoding];
    id<MTLBuffer> pixels = [queue.device newBufferWithLength:kWidth * kHeight options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:image sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kWidth, kHeight, 1) toBuffer:pixels
        destinationOffset:0 destinationBytesPerRow:kWidth destinationBytesPerImage:kWidth * kHeight];
    [blit endEncoding];
    return reproRun(commands) ? [NSData dataWithBytes:pixels.contents length:pixels.length] : nil;
}

static BOOL covers(double start, double size, double from, double to) { return start <= from && to <= start + size; }
static BOOL touches(double start, double size, double from, double to) { return start < to && from < start + size; }
typedef struct { BOOL may, must; } Reach;
static Reach reach(const MTLViewport *v, const MTLScissorRect *s, int x, int y, NSUInteger samples) {
    if (x < (int)s->x || x >= (int)(s->x + s->width) || y < (int)s->y || y >= (int)(s->y + s->height)) return (Reach){NO, NO};
    if (samples > 1) return (Reach){touches(v->originX, v->width, x, x + 1) && touches(v->originY, v->height, y, y + 1), covers(v->originX, v->width, x, x + 1) && covers(v->originY, v->height, y, y + 1)};
    const BOOL isMiddleInside = x + 0.5 >= v->originX && x + 0.5 < v->originX + v->width && y + 0.5 >= v->originY && y + 0.5 < v->originY + v->height;
    return (Reach){isMiddleInside, isMiddleInside};
}
static NSString *whatIsWrong(NSData *pixels, const MTLViewport *viewports, const MTLScissorRect *scissors, int count, NSUInteger samples) {
    if (!pixels) return @"the commands failed";
    int wrong = 0;
    NSString *first = nil;
    for (int i = 0; i < kWidth * kHeight; i++) {
        BOOL may = NO, must = NO;
        for (int v = 0; v < count; v++) {
            const Reach r = reach(&viewports[v], &scissors[v], i % kWidth, i / kWidth, samples);
            may |= r.may, must |= r.must;
        }
        const uint8_t got = ((const uint8_t *)pixels.bytes)[i];
        if ((got == 0 || may) && (got == 255 || !must)) continue;
        if (!wrong++) first = [NSString stringWithFormat:@"the first at (%d,%d) %s", i % kWidth, i / kWidth, got ? "drawn" : "not drawn"];
    }
    return wrong ? [NSString stringWithFormat:@"%d pixels wrong, %@", wrong, first] : nil;
}

static int checks, failures;
static NSString *firstFailure;
static void check(NSString *what, NSString *wrong) {
    checks++;
    if (!wrong) return;
    wrong = [NSString stringWithFormat:@"%@: %@", what, wrong];
    if (getenv("SHOW")) printf("%s\n", wrong.UTF8String);
    if (!failures++) firstFailure = wrong;
}
static void checkOneViewport(id<MTLCommandQueue> queue, NSUInteger samples) {
    for (int i = 0; i < COUNT(kStarts) * COUNT(kSizes); i++) for (int vertical = 0; vertical < 2; vertical++) @autoreleasepool {
        const double start = kStarts[i / COUNT(kSizes)], size = kSizes[i % COUNT(kSizes)];
        const MTLViewport viewport = vertical ? (MTLViewport){0, start, kWidth, size, 0, 1} : (MTLViewport){start, 0, size, kHeight, 0, 1};
        NSData *pixels = drawn(queue, samples, 1, ^(id<MTLRenderCommandEncoder> encoder) { [encoder setViewport:viewport]; });
        check([NSString stringWithFormat:@"viewport from %s %g with %g pixels, %lu sample(s)", vertical ? "y" : "x", start, size, samples], whatIsWrong(pixels, &viewport, &kScissors[0], 1, samples));
    }
}
static void checkCorners(id<MTLCommandQueue> queue, NSUInteger samples) {
    for (int i = 0; i < COUNT(kCorners); i++) @autoreleasepool {
        const MTLViewport viewport = kCorners[i];
        NSData *pixels = drawn(queue, samples, 1, ^(id<MTLRenderCommandEncoder> encoder) { [encoder setViewport:viewport]; });
        check([NSString stringWithFormat:@"viewport from %g,%g with %gx%g pixels, %lu sample(s)", viewport.originX, viewport.originY, viewport.width, viewport.height, samples],
              whatIsWrong(pixels, &viewport, &kScissors[0], 1, samples));
    }
}
static void checkScissors(id<MTLCommandQueue> queue) {
    static const MTLViewport kInside = {2, 1, 30.5, 20.5, 0, 1};
    for (int i = 0; i < COUNT(kScissors); i++) for (int scissorFirst = 0; scissorFirst < 2; scissorFirst++) @autoreleasepool {
        const MTLScissorRect scissor = kScissors[i];
        NSData *pixels = drawn(queue, 1, 1, ^(id<MTLRenderCommandEncoder> encoder) {
            if (scissorFirst) [encoder setScissorRect:scissor];
            [encoder setViewport:kInside];
            if (!scissorFirst) [encoder setScissorRect:scissor];
        });
        check([NSString stringWithFormat:@"scissor %lu,%lu %lux%lu set %s the viewport", scissor.x, scissor.y, scissor.width, scissor.height, scissorFirst ? "before" : "after"],
              whatIsWrong(pixels, &kInside, &scissor, 1, 1));
    }
}
static void checkSeveralViewports(id<MTLCommandQueue> queue) {
    static const MTLViewport kThree[kViewports] = {{-20, 0, 12, kHeight, 0, 1}, {3, 2, 10.75, 9.5, 0, 1}, {18, 10, 60, 60, 0, 1}};
    static const MTLScissorRect kTheirs[kViewports] = {{0, 0, kWidth, kHeight}, {5, 0, 30, 8}, {0, 12, 31, 7}};
    for (int scissorsFirst = 0; scissorsFirst < 2; scissorsFirst++) {
        NSData *pixels = drawn(queue, 1, kViewports, ^(id<MTLRenderCommandEncoder> encoder) {
            if (scissorsFirst) [encoder setScissorRects:kTheirs count:kViewports];
            [encoder setViewports:kThree count:kViewports];
            if (!scissorsFirst) [encoder setScissorRects:kTheirs count:kViewports];
        });
        check([NSString stringWithFormat:@"three viewports, their scissors set %s them", scissorsFirst ? "before" : "after"], whatIsWrong(pixels, kThree, kTheirs, kViewports, 1));
    }
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s132-intel-viewport-edges";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    for (int i = 0; library && i < 2; i++) {
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"large"], p.fragmentFunction = [library newFunctionWithName:@"white"];
        p.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm, p.rasterSampleCount = i ? 4 : 1, p.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
        pipelines[i] = [dev newRenderPipelineStateWithDescriptor:p error:&error];
    }
    if (!pipelines[0] || !pipelines[1]) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    checkOneViewport(queue, 1);
    checkOneViewport(queue, 4);
    checkCorners(queue, 1);
    checkCorners(queue, 4);
    checkScissors(queue);
    checkSeveralViewports(queue);
    if (failures) return FAIL(bug, "%s: %d of %d viewports and scissors wrong, first %s", name, failures, checks, firstFailure.UTF8String);
    return PASS(bug, "%s: %d viewports and scissors kept their draws inside", name, checks);
}}
