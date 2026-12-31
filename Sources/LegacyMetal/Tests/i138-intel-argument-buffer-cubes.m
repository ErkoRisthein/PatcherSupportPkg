// i138-intel-argument-buffer-cubes: with plain OCLP 3.0.0 too, a kernel on Haswell that read() a cube texture through an argument buffer got 0, or the
// app's own texture with the same index: the compiler plugin declares such a cube a second time, as a 2D array, and leaves out that it comes from an
// argument buffer. Sampling was right. Fix: IntelAdapter, markFlatCubesOfArgumentBuffers (INTEL_ARGUMENT_CUBE_FIX=0 turns it off).
// Checks: cubes, cube arrays, whole-number cubes and depth cubes, as an argument buffer's first member and as its second; only read, read and sampled, and
// asked for their size; beside a texture of the app with that index that is read, sampled or missing.
// Argument: GPU name (default: Intel).
#import "repro.h"

static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "constant float3 directions[] = {{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}};\n"
    "constexpr sampler nearest(filter::nearest);\n"
    "#define PLACE device float *out [[buffer(1)]], uint3 at [[thread_position_in_grid]]\n"
    "#define PUT(value) out[(at.z * 8 + at.y) * 8 + at.x] = float(value);\n"
    "#define KIND(name, Cube, READ, SAMPLE) \\\n"
    "  struct First_##name { Cube t; }; struct Second_##name { texture2d<float> other; Cube t; }; \\\n"
    "  kernel void name##_first(constant First_##name &c [[buffer(0)]], PLACE) { PUT(READ(c.t)) } \\\n"
    "  kernel void name##_second(constant Second_##name &c [[buffer(0)]], PLACE) { PUT(READ(c.t)) } \\\n"
    "  kernel void name##_sampled(constant First_##name &c [[buffer(0)]], PLACE) { PUT(c.t.get_width() == 8 && SAMPLE(c.t) + 100 >= READ(c.t) ? READ(c.t) : -1) } \\\n"
    "  kernel void name##_besideRead(constant First_##name &c [[buffer(0)]], Cube own [[texture(0)]], PLACE) { PUT(READ(c.t) + READ(own)) } \\\n"
    "  kernel void name##_besideSampled(constant First_##name &c [[buffer(0)]], Cube own [[texture(0)]], PLACE) { PUT(SAMPLE(own) > 0 ? READ(c.t) : -1) }\n"
    "#define READ_CUBE(t) t.read(at.xy, at.z).x\n"
    "#define READ_ARRAY(t) t.read(at.xy, at.z % 6, at.z / 6).x\n"
    "#define READ_DEPTH(t) t.read(at.xy, at.z)\n"
    "#define SAMPLE_CUBE(t) t.sample(nearest, directions[at.z], level(0)).x\n"
    "#define SAMPLE_ARRAY(t) t.sample(nearest, directions[at.z % 6], at.z / 6, level(0)).x\n"
    "#define SAMPLE_DEPTH(t) t.sample(nearest, directions[at.z], level(0))\n"
    "KIND(cube, texturecube<float>, READ_CUBE, SAMPLE_CUBE)\nKIND(array, texturecube_array<float>, READ_ARRAY, SAMPLE_ARRAY)\n"
    "KIND(integer, texturecube<uint>, READ_CUBE, SAMPLE_CUBE)\nKIND(depth, depthcube<float>, READ_DEPTH, SAMPLE_DEPTH)\n";
enum { kSide = 8, kTexels = kSide * kSide, kFaces = 6, kCubes = 2 };
typedef struct { NSString *name; MTLPixelFormat format; MTLTextureType type; } Kind;

static float texel(const Kind *kind, NSUInteger layer, NSUInteger i, float more) {
    const float value = (float)(1 + 100 * layer + i) + more;
    return kind->format == MTLPixelFormatDepth32Float ? value / 16384 : value;
}
static NSUInteger layersOf(const Kind *kind) { return kind->type == MTLTextureTypeCubeArray ? kCubes * kFaces : kFaces; }
static id<MTLTexture> filled(id<MTLCommandQueue> queue, const Kind *kind, float more) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = kind->type, d.pixelFormat = kind->format, d.width = d.height = kSide, d.arrayLength = layersOf(kind) / kFaces;
    d.usage = MTLTextureUsageShaderRead, d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [queue.device newTextureWithDescriptor:d];
    id<MTLBuffer> texels = [queue.device newBufferWithLength:layersOf(kind) * kTexels * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commandBuffer = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
    for (NSUInteger layer = 0; layer < layersOf(kind); layer++) {
        for (NSUInteger i = 0; i < kTexels; i++) {
            void *to = (char *)texels.contents + (layer * kTexels + i) * 4;
            if (kind->format == MTLPixelFormatR32Uint) *(uint32_t *)to = (uint32_t)texel(kind, layer, i, more);
            else *(float *)to = texel(kind, layer, i, more);
        }
        [blit copyFromBuffer:texels sourceOffset:layer * kTexels * 4 sourceBytesPerRow:kSide * 4 sourceBytesPerImage:kTexels * 4 sourceSize:MTLSizeMake(kSide, kSide, 1)
                   toTexture:texture destinationSlice:layer destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
    [blit endEncoding];
    return reproRun(commandBuffer) ? texture : nil;
}

static NSString *whatIsWrong(id<MTLCommandQueue> queue, id<MTLLibrary> library, const Kind *kind, NSString *way) {
    enum { kOwnIsMore = 20000 };
    id<MTLDevice> device = queue.device;
    id<MTLFunction> function = [library newFunctionWithName:[NSString stringWithFormat:@"%@_%@", kind->name, way]];
    NSError *error = nil;
    id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function error:&error];
    if (!pipeline) return error.localizedDescription;
    id<MTLTexture> referred = filled(queue, kind, 0), own = [way hasPrefix:@"beside"] ? filled(queue, kind, kOwnIsMore) : nil;
    id<MTLBuffer> out = [device newBufferWithLength:layersOf(kind) * kTexels * 4 options:MTLResourceStorageModeShared];
    id<MTLArgumentEncoder> arguments = [function newArgumentEncoderWithBufferIndex:0];
    id<MTLBuffer> argumentBuffer = [device newBufferWithLength:arguments.encodedLength options:MTLResourceStorageModeShared];
    [arguments setArgumentBuffer:argumentBuffer offset:0];
    [arguments setTexture:referred atIndex:[way isEqual:@"second"] ? 1 : 0];
    id<MTLCommandBuffer> commandBuffer = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:argumentBuffer offset:0 atIndex:0];
    [encoder setBuffer:out offset:0 atIndex:1];
    if (own) [encoder setTexture:own atIndex:0];
    [encoder useResource:referred usage:MTLResourceUsageRead | MTLResourceUsageSample];
    [encoder dispatchThreads:MTLSizeMake(kSide, kSide, layersOf(kind)) threadsPerThreadgroup:MTLSizeMake(kSide, kSide, 1)];
    [encoder endEncoding];
    if (!reproRun(commandBuffer)) return @"the kernel didn't run";
    const BOOL isSum = [way isEqual:@"besideRead"];
    unsigned wrong = 0;
    for (NSUInteger k = 0; k < layersOf(kind) * kTexels; k++) {
        const float wanted = texel(kind, k / kTexels, k % kTexels, 0) + (isSum ? texel(kind, k / kTexels, k % kTexels, kOwnIsMore) : 0);
        wrong += fabsf(((const float *)out.contents)[k] - wanted) > wanted * 1e-6f;
    }
    return wrong ? [NSString stringWithFormat:@"%u of %lu texels, the first is %g", wrong, layersOf(kind) * kTexels, *(const float *)out.contents] : nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "i138-intel-argument-buffer-cubes";
    id<MTLDevice> device = reproDevice(argc, argv, "Intel");
    if (!device) return SKIP(bug, "no such GPU");
    const char *name = device.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [device newCommandQueue];
    const Kind kinds[] = {{@"cube", MTLPixelFormatR32Float, MTLTextureTypeCube}, {@"array", MTLPixelFormatR32Float, MTLTextureTypeCubeArray},
                          {@"integer", MTLPixelFormatR32Uint, MTLTextureTypeCube}, {@"depth", MTLPixelFormatDepth32Float, MTLTextureTypeCube}};
    NSMutableArray<NSString *> *wrong = [NSMutableArray array];
    int ways = 0;
    for (size_t k = 0; k < sizeof kinds / sizeof *kinds; k++)
        for (NSString *way in @[@"first", @"second", @"sampled", @"besideRead", @"besideSampled"]) { @autoreleasepool {
            NSString *what = whatIsWrong(queue, library, &kinds[k], way);
            if (what) [wrong addObject:[NSString stringWithFormat:@"%@ %@: %@", kinds[k].name, way, what]];
            ways++;
        } }
    if (wrong.count) return FAIL(bug, "%s: %lu of %d ways wrong: %s", name, wrong.count, ways, [wrong componentsJoinedByString:@"; "].UTF8String);
    return PASS(bug, "%s: %d ways to read cubes from argument buffers right", name, ways);
} }
