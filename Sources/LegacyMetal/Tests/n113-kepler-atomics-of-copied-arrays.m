// n113-kepler-atomics-of-copied-arrays: texture atomics on an element of an array of textures that was passed to a function by value, or copied into a
// variable, didn't compile on Kepler ("undefined reference to air_atomic_fetch_add_explicit_texture_2d..."), while the array itself had them (item 112).
// Checks: every thread adds 1 to an element picked at a computed place, in kernels and a fragment function; the values from before must all be there once,
// and the texels hold the number of threads. Fix: GeForceAIRCompat, NVAIR_TEXTURE_ARRAY_COPIES. Argument: GPU name (default: NVIDIA).
#import "repro.h"

static const char *const kBug = "n113-kepler-atomics-of-copied-arrays";
enum { kElements = 3, kWidth = 48, kHeight = 32, kThreads = kWidth * kHeight };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "typedef array<texture2d<uint, access::read_write>, 3> Flat;\n"
    "static uint count(Flat t, uint i) { return t[i % 3].atomic_fetch_add(uint2(1, 0), 1u).x; }\n"
    "static uint twice(Flat t, uint i) { return count(t, i); }\n"
    "kernel void byValue(Flat t [[texture(2)]], device uint *old [[buffer(0)]], uint i [[thread_position_in_grid]]) { old[i] = count(t, i); }\n"
    "kernel void byValueTwice(Flat t [[texture(2)]], device uint *old [[buffer(0)]], uint i [[thread_position_in_grid]]) { old[i] = twice(t, i); }\n"
    "kernel void copied(Flat u [[texture(2)]], device uint *old [[buffer(0)]], uint i [[thread_position_in_grid]]) { const Flat t = u; old[i] = t[i % 3].atomic_fetch_add(uint2(1, 0), 1u).x; }\n"
    "vertex float4 corner(uint i [[vertex_id]]) { return float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1); }\n"
    "fragment float4 drawn(float4 at [[position]], Flat t [[texture(2)]], device uint *old [[buffer(0)]]) { const uint i = uint(at.y) * 48 + uint(at.x); old[i] = count(t, i); return 1; }\n";

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "NVIDIA");
    if (!device) return SKIP(kBug, "no such GPU");
    const char *const gpu = device.name.UTF8String;
    MTLCompileOptions *options = [MTLCompileOptions new];
    if (@available(macOS 14.0, *)) options.languageVersion = MTLLanguageVersion3_1;
    else return SKIP(kBug, "texture atomics need macOS 14");
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kSource options:options error:&error];
    if (!library) return FAIL(kBug, "%s: %s", gpu, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [device newCommandQueue];
    for (NSString *name in @[@"byValue", @"byValueTwice", @"copied", @"drawn"]) {
        const BOOL isDrawn = [name isEqualToString:@"drawn"];
        NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
        for (int e = 0; e < kElements; e++) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:2 height:2 mipmapped:NO];
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, d.storageMode = MTLStorageModeManaged;
            if (@available(macOS 14.0, *)) d.usage |= MTLTextureUsageShaderAtomic;
            [textures addObject:[device newTextureWithDescriptor:d]];
            [textures[(NSUInteger)e] replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 withBytes:(const uint32_t[4]){0} bytesPerRow:8];
        }
        id<MTLBuffer> old = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
        memset(old.contents, 0xff, kThreads * 4);
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLFunction> function = [library newFunctionWithName:name];
        if (isDrawn) {
            MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
            p.vertexFunction = [library newFunctionWithName:@"corner"], p.fragmentFunction = function, p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:p error:&error];
            if (!pipeline) return FAIL(kBug, "%s: %s: %s", gpu, name.UTF8String, error.localizedDescription.UTF8String);
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kWidth height:kHeight mipmapped:NO];
            d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = [device newTextureWithDescriptor:d], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
            [encoder setRenderPipelineState:pipeline];
            for (NSUInteger e = 0; e < kElements; e++) [encoder setFragmentTexture:textures[e] atIndex:2 + e];
            [encoder setFragmentBuffer:old offset:0 atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [encoder endEncoding];
        } else {
            id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:function error:&error];
            if (!pipeline) return FAIL(kBug, "%s: %s: %s", gpu, name.UTF8String, error.localizedDescription.UTF8String);
            id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
            [encoder setComputePipelineState:pipeline];
            for (NSUInteger e = 0; e < kElements; e++) [encoder setTexture:textures[e] atIndex:2 + e];
            [encoder setBuffer:old offset:0 atIndex:0];
            [encoder dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            [encoder endEncoding];
        }
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        for (id<MTLTexture> texture in textures) [blit synchronizeResource:texture];
        [blit endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        if (commands.error) return FAIL(kBug, "%s: %s: %s", gpu, name.UTF8String, commands.error.localizedDescription.UTF8String);
        BOOL found[kElements][kThreads / kElements] = {{NO}};
        const uint32_t *const values = old.contents;
        for (int i = 0; i < kThreads; i++) {
            if (values[i] >= kThreads / kElements || found[i % kElements][values[i]]) return FAIL(kBug, "%s: %s: thread %d found %u, twice or too many", gpu, name.UTF8String, i, values[i]);
            found[i % kElements][values[i]] = YES;
        }
        for (NSUInteger e = 0; e < kElements; e++) {
            uint32_t texels[4];
            [textures[e] getBytes:texels bytesPerRow:8 fromRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0];
            if (texels[1] != kThreads / kElements || texels[0] || texels[2] || texels[3])
                return FAIL(kBug, "%s: %s: element %lu holds %u %u %u %u, not 0 %d 0 0", gpu, name.UTF8String, e, texels[0], texels[1], texels[2], texels[3], kThreads / kElements);
        }
    }
    return PASS(kBug, "%s: atomics on elements of copied arrays right", gpu);
}}
