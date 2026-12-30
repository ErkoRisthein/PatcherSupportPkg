// n73-kepler-helper-arrays: a helper thread can find another thread's old value in a private array with a variable index on Kepler, so at a
// triangle's edge the derivative, the mip level or the neighbor's copy of such a value was wrong. Fix: GeForceAIRCompat, NVAIR_HELPER_ARRAYS_FIX
// (small arrays stay in registers).
// Checks: in every pixel of a slanted triangle, what comes of a value that went through an array is what comes of the value itself: for
// arrays of scalars, vectors, structs and arrays, cleared, written in a loop, by lane and indexed with an element of their own, for an array
// in a struct, a matrix and a vector. Argument: GPU name.
#import "repro.h"

static const char *const bug = "n73-kepler-helper-arrays";
enum { kSide = 64, kKinds = 13 };
static const struct { const char *name, *shader; } kKind[kKinds] = {  // c: 0 to 15 twice, so that the compiler can't tell that b[c[19]] is b[c[3]]
    {"dfdx and dfdy of a float2", "float2 b[8]; b[c[3]] = p.xy; b[c[5]] = 7; float2 k = b[c[19]]; got = float4(k, dfdx(k.x), dfdy(k.y)); want = float4(p.xy, 1, 1);"},
    {"the mip level of a sample", "float2 b[4]; b[c[2]] = p.xy / 64; b[c[1]] = 0; got = t.sample(s, b[c[18]]); want = t.sample(s, p.xy / 64);"},
    {"fwidth of a float from a cleared array", "float b[16] = {}; b[c[9]] = p.x * 3 + p.y; b[c[4]] += b[c[25]]; got = float4(b[c[20]], fwidth(b[c[20]]), 0, 0); want = float4(p.x * 3 + p.y, 4, 0, 0);"},
    {"a lane of a float4", "float4 b[4] = {}; b[c[1]] = p; b[c[1]].z = p.x * 2; got = float4(dfdx(b[c[17]].z), dfdy(b[c[17]].y), b[c[18]].x, 1); want = float4(2, 1, 0, 1);"},
    {"an array written in a loop", "half b[5]; for (int n = 0; n < 5; n++) b[c[n]] = half(p.x) * n; got = float4(dfdx(b[c[20]]), dfdy(b[c[19]]), b[c[18]], 1); want = float4(4, 0, half(p.x) * 2, 1);"},
    {"an index from the array itself", "uint b[8] = {}; b[c[2]] = uint(p.x) & 7; b[c[1]] = c[2]; uint k = b[b[c[17]]]; got = float4(k, dfdx(float(k)), 0, 1); want = float4(uint(p.x) & 7, dfdx(float(uint(p.x) & 7)), 0, 1);"},
    {"a neighbor's value", "uint b[8]; b[c[6]] = uint(p.x) + uint(p.y) * 64; b[c[0]] = 9; got = simd_shuffle_xor(b[c[22]], ushort(1)); want = simd_shuffle_xor(uint(p.x) + uint(p.y) * 64, ushort(1));"},
    {"metal::array", "array<float2, 6> b; for (int n = 0; n < 6; n++) b[c[n]] = p.xy * n; got = float4(dfdx(b[c[19]]), dfdy(b[c[18]])); want = float4(3, 0, 0, 2);"},
    {"an array of structs", "struct S { float2 a; uint z; } b[6]; for (int n = 0; n < 6; n++) { b[c[n]].a = p.xy * n; b[c[n]].z = uint(p.x) * n; } got = float4(dfdx(b[c[19]].a.x), dfdy(b[c[20]].a.y), b[c[18]].z, 1); want = float4(3, 4, uint(p.x) * 2, 1);"},
    {"an array in a struct", "struct S { float w[4]; half3 e; } b = {}; b.w[c[2]] = p.y; b.e = half3(p.xyz); got = float4(dfdy(b.w[c[18]]), b.w[c[17]], dfdx(b.e.x), 1); want = float4(1, 0, 1, 1);"},
    {"a matrix's column", "float3x3 b = float3x3(p.xyz, p.yxz, p.zxy); b[c[1]] += p.xxx; got = float4(dfdx(b[c[17]].x), dfdy(b[c[17]].x), dfdx(b[c[16]].x), 1); want = float4(1, 1, 1, 1);"},
    {"two dimensions", "float b[4][3]; for (int n = 0; n < 12; n++) b[c[n / 3]][c[n % 3]] = p.x * n; got = float4(dfdx(b[c[18]][c[17]]), b[c[19]][c[18]], 0, 1); want = float4(7, p.x * 11, 0, 1);"},
    {"a vector's lane by index", "float4 b = p; b[c[2]] = p.x * 5; got = float4(dfdx(b[c[18]]), dfdy(b[c[17]]), 0, 1); want = float4(5, 1, 0, 1);"},
};

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        uint32_t numbers[32];
        for (int i = 0; i < 32; i++) numbers[i] = i & 15;
        id<MTLBuffer> back = [dev newBufferWithLength:kSide * kSide * 16 options:0];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:kSide height:kSide mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [dev newTextureWithDescriptor:td];
        td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:256 mipmapped:YES];
        td.storageMode = MTLStorageModeManaged;
        id<MTLTexture> levels = [dev newTextureWithDescriptor:td];  // each level a gray of its own
        for (NSUInteger l = 0; l < levels.mipmapLevelCount; l++) {
            NSMutableData *gray = [NSMutableData dataWithLength:(256 >> l) * (256 >> l) * 4];
            memset(gray.mutableBytes, (int)(20 + 25 * l), gray.length);
            [levels replaceRegion:MTLRegionMake2D(0, 0, 256 >> l, 256 >> l) mipmapLevel:l withBytes:gray.bytes bytesPerRow:(256 >> l) * 4];
        }
        NSMutableString *wrongKinds = [NSMutableString new];
        int pixels = 0;
        for (int kind = 0; kind < kKinds; kind++) {
            NSString *src = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n"
                "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 0.9 : -0.97, i == 2 ? 0.95 : i ? -0.3 : -0.9, 0, 1); }\n"
                "fragment float4 f(float4 p [[position]], device const uint *c [[buffer(0)]], texture2d<float> t [[texture(0)]]) {\n"
                "    constexpr sampler s(filter::linear, mip_filter::linear, address::repeat); float4 got, want;\n    %s\n"
                "    return float4(got.xy, any(abs(got - want) > 0.01) ? 2 : 1, want.x);\n}\n", reproUniqueComment(), kKind[kind].shader];
            id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
            if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"v"];
            pd.fragmentFunction = [lib newFunctionWithName:@"f"];
            pd.colorAttachments[0].pixelFormat = target.pixelFormat;
            id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
            if (!pipeline) return FAIL(bug, "%s: %s: pipeline: %s", name, kKind[kind].name, err.localizedDescription.UTF8String);
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = target;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:pass];
            [r setRenderPipelineState:pipeline];
            [r setFragmentBytes:numbers length:sizeof numbers atIndex:0];
            [r setFragmentTexture:levels atIndex:0];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [r endEncoding];
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
                      toBuffer:back destinationOffset:0 destinationBytesPerRow:kSide * 16 destinationBytesPerImage:kSide * kSide * 16];
            [b endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: %s: the command buffer failed", name, kKind[kind].name);
            const float *out = back.contents;
            int drawn = 0, wrong = 0, first = -1;
            for (int i = 0; i < kSide * kSide; i++) {
                if (out[i * 4 + 2] == 0) continue;
                drawn++;
                if (out[i * 4 + 2] != 1 && !wrong++) first = i;
            }
            pixels += drawn;
            if (drawn < 1000) return FAIL(bug, "%s: only %d pixels drawn", name, drawn);
            if (wrong) [wrongKinds appendFormat:@"%s%s: %d of %d pixels, the first (%d,%d) got %g %g", wrongKinds.length ? "; " : "", kKind[kind].name, wrong, drawn, first % kSide,
                                                first / kSide, out[first * 4], out[first * 4 + 1]];
        }
        if (wrongKinds.length) return FAIL(bug, "%s: wrong at the edge: %s", name, wrongKinds.UTF8String);
        return PASS(bug, "%s: %d pixels get the same from a value in a private array as from the value itself", name, pixels);
    }
}
