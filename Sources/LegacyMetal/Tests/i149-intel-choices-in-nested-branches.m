// A texture or sampler that threads choose by a number, or as a whole, in an if that holds another branch: `n = 0; if (x) { n = 2; if (y) ...; else ...; } t[n].read(...)`.
// Intel's compiler compared only what came from inside the if, took the choice for the same in all threads, and gave every thread the first one's texture. Where the front
// end loaded the textures as numbers, the function didn't build at all, or ended the compiler service ("Compilation failed"). Kernels, vertex and fragment functions.
#import "repro.h"

enum { kElements = 4, kSide = 8, kThreads = 64, kSingle = 4, kOrders = 2 };
typedef struct { const char *name, *body; uint32_t wanted[4]; } Way;  // wanted: for each pick
#define SIDES "if (pick & 2) NOTE(1); else NOTE(2);"
static uint32_t level(uint32_t sampler) { return 100 * (sampler % kElements + 1); }
static const Way kWays[] = {
    {"textures of a list", "T c = t[0]; if (pick & 1) { c = t[2]; " SIDES " } r = uint(c.read(uint2(1)).x);", {1, 3, 1, 3}},
    {"three textures of a list", "T c = t[0]; if (pick & 1) { if (pick & 2) c = t[1]; else c = t[2]; " SIDES " } r = uint(c.read(uint2(1)).x);", {1, 3, 1, 2}},
    {"a texture of a list or another one", "T c = u; if (pick & 1) { c = t[2]; " SIDES " } r = uint(c.read(uint2(1)).x);", {5, 3, 5, 3}},
    {"a texture's number", "uint n = 0; if (pick & 1) { n = 2; " SIDES " } r = uint(t[n].read(uint2(1)).x);", {1, 3, 1, 3}},
    {"a texture's number before a loop", "uint n = 1; if (pick & 1) { n = 3; for (uint k = 0; k < pick; k++) NOTE(k); } r = uint(t[n].read(uint2(1)).x);", {2, 4, 2, 4}},
    {"a texture's number, two ifs", "uint n = 0; if (pick & 1) { n = 2; " SIDES " } if (pick & 2) { n++; NOTE(n); } r = uint(t[n].read(uint2(1)).x);", {1, 3, 2, 4}},
    {"a texture's number, sampled", "uint n = 0; if (pick & 2) { n = 3; if (pick & 1) NOTE(1); else NOTE(2); } r = uint(t[n].sample(s[0], float2(0.5), level(0)).x);", {1, 1, 4, 4}},
    {"a texture's number, its width", "uint n = 0; if (pick & 1) { n = 2; " SIDES " } r = t[n].get_width();", {8, 10, 8, 10}},
    {"a sampler's number", "uint n = 1; if (pick & 1) { n = 3; " SIDES " } r = uint(levels.sample(s[n], float2(0.5), level(0)).x);", {200, 400, 200, 400}},
};
static const char *const kStages[] = {"kernel", "vertex", "fragment"};
#define ARGUMENTS "array<T, 4> t [[texture(3)]], T u [[texture(9)]], T levels [[texture(1)]], array<sampler, 4> s [[sampler(2)]], device uint *out [[buffer(0)]], constant uint *in [[buffer(1)]]"
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\ntypedef texture2d<float> T;\n#define NOTE(x) out[i + 64] = (x)\n"
    "#define WORK const uint pick = in[i]; uint r = 0; %s out[i] = r;\nstruct Out { float4 p [[position]]; float size [[point_size]]; };\n"
    "kernel void inKernel(uint i [[thread_position_in_grid]], " ARGUMENTS ") { WORK }\n"
    "vertex Out inVertex(uint i [[vertex_id]], " ARGUMENTS ") { WORK return {float4(0, 0, 0, 1), 1}; }\n"
    "vertex float4 whole(uint i [[vertex_id]]) { return float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1); }\n"
    "fragment float4 inFragment(float4 p [[position]], " ARGUMENTS ") { const uint i = uint(p.y) * 8 + uint(p.x); WORK return 1; }\n"
    "fragment float4 white() { return 1; }\n";
static uint32_t pickOf(uint32_t i, int order) { return order ? i / 2 % 4 : i % 4; }  // neighbors differ, pairs differ

static id<MTLTexture> numberedTexture(id<MTLDevice> device, uint32_t number) {  // kSide + number texels wide, all of them number + 1
    const uint32_t width = kSide + number;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:width height:kSide mipmapped:NO];
    d.storageMode = MTLStorageModeManaged, d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    float texels[(kSide + kElements + 1) * kSide];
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
    d.mipFilter = MTLSamplerMipFilterNearest, d.lodMinClamp = k, d.lodMaxClamp = k;
    return [device newSamplerStateWithDescriptor:d];
}
static id<MTLTexture> target(id<MTLDevice> device) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}
static id pipelineOf(id<MTLLibrary> library, int stage, NSError **error) {
    if (!stage) return [library.device newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:stage == 1 ? @"inVertex" : @"whole"], d.fragmentFunction = [library newFunctionWithName:stage == 1 ? @"white" : @"inFragment"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return [library.device newRenderPipelineStateWithDescriptor:d error:error];
}
static void run(id<MTLCommandQueue> queue, id pipeline, int stage, id<MTLBuffer> picks, id<MTLBuffer> out) {
    id<MTLDevice> device = queue.device;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLTexture> levels = levelTexture(device);
#define SET(encoder, Stage) \
    for (uint32_t k = 0; k < kElements; k++) \
        [encoder set##Stage##Texture:numberedTexture(device, k) atIndex:3 + k], [encoder set##Stage##SamplerState:samplerOfLevel(device, k) atIndex:2 + k]; \
    [encoder set##Stage##Texture:numberedTexture(device, kSingle) atIndex:9], [encoder set##Stage##Texture:levels atIndex:1]; \
    [encoder set##Stage##Buffer:out offset:0 atIndex:0], [encoder set##Stage##Buffer:picks offset:0 atIndex:1]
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
static NSString *faultOf(id<MTLCommandQueue> queue, Way way, int stage) {
    NSError *error = nil;
    id<MTLLibrary> library = [queue.device newLibraryWithSource:[reproUniqueComment() stringByAppendingFormat:kSource, way.body] options:nil error:&error];
    if (!library) return error.localizedDescription;
    id pipeline = pipelineOf(library, stage, &error);
    if (!pipeline) return [NSString stringWithFormat:@"doesn't build: %@", error.localizedDescription];
    for (int order = 0; order < kOrders; order++) {
        id<MTLBuffer> picks = [queue.device newBufferWithLength:kThreads * sizeof(uint32_t) options:MTLResourceStorageModeShared];
        id<MTLBuffer> out = [queue.device newBufferWithLength:2 * kThreads * sizeof(uint32_t) options:MTLResourceStorageModeShared];
        for (uint32_t i = 0; i < kThreads; i++) ((uint32_t *)picks.contents)[i] = pickOf(i, order);
        run(queue, pipeline, stage, picks, out);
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
        const char *bug = "i149-intel-choices-in-nested-branches";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        const int ways = sizeof kWays / sizeof *kWays, stages = sizeof kStages / sizeof *kStages;
        for (int k = 0; k < ways * stages; k++) {
            NSString *fault = faultOf(queue, kWays[k / stages], k % stages);
            if (fault) [faults addObject:[NSString stringWithFormat:@"%s (%s): %@", kWays[k / stages].name, kStages[k % stages], fault]];
        }
        if (getenv("SHOW")) for (NSString *fault in faults) printf("%s\n", fault.UTF8String);
        if (faults.count) return FAIL(bug, "%s: %lu of %d shaders wrong, %s", device.name.UTF8String, (unsigned long)faults.count, ways * stages, faults[0].UTF8String);
        return PASS(bug, "%s: %d shaders gave each thread the texture or sampler it chose", device.name.UTF8String, ways * stages);
    }
}
