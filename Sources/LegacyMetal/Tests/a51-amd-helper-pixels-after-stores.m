// a51-amd-helper-pixels-after-stores: where all pixels go the same way through an `if`, a loop or a switch, AMD's compiler turns the helper pixels
// off for a store in it and doesn't turn them on again: derivatives after it, and the level a sample picks by them, are wrong along every edge of a
// triangle, and next to all discarded pixels. Fix: AMDTextureAtomics, AMD_HELPER_PIXEL_FIX. Checks, for kinds of stores in kinds of branches, with
// and without a discard before them: the derivatives in all drawn pixels, the level of a sample, and that those pixels stored, and no others.
// Kepler is right with its own fix for discards (n10), Intel without any. It leaves out a Kepler with plain OCLP 3.0.0, whose driver can stop at loops
// in a fragment function that use a device buffer. Argument: GPU name (default: AMD).
#import "repro.h"

static const char *const bug = "a51-amd-helper-pixels-after-stores";
enum { kSide = 64, kLevels = 7, kBufferTexels = 3 * kSide * kSide };
enum { All, Some, None };  // which of the drawn pixels store
// All: o[i] += 1, or a texel of t. `yes` is true, and small numbers come from a buffer: the compiler knows none of them.
static const struct { const char *name, *body; int stores; } kForms[] = {
    {"nothing", "", None},
    {"a store", "o[i] += 1;", All},
    {"a store, then an if", "o[i] += 1; if (yes) x += zero(c, i);", All},
    {"a store in an if", "if (yes) o[i] += 1;", All},
    {"a store in an if with an else", "if (yes) o[i] += 1; else o[i] += 2;", All},
    {"a store in an else", "if (!yes) x += zero(c, i); else o[i] += 1;", All},
    {"two ifs with stores", "if (yes) o[i] += 1; if (c[1] > 9) o[i] += 2;", All},
    {"a store in an if in an if", "if (yes) { x += zero(c, i); if (c[2] > 1) o[i] += 1; }", All},
    {"a store in an if per pixel", "if (p.x > 20) o[i] += 1;", Some},
    {"a store in an if in one per pixel", "if (p.x > 20) { if (yes) o[i] += 1; x += dfdy(x); }", Some},
    {"a store in a loop", "for (int k = 0; k < int(c[3]); k++) o[i + k * 4096] += 1;", All},
    {"a store and a derivative in each round of a loop", "for (int k = 0; k < int(c[2]); k++) { o[i + k * 4096] += 1; x += dfdy(x); }", All},
    {"a store in a loop with a break", "for (int k = 0;; k++) { if (k >= int(c[2])) break; if (yes) o[i + k * 4096] += 1; }", All},
    {"a store in a switch", "switch (int(c[1])) { case 1: x += zero(c, i); break; case 2: o[i] += 1; break; default: o[i] += 3; }", All},
    {"a store and a derivative in an if", "if (yes) { o[i] += 1; x += dfdy(x); }", All},
    {"an atomic in an if", "if (yes) atomic_fetch_add_explicit((device atomic_uint *)&o[i], 1, memory_order_relaxed);", All},
    {"an atomic's result in an if", "if (yes) x += min(atomic_fetch_add_explicit((device atomic_uint *)&o[i], 1, memory_order_relaxed), 0u);", All},
    {"a store of a short in an if", "if (yes) ((device ushort *)&o[i])[0] = 1;", All},
    {"a texture write in an if", "if (yes) t.write(uint4(1), uint2(p.xy));", All},
    {"a private array and a store in an if", "float a[9]; for (int k = 0; k < 9; k++) a[k] = c[k]; if (yes) { a[int(c[3])] = 3; o[i] += 1; } x += a[int(c[2])] - 3;", All},
};
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 at [[position]]; float2 uv; };\n"
    "vertex V v(uint i [[vertex_id]]) { float2 at = float2(i == 1 ? 0.97 : -0.95, i == 2 ? 0.93 : -0.98); return {float4(at, 0, 1), at * float2(2, -2)}; }\n"
    "static float zero(constant float *c, uint i) { return max(c[i & 7] - 1e6f, 0.f); }\n"
    "constexpr sampler nearest(mip_filter::nearest, address::repeat);\n"
    "fragment float4 f(V p4 [[stage_in]], device uint *o [[buffer(0)]], constant float *c [[buffer(1)]], texture2d<uint, access::read_write> t [[texture(0)]],\n"
    "                  texture2d<float> levels [[texture(1)]]) {\n"
    "    const float2 p = p4.at.xy;\n    const uint i = uint(p.x) + uint(p.y) * 64;\n    const bool yes = c[0] > 0;\n    float x = p.x;\n    DISCARD\n    BODY\n"
    "    return float4(dfdx(x * 2), dfdy(p.y * 3), 1, levels.sample(nearest, p4.uv).x);\n}\n";

static id<MTLTexture> texture(id<MTLDevice> dev, MTLPixelFormat format, NSUInteger levels, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kSide height:kSide mipmapped:NO];
    d.mipmapLevelCount = levels, d.storageMode = MTLStorageModePrivate, d.usage = usage;
    return [dev newTextureWithDescriptor:d];
}
static MTLRenderPassDescriptor *passOn(id<MTLTexture> target, NSUInteger level, MTLClearColor clear) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target, pass.colorAttachments[0].level = level, pass.colorAttachments[0].clearColor = clear;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    return pass;
}
static void copyOut(id<MTLBlitCommandEncoder> blit, id<MTLTexture> from, id<MTLBuffer> to, NSUInteger bytesPerTexel) {
    [blit copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1) toBuffer:to destinationOffset:0
        destinationBytesPerRow:kSide * bytesPerTexel destinationBytesPerImage:kSide * kSide * bytesPerTexel];
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "AMD");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    if (reproIsKeplerWithoutFixes(dev)) return SKIP(bug, "%s: a GPU error without our fixes", name);
    if (dev.readWriteTextureSupport == MTLReadWriteTextureTierNone) return SKIP(bug, "%s: no read_write textures", name);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    const float numbers[9] = {1, 2, 3, 3, 5, 6, 7, 8, 9};
    id<MTLBuffer> c = [dev newBufferWithBytes:numbers length:sizeof numbers options:0];
    id<MTLTexture> levels = texture(dev, MTLPixelFormatR32Float, kLevels, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    for (NSUInteger level = 0; level < kLevels; level++) [[cb renderCommandEncoderWithDescriptor:passOn(levels, level, MTLClearColorMake(level + 1, 0, 0, 0))] endEncoding];
    if (!reproRun(cb)) return FAIL(bug, "%s: the clears failed", name);
    NSMutableString *bad = [NSMutableString new];
    enum { kFormCount = sizeof kForms / sizeof *kForms };
    int wrongForms = 0;
    for (int discards = 0; discards < 2; discards++) for (int f = 0; f < kFormCount; f++) @autoreleasepool {
        NSString *source = [kSource stringByReplacingOccurrencesOfString:@"BODY" withString:@(kForms[f].body)];
        source = [source stringByReplacingOccurrencesOfString:@"DISCARD" withString:discards ? @"if ((uint(p.x) + uint(p.y)) & 1) discard_fragment();" : @""];
        NSError *error = nil;
        id<MTLLibrary> library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error];
        MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.vertexFunction = [library newFunctionWithName:@"v"], descriptor.fragmentFunction = [library newFunctionWithName:@"f"];
        descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
        id<MTLRenderPipelineState> pipeline = library ? [dev newRenderPipelineStateWithDescriptor:descriptor error:&error] : nil;
        if (!pipeline) return FAIL(bug, "%s: %s: %s", name, kForms[f].name, error.localizedDescription.UTF8String);
        id<MTLTexture> target = texture(dev, MTLPixelFormatRGBA32Float, 1, MTLTextureUsageRenderTarget);
        id<MTLTexture> written = texture(dev, MTLPixelFormatR32Uint, 1, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        id<MTLBuffer> stored = [dev newBufferWithLength:kBufferTexels * sizeof(uint32_t) options:0];
        id<MTLBuffer> pixels = [dev newBufferWithLength:kSide * kSide * 16 options:0], texels = [dev newBufferWithLength:kSide * kSide * 4 options:0];
        cb = [queue commandBuffer];
        [[cb renderCommandEncoderWithDescriptor:passOn(written, 0, MTLClearColorMake(0, 0, 0, 0))] endEncoding];
        id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:passOn(target, 0, MTLClearColorMake(0, 0, 0, 0))];
        [encoder setRenderPipelineState:pipeline];
        [encoder setFragmentBuffer:stored offset:0 atIndex:0], [encoder setFragmentBuffer:c offset:0 atIndex:1];
        [encoder setFragmentTexture:written atIndex:0], [encoder setFragmentTexture:levels atIndex:1];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [encoder endEncoding];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        copyOut(blit, target, pixels, 16);
        copyOut(blit, written, texels, 4);
        [blit endEncoding];
        if (!reproRun(cb)) return FAIL(bug, "%s: %s: the draw failed", name, kForms[f].name);
        const float(*pixel)[4] = pixels.contents;
        const uint32_t *inBuffer = stored.contents, *inTexture = texels.contents;
        int derivatives = 0, samples = 0, stores = 0, drawn = 0;
        float level = 0;  // the same in all pixels: whichever the middle of the triangle picks
        for (int i = 20 * kSide; i < kSide * kSide && !level; i++) if (pixel[i][2] == 1 && i % kSide > 9) level = pixel[(40 * kSide) + 10 + (discards && !pixel[40 * kSide + 10][2])][3];
        for (int i = 0; i < kSide * kSide; i++) {
            const BOOL isDrawn = pixel[i][2] == 1, hasStored = inBuffer[i] || inTexture[i];
            drawn += isDrawn;
            derivatives += isDrawn && (pixel[i][0] != 2 || pixel[i][1] != 3);
            samples += isDrawn && pixel[i][3] != level;
            stores += hasStored ? !isDrawn || kForms[f].stores == None : isDrawn && kForms[f].stores == All;
        }
        if (!drawn) return FAIL(bug, "%s: %s: nothing was drawn", name, kForms[f].name);
        if (!derivatives && !samples && !stores) continue;
        if (wrongForms++ < 4) [bad appendFormat:@"%s%s%s: of %d pixels %d derivatives, %d levels and %d stores", bad.length ? "; " : "", kForms[f].name, discards ? " after a discard" : "", drawn, derivatives, samples, stores];
    }
    if (wrongForms) return FAIL(bug, "%s: %d of %d shaders are wrong: %s", name, wrongForms, kFormCount * 2, bad.UTF8String);
    return PASS(bug, "%s: derivatives and sampled levels are right after all stores, %d shaders", name, kFormCount * 2);
}}
