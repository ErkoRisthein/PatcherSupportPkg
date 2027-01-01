// n129-flat-walks-in-pixels: a pixel's own small array, walked as one flat list past its first row or member: (&m[0][0])[i] over a float m[3][4], which the
// compiler makes m[0][i]. Where the value gets to a derivative, a texture sample or a shuffle, GeForceAIRCompat keeps such an array in registers (n73) and took
// the index for one inside the row: a read gave another value, and a store was lost. Fix: NVAIR_HELPER_ARRAYS_FIX picks by the place in memory, and only from
// one row if the index is known to stay in it. So also the forms it knows that from: masks, remainders, limits and loops.
// The language allows such a walk only by bytes (the cases byte...); Apple's own compiler gets others wrong too, but plain rc.6 has them all right here.
// On AMD only the cases the language allows: libAMDIL902 gets the others wrong with plain rc.6 as well, and so does the M3 (ANY=1 runs them).
// Each case's lines are compiled twice, for the pixels and as C for the value to expect. Argument: GPU name (default: NVIDIA).
#import "repro.h"
#import <simd/simd.h>

static const char *const bug = "n129-flat-walks-in-pixels";
#define thread
typedef unsigned uint;
typedef simd_float4 float4;
static uint minimum(uint a, uint b) { return a < b ? a : b; }
static int between(int x, int low, int high) { return x < low ? low : x > high ? high : x; }

typedef float (*Expected)(uint x, uint y, uint n, float seed);
typedef struct { const char *name, *text; Expected expected; int count; } Case;  // count: what n is, the places of the flat list
#define ROWS float m[3][4]; for (uint k = 0; k < 12; k++) m[k / 4][k % 4] = seed + k * k; thread float *flat = &m[0][0]; (void)flat;
#define CASES \
    CASE(first, 12, ROWS return flat[(x + y) % n];) \
    CASE(second, 8, ROWS return (&m[1][0])[(x + y) % n];) \
    CASE(backwards, 12, ROWS return (&m[2][3])[-(int)((x + y) % n)];) \
    CASE(before, 12, ROWS return (&m[1][1])[(int)((x + y) % n) - 5];) \
    CASE(written, 12, ROWS flat[x % n] = 7; flat[(x * 5 + y) % n] += seed; return m[y % 3][x % 4];) \
    CASE(filled, 12, float m[3][4]; for (uint k = 0; k < n; k++) (&m[0][0])[(k + x) % n] = seed - k; return m[y % 3][x % 4];) \
    CASE(masked, 12, ROWS return m[1][x & 3] - m[2][y & 3];) \
    CASE(mask7, 12, ROWS return flat[(x + y) & 7];) \
    CASE(limited, 12, ROWS return flat[minimum(x, 11)] + m[1][minimum(y, 3)];) \
    CASE(clamped, 12, ROWS return flat[between((int)x - 5, 0, 11)] + (&m[1][0])[between((int)y - 2, -4, 7)];) \
    CASE(shifted, 12, ROWS return (&m[0][2])[(x & 31) >> 2] + flat[(y & 1) * 6 + (x & 3)];) \
    CASE(up, 12, ROWS float s = 0; for (int k = 0; k < 4; k++) s = s * 3 + m[1][k] * (k + x); return s;) \
    CASE(upto11, 12, ROWS float s = 0; for (int k = 0; k < 12; k++) s = s * 2 + flat[k] * ((k + x) & 3); return s;) \
    CASE(down, 12, ROWS float s = 0; for (int k = 7; k >= 0; k--) s = s * 2 + flat[k + (y & 3)] * ((k ^ x) & 3); return s;) \
    CASE(by2, 12, ROWS float s = 0; for (uint k = x & 1; k < 10; k += 2) s = s * 2 + (&m[0][1])[k]; return s;) \
    CASE(upton, 12, ROWS float s = 0; for (uint k = x % n; k < n; k++) s += flat[k] * (k + 1); return s;) \
    CASE(chosen, 12, ROWS return flat[x > 9 ? y + 4 : x] + m[2][x > 5 ? 3 : y & 1];) \
    CASE(ofitself, 12, int m[3][4]; for (uint k = 0; k < 12; k++) m[k / 4][k % 4] = (k * 7 + 5) % 12; thread int *flat = &m[0][0]; return seed + flat[flat[flat[(x + y) % n]]];) \
    CASE(members, 8, struct { float a[4]; float b[4]; } s; for (uint k = 0; k < 4; k++) { s.a[k] = seed + k; s.b[k] = seed * 2 - k; } return s.a[(x + y) % n];) \
    CASE(numbers, 6, struct { float a[3]; float b; float c; float d; } s; for (uint k = 0; k < 3; k++) s.a[k] = seed + k; s.b = 50; s.c = 60; s.d = 70; thread float *f = s.a; f[(x * 3 + y) % n] = 9; return f[x % n] + s.c;) \
    CASE(between4, 9, struct { float a[4]; float b; } s[3]; for (uint k = 0; k < 15; k++) { if (k % 5 < 4) s[k / 5].a[k % 5] = seed + k; else s[k / 5].b = seed * 3 + k; } return s[1].a[(int)((x + y) % n) - 4] + s[y % 3].a[x & 3];) \
    CASE(three, 12, float m[2][2][3]; for (uint k = 0; k < 12; k++) m[k / 6][k / 3 % 2][k % 3] = seed + k * k; return (&m[0][1][0])[(int)((x + y) % n) - 3] + m[1][y & 1][x % 3] + m[y & 1][0][x % 6];) \
    CASE(vectors, 4, struct { float4 a[2]; float b[8]; } s; for (uint k = 0; k < 2; k++) s.a[k] = seed + k * 5; for (uint k = 0; k < 8; k++) s.b[k] = k * k; \
         s.a[y % n].z = 90; return s.a[(x + y) % n].y + s.a[x % n].z;) \
    CASE(others, 4, struct { float a[4]; short b; short c; float4 d; } s; for (uint k = 0; k < 4; k++) s.a[k] = seed + k; s.b = 5; s.c = (short)x; s.d = seed; \
         s.a[y % n] += 3; return s.a[(x + y) % n] + s.b + s.c * s.d.x;) \
    CASE(bytes, 12, struct { unsigned char a[4]; float b[2]; } s; for (uint k = 0; k < 4; k++) s.a[k] = k * 9 + y; s.b[0] = seed; s.b[1] = x; thread unsigned char *f = s.a; \
         return f[(x + y) % n] + s.b[0];) \
    CASE(byterows, 12, unsigned char s[3][4]; for (uint k = 0; k < 12; k++) s[k / 4][k % 4] = k * 9 + y; thread unsigned char *f = (thread unsigned char *)&s; \
         return seed + f[(x + y) % n];) \
    CASE(byterowstores, 12, unsigned char s[3][4]; for (uint k = 0; k < 12; k++) s[k / 4][k % 4] = k * 9 + y; thread unsigned char *f = (thread unsigned char *)&s; \
         f[(x * 5 + y) % n] = 200; return seed + s[y % 3][x & 3];) \
    CASE(bytemembers, 9, struct { unsigned char a[4]; unsigned char b[5]; } s; for (uint k = 0; k < 4; k++) s.a[k] = k * 9 + y; for (uint k = 0; k < 5; k++) s.b[k] = k + 100; \
         thread unsigned char *f = (thread unsigned char *)&s; return seed + f[(x + y) % n];) \
    CASE(bytestores, 12, struct { unsigned char a[4]; unsigned char b[8]; } s; thread unsigned char *f = (thread unsigned char *)&s; for (uint k = 0; k < n; k++) f[k] = k; \
         f[(x * 5 + y) % n] = 200; return s.a[x & 3] + s.b[y & 7];) \
    CASE(byteshorts, 8, struct { unsigned char a[4]; short b[2]; } s; for (uint k = 0; k < 4; k++) s.a[k] = k; s.b[0] = 300 + y; s.b[1] = 700; \
         thread unsigned char *f = (thread unsigned char *)&s; return f[(x + y) % n];) \
    CASE(small, 12, short m[3][4]; for (uint k = 0; k < 12; k++) m[k / 4][k % 4] = (short)(k * 100 - 300); thread short *flat = &m[0][0]; flat[x % n] += 7; return seed + flat[(x + y) % n];) \
    CASE(both, 12, ROWS m[x % 3][y % 4] = -1; return m[y % 3][x & 3];)
#define CASE(name, count, ...) __attribute__((optnone)) static float name(uint x, uint y, uint n, float seed) { __VA_ARGS__ }
CASES
#undef CASE
#define CASE(name, count, ...) {#name, #__VA_ARGS__, name, count},
static const Case kCases[] = {CASES};
#undef thread
#define TEXT(...) #__VA_ARGS__
#define TEXTOF(...) TEXT(__VA_ARGS__)
enum { Cases = sizeof kCases / sizeof *kCases, Wide = 32, High = 8, Seeds = 3 };

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *const name = dev.name.UTF8String, *const only = getenv("CASE");
    NSMutableString *source = [reproUniqueComment() mutableCopy];
    [source appendString:@"#include <metal_stdlib>\nusing namespace metal;\n#define ROWS " TEXTOF(ROWS) "\n"
                          "static uint minimum(uint a, uint b) { return min(a, b); }\nstatic int between(int x, int low, int high) { return clamp(x, low, high); }\n"
                          "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"];
    for (int c = 0; c < Cases; c++) {
        [source appendFormat:@"static float value_%s(uint x, uint y, uint n, float seed) { ", kCases[c].name];
        [source appendString:@(kCases[c].text)];
        [source appendFormat:@" }\nfragment float4 %s_(float4 p [[position]], constant uint &n [[buffer(0)]], constant float &seed [[buffer(1)]]) {\n"
                              "    const float v = value_%s(uint(p.x), uint(p.y), n, seed);\n    return float4(v, dfdx(v), dfdy(v), 1);\n}\n", kCases[c].name, kCases[c].name];
    }
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:Wide height:High mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:t];
    id<MTLBuffer> out = [dev newBufferWithLength:Wide * High * 16 options:MTLResourceStorageModeShared];
    NSMutableString *wrong = [NSMutableString string];
    int bad = 0, run = 0;
    const BOOL allowedOnly = ![dev.name containsString:@"NVIDIA"] && ![dev.name containsString:@"Intel"] && !getenv("ANY");
    for (int c = 0; c < Cases; c++) {
        if ((only && strcmp(only, kCases[c].name)) || (allowedOnly && !strstr(kCases[c].name, "byte"))) continue;
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"whole"];
        d.fragmentFunction = [library newFunctionWithName:[NSString stringWithFormat:@"%s_", kCases[c].name]];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:d error:&error];
        if (!pipeline) return FAIL(bug, "%s: the function %s: %s", name, kCases[c].name, error.localizedDescription.UTF8String);
        run++;
        if (getenv("BUILD")) continue;
        int pixels = 0;
        char first[200] = "";
        for (int seed = 1; seed <= Seeds; seed++) {
            const float value = seed * 3;
            const uint32_t n = kCases[c].count;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = target, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass];
            [e setRenderPipelineState:pipeline], [e setFragmentBytes:&n length:4 atIndex:0], [e setFragmentBytes:&value length:4 atIndex:1];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3], [e endEncoding];
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(Wide, High, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:Wide * 16 destinationBytesPerImage:Wide * High * 16];
            [blit endEncoding], [cb commit], [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) return FAIL(bug, "%s: GPU error in %s", name, kCases[c].name);
            for (int y = 0; y < High; y++) for (int x = 0; x < Wide; x++) {
                float want[2][2];  // this pixel's four, by row and column
                for (int i = 0; i < 4; i++) want[i >> 1][i & 1] = kCases[c].expected((x & ~1) + (i & 1), (y & ~1) + (i >> 1), n, value);
                const float *is = (const float *)out.contents + (y * Wide + x) * 4, v = want[y & 1][x & 1];
                const BOOL slopes = (is[1] == want[0][1] - want[0][0] || is[1] == want[1][1] - want[1][0]) && (is[2] == want[1][0] - want[0][0] || is[2] == want[1][1] - want[0][1]);
                if (is[0] == v && slopes) continue;
                if (!pixels++) snprintf(first, sizeof first, "%s at %d, %d: %g (slopes %g, %g) instead of %g", kCases[c].name, x, y, is[0], is[1], is[2], v);
            }
        }
        if (!pixels) continue;
        bad++;
        if (getenv("SHOW")) printf("%s; %d pixels\n", first, pixels);
        if (bad <= 3) [wrong appendFormat:@"%s%s", bad > 1 ? "; " : "", first];
    }
    if (getenv("BUILD")) return SKIP(bug, "%s: %d pixel functions built; nothing run (BUILD)", name, run);
    if (bad) return FAIL(bug, "%s: %d of %d walks give wrong values: %s", name, bad, run, wrong.UTF8String);
    return PASS(bug, "%s: %d walks over a pixel's own arrays give every value and its slopes", name, run);
} }
