// n126-level-queries: calculate_clamped_lod and calculate_unclamped_lod, which Vulkan's textureQueryLod becomes in MoltenVK. Kepler's compiler plugin refused
// every function that uses them ("The Kepler backend does not support air.calculate_clamped_lod_texture_2d"). Fix: GeForceAIRCompat, NVAIR_LEVEL_QUERIES.
// Every level of the textures holds its own number, so a sample with a linear mip filter returns the level that the GPU took. The clamped query has to say the
// same, also with a sampler that has limits of its own. So does the unclamped one where that level lies within the texture's; outside of them it has to be near
// the level from Vulkan's formula, which GPUs approximate for turned steps (an M3 is up to 0.28 off). For nine kinds of textures, with steps that are straight,
// turned and different in x and y. Argument: GPU name (default: NVIDIA).
#import "repro.h"
#include <math.h>

static const char *const bug = "n126-level-queries";
enum { Side = 16, Steps = 40, Width = 128, Height = 64, Depth = 32, Levels = 8 };
static const struct { const char *type; MTLTextureType shape; BOOL isDepth; int axes; const char *at; } kKinds[] = {  // axes 0: a cube
    {"texture2d<float>", MTLTextureType2D, NO, 2, "r.xy"}, {"texture2d_array<float>", MTLTextureType2DArray, NO, 2, "r.xy"}, {"texture3d<float>", MTLTextureType3D, NO, 3, "r"},
    {"texturecube<float>", MTLTextureTypeCube, NO, 0, "r"}, {"texturecube_array<float>", MTLTextureTypeCubeArray, NO, 0, "r"}, {"depth2d<float>", MTLTextureType2D, YES, 2, "r.xy"},
    {"depth2d_array<float>", MTLTextureType2DArray, YES, 2, "r.xy"}, {"depthcube<float>", MTLTextureTypeCube, YES, 0, "r"}, {"depthcube_array<float>", MTLTextureTypeCubeArray, YES, 0, "r"},
};
typedef struct { float from[4], x[4], y[4]; } Step;

static NSString *source(int k) {
    const BOOL isArray = strstr(kKinds[k].type, "array") != NULL;
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "constexpr sampler s(filter::linear, mip_filter::linear, address::repeat), limited(filter::linear, mip_filter::linear, address::repeat, lod_clamp(1.5, 3.25));\n"
        "struct Step { float4 from, x, y; };\n"
        "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "struct Out { float4 a [[color(0)]], b [[color(1)]]; };\n"
        "fragment Out f(float4 p [[position]], %s t [[texture(0)]], constant Step &g [[buffer(0)]]) {\n"
        "    const float2 at = p.xy - %d; const float3 r = g.from.xyz + at.x * g.x.xyz + at.y * g.y.xyz;\n"
        "    return {float4(float4(t.sample(s, %s%s)).x, t.calculate_clamped_lod(s, %s), t.calculate_unclamped_lod(s, %s), 1),\n"
        "            float4(float4(t.sample(limited, %s%s)).x, t.calculate_clamped_lod(limited, %s), t.calculate_unclamped_lod(limited, %s), 1)};\n}\n",
        kKinds[k].type, Side / 2, kKinds[k].at, isArray ? ", 1" : "", kKinds[k].at, kKinds[k].at, kKinds[k].at, isArray ? ", 1" : "", kKinds[k].at, kKinds[k].at];
}
// A texture whose level n holds n (a depth texture: n / 8)
static id<MTLTexture> levels(id<MTLDevice> dev, id<MTLCommandQueue> queue, int k) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    const BOOL isCube = !kKinds[k].axes;
    d.textureType = kKinds[k].shape; d.pixelFormat = kKinds[k].isDepth ? MTLPixelFormatDepth32Float : MTLPixelFormatR32Float; d.storageMode = MTLStorageModePrivate;
    d.width = Width; d.height = isCube ? Width : Height; d.depth = kKinds[k].axes == 3 ? Depth : 1; d.arrayLength = strstr(kKinds[k].type, "array") ? 2 : 1;
    d.mipmapLevelCount = Levels; d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> t = [dev newTextureWithDescriptor:d];
    id<MTLBuffer> numbers = [dev newBufferWithLength:Levels * Width * Width * Depth * 4 options:0];
    for (size_t n = 0; n < Levels; n++) for (size_t i = 0; i < Width * Width * Depth; i++) ((float *)numbers.contents)[n * Width * Width * Depth + i] = kKinds[k].isDepth ? n / 8.0f : n;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> encoder = [commands blitCommandEncoder];
    for (NSUInteger n = 0; n < Levels; n++) for (NSUInteger slice = 0; slice < d.arrayLength * (isCube ? 6 : 1); slice++) {
        const NSUInteger w = MAX(d.width >> n, 1), h = MAX(d.height >> n, 1);
        [encoder copyFromBuffer:numbers sourceOffset:n * Width * Width * Depth * 4 sourceBytesPerRow:Width * 4 sourceBytesPerImage:Width * 4 * h
                     sourceSize:MTLSizeMake(w, h, MAX(d.depth >> n, 1)) toTexture:t destinationSlice:slice destinationLevel:n destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
    [encoder endEncoding];
    return reproRun(commands) ? t : nil;
}
// A cube's level is only what the formula says if the four pixels that it comes from are on the same face, +X here: at the coarse levels they aren't everywhere
static BOOL quadOnFace(const Step *s, int px, int py) {
    for (int i = 0; i < 4; i++) {
        const double x = (px & ~1) + (i & 1) - Side / 2 + 0.5, y = (py & ~1) + (i >> 1) - Side / 2 + 0.5;
        for (int a = 1; a < 3; a++) if (fabs(s->from[a] + x * s->x[a] + y * s->y[a]) > 0.95) return NO;
    }
    return YES;
}
// Vulkan's level for the two steps (flat textures and 3D ones)
static double formula(int k, const Step *s) {
    const double size[3] = {Width, Height, Depth};
    double x = 0, y = 0;
    for (int a = 0; a < kKinds[k].axes; a++) x += pow(s->x[a] * size[a], 2), y += pow(s->y[a] * size[a], 2);
    return log2(sqrt(fmax(x, y)));
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *const name = dev.name.UTF8String;
    const BOOL isKepler = [dev.name containsString:@"NVIDIA"];
    if (!isKepler && ([dev respondsToSelector:@selector(supportsQueryTextureLOD)] ? !dev.supportsQueryTextureLOD : YES)) return SKIP(bug, "%s can't say which level a sample takes", name);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:Side height:Side mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> targets[2] = {[dev newTextureWithDescriptor:td], [dev newTextureWithDescriptor:td]};
    id<MTLBuffer> out = [dev newBufferWithLength:2 * Side * Side * 16 options:0];
    double worst[4] = {0, 0, 0, 0};  // how far from the sample's: the clamped one, without and with a sampler's limits, the unclamped one; and that one from the formula
    NSUInteger compared = 0;
    for (int k = 0; k < (int)(sizeof kKinds / sizeof *kKinds); k++) @autoreleasepool {
        NSError *error = nil;
        id<MTLLibrary> library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source(k)] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: %s: %s", name, kKinds[k].type, error.localizedDescription.UTF8String);
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"v"]; d.fragmentFunction = [library newFunctionWithName:@"f"];
        d.colorAttachments[0].pixelFormat = d.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA32Float;
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:d error:&error];
        if (!pipeline) return FAIL(bug, "%s: %s: %s", name, kKinds[k].type, error.localizedDescription.UTF8String);
        id<MTLTexture> texture = levels(dev, queue, k);
        if (!texture) return FAIL(bug, "%s: %s: GPU error while its levels were filled", name, kKinds[k].type);
        for (int i = 0; i < Steps; i++) @autoreleasepool {
            // the level goes from -2.5 to 7.25; the steps are straight (i % 4 = 0), only in y, turned, or turned and longer in x
            const double size = pow(2, -2.5 + i * 0.25) / Width, angle = i % 4 > 1 ? 0.3 + i * 0.37 : 0, longer = i % 4 == 3 ? 1.7 : 1, x = i % 4 == 1 ? 0.25 : longer;
            Step s = {{0.37f, 0.41f, 0.43f, 0}, {(float)(size * x * cos(angle)), (float)(size * x * sin(angle)), 0, 0}, {(float)(-size * sin(angle)), (float)(size * cos(angle)), 0, 0}};
            if (kKinds[k].axes == 3) s.x[2] = (float)(size * 0.5), s.y[2] = (float)(size * -0.75);
            // on the cube's +X face, around its middle: a side is 2 long there
            if (!kKinds[k].axes) s = (Step){{1, 0.05f, -0.07f, 0}, {0, 2 * s.x[0], 2 * s.x[1], 0}, {0, 2 * s.y[0], 2 * s.y[1], 0}};
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            for (int c = 0; c < 2; c++) pass.colorAttachments[c].texture = targets[c], pass.colorAttachments[c].loadAction = MTLLoadActionClear, pass.colorAttachments[c].clearColor = MTLClearColorMake(-99, -99, -99, 0), pass.colorAttachments[c].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> draw = [commands renderCommandEncoderWithDescriptor:pass];
            [draw setRenderPipelineState:pipeline];
            [draw setFragmentTexture:texture atIndex:0];
            [draw setFragmentBytes:&s length:sizeof s atIndex:0];
            [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [draw endEncoding];
            id<MTLBlitCommandEncoder> copy = [commands blitCommandEncoder];
            for (int c = 0; c < 2; c++) [copy copyFromTexture:targets[c] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(Side, Side, 1) toBuffer:out destinationOffset:c * Side * Side * 16 destinationBytesPerRow:Side * 16 destinationBytesPerImage:Side * Side * 16];
            [copy endEncoding];
            if (!reproRun(commands)) return FAIL(bug, "%s: %s: GPU error", name, kKinds[k].type);
            for (int p = 0; p < 2 * Side * Side; p++) {
                const float *o = (const float *)out.contents + p * 4;
                const int isLimited = p >= Side * Side, px = p % Side, py = p / Side % Side;
                if (o[3] != 1) return FAIL(bug, "%s: %s: pixel %d,%d wasn't drawn", name, kKinds[k].type, px, py);
                if (!kKinds[k].axes && !quadOnFace(&s, px, py)) continue;
                const float *const free = (const float *)out.contents + (p % (Side * Side)) * 4;  // the same pixel without a sampler's limits
                const double taken = kKinds[k].isDepth ? o[0] * 8 : o[0], far = fabs(o[1] - taken), all = kKinds[k].isDepth ? free[0] * 8 : free[0];
                const BOOL isWithin = all > 0.02 && all < Levels - 1.02;
                const double farther = isWithin ? fabs(o[2] - all) : kKinds[k].axes ? fabs(o[2] - formula(k, &s)) : 0;
                compared++;
                if (getenv("SHOW") && px == 7 && py == 7) printf("%-26s %s step %2d: taken %7.4f clamped %7.4f unclamped %7.4f formula %7.4f\n", kKinds[k].type, isLimited ? "limited" : "       ", i, taken, o[1], o[2], kKinds[k].axes ? formula(k, &s) : NAN);
                if (!(far <= worst[isLimited])) worst[isLimited] = far;
                if (!(farther <= worst[isWithin ? 2 : 3])) worst[isWithin ? 2 : 3] = farther;
            }
        }
    }
    const double limit = 0.05;
    if (!(worst[0] <= limit && worst[1] <= limit && worst[2] <= limit && worst[3] <= 0.5))
        return FAIL(bug, "%s: the clamped level is up to %.4f from the one that the sample took, %.4f with a sampler's limits; the unclamped one %.4f, and %.4f from the formula outside of the texture's levels", name, worst[0], worst[1], worst[2], worst[3]);
    return PASS(bug, "%s: %lu levels right (within %.4f, %.4f with a sampler's limits, the unclamped ones %.4f; outside of the texture's levels %.4f from the formula)", name, (unsigned long)compared, worst[0], worst[1], worst[2], worst[3]);
} }
