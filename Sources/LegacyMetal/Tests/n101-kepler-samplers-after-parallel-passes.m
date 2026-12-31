// n101-kepler-samplers-after-parallel-passes: after a parallel render pass, everything later in the same command buffer read the samplers written in its
// shaders (constexpr sampler) from the sampler store of the pass's last part on Kepler: textures lost their mip levels, for one. Checks kernels and
// fragment functions with such samplers and with the app's, after passes whose parts use none or many samplers of their own, with other work before the pass
// and between it and the check. Fix: LegacyMetalCompat, item 107, LEGACY_METAL_KEPLER_PARALLEL_SAMPLERS. Argument: GPU name (default: NVIDIA).
#import "repro.h"

static NSString *const kSource = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "constexpr sampler levels(mip_filter::nearest);\n"  // the checks': level 2 of the texture holds 12
    "#define SAMPLER(n, a) constexpr sampler n(address::a, lod_clamp(0, 0));\n"
    "SAMPLER(s0, clamp_to_edge) SAMPLER(s1, repeat) SAMPLER(s2, mirrored_repeat) SAMPLER(s3, clamp_to_zero)\n"
    "constexpr sampler s4(filter::linear, lod_clamp(0, 0)), s5(filter::linear, address::repeat, lod_clamp(0, 0));\n"
    "constexpr sampler s6(mag_filter::linear, lod_clamp(0, 0)), s7(min_filter::linear, lod_clamp(0, 0));\n"
    "static float many(texture2d<float> t) {\n"
    "    const float2 p(0.5);\n"
    "    return (t.sample(s0, p) + t.sample(s1, p) + t.sample(s2, p) + t.sample(s3, p) + t.sample(s4, p) + t.sample(s5, p) + t.sample(s6, p) + t.sample(s7, p)).x;\n"
    "}\n"
    "kernel void own(texture2d<float> t [[texture(0)]], device float *to [[buffer(0)]]) { *to = t.sample(levels, float2(0.5), level(2)).x; }\n"
    "kernel void app(texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], device float *to [[buffer(0)]]) { *to = t.sample(s, float2(0.5), level(2)).x; }\n"
    "kernel void cube(texturecube<float> t [[texture(0)]], device float *to [[buffer(0)]]) { *to = t.read(uint2(1), 3, 2).x; }\n"
    "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
    "fragment float4 ownPixel(texture2d<float> t [[texture(0)]]) { return t.sample(levels, float2(0.5), level(2)); }\n"
    "fragment float4 appPixel(texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return t.sample(s, float2(0.5), level(2)); }\n"
    "fragment float4 cubePixel(texturecube<float> t [[texture(0)]]) { return t.read(uint2(1), 3, 2); }\n"
    "fragment float4 manyPixel(texture2d<float> t [[texture(0)]]) { return many(t); }\n"
    "fragment float4 nonePixel() { return 1; }\n";
enum { kOwn, kApp, kCube, kReads };
static const char *const kReadNames[] = {"a sampler of the shader's", "a sampler of the app's", "read() of a cube"};

int main(int argc, char **argv) { @autoreleasepool {
    const char *const bug = "n101-kepler-samplers-after-parallel-passes";
    id<MTLDevice> device = reproDevice(argc, argv, "NVIDIA");
    if (!device) return SKIP(bug, "no such GPU");
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s", error.localizedDescription.UTF8String);
    NSMutableArray<id<MTLComputePipelineState>> *kernels = [NSMutableArray array];
    NSMutableArray<id<MTLRenderPipelineState>> *passes = [NSMutableArray array];
    for (NSString *name in @[@"own", @"app", @"cube"]) {
        id<MTLComputePipelineState> p = [device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:&error];
        if (!p) return FAIL(bug, "%s", error.localizedDescription.UTF8String);
        [kernels addObject:p];
    }
    for (NSString *name in @[@"ownPixel", @"appPixel", @"cubePixel", @"nonePixel", @"manyPixel"]) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"full"], d.fragmentFunction = [library newFunctionWithName:name];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
        id<MTLRenderPipelineState> p = [device newRenderPipelineStateWithDescriptor:d error:&error];
        if (!p) return FAIL(bug, "%s", error.localizedDescription.UTF8String);
        [passes addObject:p];
    }
    MTLSamplerDescriptor *mipmapped = [MTLSamplerDescriptor new];
    mipmapped.mipFilter = MTLSamplerMipFilterNearest;
    id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:mipmapped];
    NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];  // 2D, cube; each level holds 10 + its number
    for (int cube = 0; cube < 2; cube++) {
        MTLTextureDescriptor *d = cube ? [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatR32Float size:16 mipmapped:YES]
                                       : [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:16 height:16 mipmapped:YES];
        d.storageMode = MTLStorageModeManaged;
        [textures addObject:[device newTextureWithDescriptor:d]];
        for (NSUInteger level = 0; level < 5; level++)
            for (NSUInteger face = 0; face < (cube ? 6 : 1); face++) {
                float values[256];
                for (int i = 0; i < 256; i++) values[i] = 10 + level;
                [textures[(NSUInteger)cube] replaceRegion:MTLRegionMake2D(0, 0, 16 >> level, 16 >> level) mipmapLevel:level slice:face withBytes:values bytesPerRow:64 >> level bytesPerImage:0];
            }
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:16 height:16 mipmapped:NO];
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> target = [device newTextureWithDescriptor:d];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandQueue> queue = [device newCommandQueue];
    static const char *const kBetween[] = {"right after it", "after a kernel", "after a pass", "after a copy"};
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (int before = 0; before < 2; before++) for (int parts = 1; parts < 4; parts += 2) for (int many = 0; many < 2; many++) for (int between = 0; between < 4; between++) @autoreleasepool {
        id<MTLBuffer> found = [device newBufferWithLength:256 * 2 * kReads + 256 options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        void (^kernel)(int, NSUInteger) = ^(int read, NSUInteger offset) {
            id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
            [encoder setComputePipelineState:kernels[(NSUInteger)read]];
            [encoder setTexture:textures[read == kCube] atIndex:0];
            [encoder setSamplerState:sampler atIndex:0];
            [encoder setBuffer:found offset:offset atIndex:0];
            [encoder dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            [encoder endEncoding];
        };
        void (^draw)(id<MTLRenderCommandEncoder>, NSUInteger) = ^(id<MTLRenderCommandEncoder> encoder, NSUInteger which) {
            [encoder setRenderPipelineState:passes[which]];
            [encoder setFragmentTexture:textures[which == kCube] atIndex:0];
            [encoder setFragmentSamplerState:sampler atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [encoder endEncoding];
        };
        void (^copy)(NSUInteger) = ^(NSUInteger offset) {
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:found
                     destinationOffset:offset destinationBytesPerRow:256 destinationBytesPerImage:256];
            [blit endEncoding];
        };
        const NSUInteger unused = 256 * 2 * kReads;
        if (before) kernel(kOwn, unused), draw([commands renderCommandEncoderWithDescriptor:pass], kOwn);
        id<MTLParallelRenderCommandEncoder> parallel = [commands parallelRenderCommandEncoderWithDescriptor:pass];
        for (int part = 0; part < parts; part++) draw([parallel renderCommandEncoder], kReads + (NSUInteger)many);
        [parallel endEncoding];
        if (between == 1) kernel(kApp, unused);
        if (between == 2) draw([commands renderCommandEncoderWithDescriptor:pass], kReads);
        if (between == 3) copy(unused);
        for (int read = 0; read < kReads; read++) {
            kernel(read, 256 * (NSUInteger)read);
            draw([commands renderCommandEncoderWithDescriptor:pass], (NSUInteger)read);
            copy(256 * (NSUInteger)(kReads + read));
        }
        [commands commit];
        [commands waitUntilCompleted];
        if (commands.error) return FAIL(bug, "%s", commands.error.localizedDescription.UTF8String);
        for (int i = 0; i < 2 * kReads; i++) {
            const float value = *(const float *)((const char *)found.contents + 256 * i);
            checks++;
            if (value == 12) continue;
            if (!failures++) first = [NSString stringWithFormat:@"%s in a %s, %s, %d part(s) with %s: %g, not 12", kReadNames[i % kReads], i < kReads ? "kernel" : "fragment function",
                                                                kBetween[between], parts, many ? "eight samplers" : "no sampler", value];
        }
    }
    if (failures) return FAIL(bug, "%s: %d of %d reads after a parallel pass wrong, first %s", device.name.UTF8String, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d reads after a parallel pass right", device.name.UTF8String, checks);
}}
