// i139-intel-flags-beside-picks: on Ivy Bridge, a kernel that picks a texture or a sampler with a variable and compares numbers read from wrong places in some
// threads (24-27, 48-51 and 60-63 of 64). iCBE saves the flag register around a pick, and moved comparisons of the upper lanes past the save.
// Checks: reads whose coordinates comparisons decide, beside picked textures and samplers. Fix: IntelTextureAtomics (noteRegisters; INTEL_FLAG_COPY_FIX=0).
// Argument: GPU name.
#import "repro.h"

enum { kThreads = 64, kSide = 4, kFaces = 6, kLayers = 3, kTextures = 3 };
static const uint32_t kOne = 1;  // the shader compiler doesn't know it
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "#define ARGUMENTS uint i [[thread_position_in_grid]], device uint *out [[buffer(0)]], constant uint &one [[buffer(1)]], texture2d_array<uint> layers [[texture(0)]]\n"
    "#define TEXTURES ARGUMENTS, array<texturecube<uint>, 3> cubes [[texture(1)]], array<texture2d<uint>, 3> t [[texture(4)]]\n"
    "#define SAMPLERS ARGUMENTS, array<sampler, 3> s [[sampler(0)]], texture2d<float> f [[texture(7)]]\n"
    "static uint2 spot(uint i) { return uint2(i % 4, (i / 4 + 1) % 4); }\n"
    "static uint faceOf(uint x) { return x - (x >= 30 ? 30 : x >= 24 ? 24 : x >= 18 ? 18 : x >= 12 ? 12 : x >= 6 ? 6 : 0); }\n"
    "static uint2 swapped(uint2 p, uint h) { return uint2(h == 0 ? p.y : p.x, h == 0 ? p.x : p.y); }\n"
    "#define LAYERS for (uint n = 0; n < 3; n++) r = r * 7 + layers.read(spot(i), i / 2 % 3).x;\n"
    "#define KERNEL(name, arguments, ...) kernel void name(arguments) { const uint x = i / 2; uint r = 0; __VA_ARGS__ out[i] = r; }\n"
    "KERNEL(cubePicked, TEXTURES, r = cubes[(one + 1) % 3].read(spot(i), x % 6).x; LAYERS)\n"
    "KERNEL(cubeFixed, TEXTURES, r = cubes[2].read(spot(i), x % 6).x; LAYERS)\n"
    "KERNEL(cubePickedCompared, TEXTURES, r = cubes[(one + 1) % 3].read(spot(i), faceOf(x)).x; LAYERS)\n"
    "KERNEL(cubeFixedCompared, TEXTURES, r = cubes[2].read(spot(i), faceOf(x)).x; LAYERS)\n"
    "KERNEL(flatPicked, TEXTURES, r = t[(one + 1) % 3].read(swapped(spot(i), x % 6 >> 1)).x; LAYERS)\n"
    "KERNEL(flatPickedCompared, TEXTURES, r = t[(one + 1) % 3].read(swapped(spot(i), faceOf(x) >> 1)).x; LAYERS)\n"
    "KERNEL(flatTwice, TEXTURES, const uint2 p = swapped(spot(i), x % 6 >> 1); r = t[(one + 1) % 3].read(p).x; r = r * 7 + t[(one + 2) % 3].read(p).x; LAYERS)\n"
    "KERNEL(samplerPicked, SAMPLERS, const uint h = x % 6 >> 1; r = uint(f.sample(s[(one + 1) % 3], float2(h == 0 ? 1.5 : 0.5, h == 1 ? 1.5 : 0.5), level(0)).x * 8); LAYERS)\n";

static uint32_t indexOfSpot(uint32_t i) { return i % 4 + (i / 4 + 1) % 4 * kSide; }
static uint32_t faceTexel(uint32_t cube, uint32_t face, uint32_t place) { return 1000 * (cube + 1) + 16 * face + place; }
static uint32_t flatTexel(uint32_t texture, uint32_t place) { return 5000 + 100 * texture + place; }
static uint32_t layerTexel(uint32_t layer, uint32_t place) { return 700 + 16 * layer + place; }
static uint32_t swappedPlace(uint32_t i, uint32_t h) {
    const uint32_t x = i % 4, y = (i / 4 + 1) % 4;
    return h == 0 ? y + x * kSide : x + y * kSide;
}
static uint32_t withLayers(uint32_t i, uint32_t r) {
    for (int n = 0; n < 3; n++) r = r * 7 + layerTexel(i / 2 % 3, indexOfSpot(i));
    return r;
}
static uint32_t cube(uint32_t i) { return withLayers(i, faceTexel(2, i / 2 % 6, indexOfSpot(i))); }
static uint32_t flat(uint32_t i) { return withLayers(i, flatTexel(2, swappedPlace(i, i / 2 % 6 >> 1))); }
static uint32_t flatTwice(uint32_t i) {
    const uint32_t place = swappedPlace(i, i / 2 % 6 >> 1);
    return withLayers(i, flatTexel(2, place) * 7 + flatTexel(0, place));
}
static uint32_t sampled(uint32_t i) { return withLayers(i, i / 2 % 6 >> 1 == 2 ? 8 : 0); }  // outside of the texture this sampler gives zero
typedef struct { const char *name; uint32_t (*expected)(uint32_t); } Way;
static const Way kWays[] = {{"cubePicked", cube}, {"cubeFixed", cube}, {"cubePickedCompared", cube}, {"cubeFixedCompared", cube},
                            {"flatPicked", flat}, {"flatPickedCompared", flat}, {"flatTwice", flatTwice}, {"samplerPicked", sampled}};

static id<MTLTexture> textureOf(id<MTLDevice> device, MTLTextureType type, uint32_t slices, uint32_t (^texel)(uint32_t slice, uint32_t place)) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = type, d.pixelFormat = MTLPixelFormatR32Uint, d.width = d.height = kSide, d.storageMode = MTLStorageModeManaged;
    if (type == MTLTextureType2DArray) d.arrayLength = slices;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    for (uint32_t slice = 0; slice < slices; slice++) {
        uint32_t texels[kSide * kSide];
        for (uint32_t place = 0; place < kSide * kSide; place++) texels[place] = texel(slice, place);
        [texture replaceRegion:MTLRegionMake2D(0, 0, kSide, kSide) mipmapLevel:0 slice:slice withBytes:texels bytesPerRow:kSide * 4 bytesPerImage:0];
    }
    return texture;
}
static void bindResources(id<MTLDevice> device, id<MTLComputeCommandEncoder> e, BOOL cubes) {
    [e setTexture:textureOf(device, MTLTextureType2DArray, kLayers, ^(uint32_t slice, uint32_t place) { return layerTexel(slice, place); }) atIndex:0];
    for (uint32_t k = 0; k < kTextures; k++) {
        if (cubes) [e setTexture:textureOf(device, MTLTextureTypeCube, kFaces, ^(uint32_t slice, uint32_t place) { return faceTexel(k, slice, place); }) atIndex:1 + k];
        [e setTexture:textureOf(device, MTLTextureType2D, 1, ^(uint32_t slice, uint32_t place) { return flatTexel(k, place); }) atIndex:4 + k];
        MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];
        s.sAddressMode = s.tAddressMode = k == 1 ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeClampToZero;
        [e setSamplerState:[device newSamplerStateWithDescriptor:s] atIndex:k];
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:1 height:1 mipmapped:NO];
    d.storageMode = MTLStorageModeManaged;
    id<MTLTexture> one = [device newTextureWithDescriptor:d];
    const float texel = 1;
    [one replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&texel bytesPerRow:4];
    [e setTexture:one atIndex:7];
}
static NSString *faultOf(id<MTLDevice> device, id<MTLLibrary> library, Way way) {
    NSError *error = nil;
    id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@(way.name)] error:&error];
    if (!pipeline) return [NSString stringWithFormat:@"%s doesn't build: %@", way.name, error.localizedDescription];
    id<MTLBuffer> out = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
    [e setComputePipelineState:pipeline];
    [e setBuffer:out offset:0 atIndex:0];
    [e setBytes:&kOne length:sizeof kOne atIndex:1];
    bindResources(device, e, way.expected != sampled);  // beside an integer cube, a sampler that clamps to zero clamps to the edge
    [e dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(kThreads, 1, 1)];
    [e endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    const uint32_t *values = out.contents;
    uint32_t wrong = 0;
    for (uint32_t i = 0; i < kThreads; i++) wrong += values[i] != way.expected(i);
    return wrong ? [NSString stringWithFormat:@"%s (%u of %u)", way.name, wrong, kThreads] : nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i139-intel-flags-beside-picks";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
        const unsigned count = sizeof kWays / sizeof *kWays;
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        for (unsigned k = 0; k < count; k++) {
            NSString *fault = faultOf(device, library, kWays[k]);
            if (fault) [faults addObject:fault];
        }
        if (faults.count) return FAIL(bug, "%s: %lu of %u kernels wrong: %s", device.name.UTF8String, faults.count, count, [faults componentsJoinedByString:@", "].UTF8String);
        return PASS(bug, "%s: %u kernels that compare beside a picked texture or sampler right", device.name.UTF8String, count);
    }
}
