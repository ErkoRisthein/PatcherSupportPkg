// n132-earlier-texel-kept: n131's fault with textures that a function reads and writes: a texel that is read, kept and used after a loop that reads the same one again
// and also writes the texture. Kepler's compiler put both reads into one register, so the kept value changed with the later read.
// Fix: GeForceAIRCompat, NVAIR_EARLIER_READ_FIX (the earlier value goes through an operation of its own, since a read of a texture can't be volatile).
// Checks read_write textures of the three formats that Metal has them for on these GPUs, as texture2d and as texture_buffer, in five forms: every value of 64 threads,
// each with a row of its own, against the same text compiled for the CPU. Arguments: GPU name (default: NVIDIA); SHOW=1 lists all that is wrong; BUILD=1 only builds.
#import "repro.h"
static const char *const bug = "n132-earlier-texel-kept";
#define WAYS(WAY) \
    WAY("read again and written under a condition", uint first = R; uint q = 0; while (q < 6) { q++; if (x + y > z) { z = R; W((z + x) % 4, first - y) } if (((x ^ q) & 3) == 0) break; }) \
    WAY("read again in every turn", uint first = R; uint q = 0; while (q < 5) { q++; y = y * 5 + R; W((first >> 3) % 3, y < x ? y : x + 1) if (((y ^ q) & 3) == 0) break; }) \
    WAY("read in a loop and again in the next", uint first = 0; uint q = 0; while (q < 8) { q++; first = R; x = x * 5 + first; if (((x ^ q) & 3) == 0) break; } \
        q = 0; while (q < 6) { q++; if (x + y > z) { z = R; W((z + x) % 4, first - y) } if (((x ^ q) & 3) == 0) break; }) \
    WAY("in a loop that always runs to its end", uint first = R; uint q = 0; while (q < 6) { q++; if (x + z > y) { z = R; W((z + x) % 4, first - y) } }) \
    WAY("without a loop", uint q = 0; uint first = R; W(x % 4, y) z = R; if (x > y) { W(y % 4, x) q = R; })
#define WAY(name, ...) {name, #__VA_ARGS__},
static const struct { const char *name, *text; } kWays[] = {WAYS(WAY)};
#undef WAY
static const struct { const char *name, *type; MTLPixelFormat format; uint32_t mask; } kFormats[] = {
    {"R32Uint", "uint", MTLPixelFormatR32Uint, ~0u}, {"R32Sint", "int", MTLPixelFormatR32Sint, ~0u}, {"R32Float", "float", MTLPixelFormatR32Float, 0xffffff}};  // numbers that a float has
static const struct { const char *name, *at, *to; } kKinds[] = {{"texture2d", "uint2(0, i)", "uint2(p, i)"}, {"texture_buffer", "i * 8", "i * 8 + (p)"}};
#define COUNT(list) ((int)(sizeof(list) / sizeof *(list)))
enum { Threads = 64, Values = 6, Given = 512, Places = 6 };

static void reference(int way, uint32_t mask, const uint32_t *in, uint32_t i, uint32_t *out) {
    typedef uint32_t uint;
    uint m[Places], x = in[i], y = in[i + 64], z = in[i * 3 + 100];
    for (uint g = 0; g < Places; g++) m[(g + y % 1000) % Places] = in[(i * 13 + g) % Given] & mask;
#define R m[0]
#define W(p, v) m[p] = (v) & mask;
#define WAY(name, ...) if (way-- == 0) { __VA_ARGS__ const uint values[Values] = {first, x, y, z, R, q}; memcpy(out, values, sizeof values); return; }
    WAYS(WAY)
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *const name = dev.name.UTF8String;
    if (dev.readWriteTextureSupport == MTLReadWriteTextureTierNone) return SKIP(bug, "%s has no read_write textures", name);
    uint32_t in[Given];
    uint32_t state = 7920;
    for (int k = 0; k < Given; k++) { state = state * 1664525u + 1013904223u; in[k] = state ^ state >> 13; if ((state >> 20) % 3 == 0) in[k] %= 200; }
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> given = [dev newBufferWithBytes:in length:sizeof in options:0], out = [dev newBufferWithLength:Threads * Values * 4 options:0];
    NSError *error = nil;
    int cases = 0, wrong = 0;
    NSMutableString *first = [NSMutableString string];
    for (int f = 0; f < COUNT(kFormats); f++) for (int kind = 0; kind < COUNT(kKinds); kind++) {
        const char *const type = kFormats[f].type;
        NSMutableString *text = [NSMutableString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n#define R uint(t.read(%s).x)\n#define W(p, v) { t.write(vec<%s, 4>(%s((v) & mask)), %s); t.fence(); }\n",
            reproUniqueComment(), kKinds[kind].at, type, type, kKinds[kind].to];
        for (int w = 0; w < COUNT(kWays); w++)
            [text appendFormat:@"kernel void k%d(uint i [[thread_position_in_grid]], %s<%s, access::read_write> t [[texture(0)]], const device uint *in [[buffer(0)]], device uint *out [[buffer(1)]], "
                "constant uint &mask [[buffer(2)]]) { uint x = in[i], y = in[i + 64], z = in[i * 3 + 100];\nfor (uint g = 0; g < %d; g++) W((g + y %% 1000) %% %d, in[(i * 13 + g) %% %d])\n%s\n"
                "const uint values[%d] = {first, x, y, z, R, q}; for (uint v = 0; v < %d; v++) out[i * %d + v] = values[v]; }\n", w, kKinds[kind].name, type, Places, Places, Given, kWays[w].text, Values, Values, Values];
        id<MTLLibrary> library = [dev newLibraryWithSource:text options:nil error:&error];
        if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        const MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        MTLTextureDescriptor *td = kind ? [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:kFormats[f].format width:Threads * 8 resourceOptions:0 usage:usage]
                                        : [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kFormats[f].format width:8 height:Threads mipmapped:NO];
        td.usage = usage;
        id<MTLTexture> texture = [dev newTextureWithDescriptor:td];
        for (int w = 0; w < COUNT(kWays); w++) {
            NSString *const what = [NSString stringWithFormat:@"%s, %s, %s", kFormats[f].name, kKinds[kind].name, kWays[w].name];
            id<MTLComputePipelineState> pipeline = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:[NSString stringWithFormat:@"k%d", w]] error:&error];
            if (!pipeline) return FAIL(bug, "%s: %s: %s", name, what.UTF8String, error.localizedDescription.UTF8String);
            cases++;
            if (getenv("BUILD")) continue;
            memset(out.contents, 0xee, out.length);
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
            [e setComputePipelineState:pipeline];
            [e setTexture:texture atIndex:0];
            [e setBuffer:given offset:0 atIndex:0]; [e setBuffer:out offset:0 atIndex:1]; [e setBytes:&kFormats[f].mask length:4 atIndex:2];
            [e dispatchThreadgroups:MTLSizeMake(Threads / 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
            [e endEncoding];
            if (!reproRun(commands)) return FAIL(bug, "%s: %s: GPU error", name, what.UTF8String);
            for (int i = 0, bad = 0; i < Threads && !bad; i++) {
                uint32_t want[Values];
                reference(w, kFormats[f].mask, in, i, want);
                const uint32_t *got = (const uint32_t *)out.contents + i * Values;
                for (int v = 0; v < Values && !bad; v++) {
                    if (got[v] == want[v]) continue;
                    static const char *const values[Values] = {"the kept value", "x", "y", "the later read", "the texel afterwards", "the number of turns"};
                    NSString *const line = [NSString stringWithFormat:@"%@: %s of thread %d is %u instead of %u", what, values[v], i, got[v], want[v]];
                    if (getenv("SHOW")) printf("%s\n", line.UTF8String);
                    if (!wrong++) [first appendString:line];
                    bad = 1;
                }
            }
        }
    }
    if (wrong) return FAIL(bug, "%s: %d of %d functions are wrong: %s", name, wrong, cases, first.UTF8String);
    return getenv("BUILD") ? SKIP(bug, "%s: %d functions built; nothing run (BUILD)", name, cases) : PASS(bug, "%s: %d functions keep a texel that they read before a loop that reads it again", name, cases);
} }
