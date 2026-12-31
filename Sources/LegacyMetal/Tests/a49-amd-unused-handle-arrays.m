// a49-amd-unused-handle-arrays: AMD: a shader that picks between elements of a texture or sampler array didn't compile ("interrupted connection") if it had
// another array of the same kind that it didn't use. Our own fault, from a05's cure: it compared the picked pointer with the elements of all arrays, and
// AMD's compiler can't load from one that is unused. Plain OCLP 3.0.0 builds these shaders. Fix: AMDTextureAtomics (fixFunctionHandleLoads).
// Checks: textures and samplers, picked by two branches, with unused arrays before and behind the used one, in all three kinds of functions. Argument: GPU name.
#import "repro.h"

enum { kThreads = 64, kSide = 8 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Out { float4 at [[position]]; float size [[point_size]]; };\n"
    "typedef array<sampler, 3> Samplers; typedef array<texture2d<uint>, 4> Textures; typedef array<texture2d<float>, 2> Floats;\n"
    "#define PIXEL (uint(at.y) * 8 + uint(at.x))\n"
    "#define PLACE float2(1.5)\n"  // outside: the clamping tells the samplers apart
    "#define ARGUMENTS Samplers before [[sampler(4)]], Samplers s [[sampler(1)]], Samplers behind [[sampler(7)]], Floats f [[texture(1)]], \\\n"
    "  Textures unused [[texture(10)]], Textures t [[texture(4)]], Floats more [[texture(20)]], device uint *out [[buffer(0)]]\n"
    "#define EACH(name, ...) \\\n"
    "  static uint do_##name(uint i, thread Samplers &s, thread Textures &t, thread Floats &f) { return __VA_ARGS__; } \\\n"
    "  kernel void kernel_##name(uint i [[thread_position_in_grid]], ARGUMENTS) { out[i] = do_##name(i, s, t, f); } \\\n"
    "  fragment float4 fragment_##name(float4 at [[position]], ARGUMENTS) { out[PIXEL] = do_##name(PIXEL, s, t, f); return 1; } \\\n"
    "  vertex Out vertex_##name(uint i [[vertex_id]], ARGUMENTS) { out[i] = do_##name(i, s, t, f); return {float4(0), 1}; }\n"
    "EACH(textures, (i % 3 == 0 ? t[0] : i % 3 == 1 ? t[2] : t[3]).read(uint2(i % 8, i / 8)).x)\n"
    "EACH(samplers, uint(f[0].sample(i % 3 == 0 ? s[0] : i % 3 == 1 ? s[1] : s[2], PLACE, level(0)).x * 8))\n"
    "EACH(both, uint((i % 5 == 0 ? f[0] : f[1]).sample(i % 3 == 0 ? s[0] : i % 3 == 1 ? s[1] : s[2], PLACE, level(0)).x * 8))\n"
    "vertex Out whole(uint i [[vertex_id]]) { return {float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1), 1}; }\n"
    "fragment float4 white() { return 1; }\n";

static id<MTLDevice> device;
static id<MTLLibrary> library;
static id<MTLTexture> textures[4], floats[2];
static id<MTLSamplerState> samplers[3];  // outside of the texture: zero, its edge, zero
static const uint32_t kTexel[2] = {8, 4};

static uint32_t texelOf(uint32_t texture, uint32_t i) { return (texture + 1) * 1000 + i; }
static void makeResources(void) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:1 height:1 mipmapped:NO];
    d.storageMode = MTLStorageModeManaged;
    for (int k = 0; k < 2; k++) {
        const float texel = kTexel[k] / 8.0f;
        floats[k] = [device newTextureWithDescriptor:d];
        [floats[k] replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&texel bytesPerRow:4];
    }
    d.pixelFormat = MTLPixelFormatR32Uint, d.width = d.height = kSide;
    for (uint32_t k = 0; k < 4; k++) {
        uint32_t texels[kThreads];
        for (uint32_t i = 0; i < kThreads; i++) texels[i] = texelOf(k, i);
        textures[k] = [device newTextureWithDescriptor:d];
        [textures[k] replaceRegion:MTLRegionMake2D(0, 0, kSide, kSide) mipmapLevel:0 withBytes:texels bytesPerRow:kSide * 4];
    }
    MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];
    for (int k = 0; k < 3; k++) {
        s.sAddressMode = s.tAddressMode = k == 1 ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeClampToZero;
        samplers[k] = [device newSamplerStateWithDescriptor:s];
    }
}
static uint32_t wanted(NSString *way, uint32_t i) {
    if ([way isEqual:@"textures"]) return texelOf(i % 3 == 0 ? 0 : i % 3 == 1 ? 2 : 3, i);
    const uint32_t texel = [way isEqual:@"both"] ? kTexel[i % 5 == 0 ? 0 : 1] : kTexel[0];
    return i % 3 == 1 ? texel : 0;
}
static void encodeRender(id<MTLCommandBuffer> commands, id<MTLRenderPipelineState> pipeline, BOOL isVertex, id<MTLBuffer> out) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:d], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    if (isVertex) [e setVertexTextures:textures withRange:NSMakeRange(4, 4)], [e setVertexTextures:floats withRange:NSMakeRange(1, 2)], [e setVertexSamplerStates:samplers withRange:NSMakeRange(1, 3)], [e setVertexBuffer:out offset:0 atIndex:0];
    else [e setFragmentTextures:textures withRange:NSMakeRange(4, 4)], [e setFragmentTextures:floats withRange:NSMakeRange(1, 2)], [e setFragmentSamplerStates:samplers withRange:NSMakeRange(1, 3)], [e setFragmentBuffer:out offset:0 atIndex:0];
    [e drawPrimitives:isVertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:isVertex ? kThreads : 3];
    [e endEncoding];
}
static void encodeKernel(id<MTLCommandBuffer> commands, id<MTLComputePipelineState> pipeline, id<MTLBuffer> out) {
    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
    [e setComputePipelineState:pipeline];
    [e setTextures:textures withRange:NSMakeRange(4, 4)], [e setTextures:floats withRange:NSMakeRange(1, 2)], [e setSamplerStates:samplers withRange:NSMakeRange(1, 3)], [e setBuffer:out offset:0 atIndex:0];
    [e dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    [e endEncoding];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "a49-amd-unused-handle-arrays";
        device = reproDevice(argc, argv, "AMD");
        if (!device) return SKIP(bug, "no such GPU");
        NSError *error = nil;
        library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
        makeResources();
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        uint32_t ways = 0;
        for (NSString *name in [library.functionNames sortedArrayUsingSelector:@selector(compare:)]) {
            const NSUInteger dash = [name rangeOfString:@"_"].location;
            if (dash == NSNotFound) continue;
            id<MTLFunction> function = [library newFunctionWithName:name];
            const BOOL isKernel = function.functionType == MTLFunctionTypeKernel, isVertex = function.functionType == MTLFunctionTypeVertex;
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            if (!isKernel) d.vertexFunction = isVertex ? function : [library newFunctionWithName:@"whole"], d.fragmentFunction = isVertex ? [library newFunctionWithName:@"white"] : function;
            id pipeline = isKernel ? (id)[device newComputePipelineStateWithFunction:function error:&error] : [device newRenderPipelineStateWithDescriptor:d error:&error];
            if (!pipeline) return FAIL(bug, "%s: %s: %s", device.name.UTF8String, name.UTF8String, error.localizedDescription.UTF8String);
            id<MTLBuffer> out = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
            memset(out.contents, 0xff, out.length);
            id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
            if (isKernel) encodeKernel(commands, pipeline, out);
            else encodeRender(commands, pipeline, isVertex, out);
            reproRun(commands);
            uint32_t wrong = 0;
            for (uint32_t i = 0; i < kThreads; i++) wrong += ((const uint32_t *)out.contents)[i] != wanted([name substringFromIndex:dash + 1], i);
            if (wrong) [faults addObject:[NSString stringWithFormat:@"%@ (%u of %u)", name, wrong, kThreads]];
            ways++;
        }
        if (faults.count) return FAIL(bug, "%s: %lu of %u ways wrong: %s", device.name.UTF8String, faults.count, ways, [faults componentsJoinedByString:@", "].UTF8String);
        return PASS(bug, "%s: %u ways to pick elements beside unused arrays right", device.name.UTF8String, ways);
    }
}
