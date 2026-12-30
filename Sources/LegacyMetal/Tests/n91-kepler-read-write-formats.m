// n91-kepler-read-write-formats: reads of a read_write texture returned the texel's first 32 bits as they are, which is only right for
// R32Float, R32Uint and R32Sint (Godot's depth of field: a black and red picture). Fix: GeForceAIRCompat NVAIR_READ_WRITE_FORMATS and
// LegacyMetalCompat item 101. Checks: the same texel through access::read_write and access::read, for 26 formats and every kind of texture,
// at a level, in an argument buffer, in a fragment function, and with textures of two formats in turn; that dispatches see each other's writes; and that an R32Float
// texture's reads still see what the same dispatch wrote. Argument: GPU name (default: NVIDIA).
#import "repro.h"

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;
static NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *pipelines;

// A kind of texture: its MSL name, the coordinates of thread p, and how many threads go over it
typedef struct { const char *name, *type, *at; MTLTextureType texture; MTLSize size; } Kind;
static const Kind kKinds[] = {
    {"flat", "texture2d", "p.xy", MTLTextureType2D, {8, 8, 1}},           {"line", "texture1d", "p.x", MTLTextureType1D, {8, 1, 1}},
    {"lines", "texture1d_array", "p.x, p.y", MTLTextureType1DArray, {8, 4, 1}}, {"layers", "texture2d_array", "p.xy, p.z", MTLTextureType2DArray, {8, 8, 3}},
    {"deep", "texture3d", "p", MTLTextureType3D, {8, 8, 8}},              {"cube", "texturecube", "p.xy, p.z", MTLTextureTypeCube, {8, 8, 6}},
    {"cubes", "texturecube_array", "p.xy, p.z % 6, p.z / 6", MTLTextureTypeCubeArray, {8, 8, 12}}, {"list", "texture_buffer", "p.x", MTLTextureTypeTextureBuffer, {8, 1, 1}},
};
enum { kKindCount = sizeof kKinds / sizeof *kKinds };

static NSString *source(void) {
    NSMutableString *s = [NSMutableString stringWithString:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "template <typename V> V value(uint3 p, float unit) { return V(float4(p.x + 1, p.y + 2, p.z + 3, 2) * unit); }\n"
        "kernel void add(texture2d<float, access::read_write> t [[texture(0)]], uint2 p [[thread_position_in_grid]]) { t.write(t.read(p) + 1, p); }\n"
        "kernel void within(texture2d<float, access::read_write> t [[texture(0)]], uint2 p [[thread_position_in_grid]]) {\n"
        "    for (int i = 0; i < 12; i++) { t.write(t.read(p) + 1, p); t.fence(); } }\n"
        "kernel void zero(texture2d<float, access::write> t [[texture(0)]], uint2 p [[thread_position_in_grid]]) { t.write(float4(0), p); }\n"
        "kernel void levelFill(texture2d<float, access::write> t [[texture(0)]], uint2 p [[thread_position_in_grid]]) {\n"
        "    for (uint l = 0; l < 4; l++) if (all(p < (8u >> l))) t.write(value<float4>(uint3(p, l * 4), 1), p, l); }\n"
        "kernel void levelRead(texture2d<float, access::read_write> t [[texture(0)]], texture2d<float, access::read> r [[texture(1)]], device float4 *out [[buffer(0)]],\n"
        "    uint2 p [[thread_position_in_grid]]) { const uint l = p.y & 3, i = p.y * 8 + p.x; const uint2 at = uint2(p.x, p.y >> 2) >> l; out[2 * i] = t.read(at, l); out[2 * i + 1] = r.read(at, l); }\n"
        "struct Args { texture2d<float, access::read_write> t [[id(0)]]; array<texture2d<float, access::read_write>, 2> more [[id(1)]]; };\n"
        "kernel void arguments(constant Args &a [[buffer(1)]], texture2d<float, access::read> r [[texture(0)]], device float4 *out [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
        "    const uint i = p.y * 8 + p.x, k = i % 3; out[2 * i] = k ? a.more[k - 1].read(p) : a.t.read(p); out[2 * i + 1] = r.read(p); }\n"
        "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"
        "struct Colors { float4 a [[color(0)]], b [[color(1)]]; };\n"
        "fragment Colors drawn(texture2d<float, access::read_write> t [[texture(0)]], texture2d<float, access::read_write> u [[texture(5)]], float4 at [[position]]) {\n"
        "    return {t.read(uint2(at.xy)), u.read(uint2(at.xy))}; }\n"];
    for (int k = 0; k < kKindCount; k++)
        for (NSString *type in @[@"float", @"half", @"uint", @"int", @"ushort", @"short"]) {
            if (k && ([type hasSuffix:@"short"])) continue;
            NSString *wide = [type isEqualToString:@"half"] ? @"float" : [type isEqualToString:@"ushort"] ? @"uint" : [type isEqualToString:@"short"] ? @"int" : type;
            [s appendFormat:@"kernel void fill_%s_%@(%s<%@, access::write> t [[texture(0)]], constant float &unit [[buffer(0)]], uint3 p [[thread_position_in_grid]]) { t.write(value<%@4>(p, unit), %s); }\n",
                            kKinds[k].name, type, kKinds[k].type, type, type, kKinds[k].at];
            [s appendFormat:@"kernel void both_%s_%@(%s<%@, access::read_write> t [[texture(0)]], %s<%@, access::read> r [[texture(1)]], device %@4 *out [[buffer(0)]],\n"
                             "    uint3 p [[thread_position_in_grid]], uint3 n [[threads_per_grid]]) { const uint i = 2 * ((p.z * n.y + p.y) * n.x + p.x); out[i] = %@4(t.read(%s)); out[i + 1] = %@4(r.read(%s)); }\n",
                            kKinds[k].name, type, kKinds[k].type, type, kKinds[k].type, type, wide, wide, kKinds[k].at, wide, kKinds[k].at];
        }
    return s;
}
static id<MTLComputePipelineState> pipeline(NSString *name) {
    if (pipelines[name]) return pipelines[name];
    NSError *error = nil;
    id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:&error];
    if (!p) printf("%s: %s\n", name.UTF8String, error.localizedDescription.UTF8String);
    return pipelines[name] = p;
}
static id<MTLTexture> texture(const Kind *k, MTLPixelFormat format, int levels) {
    const MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    if (k->texture == MTLTextureTypeTextureBuffer)
        return [dev newTextureWithDescriptor:[MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:format width:k->size.width resourceOptions:MTLResourceStorageModePrivate usage:usage]];
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    const BOOL lines = k->texture == MTLTextureType1DArray, cubes = k->texture == MTLTextureTypeCubeArray;
    td.textureType = k->texture, td.pixelFormat = format, td.width = k->size.width, td.height = lines ? 1 : k->size.height;
    td.depth = k->texture == MTLTextureType3D ? k->size.depth : 1, td.mipmapLevelCount = levels;
    td.arrayLength = lines ? k->size.height : cubes ? 2 : k->texture == MTLTextureType2DArray ? k->size.depth : 1;
    td.usage = usage, td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}
static void run(id<MTLComputeCommandEncoder> x, NSString *name, NSArray<id<MTLTexture>> *textures, id<MTLBuffer> out, float unit, MTLSize size) {
    id<MTLComputePipelineState> p = pipeline(name);
    if (!p) return;
    [x setComputePipelineState:p];
    for (NSUInteger i = 0; i < textures.count; i++) [x setTexture:textures[i] atIndex:i];
    if (out) [x setBuffer:out offset:0 atIndex:0]; else [x setBytes:&unit length:4 atIndex:0];
    [x dispatchThreads:size threadsPerThreadgroup:MTLSizeMake(MIN(size.width, 8), 1, 1)];
}
static id<MTLBuffer> buffer(NSUInteger length) { return [dev newBufferWithLength:length options:MTLResourceStorageModeShared]; }
// How many of `count` pairs of texels differ; all of them when the second ones are all 0
static int differing(id<MTLBuffer> b, int count) {
    const uint32_t *v = b.contents;
    int wrong = 0, set = 0;
    for (int i = 0; i < count; i++) wrong += memcmp(v + 8 * i, v + 8 * i + 4, 16) != 0, set += v[8 * i + 4] != 0;
    return set ? wrong : count;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *id_ = "n91-kepler-read-write-formats";
    if (!(dev = reproDevice(argc, argv, "NVIDIA"))) return SKIP(id_, "no such GPU");
    if (dev.readWriteTextureSupport == MTLReadWriteTextureTierNone) return SKIP(id_, "%s has no read_write textures", dev.name.UTF8String);
    // By Metal's rules a tier 1 GPU has these reads for the three R32 formats only. Kepler can do more; the HD 4000 hangs in them (its GPU is reset).
    if (dev.readWriteTextureSupport == MTLReadWriteTextureTier1 && ![dev.name containsString:@"NVIDIA"] && !getenv("N91_ANY_GPU"))
        return SKIP(id_, "%s reads only R32 formats in read_write textures, and others can hang it (N91_ANY_GPU=1 runs this anyway)", dev.name.UTF8String);
    NSError *error = nil;
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = MTLLanguageVersion2_4;
    if (!(library = [dev newLibraryWithSource:source() options:options error:&error])) return FAIL(id_, "%s", error.localizedDescription.UTF8String);
    queue = [dev newCommandQueue], pipelines = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *bad = [NSMutableArray array];
    int checks = 0;
#define CHECK(name, wrong, of) do { const int w_ = (wrong); checks++; if (w_) [bad addObject:[NSString stringWithFormat:@"%@ (%d of %d)", (name), w_, (of)]]; } while (0)

    struct { const char *name, *type; MTLPixelFormat format; float unit; } f[] = {
#define F(name, type, unit) {#name, type, MTLPixelFormat##name, unit}
        F(RGBA16Float, "float", 1), F(RGBA16Uint, "uint", 1), F(RGBA8Sint, "int", 1), F(RGBA16Float, "half", 1),  // these for every kind of texture
        F(R32Float, "float", 1), F(R32Uint, "uint", 1), F(R32Sint, "int", 1), F(RGBA32Float, "float", 1), F(RG32Float, "float", 1), F(RG16Float, "float", 1), F(R16Float, "half", 1),
        F(RG11B10Float, "float", 1), F(RGBA8Unorm, "float", .0625f), F(BGRA8Unorm, "half", .0625f), F(RGBA8Unorm_sRGB, "float", .0625f), F(RGBA16Unorm, "float", .0625f),
        F(R8Unorm, "float", .0625f), F(RG8Snorm, "float", .0625f), F(RGB10A2Unorm, "float", .0625f), F(R16Snorm, "float", .0625f), F(RGBA32Uint, "uint", 1), F(RG32Sint, "int", 1),
        F(RGB10A2Uint, "uint", 1), F(RG8Uint, "ushort", 1), F(R16Sint, "short", 1), F(RGBA32Sint, "int", 1), F(R8Uint, "ushort", 1)};
    for (int k = 0; k < kKindCount; k++)
        for (int i = 0; i < (k ? 4 : (int)(sizeof f / sizeof *f)); i++) @autoreleasepool {
            const MTLSize size = kKinds[k].size;
            const int count = (int)(size.width * size.height * size.depth);
            id<MTLTexture> t = texture(&kKinds[k], f[i].format, 1);
            NSString *name = [NSString stringWithFormat:@"%s<%s> %s", kKinds[k].type, f[i].type, f[i].name];
            if (!t) { CHECK(name, count, count); continue; }
            id<MTLBuffer> out = buffer(count * 32);
            id<MTLCommandBuffer> c = [queue commandBuffer];
            id<MTLComputeCommandEncoder> x = [c computeCommandEncoder];
            run(x, [NSString stringWithFormat:@"fill_%s_%s", kKinds[k].name, f[i].type], @[t], nil, f[i].unit, size);
            run(x, [NSString stringWithFormat:@"both_%s_%s", kKinds[k].name, f[i].type], @[t, t], out, 0, size);
            [x endEncoding]; [c commit]; [c waitUntilCompleted];
            CHECK(name, differing(out, count), count);
        }

    // textures of three formats in turn in one encoder, and each other's writes: 12 dispatches that add 1
    const MTLPixelFormat turns[3] = {MTLPixelFormatRGBA16Float, MTLPixelFormatR32Float, MTLPixelFormatRGBA32Float};
    const MTLSize whole = {8, 8, 1};
    id<MTLTexture> t[3]; id<MTLBuffer> out[3];
    id<MTLCommandBuffer> c = [queue commandBuffer];
    id<MTLComputeCommandEncoder> x = [c computeCommandEncoder];
    for (int i = 0; i < 3; i++) t[i] = texture(&kKinds[0], turns[i], 1), out[i] = buffer(64 * 32), run(x, @"zero", @[t[i]], nil, 0, whole);
    for (int n = 0; n < 12; n++) for (int i = 0; i < 3; i++) run(x, @"add", @[t[i]], nil, 0, whole);
    for (int i = 0; i < 3; i++) run(x, @"both_flat_float", @[t[i], t[i]], out[i], 0, whole);
    [x endEncoding]; [c commit]; [c waitUntilCompleted];
    for (int i = 0; i < 3; i++) {
        const float *v = out[i].contents;
        int wrong = 0;
        for (int p = 0; p < 64; p++) for (int j = 0; j < 2; j++) wrong += v[8 * p + 4 * j] != 12 || (i != 1 && v[8 * p + 4 * j + 3] != 12);
        CHECK(([NSString stringWithFormat:@"12 dispatches, texture %d", i]), wrong, 128);
    }

    // R32Float: what the same dispatch wrote before
    c = [queue commandBuffer], x = [c computeCommandEncoder];
    run(x, @"zero", @[t[1]], nil, 0, whole); run(x, @"within", @[t[1]], nil, 0, whole); run(x, @"both_flat_float", @[t[1], t[1]], out[1], 0, whole);
    [x endEncoding]; [c commit]; [c waitUntilCompleted];
    const float *v = out[1].contents;
    int wrong = 0;
    for (int p = 0; p < 64; p++) wrong += v[8 * p] != 12;
    CHECK(@"R32Float within a dispatch", wrong, 64);

    // reads at a level
    id<MTLTexture> mips = texture(&kKinds[0], MTLPixelFormatRGBA16Float, 4);
    c = [queue commandBuffer], x = [c computeCommandEncoder];
    run(x, @"levelFill", @[mips], nil, 0, whole); run(x, @"levelRead", @[mips, mips], out[0], 0, whole);
    [x endEncoding]; [c commit]; [c waitUntilCompleted];
    CHECK(@"levels", differing(out[0], 64), 64);

    // textures in an argument buffer, set one at a time and several at once
    id<MTLArgumentEncoder> encoder = [[library newFunctionWithName:@"arguments"] newArgumentEncoderWithBufferIndex:1];
    for (int i = 0; i < 2; i++) {
        id<MTLBuffer> arguments = buffer(encoder.encodedLength);
        id<MTLTexture> more[2] = {t[i], t[i]};
        [encoder setArgumentBuffer:arguments offset:0]; [encoder setTexture:t[i] atIndex:0]; [encoder setTextures:more withRange:NSMakeRange(1, 2)];
        c = [queue commandBuffer], x = [c computeCommandEncoder];
        run(x, @"fill_flat_float", @[t[i]], nil, 1, whole);
        [x setBuffer:arguments offset:0 atIndex:1]; [x useResource:t[i] usage:MTLResourceUsageRead];
        run(x, @"arguments", @[t[i]], out[i], 0, whole);
        [x endEncoding]; [c commit]; [c waitUntilCompleted];
        CHECK(([NSString stringWithFormat:@"argument buffer, texture %d", i]), differing(out[i], 64), 64);
    }

    // a fragment function with textures of two formats
    MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
    rd.vertexFunction = [library newFunctionWithName:@"whole"], rd.fragmentFunction = [library newFunctionWithName:@"drawn"];
    rd.colorAttachments[0].pixelFormat = rd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> rp = [dev newRenderPipelineStateWithDescriptor:rd error:&error];
    if (!rp) return FAIL(id_, "%s", error.localizedDescription.UTF8String);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:8 height:8 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget, td.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    id<MTLTexture> targets[2], bytes = texture(&kKinds[0], MTLPixelFormatRGBA8Unorm, 1);
    for (int i = 0; i < 2; i++) targets[i] = [dev newTextureWithDescriptor:td], pass.colorAttachments[i].texture = targets[i], pass.colorAttachments[i].loadAction = MTLLoadActionClear, pass.colorAttachments[i].storeAction = MTLStoreActionStore;
    c = [queue commandBuffer], x = [c computeCommandEncoder];
    run(x, @"fill_flat_float", @[t[1]], nil, 1, whole); run(x, @"fill_flat_float", @[bytes], nil, 0.0625f, whole); run(x, @"both_flat_float", @[bytes, bytes], out[2], 0, whole);
    [x endEncoding];
    id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:pass];
    [r setRenderPipelineState:rp]; [r setFragmentTexture:t[1] atIndex:0]; [r setFragmentTexture:bytes atIndex:5];
    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [r endEncoding];
    id<MTLBlitCommandEncoder> blit = [c blitCommandEncoder];
    for (int i = 0; i < 2; i++)
        [blit copyFromTexture:targets[i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:whole toBuffer:out[i] destinationOffset:0 destinationBytesPerRow:128 destinationBytesPerImage:1024];
    [blit endEncoding]; [c commit]; [c waitUntilCompleted];
    const float *a = out[0].contents, *b = out[1].contents, *want = out[2].contents;
    wrong = 0;
    for (int p = 0; p < 64; p++) wrong += a[4 * p] != p % 8 + 1 || memcmp(b + 4 * p, want + 8 * p + 4, 16) != 0;
    CHECK(@"a fragment function's two", wrong, 64);

    if (!bad.count) return PASS(id_, "%s: %d checks: a read_write texture's texels are the same as through access::read", dev.name.UTF8String, checks);
    return FAIL(id_, "%s: %d of %d checks wrong: %s", dev.name.UTF8String, (int)bad.count, checks, [[bad subarrayWithRange:NSMakeRange(0, MIN(bad.count, (NSUInteger)8))] componentsJoinedByString:@", "].UTF8String);
} }
