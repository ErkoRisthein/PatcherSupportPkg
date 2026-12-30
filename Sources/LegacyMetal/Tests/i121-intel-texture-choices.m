// i121-intel-texture-choices: a shader may pick one of its textures or samplers with a condition or an index, the same for all threads or not. The
// plugin did so through an index or one condition, but a choice in a choice (a phi of the textures' addresses) ended it. Fix:
// IntelTextureAtomics, INTEL_HANDLE_CHOICE_FIX. Checks: reads and samples from 4 textures through 2 samplers, picked in 10 ways, in a kernel, a
// vertex and a fragment function. Argument: GPU name.
#import "stages.h"

static const char *const bug = "i121-intel-texture-choices";
enum { kTextures = 4, kTexels = 4, kForAll = 7 };  // kForAll: the number that is the same for all threads
typedef struct { const char *body; uint32_t (*picked)(uint32_t v); bool repeats; } Shape;
static uint32_t byBit(uint32_t v) { return v & 1; }
static uint32_t byBitFor3(uint32_t v) { return v & 1 ? 3 : 0; }
static uint32_t byRemainder(uint32_t v) { return v % 3; }
static uint32_t byIndex(uint32_t v) { return v & 3; }
static uint32_t second(uint32_t v) { (void)v; return 1; }
static uint32_t third(uint32_t v) { (void)v; return 2; }
static uint32_t last(uint32_t v) { (void)v; return 3; }
static const Shape kShapes[] = {
    {"texture2d<float> c = v & 1 ? t[1] : t[0]; r = c.read(p).x;", byBit},
    {"texture2d<float> c = all & 1 ? t[1] : t[0]; r = c.read(p).x;", second},
    {"thread texture2d<float> *c = v & 1 ? &t[1] : &t[0]; r = c->read(p).x;", byBit},
    {"texture2d<float> c = t[0]; if (v & 1) c = t[3]; r = c.read(p).x;", byBitFor3},
    {"texture2d<float> c = v % 3 == 0 ? t[0] : v % 3 == 1 ? t[1] : t[2]; r = c.read(p).x;", byRemainder},
    {"r = t[v & 3].read(p).x;", byIndex},
    {"r = t[all & 3].read(p).x;", last},
    {"for (uint n = 0; n < 4; n++) if (n == (v & 3)) r = t[n].read(p).x;", byIndex},
    {"r = t[2].sample(v & 1 ? app : pixels, at, level(0)).x;", third, true},
    {"r = (v & 1 ? t[1] : t[0]).sample(v & 1 ? app : pixels, at, level(0)).x;", byBit, true},
};

static NSString *source(const Shape *shape) {
    NSString *work = [NSString stringWithFormat:@"typedef device const uint *IN;\nstatic void work(uint i, IN in, device ulong *out, array<texture2d<float>, %d> t, sampler app, sampler pixels) {\n"
        "    uint v = in[i], all = in[%d]; uint2 p = uint2(v >> 2, v >> 4) & 3; float2 at = (float2(p) + 0.5) / %d + 1; float r = 0;\n"
        "    %s\n    out[i] = uint(r); (void)all; (void)at;\n}\n", kTextures, kItems, kTexels, shape->body];
    return inEveryStageWith(work, [NSString stringWithFormat:@"array<texture2d<float>, %d>", kTextures]);
}
static uint32_t texel(uint32_t texture, uint32_t x, uint32_t y) { return texture * 100 + y * kTexels + x + 1; }
static uint32_t wanted(const Shape *shape, uint32_t v) {
    const bool isClamped = shape->repeats && (v & 1);  // the coordinates are one texture's width past the texel's: the last one, or the same again
    return texel(shape->picked(v), isClamped ? kTexels - 1 : v >> 2 & 3, isClamped ? kTexels - 1 : v >> 4 & 3);
}

static NSArray<id<MTLTexture>> *textures(id<MTLDevice> dev) {
    NSMutableArray *made = [NSMutableArray array];
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:kTexels height:kTexels mipmapped:NO];
    d.storageMode = MTLStorageModeManaged;
    for (uint32_t n = 0; n < kTextures; n++) {
        float texels[kTexels * kTexels];
        for (uint32_t i = 0; i < kTexels * kTexels; i++) texels[i] = texel(n, i % kTexels, i / kTexels);
        id<MTLTexture> t = [dev newTextureWithDescriptor:d];
        [t replaceRegion:MTLRegionMake2D(0, 0, kTexels, kTexels) mipmapLevel:0 withBytes:texels bytesPerRow:kTexels * 4];
        [made addObject:t];
    }
    return made;
}
static id<MTLSamplerState> samplerWith(id<MTLDevice> dev, MTLSamplerAddressMode mode) {
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    d.sAddressMode = d.tAddressMode = mode;
    return [dev newSamplerStateWithDescriptor:d];
}

static NSString *fault(id<MTLCommandQueue> queue, const Shape *shape, Stage stage) {
    id<MTLDevice> dev = queue.device;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source(shape) options:nil error:&error];
    id pipeline = library ? stagePipeline(library, stage, &error) : nil;
    if (!pipeline) return error.localizedDescription ?: @"doesn't compile";
    id<MTLBuffer> in = [dev newBufferWithLength:(kItems + 1) * 4 options:0], out = [dev newBufferWithLength:kItems * 8 options:0];
    uint32_t *numbers = in.contents;
    for (uint32_t i = 0; i < kItems; i++) numbers[i] = i * 2654435761u >> 11;
    numbers[kItems] = kForAll;
    NSArray *samplers = @[samplerWith(dev, MTLSamplerAddressModeClampToEdge), samplerWith(dev, MTLSamplerAddressModeRepeat)];
    if (!runStageWith(queue, pipeline, stage, in, out, textures(dev), samplers)) return @"the GPU failed";
    const uint64_t *got = out.contents;
    uint32_t wrong = 0, first = 0;
    for (uint32_t i = 0; i < kItems; i++)
        if (got[i] != wanted(shape, numbers[i]) && !wrong++) first = i;
    return wrong ? [NSString stringWithFormat:@"%u of %d wrong, first %llu, want %u", wrong, kItems, got[first], wanted(shape, numbers[first])] : nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        const int shapes = sizeof kShapes / sizeof *kShapes;
        int wrong = 0;
        for (int i = 0; i < shapes; i++)
            for (Stage stage = 0; stage < kStages; stage++) @autoreleasepool {
                NSString *what = fault(queue, kShapes + i, stage);
                if (what) fprintf(stderr, "%s, %s: %s\n", kShapes[i].body, kStageNames[stage], what.UTF8String), wrong++;
            }
        if (wrong) return FAIL(bug, "%s: %d of %d shaders wrong", dev.name.UTF8String, wrong, shapes * kStages);
        return PASS(bug, "%s: %d shaders use the texture and sampler they pick", dev.name.UTF8String, shapes * kStages);
    }
}
