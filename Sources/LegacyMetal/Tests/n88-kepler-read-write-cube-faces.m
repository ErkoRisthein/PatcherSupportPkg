// n88-kepler-read-write-cube-faces: read() of a texturecube with access::read_write gave face 0's texel for every face, since the plugin's
// library passes the face as a coordinate the GPU ignores. Fix: GeForceAIRCompat NVAIR_CUBE_READ_FACE. Checks: every texel of the six faces
// of 8x8 cubes (float, uint, int; 32- and 16-bit coordinates) read in a kernel and in a fragment function. Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kSide = 8, kFaces = 6, kTexels = kSide * kSide * kFaces, kForms = 2 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "void readBoth(texturecube<T, access::read_write> t, device float4 *out, uint i) {\n"
    "    uint2 at = uint2(i % 8, i / 8 % 8);\n"
    "    out[i * 2] = float4(t.read(at, i / 64)); out[i * 2 + 1] = float4(t.read(ushort2(at), ushort(i / 64)));\n}\n"
    "kernel void k(texturecube<T, access::read_write> t [[texture(0)]], device float4 *out [[buffer(0)]], uint i [[thread_position_in_grid]]) { readBoth(t, out, i); }\n"
    "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"
    "fragment void f(texturecube<T, access::read_write> t [[texture(0)]], device float4 *out [[buffer(0)]], float4 at [[position]]) { readBoth(t, out, uint(at.y) * 64 + uint(at.x)); }\n";

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n88-kepler-read-write-cube-faces";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        if (dev.readWriteTextureSupport == MTLReadWriteTextureTierNone) return SKIP(bug, "%s has no read_write textures", name);
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        const struct { const char *type; MTLPixelFormat format; } kinds[] = {{"float", MTLPixelFormatR32Float}, {"uint", MTLPixelFormatR32Uint}, {"int", MTLPixelFormatR32Sint}};
        int wrong = 0, checked = 0;
        NSString *first = nil;
        for (int k = 0; k < 3; k++) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:kinds[k].format size:kSide mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            td.storageMode = MTLStorageModePrivate;
            id<MTLTexture> cube = [dev newTextureWithDescriptor:td];
            id<MTLBuffer> data = [dev newBufferWithLength:kTexels * 4 options:MTLResourceStorageModeShared];
            for (int i = 0; i < kTexels; i++) {
                if (k) ((int32_t *)data.contents)[i] = 1000 + i;
                else ((float *)data.contents)[i] = 1000 + i;
            }
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            for (NSUInteger face = 0; face < kFaces; face++)
                [blit copyFromBuffer:data sourceOffset:face * kSide * kSide * 4 sourceBytesPerRow:kSide * 4 sourceBytesPerImage:kSide * kSide * 4 sourceSize:MTLSizeMake(kSide, kSide, 1)
                           toTexture:cube destinationSlice:face destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            [cb commit];

            NSError *err = nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithFormat:@"%@typedef %s T;\n%@", reproUniqueComment(), kinds[k].type, kSource] options:nil error:&err];
            id<MTLComputePipelineState> kernel = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err];
            MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
            rd.vertexFunction = [lib newFunctionWithName:@"whole"];
            rd.fragmentFunction = [lib newFunctionWithName:@"f"];
            rd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            rd.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
            id<MTLRenderPipelineState> draw = kernel ? [dev newRenderPipelineStateWithDescriptor:rd error:&err] : nil;
            if (!draw) return FAIL(bug, "%s: %s: %s", name, kinds[k].type, err.localizedDescription.UTF8String);
            for (int isDraw = 0; isDraw < 2; isDraw++) {
                id<MTLBuffer> out = [dev newBufferWithLength:kTexels * kForms * 16 options:MTLResourceStorageModeShared];
                cb = [queue commandBuffer];
                if (isDraw) {
                    td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:kTexels / 64 mipmapped:NO];
                    td.usage = MTLTextureUsageRenderTarget;
                    td.storageMode = MTLStorageModePrivate;
                    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
                    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                    [re setRenderPipelineState:draw];
                    [re setFragmentTexture:cube atIndex:0];
                    [re setFragmentBuffer:out offset:0 atIndex:0];
                    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [re endEncoding];
                } else {
                    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                    [ce setComputePipelineState:kernel];
                    [ce setTexture:cube atIndex:0];
                    [ce setBuffer:out offset:0 atIndex:0];
                    [ce dispatchThreadgroups:MTLSizeMake(kTexels / 32, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
                    [ce endEncoding];
                }
                if (!reproRun(cb)) return FAIL(bug, "%s: %s: command buffer failed", name, kinds[k].type);
                const float *o = out.contents;
                for (int i = 0; i < kTexels * kForms; i++, checked++) {
                    const float want = 1000 + i / kForms;
                    if (o[i * 4] == want) continue;
                    if (!wrong++) first = [NSString stringWithFormat:@"%s %s, face %d: got %g, want %g", isDraw ? "fragment" : "kernel", kinds[k].type, i / kForms / 64, o[i * 4], want];
                }
            }
        }
        if (wrong) return FAIL(bug, "%s: %d of %d reads wrong, first %s", name, wrong, checked, first.UTF8String);
        return PASS(bug, "%s: %d reads of read_write cubes see their face", name, checked);
    }
}
