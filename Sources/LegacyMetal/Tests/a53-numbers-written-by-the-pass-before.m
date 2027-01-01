// a53-numbers-written-by-the-pass-before: what a shader has written into a buffer must be there for the next pass of the same command buffer, whichever way
// that reads it: as constants, as a device buffer, as vertex attributes, as indices or as the arguments of a draw. Each way goes through another cache.
// On the R9 functions got two of three constants wrong that the render pass before had written: no render pass cleared the cache for constants.
// On the GTX 770 some fragment functions got the numbers of the round after: the next pass's functions wrote before these had read (n120 is about that).
// Checks: written by a fragment function, a vertex function and a kernel, in shared and private memory; 16 rounds in each command buffer, in which every
// pass writes new numbers over those that the last one has read. The passes load their targets, since one that clears flushes caches anyway.
// Argument: GPU name.
#import "writtennumbers.h"

enum { kRounds = 16, kCommandBuffers = 10 };

static void encodeWrite(id<MTLCommandBuffer> cb, Writer writer, id<MTLBuffer> numbers, uint32_t round, id<MTLTexture> aside) {
    if (writer != ByKernel) {
        id<MTLRenderCommandEncoder> encoder = newPass(cb, aside, MTLLoadActionLoad);
        drawThatWrites(encoder, writer, numbers, round);
        [encoder endEncoding];
        return;
    }
    id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
    [encoder setComputePipelineState:kernel];
    [encoder setBuffer:numbers offset:0 atIndex:0];
    [encoder setBytes:&round length:sizeof round atIndex:1];
    [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(kWidth, 1, 1)];
    [encoder endEncoding];
}
// How many of the rounds read something else than what the pass before had written; NSNotFound after a GPU error.
static NSUInteger wrongRounds(Writer writer, Reader reader, MTLResourceOptions storage) {
    NSUInteger wrong = 0;
    for (uint32_t k = 0; k < kCommandBuffers; k++) @autoreleasepool {
        const uint32_t firstRound = k * kRounds + 1;
        id<MTLBuffer> numbers = [dev newBufferWithLength:kRow options:storage];
        id<MTLTexture> rows = newRows(kRounds), aside = newRows(1);
        if (!startWithZeros(numbers, @[rows, aside])) return NSNotFound;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        for (uint32_t i = 0; i < kRounds; i++) {
            encodeWrite(cb, writer, numbers, firstRound + i, aside);
            id<MTLRenderCommandEncoder> encoder = newPass(cb, rows, MTLLoadActionLoad);
            setRow(encoder, i);
            drawThatReads(encoder, reader, numbers);
            [encoder endEncoding];
        }
        id<MTLBuffer> found = copyRows(cb, rows);
        if (!reproRun(cb)) return NSNotFound;
        wrong += wrongRows(found, firstRound);
    }
    return wrong;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a53-numbers-written-by-the-pass-before";
    if (!(dev = reproDevice(argc, argv, "AMD"))) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    queue = [dev newCommandQueue];
    if (!makeNumbersPipelines()) return FAIL(bug, "%s: no pipeline", name);
    NSMutableString *report = [NSMutableString string];
    NSUInteger bad = 0, cases = 0;
    for (int isPrivate = 0; isPrivate < 2; isPrivate++) for (Writer writer = 0; writer < kWriters; writer++) for (Reader reader = 0; reader < kReaders; reader++) {
        const NSUInteger wrong = wrongRounds(writer, reader, isPrivate ? MTLResourceStorageModePrivate : MTLResourceStorageModeShared);
        if (wrong == NSNotFound) return FAIL(bug, "%s: GPU error with %s written by a %s", name, kReaderNames[reader], kWriterNames[writer]);
        cases++;
        if (!wrong) continue;
        bad++;
        [report appendFormat:@"%s%s, written by a %s, %s: %lu", report.length ? "; " : "", kReaderNames[reader], kWriterNames[writer], isPrivate ? "private" : "shared", wrong];
    }
    if (bad) return FAIL(bug, "%s: %lu of %lu ways read other numbers than the pass before wrote (rounds of %d): %s", name, bad, cases, kRounds * kCommandBuffers, report.UTF8String);
    return PASS(bug, "%s: %lu ways to write and read a buffer in neighboring passes, %d rounds each, all right", name, cases, kRounds * kCommandBuffers);
}}
