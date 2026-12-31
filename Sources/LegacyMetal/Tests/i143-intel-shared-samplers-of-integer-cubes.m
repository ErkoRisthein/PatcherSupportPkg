// i143-intel-shared-samplers-of-integer-cubes: the last texel of each face of an integer cube still came back as 0 (s34, s122) if the shader had other samplers
// beside the cube's or used its sampler for another texture, too: iCBE and the driver looked at another texture than the cube. On Ivy Bridge the cure for s122
// made the sampler clamp for those other textures as well, so one with a border lost it outside.
// Checks in vertex, fragment and kernel functions: every texel of the faces +x, -x, +y and -y, app samplers and ones written in the shader, picked ones, shared
// ones, and what the other textures return. Fix: IntelTextureAtomics (INTEL_KERNEL_CUBE_SAMPLER_FIX=0), LegacyMetalCompat (IntelSamplers.m). Argument: GPU name.
#import "repro.h"

enum { kThreads = 64, kSide = 4, kFaces = 6, kRow = 256, kValue = 1000, kColumns = 8 };
enum { kCube = 9, kCubes = 11, kFlat = 3, kLine = 5, kDepth = 14 };  // the textures' slots
typedef struct { const char *name, *body, *expected; } Way;
#define AT "towards(i / 16, (float2(i & 3, i >> 2 & 3) + 0.5) / 4)"
#define TEXEL "1000 + i"
static const Way kWays[] = {
    {"a sampler of the shader", "cube.sample(edge, " AT ").x", TEXEL},
    {"two samplers of the shader", "cube.sample(edge, " AT ").x * 2 - cube.sample(around, " AT ", level(0)).x", TEXEL},
    {"the app's last sampler", "cube.sample(s[2], " AT ", level(0)).x", TEXEL},
    {"a picked sampler", "cube.sample(s[(one + 1) % 3], " AT ").x", TEXEL},
    {"one of the app's and one of the shader's", "cube.sample(s[0], " AT ").x * 2 - cube.sample(edge, " AT ").x", TEXEL},
    {"a sampler shared with a depth cube", "cube.sample(s[2], " AT ", level(0)).x + uint(depth.sample(s[2], float3(1), level(0)) * 8)", TEXEL " + 4"},
    {"a sampler shared with a 2D texture", "cube.sample(s[0], " AT ", level(0)).x + uint(flat.sample(s[0], float2(0.5), level(0)).x)", TEXEL " + 5"},
    {"the second cube of an array", "cubes[1].sample(s[2], " AT ", level(0)).x", TEXEL},
    {"a picked cube", "cubes[one].sample(edge, " AT ", level(0)).x", TEXEL},
    {"a picked cube with two samplers of the shader", "cubes[one].sample(edge, " AT ", level(0)).x * 2 - cubes[one].sample(around, " AT ").x", TEXEL},
    {"a picked cube beside another one", "cubes[one].sample(around, " AT ").x * 3 - cubes[(one + 1) % 2].sample(edge, " AT ").x - cube.sample(outside, " AT ").x", TEXEL},
    {"picked samplers with a border", "cube.sample(s[0], " AT ", level(0)).x + uint(line.sample(s[one], float(i & 7) / 8 + 2).x)", TEXEL},
    {"a sampler that repeats", "cube.sample(s[2], " AT ", level(0)).x + uint(line.sample(s[2], (float(i & 7) + 0.5) / 8 + 2).x)", TEXEL " + 1 + (i & 7)"},
};
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\nconstexpr sampler edge(mip_filter::nearest), around(address::repeat), outside(address::clamp_to_zero);\n"
    "static float3 towards(uint face, float2 at) {\n    const float u = at.x * 2 - 1, v = at.y * 2 - 1;\n"
    "    return face == 0 ? float3(1, -v, -u) : face == 1 ? float3(-1, -v, u) : face == 2 ? float3(u, 1, v) : float3(u, -1, -v);\n}\n"
    "struct Out { float4 p [[position]]; float size [[point_size]]; };\n"
    "vertex Out whole(uint i [[vertex_id]]) { return {float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1), 1}; }\nfragment float4 white() { return 1; }\n"
    "#define TEXTURES texture2d<float> flat [[texture(3)]], texture1d<float> line [[texture(5)]], texturecube<uint> cube [[texture(9)]], \\\n"
    "    array<texturecube<uint>, 2> cubes [[texture(11)]], depthcube<float> depth [[texture(14)]], array<sampler, 3> s [[sampler(1)]], \\\n"
    "    constant uint &one [[buffer(1)]], device uint2 *out [[buffer(0)]]\n#define RESULT uint2(%s, %s)\n"
    "vertex Out inVertex(uint i [[vertex_id]], TEXTURES) { out[i] = RESULT; return {float4(0, 0, 0, 1), 1}; }\n"
    "fragment float4 inFragment(float4 at [[position]], TEXTURES) { const uint i = uint(at.y) * 8 + uint(at.x); out[i] = RESULT; return 1; }\n"
    "kernel void inKernel(uint i [[thread_position_in_grid]], TEXTURES) { out[i] = RESULT; }\n";

static id<MTLTexture> newTexture(id<MTLBlitCommandEncoder> blit, MTLTextureType type, MTLPixelFormat format, NSUInteger width, NSUInteger height, id<MTLBuffer> rows) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = type, d.pixelFormat = format, d.width = width, d.height = height, d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [blit.device newTextureWithDescriptor:d];
    for (NSUInteger face = 0; face < (type == MTLTextureTypeCube ? kFaces : 1); face++)
        [blit copyFromBuffer:rows sourceOffset:face * kSide * kRow sourceBytesPerRow:kRow sourceBytesPerImage:height * kRow sourceSize:MTLSizeMake(width, height, 1)
                   toTexture:texture destinationSlice:face destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    return texture;
}
static NSDictionary<NSNumber *, id<MTLTexture>> *newTextures(id<MTLCommandQueue> queue) {
    id<MTLBuffer> texels = [queue.device newBufferWithLength:kFaces * kSide * kRow options:MTLResourceStorageModeShared];
    id<MTLBuffer> numbers = [queue.device newBufferWithLength:kSide * kRow options:MTLResourceStorageModeShared];
    id<MTLBuffer> halves = [queue.device newBufferWithLength:kFaces * kSide * kRow options:MTLResourceStorageModeShared];
    for (int i = 0; i < kFaces * kSide * kSide; i++) ((uint32_t *)texels.contents)[i / kSide * (kRow / 4) + i % kSide] = kValue + i;
    for (int i = 0; i < kFaces * kSide * kRow / 4; i++) ((float *)halves.contents)[i] = 0.5;
    for (int i = 0; i < kColumns; i++) ((float *)numbers.contents)[i] = 1 + i;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    id<MTLTexture> cube = newTexture(blit, MTLTextureTypeCube, MTLPixelFormatR32Uint, kSide, kSide, texels);
    NSDictionary *textures = @{@(kCube): cube, @(kCubes): cube, @(kCubes + 1): cube,
        @(kFlat): newTexture(blit, MTLTextureType2D, MTLPixelFormatR32Float, kColumns, 1, numbers),
        @(kLine): newTexture(blit, MTLTextureType1D, MTLPixelFormatR32Float, kColumns, 1, numbers),
        @(kDepth): newTexture(blit, MTLTextureTypeCube, MTLPixelFormatDepth32Float, kSide, kSide, halves)};
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    return textures;
}
static id<MTLSamplerState> newSampler(id<MTLDevice> device, MTLSamplerAddressMode mode) {
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    d.sAddressMode = d.tAddressMode = d.rAddressMode = mode, d.mipFilter = MTLSamplerMipFilterNearest;
    return [device newSamplerStateWithDescriptor:d];
}

typedef enum { kVertex, kFragment, kKernel, kStages } Stage;
static const char *const kStageNames[] = {"vertex", "fragment", "kernel"};
static NSString *faultOf(id<MTLCommandQueue> queue, NSDictionary<NSNumber *, id<MTLTexture>> *textures, NSArray<id<MTLSamplerState>> *samplers, Way way, Stage stage) {
    id<MTLDevice> device = queue.device;
    NSError *error = nil;
    static const uint32_t kOne = 1;  // the shader compiler doesn't know it
    id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingFormat:kSource, way.body, way.expected] options:nil error:&error];
    if (!library) return [NSString stringWithFormat:@"%s: %@", way.name, error.localizedDescription];
    id<MTLBuffer> out = [device newBufferWithLength:kThreads * 8 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    if (stage == kKernel) {
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:&error];
        if (!pipeline) return [NSString stringWithFormat:@"%s: %@", way.name, error.localizedDescription];
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        for (NSNumber *slot in textures) [e setTexture:textures[slot] atIndex:slot.unsignedIntegerValue];
        for (NSUInteger k = 0; k < samplers.count; k++) [e setSamplerState:samplers[k] atIndex:1 + k];
        [e setBuffer:out offset:0 atIndex:0];
        [e setBytes:&kOne length:sizeof kOne atIndex:1];
        [e dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [e endEncoding];
    } else {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:stage == kVertex ? @"inVertex" : @"whole"];
        d.fragmentFunction = [library newFunctionWithName:stage == kVertex ? @"white" : @"inFragment"];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:d error:&error];
        if (!pipeline) return [NSString stringWithFormat:@"%s: %@", way.name, error.localizedDescription];
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kColumns height:kThreads / kColumns mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:pipeline];
        for (NSNumber *slot in textures) {
            if (stage == kVertex) [e setVertexTexture:textures[slot] atIndex:slot.unsignedIntegerValue];
            else [e setFragmentTexture:textures[slot] atIndex:slot.unsignedIntegerValue];
        }
        for (NSUInteger k = 0; k < samplers.count; k++) {
            if (stage == kVertex) [e setVertexSamplerState:samplers[k] atIndex:1 + k];
            else [e setFragmentSamplerState:samplers[k] atIndex:1 + k];
        }
        if (stage == kVertex) [e setVertexBuffer:out offset:0 atIndex:0], [e setVertexBytes:&kOne length:sizeof kOne atIndex:1];
        else [e setFragmentBuffer:out offset:0 atIndex:0], [e setFragmentBytes:&kOne length:sizeof kOne atIndex:1];
        [e drawPrimitives:stage == kVertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:stage == kVertex ? kThreads : 3];
        [e endEncoding];
    }
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.error) return [NSString stringWithFormat:@"%s: %@", way.name, commands.error.localizedDescription];
    const uint32_t *values = out.contents;
    uint32_t wrong = 0, first = 0;
    for (uint32_t i = kThreads; i-- > 0;) if (!values[i * 2 + 1] || values[i * 2] != values[i * 2 + 1]) wrong++, first = i;
    return wrong ? [NSString stringWithFormat:@"%s, %s: %u of %u, first %u: %u, not %u", kStageNames[stage], way.name, wrong, kThreads, first, values[first * 2], values[first * 2 + 1]] : nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i143-intel-shared-samplers-of-integer-cubes";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        NSDictionary<NSNumber *, id<MTLTexture>> *textures = newTextures(queue);
        NSArray<id<MTLSamplerState>> *samplers = @[newSampler(device, MTLSamplerAddressModeClampToEdge), newSampler(device, MTLSamplerAddressModeClampToZero),
                                                   newSampler(device, MTLSamplerAddressModeRepeat)];
        const unsigned count = sizeof kWays / sizeof *kWays * kStages;
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        for (unsigned k = 0; k < count; k++) {
            NSString *fault = faultOf(queue, textures, samplers, kWays[k / kStages], (Stage)(k % kStages));
            if (fault) [faults addObject:fault];
            if (fault && getenv("SHOW")) printf("%s\n", fault.UTF8String);
        }
        if (faults.count) return FAIL(bug, "%s: %lu of %u shaders wrong, first %s", device.name.UTF8String, (unsigned long)faults.count, count, faults[0].UTF8String);
        return PASS(bug, "%s: %u shaders got every texel and every border", device.name.UTF8String, count);
    }
}
