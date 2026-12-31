// i134-intel-picked-samplers: on Ivy Bridge, vertex functions that pick a sampler from an array sampled with the one that the first vertex of a pair picked.
// Checks: samples, gathers and depth comparisons with samplers picked by each thread and by a constant, with fixed and picked textures, in all three kinds
// of functions. Fix: IntelTextureAtomics (accessesToPickedElements; INTEL_PICKED_ELEMENT_FIX=0). Argument: GPU name.
#import "repro.h"

enum { kThreads = 64, kSide = 8 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Out { float4 at [[position]]; float size [[point_size]]; };\n"
    "typedef array<sampler, 3> Samplers; typedef array<texture2d<float>, 2> Textures;\n"
    "#define PIXEL (uint(at.y) * 8 + uint(at.x))\n"
    "#define PLACE float2(1.5)\n"  // outside: the clamping tells the samplers apart
    "#define ARGUMENTS Samplers s [[sampler(1)]], Textures t [[texture(2)]], depth2d<float> d [[texture(5)]], constant uint &two [[buffer(1)]], device uint *out [[buffer(0)]]\n"
    "#define EACH(name, ...) \\\n"
    "  static uint do_##name(uint i, thread Samplers &s, thread Textures &t, depth2d<float> d, uint two) { return uint(__VA_ARGS__); } \\\n"
    "  kernel void kernel_##name(uint i [[thread_position_in_grid]], ARGUMENTS) { out[i] = do_##name(i, s, t, d, two); } \\\n"
    "  fragment float4 fragment_##name(float4 at [[position]], ARGUMENTS) { out[PIXEL] = do_##name(PIXEL, s, t, d, two); return 1; } \\\n"
    "  vertex Out vertex_##name(uint i [[vertex_id]], ARGUMENTS) { out[i] = do_##name(i, s, t, d, two); return {float4(0), 1}; }\n"
    "EACH(sample, t[0].sample(s[i % 3], PLACE, level(0)).x * 8)\n"
    "EACH(constant, t[0].sample(s[two], PLACE, level(0)).x * 8)\n"
    "EACH(both, t[i >> 2 & 1].sample(s[i % 3], PLACE, level(0)).x * 8)\n"
    "EACH(gather, t[0].gather(s[i % 3], PLACE).x * 8)\n"
    "EACH(compare, d.sample_compare(s[i % 3], PLACE, 0.25, level(0)) * 8)\n"
    "EACH(sum, t[0].sample(s[i % 3], PLACE, level(0)).x * 8 + t[1].sample(s[(i + 1) % 3], PLACE, level(0)).x * 800)\n"
    "vertex Out whole(uint i [[vertex_id]]) { return {float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1), 1}; }\n"
    "fragment float4 white() { return 1; }\n";

static id<MTLDevice> device;
static id<MTLLibrary> library;
static id<MTLTexture> textures[2], depth;
static id<MTLSamplerState> samplers[3];  // outside of the texture: zero, its edge, zero
static const uint32_t kTwo = 2, kTexel[2] = {8, 4};

static void makeResources(void) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:1 height:1 mipmapped:NO];
    d.storageMode = MTLStorageModeManaged;
    for (int k = 0; k < 2; k++) {
        const float texel = kTexel[k] / 8.0f;
        textures[k] = [device newTextureWithDescriptor:d];
        [textures[k] replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&texel bytesPerRow:4];
    }
    MTLTextureDescriptor *z = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:1 height:1 mipmapped:NO];
    z.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, z.storageMode = MTLStorageModePrivate;
    depth = [device newTextureWithDescriptor:z];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = depth, pass.depthAttachment.loadAction = MTLLoadActionClear, pass.depthAttachment.storeAction = MTLStoreActionStore, pass.depthAttachment.clearDepth = 1;
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
    reproRun(commands);
    MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];
    s.compareFunction = MTLCompareFunctionLess;  // 0.25 < 1: the edge passes, zero doesn't
    for (int k = 0; k < 3; k++) {
        s.sAddressMode = s.tAddressMode = k == 1 ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeClampToZero;
        samplers[k] = [device newSamplerStateWithDescriptor:s];
    }
}
static uint32_t wanted(NSString *way, uint32_t i) {
    const BOOL isEdge = i % 3 == 1, isNextEdge = (i + 1) % 3 == 1;
    if ([way isEqual:@"constant"]) return 0;
    if ([way isEqual:@"both"]) return isEdge ? kTexel[i >> 2 & 1] : 0;
    if ([way isEqual:@"sum"]) return (isEdge ? kTexel[0] : 0) + (isNextEdge ? kTexel[1] * 100 : 0);
    return isEdge ? 8 : 0;
}
static void encodeRender(id<MTLCommandBuffer> commands, id<MTLRenderPipelineState> pipeline, BOOL isVertex, id<MTLBuffer> out) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:d], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    if (isVertex) [e setVertexTextures:textures withRange:NSMakeRange(2, 2)], [e setVertexTexture:depth atIndex:5], [e setVertexSamplerStates:samplers withRange:NSMakeRange(1, 3)], [e setVertexBuffer:out offset:0 atIndex:0], [e setVertexBytes:&kTwo length:4 atIndex:1];
    else [e setFragmentTextures:textures withRange:NSMakeRange(2, 2)], [e setFragmentTexture:depth atIndex:5], [e setFragmentSamplerStates:samplers withRange:NSMakeRange(1, 3)], [e setFragmentBuffer:out offset:0 atIndex:0], [e setFragmentBytes:&kTwo length:4 atIndex:1];
    [e drawPrimitives:isVertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:isVertex ? kThreads : 3];
    [e endEncoding];
}
static void encodeKernel(id<MTLCommandBuffer> commands, id<MTLComputePipelineState> pipeline, id<MTLBuffer> out) {
    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
    [e setComputePipelineState:pipeline];
    [e setTextures:textures withRange:NSMakeRange(2, 2)], [e setTexture:depth atIndex:5], [e setSamplerStates:samplers withRange:NSMakeRange(1, 3)], [e setBuffer:out offset:0 atIndex:0], [e setBytes:&kTwo length:4 atIndex:1];
    [e dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    [e endEncoding];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i134-intel-picked-samplers";
        device = reproDevice(argc, argv, "Intel");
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
        return PASS(bug, "%s: %u ways to use samplers picked from an array right", device.name.UTF8String, ways);
    }
}
