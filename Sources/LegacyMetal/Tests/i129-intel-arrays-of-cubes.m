// i129-intel-arrays-of-cubes: with plain OCLP 3.0.0 too, kernels on Ivy Bridge and Haswell read other texels than asked for from an element of an array of cube
// textures (array<texturecube<float>, 3>), and their writes to one got lost. The compiler plugin declares a cube that a kernel reads or writes as a 2D
// array, but not such an element.
// Fix: IntelAdapter, cubeReads / cubeArrayReads (INTEL_CUBE_READ_FIX=0 turns them off) and writesToArraysOfCubes (INTEL_CUBE_ARRAY_WRITE_FIX=0).
// Checks: kernels that read all texels of cubes, cube arrays, whole-number cubes and depth cubes from an array of three, at an index that is known and at
// one that isn't, at the first level and at another, and sample the same ones; kernels that write such an array of two, of which nothing else may
// change; and the sizes of the elements.
// Argument: GPU name (default: Intel).
#import "repro.h"

static const char *const bug = "i129-intel-arrays-of-cubes";
static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "constexpr sampler nearest(filter::nearest, mip_filter::nearest);\n"
    "constant float3 directions[] = {{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}};\n"
    "struct Place { uint level, faces; };\n"  // faces: of one element
    "#define ONE face\n#define SEVERAL face % 6, face / 6\n"
    "#define KERNEL kernel void\n"
    "#define PARAMETERS constant Place &place [[buffer(0)]], device float *read [[buffer(1)]], device float *sampled [[buffer(2)]],\\\n"
    "    device uint *sizes [[buffer(3)]], uint3 at [[thread_position_in_grid]], uint3 grid [[threads_per_grid]]\n"
    "#define BODY(VALUE, WHERE, SAMPLE, COUNT)\\\n"
    "    const uint face = at.z % place.faces, element = at.z / place.faces, i = (at.z * grid.y + at.y) * grid.x + at.x;\\\n"
    "    read[2 * i] = float(cubes[element].read(at.xy, WHERE, place.level) VALUE);\\\n"
    "    read[2 * i + 1] = element == 1 ? float(cubes[1].read(at.xy, WHERE, place.level) VALUE) : -1;\\\n"
    "    if (all(at.xy == 0)) { sampled[at.z] = float(SAMPLE VALUE); sizes[2 * element] = cubes[element].get_width(place.level); sizes[2 * element + 1] = COUNT; }\n"
    "#define DIRECTION directions[face % 6]\n"
    "KERNEL readCubes(array<texturecube<float>, 3> cubes [[texture(4)]], PARAMETERS) {\n"
    "    BODY(.x, ONE, cubes[element].sample(nearest, DIRECTION, level(0)), 1)\n}\n"
    "KERNEL readIntegers(array<texturecube<uint>, 3> cubes [[texture(4)]], PARAMETERS) {\n"
    "    BODY(.x, ONE, cubes[element].sample(nearest, DIRECTION, level(0)), 1)\n}\n"
    "KERNEL readDepth(array<depthcube<float>, 3> cubes [[texture(4)]], PARAMETERS) {\n"
    "    BODY(, ONE, cubes[element].sample(nearest, DIRECTION, level(0)), 1)\n}\n"
    "KERNEL readCubeArrays(array<texturecube_array<float>, 3> cubes [[texture(4)]], PARAMETERS) {\n"
    "    BODY(.x, SEVERAL, cubes[element].sample(nearest, DIRECTION, face / 6, level(0)), cubes[element].get_array_size())\n}\n"
    "#define WRITE(WHERE, COUNT) const uint face = at.z % place.faces, element = at.z / place.faces;\\\n"
    "    if (at.x % 2) cubes[1 - element].write(float4(at.z * 100 + at.y * 8 + at.x), uint2(at.xy), WHERE, place.level);\\\n"
    "    else if (element) cubes[0].write(float4(at.z * 100 + at.y * 8 + at.x), uint2(at.xy), WHERE, place.level);\\\n"
    "    else cubes[1].write(float4(at.z * 100 + at.y * 8 + at.x), uint2(at.xy), WHERE, place.level);\\\n"
    "    if (all(at.xy == 0)) { sizes[2 * element] = cubes[element].get_width(place.level); sizes[2 * element + 1] = COUNT; }\n"
    "KERNEL writeCubes(array<texturecube<float, access::write>, 2> cubes [[texture(4)]], PARAMETERS) { WRITE(ONE, 1) }\n"
    "KERNEL writeCubeArrays(array<texturecube_array<float, access::write>, 2> cubes [[texture(4)]], PARAMETERS) { WRITE(SEVERAL, cubes[element].get_array_size()) }\n";
enum { kSide = 8, kFaces = 6, kLevels = 2, kMostElements = 3, kLayers = 2 * kFaces * kMostElements, kFirstTexture = 4 };
typedef struct { uint32_t level, faces; } Place;
typedef struct { NSString *kernel; MTLPixelFormat format; BOOL isArray, isWriting; } Case;

static NSUInteger sideAt(NSUInteger level) { return (NSUInteger)kSide >> level; }
static float texel(const Case *c, NSUInteger level, NSUInteger layer, NSUInteger i) {
    const float value = (float)(1 + 5000 * level + 100 * layer + i);
    return c->format == MTLPixelFormatDepth32Float ? value / 16384 : value;
}
static id<MTLTexture> layersOf(id<MTLDevice> device, const Case *c) {  // all elements are views of one texture, so that a write can miss
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = MTLTextureType2DArray, d.pixelFormat = c->format, d.width = d.height = kSide, d.mipmapLevelCount = kLevels, d.arrayLength = kLayers;
    d.usage = MTLTextureUsageShaderRead | (c->isWriting ? MTLTextureUsageShaderWrite : 0), d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}
typedef void (^Copy)(NSUInteger level, NSUInteger layer, NSUInteger offset);
static void eachLayer(Copy copy) {
    for (NSUInteger level = 0; level < kLevels; level++)
        for (NSUInteger layer = 0; layer < kLayers; layer++) copy(level, layer, (level * kLayers + layer) * kSide * kSide * 4);
}
static id<MTLBuffer> run(id<MTLCommandQueue> queue, id<MTLComputePipelineState> pipeline, const Case *c, Place place, id<MTLBuffer> told) {
    id<MTLDevice> device = queue.device;
    const NSUInteger elements = c->isWriting ? 2 : kMostElements, side = sideAt(place.level), bytes = kLevels * kLayers * kSide * kSide * 4;
    id<MTLBuffer> before = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared], after = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLTexture> layers = layersOf(device, c);
    id<MTLCommandBuffer> commandBuffer = [queue commandBuffer];
    id<MTLBlitCommandEncoder> upload = [commandBuffer blitCommandEncoder];
    eachLayer(^(NSUInteger level, NSUInteger layer, NSUInteger offset) {
        const NSUInteger width = sideAt(level);
        for (NSUInteger i = 0; i < width * width; i++) {
            const float value = texel(c, level, layer, i);
            if (c->format == MTLPixelFormatR32Uint) ((uint32_t *)((char *)before.contents + offset))[i] = (uint32_t)value;
            else ((float *)((char *)before.contents + offset))[i] = value;
        }
        [upload copyFromBuffer:before sourceOffset:offset sourceBytesPerRow:width * 4 sourceBytesPerImage:width * width * 4 sourceSize:MTLSizeMake(width, width, 1)
                     toTexture:layers destinationSlice:layer destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, 0)];
    });
    [upload endEncoding];
    id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    for (NSUInteger element = 0; element < elements; element++)
        [encoder setTexture:[layers newTextureViewWithPixelFormat:c->format textureType:c->isArray ? MTLTextureTypeCubeArray : MTLTextureTypeCube
                                                           levels:NSMakeRange(0, kLevels) slices:NSMakeRange(element * place.faces, place.faces)]
                    atIndex:kFirstTexture + element];
    [encoder setBytes:&place length:sizeof place atIndex:0];
    for (NSUInteger i = 0; i < 3; i++) [encoder setBuffer:told offset:i * told.length / 4 atIndex:1 + i];
    [encoder dispatchThreads:MTLSizeMake(side, side, elements * place.faces) threadsPerThreadgroup:MTLSizeMake(side, side, 1)];
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> download = [commandBuffer blitCommandEncoder];
    eachLayer(^(NSUInteger level, NSUInteger layer, NSUInteger offset) {
        const NSUInteger width = sideAt(level);
        [download copyFromTexture:layers sourceSlice:layer sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(width, width, 1)
                         toBuffer:after destinationOffset:offset destinationBytesPerRow:width * 4 destinationBytesPerImage:width * width * 4];
    });
    [download endEncoding];
    return reproRun(commandBuffer) ? after : nil;
}

typedef struct { unsigned texels, samples, sizes; } Wrong;
static Wrong compare(const Case *c, Place place, id<MTLBuffer> told, id<MTLBuffer> after) {
    Wrong wrong = {0, 0, 0};
    const NSUInteger elements = c->isWriting ? 2 : kMostElements, side = sideAt(place.level), part = told.length / 4;
    const float *read = told.contents, *sampled = (const float *)((const char *)told.contents + part);
    const uint32_t *sizes = (const uint32_t *)((const char *)told.contents + 2 * part);
    for (NSUInteger element = 0; element < elements; element++)
        wrong.sizes += (sizes[2 * element] != side) + (sizes[2 * element + 1] != place.faces / kFaces);
    for (NSUInteger level = 0; c->isWriting && level < kLevels; level++)
        for (NSUInteger layer = 0; layer < kLayers; layer++) {
            const float *found = (const float *)after.contents + (level * kLayers + layer) * kSide * kSide;
            const BOOL isWritten = level == place.level && layer < 2 * place.faces;
            const NSUInteger from = (layer + place.faces) % (2 * place.faces), width = sideAt(level);  // the other element's threads wrote it
            for (NSUInteger i = 0; i < width * width; i++) wrong.texels += found[i] != (isWritten ? (float)(from * 100 + i / width * 8 + i % width) : texel(c, level, layer, i));
        }
    for (NSUInteger layer = 0; !c->isWriting && layer < elements * place.faces; layer++) {
        for (NSUInteger i = 0; i < side * side; i++) {
            const float wanted = texel(c, place.level, layer, i), *found = &read[2 * (layer * side * side + i)];
            wrong.texels += (found[0] != wanted) + (found[1] != (layer / place.faces == 1 ? wanted : -1));
        }
        wrong.samples += sampled[layer] < texel(c, 0, layer, 0) || sampled[layer] > texel(c, 0, layer, kSide * kSide - 1);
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
    const Case cases[] = {
        {@"readCubes", MTLPixelFormatR32Float, NO, NO}, {@"readIntegers", MTLPixelFormatR32Uint, NO, NO}, {@"readDepth", MTLPixelFormatDepth32Float, NO, NO},
        {@"readCubeArrays", MTLPixelFormatR32Float, YES, NO}, {@"writeCubes", MTLPixelFormatR32Float, NO, YES}, {@"writeCubeArrays", MTLPixelFormatR32Float, YES, YES},
    };
    NSMutableString *failures = [NSMutableString string];
    for (size_t k = 0; k < sizeof cases / sizeof *cases; k++) {
        const Case *c = &cases[k];
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:[library newFunctionWithName:c->kernel] error:&error];
        if (!pipeline) return FAIL(bug, "%s: %s: %s", name, c->kernel.UTF8String, error.localizedDescription.UTF8String);
        for (uint32_t level = 0; level < kLevels; level++) {
            const Place place = {level, c->isArray ? 2 * kFaces : kFaces};
            id<MTLBuffer> told = [device newBufferWithLength:4 * 2 * kLayers * kSide * kSide * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> after = run(queue, pipeline, c, place, told);
            if (!after) return FAIL(bug, "%s: %s didn't run", name, c->kernel.UTF8String);
            const Wrong wrong = compare(c, place, told, after);
            if (wrong.texels || wrong.samples || wrong.sizes)
                [failures appendFormat:@"%@%@ at level %u: %u texels, %u samples, %u sizes", failures.length ? @"; " : @"", c->kernel, level, wrong.texels, wrong.samples, wrong.sizes];
        }
    }
    if (failures.length) return FAIL(bug, "%s: wrong in %s", name, failures.UTF8String);
    return PASS(bug, "%s: kernels read, sampled and wrote the right texels of all elements", name);
} }
