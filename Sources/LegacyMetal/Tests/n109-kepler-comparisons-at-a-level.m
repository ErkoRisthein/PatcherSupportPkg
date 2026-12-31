// n109-kepler-comparisons-at-a-level: depth comparisons at a level above 0, or at one that isn't a constant 0, compared with level 0 (and gave the depth
// before that, i03), and so did comparisons with gradients; a bias was ignored. Apple's driver names the comparison in its sampler records, but never sets
// the GPU's switch for it, which only lookups at an explicit level need. Fix: GeForceAIRCompat NVAIR_COMPARE_AT_LEVEL and LegacyMetalCompat, item 117.
// Checks against the CPU, in kernels, vertex and fragment functions, with all eight comparisons: 2D, 2D array, cube and cube array textures at every level,
// through samplers of the shader (one with a highest level, one that blends texels, one that blends levels) and of the app, with a texel offset, with
// gradients, for a texture that each thread picks from an array, and plain samples through the same samplers, which must not compare. Fragment functions
// with a level bias too. Argument: GPU name (default: NVIDIA).
#import "stages.h"

static const char *const kBug = "n109-kepler-comparisons-at-a-level";
enum { kWide = 16, kLevels = 5, kCubes = 2, kFaces = 6 * kCubes };
typedef struct { float at[4], reference, level, depth, blended, dx[3], dy[3]; } Item;  // at: coordinates, the layer in w; depth, blended: what the texel and four
                                                                                     // blended comparisons give; dx, dy: gradients that select the level
typedef struct { const char *type, *coordinates, *layer, *gradients; NSUInteger layers; BOOL isCube, isPicked; } Kind;  // isPicked: each thread picks an element
static const Kind kKinds[] = {{"depth2d<float>", "n.at.xy", "", "gradient2d(n.dx.xy, n.dy.xy)", 1, NO}, {"depth2d_array<float>", "n.at.xy", ", uint(n.at.w)", "gradient2d(n.dx.xy, n.dy.xy)", 3, NO},
                              {"depthcube<float>", "n.at.xyz", "", "gradientcube(n.dx, n.dy)", 6, YES},
                              {"depthcube_array<float>", "n.at.xyz", ", uint(n.at.w)", "gradientcube(n.dx, n.dy)", kFaces, YES},
                              {"array<depth2d<float>, 3>", "n.at.xy", "", "gradient2d(n.dx.xy, n.dy.xy)", 3, NO, YES}};
static const char *const kCompares[] = {"never", "less", "equal", "less_equal", "greater", "not_equal", "greater_equal", "always"};
enum { kOwn, kOwnAtOne, kOwnAtZero, kClamped, kApp, kAppAtZero, kSecond, kOwnPlain, kAppPlain, kBetween, kOffset, kSmooth, kBias, kGradients, kAppGradients, kWays };
static const char *const kWayNames[kWays] = {"own sampler", "own at level(1)", "own at level(0)", "own with a highest level", "app's sampler", "app's at level(0)", "app's second",
                                             "plain through own", "plain through the app's", "between levels", "with an offset", "four texels blended", "with a bias", "with gradients", "app's with gradients"};
static float depths[kLevels][kFaces][kWide][kWide];

static BOOL passes(int f, float r, float d) {
    switch (f) { case 0: return NO; case 1: return r < d; case 2: return r == d; case 3: return r <= d; case 4: return r > d; case 5: return r != d; case 6: return r >= d; default: return YES; }
}
static NSString *source(const Kind *k, int f, BOOL isBias) {
    NSString *flat = k->isCube || isBias ? @"" : @"    r |= uint(T.sample_compare(own, C L, n.reference, level(n.level), int2(1, 0)) == n.at.z) << 10;\n"
        "    r |= uint(abs(T.sample_compare(smooth4, C L, n.reference, level(n.level)) - n.blended) < 0.02) << 11;\n";
    NSString *body = isBias ? @"    r = uint(T.sample_compare(own, C L, n.reference, bias(n.level))) << 12;\n" : [NSString stringWithFormat:
        @"    r |= uint(T.sample_compare(own, C L, n.reference, level(n.level)));\n"
        "    r |= uint(T.sample_compare(own, C L, n.reference, level(1))) << 1;\n"
        "    r |= uint(T.sample_compare(own, C L, n.reference, level(0))) << 2;\n"
        "    r |= uint(T.sample_compare(low, C L, n.reference, level(n.level))) << 3;\n"
        "    r |= uint(T.sample_compare(app, C L, n.reference, level(n.level))) << 4;\n"
        "    r |= uint(T.sample_compare(app, C L, n.reference, level(0))) << 5;\n"
        "    r |= uint(T.sample_compare(pixels, C L, n.reference, level(n.level))) << 6;\n"
        "    r |= uint(abs(T.sample(own, C L, level(n.level)) - n.depth) < 0.0001) << 7;\n"
        "    r |= uint(abs(T.sample(app, C L, level(n.level)) - n.depth) < 0.0001) << 8;\n"
        "    r |= uint(T.sample_compare(own, C L, n.reference, G)) << 13;\n"
        "    r |= uint(T.sample_compare(app, C L, n.reference, G)) << 14;\n"
        "    r |= uint(T.sample_compare(between, C L, n.reference, level(n.level + 0.5)) * 2) << 16;\n%@", flat];
    NSString *work = [NSString stringWithFormat:@"struct Item { packed_float4 at; float reference, level, depth, blended; packed_float3 dx, dy; };\ntypedef const device Item *IN;\n#define C %s\n#define L %s\n#define G %s\n#define T %s\n"
        "constexpr sampler own(address::repeat, mip_filter::nearest, compare_func::%s), low(mip_filter::nearest, compare_func::%s, lod_clamp(0, 1));\n"
        "constexpr sampler smooth4(filter::linear, mip_filter::nearest, compare_func::%s), between(mip_filter::linear, compare_func::%s);\n"
        "static void work(uint i, IN in, device ulong *out, %s t, sampler app, sampler pixels) {\n    const Item n = in[i]; uint r = 0;\n%@    out[i] = r;\n}\n",
        k->coordinates, k->layer, k->gradients, k->isPicked ? "t[uint(n.at.w)]" : "t", kCompares[f], kCompares[f], kCompares[f], kCompares[f], k->type, body];
    return inEveryStageWith(work, @(k->type));
}
static void direction(int face, float u, float v, float *at) {  // u, v: 0 to 1 on the face
    const float s = 2 * u - 1, t = 2 * v - 1, all[6][3] = {{1, -t, -s}, {-1, -t, s}, {s, 1, t}, {s, -1, -t}, {s, -t, 1}, {-s, -t, -1}};
    for (int i = 0; i < 3; i++) at[i] = all[face][i];
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(kBug, "no such GPU");
    const char *gpu = dev.name.UTF8String;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> in = [dev newBufferWithLength:kItems * sizeof(Item) options:0], out = [dev newBufferWithLength:kItems * 8 options:0];
    Item *const items = in.contents;
    int wrong[kWays] = {0}, all[kWays] = {0}, runs = 0;
    for (int half = 0; half < 2; half++) for (size_t kind = 0; kind < sizeof kKinds / sizeof *kKinds; kind++) {
        const Kind *k = &kKinds[kind];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:half ? MTLPixelFormatDepth16Unorm : MTLPixelFormatDepth32Float width:kWide height:kWide mipmapped:YES];
        td.textureType = k->isCube ? k->layers > 6 ? MTLTextureTypeCubeArray : MTLTextureTypeCube : k->layers > 1 ? MTLTextureType2DArray : MTLTextureType2D;
        if (k->isCube) td.arrayLength = k->layers / 6; else td.arrayLength = k->layers;
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> texture = [dev newTextureWithDescriptor:td];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        for (int l = 0; l < kLevels; l++) for (NSUInteger s = 0; s < k->layers; s++) {
            const int w = kWide >> l;
            id<MTLBuffer> up = [dev newBufferWithLength:kWide * 4 * w options:0];
            for (int y = 0; y < w; y++) for (int x = 0; x < w; x++) {
                const float d = depths[l][s][y][x] = (8 + 9 * l + (x * 5 + y * 3 + s * 2) % 13) / 64.f;
                if (half) ((uint16_t *)up.contents)[y * kWide * 2 + x] = (uint16_t)lrintf(d * 65535); else ((float *)up.contents)[y * kWide + x] = d;
            }
            [be copyFromBuffer:up sourceOffset:0 sourceBytesPerRow:kWide * 4 sourceBytesPerImage:kWide * 4 * w sourceSize:MTLSizeMake(w, w, 1) toTexture:texture destinationSlice:s destinationLevel:l destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        [be endEncoding];
        NSMutableArray *textures = [NSMutableArray array];
        for (NSUInteger s = 0; s < (k->isPicked ? k->layers : 1); s++)
            [textures addObject:!k->isPicked ? texture : [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(0, kLevels) slices:NSMakeRange(s, 1)]];
        if (!reproRun(cb)) return FAIL(kBug, "%s: uploading %s failed", gpu, k->type);
        for (int f = 0; f < 8; f++) for (int isBias = 0; isBias < 2; isBias++) {
            if (isBias && k->isCube) continue;
            NSError *error = nil;
            id<MTLLibrary> library = [dev newLibraryWithSource:source(k, f, isBias) options:nil error:&error];
            if (!library) return FAIL(kBug, "%s: %s", gpu, error.localizedDescription.UTF8String);
            NSMutableArray *samplers = [NSMutableArray array];
            for (int n = 0; n < 2; n++) {
                MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
                sd.mipFilter = MTLSamplerMipFilterNearest;
                sd.compareFunction = (f + 3 * n) % 8;
                [samplers addObject:[dev newSamplerStateWithDescriptor:sd]];
            }
            uint32_t want[kItems], used = 0;
            for (int i = 0; i < kItems; i++) {
                // a bias: texel by texel of level 1 (a pixel is two of level 0), and 0 to 2 more
                const int l = isBias ? 1 + f % 3 : i / 7 % (kLevels - 1), w = kWide >> l, slice = i * 5 % (int)k->layers;
                const float u = isBias ? (i % kSide * 2 + 0.7f) / kWide : (i * 3 % w + 0.4f) / w, v = isBias ? (i / kSide * 2 + 0.7f) / kWide : (i / 3 % w + 0.4f) / w;
                Item *n = &items[i];
                memset(n, 0, sizeof *n);
                #define TEXEL(L, X) depths[L][slice][(int)(fmodf(v, 1) * (kWide >> (L)))][((int)(fmodf(u, 1) * (kWide >> (L))) + (X)) % (kWide >> (L))]
                n->depth = TEXEL(l, 0);
                n->reference = n->depth + (i % 3 - 1 + half * (i % 3 == 1)) / 64.f + half / 256.f;  // below, the same (not with 16 bits), above
                n->level = isBias ? l - 1 : l;
                n->at[0] = u, n->at[1] = v, n->at[3] = k->isCube ? slice / 6 : slice;
                const float r = n->reference;
                want[i] = 0;
                if (isBias) { want[i] = passes(f, r, n->depth) << kBias; used = 1 << kBias; continue; }
                want[i] = passes(f, r, n->depth) | passes(f, r, TEXEL(1, 0)) << 1 | passes(f, r, TEXEL(0, 0)) << 2 | passes(f, r, TEXEL(MIN(l, 1), 0)) << 3 | passes(f, r, n->depth) << 4 |
                          passes(f, r, TEXEL(0, 0)) << 5 | passes((f + 3) % 8, r, n->depth) << 6 | 3 << 7 | passes(f, r, n->depth) * 3 << 13 | (passes(f, r, n->depth) + passes(f, r, TEXEL(l + 1, 0))) << 16;
                used = 0x63ff;
                n->dx[0] = n->dy[1] = 1.f / w;  // a texel of the level
                if (k->isCube) {
                    float right[3], down[3];
                    direction(slice % 6, u, v, n->at), direction(slice % 6, u + 1.f / w, v, right), direction(slice % 6, u, v + 1.f / w, down);
                    for (int a = 0; a < 3; a++) n->dx[a] = right[a] - n->at[a], n->dy[a] = down[a] - n->at[a];
                    continue;
                }
                n->at[2] = passes(f, r, TEXEL(l, 1));  // what the comparison with the offset gives
                const int x = i * 3 % w, y = i / 3 % w;  // the coordinates lie 0.1 texels before the texel's middle
                for (int c = 0; c < 4; c++) n->blended += passes(f, r, depths[l][slice][MAX(y - (c >> 1), 0)][MAX(x - (c & 1), 0)]) * (c & 1 ? 0.1f : 0.9f) * (c >> 1 ? 0.1f : 0.9f);
                want[i] |= 3 << 10;
                used = 0x6fff;
            }
            for (Stage stage = isBias ? kFragment : kKernel; stage < kStages; stage++) {
                id pipeline = stagePipeline(library, stage, &error);
                if (!pipeline) return FAIL(kBug, "%s: %s of %s: %s", gpu, kStageNames[stage], k->type, error.localizedDescription.UTF8String);
                memset(out.contents, 0xff, out.length);
                if (!runStageWith(queue, pipeline, stage, in, out, textures, samplers)) return FAIL(kBug, "%s: %s of %s stopped", gpu, kStageNames[stage], k->type);
                runs++;
                for (int i = 0; i < kItems; i++) {
                    const uint32_t got = (uint32_t)((const uint64_t *)out.contents)[i], differs = got ^ want[i];
                    for (int way = 0; way < kWays; way++) if (used >> way & 1) { all[way]++; wrong[way] += way == kBetween ? differs >> 16 != 0 : differs >> way & 1; }
                }
            }
        }
    }
    NSMutableString *text = [NSMutableString string];
    int total = 0, checks = 0;
    for (int way = 0; way < kWays; way++) {
        total += wrong[way], checks += all[way];
        if (wrong[way]) [text appendFormat:@"%s%s %d of %d", text.length ? ", " : "", kWayNames[way], wrong[way], all[way]];
    }
    if (total) return FAIL(kBug, "%s: wrong: %s", gpu, text.UTF8String);
    return PASS(kBug, "%s: %d comparisons and samples in %d runs right", gpu, checks, runs);
} }
