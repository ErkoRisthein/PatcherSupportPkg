// s139-intel-later-cube-kernels: with plain OCLP 3.0.0 too, kernels on Ivy Bridge and Haswell read and wrote the first cube of a texture through views that start at a
// later one: the driver makes a 2D array of the cube for each dispatch and leaves the start out.
// Fix: such kernels get a 2D-array view of the same faces (IvyBridgeCubeViews.m), or the start is put back (HaswellCubeViews.m).
// Checks: a kernel that copies all faces of a cube or cube array view into another one, both starting at each of the first three cubes, of one level or of
// several: what it wrote, that nothing else was written, and the sizes it was told; in between a kernel that samples the same view, without binding it
// again. Then the same with the view it reads in an argument buffer.
// Argument: GPU name (default: Intel).
#import "repro.h"

static const char *const bug = "s139-intel-later-cube-kernels";
static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "constant float3 directions[] = {{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}};\n"
    "constexpr sampler nearest(filter::nearest, mip_filter::nearest);\n"
    "struct Cubes { texturecube<float, access::read> one [[id(0)]]; texturecube_array<float, access::read> several [[id(1)]]; };\n"
    "#define COPY(FACE, TO, SIZES) to.write(from.read(uint2(at.xy), FACE, level) + 0.5, uint2(at.xy), TO, level);\\\n"
    "    if (all(at == 0)) { sizes[0] = from.get_width(level); sizes[1] = from.get_num_mip_levels(); sizes[2] = SIZES; }\n"
    "#define PLACE constant uint &level [[buffer(0)]], device uint *sizes [[buffer(1)]], uint3 at [[thread_position_in_grid]]\n"
    "#define FACE at.z % 6, at.z / 6\n"
    "kernel void copyOne(texturecube<float, access::read> from [[texture(3)]], texturecube<float, access::write> to [[texture(5)]], PLACE) { COPY(at.z, at.z, 1) }\n"
    "kernel void copySeveral(texturecube_array<float, access::read> from [[texture(3)]], texturecube_array<float, access::write> to [[texture(5)]], PLACE) {\n"
    "    COPY(FACE, FACE, from.get_array_size())\n}\n"
    "kernel void copyOneReferred(constant Cubes &cubes [[buffer(2)]], texturecube<float, access::write> to [[texture(5)]], PLACE) {\n"
    "    texturecube<float, access::read> from = cubes.one;\n    COPY(at.z, at.z, 1)\n}\n"
    "kernel void copySeveralReferred(constant Cubes &cubes [[buffer(2)]], texturecube_array<float, access::write> to [[texture(5)]], PLACE) {\n"
    "    texturecube_array<float, access::read> from = cubes.several;\n    COPY(FACE, FACE, from.get_array_size())\n}\n"
    "kernel void sampleOne(texturecube<float> from [[texture(3)]], device float *sampled [[buffer(1)]], uint face [[thread_position_in_grid]]) {\n"
    "    sampled[face] = from.sample(nearest, directions[face], level(0)).x;\n}\n"
    "kernel void sampleSeveral(texturecube_array<float> from [[texture(3)]], device float *sampled [[buffer(1)]], uint face [[thread_position_in_grid]]) {\n"
    "    sampled[face] = from.sample(nearest, directions[face % 6], face / 6, level(0)).x;\n}\n";
enum { kSide = 8, kFaces = 6, kLayers = 5 * kFaces, kLevels = 2, kFrom = 3, kTo = 5, kSizesAt = 256 };

typedef struct { MTLTextureType type; NSUInteger firstRead, firstWritten, level; BOOL isReferred; } Case;
static NSUInteger layersOf(const Case *c) { return c->type == MTLTextureTypeCube ? kFaces : 2 * kFaces; }
static NSUInteger sideAt(NSUInteger level) { return (NSUInteger)kSide >> level; }
static float texel(NSUInteger level, NSUInteger layer, NSUInteger x, NSUInteger y) { return (float)(1 + 10000 * level + 100 * layer + y * kSide + x); }

static id<MTLTexture> filledArray(id<MTLDevice> device) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = MTLTextureType2DArray, d.pixelFormat = MTLPixelFormatR32Float, d.width = d.height = kSide, d.arrayLength = kLayers;
    d.mipmapLevelCount = kLevels, d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, d.storageMode = MTLStorageModeManaged;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    for (NSUInteger level = 0; level < kLevels; level++)
        for (NSUInteger layer = 0; layer < kLayers; layer++) {
            float texels[kSide * kSide];
            const NSUInteger side = sideAt(level);
            for (NSUInteger i = 0; i < side * side; i++) texels[i] = texel(level, layer, i % side, i / side);
            [texture replaceRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:level slice:layer withBytes:texels bytesPerRow:side * 4 bytesPerImage:0];
        }
    return texture;
}
static id<MTLTexture> viewOf(id<MTLTexture> array, const Case *c, NSUInteger first) {
    return [array newTextureViewWithPixelFormat:array.pixelFormat textureType:c->type levels:NSMakeRange(c->level, kLevels - c->level)
                                         slices:NSMakeRange(first, layersOf(c))];
}
static id<MTLComputePipelineState> pipelineOf(id<MTLLibrary> library, NSString *kind, const Case *c) {
    NSString *name = [NSString stringWithFormat:@"%@%@%@", kind, c->type == MTLTextureTypeCube ? @"One" : @"Several",
                                                c->isReferred && [kind isEqual:@"copy"] ? @"Referred" : @""];
    NSError *error = nil;
    id<MTLComputePipelineState> pipeline = [library.device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:&error];
    if (!pipeline) printf("%s: %s\n", name.UTF8String, error.localizedDescription.UTF8String);
    return pipeline;
}

// The kernel's level is the view's last one, so that views of several levels are also read and written beyond their first
static BOOL run(id<MTLCommandQueue> queue, id<MTLLibrary> library, const Case *c, id<MTLTexture> from, id<MTLTexture> to, id<MTLBuffer> told) {
    const uint32_t level = (uint32_t)(kLevels - 1 - c->level);
    const NSUInteger side = sideAt(kLevels - 1), layers = layersOf(c);
    id<MTLTexture> read = viewOf(from, c, c->firstRead), written = viewOf(to, c, c->firstWritten);
    id<MTLComputePipelineState> copy = pipelineOf(library, @"copy", c), sample = pipelineOf(library, @"sample", c);
    if (!copy || !sample) return NO;
    id<MTLCommandBuffer> commandBuffer = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
    [encoder setTexture:read atIndex:kFrom];
    [encoder setTexture:written atIndex:kTo];
    [encoder setBytes:&level length:sizeof level atIndex:0];
    [encoder setBuffer:told offset:0 atIndex:1];
    if (c->isReferred) {
        id<MTLArgumentEncoder> arguments = [[library newFunctionWithName:@"copyOneReferred"] newArgumentEncoderWithBufferIndex:2];
        id<MTLBuffer> cubes = [queue.device newBufferWithLength:arguments.encodedLength options:MTLResourceStorageModeShared];
        [arguments setArgumentBuffer:cubes offset:0];
        [arguments setTexture:read atIndex:c->type == MTLTextureTypeCube ? 0 : 1];
        [encoder setBuffer:cubes offset:0 atIndex:2];
        [encoder useResource:read usage:MTLResourceUsageRead];
    }
    [encoder setComputePipelineState:sample];
    [encoder dispatchThreads:MTLSizeMake(layers, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [encoder setComputePipelineState:copy];
    [encoder setBufferOffset:kSizesAt atIndex:1];
    [encoder dispatchThreads:MTLSizeMake(side, side, layers) threadsPerThreadgroup:MTLSizeMake(side, side, 1)];
    [encoder setComputePipelineState:sample];
    [encoder setBufferOffset:2 * kSizesAt atIndex:1];
    [encoder dispatchThreads:MTLSizeMake(layers, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
    [blit synchronizeResource:to];
    [blit endEncoding];
    return reproRun(commandBuffer);
}

static unsigned wrongTexels(const Case *c, id<MTLTexture> to) {
    unsigned wrong = 0;
    for (NSUInteger level = 0; level < kLevels; level++)
        for (NSUInteger layer = 0; layer < kLayers; layer++) {
            float texels[kSide * kSide];
            const NSUInteger side = sideAt(level);
            const BOOL isWritten = level == kLevels - 1 && layer >= c->firstWritten && layer < c->firstWritten + layersOf(c);
            [to getBytes:texels bytesPerRow:side * 4 bytesPerImage:0 fromRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:level slice:layer];
            for (NSUInteger i = 0; i < side * side; i++) {
                const NSUInteger x = i % side, y = i / side;
                const float wanted = isWritten ? texel(level, layer - c->firstWritten + c->firstRead, x, y) + 0.5f : texel(level, layer, x, y);
                wrong += texels[i] != wanted;
            }
        }
    return wrong;
}
static unsigned wrongAnswers(const Case *c, const uint8_t *told) {
    const uint32_t *sizes = (const uint32_t *)(told + kSizesAt);
    unsigned wrong = (sizes[0] != sideAt(kLevels - 1)) + (sizes[1] != kLevels - c->level) + (sizes[2] != layersOf(c) / kFaces);
    for (int k = 0; k < 2; k++)
        for (NSUInteger face = 0; face < layersOf(c); face++) {
            const float sampled = ((const float *)(told + 2 * k * kSizesAt))[face], first = texel(c->level, c->firstRead + face, 0, 0);
            wrong += sampled < first || sampled >= first + kSide * kSide;
        }
    return wrong;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "Intel");
    if (!device) return SKIP(bug, "no such GPU");
    const char *name = device.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLTexture> from = filledArray(device);
    const MTLTextureType types[] = {MTLTextureTypeCube, MTLTextureTypeCubeArray};
    unsigned cases = 0;
    for (int isReferred = 0; isReferred < 2; isReferred++) {
        unsigned wrongCases = 0, texels = 0, answers = 0;
        for (int type = 0; type < 2; type++)
            for (NSUInteger k = 0; k < 3 * 3 * kLevels; k++) { @autoreleasepool {
                const Case c = {types[type], k % 3 * kFaces, k / 3 % 3 * kFaces, k / 9, isReferred};
                id<MTLTexture> to = filledArray(device);
                id<MTLBuffer> told = [device newBufferWithLength:3 * kSizesAt options:MTLResourceStorageModeShared];
                if (!run(queue, library, &c, from, to, told)) return FAIL(bug, "%s: a kernel didn't run", name);
                const unsigned wrong = wrongTexels(&c, to), wrongAnswer = wrongAnswers(&c, told.contents);
                if ((wrong || wrongAnswer) && getenv("VERBOSE"))
                    printf("  %s, from layer %lu to %lu, level %lu%s: %u texels, %u answers wrong\n", type ? "cube array" : "cube", c.firstRead, c.firstWritten,
                           c.level, isReferred ? ", argument buffer" : "", wrong, wrongAnswer);
                cases++, wrongCases += wrong || wrongAnswer, texels += wrong, answers += wrongAnswer;
            } }
        if (wrongCases)
            return FAIL(bug, "%s: %u of %u cases wrong%s: %u texels, %u sizes or samples", name, wrongCases, 3 * 3 * kLevels * 2,
                        isReferred ? " with an argument buffer" : "", texels, answers);
    }
    return PASS(bug, "%s: all %u copies between cubes went where they should", name, cases);
} }
