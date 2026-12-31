// A choice between members of an argument buffer: `(pick & 1 ? g.a : g.b).read(...)`, an if and else, or a switch. The front end chooses between the members' addresses
// and loads once, and functions that did so with textures didn't build ("Compilation failed") or ended the compiler service. Kernels, vertex and fragment functions.
#import "repro.h"

enum { kElements = 4, kSide = 8, kThreads = 64, kOrders = 2 };
// Args holds textures of 1 (a), 2 (b), 3-6 (t) and samplers of levels 0 (s), 1 (p), 2-3 (ss), each level 100 more than the one before. c0 holds 50, c1 60.
enum { kIdA, kIdB, kIdT, kIdS = kIdT + kElements, kIdP, kIdSS, kIdC0 = kIdSS + 2, kIdC1, kSingle = kIdS };
// inner points to two other argument buffers, with textures of 8 (x) and 9-10 (l), and of 11 and 12-13: only with I153_INNER=1 and on Ivy Bridge. Without the fix that may hang the GPU, and
// Haswell's driver has one level of argument buffers.
enum { kIdInner = kIdC1 + 1, kInnerBuffers = 2, kInnerTextures = 3, kTextures = kSingle + 1 + kInnerBuffers * kInnerTextures };
typedef struct { const char *name, *body; uint32_t wanted[4]; } Way;  // wanted: for each pick
#define READ " r = uint(c.read(uint2(1)).x);"
#define SECOND " uint(c.read(uint2(1)).x);"
#define SAMPLE " r = uint(levels.sample(c, float2(0.5), level(0)).x);"
static const Way kWays[] = {
    {"one of two textures", "T c = pick & 1 ? g.a : g.b;" READ, {2, 1, 2, 1}},
    {"a texture or one of a list", "T c = pick & 1 ? g.t[1] : g.b;" READ, {2, 4, 2, 4}},
    {"two textures of a list, if and else", "T c; if (pick & 1) c = g.t[1]; else c = g.t[3];" READ, {6, 4, 6, 4}},
    {"one of two textures, branches with more in them", "T c; if (pick & 1) { c = g.a; NOTE(1); } else { c = g.b; NOTE(2); }" READ, {2, 1, 2, 1}},
    {"three textures", "T c = g.t[0]; if (pick & 1) { if (pick & 2) c = g.t[1]; else c = g.b; NOTE(3); }" READ, {3, 2, 3, 4}},
    {"three textures of a list", "T c = g.t[0]; if (pick & 1) { if (pick & 2) c = g.t[1]; else c = g.t[3]; NOTE(3); }" READ, {3, 6, 3, 4}},
    {"another texture or one of two", "T c = u; if (pick & 1) { if (pick & 2) c = g.a; else c = g.b; NOTE(3); }" READ, {7, 2, 7, 1}},
    {"a switch", "T c; switch (pick) { case 0: c = g.a; break; case 1: c = g.b; break; default: c = g.t[pick]; }" READ, {1, 2, 5, 6}},
    {"neighbors, the second at first", "T c = g.a; if (!(pick & 2)) c = g.b;" READ, {2, 2, 1, 1}},
    {"the same two textures, twice", "T d = pick & 1 ? g.a : g.b; T c = g.a; if (!(pick & 2)) { NOTE(4); c = g.b; } r = 10 * uint(d.read(uint2(1)).x) +" SECOND, {22, 12, 21, 11}},
    {"the width of one of two textures", "T c = pick & 1 ? g.t[2] : g.b; r = c.get_width();", {9, 12, 9, 12}},
    {"one of two samplers", "sampler c = pick & 1 ? g.s : g.p;" SAMPLE, {200, 100, 200, 100}},
    {"three samplers", "sampler c = g.ss[0]; if (pick & 1) { if (pick & 2) c = g.s; else c = g.p; NOTE(3); }" SAMPLE, {300, 200, 300, 100}},
    {"one of two buffers", "constant uint *c = pick & 1 ? g.c0 : g.c1; r = c[pick];", {60, 51, 62, 53}},
    {"one of two buffers, branches with more in them", "constant uint *c; if (pick & 1) { c = g.c0; NOTE(1); } else { c = g.c1; NOTE(2); } r = c[pick];", {60, 51, 62, 53}},
    {"one of two textures, in a function of its own", "r = chosenIn(g, pick);", {2, 1, 2, 1}},
    {"a picked one of a list or another", "T c = pick & 1 ? g.t[pick] : g.b;" READ, {2, 4, 2, 6}},
    {"two textures that a loop swaps", "T c = g.a, d = g.b; for (uint k = 0; k <= pick; k++) { r = r * 10 + NUMBER(c); T e = c; c = d; d = e; }", {1, 12, 121, 1212}},
    {"one that a loop picks anew", "T c = g.a; for (uint k = 0; k < 2; k++) { if ((pick >> k) & 1) c = g.t[k]; r = r * 10 + NUMBER(c); }", {11, 33, 14, 34}},
};
static const Way kInnerWays[] = {
    {"a texture or an inner one", "T c = pick & 1 ? g.a : g.inner[0]->x;" READ, {8, 1, 8, 1}},
    {"one of a list, another or an inner one", "T c; if (pick & 1) { c = g.t[pick & 3]; } else { c = pick & 2 ? g.t[1] : g.inner[0]->x; }" READ, {8, 4, 4, 6}},
    {"two of an inner list", "T c; if (pick & 1) { c = g.inner[0]->l[1]; } else { c = g.inner[0]->l[0]; }" READ, {9, 10, 9, 10}},
    {"two of an inner list or another one", "T c = u; if (pick & 2) { NOTE(5); if (pick & 1) c = g.inner[0]->l[1]; else c = g.inner[0]->l[0]; }" READ, {7, 7, 9, 10}},
    {"a picked inner buffer's", "T c = g.inner[pick & 1]->x;" READ, {8, 11, 8, 11}},
    {"one of a chosen inner buffer's list", "constant Inner *chosen = g.inner[0]; if (pick & 1) { chosen = g.inner[1]; NOTE(6); } T c = chosen->l[pick >> 1];" READ, {9, 12, 10, 13}},
    // three choices each: with fewer, the compiler's passes leave no pointer that is chosen before the branch
    {"a picked inner buffer's list, picked again in a branch",
        "T c = g.inner[0]->l[pick & 1]; if (pick & 2) { NOTE(7); c = pick & 1 ? g.inner[pick & 1]->x : g.inner[other]->x; } r = NUMBER(c);"
        " T d = pick & 1 ? g.inner[1]->l[other] : g.inner[pick & 1]->l[pick & 1]; r = r * 20 + NUMBER(d);"
        " T e = g.inner[pick & 1]->l[other]; if (!other) e = g.inner[other]->l[0]; r = r * 20 + NUMBER(e);", {3789, 4249, 4590, 4673}},
    {"a picked inner buffer's or the outer one's",
        "T c = pick & 1 ? g.inner[0]->x : g.inner[1]->l[1]; r = NUMBER(c); T d = other ? g.a : g.inner[pick & 1]->l[pick & 1]; r = r * 20 + NUMBER(d);"
        " T e = g.inner[pick & 1]->l[pick & 1]; if (pick != 3) { if (other) e = g.inner[pick & 1]->l[1]; else e = g.a; } r = r * 20 + NUMBER(e);", {5381, 3461, 5230, 3233}},
    {"an inner buffer's that a loop picks anew",
        "constant Inner *s = g.inner[0]; for (uint k = 0; k < 2 + other; k++) { if ((pick >> k) & 1) s = g.inner[k]; r = r * 20 + NUMBER(s->l[k & 1]); }", {190, 190, 3872, 3872}},
    {"two inner buffers' that a loop swaps",
        "constant Inner *s = g.inner[pick & 1], *t = g.inner[other]; for (uint k = 0; k < 2 + other; k++) { r = r * 20 + NUMBER(s->l[k & 1]); constant Inner *u = s; s = t; t = u; }", {190, 250, 3869, 5072}},
};
static const char *const kStages[] = {"kernel", "vertex", "fragment"};
#define ARGUMENTS "constant Args &g [[buffer(2)]], T u [[texture(0)]], T levels [[texture(1)]], device uint *out [[buffer(0)]], constant uint *in [[buffer(1)]]"
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\ntypedef texture2d<float> T;\n#define NOTE(x) out[i + 64] = (x)\n#define NUMBER(c) uint(c.read(uint2(1)).x)\n"
    "struct Inner { T x [[id(0)]]; array<T, 2> l [[id(1)]]; };\nstruct Args { T a [[id(0)]]; T b [[id(1)]]; array<T, 4> t [[id(2)]]; sampler s [[id(6)]]; sampler p [[id(7)]]; array<sampler, 2> ss [[id(8)]]; "
    "constant uint *c0 [[id(10)]]; constant uint *c1 [[id(11)]];%s };\n"
    "__attribute__((noinline)) static uint chosenIn(constant Args &g, uint pick) { return NUMBER((pick & 1 ? g.a : g.b)); }\n"
    "#define WORK const uint pick = in[i], other = in[i + 64]; uint r = 0; %s out[i] = r;\nstruct Out { float4 p [[position]]; float size [[point_size]]; };\n"
    "kernel void inKernel(uint i [[thread_position_in_grid]], " ARGUMENTS ") { WORK }\n"
    "vertex Out inVertex(uint i [[vertex_id]], " ARGUMENTS ") { WORK return {float4(0, 0, 0, 1), 1}; }\n"
    "vertex float4 whole(uint i [[vertex_id]]) { return float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1); }\n"
    "fragment float4 inFragment(float4 p [[position]], " ARGUMENTS ") { const uint i = uint(p.y) * 8 + uint(p.x); WORK return 1; }\n"
    "fragment float4 white() { return 1; }\n";
static uint32_t level(uint32_t k) { return 100 * (k + 1); }
static uint32_t pickOf(uint32_t i, int order) { return order ? i / 2 % 4 : i % 4; }  // neighbors differ, pairs differ

static id<MTLTexture> numberedTexture(id<MTLDevice> device, uint32_t number) {  // kSide + number texels wide, all of them number + 1
    const uint32_t width = kSide + number;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:width height:kSide mipmapped:NO];
    d.storageMode = MTLStorageModeManaged, d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    float texels[(kSide + kTextures) * kSide];
    for (uint32_t x = 0; x < width * kSide; x++) texels[x] = number + 1;
    [texture replaceRegion:MTLRegionMake2D(0, 0, width, kSide) mipmapLevel:0 withBytes:texels bytesPerRow:width * sizeof(float)];
    return texture;
}
static id<MTLTexture> levelTexture(id<MTLDevice> device) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:kSide height:kSide mipmapped:YES];
    d.storageMode = MTLStorageModeManaged, d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    for (uint32_t k = 0; k < kElements; k++) {
        float texels[kSide * kSide];
        for (uint32_t x = 0; x < kSide * kSide; x++) texels[x] = level(k);
        [texture replaceRegion:MTLRegionMake2D(0, 0, kSide >> k, kSide >> k) mipmapLevel:k withBytes:texels bytesPerRow:kSide * sizeof(float)];
    }
    return texture;
}
static id<MTLSamplerState> samplerOfLevel(id<MTLDevice> device, uint32_t k) {
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    d.mipFilter = MTLSamplerMipFilterNearest, d.lodMinClamp = k, d.lodMaxClamp = k, d.supportArgumentBuffers = YES;
    return [device newSamplerStateWithDescriptor:d];
}
static id<MTLTexture> target(id<MTLDevice> device) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}
typedef struct { id<MTLBuffer> buffer; NSMutableArray<id<MTLResource>> *members; NSMutableArray<id<MTLSamplerState>> *samplers; } Args;  // the buffer keeps none of them
static Args argumentsFor(id<MTLFunction> function, BOOL hasInner) {
    id<MTLDevice> device = function.device;
    id<MTLArgumentEncoder> encoder = [function newArgumentEncoderWithBufferIndex:2];
    Args args = {[device newBufferWithLength:encoder.encodedLength options:MTLResourceStorageModeShared], [NSMutableArray array], [NSMutableArray array]};
    [encoder setArgumentBuffer:args.buffer offset:0];
    for (uint32_t k = 0; k < kSingle; k++) {
        id<MTLTexture> texture = numberedTexture(device, k);
        [encoder setTexture:texture atIndex:kIdA + k], [args.members addObject:texture];
    }
    for (uint32_t k = 0; k < kElements; k++) {
        id<MTLSamplerState> sampler = samplerOfLevel(device, k);
        [encoder setSamplerState:sampler atIndex:kIdS + k], [args.samplers addObject:sampler];
    }
    for (uint32_t k = 0; k < 2; k++) {
        const uint32_t first = 50 + 10 * k, numbers[] = {first, first + 1, first + 2, first + 3};
        id<MTLBuffer> buffer = [device newBufferWithBytes:numbers length:sizeof numbers options:MTLResourceStorageModeShared];
        [encoder setBuffer:buffer offset:0 atIndex:kIdC0 + k], [args.members addObject:buffer];
    }
    if (!hasInner) return args;
    for (uint32_t k = 0; k < kInnerBuffers; k++) {
        id<MTLArgumentEncoder> inner = [encoder newArgumentEncoderForBufferAtIndex:kIdInner + k];
        id<MTLBuffer> buffer = [device newBufferWithLength:inner.encodedLength options:MTLResourceStorageModeShared];
        [inner setArgumentBuffer:buffer offset:0];
        for (uint32_t t = 0; t < kInnerTextures; t++) {
            id<MTLTexture> texture = numberedTexture(device, kSingle + 1 + k * kInnerTextures + t);
            [inner setTexture:texture atIndex:t], [args.members addObject:texture];
        }
        [encoder setBuffer:buffer offset:0 atIndex:kIdInner + k], [args.members addObject:buffer];
    }
    return args;
}
static NSString *nameOf(int stage) { return @[@"inKernel", @"inVertex", @"inFragment"][stage]; }
static id pipelineOf(id<MTLLibrary> library, int stage, NSError **error) {
    if (!stage) return [library.device newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:stage == 1 ? @"inVertex" : @"whole"], d.fragmentFunction = [library newFunctionWithName:stage == 1 ? @"white" : @"inFragment"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return [library.device newRenderPipelineStateWithDescriptor:d error:error];
}
static void run(id<MTLCommandQueue> queue, id pipeline, int stage, Args args, id<MTLBuffer> picks, id<MTLBuffer> out) {
    id<MTLDevice> device = queue.device;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLTexture> levels = levelTexture(device);
#define SET(encoder, Stage) \
    for (id<MTLResource> member in args.members) [encoder useResource:member usage:MTLResourceUsageRead | MTLResourceUsageSample]; \
    [encoder set##Stage##Texture:numberedTexture(device, kSingle) atIndex:0], [encoder set##Stage##Texture:levels atIndex:1]; \
    [encoder set##Stage##Buffer:out offset:0 atIndex:0], [encoder set##Stage##Buffer:picks offset:0 atIndex:1], [encoder set##Stage##Buffer:args.buffer offset:0 atIndex:2]
    if (!stage) {
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        SET(e, );
        [e dispatchThreadgroups:MTLSizeMake(kThreads / 32, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [e endEncoding];
    } else {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target(device), pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:pipeline];
        if (stage == 1) { SET(e, Vertex); } else { SET(e, Fragment); }
        [e drawPrimitives:stage == 1 ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:stage == 1 ? kThreads : 3];
        [e endEncoding];
    }
    reproRun(commands);
}
static NSString *faultOf(id<MTLCommandQueue> queue, Way way, int stage, BOOL hasInner) {
    NSError *error = nil;
    id<MTLLibrary> library = [queue.device newLibraryWithSource:[reproUniqueComment() stringByAppendingFormat:kSource, hasInner ? " array<constant Inner *, 2> inner [[id(12)]];" : "", way.body] options:nil error:&error];
    if (!library) return error.localizedDescription;
    id pipeline = pipelineOf(library, stage, &error);
    if (!pipeline) return [NSString stringWithFormat:@"doesn't build: %@", error.localizedDescription];
    const Args args = argumentsFor([library newFunctionWithName:nameOf(stage)], hasInner);
    for (int order = 0; order < kOrders; order++) {
        id<MTLBuffer> picks = [queue.device newBufferWithLength:2 * kThreads * sizeof(uint32_t) options:MTLResourceStorageModeShared];
        id<MTLBuffer> out = [queue.device newBufferWithLength:2 * kThreads * sizeof(uint32_t) options:MTLResourceStorageModeShared];
        for (uint32_t i = 0; i < kThreads; i++) ((uint32_t *)picks.contents)[i] = pickOf(i, order), ((uint32_t *)picks.contents)[i + kThreads] = pickOf(i, order) >> 1;  // other: pick / 2, unknown to the compiler
        run(queue, pipeline, stage, args, picks, out);
        const uint32_t *values = out.contents;
        for (uint32_t i = 0; i < kThreads; i++) {
            const uint32_t wanted = way.wanted[pickOf(i, order)];
            if (values[i] != wanted) return [NSString stringWithFormat:@"number %u is %u, not %u, where %s differ", i, values[i], wanted, order ? "pairs" : "neighbors"];
        }
    }
    return nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i153-intel-choices-in-argument-buffers";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        const BOOL runsInner = getenv("I153_INNER") && [device.name isEqualToString:@"Intel HD Graphics 4000"];
        const int stages = sizeof kStages / sizeof *kStages, ways = sizeof kWays / sizeof *kWays, all = ways + (runsInner ? (int)(sizeof kInnerWays / sizeof *kInnerWays) : 0);
        for (int k = 0; k < all * stages; k++) {
            const BOOL hasInner = k / stages >= ways;
            const Way way = hasInner ? kInnerWays[k / stages - ways] : kWays[k / stages];
            NSString *fault = faultOf(queue, way, k % stages, hasInner);
            if (fault) [faults addObject:[NSString stringWithFormat:@"%s (%s): %@", way.name, kStages[k % stages], fault]];
        }
        if (getenv("SHOW")) for (NSString *fault in faults) printf("%s\n", fault.UTF8String);
        if (faults.count) return FAIL(bug, "%s: %lu of %d shaders wrong, %s", device.name.UTF8String, (unsigned long)faults.count, all * stages, faults[0].UTF8String);
        return PASS(bug, "%s: %d shaders gave each thread the texture, sampler or buffer it chose in an argument buffer", device.name.UTF8String, all * stages);
    }
}
