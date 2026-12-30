// i103-intel-render-vectors: vertex and fragment functions must load and store long2, long3 and long4 in buffers, and store uchar3 and the like.
// Intel's plugin has no operation for that and ended the compiler service ("Store of vector3 i8 unsupported!"). Fix: IntelTextureAtomics
// INTEL_RENDER_VECTOR_FIX. Checks: 8 ways to load such vectors in vertex and fragment functions and 11 to store them in fragment functions, vs
// the CPU. Argument: GPU name.
#import "repro.h"

static const char *const bug = "i103-intel-render-vectors";
enum { kCount = 256, kLanes = 4 };
typedef int64_t Vector[kLanes];
typedef void (*Load)(const Vector *in, int i, Vector r);

static void allLanes(const Vector *in, int i, Vector r) { memcpy(r, in[i], sizeof(Vector)); }
static void threeLanes(const Vector *in, int i, Vector r) { allLanes(in, i, r), r[3] = 0; }
static void twoLanes(const Vector *in, int i, Vector r) { r[0] = in[i / 2][i % 2 * 2], r[1] = in[i / 2][i % 2 * 2 + 1], r[2] = r[3] = 0; }
static void packedLanes(const Vector *in, int i, Vector r) { memcpy(r, in[0] + 3 * i, 3 * sizeof(int64_t)), r[3] = 0; }
static void sumOfTwo(const Vector *in, int i, Vector r) { for (int k = 0; k < kLanes; k++) r[k] = (int64_t)((uint64_t)in[i][k] + (uint64_t)in[i ^ 1][k]); }
static void bits(const Vector *in, int i, Vector r) { for (int k = 0; k < kLanes; k++) r[k] = in[i][k] & 1; }
static void halves(const Vector *in, int i, Vector r) { for (int k = 0; k < kLanes; k++) r[k] = (in[i][k] & 0x3ff) | 0x3c00; }  // 1 to 2
static void oneOfFour(const Vector *in, int i, Vector r) { allLanes(in, (i + (int)(in[i][0] & 3)) & (kCount - 1), r); }

typedef struct { const char *name, *body; Load want; } LoadCase;
static const LoadCase kLoads[] = {
    {"long4", "r = in[i];", allLanes},
    {"long3", "r = long4(((device const long3 *)in)[i], 0);", threeLanes},
    {"long2", "r = long4(((device const long2 *)in)[i], 0, 0);", twoLanes},
    {"packed_long3", "r = long4(long3(((device const packed_long3 *)in)[i]), 0);", packedLanes},
    {"constant long4", "r = same[i];", allLanes},
    {"a struct's long2", "Two two = ((device const Two *)in)[i]; r = long4(two.a, two.b);", allLanes},
    {"long4 + long4", "r = in[i] + in[i ^ 1];", sumOfTwo},
    {"an array of long4", "long4 t[4]; for (uint k = 0; k < 4; k++) t[k] = in[(i + k) & 255]; r = t[in[i].x & 3];", oneOfFour},
};
typedef struct { int lanes, laneBytes, stride; } Layout;  // of an element in memory: the low bytes of its lanes
static const Layout kFourLongs = {4, 8, 32};
typedef struct { const char *name, *body; Load want; Layout layout; } StoreCase;
static const StoreCase kStores[] = {
    {"long4", "out[i] = in[i];", allLanes, {4, 8, 32}},
    {"long3", "((device long3 *)out)[i] = in[i].xyz;", allLanes, {3, 8, 32}},
    {"long2", "((device long2 *)out)[i] = ((device const long2 *)in)[i];", twoLanes, {2, 8, 16}},
    {"packed_long3", "((device packed_long3 *)out)[i] = packed_long3(in[i].xyz);", allLanes, {3, 8, 24}},
    {"a struct's long2", "device Two &two = ((device Two *)out)[i]; two.a = in[i].xy; two.b = in[i].zw;", allLanes, {4, 8, 32}},
    {"bool3", "((device bool3 *)out)[i] = bool3(in[i].xyz & 1);", bits, {3, 1, 4}},
    {"uchar3", "((device uchar3 *)out)[i] = uchar3(in[i].xyz);", allLanes, {3, 1, 4}},
    {"packed_uchar3", "((device packed_uchar3 *)out)[i] = packed_uchar3(uchar3(in[i].xyz));", allLanes, {3, 1, 3}},
    {"short3", "((device short3 *)out)[i] = short3(in[i].xyz);", allLanes, {3, 2, 8}},
    {"packed_ushort3", "((device packed_ushort3 *)out)[i] = packed_ushort3(ushort3(in[i].xyz));", allLanes, {3, 2, 6}},
    {"half3", "((device half3 *)out)[i] = as_type<half3>(ushort3(in[i].xyz & 0x3ff) | ushort(0x3c00));", halves, {3, 2, 8}},
};
#define COUNT(array) ((int)(sizeof array / sizeof *array))

// One fragment per element, which stores the element; what it stores comes from its own load or from the vertex function
static NSString *source(const char *load, const char *store, bool inVertex) {
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct Two { long2 a, b; };\n"
        "struct Point { float4 at [[position]]; float size [[point_size]]; uint4 low [[flat]], high [[flat]]; };\n"
        "vertex Point v(uint i [[vertex_id]], device const long4 *in [[buffer(0)]], constant long4 *same [[buffer(1)]]) {\n"
        "    long4 r = 0; %s\n"
        "    return {float4((float(i) + 0.5) / 128 - 1, 0, 0, 1), 1, uint4(ulong4(r)), uint4(ulong4(r) >> 32)};\n}\n"
        "fragment void f(Point p [[stage_in]], device const long4 *in [[buffer(0)]], constant long4 *same [[buffer(1)]], device long4 *out [[buffer(2)]]) {\n"
        "    uint i = uint(p.at.x); long4 r = 0; %s\n}\n",
        reproUniqueComment(), inVertex ? load : "", inVertex ? "device uint2 *o = (device uint2 *)(out + i); for (int k = 0; k < 4; k++) o[k] = uint2(p.low[k], p.high[k]);" :
        [NSString stringWithFormat:@"%s %s", load, store].UTF8String];
}
static bool run(id<MTLCommandQueue> queue, NSString *source, id<MTLBuffer> in, id<MTLBuffer> out, NSString **why) {
    id<MTLDevice> dev = queue.device;
    NSError *err = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:&err];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [library newFunctionWithName:@"v"];
    pd.fragmentFunction = [library newFunctionWithName:@"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pipeline = library ? [dev newRenderPipelineStateWithDescriptor:pd error:&err] : nil;
    *why = pipeline ? @"the command buffer failed" : err.localizedDescription;
    if (!pipeline) return false;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kCount height:1 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    memset(out.contents, 0, out.length);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    for (int k = 0; k < 2; k++) [encoder setVertexBuffer:in offset:0 atIndex:k], [encoder setFragmentBuffer:in offset:0 atIndex:k];
    [encoder setFragmentBuffer:out offset:0 atIndex:2];
    [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kCount];
    [encoder endEncoding];
    return reproRun(cb);
}
static int countWrong(const Vector *in, const uint8_t *got, Load want, Layout layout) {
    int wrong = 0;
    for (int i = 0; i < kCount; i++) {
        Vector r;
        want(in, i, r);
        bool same = true;
        for (int k = 0; k < layout.lanes; k++) same = same && !memcmp(got + i * layout.stride + k * layout.laneBytes, &r[k], (size_t)layout.laneBytes);
        wrong += !same;
    }
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> in = [dev newBufferWithLength:kCount * sizeof(Vector) options:0], out = [dev newBufferWithLength:kCount * sizeof(Vector) options:0];
        srandom(7);
        for (int64_t *v = in.contents, *end = v + kCount * kLanes; v < end; v++) *v = (int64_t)((uint64_t)random() << 33 ^ (uint64_t)random() << 11 ^ (uint64_t)random());
        NSMutableArray<NSString *> *failed = [NSMutableArray array];
        int tried = 0;
        for (int k = 0; k < COUNT(kLoads) * 2 + COUNT(kStores); k++) @autoreleasepool {
            bool inVertex = k < COUNT(kLoads), stores = k >= COUNT(kLoads) * 2;
            const LoadCase *load = stores ? NULL : &kLoads[k % COUNT(kLoads)];
            const StoreCase *store = stores ? &kStores[k - COUNT(kLoads) * 2] : NULL;
            NSString *what = [NSString stringWithFormat:@"%s %s in a %s function", stores ? "storing" : "loading", stores ? store->name : load->name, inVertex ? "vertex" : "fragment"], *why = nil;
            const char *storeWords = "device uint2 *o = (device uint2 *)(out + i); for (int k = 0; k < 4; k++) o[k] = uint2(uint(r[k]), uint(ulong(r[k]) >> 32));";
            tried++;
            if (!run(queue, source(stores ? "" : load->body, stores ? store->body : storeWords, inVertex), in, out, &why)) {
                [failed addObject:[NSString stringWithFormat:@"%@: %@", what, why]];
                break;  // after a compiler crash macOS can take 30 s for the next shader
            }
            int wrong = countWrong(in.contents, out.contents, stores ? store->want : load->want, stores ? store->layout : kFourLongs);
            if (wrong) [failed addObject:[NSString stringWithFormat:@"%@: %d of %d wrong", what, wrong, kCount]];
        }
        if (failed.count) return FAIL(bug, "%s: %lu of %d shaders, first %s", name, (unsigned long)failed.count, tried, failed[0].UTF8String);
        return PASS(bug, "%s: %d shaders load and store vectors as the CPU does", name, tried);
    }
}
