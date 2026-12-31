// sametext.h: small functions whose text is both C and Metal. Every one runs in a kernel, a vertex and a fragment function, against the CPU's results.
#pragma once
#import "stages.h"

typedef unsigned long ulong;
typedef unsigned char uchar;
typedef struct { const char *name, *text; ulong (^onCPU)(uint a, uint b, uint c); } SameText;
#define SAME_TEXT(name, ...) {name, #__VA_ARGS__, ^ulong(uint a, uint b, uint c) { __VA_ARGS__ }},
#define SAME_TEXT_OF(type, name, ...) {#type ": " name, "typedef " #type " E; " #__VA_ARGS__, ^ulong(uint a, uint b, uint c) { typedef type E; __VA_ARGS__ }},

static uint32_t sameTextArgument(uint32_t i) {  // small numbers, numbers around the limits of 8, 16 and 32 bits, and random ones
    static const uint32_t kEdges[] = {0, 1, 2, 3, 127, 128, 255, 256, 32767, 32768, 65535, 65536, 0x7fffffff, 0x80000000, 0xfffffffe, 0xffffffff};
    enum { kEdgeCount = sizeof kEdges / sizeof *kEdges };
    const uint32_t random = (i * 2654435761u) ^ (i * 40503u >> 7);
    return random % 4 ? random : kEdges[(random >> 8) % kEdgeCount];
}
static NSString *sameTextFault(id<MTLCommandQueue> queue, const SameText *function, Stage stage) {
    enum { kArguments = 3 };
    id<MTLDevice> dev = queue.device;
    id<MTLBuffer> in = [dev newBufferWithLength:kArguments * kItems * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLBuffer> out = [dev newBufferWithLength:kItems * sizeof(uint64_t) options:MTLResourceStorageModeShared];
    uint32_t *arguments = in.contents;
    for (uint32_t i = 0; i < kArguments * kItems; i++) arguments[i] = sameTextArgument(i);
    memset(out.contents, 0xee, out.length);
    NSString *work = [NSString stringWithFormat:@"typedef device const uint *IN;\nstatic ulong computed(uint a, uint b, uint c) { %s }\n"
        "static void work(uint i, IN in, device ulong *out) { out[i] = computed(in[i * %d], in[i * %d + 1], in[i * %d + 2]); }\n", function->text, kArguments, kArguments, kArguments];
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:inEveryStage(work) options:nil error:&error];
    if (!library || !runInStage(queue, library, stage, in, out, &error)) return error.localizedDescription ?: @"the GPU stopped";
    const uint64_t *got = out.contents;
    for (uint32_t i = 0; i < kItems; i++) {
        const uint32_t *of = arguments + i * kArguments;
        const uint64_t want = function->onCPU(of[0], of[1], of[2]);
        if (got[i] != want) return [NSString stringWithFormat:@"a %#x, b %#x, c %#x gave %#llx instead of %#llx", of[0], of[1], of[2], got[i], want];
    }
    return nil;
}
typedef struct { int shaders, wrong; NSString *first; } SameTextResult;
static void runSameTexts(id<MTLCommandQueue> queue, const SameText *functions, size_t count, SameTextResult *result) {  // SHOW=1 prints every fault
    for (size_t k = 0; k < count; k++)
        for (Stage stage = 0; stage < kStages; stage++) @autoreleasepool {
            NSString *fault = sameTextFault(queue, functions + k, stage);
            result->shaders++;
            if (!fault) continue;
            fault = [NSString stringWithFormat:@"%s in a %s: %@", functions[k].name, kStageNames[stage], fault];
            if (getenv("SHOW")) printf("%s\n", fault.UTF8String);
            if (!result->wrong++) result->first = fault;
        }
}
static int reportSameTexts(const char *bug, id<MTLDevice> dev, const SameTextResult *result, const char *what) {
    if (result->wrong) return FAIL(bug, "%s: %d of %d shaders wrong, first %s", dev.name.UTF8String, result->wrong, result->shaders, result->first.UTF8String);
    return PASS(bug, "%s: %d shaders with %s", dev.name.UTF8String, result->shaders, what);
}
