// i98-intel-half3-struct-copies: a struct with an array of half3, short3 or ushort3 that is copied whole keeps its values. With OCLP 3.0.0's
// drivers it does (uchar3 loses some); the compiler fix for n12 and i80, which copies word by word, made the optimizer put such a vector
// together as a 48-bit integer, and it came out as 0.
// Checks: five types of three components, structs copied out of constant, device and threadgroup memory and read, or changed and copied back,
// at an index known only at run time, and matrices with columns of half3. Argument: GPU name.
#import "repro.h"

enum { kThreads = 6, kParts = 3, kComponents = 3, kBufferBytes = 1024 };
typedef struct { const char *name, *body; BOOL changes; } Way;
static const char *const kTypes[] = {"half3", "short3", "ushort3", "uchar3", "packed_half3"};
static const Way kWays[] = {
    {"read out of constant memory", "S s = c[k]; e[k].v[k % 3] = s.v[k % 3];", NO},
    {"read out of device memory", "S s = d[k]; e[k].v[k % 3] = s.v[k % 3];", NO},
    {"read out of threadgroup memory", "g[k] = d[k]; threadgroup_barrier(mem_flags::mem_threadgroup); S s = g[k]; e[k].v[k % 3] = s.v[k % 3];", NO},
    {"changed and copied to device memory", "S s = d[k]; s.v[k % 3] = T(k + 40, k + 50, k + 60); e[k] = s;", YES},
    {"changed and copied to threadgroup memory",
     "S s = d[k]; s.v[k % 3] = T(k + 40, k + 50, k + 60); g[k] = s; threadgroup_barrier(mem_flags::mem_threadgroup); e[k] = g[k];", YES},
    {"built and copied to device memory", "S s; s.b = s.a = 0; for (uint i = 0; i < 3; i++) s.v[i] = d[k].v[i]; s.v[k % 3] = T(k + 40, k + 50, k + 60); e[k] = s;", YES},
};
typedef struct { uint32_t size, start, part; } Layout;

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;

static float component(const void *base, Layout layout, const char *type, int thread, int part, int i) {
    const BOOL bytes = strstr(type, "uchar") != NULL;
    const char *at = (const char *)base + thread * layout.size + layout.start + part * layout.part + i * (bytes ? 1 : 2);
    if (bytes) return *(const uint8_t *)at;
    return strstr(type, "half") ? *(const __fp16 *)at : *(const int16_t *)at;
}
static id<MTLComputePipelineState> pipeline(NSString *source, NSString **wrong) {
    NSError *error;
    id<MTLLibrary> library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error];
    id<MTLComputePipelineState> state = library ? [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"f"] error:&error] : nil;
    if (!state) *wrong = [@"doesn't build: " stringByAppendingString:error.localizedDescription];
    return state;
}
static BOOL run(id<MTLComputePipelineState> state, NSArray<id<MTLBuffer>> *buffers) {
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
    [encoder setComputePipelineState:state];
    for (NSUInteger i = 0; i < buffers.count; i++) [encoder setBuffer:buffers[i] offset:0 atIndex:i];
    [encoder setThreadgroupMemoryLength:kBufferBytes atIndex:0];
    [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(kThreads, 1, 1)];
    [encoder endEncoding];
    return reproRun(cb);
}

static NSString *checkStruct(const char *type, const Way *way) {
    NSString *wrong;
    id<MTLComputePipelineState> state = pipeline([NSString stringWithFormat:@
        "#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "typedef %s T;\n"
        "struct S { float b; T v[3]; float a; };\n"
        "kernel void f(constant S *c [[buffer(0)]], device S *d [[buffer(1)]], device S *e [[buffer(2)]], device uint *layout [[buffer(3)]],\n"
        "              threadgroup S *g [[threadgroup(0)]], uint k [[thread_position_in_threadgroup]]) {\n"
        "    if (k == 0) layout[0] = sizeof(S), layout[1] = uint((device char *)d[0].v - (device char *)d), layout[2] = sizeof(T);\n"
        "    %s\n"
        "}\n", type, way->body], &wrong);
    if (!state) return wrong;
    id<MTLBuffer> in = [dev newBufferWithLength:kBufferBytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> out = [dev newBufferWithLength:kBufferBytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> layoutBuffer = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    for (int i = 0; i < kBufferBytes; i++) ((uint8_t *)in.contents)[i] = i * 7 % 120 + 1;
    if (!run(state, @[in, in, out, layoutBuffer])) return @"command buffer failed";
    const Layout layout = *(const Layout *)layoutBuffer.contents;
    for (int thread = 0; thread < kThreads; thread++)
        for (int part = 0; part < kParts; part++)
            for (int i = 0; i < kComponents; i++) {
                const BOOL chosen = part == thread % kParts;
                if (!chosen && !way->changes) continue;
                float want = chosen && way->changes ? thread + 40 + i * 10 : component(in.contents, layout, type, thread, part, i);
                float found = component(out.contents, layout, type, thread, part, i);
                if (found != want) return [NSString stringWithFormat:@"v[%d].%c of thread %d is %g, not %g", part, "xyz"[i], thread, found, want];
            }
    return nil;
}
static NSString *checkMatrix(int columns) {
    NSString *wrong;
    id<MTLComputePipelineState> state = pipeline([NSString stringWithFormat:@
        "#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "struct S { float b; half%dx3 m; float a; };\n"
        "kernel void f(device S *d [[buffer(0)]], device float *o [[buffer(1)]], threadgroup S *g [[threadgroup(0)]],\n"
        "              uint k [[thread_position_in_threadgroup]]) {\n"
        "    if (k == 0) g[0] = d[0];\n"
        "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
        "    half%dx3 m = g[0].m;\n"
        "    o[k] = m[k / 3][k %% 3];\n"
        "}\n", columns, columns], &wrong);
    if (!state) return wrong;
    id<MTLBuffer> in = [dev newBufferWithLength:kBufferBytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> out = [dev newBufferWithLength:kBufferBytes options:MTLResourceStorageModeShared];
    for (int i = 0; i < 32; i++) ((__fp16 *)in.contents)[i] = i + 1;
    if (!run(state, @[in, out])) return @"command buffer failed";
    for (int k = 0; k < kThreads; k++) {
        float found = ((const float *)out.contents)[k], want = 4 + k / 3 * 4 + k % 3 + 1;  // the matrix starts at the fifth half
        if (found != want) return [NSString stringWithFormat:@"column %d row %d is %g, not %g", k / 3, k % 3, found, want];
    }
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i98-intel-half3-struct-copies";
        dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        queue = [dev newCommandQueue];
        NSMutableArray<NSString *> *failures = [NSMutableArray array];
        int checked = 0;
        for (size_t t = 0; t < sizeof kTypes / sizeof *kTypes; t++)
            for (size_t w = 0; w < sizeof kWays / sizeof *kWays; w++, checked++) {
                NSString *wrong = checkStruct(kTypes[t], &kWays[w]);
                if (wrong) [failures addObject:[NSString stringWithFormat:@"%s[3] in a struct %s: %@", kTypes[t], kWays[w].name, wrong]];
            }
        for (int columns = 2; columns <= 4; columns++, checked++) {
            NSString *wrong = checkMatrix(columns);
            if (wrong) [failures addObject:[NSString stringWithFormat:@"half%dx3 copied out of threadgroup memory: %@", columns, wrong]];
        }
        if (failures.count) return FAIL(bug, "%s: %lu of %d: %s", dev.name.UTF8String, (unsigned long)failures.count, checked, failures[0].UTF8String);
        return PASS(bug, "%s: %d structs with vectors of three small components keep their values when copied", dev.name.UTF8String, checked);
    }
}
