// i124-intel-vertex-buffer-textures: a vertex function that writes to a buffer texture (texture_buffer) didn't compile: the compiler's back end
// refuses such writes there, though not those to other textures. Fix: IntelTextureAtomics, INTEL_VERTEX_BUFFER_WRITE_FIX.
// Checks: texels far apart in buffer textures of several formats, written, read and written, and next to a question for the texture's size, in a
// kernel, a vertex and a fragment function. The rest of the buffer must stay as it was. Argument: GPU name.
#import "stages.h"

static const char *const bug = "i124-intel-vertex-buffer-textures";
enum { kWidth = 100000, kStride = 389, kUntouched = 0x5a };  // wider than any 1D texture can be
typedef struct { const char *name, *type; MTLPixelFormat format; int lanes, laneBytes; BOOL reads; } Kind;
static const Kind kKinds[] = {
    {"R32Uint", "uint", MTLPixelFormatR32Uint, 1, 4, NO},      {"RGBA32Uint", "uint", MTLPixelFormatRGBA32Uint, 4, 4, NO},
    {"R32Sint", "int", MTLPixelFormatR32Sint, 1, 4, NO},       {"RGBA16Uint", "ushort", MTLPixelFormatRGBA16Uint, 4, 2, NO},
    {"R8Uint", "ushort", MTLPixelFormatR8Uint, 1, 1, NO},      {"R32Float", "float", MTLPixelFormatR32Float, 1, 4, NO},
    {"RGBA32Float", "float", MTLPixelFormatRGBA32Float, 4, 4, NO}, {"RGBA8Unorm", "half", MTLPixelFormatRGBA8Unorm, 4, 1, NO},
    {"R32Uint", "uint", MTLPixelFormatR32Uint, 1, 4, YES},     {"R32Float", "float", MTLPixelFormatR32Float, 1, 4, YES},
};

static uint32_t number(uint32_t i, int lane) { return (i * 7 + (uint32_t)lane * 31) % 251; }
static NSString *source(Kind kind) {
    const BOOL isUnorm = kind.format == MTLPixelFormatRGBA8Unorm;
    NSString *value = [NSString stringWithFormat:@"vec<%s, 4>((uint4(i * 7) + uint4(0, 31, 62, 93)) %% 251)%s", kind.type, isUnorm ? " / 255.0h" : ""];
    NSString *work = [NSString stringWithFormat:@"typedef device const uint *IN;\nstatic void work(uint i, IN in, device ulong *out, "
        "texture_buffer<%s, access::%s> t, sampler, sampler) { uint k = i * %d; t.write(%@%s, k); out[i] = t.get_width(); }\n",
        kind.type, kind.reads ? "read_write" : "write", kStride, value, kind.reads ? " + t.read(k)" : ""];
    return inEveryStageWith(work, [NSString stringWithFormat:@"texture_buffer<%s, access::%s>", kind.type, kind.reads ? "read_write" : "write"]);
}

static double laneAt(const uint8_t *texel, Kind kind, int lane) {
    const uint8_t *at = texel + lane * kind.laneBytes;
    if (kind.laneBytes == 1) return *at;
    if (kind.laneBytes == 2) return *(const uint16_t *)at;
    return !strcmp(kind.type, "float") ? *(const float *)at : *(const int32_t *)at;
}
static void fill(uint8_t *texels, Kind kind) {
    const size_t size = (size_t)(kind.lanes * kind.laneBytes);
    memset(texels, kUntouched, kWidth * size);
    for (uint32_t i = 0; kind.reads && i < kItems; i++) {
        const float asFloat = 1000 + i;
        const uint32_t whole = 1000 + i;
        memcpy(texels + i * kStride * size, !strcmp(kind.type, "float") ? (const void *)&asFloat : &whole, 4);
    }
}
static NSString *faultIn(const uint8_t *texels, Kind kind) {
    const size_t size = (size_t)(kind.lanes * kind.laneBytes);
    for (uint32_t k = 0; k < kWidth; k++) {
        const uint8_t *texel = texels + k * size;
        const uint32_t i = k / kStride;
        if (k % kStride || i >= kItems) {
            for (size_t b = 0; b < size; b++) if (texel[b] != kUntouched) return [NSString stringWithFormat:@"texel %u changed, though nothing was written to it", k];
            continue;
        }
        for (int lane = 0; lane < kind.lanes; lane++) {
            const double want = number(i, lane) + (kind.reads ? 1000 + i : 0), got = laneAt(texel, kind, lane);
            if (got != want) return [NSString stringWithFormat:@"texel %u, lane %d is %g, want %g", k, lane, got, want];
        }
    }
    return nil;
}
static NSString *fault(id<MTLCommandQueue> queue, Kind kind, Stage stage) {
    NSError *error = nil;
    id<MTLLibrary> library = [queue.device newLibraryWithSource:source(kind) options:nil error:&error];
    id pipeline = library ? stagePipeline(library, stage, &error) : nil;
    if (!pipeline) return error.localizedDescription;
    const NSUInteger row = kWidth * (NSUInteger)(kind.lanes * kind.laneBytes), aligned = (row + 255) & ~(NSUInteger)255;
    id<MTLBuffer> texels = [queue.device newBufferWithLength:aligned options:0], in = [queue.device newBufferWithLength:4 options:0], out = [queue.device newBufferWithLength:kItems * 8 options:0];
    fill(texels.contents, kind);
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:kind.format width:kWidth resourceOptions:0
                                                                                    usage:MTLTextureUsageShaderWrite | (kind.reads ? MTLTextureUsageShaderRead : 0)];
    id<MTLTexture> texture = [texels newTextureWithDescriptor:d offset:0 bytesPerRow:aligned];
    if (!texture) return @"no such texture";
    if (!runStageWith(queue, pipeline, stage, in, out, @[texture], nil)) return @"the GPU failed";
    for (uint32_t i = 0; i < kItems; i++) {
        const uint64_t width = ((const uint64_t *)out.contents)[i];
        if (width != kWidth) return [NSString stringWithFormat:@"the texture says it is %llu wide, want %d", width, kWidth];
    }
    return faultIn(texels.contents, kind);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        int shaders = 0;
        for (size_t k = 0; k < sizeof(kKinds) / sizeof(*kKinds); k++)
            for (Stage stage = 0; stage < kStages; stage++, shaders++) @autoreleasepool {
                NSString *what = fault(queue, kKinds[k], stage);
                if (what) return FAIL(bug, "%s: %s, %s in a %s: %s", dev.name.UTF8String, kKinds[k].name, kKinds[k].reads ? "read and written" : "written",
                                      kStageNames[stage], what.UTF8String);
            }
        return PASS(bug, "%s: %d shaders write to buffer textures", dev.name.UTF8String, shaders);
    }
}
