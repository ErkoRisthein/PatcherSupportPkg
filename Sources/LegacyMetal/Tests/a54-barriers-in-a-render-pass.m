// a54-barriers-in-a-render-pass: after a memory barrier inside a render pass, a draw must see what an earlier draw of the pass has written into a buffer,
// whichever way it reads it: as constants, as a device buffer, as vertex attributes, as indices or as the arguments of a draw.
// On the R9 the barrier waited for the earlier draw, but left the old numbers in the caches that shaders read through, so most reads were wrong. If it
// named the vertex and the fragment stage together, it did nothing at all.
// Checks: written by a fragment and a vertex function; barriers by scope and by resource, naming the stage that writes or both; 16 rounds in each pass, in
// which a draw writes new numbers over those that the last one has read, after a barrier of its own. Arguments: GPU name, and rounds in a pass if not 16.
// Known limits, which are only reported: Haswell collects constants and Kepler reads the arguments of draws ahead of the draws, before the barrier.
#import "writtennumbers.h"

enum { kPasses = 10 };
typedef enum { ByScope, ByResource, kBarriers } Barrier;
static const char *const kBarrierNames[] = {"by scope", "by resource"};

static void encodeBarrier(id<MTLRenderCommandEncoder> encoder, Barrier barrier, id<MTLBuffer> numbers, MTLRenderStages after, MTLRenderStages before) {
    if (barrier == ByScope) [encoder memoryBarrierWithScope:MTLBarrierScopeBuffers afterStages:after beforeStages:before];
    else [encoder memoryBarrierWithResources:&numbers count:1 afterStages:after beforeStages:before];
}
static BOOL isKnownLimit(Reader reader) {
    if ([dev.name containsString:@"NVIDIA"]) return reader == DrawArguments;
    const BOOL isHaswell = [dev.name containsString:@"Intel"] && ![dev.name hasSuffix:@"4000"];
    return isHaswell && (reader == ConstantsInFragment || reader == ConstantsInVertex);
}
// How many of the rounds read something else than what the draw before had written; NSNotFound after a GPU error.
static NSUInteger wrongRounds(Writer writer, Reader reader, Barrier barrier, BOOL namesBothStages, NSUInteger rounds) {
    const MTLRenderStages both = MTLRenderStageVertex | MTLRenderStageFragment;
    const MTLRenderStages writing = namesBothStages ? both : writer == ByVertex ? MTLRenderStageVertex : MTLRenderStageFragment;
    const MTLRenderStages reading = namesBothStages ? both : readsInFragment(reader) ? MTLRenderStageFragment : MTLRenderStageVertex;
    NSUInteger wrong = 0;
    for (uint32_t k = 0; k < kPasses; k++) @autoreleasepool {
        const uint32_t firstRound = k * (uint32_t)rounds + 1;
        id<MTLBuffer> numbers = [dev newBufferWithLength:kRow options:MTLResourceStorageModePrivate];
        id<MTLTexture> rows = newRows(rounds);
        if (!startWithZeros(numbers, @[rows])) return NSNotFound;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> encoder = newPass(cb, rows, MTLLoadActionLoad);
        for (uint32_t i = 0; i < rounds; i++) {
            setRow(encoder, i);
            if (i) encodeBarrier(encoder, barrier, numbers, reading, writing);
            drawThatWrites(encoder, writer, numbers, firstRound + i);
            encodeBarrier(encoder, barrier, numbers, writing, reading);
            drawThatReads(encoder, reader, numbers);
        }
        [encoder endEncoding];
        id<MTLBuffer> found = copyRows(cb, rows);
        if (!reproRun(cb)) return NSNotFound;
        wrong += wrongRows(found, firstRound);
    }
    return wrong;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a54-barriers-in-a-render-pass";
    if (!(dev = reproDevice(argc, argv, "AMD"))) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    const NSUInteger rounds = argc > 2 ? MAX(atoi(argv[2]), 1) : 16;
    queue = [dev newCommandQueue];
    if (!makeNumbersPipelines()) return FAIL(bug, "%s: no pipeline", name);
    NSMutableString *report = [NSMutableString string];
    NSUInteger bad = 0, cases = 0, knownBad = 0;
    for (Barrier barrier = 0; barrier < kBarriers; barrier++) for (int both = 0; both < 2; both++)
        for (Writer writer = 0; writer < ByKernel; writer++) for (Reader reader = 0; reader < kReaders; reader++) {
            const NSUInteger wrong = wrongRounds(writer, reader, barrier, both, rounds);
            if (wrong == NSNotFound) return FAIL(bug, "%s: GPU error with %s written by a %s", name, kReaderNames[reader], kWriterNames[writer]);
            cases++;
            if (!wrong) continue;
            if (isKnownLimit(reader)) { knownBad++; continue; }
            bad++;
            [report appendFormat:@"%s%s, written by a %s, %s%s: %lu", report.length ? "; " : "", kReaderNames[reader], kWriterNames[writer], kBarrierNames[barrier],
                                 both ? " for both stages" : "", wrong];
        }
    if (bad) return FAIL(bug, "%s: %lu of %lu ways read other numbers than the draw before the barrier wrote (rounds of %lu): %s", name, bad, cases, rounds * kPasses, report.UTF8String);
    if (knownBad) return PASS(bug, "%s: %lu of %lu ways to write and read a buffer around a barrier are right, %lu rounds each; the others are a known limit (FIXES.md)",
                              name, cases - knownBad, cases, rounds * kPasses);
    return PASS(bug, "%s: %lu ways to write and read a buffer around a barrier, %lu rounds each, all right", name, cases, rounds * kPasses);
}}
