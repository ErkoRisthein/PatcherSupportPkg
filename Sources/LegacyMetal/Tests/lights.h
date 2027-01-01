// lights.h: shaders that take four buffers of lights, a to d, and two picks for each item, n.p and n.q (0 to 3). Each piece of code is the body of
// `uint4 work(uint i, Picks n, SPACE Light *a, SPACE Light *b, SPACE Light *c, SPACE Light *d)`; it is built for constant and device buffers (SPACE), as a kernel, a
// vertex and a fragment function, and runs for 256 items. SHOW=1 prints all that is wrong; BUILD=1 only builds. RENDER=1 leaves the kernels out: a kernel that
// chooses between buffers may never end on Haswell without i101's fix, so for a look at an unfixed build there only the other two are safe.
#pragma once
#import "repro.h"

enum { kItems = 256, kSide = 16, kBuffers = 4, kPerItem = 4 };
typedef struct { uint32_t color[kPerItem], place[kPerItem]; } Light;
typedef struct { uint32_t p, q; } Picks;
typedef enum { kKernel, kVertex, kFragment, kStages } Stage;
static const char *const kStageNames[] = {"kernel", "vertex function", "fragment function"};
typedef struct { const char *code; uint32_t (*expected)(Picks n, int item, int k); } Way;

static uint32_t color(int buffer, int light, int k) { return (uint32_t)(buffer + 1) * 1000003u ^ (uint32_t)light * 7919u ^ (uint32_t)k * 104729u; }
__attribute__((unused)) static uint32_t place(int buffer, int light, int k) { return ~color(buffer, light, k); }

#define BUFFERS "constant Picks *picks [[buffer(0)]], device uint4 *out [[buffer(1)]], SPACE Light *a [[buffer(2)]], SPACE Light *b [[buffer(3)]], SPACE Light *c [[buffer(4)]], SPACE Light *d [[buffer(5)]]"
static NSString *source(const Way *way, const char *space, const char *helpers) {
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n#define SPACE %s\nstruct Light { uint4 color, place; };\nstruct Picks { uint p, q; };\n"
        "%s"
        "static uint4 work(uint i, Picks n, SPACE Light *a, SPACE Light *b, SPACE Light *c, SPACE Light *d) { %s }\n"
        "kernel void inKernel(uint i [[thread_position_in_grid]], " BUFFERS ") { out[i] = work(i, picks[i], a, b, c, d); }\n"
        "vertex void inVertex(uint i [[vertex_id]], " BUFFERS ") { out[i] = work(i, picks[i], a, b, c, d); }\n"
        "vertex float4 corner(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment void inFragment(float4 at [[position]], " BUFFERS ") { uint i = uint(at.y) * %d + uint(at.x); out[i] = work(i, picks[i], a, b, c, d); }\n",
        reproUniqueComment(), space, helpers, way->code, kSide];
}
static id pipelineFor(id<MTLLibrary> library, Stage stage, NSError **error) {
    if (stage == kKernel) return [library.device newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:stage == kVertex ? @"inVertex" : @"corner"];
    if (stage == kFragment) d.fragmentFunction = [library newFunctionWithName:@"inFragment"];
    d.rasterizationEnabled = stage == kFragment;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    return [library.device newRenderPipelineStateWithDescriptor:d error:error];
}
static BOOL run(id<MTLCommandQueue> queue, id pipeline, Stage stage, NSArray<id<MTLBuffer>> *buffers) {
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    if (stage == kKernel) {
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        for (NSUInteger i = 0; i < buffers.count; i++) [e setBuffer:buffers[i] offset:0 atIndex:i];
        [e dispatchThreadgroups:MTLSizeMake(kItems / 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
        [e endEncoding];
        return reproRun(commands);
    }
    MTLTextureDescriptor *target = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:kSide height:kSide mipmapped:NO];
    target.usage = MTLTextureUsageRenderTarget;
    target.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [queue.device newTextureWithDescriptor:target];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    for (NSUInteger i = 0; i < buffers.count; i++) {
        if (stage == kVertex) [e setVertexBuffer:buffers[i] offset:0 atIndex:i];
        else [e setFragmentBuffer:buffers[i] offset:0 atIndex:i];
    }
    if (stage == kVertex) [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kItems];
    else [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    return reproRun(commands);
}
static NSString *difference(const Way *way, const Picks *picks, const uint32_t *got) {
    for (int i = 0; i < kItems; i++) for (int k = 0; k < kPerItem; k++) {
        const uint32_t want = way->expected(picks[i], i, k);
        if (got[i * kPerItem + k] != want) return [NSString stringWithFormat:@"picks %u and %u gave %#x instead of %#x", picks[i].p, picks[i].q, got[i * kPerItem + k], want];
    }
    return nil;
}

// Runs all the ways; `helpers` is Metal code that they use.
static int lightsMain(const char *bug, const Way *ways, int count, const char *helpers, const char *whatTheyDo, int argc, char **argv) {
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const BOOL onlyBuild = getenv("BUILD") != NULL;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> picks = [dev newBufferWithLength:kItems * sizeof(Picks) options:0], out = [dev newBufferWithLength:kItems * kPerItem * sizeof(uint32_t) options:0];
    NSMutableArray<id<MTLBuffer>> *buffers = [NSMutableArray arrayWithObjects:picks, out, nil];
    for (int i = 0; i < kItems; i++) ((Picks *)picks.contents)[i] = (Picks){(uint32_t)i % kBuffers, (uint32_t)(i / 3) % kBuffers};
    for (int buffer = 0; buffer < kBuffers; buffer++) {
        id<MTLBuffer> lights = [dev newBufferWithLength:kItems * sizeof(Light) options:0];
        for (int i = 0; i < kItems; i++) for (int k = 0; k < kPerItem; k++) ((Light *)lights.contents)[i].color[k] = color(buffer, i, k), ((Light *)lights.contents)[i].place[k] = place(buffer, i, k);
        [buffers addObject:lights];
    }
    int checks = 0, failures = 0;
    NSString *firstProblem = nil;
    for (const Way *way = ways; way < ways + count; way++) for (int isDevice = 0; isDevice < 2; isDevice++) { @autoreleasepool {
        NSError *error = nil;
        id<MTLLibrary> library = [dev newLibraryWithSource:source(way, isDevice ? "const device" : "constant", helpers) options:nil error:&error];
        if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
        for (Stage stage = getenv("RENDER") ? kVertex : kKernel; stage < kStages; stage++) {
            id pipeline = pipelineFor(library, stage, &error);
            memset(out.contents, 0xee, out.length);
            NSString *problem = !pipeline ? error.localizedDescription : onlyBuild ? nil : !run(queue, pipeline, stage, buffers) ? @"the GPU failed" : difference(way, picks.contents, out.contents);
            checks++;
            if (!problem) continue;
            failures++;
            NSString *what = [NSString stringWithFormat:@"%s buffers in a %s, `%s`: %@", isDevice ? "device" : "constant", kStageNames[stage], way->code, problem];
            if (getenv("SHOW")) printf("%s\n", what.UTF8String);
            firstProblem = firstProblem ?: what;
        }
    } }
    if (failures) return FAIL(bug, "%s: %d of %d shaders are wrong; %s", dev.name.UTF8String, failures, checks, firstProblem.UTF8String);
    return PASS(bug, "%s: %d shaders %s", dev.name.UTF8String, checks, onlyBuild ? "build" : whatTheyDo);
}
