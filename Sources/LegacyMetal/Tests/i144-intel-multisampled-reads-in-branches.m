// Intel's compiler builds the message that reads a sample of a multisampled texture in a vertex function with the wrong header: the texel's sample table instead of the
// thread's own. In a branch only one of the two vertices of a thread may have fetched a table; the other's register holds what the thread before left there, which the sampler
// takes for texel offsets and a channel mask. From the second draw on, vertices got 0 or garbage. Without a branch the same happens, more rarely: a fetched table fills only a
// part of the register. What the threads before leave there is luck, so another draw goes first here that leaves the bits of a channel mask in nearly all registers.
#import "repro.h"

enum { kElements = 3, kWidth = 8, kHeight = 8, kSamples = 4, kVertices = 64, kDraws = 40, kValue = 1000, kFillers = 4096, kRegisters = 48, kChannelMask = 0xf000 };
typedef struct { const char *name, *body; } Way;
#define PARAMETERS "array<texture2d_ms<uint>, 3> t, uint2 at, uint s, uint e"
static const Way kWays[] = {
    {"three ifs", "uint r = 0; if (e == 0) r = t[0].read(at, s).x; if (e == 1) r = t[1].read(at, s).x; if (e == 2) r = t[2].read(at, s).x; return r;"},
    {"nested ifs", "if (e == 0) return t[0].read(at, s).x; else { if (e == 1) return t[1].read(at, s).x; else return t[2].read(at, s).x; }"},
    {"a switch", "switch (e) { case 0: return t[0].read(at, s).x; case 1: return t[1].read(at, s).x; default: return t[2].read(at, s).x; }"},
    {"a loop", "uint r = 0; for (uint k = 0; k <= e; k++) r = k == 0 ? t[0].read(at, s).x : k == 1 ? t[1].read(at, s).x : t[2].read(at, s).x; return r;"},
    {"one branch", "return e == 0 ? t[0].read(at, s).x : (e + 1) * 1000;"},
    {"no branch", "uint a = t[0].read(at, s).x, b = t[1].read(at, s).x, c = t[2].read(at, s).x; return e == 0 ? a : e == 1 ? b : c;"},
};
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\nstruct Out { float4 p [[position]]; float size [[point_size]]; };\n"
    "static uint picked(" PARAMETERS ") { %s }\n"
    "vertex Out run(uint i [[vertex_id]], array<texture2d_ms<uint>, 3> t [[texture(0)]], device uint *out [[buffer(0)]]) {\n"
    "    out[i] = picked(t, uint2(i & 7, i >> 3), (i >> 1) & 3, i %% 3); return {float4(0, 0, 0, 1), 1}; }\n"
    "fragment float4 white() { return 1; }\n";

static id<MTLTexture> clearedTexture(id<MTLCommandBuffer> commands, NSUInteger element) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kWidth height:kHeight mipmapped:NO];
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    d.textureType = MTLTextureType2DMultisample, d.sampleCount = kSamples;
    id<MTLTexture> texture = [commands.device newTextureWithDescriptor:d];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(kValue * (element + 1), 0, 0, 0);
    [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
    return texture;
}
static id<MTLRenderPipelineState> pipelineOf(id<MTLDevice> device, Way way, NSError **error) {
    id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingFormat:kSource, way.body] options:nil error:error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"run"], d.fragmentFunction = [library newFunctionWithName:@"white"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return library ? [device newRenderPipelineStateWithDescriptor:d error:error] : nil;
}
typedef struct { id<MTLRenderPipelineState> pipeline; id<MTLBuffer> values, out; } Filler;
// A vertex function with nearly all registers in use at once: the store between the loads and their use keeps the loads together.
static NSString *fillerSource(void) {
    NSMutableString *loads = [NSMutableString string], *uses = [NSMutableString string];
    for (int r = 0; r < kRegisters; r++) {
        [loads appendFormat:@"uint4 r%d = values[%d + (i & 1)]; ", r, r];
        [uses appendFormat:@"sum = (sum ^ r%d) * 3 + (sum >> 5); ", r * 7 % kRegisters];
    }
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct Out { float4 p [[position]]; float size [[point_size]]; };\n"
        "vertex Out fill(uint i [[vertex_id]], device uint4 *values [[buffer(0)]], device uint4 *out [[buffer(1)]]) {\n"
        "    %@\n    out[i & 63] = i; uint4 sum = 0;\n    %@\n    return {float4(0, 0, all(sum == 12345) ? 0.5 : 0, 1), 1}; }\n"
        "fragment float4 white() { return 1; }\n", reproUniqueComment(), loads, uses];
}
static Filler fillerOf(id<MTLDevice> device, NSError **error) {
    id<MTLLibrary> library = [device newLibraryWithSource:fillerSource() options:nil error:error];
    if (!library) return (Filler){0};
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"fill"], d.fragmentFunction = [library newFunctionWithName:@"white"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    Filler filler = {[device newRenderPipelineStateWithDescriptor:d error:error], [device newBufferWithLength:(kRegisters + 1) * 16 options:MTLResourceStorageModeShared],
        [device newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared]};
    uint32_t *values = filler.values.contents;
    for (int r = 0; r <= kRegisters; r++) values[r * 4 + 2] = kChannelMask;
    return filler;
}
static void drawFiller(id<MTLRenderCommandEncoder> e, Filler filler) {
    [e setRenderPipelineState:filler.pipeline];
    [e setVertexBuffer:filler.values offset:0 atIndex:0], [e setVertexBuffer:filler.out offset:0 atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kFillers];
}
static unsigned wrongVertices(const uint32_t *values, NSString **first) {
    unsigned wrong = 0;
    for (uint32_t i = 0; i < kVertices; i++) {
        const uint32_t expected = kValue * (i % kElements + 1);
        if (values[i] != expected && !wrong++) *first = [NSString stringWithFormat:@"vertex %u: %u, not %u", i, values[i], expected];
    }
    return wrong;
}
static NSString *faultOf(id<MTLCommandQueue> queue, NSArray<id<MTLTexture>> *textures, Filler filler, Way way) {
    id<MTLDevice> device = queue.device;
    NSError *error = nil;
    id<MTLRenderPipelineState> pipeline = pipelineOf(device, way, &error);
    if (!pipeline) return [NSString stringWithFormat:@"%s doesn't build: %@", way.name, error.localizedDescription];
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kWidth height:kHeight mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    unsigned badDraws = 0, wrong = 0;
    NSString *first = nil;
    for (int draw = 0; draw < kDraws; draw++) @autoreleasepool {
        id<MTLBuffer> out = [device newBufferWithLength:kVertices * sizeof(uint32_t) options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        drawFiller(e, filler);
        [e setRenderPipelineState:pipeline];
        for (NSUInteger k = 0; k < textures.count; k++) [e setVertexTexture:textures[k] atIndex:k];
        [e setVertexBuffer:out offset:0 atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kVertices];
        [e endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        if (commands.error) return [NSString stringWithFormat:@"%s: %@", way.name, commands.error.localizedDescription];
        NSString *found = nil;
        const unsigned here = wrongVertices(out.contents, &found);
        if (here && !badDraws++) first = [NSString stringWithFormat:@"draw %d, %@", draw, found];
        wrong += here;
    }
    return badDraws ? [NSString stringWithFormat:@"%s: %u vertices in %u of %d draws, first %@", way.name, wrong, badDraws, kDraws, first] : nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i144-intel-multisampled-reads-in-branches";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        if (![device supportsTextureSampleCount:kSamples]) return SKIP(bug, "no 4x multisampling");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
        for (NSUInteger k = 0; k < kElements; k++) [textures addObject:clearedTexture(commands, k)];
        [commands commit];
        [commands waitUntilCompleted];
        NSError *error = nil;
        Filler filler = fillerOf(device, &error);
        if (!filler.pipeline) return FAIL(bug, "%s: the first draw's shader doesn't build: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
        const unsigned count = sizeof kWays / sizeof *kWays;
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        for (unsigned k = 0; k < count; k++) {
            NSString *fault = faultOf(queue, textures, filler, kWays[k]);
            if (fault) [faults addObject:fault];
            if (fault && getenv("SHOW")) printf("%s\n", fault.UTF8String);
        }
        if (faults.count) return FAIL(bug, "%s: %lu of %u shaders wrong, %s", device.name.UTF8String, (unsigned long)faults.count, count, faults[0].UTF8String);
        return PASS(bug, "%s: %u shaders read the right sample in all %d draws", device.name.UTF8String, count, kDraws);
    }
}
