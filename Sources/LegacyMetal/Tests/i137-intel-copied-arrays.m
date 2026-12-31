// i137-intel-copied-arrays: on Ivy Bridge, a function that takes an array of textures by value and picks from it with a variable read 0 where the caller also
// picks from that array. Checks: such functions alone, before, after and beside other uses of the array, with `noinline`, and with cubes, in all
// three kinds of functions.
// Fix: IntelTextureAtomics (dropArrayCopies; INTEL_HANDLE_CHOICE_FIX=0). Argument: GPU name.
#import "repro.h"

enum { kThreads = 64, kSide = 8 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Out { float4 at [[position]]; float size [[point_size]]; };\n"
    "typedef array<sampler, 3> Samplers; typedef array<texture2d<uint>, 4> Textures; typedef array<texture2d<float>, 2> Floats; typedef array<texturecube<uint>, 2> Cubes;\n"
    "#define PIXEL (uint(at.y) * 8 + uint(at.x))\n"
    "#define PLACE float2(1.5)\n"  // outside: the clamping tells the samplers apart
    "#define READ(k) t[k].read(uint2(i % 8, i / 8)).x\n"
    "static uint copied(Textures t, uint i, uint k) { return READ(k); }\n"
    "static uint branch(Textures t, uint i) { uint r; if (i >> 3 & 1) r = READ(2); else r = READ(1); return r; }\n"
    "__attribute__((noinline)) static uint kept(Textures t, uint i, uint k) { return READ(k); }\n"
    "#define READ_CUBE(cube) cube.read(uint2(i % 8, i / 8), i % 6).x\n"
    "__attribute__((noinline)) static uint keptCube(texturecube<uint> cube, uint i) { return READ_CUBE(cube); }\n"
    "static texture2d<float> copiedFloats(Floats f, uint k) { return f[k]; }\n"
    "#define ARGUMENTS Samplers s [[sampler(1)]], Textures t [[texture(4)]], Floats f [[texture(1)]], Cubes c [[texture(8)]], constant uint &two [[buffer(1)]], device uint *out [[buffer(0)]]\n"
    "#define EACH(name, ...) \\\n"
    "  static uint do_##name(uint i, thread Samplers &s, thread Textures &t, thread Floats &f, thread Cubes &c, uint two) { return __VA_ARGS__; } \\\n"
    "  kernel void kernel_##name(uint i [[thread_position_in_grid]], ARGUMENTS) { out[i] = do_##name(i, s, t, f, c, two); } \\\n"
    "  fragment float4 fragment_##name(float4 at [[position]], ARGUMENTS) { out[PIXEL] = do_##name(PIXEL, s, t, f, c, two); return 1; } \\\n"
    "  vertex Out vertex_##name(uint i [[vertex_id]], ARGUMENTS) { out[i] = do_##name(i, s, t, f, c, two); return {float4(0), 1}; }\n"
    "EACH(alone, copied(t, i, i % 4))\n"
    "EACH(aloneConstant, copied(t, i, two))\n"
    "EACH(beforePicked, copied(t, i, i % 4) * 7 + READ((i + two) % 4))\n"
    "EACH(afterPicked, READ((i + two) % 4) * 7 + copied(t, i, i % 4))\n"
    "EACH(besideFixed, copied(t, i, i % 4) * 7 + READ(3))\n"
    "EACH(besideFixedFirst, copied(t, i, i % 4) * 7 + READ(0))\n"
    "EACH(besideNeighbors, (copied(t, i, i % 4) * 7 + READ(0)) * 7 + READ(1))\n"
    "EACH(twice, copied(t, i, i % 4) * 7 + copied(t, i, (i + 1) % 4))\n"
    "EACH(afterBranch, (branch(t, i) * 7 + copied(t, i, i % 4)) * 7 + READ((i + two) % 4))\n"
    "EACH(kept, kept(t, i, i % 4) * 7 + READ((i + two) % 4))\n"
    "EACH(keptCube, keptCube(c[(i >> 1) & 1], i) * 7 + READ_CUBE(c[i & 1]))\n"
    "EACH(chosenCube, READ_CUBE((i & 1 ? c[0] : c[1])) * 7 + READ(i % 4))\n"
    "EACH(besideFloats, copied(t, i, i % 4) * 7 + uint(f[i & 1].sample(s[1], PLACE, level(0)).x * 8))\n"
    "EACH(floats, uint(copiedFloats(f, i & 1).sample(s[1], PLACE, level(0)).x * 8))\n"
    "EACH(floatsBeside, uint(copiedFloats(f, i & 1).sample(s[1], PLACE, level(0)).x * 8) * 7 + READ(i % 4))\n"
    "vertex Out whole(uint i [[vertex_id]]) { return {float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1), 1}; }\n"
    "fragment float4 white() { return 1; }\n";

static id<MTLDevice> device;
static id<MTLLibrary> library;
static id<MTLTexture> textures[4], floats[2], cubes[2];
static id<MTLSamplerState> samplers[3];  // outside of the texture: zero, its edge, zero
static const uint32_t kTwo = 2, kTexel[2] = {8, 4};

static uint32_t texelOf(uint32_t texture, uint32_t i) { return (texture + 1) * 1000 + i; }
static uint32_t cubeTexelOf(uint32_t cube, uint32_t i) { return 5000 + (cube * 6 + i % 6) * 100 + i; }
static void makeCubes(void) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatR32Uint size:kSide mipmapped:NO];
    d.storageMode = MTLStorageModeManaged;
    for (uint32_t k = 0; k < 2; k++) {
        cubes[k] = [device newTextureWithDescriptor:d];
        for (uint32_t face = 0; face < 6; face++) {
            uint32_t texels[kThreads];
            for (uint32_t i = 0; i < kThreads; i++) texels[i] = 5000 + (k * 6 + face) * 100 + i;
            [cubes[k] replaceRegion:MTLRegionMake2D(0, 0, kSide, kSide) mipmapLevel:0 slice:face withBytes:texels bytesPerRow:kSide * 4 bytesPerImage:0];
        }
    }
}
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
    const uint32_t picked = texelOf(i % 4, i), other = texelOf((i + kTwo) % 4, i);
    if ([way isEqual:@"alone"]) return picked;
    if ([way isEqual:@"aloneConstant"]) return texelOf(kTwo, i);
    if ([way isEqual:@"beforePicked"]) return picked * 7 + other;
    if ([way isEqual:@"afterPicked"]) return other * 7 + picked;
    if ([way isEqual:@"besideFixed"]) return picked * 7 + texelOf(3, i);
    if ([way isEqual:@"besideFixedFirst"]) return picked * 7 + texelOf(0, i);
    if ([way isEqual:@"besideNeighbors"]) return (picked * 7 + texelOf(0, i)) * 7 + texelOf(1, i);
    if ([way isEqual:@"twice"]) return picked * 7 + texelOf((i + 1) % 4, i);
    if ([way isEqual:@"afterBranch"]) return (texelOf(i >> 3 & 1 ? 2 : 1, i) * 7 + picked) * 7 + other;
    if ([way isEqual:@"kept"]) return picked * 7 + other;
    if ([way isEqual:@"keptCube"]) return cubeTexelOf(i >> 1 & 1, i) * 7 + cubeTexelOf(i & 1, i);
    if ([way isEqual:@"chosenCube"]) return cubeTexelOf(i & 1 ? 0 : 1, i) * 7 + picked;
    if ([way isEqual:@"besideFloats"]) return picked * 7 + kTexel[i & 1];
    return [way isEqual:@"floats"] ? kTexel[i & 1] : kTexel[i & 1] * 7 + picked;
}
static void encodeRender(id<MTLCommandBuffer> commands, id<MTLRenderPipelineState> pipeline, BOOL isVertex, id<MTLBuffer> out) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:d], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    if (isVertex) [e setVertexTextures:textures withRange:NSMakeRange(4, 4)], [e setVertexTextures:cubes withRange:NSMakeRange(8, 2)], [e setVertexTextures:floats withRange:NSMakeRange(1, 2)], [e setVertexSamplerStates:samplers withRange:NSMakeRange(1, 3)], [e setVertexBuffer:out offset:0 atIndex:0], [e setVertexBytes:&kTwo length:4 atIndex:1];
    else [e setFragmentTextures:textures withRange:NSMakeRange(4, 4)], [e setFragmentTextures:cubes withRange:NSMakeRange(8, 2)], [e setFragmentTextures:floats withRange:NSMakeRange(1, 2)], [e setFragmentSamplerStates:samplers withRange:NSMakeRange(1, 3)], [e setFragmentBuffer:out offset:0 atIndex:0], [e setFragmentBytes:&kTwo length:4 atIndex:1];
    [e drawPrimitives:isVertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:isVertex ? kThreads : 3];
    [e endEncoding];
}
static void encodeKernel(id<MTLCommandBuffer> commands, id<MTLComputePipelineState> pipeline, id<MTLBuffer> out) {
    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
    [e setComputePipelineState:pipeline];
    [e setTextures:textures withRange:NSMakeRange(4, 4)], [e setTextures:cubes withRange:NSMakeRange(8, 2)], [e setTextures:floats withRange:NSMakeRange(1, 2)], [e setSamplerStates:samplers withRange:NSMakeRange(1, 3)], [e setBuffer:out offset:0 atIndex:0], [e setBytes:&kTwo length:4 atIndex:1];
    [e dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    [e endEncoding];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i137-intel-copied-arrays";
        device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        NSError *error = nil;
        library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
        makeResources();
        makeCubes();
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
        return PASS(bug, "%s: %u ways to pass arrays and their elements right", device.name.UTF8String, ways);
    }
}
