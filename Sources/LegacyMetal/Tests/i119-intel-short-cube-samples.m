// i119-intel-short-cube-samples: in kernels, samples from short and ushort cube textures with a nearest sampler written in the shader returned
// 0 at the corners of each face, and on all of faces with 1x1 or 2x2 texels; 32-bit integers were right. Fix: IntelTextureAtomics,
// INTEL_SHORT_CUBE_FIX. Checks: every texel of every face and level of cubes and cube arrays with 4x4 faces, for short, ushort, int and uint,
// at a given level and at the one its gradients select. Argument: GPU name.
#import "repro.h"

static const char *const bug = "i119-intel-short-cube-samples";
enum { kFaces = 6, kCubes = 2, kSide = 4, kLevels = 3, kSlot = 256, kSlots = kCubes * kFaces * kLevels, kValues = kSlots * kSide * kSide };
typedef struct { const char *type; MTLPixelFormat format; bool isShort; } Kind;
static const Kind kKinds[] = {{"short", MTLPixelFormatRG16Sint, true}, {"ushort", MTLPixelFormatRG16Uint, true}, {"int", MTLPixelFormatRG32Sint, false}, {"uint", MTLPixelFormatRG32Uint, false}};

static NSString *source(const Kind *kind, bool isArray) {
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void k(texture%s<%s> t [[texture(0)]], device int4 *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
        "    constexpr sampler s(filter::nearest, mip_filter::nearest);\n"
        "    uint x = i %% %d, y = i / %d %% %d, slot = i / %d, lod = slot %% %d, face = slot / %d %% %d, cube = slot / %d;\n"
        "    uint size = %d >> lod; if (max(x, y) >= size) { out[i] = -1; return; }\n"
        "    float2 p = (float2(x, y) + 0.5) / size * 2 - 1;\n"
        "    float3 at[] = {{1, -p.y, -p.x}, {-1, -p.y, p.x}, {p.x, 1, p.y}, {p.x, -1, -p.y}, {p.x, -p.y, 1}, {-p.x, -p.y, -1}};\n"
        "    float3 d = at[face], along = float3(face >= 2, face < 2, 0) * 2 / size;\n"
        "    out[i] = int4(int2(t.sample(s, d%s, level(lod)).xy), int2(t.sample(s, d%s, gradientcube(along, float3(0))).xy)); (void)cube;\n}\n",
        reproUniqueComment(), isArray ? "cube_array" : "cube", kind->type, kSide, kSide, kSide, kSide * kSide, kLevels, kLevels, kFaces, kLevels * kFaces, kSide,
        isArray ? ", cube" : "", isArray ? ", cube" : ""];
}

static int32_t valueOf(uint32_t index) { return (int32_t)index + 1; }
static id<MTLTexture> texture(id<MTLCommandQueue> queue, const Kind *kind, bool isArray) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:kind->format size:kSide mipmapped:YES];
    if (isArray) d.textureType = MTLTextureTypeCubeArray, d.arrayLength = kCubes;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> made = [queue.device newTextureWithDescriptor:d];
    id<MTLBuffer> rows = [queue.device newBufferWithLength:kSlots * kSlot * kSide options:0];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (uint32_t slot = 0; slot < (isArray ? kSlots : kSlots / kCubes); slot++) {
        const uint32_t level = slot % kLevels, size = kSide >> level;
        char *start = (char *)rows.contents + slot * kSlot * kSide;
        for (uint32_t i = 0; i < size * size; i++) {
            const int32_t value = valueOf(slot * kSide * kSide + i / size * kSide + i % size);
            for (uint32_t lane = 0; lane < 2; lane++) {
                const int32_t v = lane ? value + 1000 : value;
                if (kind->isShort) ((int16_t *)(start + i / size * kSlot))[i % size * 2 + lane] = (int16_t)v;
                else ((int32_t *)(start + i / size * kSlot))[i % size * 2 + lane] = v;
            }
        }
        [blit copyFromBuffer:rows sourceOffset:slot * kSlot * kSide sourceBytesPerRow:kSlot sourceBytesPerImage:kSlot * size sourceSize:MTLSizeMake(size, size, 1)
                   toTexture:made destinationSlice:slot / kLevels destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
    [blit endEncoding];
    return reproRun(commands) ? made : nil;
}

static NSString *fault(id<MTLCommandQueue> queue, const Kind *kind, bool isArray) {
    NSError *error = nil;
    id<MTLLibrary> library = [queue.device newLibraryWithSource:source(kind, isArray) options:nil error:&error];
    id<MTLComputePipelineState> pipeline = library ? [queue.device newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:&error] : nil;
    if (!pipeline) return error.localizedDescription ?: @"doesn't compile";
    const uint32_t count = isArray ? kValues : kValues / kCubes;
    id<MTLBuffer> out = [queue.device newBufferWithLength:kValues * 16 options:0];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
    [e setComputePipelineState:pipeline];
    [e setTexture:texture(queue, kind, isArray) atIndex:0];
    [e setBuffer:out offset:0 atIndex:0];
    [e dispatchThreadgroups:MTLSizeMake(count / 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
    [e endEncoding];
    if (!reproRun(commands)) return @"the GPU failed";
    uint32_t wrong = 0, first = 0;
    for (uint32_t i = 0; i < count; i++) {
        const int32_t *got = (const int32_t *)out.contents + i * 4, want = valueOf(i);
        if (got[0] == -1 && got[1] == -1) continue;  // no such texel on this level
        if ((got[0] != want || got[1] != want + 1000 || got[2] != want || got[3] != want + 1000) && !wrong++) first = i;
    }
    if (!wrong) return nil;
    const int32_t *got = (const int32_t *)out.contents + first * 4;
    return [NSString stringWithFormat:@"%u texels wrong, first texel (%u, %u) of face %u on level %u: %d and %d by gradients, want %d", wrong, first % kSide, first / kSide % kSide,
            first / (kSide * kSide * kLevels) % kFaces, first / (kSide * kSide) % kLevels, got[0], got[2], valueOf(first)];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        for (const Kind *kind = kKinds; kind < kKinds + sizeof kKinds / sizeof *kKinds; kind++)
            for (int isArray = 0; isArray < 2; isArray++) @autoreleasepool {
                NSString *what = fault(queue, kind, isArray);
                if (what) return FAIL(bug, "%s: texturecube%s<%s>: %s", dev.name.UTF8String, isArray ? "_array" : "", kind->type, what.UTF8String);
            }
        return PASS(bug, "%s: every texel of short, ushort, int and uint cubes and cube arrays", dev.name.UTF8String);
    }
}
