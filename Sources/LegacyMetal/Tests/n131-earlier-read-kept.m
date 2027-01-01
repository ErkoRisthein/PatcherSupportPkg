// n131-earlier-read-kept: a value that is read, kept and used after a loop that reads the same place again and also writes, as in `first = a[0]; while (...) { if (c)
// { z = a[0]; a[i] = y; } if (d) break; } use(first);`. Kepler's compiler put both reads into one register, so the kept value changed with the later read. It happened
// in buffers, threadgroup memory and a function's own arrays, mostly where the loop can end early; build 18 had cured only own arrays of one dimension (n26).
// Fix: GeForceAIRCompat, NVAIR_EARLIER_READ_FIX.
// Checks five kinds of arrays of uint, ushort, uchar, uint4 and ushort4, and one of atomics, in three kinds of memory and four forms of the loop, in kernels and (with
// ushort) in fragment functions: every value of 64 threads against the same text compiled for the CPU. The arrays are filled at computed places: a compiler that knows
// what is in them reads nothing.
// Arguments: GPU name (default: NVIDIA); SHOW=1 lists all that is wrong; BUILD=1 only builds.
#import "repro.h"
static const char *const bug = "n131-earlier-read-kept";
#define WAYS(WAY) \
    WAY("read again and written under a condition", uint first = U(R); uint q = 0; while (q < 6) { q++; if (x + y > z) { z = U(R); W(z + x) = T(first - y); } if (((x ^ q) & 3) == 0) break; }) \
    WAY("read again in every turn", uint first = U(R); uint q = 0; while (q < 5) { q++; y = y * 5 + U(R); W(first >> 16) = T(y < x ? y : x + 1); if (((y ^ q) & 3) == 0) break; }) \
    WAY("read in a loop and again in the next", uint first = 0; uint q = 0; while (q < 8) { q++; first = U(R); x = x * 5 + first; if (((x ^ q) & 3) == 0) break; } \
        q = 0; while (q < 6) { q++; if (x + y > z) { z = U(R); W(z + x) = T(first - y); } if (((x ^ q) & 3) == 0) break; }) \
    WAY("in a loop that always runs to its end", uint first = U(R); uint q = 0; while (q < 6) { q++; if (x + z > y) { z = U(R); W(z + x) = T(first - y); } })
#define WAY(name, ...) {name, #__VA_ARGS__},
static const struct { const char *name, *text; } kWays[] = {WAYS(WAY)};
#undef WAY
// R is place `fixed`, W(e) place from + e % turns * step, of the places that P(g) goes through
static const struct { const char *name, *members, *read, *write, *place; int places, fixed, from, turns, step; } kArrays[] = {
    {"[6]", "T v[6];", "a.v[0]", "a.v[(e) % 4]", "a.v[g]", 6, 0, 0, 4, 1},
    {"[3][7], in one row", "T v[3][7];", "a.v[1][2]", "a.v[1][(e) % 7]", "a.v[(g) / 7][(g) % 7]", 21, 9, 7, 7, 1},
    {"[3][7], in one column", "T v[3][7];", "a.v[1][2]", "a.v[(e) % 3][2]", "a.v[(g) / 7][(g) % 7]", 21, 9, 2, 3, 7},
    {"of structs", "struct { T p, q; } s[5];", "a.s[1].p", "a.s[(e) % 4].p", "a.s[g].p", 5, 1, 0, 4, 1},
    {"beside another", "T u[3]; T v[6];", "a.v[0]", "a.v[(e) % 4]", "a.v[g]", 6, 0, 0, 4, 1},
    {"of atomics", "atomic_uint v[6];", "atomic_load_explicit(&a.v[0], memory_order_relaxed)", "slot(&a.v[(e) % 4])", "slot(&a.v[g])", 6, 0, 0, 4, 1}};  // uint only
static const struct { const char *name, *array; bool draws; } kMemories[] = {
    {"a buffer", "device A &a = *(device A *)(memory + i * 512);", false}, {"threadgroup memory", "threadgroup A &a = *(threadgroup A *)(mine + l * 512);", false}, {"its own memory", "A a;", false},
    {"a buffer, in a fragment function", "device A &a = *(device A *)(memory + i * 512);", true}, {"its own memory, in a fragment function", "A a;", true}};
// a vector holds one number in every component; its value takes all of them, which gives that number again
#define VECTOR "static uint U(T v) { return v.x ^ v.y ^ v.z ^ v.w ^ v.x; }"
static const struct { const char *name, *value; uint32_t mask; } kTypes[] = {{"uint", "#define U(v) uint(v)", ~0u}, {"ushort", "#define U(v) uint(v)", 0xffff}, {"uchar", "#define U(v) uint(v)", 0xff},
    {"uint4", VECTOR, ~0u}, {"ushort4", VECTOR, 0xffff}};
#define COUNT(list) ((int)(sizeof(list) / sizeof *(list)))
enum { Threads = 64, Values = 6, Given = 512 };

static void reference(int way, int array, uint32_t mask, const uint32_t *in, uint32_t i, uint32_t *out) {
    typedef uint32_t uint;
    const typeof(kArrays[0]) a = kArrays[array];
    uint m[32], x = in[i], y = in[i + 64], z = in[i * 3 + 100];
    for (int g = 0; g < a.places; g++) m[(g + y % 1000) % a.places] = in[(i * 13 + g) % Given] & mask;
#define U(v) (v)
#define T(v) ((v) & mask)
#define R m[a.fixed]
#define W(e) m[a.from + (e) % a.turns * a.step]
#define WAY(name, ...) if (way-- == 0) { __VA_ARGS__ const uint values[Values] = {first, x, y, z, R, q}; memcpy(out, values, sizeof values); return; }
    WAYS(WAY)
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *const name = dev.name.UTF8String;
    uint32_t in[Given];
    uint32_t state = 7920;
    for (int k = 0; k < Given; k++) { state = state * 1664525u + 1013904223u; in[k] = state ^ state >> 13; if ((state >> 20) % 3 == 0) in[k] %= 200; }
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> given = [dev newBufferWithBytes:in length:sizeof in options:0], out = [dev newBufferWithLength:Threads * Values * 4 options:0], memory = [dev newBufferWithLength:Threads * 512 options:0];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:Threads height:1 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    NSError *error = nil;
    int cases = 0, wrong = 0;
    NSMutableString *first = [NSMutableString string];
    for (int t = 0; t < COUNT(kTypes); t++) for (int s = 0; s < COUNT(kArrays); s++) {
        const bool atomics = s == COUNT(kArrays) - 1;
        if (atomics && t) continue;
        // one library for each type and array: R, W, P and T are macros in it
        NSMutableString *text = [NSMutableString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n#define T %s\n%s\n#define R %s\n#define W(e) %s\n#define P(g) %s\n"
            "template <typename P> struct Slot { P p; void operator=(uint v) { atomic_store_explicit(p, v, memory_order_relaxed); } };\ntemplate <typename P> static Slot<P> slot(P p) { return {p}; }\n"
            "struct A { %s };\nvertex float4 corner(uint n [[vertex_id]]) { return float4(n == 1 ? 3 : -1, n == 2 ? 3 : -1, 0, 1); }\n", reproUniqueComment(), kTypes[t].name, kTypes[t].value, kArrays[s].read, kArrays[s].write, kArrays[s].place, kArrays[s].members];
        for (int m = 0; m < (atomics ? 2 : COUNT(kMemories)); m++) for (int w = 0; w < COUNT(kWays); w++) {  // atomics: a buffer and threadgroup memory
            [text appendFormat:kMemories[m].draws ? @"fragment void f%d_%d(float4 at [[position]], " : @"kernel void f%d_%d(uint i [[thread_position_in_grid]], uint l [[thread_position_in_threadgroup]], threadgroup uchar *mine [[threadgroup(0)]], ", m, w];
            [text appendFormat:@"const device uint *in [[buffer(0)]], device uint *out [[buffer(1)]], device uchar *memory [[buffer(2)]]) { %s %s uint x = in[i], y = in[i + 64], z = in[i * 3 + 100];\n"
                "for (uint g = 0; g < %d; g++) { const uint h = (g + y %% 1000) %% %d; P(h) = T(in[(i * 13 + g) %% %d]); }\n%s\nconst uint values[%d] = {first, x, y, z, U(R), q}; for (uint v = 0; v < %d; v++) out[i * %d + v] = values[v]; }\n",
                kMemories[m].draws ? "const uint i = uint(at.x);" : "", kMemories[m].array, kArrays[s].places, kArrays[s].places, Given, kWays[w].text, Values, Values, Values];
        }
        id<MTLLibrary> library = [dev newLibraryWithSource:text options:nil error:&error];
        if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        for (int m = 0; m < COUNT(kMemories); m++) for (int w = 0; w < COUNT(kWays); w++) {
            const bool draws = kMemories[m].draws;
            if ((draws && t != 1) || (atomics && m > 1)) continue;
            NSString *const what = [NSString stringWithFormat:@"%s %s in %s, %s", kTypes[t].name, kArrays[s].name, kMemories[m].name, kWays[w].name];
            id<MTLFunction> function = [library newFunctionWithName:[NSString stringWithFormat:@"f%d_%d", m, w]];
            id<MTLComputePipelineState> kernel = nil;
            id<MTLRenderPipelineState> drawn = nil;
            if (draws) {
                MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
                d.vertexFunction = [library newFunctionWithName:@"corner"];
                d.fragmentFunction = function;
                d.colorAttachments[0].pixelFormat = td.pixelFormat;
                d.colorAttachments[0].writeMask = 0;
                drawn = [dev newRenderPipelineStateWithDescriptor:d error:&error];
            } else kernel = [dev newComputePipelineStateWithFunction:function error:&error];
            if (!kernel && !drawn) return FAIL(bug, "%s: %s: %s", name, what.UTF8String, error.localizedDescription.UTF8String);
            cases++;
            if (getenv("BUILD")) continue;
            memset(out.contents, 0xee, out.length);
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            if (draws) {
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = target;
                pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
                [e setRenderPipelineState:drawn];
                [e setFragmentBuffer:given offset:0 atIndex:0]; [e setFragmentBuffer:out offset:0 atIndex:1]; [e setFragmentBuffer:memory offset:0 atIndex:2];
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [e endEncoding];
            } else {
                id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
                [e setComputePipelineState:kernel];
                [e setBuffer:given offset:0 atIndex:0]; [e setBuffer:out offset:0 atIndex:1]; [e setBuffer:memory offset:0 atIndex:2]; [e setThreadgroupMemoryLength:16 * 512 atIndex:0];
                [e dispatchThreadgroups:MTLSizeMake(Threads / 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
                [e endEncoding];
            }
            if (!reproRun(commands)) return FAIL(bug, "%s: %s: GPU error", name, what.UTF8String);
            for (int i = 0, bad = 0; i < Threads && !bad; i++) {
                uint32_t want[Values];
                reference(w, s, kTypes[t].mask, in, i, want);
                const uint32_t *got = (const uint32_t *)out.contents + i * Values;
                for (int v = 0; v < Values && !bad; v++) {
                    if (got[v] == want[v]) continue;
                    static const char *const values[Values] = {"the kept value", "x", "y", "the later read", "the place afterwards", "the number of turns"};
                    NSString *const line = [NSString stringWithFormat:@"%@: %s of thread %d is %u instead of %u", what, values[v], i, got[v], want[v]];
                    if (getenv("SHOW")) printf("%s\n", line.UTF8String);
                    if (!wrong++) [first appendString:line];
                    bad = 1;
                }
            }
        }
    }
    if (wrong) return FAIL(bug, "%s: %d of %d functions are wrong: %s", name, wrong, cases, first.UTF8String);
    return getenv("BUILD") ? SKIP(bug, "%s: %d functions built; nothing run (BUILD)", name, cases) : PASS(bug, "%s: %d functions keep what they read before a loop that reads it again", name, cases);
} }
