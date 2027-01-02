// n56-kepler-msl32-coherence: MSL 3.2's coherent(device) buffers, memory_coherence_device textures and
// atomic_thread_fence are AIR that Kepler's compiler plugin has no code for: such a kernel ran and wrote nothing.
// Fix: GeForceAIRCompat makes them volatile accesses, the plain texture operations and memory barriers
// (NVAIR_COHERENT_FIX). Checks reads and writes of uint, float4, half2 and uchar buffers, and of 2D, 3D, 2D-array and
// buffer textures, with device fences between them. Argument: GPU name (default: NVIDIA).
#import "repro.h"

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void k(coherent(device) device uint *a [[buffer(0)]], coherent(device) device float4 *f [[buffer(1)]],\n"
    "              coherent(device) device half2 *h [[buffer(2)]], coherent(device) device uchar *c [[buffer(3)]],\n"
    "              texture2d<float, access::read_write, memory_coherence_device> t [[texture(0)]],\n"
    "              texture3d<uint, access::read_write, memory_coherence_device> v [[texture(1)]],\n"
    "              texture2d_array<float, access::read_write, memory_coherence_device> w [[texture(2)]],\n"
    "              texture_buffer<uint, access::read_write, memory_coherence_device> b [[texture(3)]],\n"
    "              uint i [[thread_position_in_grid]]) {\n"
    "    a[i + 64] = a[i] * 3 + 1; f[i + 64] = f[i] * 2; h[i + 64] = h[i] + 1; c[i + 64] = c[i] ^ 0x55;\n"
    "    t.write(float4(i + 0.5), uint2(i, 0));\n"
    "    v.write(uint4(i * 5), uint3(i, 0, 1)); w.write(float4(i * 7), uint2(i, 0), 2); b.write(uint4(i * 11), i);\n"
    "    atomic_thread_fence(mem_flags::mem_device | mem_flags::mem_texture, memory_order_seq_cst, thread_scope_device);\n"
    "    t.fence(); v.fence(); w.fence(); b.fence();\n"
    "    a[i + 128] = uint(t.read(uint2(i, 0)).x * 2); a[i + 192] = v.read(uint3(i, 0, 1)).x;\n"
    "    a[i + 256] = uint(w.read(uint2(i, 0), 2).x); a[i + 320] = b.read(i).x;\n"
    "}\n";

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n56-kepler-msl32-coherence";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    if (!reproMacOSKnowsMSL32()) return SKIP(bug, "Metal 3.2 came with macOS 15");
    const char *name = dev.name.UTF8String;
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = (MTLLanguageVersion)0x30002;  // MTLLanguageVersion3_2
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:options error:&err];
    if (!lib) return FAIL(bug, "%s: compile: %s", name, err.localizedDescription.UTF8String);
    id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err];
    if (!ps) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
    enum { N = 64 };
    id<MTLBuffer> a = [dev newBufferWithLength:N * 6 * 4 options:MTLResourceStorageModeShared], f = [dev newBufferWithLength:N * 2 * 16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> h = [dev newBufferWithLength:N * 2 * 4 options:MTLResourceStorageModeShared], c = [dev newBufferWithLength:N * 2 options:MTLResourceStorageModeShared];
    uint32_t *ap = a.contents;
    float *fp = f.contents;
    _Float16 *hp = h.contents;
    uint8_t *cp = c.contents;
    for (int i = 0; i < N; i++) {
        ap[i] = i * 1000003u;
        cp[i] = (uint8_t)(i * 37);
        for (int k = 0; k < 4; k++) fp[i * 4 + k] = i + k * 0.25f;
        for (int k = 0; k < 2; k++) hp[i * 2 + k] = (_Float16)(i * 2 + k);
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    td.storageMode = MTLStorageModePrivate;
    td.width = N, td.height = 2, td.pixelFormat = MTLPixelFormatR32Float;  // what family-1 GPUs read and write in one shader
    id<MTLTexture> t = [dev newTextureWithDescriptor:td];
    td.textureType = MTLTextureType2DArray, td.arrayLength = 3;
    id<MTLTexture> w = [dev newTextureWithDescriptor:td];
    td.textureType = MTLTextureType3D, td.arrayLength = 1, td.depth = 2, td.pixelFormat = MTLPixelFormatR32Uint;
    id<MTLTexture> v = [dev newTextureWithDescriptor:td];
    MTLTextureDescriptor *bd = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:N
        resourceOptions:MTLResourceStorageModePrivate usage:MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite];
    id<MTLTexture> b = [dev newTextureWithDescriptor:bd];
    if (!t || !w || !v || !b) return FAIL(bug, "%s: a texture is nil", name);
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:ps];
    id<MTLBuffer> buffers[4] = {a, f, h, c};
    id<MTLTexture> textures[4] = {t, v, w, b};
    for (int i = 0; i < 4; i++) [e setBuffer:buffers[i] offset:0 atIndex:i], [e setTexture:textures[i] atIndex:i];
    [e dispatchThreadgroups:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [e endEncoding];
    if (!reproRun(cb)) return FAIL(bug, "%s: command buffer failed", name);
    for (uint32_t i = 0; i < N; i++) {
        struct { const char *what; double got, want; } checks[] = {
            {"uint buffer", ap[i + N], (uint32_t)(i * 1000003u * 3u + 1u)}, {"float4 buffer", fp[(i + N) * 4 + 3], (i + 0.75f) * 2},
            {"half2 buffer", (double)hp[(i + N) * 2 + 1], i * 2 + 2}, {"uchar buffer", cp[i + N], (uint8_t)(i * 37) ^ 0x55},
            {"2D texture", ap[i + 2 * N], i * 2 + 1}, {"3D texture", ap[i + 3 * N], i * 5}, {"2D array", ap[i + 4 * N], i * 7}, {"texture buffer", ap[i + 5 * N], i * 11}};
        for (size_t k = 0; k < sizeof checks / sizeof *checks; k++)
            if (checks[k].got != checks[k].want)
                return FAIL(bug, "%s: coherent %s, thread %u: %g, want %g", name, checks[k].what, i, checks[k].got, checks[k].want);
    }
    return PASS(bug, "%s: coherent(device) buffers (uint, float4, half2, uchar) and textures (2D, 3D, array, buffer) read and write right, with device fences", name);
}}
