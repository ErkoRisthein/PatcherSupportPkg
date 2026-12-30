// i115-intel-computed-offsets: a sample with a texel offset that isn't a constant crashed Intel's compiler in kernels and vertex functions: a pass
// read the offset as a constant without looking. In fragment functions it was refused. Fix: IntelTextureAtomics,
// INTEL_COMPUTED_OFFSET_FIX. Checks: samples, comparisons and gathers with an offset of each thread's own, from 2D, array and 3D textures at both
// levels, given or picked by the GPU, and between the two for samplers that blend them and samplers that don't, with the shader's and the app's
// samplers and with pixel coordinates, against the CPU. The same with a constant offset, which the GPU ignores where a sampler has pixel coordinates (vertex and fragment functions can't tell that of the app's samplers).
// Argument: GPU name.
#import "stages.h"

static const char *const bug = "i115-intel-computed-offsets";
enum { kWidth = 16, kSlices = 4, kLevels = 2, kRow = 256, kValues = kWidth * kWidth * kSlices * kLevels };
typedef struct { uint32_t at[3], level; int32_t offset[3]; float want, between; } Item;  // want: the texel's value, for depth comparisons
typedef enum { kGiven, kBase, kPicked, kPickedBiased, kBetween } Level;  // picked: by the GPU, so in fragment functions: 1, and 0 with a bias of -1
typedef struct { const char *type, *sample; Level level; bool clamped, isFixed, onlyKernels, isBlended; } Shape;  // isBlended: the sampler blends levels
static const int kFixed[3] = {3, -2, 1};
static const Shape kShapes[] = {
    {"texture2d<float>", "t.sample(s, uv.xy, level(l), o.xy).x"},
    {"texture2d<half>", "t.sample(s, uv.xy, level(l), o.xy).x"},
    {"texture2d<float>", "t.sample(s, uv.xy, gradient2d(float2(1 / size.x, 0), float2(0, 1 / size.y)), o.xy).x"},
    {"texture2d<float>", "t.sample(s, uv.xy, bias(0), o.xy).x", kPicked},
    {"texture2d<half>", "t.sample(app, uv.xy, o.xy).x", kPicked},
    {"texture2d<float>", "t.sample(s, uv.xy, bias(-1), o.xy).x", kPickedBiased},
    {"texture2d<float>", "t.sample(app, uv.xy, level(l), o.xy).x"},
    {"texture2d<float>", "t.sample(smooth, uv.xy, level(l), o.xy).x"},
    {"texture2d<float>", "t.sample(texels, float2(n.xy) + 0.5, level(0), o.xy).x", kBase, .clamped = true},
    {"texture2d<float>", "t.sample(pixels, float2(n.xy) + 0.5, level(0), o.xy).x", kBase, .clamped = true, .onlyKernels = true},
    {"texture2d<uint>", "as_type<float>(t.sample(app, uv.xy, level(l), o.xy).x)"},
    {"texture2d<uint>", "as_type<float>(t.sample(texels, float2(n.xy) + 0.5, level(0), o.xy).x)", kBase, .clamped = true},
    {"texture2d<uint>", "as_type<float>(t.sample(pixels, float2(n.xy) + 0.5, level(0), o.xy).x)", kBase, .clamped = true, .onlyKernels = true},
    {"texture2d<float>", "t.gather(s, float2(n.xy + 1) / size.xy, o.xy).w", kBase},
    {"depth2d<float>", "t.gather(app, float2(n.xy + 1) / size.xy, o.xy).w", kBase},
    {"depth2d<float>", "t.gather_compare(same, float2(n.xy + 1) / size.xy, want, o.xy).w * want", kBase},
    {"texture2d<float>", "t.sample(app, uv.xy, level(l), int2(3, -2)).x", .isFixed = true},
    {"texture2d<float>", "t.sample(texels, float2(n.xy) + 0.5, level(0), int2(3, -2)).x", kBase, .clamped = true, .isFixed = true},
    {"texture2d<float>", "t.sample(pixels, float2(n.xy) + 0.5, level(0), int2(3, -2)).x", kBase, .clamped = true, .isFixed = true, .onlyKernels = true},
    {"texture2d<float>", "t.gather(app, float2(n.xy + 1) / size.xy, int2(3, -2)).w", kBase, .isFixed = true},
    {"texture3d<float>", "t.sample(app, uv, level(l), int3(3, -2, 1)).x", .isFixed = true},
    {"depth2d<float>", "t.sample(app, uv.xy, level(l), int2(3, -2))", .isFixed = true},
    {"texture2d_array<float>", "t.sample(s, uv.xy, n.z, level(l), o.xy).x"},
    {"texture2d_array<half>", "t.sample(s, uv.xy, n.z, level(l), o.xy).x"},
    {"texture3d<float>", "t.sample(s, uv, level(l), o).x"},
    {"depth2d<float>", "t.sample(s, uv.xy, level(l), o.xy)"},
    {"depth2d<float>", "t.sample_compare(same, uv.xy, want, level(l), o.xy) * want"},
    {"depth2d<float>", "t.sample(s, uv.xy, o.xy)", kPicked},
    {"depth2d<float>", "t.sample_compare(same, uv.xy, want, o.xy) * want", kPicked},
    {"depth2d<float>", "t.sample_compare(same, uv.xy, want, gradient2d(float2(1 / size.x, 0), float2(0, 1 / size.y)), o.xy) * want"},
    {"depth2d_array<float>", "t.sample(s, uv.xy, n.z, level(l), o.xy)"},
    {"depth2d_array<float>", "t.sample_compare(same, uv.xy, n.z, want, level(l), o.xy) * want"},
    {"texture2d<float>", "t.sample(s, uv.xy, min_lod_clamp(float(l)), o.xy).x", kPicked},
    {"texture2d<float>", "t.sample(s, uv.xy, bias(-1), min_lod_clamp(float(l)), o.xy).x", kPickedBiased},
    {"texture2d_array<float>", "t.sample(s, uv.xy, 0, min_lod_clamp(float(l)), o.xy).x", kPicked},
    {"texture2d<float>", "t.sample(s, uv.xy, gradient2d(float2(1 / size.x, 0), float2(0, 1 / size.y)), min_lod_clamp(float(l)), o.xy).x"},
    {"texture2d<float>", "t.sample(app, uv.xy, level(between), o.xy).x", kBetween},
    {"texture2d<float>", "t.sample(app, uv.xy, level(between), o.xy).x", kBetween, .isBlended = true},
    {"texture2d<float>", "t.sample(s, uv.xy, level(between), o.xy).x", kBetween},
    {"texture2d<float>", "t.sample(blend, uv.xy, level(between), o.xy).x", kBetween, .isBlended = true},
    {"texture2d_array<float>", "t.sample(app, uv.xy, n.z, level(between), o.xy).x", kBetween, .isBlended = true},
    {"texture3d<float>", "t.sample(blend, uv, level(between), o).x", kBetween, .isBlended = true},
    {"depth2d<float>", "t.sample(app, uv.xy, level(between), o.xy)", kBetween, .isBlended = true},
    {"depth2d<float>", "t.sample(app, uv.xy, level(between), o.xy)", kBetween},
};
static bool is(const Shape *shape, const char *kind) { return strstr(shape->type, kind) == shape->type; }
static bool isLayered(const Shape *shape) { return strstr(shape->type, "_array"); }
static bool isPicked(const Shape *shape) { return shape->level == kPicked || shape->level == kPickedBiased; }

static NSString *source(const Shape *shape) {
    NSString *work = [NSString stringWithFormat:@"struct Item { packed_uint3 at; uint level; packed_int3 offset; float want, between; };\ntypedef device const Item *IN;\n"
        "constexpr sampler s(address::repeat, mip_filter::nearest), same(address::repeat, mip_filter::nearest, compare_func::equal);\n"
        "constexpr sampler texels(coord::pixel, address::clamp_to_edge), smooth(address::repeat, filter::linear, mip_filter::nearest);\n"
        "constexpr sampler blend(address::repeat, mip_filter::linear);\n"
        "static void work(uint i, IN in, device ulong *out, %s t, sampler app, sampler pixels) {\n"
        "    uint3 n = in[i].at; uint l = in[i].level; int3 o = in[i].offset; float want = in[i].want, between = in[i].between;\n"
        "    float3 size = float3(max(uint3(%d, %d, %d) >> l, 1u)), uv = (float3(%s) + 0.5) / size;\n    out[i] = as_type<uint>(float(%s));\n}\n",
        shape->type, kWidth, kWidth, kSlices, isPicked(shape) ? "uint3(uint2(i % 16, i / 16) << (1 - l), 0)" : "n", shape->sample];
    return inEveryStageWith(work, @(shape->type));
}

static float valueOf(uint32_t x, uint32_t y, uint32_t slice, uint32_t level) { return (float)(1 + x + kWidth * (y + kWidth * (slice + kSlices * level))) / (2 * kValues); }
static uint32_t moved(uint32_t at, int32_t by, uint32_t size, bool clamped) {
    const int32_t to = (int32_t)at + by, last = (int32_t)size - 1;
    return (uint32_t)(clamped ? MAX(0, MIN(to, last)) : to & last);
}
static float texelAt(const Shape *shape, const Item *item, uint32_t level) {
    const uint32_t width = kWidth >> level, x = item->at[0] >> (level - item->level), y = item->at[1] >> (level - item->level), z = item->at[2];
    const uint32_t slice = is(shape, "texture3d") ? moved(z >> (level - item->level), item->offset[2], kSlices >> level, false) : isLayered(shape) ? z : 0;
    return valueOf(moved(x, item->offset[0], width, shape->clamped), moved(y, item->offset[1], width, shape->clamped), slice, level);
}
static float expected(const Shape *shape, const Item *item) {
    if (shape->level != kBetween) return texelAt(shape, item, item->level);
    const float low = texelAt(shape, item, 0), high = texelAt(shape, item, 1);
    return shape->isBlended ? low + (high - low) * item->between : item->between > 0.5f ? high : low;
}

// Every texel has a value of its own.
static id<MTLTexture> texture(id<MTLCommandQueue> queue, const Shape *shape) {
    const bool volume = is(shape, "texture3d");
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = volume ? MTLTextureType3D : isLayered(shape) ? MTLTextureType2DArray : MTLTextureType2D;
    d.pixelFormat = is(shape, "depth") ? MTLPixelFormatDepth32Float : strstr(shape->type, "<uint>") ? MTLPixelFormatR32Uint : MTLPixelFormatR32Float;
    d.width = d.height = kWidth;
    d.mipmapLevelCount = kLevels;
    if (volume) d.depth = kSlices;
    if (isLayered(shape)) d.arrayLength = kSlices;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> made = [queue.device newTextureWithDescriptor:d];
    id<MTLBuffer> rows = [queue.device newBufferWithLength:kRow * kWidth * kSlices * kLevels options:0];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (uint32_t level = 0; level < kLevels; level++)
        for (uint32_t slice = 0; slice < (volume ? kSlices >> level : isLayered(shape) ? kSlices : 1); slice++) {
            const size_t start = kRow * kWidth * (slice + kSlices * level), width = kWidth >> level;
            for (uint32_t y = 0; y < width; y++)
                for (uint32_t x = 0; x < width; x++) ((float *)((char *)rows.contents + start + y * kRow))[x] = valueOf(x, y, slice, level);
            [blit copyFromBuffer:rows sourceOffset:start sourceBytesPerRow:kRow sourceBytesPerImage:kRow * width sourceSize:MTLSizeMake(width, width, 1)
                       toTexture:made destinationSlice:volume ? 0 : slice destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, volume ? slice : 0)];
        }
    [blit endEncoding];
    return reproRun(commands) ? made : nil;
}
static id<MTLBuffer> itemsFor(id<MTLDevice> dev, const Shape *shape) {
    id<MTLBuffer> items = [dev newBufferWithLength:kItems * sizeof(Item) options:0];
    srandom(115);
    for (Item *item = items.contents; item < (Item *)items.contents + kItems; item++) {
        const uint32_t i = (uint32_t)(item - (Item *)items.contents), pixel[3] = {i % kSide, i / kSide, 0};
        item->level = shape->level == kGiven ? random() % kLevels : shape->level == kPicked;
        for (int d = 0; d < 3; d++) {
            const uint32_t size = (d < 2 ? kWidth : kSlices) >> (d == 2 && isLayered(shape) ? 0 : item->level);
            item->at[d] = (isPicked(shape) ? pixel[d] << (1 - item->level) : (uint32_t)random()) % size;
            item->offset[d] = shape->isFixed ? kFixed[d] : (int32_t)(random() % 16) - 8;
        }
        item->between = (float[]){0, 0.125, 0.25, 0.375, 0.625, 0.75, 0.875, 1}[random() % 8];
        item->want = expected(shape, item);
    }
    return items;
}

static NSArray<id<MTLSamplerState>> *appSamplers(id<MTLDevice> dev, bool isBlended) {
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new], *inPixels = [MTLSamplerDescriptor new];
    d.sAddressMode = d.tAddressMode = d.rAddressMode = MTLSamplerAddressModeRepeat;
    d.mipFilter = isBlended ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
    inPixels.normalizedCoordinates = NO;
    return @[[dev newSamplerStateWithDescriptor:d], [dev newSamplerStateWithDescriptor:inPixels]];
}

static NSString *fault(id<MTLCommandQueue> queue, const Shape *shape, Stage stage) {
    NSError *error = nil;
    id<MTLLibrary> library = [queue.device newLibraryWithSource:source(shape) options:nil error:&error];
    id pipeline = library ? stagePipeline(library, stage, &error) : nil;
    if (!pipeline) return error.localizedDescription ?: @"doesn't compile";
    id<MTLBuffer> items = itemsFor(queue.device, shape), out = [queue.device newBufferWithLength:kItems * 8 options:0];
    if (!runStageWith(queue, pipeline, stage, items, out, @[texture(queue, shape)], appSamplers(queue.device, shape->isBlended))) return @"the GPU failed";
    for (int i = 0; i < kItems; i++) {
        const Item *item = (const Item *)items.contents + i;
        float got;
        memcpy(&got, (const uint64_t *)out.contents + i, sizeof got);
        if (got != item->want) return [NSString stringWithFormat:@"item %d (offset %d, %d, %d) got texel %g, want %g", i, item->offset[0], item->offset[1], item->offset[2], got * 2 * kValues - 1, item->want * 2 * kValues - 1];
    }
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        NSString *first = nil;
        int checks = 0, failures = 0;
        for (const Shape *shape = kShapes; shape < kShapes + sizeof kShapes / sizeof *kShapes; shape++)
            for (Stage stage = 0; stage < kStages; stage++) @autoreleasepool {
                if ((isPicked(shape) && stage != kFragment) || (shape->onlyKernels && stage != kKernel)) continue;
                NSString *what = fault(queue, shape, stage);
                checks++;
                if (!what) continue;
                what = [NSString stringWithFormat:@"%s: %s in a %s: %@", shape->type, shape->sample, kStageNames[stage], what];
                if (getenv("SHOW")) printf("%s\n", what.UTF8String);
                if (!failures++) first = what;
            }
        if (failures) return FAIL(bug, "%s: %d of %d shaders wrong, first %s", dev.name.UTF8String, failures, checks, first.UTF8String);
        return PASS(bug, "%s: %d shaders sample at the offsets they compute", dev.name.UTF8String, checks);
    }
}
