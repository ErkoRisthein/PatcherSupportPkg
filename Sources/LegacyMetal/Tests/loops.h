// loops.h: compares loops with the CPU, in a kernel, a vertex and a fragment function. The same text is compiled as Metal and as C: LOOP(name, code)
// is a function of `x`, which points to an item's own values and those after it, and of the constant `rounds`.
#pragma once
#import "stages.h"

enum { kValuesAfter = 64 };
typedef struct { const char *name, *code; uint32_t (*expected)(const uint32_t *x, uint32_t rounds); } Loop;
#define LOOP(name, ...) \
    static uint32_t name(const uint32_t *x, uint32_t rounds) { __VA_ARGS__ } \
    static const Loop name##Loop = {#name, #__VA_ARGS__, name};

static id<MTLBuffer> loopValues(id<MTLDevice> dev) {
    id<MTLBuffer> values = [dev newBufferWithLength:(kItems + kValuesAfter) * 4 options:0];
    srandom(113);
    for (int i = 0; i < kItems + kValuesAfter; i++) ((uint32_t *)values.contents)[i] = (uint32_t)random() >> random() % 28;
    return values;
}

// What is wrong with a loop of that many rounds, or nil. A pipeline that takes more than `seconds` to build counts as wrong, and isn't run.
static NSString *loopFault(id<MTLCommandQueue> queue, const Loop *loop, uint32_t rounds, Stage stage, id<MTLBuffer> values, double seconds) {
    id<MTLDevice> dev = queue.device;
    NSError *error = nil;
    NSString *work = [NSString stringWithFormat:@"typedef device const uint *IN;\n#define rounds %u\nstatic uint loop(IN x) { %s }\n"
        "static void work(uint i, IN x, device ulong *out) { out[i] = loop(x + i); }\n", rounds, loop->code];
    id<MTLLibrary> library = [dev newLibraryWithSource:inEveryStage(work) options:nil error:&error];
    if (!library) return error.localizedDescription;
    NSDate *start = [NSDate date];
    id pipeline = stagePipeline(library, stage, &error);
    const double took = -start.timeIntervalSinceNow;
    if (!pipeline) return @"doesn't compile";
    if (took > seconds) return [NSString stringWithFormat:@"took %.1f s to compile", took];
    id<MTLBuffer> out = [dev newBufferWithLength:kItems * 8 options:0];
    if (!runStage(queue, pipeline, stage, values, out)) return @"the GPU failed";
    for (int i = 0; i < kItems; i++) {
        const uint64_t got = ((const uint64_t *)out.contents)[i], want = loop->expected((const uint32_t *)values.contents + i, rounds);
        if (got != want) return [NSString stringWithFormat:@"item %d gave %#llx, want %#llx", i, got, want];
    }
    return nil;
}
