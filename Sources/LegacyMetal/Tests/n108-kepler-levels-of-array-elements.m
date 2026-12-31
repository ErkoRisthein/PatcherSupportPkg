// n108-kepler-levels-of-array-elements: n89's and n91's faults, writes at a level above 0 that went to level 0 and reads of read_write textures that
// don't know the format, stayed for elements of arrays of textures (array<texture2d<float, access::write>, 3>) and for textures that a condition picks.
// Fix: GeForceAIRCompat NVAIR_TEXTURE_LEVELS and LegacyMetalCompat, item 116.
// Checks in kernels and a fragment function: every texel of every level of 2D, 2D array, 3D and cube textures in arrays, at a place that is known and at
// one that differs per thread, of arrays passed by value or copied, of textures picked by conditions, and of elements with different numbers of levels, where a level that an element
// doesn't have isn't written; and read_write arrays whose elements have different formats; all with the textures at three places, up to the last index, 127.
// Argument: GPU name (default: NVIDIA).
#import "repro.h"

static const char *const kBug = "n108-kepler-levels-of-array-elements";
enum { kSide = 16, kMostLevels = 5, kElements = 3 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "static float4 value(uint e, uint l, uint3 p) { return float4(10000 * (e + 1) + 1000 * (l + 1) + 100 * p.z + 16 * p.y + p.x); }\n"
    "#define EACH_LEVEL for (uint l = 0; l < 5; l++) if (all(p.xy < (16u >> l)))\n"
    "#define KERNEL(NAME, ...) kernel void NAME(__VA_ARGS__, uint3 p [[thread_position_in_grid]], constant uint &two [[buffer(3)]])\n"
    // threads: 16 x 16 x (elements * layers); the element is the thread's z / layers, by way of a number the compiler doesn't know
    "KERNEL(flatPicked, array<texture2d<float, access::write>, 3> t [[texture(2)]]) { const uint e = p.z / two * 2 + p.z % two; EACH_LEVEL t[e].write(value(e, l, uint3(p.xy, 0)), p.xy, l); }\n"
    "KERNEL(flatFixed, array<texture2d<float, access::write>, 3> t [[texture(2)]]) {\n"
    "    EACH_LEVEL { if (p.z == 0) t[0].write(value(0, l, uint3(p.xy, 0)), p.xy, l); else if (p.z == 1) t[1].write(value(1, l, uint3(p.xy, 0)), p.xy, l); else t[2].write(value(2, l, uint3(p.xy, 0)), p.xy, l); } }\n"
    "KERNEL(flatChosen, texture2d<float, access::write> a [[texture(2)]], texture2d<float, access::write> b [[texture(3)]], texture2d<float, access::write> c [[texture(4)]]) {\n"
    "    const texture2d<float, access::write> t = p.z == 0 ? a : p.z == 1 ? b : c; EACH_LEVEL t.write(value(p.z, l, uint3(p.xy, 0)), p.xy, l); }\n"
    "KERNEL(flatEither, array<texture2d<float, access::write>, 2> t [[texture(2)]], texture2d<float, access::write> c [[texture(4)]]) {\n"
    "    const texture2d<float, access::write> u = p.z < two ? t[p.z % two] : c; EACH_LEVEL u.write(value(p.z, l, uint3(p.xy, 0)), p.xy, l); }\n"
    "KERNEL(flatLoop, array<texture2d<float, access::write>, 3> t [[texture(2)]]) {\n"
    "    texture2d<float, access::write> u = t[p.z % two]; if (p.z / two) u = t[p.z]; for (uint n = 0; n < 2; n++) { EACH_LEVEL u.write(value(p.z, l, uint3(p.xy, 0)), p.xy, l); u = t[p.z]; } }\n"
    "KERNEL(flatRotated, array<texture2d<float, access::write>, 3> t [[texture(2)]]) { texture2d<float, access::write> u = t[0], v = t[1], w = t[two]; for (uint n = 0; n < 5; n++) { const uint e = n % 3; const uint3 q = p; if (q.z == e) { EACH_LEVEL u.write(value(p.z, l, uint3(p.xy, 0)), p.xy, l); } texture2d<float, access::write> x = u; u = v; v = w; w = x; } }\n"
    "KERNEL(flatNonuniform, array<texture2d<float, access::write>, 3> t [[texture(2)]]) { const uint e = (p.x + p.y + p.z) % 3; const uint3 q = p; EACH_LEVEL t[e].write(value(e, l, uint3(q.xy, 0)), p.xy, l); }\n"
    "KERNEL(turnChosen, texture2d<float, access::read_write> a [[texture(2)]], texture2d<float, access::read_write> b [[texture(3)]], texture2d<float, access::read_write> c [[texture(4)]]) { const texture2d<float, access::read_write> t = p.z == 0 ? a : p.z == 1 ? b : c; for (uint l = 0; l < t.get_num_mip_levels(); l++) if (all(p.xy < (16u >> l))) t.write(1 - t.read(p.xy, l), p.xy, l); }\n"
    "KERNEL(turnFixed, array<texture2d<float, access::read_write>, 3> t [[texture(2)]]) { if (all(p.xy < 16)) { if (p.z == 0) t[0].write(1 - t[0].read(p.xy), p.xy); else if (p.z == 1) t[1].write(1 - t[1].read(p.xy), p.xy); else t[2].write(1 - t[2].read(p.xy), p.xy); } }\n"
    "KERNEL(turnMixed, array<texture2d<float, access::read_write>, 2> t [[texture(2)]], texture2d<float, access::read_write> c [[texture(4)]]) { for (uint l = 0; l < 5; l++) { if (p.z < 2) { if (l < t[p.z].get_num_mip_levels() && all(p.xy < (16u >> l))) t[p.z].write(1 - t[p.z].read(p.xy, l), p.xy, l); } else if (all(p.xy < (16u >> l))) c.write(1 - c.read(p.xy, l), p.xy, l); } }\n"
    "KERNEL(layersPicked, array<texture2d_array<float, access::write>, 3> t [[texture(2)]]) { const uint e = p.z / 3, z = p.z % 3; EACH_LEVEL t[e].write(value(e, l, uint3(p.xy, z)), p.xy, z, l); }\n"
    "KERNEL(cubesPicked, array<texturecube<float, access::write>, 3> t [[texture(2)]]) { const uint e = p.z / 6, z = p.z % 6; EACH_LEVEL t[e].write(value(e, l, uint3(p.xy, z)), p.xy, z, l); }\n"
    "KERNEL(deepPicked, array<texture3d<float, access::write>, 3> t [[texture(2)]]) { const uint e = p.z / 16, z = p.z % 16; EACH_LEVEL if (z < (16u >> l)) t[e].write(value(e, l, uint3(p.xy, z)), uint3(p.xy, z), l); }\n"
    "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"
    "fragment void flatDrawn(array<texture2d<float, access::write>, 3> t [[texture(2)]], constant uint &two [[buffer(3)]], float4 at [[position]]) {\n"
    "    const uint3 p = uint3(at.x, uint(at.y) % 16, uint(at.y) / 16); const uint e = p.z / two * 2 + p.z % two; EACH_LEVEL t[e].write(value(e, l, uint3(p.xy, 0)), p.xy, l); }\n"
    // by value, or copied into a variable
    "typedef array<texture2d<float, access::write>, 3> Flat;\n"
    "typedef array<texture2d<float, access::read_write>, 3> Turned;\n"
    "static void writeAll(Flat t, uint e, uint3 p) { EACH_LEVEL t[e].write(value(e, l, uint3(p.xy, 0)), p.xy, l); }\n"
    "static void turnAll(Turned t, uint e, uint3 p) { for (uint l = 0; l < t[e].get_num_mip_levels(); l++) if (all(p.xy < (16u >> l))) t[e].write(1 - t[e].read(p.xy, l), p.xy, l); }\n"
    "KERNEL(flatByValue, Flat t [[texture(2)]]) { writeAll(t, p.z / two * 2 + p.z % two, p); }\n"
    "KERNEL(flatCopied, Flat u [[texture(2)]]) { const Flat t = u; const uint e = p.z / two * 2 + p.z % two; EACH_LEVEL t[e].write(value(e, l, uint3(p.xy, 0)), p.xy, l); }\n"
    "KERNEL(turnByValue, Turned t [[texture(2)]]) { turnAll(t, p.z / two * 2 + p.z % two, p); }\n"
    "fragment void flatByValueDrawn(Flat t [[texture(2)]], constant uint &two [[buffer(3)]], float4 at [[position]]) {\n"
    "    const uint3 p = uint3(at.x, uint(at.y) % 16, uint(at.y) / 16); writeAll(t, p.z / two * 2 + p.z % two, p); }\n"
    // 1 - what's there, at each level
    "KERNEL(turnPicked, array<texture2d<float, access::read_write>, 3> t [[texture(2)]]) {\n"
    "    const uint e = p.z / two * 2 + p.z % two; for (uint l = 0; l < t[e].get_num_mip_levels(); l++) if (all(p.xy < (16u >> l))) t[e].write(1 - t[e].read(p.xy, l), p.xy, l); }\n"
    "KERNEL(turnFirst, array<texture2d<float, access::read_write>, 3> t [[texture(2)]]) { const uint e = p.z / two * 2 + p.z % two; if (all(p.xy < 16)) t[e].write(1 - t[e].read(p.xy), p.xy); }\n";

typedef struct { NSString *name; MTLTextureType type; NSUInteger layers; } Case;
static NSUInteger depthOf(id<MTLTexture> t, NSUInteger level) { return t.textureType == MTLTextureType3D ? MAX(t.depth >> level, 1u) : 1; }
static NSUInteger slicesOf(id<MTLTexture> t) { return t.textureType == MTLTextureTypeCube ? 6 : t.arrayLength; }
static NSUInteger texelBytes(MTLPixelFormat f) { return f == MTLPixelFormatRGBA32Float ? 16 : f == MTLPixelFormatRGBA16Float ? 8 : 4; }
// between a buffer and all levels and slices of a texture; the buffer has 16 x 16 x 16 texels of 16 bytes for each level
static void copyAll(id<MTLBlitCommandEncoder> be, id<MTLTexture> t, id<MTLBuffer> buffer, BOOL up) {
    for (NSUInteger l = 0; l < t.mipmapLevelCount; l++)
        for (NSUInteger s = 0; s < slicesOf(t); s++) {
            const NSUInteger row = 256, image = row * kSide, at = (l * kSide + s) * image;
            const MTLSize size = MTLSizeMake(t.width >> l, t.height >> l, depthOf(t, l));
            if (up) [be copyFromBuffer:buffer sourceOffset:at sourceBytesPerRow:row sourceBytesPerImage:image sourceSize:size toTexture:t destinationSlice:s destinationLevel:l destinationOrigin:MTLOriginMake(0, 0, 0)];
            else [be copyFromTexture:t sourceSlice:s sourceLevel:l sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:size toBuffer:buffer destinationOffset:at destinationBytesPerRow:row destinationBytesPerImage:image];
        }
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(kBug, "no such GPU");
    const char *gpu = dev.name.UTF8String;
    NSError *err = nil;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    const Case cases[] = {
        {@"flatByValue", MTLTextureType2D, 1}, {@"flatCopied", MTLTextureType2D, 1}, {@"turnByValue", MTLTextureType2D, 1}, {@"flatByValueDrawn", MTLTextureType2D, 1},
        {@"flatPicked", MTLTextureType2D, 1}, {@"flatFixed", MTLTextureType2D, 1}, {@"flatChosen", MTLTextureType2D, 1}, {@"flatEither", MTLTextureType2D, 1},
        {@"flatRotated", MTLTextureType2D, 1}, {@"flatNonuniform", MTLTextureType2D, 1}, {@"turnChosen", MTLTextureType2D, 1}, {@"turnMixed", MTLTextureType2D, 1}, {@"flatLoop", MTLTextureType2D, 1}, {@"flatDrawn", MTLTextureType2D, 1},
        {@"layersPicked", MTLTextureType2DArray, 3}, {@"cubesPicked", MTLTextureTypeCube, 6}, {@"deepPicked", MTLTextureType3D, kSide}, {@"turnPicked", MTLTextureType2D, 1}, {@"turnFirst", MTLTextureType2D, 1}, {@"turnFixed", MTLTextureType2D, 1},
    };
    const BOOL readsAllFormats = dev.readWriteTextureSupport >= MTLReadWriteTextureTier2;  // others can only read and write R32 formats in one texture
    const MTLPixelFormat turned[kElements] = {MTLPixelFormatR32Float, readsAllFormats ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatR32Float, readsAllFormats ? MTLPixelFormatRGBA16Float : MTLPixelFormatR32Float};
    const NSUInteger levelsOf[kElements] = {kMostLevels, 3, kMostLevels};
    NSMutableString *failures = [NSMutableString string];
    unsigned checked = 0;
    static const NSUInteger kFirsts[] = {2, 62, 125};  // where the textures are bound: Metal has 128 places, and the fix's table first had 64
    const size_t caseCount = sizeof cases / sizeof *cases;
    id<MTLLibrary> lib = nil;
    for (size_t k = 0; k < caseCount * (sizeof kFirsts / sizeof *kFirsts); k++) {
        const Case c = cases[k % caseCount];
        const NSUInteger firstIndex = kFirsts[k / caseCount];
        if (k % caseCount == 0) {
            NSString *source = kSource;
            for (NSUInteger e = kElements; e-- > 0;)
                source = [source stringByReplacingOccurrencesOfString:[NSString stringWithFormat:@"[[texture(%lu)]]", 2 + e] withString:[NSString stringWithFormat:@"[[texture(%lu)]]", firstIndex + e]];
            lib = [dev newLibraryWithSource:source options:nil error:&err];
            if (!lib) return FAIL(kBug, "%s: %s", gpu, err.localizedDescription.UTF8String);
        }
        const BOOL isTurned = [c.name hasPrefix:@"turn"], isDrawn = [c.name hasSuffix:@"Drawn"];
        id<MTLTexture> textures[kElements];
        id<MTLBuffer> before[kElements], after[kElements];
        for (NSUInteger e = 0; e < kElements; e++) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor new];
            d.textureType = c.type, d.pixelFormat = isTurned ? turned[e] : MTLPixelFormatR32Float, d.width = d.height = kSide, d.mipmapLevelCount = levelsOf[e];
            if (c.type == MTLTextureType3D) d.depth = kSide;
            if (c.type == MTLTextureType2DArray) d.arrayLength = c.layers;
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, d.storageMode = MTLStorageModePrivate;
            textures[e] = [dev newTextureWithDescriptor:d];
            before[e] = [dev newBufferWithLength:kMostLevels * kSide * kSide * 256 options:MTLResourceStorageModeShared];
            after[e] = [dev newBufferWithLength:before[e].length options:MTLResourceStorageModeShared];
            for (NSUInteger i = 0; i < before[e].length / 4; i++) {
                if (d.pixelFormat == MTLPixelFormatRGBA8Unorm) ((uint32_t *)before[e].contents)[i] = (uint32_t)(i * 0x01030507u);
                else if (d.pixelFormat == MTLPixelFormatRGBA16Float) ((uint32_t *)before[e].contents)[i] = 0x38003400;  // 0.25, 0.5
                else ((float *)before[e].contents)[i] = isTurned ? (float)(i % 1024) / 1024 : -1;
            }
        }
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        for (NSUInteger e = 0; e < kElements; e++) copyAll(be, textures[e], before[e], YES);
        [be endEncoding];
        const uint32_t two = 2;
        if (isDrawn) {
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"whole"], pd.fragmentFunction = [lib newFunctionWithName:c.name], pd.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
            id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
            if (!pipeline) return FAIL(kBug, "%s: %s: %s", gpu, c.name.UTF8String, err.localizedDescription.UTF8String);
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:kSide height:kSide * kElements mipmapped:NO];
            d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:d], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:pass];
            [re setRenderPipelineState:pipeline];
            [re setFragmentTextures:textures withRange:NSMakeRange(firstIndex, kElements)];
            [re setFragmentBytes:&two length:4 atIndex:3];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];
        } else {
            id<MTLComputePipelineState> pipeline = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:c.name] error:&err];
            if (!pipeline) return FAIL(kBug, "%s: %s: %s", gpu, c.name.UTF8String, err.localizedDescription.UTF8String);
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:pipeline];
            for (NSUInteger e = 0; e < kElements; e++) [ce setTexture:textures[e] atIndex:firstIndex + e];
            [ce setBytes:&two length:4 atIndex:3];
            [ce dispatchThreads:MTLSizeMake(kSide, kSide, kElements * c.layers) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce endEncoding];
        }
        be = [cb blitCommandEncoder];
        for (NSUInteger e = 0; e < kElements; e++) copyAll(be, textures[e], after[e], NO);
        [be endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.error) return FAIL(kBug, "%s: %s: %s", gpu, c.name.UTF8String, cb.error.localizedDescription.UTF8String);
        unsigned wrong = 0;
        NSString *first = @"";
        for (NSUInteger e = 0; e < kElements; e++)
            for (NSUInteger l = 0; l < levelsOf[e]; l++)
                for (NSUInteger z = 0; z < (c.type == MTLTextureType3D ? c.layers >> l : c.layers); z++)
                    for (NSUInteger y = 0; y < (NSUInteger)kSide >> l; y++)
                        for (NSUInteger x = 0; x < (NSUInteger)kSide >> l; x++) {
                            const NSUInteger size = texelBytes(textures[e].pixelFormat), at = ((l * kSide + z) * kSide + y) * 256 + x * size;
                            const uint8_t *was = (const uint8_t *)before[e].contents + at, *is = (const uint8_t *)after[e].contents + at;
                            BOOL right = YES;
                            if (!isTurned) right = *(const float *)is == (float)(10000 * (e + 1) + 1000 * (l + 1) + 100 * z + 16 * y + x);
                            else if (([c.name isEqualToString:@"turnFirst"] || [c.name isEqualToString:@"turnFixed"]) && l) right = !memcmp(was, is, size);
                            else if (size == 8) right = *(const uint64_t *)is == 0x38003a0038003a00;  // 1 - 0.25, 1 - 0.5
                            else if (textures[e].pixelFormat == MTLPixelFormatR32Float) right = *(const float *)is == 1 - *(const float *)was;
                            else for (NSUInteger n = 0; n < 4; n++) right &= is[n] == 255 - was[n];
                            checked++;
                            if (!right && !wrong++) first = [NSString stringWithFormat:@"element %lu, level %lu at %lu, %lu, %lu: 0x%08x", e, l, x, y, z, *(const uint32_t *)is];
                        }
        if (wrong) [failures appendFormat:@"%@%@ at index %lu: %u texels, first %@", failures.length ? @"; " : @"", c.name, firstIndex, wrong, first];
    }
    if (failures.length) return FAIL(kBug, "%s: wrong in %s", gpu, failures.UTF8String);
    return PASS(kBug, "%s: all %u texels of the levels of array elements and picked textures right", gpu, checked);
} }
