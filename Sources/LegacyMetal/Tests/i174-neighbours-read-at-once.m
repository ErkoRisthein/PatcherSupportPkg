// i174-neighbours-read-at-once: `s += k[2] + k[3] + k[4] + k[5]`. Apple's compiler for Haswell joins such reads into one of four words, and its back end then reads the
// words one by one after all and copies them through scratch memory. A kernel that reads its uniforms or a blur's neighbours took up to three times as long
// as it needs to. Not a wrong number, but the cure could give some: it reads four words at once from any word's address, which vertex and fragment
// functions can't do with constants (n80 and n119 caught that). Fix: IntelTextureAtomics (readWordsAtOnce).
// Checks: 2 to 7 neighbours from every place in a block of 16 bytes, written in the shader or computed, in four kinds of memory, in kernels, vertex and
// fragment functions, against the numbers computed here. Arguments: GPU name; BUILD=1 only builds them; VERBOSE=1 names every wrong one.
#import "repro.h"

typedef uint32_t uint;
enum { kSide = 16, kRows = kSide * kSide, kNumbers = 16, kComputed = 4, kPlaces = kComputed + 2 };
typedef enum { kConstant, kDevice, kOwn, kThreadgroup, kMemories } Memory;
typedef enum { kKernel, kVertex, kFragment, kStages } Stage;
static const char *const kMemoryNames[kMemories] = {"constants", "a buffer", "an array of its own", "threadgroup memory"};
static const char *const kStageNames[kStages] = {"kernel", "vertex function", "fragment function"};
static const unsigned kWidths[] = {2, 3, 4, 7};
#define COUNT(list) (sizeof list / sizeof *list)

static id<MTLDevice> device;

// The first of the neighbours: written in the shader, any computed place, or a computed row of four
static uint firstPlace(unsigned place, uint choice) { return place < kComputed ? place : place == kComputed ? choice % 8 : choice % 2 * 4 + 1; }
static NSString *placeText(unsigned place) { return place < kComputed ? [NSString stringWithFormat:@"%u", place] : place == kComputed ? @"choice % 8" : @"choice % 2 * 4 + 1"; }
static uint mixed(uint s, uint number) { return (s << 5 | s >> 27) ^ number; }

static NSString *source(Memory memory, Stage stage, unsigned width, unsigned place) {
    NSMutableString *reads = [NSMutableString string];
    for (unsigned k = 0; k < width; k++) [reads appendFormat:@"s = (s << 5 | s >> 27) ^ n[at + %u]; ", k];
    NSString *buffers = [NSString stringWithFormat:@"%s uint *in [[buffer(0)]], const device uint *choices [[buffer(1)]], device uint *out [[buffer(2)]]", memory == kConstant ? "constant" : "const device"];
    NSString *const numbers[kMemories] = {@"constant uint *n = in;", @"const device uint *n = in;", @"uint n[16]; for (uint k = 0; k < 16; k++) n[k] = in[k] ^ (choice >> 8);",
        @"threadgroup uint *n = shared + lane * 16; for (uint k = 0; k < 16; k++) n[k] = in[k] ^ (choice >> 8);"};
    NSString *const signatures[kStages] = {
        [NSString stringWithFormat:@"kernel void f(%@, %@uint i [[thread_position_in_grid]], uint lane [[thread_index_in_threadgroup]]) {", buffers,
            memory == kThreadgroup ? @"threadgroup uint *shared [[threadgroup(0)]], " : @""],
        [NSString stringWithFormat:@"vertex void f(%@, uint i [[vertex_id]]) {", buffers],
        [NSString stringWithFormat:@"vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
            "fragment float4 f(%@, float4 p [[position]]) { uint i = uint(p.y) * %u + uint(p.x);", buffers, kSide]};
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n%@ const uint choice = choices[i]; %@ const uint at = %@; uint s = 0; %@out[i] = s; %@ }\n",
        reproUniqueComment(), signatures[stage], numbers[memory], placeText(place), reads, stage == kFragment ? @"return 0;" : @""];
}
typedef struct { id<MTLComputePipelineState> kernel; id<MTLRenderPipelineState> draw; } Pipeline;
static Pipeline pipelineFor(id<MTLLibrary> library, Stage stage, NSError **error) {
    id<MTLFunction> function = [library newFunctionWithName:@"f"];
    if (stage == kKernel) return (Pipeline){[device newComputePipelineStateWithFunction:function error:error], nil};
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if (stage == kVertex) d.vertexFunction = function, d.rasterizationEnabled = NO;
    else d.vertexFunction = [library newFunctionWithName:@"v"], d.fragmentFunction = function;
    return (Pipeline){nil, [device newRenderPipelineStateWithDescriptor:d error:error]};
}
static void run(Pipeline pipeline, Stage stage, NSArray<id<MTLBuffer>> *buffers) {
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    if (stage == kKernel) {
        enum { kGroup = 32 };
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline.kernel];
        for (NSUInteger b = 0; b < buffers.count; b++) [e setBuffer:buffers[b] offset:0 atIndex:b];
        [e setThreadgroupMemoryLength:kGroup * kNumbers * sizeof(uint) atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake(kRows / kGroup, 1, 1) threadsPerThreadgroup:MTLSizeMake(kGroup, 1, 1)];
        [e endEncoding];
    } else {
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:pipeline.draw];
        for (NSUInteger b = 0; b < buffers.count; b++) [e setVertexBuffer:buffers[b] offset:0 atIndex:b], [e setFragmentBuffer:buffers[b] offset:0 atIndex:b];
        [e drawPrimitives:stage == kVertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:stage == kVertex ? kRows : 3];
        [e endEncoding];
    }
    reproRun(commands);
}
static id<MTLBuffer> randomNumbers(unsigned count, uint seed) {
    id<MTLBuffer> buffer = [device newBufferWithLength:count * sizeof(uint) options:MTLResourceStorageModeShared];
    for (unsigned n = 0; n < count; n++) seed ^= seed << 13, seed ^= seed >> 17, seed ^= seed << 5, ((uint *)buffer.contents)[n] = seed;
    return buffer;
}
static NSString *firstWrong(Pipeline pipeline, Memory memory, Stage stage, unsigned width, unsigned place) {
    id<MTLBuffer> in = randomNumbers(kNumbers, 2463534242u), choices = randomNumbers(kRows, 88172645u), out = [device newBufferWithLength:kRows * sizeof(uint) options:MTLResourceStorageModeShared];
    run(pipeline, stage, @[in, choices, out]);
    const uint *n = in.contents, *choice = choices.contents, *got = out.contents;
    for (unsigned row = 0; row < kRows; row++) {
        const uint at = firstPlace(place, choice[row]), change = memory >= kOwn ? choice[row] >> 8 : 0;
        uint s = 0;
        for (unsigned k = 0; k < width; k++) s = mixed(s, n[at + k] ^ change);
        if (got[row] != s) return [NSString stringWithFormat:@"row %u, which starts at number %u, gives %08x and not %08x", row, at, got[row], s];
    }
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i174-neighbours-read-at-once";
        device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        const BOOL onlyBuilds = getenv("BUILD") != NULL;
        unsigned functions = 0, faults = 0;
        NSString *first = nil;
        for (unsigned memory = 0; memory < kMemories; memory++) for (unsigned stage = 0; stage < kStages; stage++) for (size_t w = 0; w < COUNT(kWidths); w++) for (unsigned place = 0; place < kPlaces; place++) @autoreleasepool {
            if (memory == kThreadgroup && stage != kKernel) continue;
            NSError *error = nil;
            id<MTLLibrary> library = [device newLibraryWithSource:source(memory, stage, kWidths[w], place) options:nil error:&error];
            if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
            Pipeline pipeline = pipelineFor(library, stage, &error);
            NSString *wrong = !pipeline.kernel && !pipeline.draw ? error.localizedDescription : onlyBuilds ? nil : firstWrong(pipeline, memory, stage, kWidths[w], place);
            functions++;
            if (!wrong) continue;
            faults++;
            NSString *what = [NSString stringWithFormat:@"%u neighbours from %@ of %s, %s: %@", kWidths[w], placeText(place), kMemoryNames[memory], kStageNames[stage], wrong];
            if (getenv("VERBOSE")) printf("  %s\n", what.UTF8String);
            if (!first) first = what;
        }
        if (faults) return FAIL(bug, "%s: %u of %u functions read other numbers: %s", device.name.UTF8String, faults, functions, first.UTF8String);
        return PASS(bug, "%s: %u functions that read neighbours %s", device.name.UTF8String, functions, onlyBuilds ? "build" : "get the right ones");
    }
}
