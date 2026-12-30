// i99-intel-cube-reads: read() of a cube texture must return the texel it asks for. The hardware's plain read takes a cube's coordinates for a
// direction; the driver works around it in kernels that only read the cube, not in vertex and fragment functions, which got other texels.
// Checks: cubes of float, half, uint, short and depth formats, three sizes, two levels, every texel of every face; read by a vertex, a
// fragment and a compute function that only reads the texture, and by ones that sample it too; cube arrays the same way, of which vertex and
// fragment functions read the first cube only (i107). With access::read_write, which the plain read has no part in, the fix itself broke
// them; those are checked at level 0 (i118). Argument: GPU name.
#import "repro.h"

typedef struct { const char *name, *type; MTLPixelFormat format; int channels, channelBytes; BOOL isFloat, isDepth; } Kind;
static const Kind kKinds[] = {
    {"RGBA32Float", "float", MTLPixelFormatRGBA32Float, 4, 4, YES, NO}, {"RGBA32Uint", "uint", MTLPixelFormatRGBA32Uint, 4, 4, NO, NO},
    {"RGBA16Sint", "short", MTLPixelFormatRGBA16Sint, 4, 2, NO, NO},    {"R32Float", "half", MTLPixelFormatR32Float, 1, 4, YES, NO},
    {"R8Uint", "ushort", MTLPixelFormatR8Uint, 1, 1, NO, NO},           {"Depth32Float", "float", MTLPixelFormatDepth32Float, 1, 4, YES, YES},
};
enum { kKindCount = sizeof kKinds / sizeof *kKinds, kLevels = 2, kCubes = 3, kRowAlignment = 256 };
static const int kSizes[] = {2, 7, 32};
typedef enum { kVertex, kFragment, kCompute, kStages } Stage;
static const char *const kStageNames[] = {"vertex", "fragment", "compute"};
static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;

typedef enum { kReads, kReadsAndSamples, kReadsAndWrites, kUses } Use;
static const char *const kUseNames[] = {"", " that samples it too", " with access::read_write"};
static int levelsFor(Use use) { return use == kReadsAndWrites ? 1 : kLevels; }
static BOOL isPossible(const Kind *k, Use use) {
    if (use != kReadsAndWrites) return YES;
    const MTLReadWriteTextureTier tier = dev.readWriteTextureSupport;
    return !k->isDepth && (tier == MTLReadWriteTextureTier2 || (tier == MTLReadWriteTextureTier1 && k->format == MTLPixelFormatR32Float));
}

static int valueAt(int x, int y, int face, int level) { return (x + 3 * y + 41 * face + 7 * level + 1) % 125; }  // fits every format

static NSString *source(const Kind *k, BOOL isArray, Use use) {
    NSString *type = [NSString stringWithFormat:@"%s%s<%s%s>", k->isDepth ? "depthcube" : "texturecube", isArray ? "_array" : "", k->type,
                      use == kReadsAndWrites ? ", access::read_write" : ""];
    NSString *layer = isArray ? @", p.layer" : @"", *first = k->isDepth ? @"" : @".x";
    NSString *read = [NSString stringWithFormat:@"int(float(t.read(at, p.face%@, p.level)%@) * %s)", layer, first, k->isDepth ? "125 + 0.5" : "1"];
    NSString *sample = use == kReadsAndSamples ? [NSString stringWithFormat:@" + (p.isNever ? int(t.sample(near, float3(at.x, 1, 2)%@, level(0))%@) : 0)", layer, first] : @"";
    return [NSString stringWithFormat:
        @"#include <metal_stdlib>\nusing namespace metal;\n"
         "constexpr sampler near(filter::nearest);\n"
         "struct Place { uint face, layer, level, size, isNever; };\n"
         "using Cube = %@;\n"
         "static int texel(Cube t, uint2 at, constant Place &p) { return %@%@; }\n"
         "vertex void inVertex(uint i [[vertex_id]], Cube t [[texture(0)]], device int *out [[buffer(0)]], constant Place &p [[buffer(1)]]) {\n"
         "    out[i] = texel(t, uint2(i %% p.size, i / p.size), p);\n"
         "}\n"
         "vertex float4 corner(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
         "fragment void inFragment(float4 at [[position]], Cube t [[texture(0)]], device int *out [[buffer(0)]], constant Place &p [[buffer(1)]]) {\n"
         "    out[uint(at.y) * p.size + uint(at.x)] = texel(t, uint2(at.xy), p);\n"
         "}\n"
         "kernel void inCompute(Cube t [[texture(0)]], device int *out [[buffer(0)]], constant Place &p [[buffer(1)]],\n"
         "                      uint2 at [[thread_position_in_grid]]) { out[at.y * p.size + at.x] = texel(t, at, p); }\n", type, read, sample];
}

static id<MTLTexture> newCubes(const Kind *k, BOOL isArray, Use use, int size, id<MTLCommandBuffer> commands) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:k->format size:size mipmapped:NO];
    d.textureType = isArray ? MTLTextureTypeCubeArray : MTLTextureTypeCube;
    d.arrayLength = isArray ? kCubes : 1;
    d.mipmapLevelCount = kLevels;
    if (use == kReadsAndWrites) d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [dev newTextureWithDescriptor:d];
    id<MTLBlitCommandEncoder> e = [commands blitCommandEncoder];
    int texelBytes = k->channels * k->channelBytes;
    NSUInteger row = (size * texelBytes + kRowAlignment - 1) / kRowAlignment * kRowAlignment;
    for (int level = 0; level < kLevels; level++) for (int slice = 0; slice < 6 * (int)d.arrayLength; slice++) {
        int side = size >> level;
        id<MTLBuffer> bytes = [dev newBufferWithLength:row * side options:MTLResourceStorageModeShared];
        for (int y = 0; y < side; y++) for (int x = 0; x < side; x++) {
            void *texel = (char *)bytes.contents + y * row + x * texelBytes;
            int value = valueAt(x, y, slice, level);
            if (k->isFloat) *(float *)texel = k->isDepth ? value / 125.0f : value;
            else memcpy(texel, &value, k->channelBytes);
        }
        [e copyFromBuffer:bytes sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:row * side sourceSize:MTLSizeMake(side, side, 1)
                toTexture:texture destinationSlice:slice destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
    [e endEncoding];
    return texture;
}

static void encodeRead(id<MTLCommandBuffer> commands, id pipeline, Stage stage, id<MTLTexture> texture, id<MTLBuffer> out, const uint32_t place[5]) {
    uint32_t size = place[3];
    if (stage == kCompute) {
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        [e setTexture:texture atIndex:0];
        [e setBuffer:out offset:0 atIndex:0];
        [e setBytes:place length:5 * sizeof *place atIndex:1];
        [e dispatchThreads:MTLSizeMake(size, size, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        return [e endEncoding];
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:size height:size mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget;
    d.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:d];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    if (stage == kVertex) {
        [e setVertexTexture:texture atIndex:0];
        [e setVertexBuffer:out offset:0 atIndex:0];
        [e setVertexBytes:place length:5 * sizeof *place atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:size * size];
    } else {
        [e setFragmentTexture:texture atIndex:0];
        [e setFragmentBuffer:out offset:0 atIndex:0];
        [e setFragmentBytes:place length:5 * sizeof *place atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [e endEncoding];
}

static id newPipeline(id<MTLLibrary> library, Stage stage, NSError **error) {
    if (stage == kCompute) return [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"inCompute"] error:error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:stage == kVertex ? @"inVertex" : @"corner"];
    if (stage == kFragment) d.fragmentFunction = [library newFunctionWithName:@"inFragment"];
    d.rasterizationEnabled = stage == kFragment;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    return [dev newRenderPipelineStateWithDescriptor:d error:error];
}

static int wrongTexels(const Kind *k, BOOL isArray, Use use, id pipeline, Stage stage, int size, int *all) {  // -1: the GPU failed
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLTexture> texture = newCubes(k, isArray, use, size, commands);
    NSMutableArray<id<MTLBuffer>> *results = [NSMutableArray array];
    for (int level = 0; level < levelsFor(use); level++) for (int slice = 0; slice < (isArray ? 6 * kCubes : 6); slice++) {
        uint32_t side = size >> level;
        [results addObject:[dev newBufferWithLength:side * side * sizeof(int) options:MTLResourceStorageModeShared]];
        encodeRead(commands, pipeline, stage, texture, results.lastObject, (uint32_t[]){slice % 6, slice / 6, level, side, 0});
    }
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.error) return -1;
    int wrong = 0, index = 0;
    for (int level = 0; level < levelsFor(use); level++) for (int slice = 0; slice < (isArray ? 6 * kCubes : 6); slice++) {
        const int *got = results[index++].contents, side = size >> level;
        for (int i = 0; i < side * side; i++) wrong += got[i] != valueAt(i % side, i / side, slice, level), (*all)++;
    }
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "i99-intel-cube-reads";
        dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        queue = [dev newCommandQueue];
        NSString *first = nil;
        int wrongReads = 0, reads = 0;
        for (int kind = 0; kind < kKindCount; kind++) for (int isArray = 0; isArray < 2; isArray++) for (Use use = 0; use < kUses; use++) @autoreleasepool {
            const Kind *k = &kKinds[kind];
            if (!isPossible(k, use)) continue;
            NSError *error = nil;
            id<MTLLibrary> library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source(k, isArray, use)] options:nil error:&error];
            if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
            for (Stage stage = 0; stage < kStages; stage++) {
                id pipeline = newPipeline(library, stage, &error);
                for (int size = 0; size < 3; size++) {
                    int all = 0, wrong = pipeline ? wrongTexels(k, isArray, use, pipeline, stage, kSizes[size], &all) : -1;
                    reads++;
                    if (!wrong) continue;
                    wrongReads++;
                    NSString *what = [NSString stringWithFormat:@"%s cube%s of %d texels in a %s function%s: %@", k->name, isArray ? " array" : "", kSizes[size],
                                      kStageNames[stage], kUseNames[use], !pipeline ? @"doesn't compile" : wrong < 0 ? @"the GPU failed"
                                      : [NSString stringWithFormat:@"%d of %d texels wrong", wrong, all]];
                    if (getenv("SHOW")) printf("%s\n", what.UTF8String);
                    if (!first) first = what;
                }
            }
        }
        if (wrongReads) return FAIL(bug, "%s: %d of %d reads wrong, first %s", dev.name.UTF8String, wrongReads, reads, first.UTF8String);
        return PASS(bug, "%s: all %d reads right", dev.name.UTF8String, reads);
    }
}
