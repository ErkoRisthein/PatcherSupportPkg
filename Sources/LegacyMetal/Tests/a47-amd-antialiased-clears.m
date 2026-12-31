// a47-amd-antialiased-clears: the GCN 1-3 driver clears an antialiased texture through its compression tables. For formats that this can't clear
// it draws, but later work in the same command buffer didn't see that; and it never filled the tables of a new texture in a heap or array first,
// so the clear showed what was in that memory. The colors it packs for the tables were cut off instead of rounded, and a negative one spilled into
// its neighbors. Shaders looked up the samples of an array's layers above the first in the wrong place where the format's tiles are higher than the
// lookup table's. Fix: items 17 and 18 in BronzeCompat/BronzeCompat.m. Checks: a clear, and a draw into some of the samples after it, against the
// same clear and draw in a texture with one sample, bit by bit; on textures of their own, in new heaps, and in arrays, also through views. Argument: GPU name. SHOW=1 prints all faults.
#import "repro.h"

enum { kSide = 40, kLayers = 3, kDrawnSamples = 5, kChannels = 4 };
typedef enum { kOwn, kHeap, kArray, kLayerView, kLayersView, kPlaces } PlaceOf;
typedef enum { kFloats, kInts, kUints } Kind;
static const char *const kPlaceNames[] = {"texture", "texture in a new heap", "array", "array through views of a layer", "array through views of layers 1 and up"}, *const kSuffixes[] = {"float", "int", "uint"};
static const struct { MTLPixelFormat format; const char *name; Kind kind; } kFormats[] = {
    {MTLPixelFormatA8Unorm, "A8Unorm"}, {MTLPixelFormatR8Unorm, "R8Unorm"}, {MTLPixelFormatR8Snorm, "R8Snorm"}, {MTLPixelFormatRG8Unorm, "RG8Unorm"},
    {MTLPixelFormatRG8Snorm, "RG8Snorm"}, {MTLPixelFormatRG16Unorm, "RG16Unorm"}, {MTLPixelFormatRG16Snorm, "RG16Snorm"},
    {MTLPixelFormatRGBA8Unorm, "RGBA8Unorm"}, {MTLPixelFormatRGBA8Unorm_sRGB, "RGBA8Unorm_sRGB"}, {MTLPixelFormatRGBA8Snorm, "RGBA8Snorm"},
    {MTLPixelFormatBGRA8Unorm, "BGRA8Unorm"}, {MTLPixelFormatRGB10A2Unorm, "RGB10A2Unorm"}, {MTLPixelFormatRGBA16Unorm, "RGBA16Unorm"},
    {MTLPixelFormatRGBA16Snorm, "RGBA16Snorm"}, {MTLPixelFormatRGBA16Float, "RGBA16Float"}, {MTLPixelFormatRGBA32Float, "RGBA32Float"},
    {MTLPixelFormatRGBA8Sint, "RGBA8Sint", kInts}, {MTLPixelFormatRG16Sint, "RG16Sint", kInts}, {MTLPixelFormatRGBA32Sint, "RGBA32Sint", kInts},
    {MTLPixelFormatRGBA8Uint, "RGBA8Uint", kUints}, {MTLPixelFormatRGB10A2Uint, "RGB10A2Uint", kUints}, {MTLPixelFormatRGBA32Uint, "RGBA32Uint", kUints}};
static const MTLClearColor kColors[] = {{0.2, 0.4, 0.6, 0.8}, {0.4999, 0.7307, 0.0031, 1}, {-0.75, 0.25, -0.1, 0.5}, {1, 0, 0, 0}};
static const float kDrawn[kChannels] = {0.6f, 0.1f, 0.9f, 0.3f};
static double inFormat(double value, Kind kind) { return kind == kFloats ? value : kind == kInts ? round(value * 100) : round(fabs(value) * 100); }

static NSString *source(void) {
    NSMutableString *text = [NSMutableString stringWithString:@"#include <metal_stdlib>\nusing namespace metal;\nconstant uint mask [[function_constant(0)]];\n"
        "template <typename T> struct Color { vec<T, 4> value [[color(0)]]; };\ntemplate <typename T> struct Masked { vec<T, 4> value [[color(0)]]; uint mask [[sample_mask]]; };\n"
        "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"];
    for (Kind kind = kFloats; kind <= kUints; kind++) {
        const char *t = kSuffixes[kind];
        [text appendFormat:@"fragment Masked<%s> masked_%s(constant float4 &c [[buffer(0)]]) { return {%s4(c), mask}; }\nfragment Color<%s> all_%s(constant float4 &c [[buffer(0)]]) { return {%s4(c)}; }\n", t, t, t, t, t, t];
        [text appendFormat:@"kernel void one_%s(texture2d<%s> t [[texture(0)]], device %s4 *out [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { out[p.y * t.get_width() + p.x] = t.read(p); }\n", t, t, t];
        for (int array = 0; array < 2; array++)
            [text appendFormat:@"kernel void %s_%s(texture2d_ms%s<%s> t [[texture(0)]], device %s4 *out [[buffer(0)]], constant uint &layer [[buffer(1)]], uint3 p [[thread_position_in_grid]]) {\n"
                "    out[(p.y * t.get_width() + p.x) * t.get_num_samples() + p.z] = t.read(p.xy, %sp.z);\n}\n", array ? "layers" : "samples", t, array ? "_array" : "", t, t, array ? "layer, " : ""];
    }
    return text;
}
static id<MTLRenderPipelineState> drawing(id<MTLLibrary> library, MTLPixelFormat format, Kind kind, NSUInteger samples) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    MTLFunctionConstantValues *constants = [MTLFunctionConstantValues new];
    const uint32_t mask = kDrawnSamples;
    [constants setConstantValue:&mask type:MTLDataTypeUInt atIndex:0];
    d.vertexFunction = [library newFunctionWithName:@"full"];
    d.fragmentFunction = [library newFunctionWithName:[NSString stringWithFormat:@"%s_%s", samples > 1 ? "masked" : "all", kSuffixes[kind]] constantValues:constants error:nil];
    d.colorAttachments[0].pixelFormat = format;
    d.rasterSampleCount = samples;
    return [library.device newRenderPipelineStateWithDescriptor:d error:nil];
}
static BOOL isArray(PlaceOf place) { return place >= kArray; }
static id<MTLTexture> makeTexture(id<MTLDevice> dev, MTLPixelFormat format, NSUInteger samples, PlaceOf place, NSMutableArray *kept) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kSide height:kSide mipmapped:NO];
    if (samples > 1) d.textureType = isArray(place) ? MTLTextureType2DMultisampleArray : MTLTextureType2DMultisample, d.sampleCount = samples;
    if (isArray(place)) d.arrayLength = kLayers;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    if (place != kHeap) return [dev newTextureWithDescriptor:d];
    MTLHeapDescriptor *h = [MTLHeapDescriptor new];
    h.storageMode = MTLStorageModePrivate, d.hazardTrackingMode = h.hazardTrackingMode = MTLHazardTrackingModeTracked;
    h.size = [dev heapTextureSizeAndAlignWithDescriptor:d].size;
    id<MTLHeap> heap = [dev newHeapWithDescriptor:h];
    [kept addObject:heap];  // so that every heap is new memory
    return [heap newTextureWithDescriptor:d];
}
typedef struct { id<MTLTexture> texture; uint32_t layer; } Layer;  // of a texture or view
static Layer layerOf(id<MTLTexture> texture, PlaceOf place, uint32_t layer) {
    const uint32_t first = place == kLayerView ? layer : MIN(layer, 1u);
    if (place != kLayerView && place != kLayersView) return (Layer){texture, layer};
    const BOOL isOneLayer = place == kLayerView;
    id<MTLTexture> view = [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:isOneLayer ? MTLTextureType2DMultisample : MTLTextureType2DMultisampleArray
                                                          levels:NSMakeRange(0, 1) slices:NSMakeRange(first, isOneLayer ? 1 : kLayers - first)];
    return (Layer){view, layer - first};
}
static void clearAndDraw(id<MTLCommandBuffer> commands, Layer layer, MTLClearColor color, id<MTLRenderPipelineState> pipeline, const float *drawn) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassColorAttachmentDescriptor *target = pass.colorAttachments[0];
    target.texture = layer.texture, target.slice = layer.layer, target.loadAction = MTLLoadActionClear, target.storeAction = MTLStoreActionStore, target.clearColor = color;
    [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
    if (!pipeline) return;
    target.loadAction = MTLLoadActionLoad;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    [encoder setFragmentBytes:drawn length:kChannels * sizeof *drawn atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
static id<MTLBuffer> readBack(id<MTLCommandBuffer> commands, Layer layer, id<MTLComputePipelineState> reader) {
    id<MTLTexture> texture = layer.texture;
    id<MTLBuffer> out = [commands.device newBufferWithLength:kSide * kSide * texture.sampleCount * kChannels * sizeof(uint32_t) options:0];
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:reader];
    [encoder setTexture:texture atIndex:0];
    [encoder setBuffer:out offset:0 atIndex:0];
    [encoder setBytes:&layer.layer length:sizeof layer.layer atIndex:1];
    [encoder dispatchThreads:MTLSizeMake(kSide, kSide, texture.sampleCount) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [encoder endEncoding];
    return out;
}

// Draws, which clear some textures, cut 10-bit colors off on GCN; the clears that aren't draws round them.
static BOOL isSame(const uint32_t *got, const uint32_t *want, MTLPixelFormat format) {
    if (format != MTLPixelFormatRGB10A2Unorm) return !memcmp(got, want, kChannels * sizeof *got);
    const float kStep = 1.01f / 1023;
    float a[kChannels], b[kChannels];
    memcpy(a, got, sizeof a), memcpy(b, want, sizeof b);
    for (int i = 0; i < kChannels; i++) if (fabsf(a[i] - b[i]) > kStep) return NO;
    return YES;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a47-amd-antialiased-clears";
    id<MTLDevice> dev = reproDevice(argc, argv, "AMD");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source() options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    const BOOL hasArrays = [dev supportsFamily:MTLGPUFamilyMac2];  // of antialiased textures: Ivy Bridge's compiler can't build a shader that reads one
    id<MTLComputePipelineState> readers[3][3];
    static const char *const kReaders[] = {"one", "samples", "layers"};
    for (int r = 0; r < (hasArrays ? 3 : 2); r++) for (Kind kind = kFloats; kind <= kUints; kind++)
        readers[r][kind] = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:[NSString stringWithFormat:@"%s_%s", kReaders[r], kSuffixes[kind]]] error:nil];
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (size_t f = 0; f < sizeof kFormats / sizeof *kFormats; f++) for (NSUInteger samples = 4; samples <= 8; samples += 4) @autoreleasepool {
        const MTLPixelFormat format = kFormats[f].format;
        const Kind kind = kFormats[f].kind;
        if (![dev supportsTextureSampleCount:samples]) continue;
        id<MTLRenderPipelineState> drawsSome = drawing(library, format, kind, samples), drawsAll = drawing(library, format, kind, 1);
        if (!drawsSome || !drawsAll) return FAIL(bug, "%s: no pipeline for %s", name, kFormats[f].name);
        NSMutableArray *kept = [NSMutableArray array];
        for (PlaceOf place = kOwn; place < (hasArrays ? kPlaces : kArray); place++)
            for (int draws = 0; draws < 2; draws++) for (size_t c = 0; c < sizeof kColors / sizeof *kColors; c++, checks++) {
            const MTLClearColor color = {inFormat(kColors[c].red, kind), inFormat(kColors[c].green, kind), inFormat(kColors[c].blue, kind), inFormat(kColors[c].alpha, kind)};
            float drawn[kChannels];
            for (int i = 0; i < kChannels; i++) drawn[i] = (float)inFormat(kDrawn[i], kind);
            const uint32_t layers = isArray(place) ? kLayers : 1, layer = c % layers;
            id<MTLTexture> texture = makeTexture(dev, format, samples, place, kept), cleared = makeTexture(dev, format, 1, kOwn, kept), covered = makeTexture(dev, format, 1, kOwn, kept);
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            for (uint32_t l = layers; l-- > 0;) clearAndDraw(commands, layerOf(texture, place, l), l == layer ? color : MTLClearColorMake(0, 0, 0, 0), l == layer && draws ? drawsSome : nil, drawn);
            clearAndDraw(commands, (Layer){cleared}, color, nil, drawn);
            clearAndDraw(commands, (Layer){covered}, color, drawsAll, drawn);
            id<MTLBuffer> found = readBack(commands, layerOf(texture, place, layer), readers[isArray(place) && place != kLayerView ? 2 : 1][kind]);
            id<MTLBuffer> clear = readBack(commands, (Layer){cleared}, readers[0][kind]), cover = readBack(commands, (Layer){covered}, readers[0][kind]);
            if (!reproRun(commands)) return FAIL(bug, "%s: %s: the commands failed", name, kFormats[f].name);
            const uint32_t *got = found.contents;
            for (NSUInteger i = 0; i < kSide * kSide * samples; i++) {
                const NSUInteger sample = i % samples, texel = i / samples;
                const uint32_t *want = (const uint32_t *)(draws && (kDrawnSamples >> sample & 1) ? cover : clear).contents + texel * kChannels, *here = got + i * kChannels;
                if (isSame(here, want, format)) continue;
                NSString *wrong = [NSString stringWithFormat:@"%s %lux %s %s, color %zu: sample %lu at (%lu,%lu) is %08x %08x %08x %08x, with one sample %08x %08x %08x %08x", kFormats[f].name, samples, kPlaceNames[place],
                                            draws ? "cleared, then drawn into in part" : "cleared", c, sample, texel % kSide, texel / kSide, here[0], here[1], here[2], here[3], want[0], want[1], want[2], want[3]];
                if (!failures++) first = wrong;
                if (getenv("SHOW")) printf("%s\n", wrong.UTF8String);
                break;
            }
        }
    }
    if (failures) return FAIL(bug, "%s: %d of %d antialiased textures wrong, first %s", name, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d antialiased textures cleared and drawn like those with one sample", name, checks);
}}
