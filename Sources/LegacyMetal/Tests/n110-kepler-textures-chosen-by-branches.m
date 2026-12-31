// n110-kepler-textures-chosen-by-branches: after `t = a; if (x) t = b;` a read of t gave zeros in all threads, and a size query a size of 0, when x differed between
// neighbors. The GPU looks up one texture for four threads at a time; the back end makes a loop where threads may have different ones, but took a texture that
// comes out of branches for the same in all threads. Fix: GeForceAIRCompat NVAIR_TEXTURE_JOIN_FIX. In kernels, vertex and fragment functions: textures and
// samplers chosen by an if, an else, a switch, a loop that threads leave at different turns and by a repeated ?:, for sample, read, gather, sample_compare and
// get_width, each also after other lookups, and by the thread's number as well as by a value from a buffer. Argument: GPU name (default: NVIDIA).
#import "stages.h"

static const char *const kBug = "n110-kepler-textures-chosen-by-branches";
enum { kTextures = 4, kEdge = 8 };
// Texture n is kEdge << n texels wide and holds n + 1 (level 1: n + 11), a depth texture (n + 1) / 8 (level 1: (4 - n) / 8). `pick` is 0 to 3, a thread's own; NOTE(x)
// is a write, which keeps an if from becoming a select. `wanted` gives the result for each pick.
typedef struct { const char *name, *body; BOOL isDepth; uint32_t wanted[kTextures]; } Way;
static const Way kWays[] = {
    {"if", "T c = t[0]; if (pick & 1) { c = t[1]; NOTE(1); } r = uint(c.sample(app, float2(0.5), level(0)).x);", NO, {1, 2, 1, 2}},
    {"if, own sampler", "T c = t[0]; if (pick & 1) { c = t[2]; NOTE(1); } r = uint(c.sample(own, float2(0.5), level(1)).x);", NO, {11, 13, 11, 13}},
    {"else", "T c = t[0]; if (pick & 2) { c = t[3]; NOTE(1); } else { c = t[1]; NOTE(2); } r = uint(c.sample(own, float2(0.5), level(0)).x);", NO, {2, 2, 4, 4}},
    {"switch", "T c = t[0]; switch (pick) { case 0: c = t[3]; NOTE(1); break; case 1: c = t[2]; NOTE(2); break; case 2: c = t[1]; NOTE(3); break; default: NOTE(4); }"
     " r = uint(c.sample(app, float2(0.5), level(0)).x);", NO, {4, 3, 2, 1}},
    {"loop", "T c = t[0]; for (uint k = 0; k < 4; k++) { c = t[k]; NOTE(k); if (k == pick) break; } r = uint(c.sample(app, float2(0.5), level(0)).x);", NO, {1, 2, 3, 4}},
    {"repeated ?:", "r = uint((pick & 1 ? t[0] : t[1]).read(uint2(1)).x); if (pick & 1) NOTE(r); else NOTE(6); r = r * 8 + uint((pick & 1 ? t[2] : t[3]).read(uint2(1)).x);", NO,
     {2 * 8 + 4, 1 * 8 + 3, 2 * 8 + 4, 1 * 8 + 3}},
    {"if in an if", "T c = t[0]; if (pick & 1) { c = t[2]; if (pick & 2) NOTE(1); else NOTE(2); } r = uint(c.sample(own, float2(0.5), level(0)).x);", NO, {1, 3, 1, 3}},
    {"loop in an if", "T c = t[0]; if (pick & 1) { c = t[2]; for (uint k = 0; k < pick + in[i ^ 1]; k++) NOTE(k); } r = uint(c.sample(app, float2(0.5), level(0)).x);", NO, {1, 3, 1, 3}},
    {"lookup in an if", "T c = t[0]; if (pick & 1) { c = t[1]; r = uint((pick & 2 ? t[2] : t[3]).read(uint2(1)).x); NOTE(r); } r = r * 8 + uint(c.read(uint2(1)).x);", NO,
     {1, 4 * 8 + 2, 1, 3 * 8 + 2}},
    {"lookup by number in an if", "T c = t[0]; if (pick & 1) { c = t[1]; r = uint(t[pick].read(uint2(1)).x); NOTE(r); } else NOTE(6); r = r * 8 + uint(c.read(uint2(1)).x);", NO,
     {1, 2 * 8 + 2, 1, 4 * 8 + 2}},
    {"same choice again", "r = uint((pick & 2 ? t[0] : t[1]).read(uint2(1)).x); if (pick & 1) { if (pick & 2) NOTE(1); else NOTE(2); } else NOTE(3);"
     " r = r * 8 + uint((pick & 1 ? t[1] : t[0]).read(uint2(2)).x);", NO, {2 * 8 + 1, 2 * 8 + 2, 1 * 8 + 1, 1 * 8 + 2}},
    {"lookup between two ?:", "r = uint((pick & 1 ? t[1] : t[0]).read(uint2(1)).x); if (pick & 1) NOTE(uint((pick & 2 ? t[2] : t[3]).read(uint2(1)).x)); else NOTE(6);"
     " r = r * 8 + uint((pick & 1 ? t[1] : t[0]).read(uint2(2)).x);", NO, {9, 18, 9, 18}},
    {"width after a lookup", "T c = t[0]; if (pick & 1) { c = t[3]; NOTE(uint((pick & 2 ? t[2] : t[1]).read(uint2(1)).x)); } r = c.get_width();", NO,
     {kEdge, kEdge << 3, kEdge, kEdge << 3}},
    {"sampler after a lookup", "sampler s = app; if (pick & 1) { s = pixels; NOTE(uint((pick & 2 ? t[2] : t[1]).read(uint2(1)).x)); } r = uint(t[2].sample(s, float2(1.5), level(0)).x);", NO,
     {3, 0, 3, 0}},
    {"read", "T c = t[0]; if (pick & 1) { c = t[3]; NOTE(1); } r = uint(c.read(uint2(1), 1).x);", NO, {11, 14, 11, 14}},
    {"gather", "T c = t[0]; if (pick & 2) { c = t[3]; NOTE(1); } r = uint(c.gather(app, float2(0.5)).y);", NO, {1, 1, 4, 4}},
    {"width", "T c = t[0]; if (pick & 1) { c = t[3]; NOTE(1); } r = c.get_width() + c.get_num_mip_levels();", NO, {kEdge + 2, (kEdge << 3) + 2, kEdge + 2, (kEdge << 3) + 2}},
    {"sampler", "sampler s = app; if (pick & 1) { s = pixels; NOTE(1); } r = uint(t[2].sample(s, float2(1.5), level(0)).x);", NO, {3, 0, 3, 0}},
    {"texture and sampler", "T c = t[0]; sampler s = app; if (pick & 1) { s = pixels; NOTE(1); } if (pick & 2) { c = t[1]; NOTE(2); } r = uint(c.sample(s, float2(1.5), level(0)).x);",
     NO, {1, 0, 2, 0}},
    {"the same for all", "T c = t[0]; if (in[256]) { c = t[1]; NOTE(1); } r = uint(c.sample(app, float2(0.5), level(0)).x);", NO, {2, 2, 2, 2}},
    {"comparison", "T c = t[0]; if (pick & 2) { c = t[3]; NOTE(1); } r = 1 + uint(c.sample_compare(less, float2(0.5), 0.3, level(0)));", YES, {1, 1, 2, 2}},
    {"comparison at a level", "T c = t[0]; if (pick & 2) { c = t[3]; NOTE(1); } r = 1 + uint(c.sample_compare(app, float2(0.5), 0.3, level(uint(pick < 4))));", YES, {2, 2, 1, 1}}};
enum { kWayCount = sizeof kWays / sizeof *kWays };

static NSArray<id<MTLTexture>> *makeTextures(id<MTLDevice> dev, id<MTLCommandQueue> queue, BOOL isDepth) {
    NSMutableArray *textures = [NSMutableArray array];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    for (NSUInteger n = 0; n < kTextures; n++) {
        const NSUInteger edge = kEdge << n;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:isDepth ? MTLPixelFormatDepth32Float : MTLPixelFormatR32Float width:edge height:edge mipmapped:YES];
        td.mipmapLevelCount = 2;
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        [textures addObject:[dev newTextureWithDescriptor:td]];
        for (NSUInteger level = 0; level < 2; level++) {
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            MTLRenderPassAttachmentDescriptor *a = isDepth ? (id)pass.depthAttachment : (id)pass.colorAttachments[0];
            a.texture = textures[n], a.level = level, a.loadAction = MTLLoadActionClear, a.storeAction = MTLStoreActionStore;
            if (isDepth) pass.depthAttachment.clearDepth = (level ? 4 - n : n + 1) / 8.;
            else pass.colorAttachments[0].clearColor = MTLClearColorMake(n + 1 + 10 * level, 0, 0, 0);
            [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
        }
    }
    return reproRun(commands) ? textures : nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(kBug, "no such GPU");
    const char *gpu = dev.name.UTF8String;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    NSArray *kinds[2] = {makeTextures(dev, queue, NO), makeTextures(dev, queue, YES)};
    if (!kinds[0] || !kinds[1]) return FAIL(kBug, "%s: the textures' clears stopped", gpu);
    NSMutableArray *samplers = [NSMutableArray array];
    for (int s = 0; s < 2; s++) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.sAddressMode = sd.tAddressMode = s ? MTLSamplerAddressModeClampToZero : MTLSamplerAddressModeClampToEdge;
        sd.mipFilter = MTLSamplerMipFilterNearest;
        sd.compareFunction = MTLCompareFunctionLess;
        [samplers addObject:[dev newSamplerStateWithDescriptor:sd]];
    }
    id<MTLBuffer> in = [dev newBufferWithLength:(kItems + 1) * 4 options:MTLResourceStorageModeShared], out = [dev newBufferWithLength:kItems * 16 options:MTLResourceStorageModeShared];
    uint32_t *picks = in.contents;
    picks[kItems] = 1;
    NSMutableString *text = [NSMutableString string];
    int runs = 0;
    for (int w = 0; w < 4 * kWayCount; w++) {
        const Way *way = &kWays[w / 4];
        const BOOL isBefore = w % 2, isByNumber = w / 2 % 2;  // after other lookups; the pick comes from the thread's number, not from a buffer
        const char *name = [NSString stringWithFormat:@"%s%s%s", way->name, isBefore ? ", used before" : "", isByNumber ? ", by thread" : ""].UTF8String;
        const char *before = isBefore ? "NOTE(uint(float4((pick & 2 ? t[0] : t[1]).read(uint2(1))).x + float4((pick & 1 ? t[2] : t[3]).read(uint2(1))).x));" : "";
        NSString *type = way->isDepth ? @"depth2d<float>" : @"texture2d<float>", *list = [NSString stringWithFormat:@"array<%@, %d>", type, kTextures];
        NSString *work = [NSString stringWithFormat:@"typedef %@ T;\ntypedef constant uint *IN;\n#define NOTE(x) out[i + 256] = (x)\nconstexpr sampler own(mip_filter::nearest), less(compare_func::less);\n"
                          "static void work(uint i, IN in, device ulong *out, %@ t, sampler app, sampler pixels) {\n    const uint pick = %s;\n    uint r = 0;\n    %s\n    %s\n    out[i] = r;\n}\n",
                          type, list, isByNumber ? "i % 4" : "in[i]", before, way->body];
        NSError *error = nil;
        id<MTLLibrary> library = [dev newLibraryWithSource:inEveryStageWith(work, list) options:nil error:&error];
        if (!library) return FAIL(kBug, "%s: %s: %s", gpu, name, error.localizedDescription.UTF8String);
        for (Stage stage = kKernel; stage < kStages; stage++) {
            id pipeline = stagePipeline(library, stage, &error);
            if (!pipeline) return FAIL(kBug, "%s: %s of %s: %s", gpu, kStageNames[stage], name, error.localizedDescription.UTF8String);
            int wrong = 0;
            for (int order = 0; order < (isByNumber ? 1 : 3); order++, runs++) {  // neighbors differ, pairs differ, only some rows and groups do
                for (uint32_t i = 0; i < kItems; i++) picks[i] = order == 0 ? i % 4 : order == 1 ? i / 2 % 4 : i / 16 * 5 / 3 % 4;
                memset(out.contents, 0xff, out.length);
                if (!runStageWith(queue, pipeline, stage, in, out, kinds[way->isDepth], samplers)) return FAIL(kBug, "%s: %s of %s stopped", gpu, kStageNames[stage], name);
                for (int i = 0; i < kItems; i++) wrong += ((const uint64_t *)out.contents)[i] != way->wanted[picks[i]];
            }
            if (wrong) [text appendFormat:@"%s%s in a %s %d", text.length ? ", " : "", name, kStageNames[stage], wrong];
        }
    }
    if (text.length) return FAIL(kBug, "%s: wrong of %d or %d each: %s", gpu, 3 * kItems, kItems, text.UTF8String);
    return PASS(kBug, "%s: textures and samplers chosen in %d ways right in %d runs", gpu, kWayCount, runs);
} }
