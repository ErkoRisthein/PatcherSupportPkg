// n57-kepler-large-constant: a `constant T *` buffer argument must read right past its first 64 KB. Kepler reads zeros there
// in the constant address space (Safari's WebGL: more than 65,536 UNSIGNED_BYTE indices, which ANGLE converts in a compute
// kernel). Fix: GeForceAIRCompat makes such an argument, whose size the shader doesn't know, a device pointer
// (NVAIR_LARGE_CONSTANT_FIX). Checks 160,000 bytes read by index, through a pointer moved in a loop, through a pointer picked
// by a condition and compared with an end pointer, an array of structs, 64 bytes from setBytes, an argument at offset 256, and
// arrays read by a vertex and a fragment function; and that the compiler stays up when another argument goes to a helper
// function, which is inlined after the plugin's first pass manager (an earlier version of the fix crashed it then, by chance:
// 16 variants). Argument: GPU name (default: NVIDIA).
#import "repro.h"

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void bytes(uint i [[thread_position_in_grid]], constant uchar *a [[buffer(0)]], device uint *o [[buffer(1)]]) { o[i] = a[i]; }\n"
    "kernel void walk(uint i [[thread_position_in_grid]], constant uint *a [[buffer(0)]], device uint *o [[buffer(1)]]) {\n"
    "    constant uint *p = a + i; uint s = 0; for (uint k = 0; k < (i & 7) + 1; k++) s += *p++; o[i] = s; }\n"
    "kernel void range(uint i [[thread_position_in_grid]], constant uint *a [[buffer(0)]], device uint *o [[buffer(1)]]) {\n"
    "    constant uint *p = (i & 1) ? a + i : a, *end = p + (i & 7); uint s = 0; for (; p != end; ++p) s += *p; o[i] = s; }\n"
    "struct S { float4 a, b; uint id; };\n"
    "kernel void structs(uint i [[thread_position_in_grid]], constant S *a [[buffer(0)]], device uint *o [[buffer(1)]]) { o[i] = a[i].id + uint(a[i].b.y); }\n"
    "kernel void small(uint i [[thread_position_in_grid]], constant uint *a [[buffer(0)]], device uint *o [[buffer(1)]]) { o[i] = a[i & 15]; }\n"
    "struct V { float4 p [[position]]; float4 c [[flat]]; };\n"
    "__attribute__((noinline)) uint sum(constant uint *p, uint n) { uint s = 0; for (uint k = 0; k < (n & 3) + 1; k++) s += p[n + k]; return s; }\n"
    "constant uint variant [[function_constant(0)]];\n"
    "kernel void helper(uint i [[thread_position_in_grid]], constant uint *a [[buffer(0)]], device uint *o [[buffer(1)]], constant uint *b [[buffer(2)]]) {\n"
    "    o[i] = a[i] + sum(b, i & 1023) + variant; }\n"
    "fragment float4 helperfs(V v [[stage_in]], constant float *a [[buffer(0)]], constant uint *b [[buffer(1)]]) {\n"
    "    uint i = uint(v.p.x); return a[i * 9000] + sum(b, i) + variant; }\n"
    "vertex V vs(uint i [[vertex_id]], constant float4 *a [[buffer(0)]]) { V v; v.p = float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); v.c = a[5000 + i]; return v; }\n"
    "fragment float4 fs(V v [[stage_in]], constant float4 *a [[buffer(0)]]) { return float4(v.c.x, a[6000 + uint(v.p.x)].y, 0, 1); }\n";

typedef struct { float a[4], b[4]; uint32_t id, pad[3]; } S;
enum { kBytes = 160000, kThreads = 40000 };

static id<MTLFunction> variant(id<MTLLibrary> lib, NSString *name, uint32_t value) {
    MTLFunctionConstantValues *values = [MTLFunctionConstantValues new];
    [values setConstantValue:&value type:MTLDataTypeUInt atIndex:0];
    return [lib newFunctionWithName:name constantValues:values error:nil];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n57-kepler-large-constant";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
    if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> in = [dev newBufferWithLength:kThreads * sizeof(S) options:MTLResourceStorageModeShared];
    id<MTLBuffer> out = [dev newBufferWithLength:kBytes * 4 options:MTLResourceStorageModeShared];
    uint32_t *words = in.contents, *got = out.contents;
    NSMutableArray *wrong = [NSMutableArray array];
    for (uint32_t k = 1; k <= 8; k++) {
        MTLRenderPipelineDescriptor *fragment = [MTLRenderPipelineDescriptor new];
        fragment.vertexFunction = [lib newFunctionWithName:@"vs"];
        fragment.fragmentFunction = variant(lib, @"helperfs", k);
        fragment.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
        if (![dev newComputePipelineStateWithFunction:variant(lib, @"helper", k) error:&err] || ![dev newRenderPipelineStateWithDescriptor:fragment error:&err])
            return FAIL(bug, "%s: helper, variant %u: %s", name, k, err.localizedDescription.UTF8String);
    }
    for (NSString *kernel in @[@"helper", @"bytes", @"walk", @"range", @"structs", @"small", @"offset"]) {
        BOOL bytes = [kernel isEqual:@"bytes"], structs = [kernel isEqual:@"structs"], set = [kernel isEqual:@"small"], offset = [kernel isEqual:@"offset"];
        id<MTLComputePipelineState> pipeline = [dev newComputePipelineStateWithFunction:[kernel isEqual:@"helper"] ? variant(lib, kernel, 0) : [lib newFunctionWithName:offset ? @"small" : kernel] error:&err];
        if (!pipeline) return FAIL(bug, "%s: %s: %s", name, kernel.UTF8String, err.localizedDescription.UTF8String);
        uint32_t threads = bytes ? kBytes : kThreads;
        for (uint32_t i = 0; i < kThreads * sizeof(S) / 4; i++) words[i] = i;
        if (bytes) for (uint32_t i = 0; i < kBytes; i++) ((uint8_t *)words)[i] = i % 251 + 1;
        if (structs) for (uint32_t i = 0; i < kThreads; i++) ((S *)words)[i].b[1] = i % 9, ((S *)words)[i].id = i * 2;
        memset(got, 0xee, kBytes * 4);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        if (set) [encoder setBytes:words length:64 atIndex:0];
        else [encoder setBuffer:in offset:offset ? 256 : 0 atIndex:0];
        [encoder setBuffer:out offset:0 atIndex:1];
        [encoder setBuffer:in offset:0 atIndex:2];
        [encoder dispatchThreadgroups:MTLSizeMake(threads / 32, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [encoder endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) return FAIL(bug, "%s: %s: command buffer failed", name, kernel.UTF8String);
        uint32_t bad = 0, first = 0;
        for (uint32_t i = 0; i < threads; i++) {
            uint32_t want = bytes ? i % 251 + 1 : structs ? i * 2 + i % 9 : (i & 15) + (offset ? 64 : 0);
            if ([kernel isEqual:@"walk"]) { want = 0; for (uint32_t k = 0; k < (i & 7) + 1; k++) want += i + k; }
            if ([kernel isEqual:@"range"]) { want = 0; for (uint32_t k = 0; k < (i & 7); k++) want += ((i & 1) ? i : 0) + k; }
            if ([kernel isEqual:@"helper"]) { want = i; for (uint32_t k = 0; k < (i & 3) + 1; k++) want += (i & 1023) + k; }
            if (got[i] != want && !bad++) first = i;
        }
        if (bad) [wrong addObject:[NSString stringWithFormat:@"%@ %u of %u from %u on", kernel, bad, threads, first]];
    }
    float *values = in.contents;
    for (int i = 0; i < 20000; i++) values[i * 4] = i >= 5000 && i < 5003, values[i * 4 + 1] = i >= 6000 && i < 6008;
    MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
    rpd.vertexFunction = [lib newFunctionWithName:@"vs"];
    rpd.fragmentFunction = [lib newFunctionWithName:@"fs"];
    rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> rps = [dev newRenderPipelineStateWithDescriptor:rpd error:&err];
    if (!rps) return FAIL(bug, "%s: render pipeline: %s", name, err.localizedDescription.UTF8String);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:8 height:1 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModeManaged;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:rps];
    [encoder setVertexBuffer:in offset:0 atIndex:0];
    [encoder setFragmentBuffer:in offset:0 atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit synchronizeResource:target];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    float pixels[8][4];
    [target getBytes:pixels bytesPerRow:sizeof pixels fromRegion:MTLRegionMake2D(0, 0, 8, 1) mipmapLevel:0];
    int vertexBad = 0, fragmentBad = 0;
    for (int i = 0; i < 8; i++) vertexBad += pixels[i][0] != 1, fragmentBad += pixels[i][1] != 1;
    if (vertexBad) [wrong addObject:[NSString stringWithFormat:@"vertex function (%d of 8 pixels)", vertexBad]];
    if (fragmentBad) [wrong addObject:[NSString stringWithFormat:@"fragment function (%d of 8 pixels)", fragmentBad]];
    if (wrong.count) return FAIL(bug, "%s: wrong past 64 KB: %s", name, [wrong componentsJoinedByString:@"; "].UTF8String);
    return PASS(bug, "%s: constant pointers read right past 64 KB in compute, vertex and fragment functions", name);
} }
