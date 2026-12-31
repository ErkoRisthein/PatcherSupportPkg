// Threads that pick different textures take turns in a loop. AMD's compiler added that loop after it had given out the registers, so the thread mask that the loop saved
// could be overwritten by a texture's address, and the threads that it lost skipped the rest of the function: their results were never written.
// It takes a certain layout of the registers, so this is rare: of the 360 shaders that make the five accesses below in all orders and in all three kinds of functions,
// only the first went wrong. Argument: GPU name (default: AMD). FIRST=<n>, SHADERS=<n>, STAGE=<0 to 2>: other ones; SHOW=1: all faults.
#import "repro.h"

enum { kElements = 2, kSide = 4, kTexels = kSide * kSide, kThreads = 64, kPick = 1 };
typedef enum { kFixed, kByThread, kByConstant, kCompared, kEitherWay, kKinds } Kind;
typedef struct { Kind kinds[kKinds]; } Shader;
static const char *const kStages[] = {"kernel", "vertex", "fragment"};

static uint32_t texel(uint32_t element, uint32_t x) { return 1000 * (element % kElements + 1) + x % kTexels; }
static float depth(uint32_t element, uint32_t x) { return ((x * 5 + element % kElements * 3) % kTexels + 0.5f) / kTexels; }

static Shader shaderOf(uint32_t order) {  // 0 to 119: the orders of five things
    Kind left[kKinds] = {kFixed, kCompared, kByConstant, kByThread, kEitherWay};
    Shader shader;
    for (uint32_t k = 0, ways = 24; k < kKinds; k++) {
        const uint32_t next = ways ? order / ways : 0;
        shader.kinds[k] = left[next];
        for (uint32_t m = next; m + 1 < kKinds; m++) left[m] = left[m + 1];
        order %= ways ? ways : 1;
        ways = k + 2 < kKinds ? ways / (kKinds - 1 - k) : 0;
    }
    return shader;
}
static NSString *bodyOf(Shader shader) {
    static NSString *const kSteps[kKinds] = {
        [kFixed] = @"STEP(t[1].sample(sharp, towards((i >> 1) % 6, spot(i)), level(0)).x); ",
        [kByThread] = @"STEP(t[(i >> 1) % 2].sample(around, towards((i >> 1) % 6, spot(i)), level(0)).x); ",
        [kByConstant] = @"STEP(readOf(t[(pick + 2) % 2], samplers, i, pick)); ",
        [kCompared] = @"STEP(uint(d[(i >> 2) % 2].sample_compare(isBelow, towards((i >> 1) % 6, spot(i + 3)), 0.5, level(0)))); ",
        [kEitherWay] = @"if (i >> 2 & 1) STEP(depthOf(d[(pick + 3) % 2], samplers, i, pick)); "
                        "else STEP(uint(d[(i + pick) % 2].sample(outside, towards((i >> 1) % 6, spot(i)), level(0)) * 65536)); ",
    };
    NSMutableString *body = [NSMutableString string];
    for (uint32_t k = 0; k < kKinds; k++) [body appendString:kSteps[shader.kinds[k]]];
    return body;
}
static uint32_t stepOf(Kind kind, uint32_t i) {
    switch (kind) {
    case kFixed: return texel(1, i);
    case kByThread: return texel(i >> 1, i);
    case kByConstant: return texel(kPick + 2, i + 1);
    case kCompared: return 0.5f < depth(i >> 2, i + 3);
    default: return (uint32_t)((i >> 2 & 1 ? depth(kPick + 3, i + 2) : depth(i + kPick, i)) * 65536);
    }
}
static uint32_t expected(Shader shader, uint32_t i) {
    uint32_t r = 0;
    for (uint32_t k = 0; k < kKinds; k++) r = r * 7 + stepOf(shader.kinds[k], i);
    return r;
}

#define ARGUMENTS "array<depthcube<float>, 2> d [[texture(26)]], array<texturecube<uint>, 2> t [[texture(0)]], array<sampler, 3> samplers [[sampler(3)]], device uint *out [[buffer(0)]], constant uint &pick [[buffer(1)]]"
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\nstruct Out { float4 p [[position]]; float size [[point_size]]; };\n"
    "constexpr sampler sharp(mip_filter::nearest), around(address::repeat, mip_filter::nearest), outside(address::clamp_to_zero, mip_filter::nearest),\n"
    "    isBelow(compare_func::less, mip_filter::nearest);\n#define STEP(...) (r = r * 7 + __VA_ARGS__)\n"
    "static uint2 texelOf(uint i) { return uint2(i %% 4, i / 4 %% 4); }\nstatic float2 spot(uint i) { return (float2(texelOf(i)) + 0.5) / float2(4, 4); }\n"
    "static float3 towards(uint face, float2 at) {\n    const float u = at.x * 2 - 1, v = at.y * 2 - 1;\n"
    "    return face < 2 ? (face ? float3(-1, -v, u) : float3(1, -v, -u)) : face < 4 ? (face == 3 ? float3(u, -1, -v) : float3(u, 1, v))\n"
    "        : (face == 5 ? float3(-u, -v, -1) : float3(u, -v, 1));\n}\n"
    "static uint readOf(texturecube<uint> t, thread const array<sampler, 3> &samplers, uint i, uint pick) { return t.read(texelOf(i + 1), (i >> 1) %% 6).x; }\n"
    "static uint depthOf(depthcube<float> d, thread const array<sampler, 3> &samplers, uint i, uint pick) {\n"
    "    return uint(d.sample(sharp, towards((i >> 1) %% 6, spot(i + 2)), level(0)) * 65536); }\n"
    "%@\nkernel void inKernel(uint i [[thread_position_in_grid]], " ARGUMENTS ") { uint r = 0; BODY out[i] = r; }\n"
    "vertex Out inVertex(uint i [[vertex_id]], " ARGUMENTS ") { uint r = 0; BODY out[i] = r; return {float4(0), 1}; }\n"
    "vertex float4 whole(uint i [[vertex_id]]) { return float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1); }\n"
    "fragment float4 inFragment(float4 p [[position]], " ARGUMENTS ") { const uint i = uint(p.y) * 8 + uint(p.x); uint r = 0; BODY out[i] = r; return 1; }\n"
    "fragment float4 white() { return 1; }\n";

static id<MTLTexture> textureOf(id<MTLDevice> device, bool isDepth, uint32_t element) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:isDepth ? MTLPixelFormatDepth32Float : MTLPixelFormatR32Uint size:kSide mipmapped:NO];
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    id<MTLBuffer> texels = [device newBufferWithLength:kTexels * 4 options:MTLResourceStorageModeShared];
    for (uint32_t x = 0; x < kTexels; x++)
        if (isDepth) ((float *)texels.contents)[x] = depth(element, x); else ((uint32_t *)texels.contents)[x] = texel(element, x);
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> copy = [commands blitCommandEncoder];
    for (uint32_t face = 0; face < 6; face++)
        [copy copyFromBuffer:texels sourceOffset:0 sourceBytesPerRow:kSide * 4 sourceBytesPerImage:kTexels * 4 sourceSize:MTLSizeMake(kSide, kSide, 1)
                   toTexture:texture destinationSlice:face destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [copy endEncoding];
    reproRun(commands);
    return texture;
}
static id pipelineOf(id<MTLLibrary> library, int stage, NSError **error) {
    if (!stage) return [library.device newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:stage == 1 ? @"inVertex" : @"whole"], d.fragmentFunction = [library newFunctionWithName:stage == 1 ? @"white" : @"inFragment"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return [library.device newRenderPipelineStateWithDescriptor:d error:error];
}
static void run(id<MTLCommandQueue> queue, id pipeline, int stage, NSArray<id<MTLTexture>> *textures, id<MTLBuffer> out) {
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    const uint32_t pick = kPick;
#define SET(encoder, Stage) \
    for (uint32_t k = 0; k < kElements; k++) \
        [encoder set##Stage##Texture:textures[k] atIndex:k], [encoder set##Stage##Texture:textures[kElements + k] atIndex:26 + k]; \
    for (uint32_t k = 0; k < 3; k++) [encoder set##Stage##SamplerState:[queue.device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]] atIndex:3 + k]; \
    [encoder set##Stage##Buffer:out offset:0 atIndex:0], [encoder set##Stage##Bytes:&pick length:sizeof pick atIndex:1]
    if (!stage) {
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        SET(e, );
        [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(kThreads, 1, 1)];
        [e endEncoding];
    } else {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [queue.device newTextureWithDescriptor:d], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:pipeline];
        if (stage == 1) { SET(e, Vertex); } else { SET(e, Fragment); }
        [e drawPrimitives:stage == 1 ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:stage == 1 ? kThreads : 3];
        [e endEncoding];
    }
    reproRun(commands);
}
static NSString *faultOf(id<MTLCommandQueue> queue, NSArray<id<MTLTexture>> *textures, Shader shader, int stage) {
    NSError *error = nil;
    NSString *source = [[NSString stringWithFormat:kSource, reproUniqueComment()] stringByReplacingOccurrencesOfString:@"BODY" withString:bodyOf(shader)];
    id<MTLLibrary> library = [queue.device newLibraryWithSource:source options:nil error:&error];
    if (!library) return error.localizedDescription;
    id pipeline = pipelineOf(library, stage, &error);
    if (!pipeline) return [NSString stringWithFormat:@"doesn't build: %@", error.localizedDescription];
    id<MTLBuffer> out = [queue.device newBufferWithLength:kThreads * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    run(queue, pipeline, stage, textures, out);
    const uint32_t *values = out.contents;
    uint32_t wrong = 0, first = 0;
    for (uint32_t i = kThreads; i-- > 0;)
        if (values[i] != expected(shader, i)) wrong++, first = i;
    return wrong ? [NSString stringWithFormat:@"%u of %d wrong, number %u is %u, not %u", wrong, kThreads, first, values[first], expected(shader, first)] : nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "a50-amd-choice-loops";
        id<MTLDevice> device = reproDevice(argc, argv, "AMD");
        if (!device) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        NSArray<id<MTLTexture>> *textures = @[textureOf(device, false, 0), textureOf(device, false, 1), textureOf(device, true, 0), textureOf(device, true, 1)];
        const int first = getenv("FIRST") ? atoi(getenv("FIRST")) : 0, shaders = getenv("SHADERS") ? atoi(getenv("SHADERS")) : 30, stages = sizeof kStages / sizeof *kStages;
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        for (int number = first; number < first + shaders; number++) {
            const int stage = getenv("STAGE") ? atoi(getenv("STAGE")) : (number + 1) % stages;
            NSString *fault = faultOf(queue, textures, shaderOf(number), stage);
            if (fault) [faults addObject:[NSString stringWithFormat:@"number %d (%s): %@", number, kStages[stage], fault]];
        }
        if (getenv("SHOW")) for (NSString *fault in faults) printf("%s\n", fault.UTF8String);
        if (faults.count) return FAIL(bug, "%s: %lu of %d shaders wrong, %s", device.name.UTF8String, (unsigned long)faults.count, shaders, faults[0].UTF8String);
        return PASS(bug, "%s: %d shaders that choose their textures wrote all results", device.name.UTF8String, shaders);
    }
}
