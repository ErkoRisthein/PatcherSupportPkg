// n89-kepler-texture-levels: a write at a level above 0, and a read of a read_write texture at one, went to level 0, since the plugin goes
// through a surface of one level and drops the level (some of RealityKit's functions and Siri's blur write so). Fix: GeForceAIRCompat
// NVAIR_TEXTURE_LEVELS and LegacyMetalCompat item 101. Checks in kernels and a fragment function: every texel of every level of 2D, 3D and
// cube textures, levels that differ per thread, levels a texture doesn't have (nothing is written), shaders with one constant level, two textures in turn in
// one encoder, an app's own buffer at the index the fix uses, and that textures go away. Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kSide = 16, kLevels = 5 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "static float4 value(uint3 p, uint level, uint base) { return float4(base + level, p.x, p.y, p.z); }\n"
    // each thread writes one texel of each level it has one in, and tries levels that don't exist
    "kernel void flat(texture2d<float, access::write> t [[texture(3)]], constant uint &base [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "    for (uint l = 0; l < 5; l++) if (all(p < (16u >> l))) t.write(value(uint3(p, 0), l, base), p, l);\n"
    "    t.write(float4(-1), p, 5 + p.x); t.write(float4(-1), p >> 1, 0x10000 + p.y); }\n"
    // the level depends on the thread: of 32 x 16 threads the left 16 x 16 have level 0, then come 8 x 8 of level 1, ...
    "kernel void mixed(texture2d<float, access::write> t [[texture(3)]], constant uint &base [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "    const ushort l = p.x < 16 ? 0 : p.x < 24 ? 1 : p.x < 28 ? 2 : p.x < 30 ? 3 : p.x < 31 ? 4 : 9;\n"
    "    p.x -= l ? 32 - (32 >> l) : 0; if (l < 5 && p.y >= (16u >> l)) return;\n"
    "    t.write(value(uint3(p, 0), l, base), ushort2(p), l); }\n"
    "kernel void deep(texture3d<float, access::write> t [[texture(3)]], constant uint &base [[buffer(0)]], uint3 p [[thread_position_in_grid]]) {\n"
    "    for (uint l = 0; l < 5; l++) if (all(p < (16u >> l))) t.write(value(p, l, base), p, l); }\n"
    "kernel void cube(texturecube<float, access::write> t [[texture(3)]], constant uint &base [[buffer(0)]], uint3 p [[thread_position_in_grid]]) {\n"
    "    for (uint l = 0; l < 5; l++) if (all(p.xy < (16u >> l)) && p.z < 6) t.write(value(p, l, base), p.xy, p.z, l); }\n"
    "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"
    "fragment void drawn(texture2d<float, access::write> t [[texture(3)]], constant uint &base [[buffer(0)]], float4 at [[position]]) {\n"
    "    const uint2 p = uint2(at.xy); for (uint l = 0; l < 5; l++) if (all(p < (16u >> l))) t.write(value(uint3(p, 0), l, base), p, l); }\n"
    "kernel void copies(texture2d<float, access::read_write> t [[texture(0)]], constant uint &unused [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "    for (uint l = 1; l < 5; l++) if (all(p < (16u >> l))) { float4 v = t.read(p, l); t.write(v + 100, p, l); } }\n"
    // one level only, known when the shader is built
    "constant uint kLevel [[function_constant(0)]];\n"
    "kernel void one(texture2d<float, access::write> t [[texture(3)]], constant uint &base [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "    if (all(p < (16u >> kLevel))) t.write(value(uint3(p, 0), kLevel, base), p, kLevel); }\n"
    "kernel void oneCopy(texture2d<float, access::read_write> t [[texture(3)]], constant uint &unused [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "    if (kLevel && all(p < (16u >> kLevel))) { float4 v = t.read(p, kLevel); t.write(v + 100, p, kLevel); } }\n"
    "kernel void apps(device float4 *out [[buffer(0)]], constant float4 *mine [[buffer(30)]], uint2 p [[thread_position_in_grid]]) { out[p.x] = mine[p.x]; }\n";

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLTexture> texture(MTLTextureType type, MTLPixelFormat format) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = type, td.pixelFormat = format;
    td.width = td.height = kSide, td.depth = type == MTLTextureType3D ? kSide : 1;
    td.mipmapLevelCount = kLevels, td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}
// How many of a texture's texels aren't what value() gives for `base` (+ `above` at levels above 0)
static int wrongTexels(id<MTLTexture> t, uint32_t base, uint32_t above, NSString **first) {
    const int lanes = t.pixelFormat == MTLPixelFormatR32Float ? 1 : 4;
    const BOOL isDeep = t.textureType == MTLTextureType3D;
    int wrong = 0;
    for (int level = 0; level < kLevels; level++) {
        const NSUInteger side = kSide >> level, depth = isDeep ? side : 1, slices = t.textureType == MTLTextureTypeCube ? 6 : 1, image = 256 * side;
        id<MTLBuffer> back = [dev newBufferWithLength:image * depth * slices options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        for (NSUInteger s = 0; s < slices; s++)
            [blit copyFromTexture:t sourceSlice:s sourceLevel:(NSUInteger)level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(side, side, depth) toBuffer:back
                destinationOffset:s * image destinationBytesPerRow:256 destinationBytesPerImage:image];
        [blit endEncoding];
        if (!reproRun(cb)) return -1;
        for (NSUInteger z = 0; z < depth * slices; z++) for (NSUInteger y = 0; y < side; y++) for (NSUInteger x = 0; x < side; x++) {
            const float *got = (const float *)((const char *)back.contents + z * image + y * 256) + x * (NSUInteger)lanes;
            const float add = level ? above : 0, want[4] = {base + (float)level + add, x + add, y + add, z + add};
            if (!memcmp(got, want, (size_t)lanes * 4)) continue;
            if (!wrong++) *first = [NSString stringWithFormat:@"level %d (%lu, %lu, %lu): got %g, want %g", level, (unsigned long)x, (unsigned long)y, (unsigned long)z, got[0], want[0]];
        }
    }
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n89-kepler-texture-levels";
        dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        queue = [dev newCommandQueue];
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:nil error:&err];
        if (!lib) return FAIL(bug, "%s: %s", name, err.localizedDescription.UTF8String);
        NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *kernels = [NSMutableDictionary new];
        for (NSString *k in @[@"flat", @"mixed", @"deep", @"cube", @"copies", @"apps"])
            if (!(kernels[k] = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:k] error:&err])) return FAIL(bug, "%s: %s: %s", name, k.UTF8String, err.localizedDescription.UTF8String);
        NSString *first = nil;
        int wrong;

        // two textures of each kind in turn in one encoder, both twice; then the app's own buffer at index 30, set before all of it
        const struct { NSString *kernel; MTLTextureType type; NSUInteger x, y, z; } kinds[] = {
            {@"flat", MTLTextureType2D, 16, 16, 1}, {@"mixed", MTLTextureType2D, 32, 16, 1}, {@"deep", MTLTextureType3D, 16, 16, 16}, {@"cube", MTLTextureTypeCube, 16, 16, 6}};
        for (int k = 0; k < 4; k++) {
            float own[16][4];
            for (int i = 0; i < 64; i++) own[i / 4][i % 4] = 0.5f + i;
            id<MTLBuffer> out = [dev newBufferWithLength:sizeof own options:MTLResourceStorageModeShared];
            id<MTLTexture> both[2] = {texture(kinds[k].type, MTLPixelFormatRGBA32Float), texture(kinds[k].type, MTLPixelFormatRGBA32Float)};
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setBytes:own length:sizeof own atIndex:30];
            [ce setComputePipelineState:kernels[kinds[k].kernel]];
            for (uint32_t turn = 0; turn < 4; turn++) {
                const uint32_t base = 1000 * turn + 10;
                [ce setTexture:both[turn & 1] atIndex:3];
                [ce setBytes:&base length:4 atIndex:0];
                [ce dispatchThreads:MTLSizeMake(kinds[k].x, kinds[k].y, kinds[k].z) threadsPerThreadgroup:MTLSizeMake(8, 4, 1)];
            }
            [ce setComputePipelineState:kernels[@"apps"]];
            [ce setBuffer:out offset:0 atIndex:0];
            [ce dispatchThreads:MTLSizeMake(16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
            [ce endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: %s: command buffer failed", name, kinds[k].kernel.UTF8String);
            for (uint32_t i = 0; i < 2; i++)
                if ((wrong = wrongTexels(both[i], 1000 * (i + 2) + 10, 0, &first))) return FAIL(bug, "%s: %s: %d texels of texture %u wrong, %s", name, kinds[k].kernel.UTF8String, wrong, i, first.UTF8String);
            if (memcmp(out.contents, own, sizeof own)) return FAIL(bug, "%s: %s: the app's own buffer 30 isn't there afterwards", name, kinds[k].kernel.UTF8String);
        }

        // shaders with one constant level: one for each level writes it, then one for each reads and writes it
        id<MTLTexture> levels = texture(MTLTextureType2D, MTLPixelFormatR32Float);
        for (int copy = 0; copy < 1 + (dev.readWriteTextureSupport != MTLReadWriteTextureTierNone); copy++) {
            const uint32_t base = 30;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            for (uint32_t level = 0; level < kLevels; level++) {
                MTLFunctionConstantValues *constants = [MTLFunctionConstantValues new];
                [constants setConstantValue:&level type:MTLDataTypeUInt atIndex:0];
                id<MTLFunction> f = [lib newFunctionWithName:copy ? @"oneCopy" : @"one" constantValues:constants error:&err];
                id<MTLComputePipelineState> p = f ? [dev newComputePipelineStateWithFunction:f error:&err] : nil;
                if (!p) return FAIL(bug, "%s: constant level %u: %s", name, level, err.localizedDescription.UTF8String);
                [ce setComputePipelineState:p];
                [ce setTexture:levels atIndex:3];
                [ce setBytes:&base length:4 atIndex:0];
                [ce dispatchThreads:MTLSizeMake(kSide, kSide, 1) threadsPerThreadgroup:MTLSizeMake(8, 4, 1)];
            }
            [ce endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: constant levels: command buffer failed", name);
            if ((wrong = wrongTexels(levels, base, copy ? 100 : 0, &first)))
                return FAIL(bug, "%s: constant levels%s: %d texels wrong, %s", name, copy ? ", read_write" : "", wrong, first.UTF8String);
        }

        // read and written at a level, and a fragment function
        MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
        rd.vertexFunction = [lib newFunctionWithName:@"whole"], rd.fragmentFunction = [lib newFunctionWithName:@"drawn"];
        rd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> draw = [dev newRenderPipelineStateWithDescriptor:rd error:&err];
        if (!draw) return FAIL(bug, "%s: fragment function: %s", name, err.localizedDescription.UTF8String);
        __weak id<MTLTexture> gone = nil;
        @autoreleasepool {
            id<MTLTexture> t = texture(MTLTextureType2D, MTLPixelFormatR32Float);
            gone = t;
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget, td.storageMode = MTLStorageModePrivate;
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
            const uint32_t base = 50;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setRenderPipelineState:draw];
            [re setFragmentTexture:t atIndex:3];
            [re setFragmentBytes:&base length:4 atIndex:0];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: fragment function: command buffer failed", name);
            if ((wrong = wrongTexels(t, base, 0, &first))) return FAIL(bug, "%s: fragment function: %d texels wrong, %s", name, wrong, first.UTF8String);
            if (dev.readWriteTextureSupport != MTLReadWriteTextureTierNone) {
                cb = [queue commandBuffer];
                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce setComputePipelineState:kernels[@"copies"]];
                [ce setTexture:t atIndex:0];
                [ce setBytes:&base length:4 atIndex:0];
                [ce dispatchThreads:MTLSizeMake(8, 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                [ce endEncoding];
                if (!reproRun(cb)) return FAIL(bug, "%s: read_write: command buffer failed", name);
                if ((wrong = wrongTexels(t, base, 100, &first))) return FAIL(bug, "%s: read_write: %d texels wrong, %s", name, wrong, first.UTF8String);
            }
        }
        for (int i = 0; i < 200 && gone; i++) [NSThread sleepForTimeInterval:0.01];
        if (gone) return FAIL(bug, "%s: a texture written at its levels isn't freed", name);
        return PASS(bug, "%s: writes and reads at a level go to that level in 2D, 3D and cube textures", name);
    }
}
