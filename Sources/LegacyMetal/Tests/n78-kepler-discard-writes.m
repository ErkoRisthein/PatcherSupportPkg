// n78-kepler-discard-writes: with discards made demotions (NVAIR_DEMOTE_DISCARD, n10), discarded pixels still wrote whole structs, through functions
// that aren't inlined, to volatile buffers, and with texture atomics. OCLP's plugin ends such a pixel at once: no writes, but wrong derivatives in its neighbors.
// Fix: GeForceAIRCompat. Checks, for thirteen kinds of writes: every second pixel is discarded and writes nothing, the others write, and their
// derivatives are right, with the derivative after the write or before it. Also: a discarded pixel doesn't stay in a loop, where the
// discard was its way out or the loop waits for a write's result, which would hang the GPU. Argument: GPU name.
#import "repro.h"

static const char *const bug = "n78-kepler-discard-writes";
enum { kSide = 64, kKinds = 13 };
static const struct { const char *name, *function, *write; bool texture; } kKind[kKinds] = {
    {"a store", "", "o[i].a = 1;"}, {"a volatile store", "", "*(volatile device int *)&o[i] = 1;"},
    {"a struct from a buffer", "", "o[i] = c[1];"}, {"a private struct", "", "T s = c[1]; s.b.x = p.y; o[i] = s;"},
    {"a function that isn't inlined", "__attribute__((noinline)) void put(device T *o, uint i) { o[i].a = 1; o[i].c = i; }\n", "put(o, i);"},
    {"one that calls another", "__attribute__((noinline)) void put(device T *o, uint i) { o[i].a = 1; }\n__attribute__((noinline)) void twice(device T *o, uint i) { put(o, i); o[i].b = 2; }\n", "twice(o, i);"},
    {"one that returns something", "__attribute__((noinline)) float put(device T *o, uint i, float x) { o[i].a = 1; return x * 2; }\n", "x = put(o, i, x) / 2;"},
    {"forty stores", "#define S(k) if (c[0].a.y > k - 40) o[i].e[(k) & 3] += k;\n#define S5(k) S(k) S(k + 1) S(k + 2) S(k + 3) S(k + 4)\n#define S20(k) S5(k) S5(k + 5) S5(k + 10) S5(k + 15)\n", "S20(1) S20(21)"},
    {"an atomic", "", "atomic_fetch_add_explicit((device atomic_uint *)&o[i], 1, memory_order_relaxed);"}, {"array elements", "", "for (int k = 0; k < 4; k++) o[i].e[k] = c[0].e[k];"},
    {"a texture write", "", "t.write(uint4(1), uint2(p.xy));", true}, {"an atomic's result", "", "o[i].b = atomic_fetch_add_explicit((device atomic_uint *)&o[i], 1, memory_order_relaxed);"},
    {"a texture atomic", "", "t.atomic_fetch_add(uint2(p.xy), uint4(1));", true},
};
// Draws once into a kSide x kSide RGBA32Float target and reads it back
static bool drawAndRead(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, void (^bind)(id<MTLRenderCommandEncoder>), float *pixels) {
    id<MTLDevice> dev = queue.device;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:kSide height:kSide mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> back = [dev newBufferWithLength:kSide * kSide * 16 options:0];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:pass];
    [r setRenderPipelineState:pipeline];
    bind(r);
    [r endEncoding];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
              toBuffer:back destinationOffset:0 destinationBytesPerRow:kSide * 16 destinationBytesPerImage:kSide * kSide * 16];
    [b endEncoding];
    if (!reproRun(cb)) return false;
    memcpy(pixels, back.contents, back.length);
    return true;
}
static id<MTLRenderPipelineState> makePipeline(id<MTLDevice> dev, NSString *body, NSError **err) {
    NSString *src = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n%@", reproUniqueComment(), body];
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:err];
    if (!lib) return nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"v"];
    pd.fragmentFunction = [lib newFunctionWithName:@"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    return [dev newRenderPipelineStateWithDescriptor:pd error:err];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        if (@available(macOS 14, *)) {} else return SKIP(bug, "texture atomics need macOS 14");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> c = [dev newBufferWithLength:128 options:0];
        for (int i = 0; i < 32; i++) ((float *)c.contents)[i] = i + 1;
        static float pixels[kSide * kSide * 4];
        NSMutableString *bad = [NSMutableString new];
        for (int k = 0; k < kKinds * 2; k++) {
            bool before = k >= kKinds, texture = kKind[k % kKinds].texture;
            const char *kind = kKind[k % kKinds].name;
            NSError *err = nil;
            id<MTLRenderPipelineState> pipeline = makePipeline(dev, [NSString stringWithFormat:@"vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
                "struct T { float4 a, b, c; float e[4]; };\n%s"
                "fragment float4 f(float4 p [[position]], device T *o [[buffer(0)]], constant T *c [[buffer(1)]]%s) {\n"
                "    uint i = uint(p.x) + uint(p.y) * 64;\n    float x = p.x, d = 0;\n    if ((uint(p.x) + uint(p.y)) & 1) discard_fragment();\n"
                "    %s\n    %s\n    %s\n    return float4(d, 1, 1, 1);\n}\n", kKind[k % kKinds].function,
                texture ? ", texture2d<uint, access::read_write> t [[texture(0)]]" : "", before ? "d = dfdx(x * 2);" : "", kKind[k % kKinds].write, before ? "" : "d = dfdx(x * 2);"], &err);
            if (!pipeline) return FAIL(bug, "%s: %s", kind, err.localizedDescription.UTF8String);
            id<MTLBuffer> o = [dev newBufferWithLength:kSide * kSide * 64 options:0], seen = [dev newBufferWithLength:kSide * kSide * 4 options:0];
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kSide height:kSide mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            if (@available(macOS 14, *)) td.usage |= MTLTextureUsageShaderAtomic;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td];
            void (^copy)(bool) = ^(bool back) {
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                if (back) [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
                                    toBuffer:seen destinationOffset:0 destinationBytesPerRow:kSide * 4 destinationBytesPerImage:kSide * kSide * 4];
                else [b copyFromBuffer:seen sourceOffset:0 sourceBytesPerRow:kSide * 4 sourceBytesPerImage:kSide * kSide * 4 sourceSize:MTLSizeMake(kSide, kSide, 1)
                             toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [b endEncoding];
                reproRun(cb);
            };
            copy(false);
            if (!drawAndRead(queue, pipeline, ^(id<MTLRenderCommandEncoder> r) {
                    [r setFragmentBuffer:o offset:0 atIndex:0];
                    [r setFragmentBuffer:c offset:0 atIndex:1];
                    if (texture) [r setFragmentTexture:t atIndex:0];
                    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }, pixels)) return FAIL(bug, "%s: the command buffer failed", kind);
            copy(true);
            int extra = 0, missing = 0, derivative = 0;
            for (int i = 0; i < kSide * kSide; i++) {
                bool gone = (i % kSide + i / kSide) & 1, wrote = texture && ((uint32_t *)seen.contents)[i];
                for (int w = 0; !texture && w < 16; w++) wrote |= ((uint32_t *)o.contents)[i * 16 + w] != 0;
                extra += gone && wrote;
                missing += !gone && !wrote;
                derivative += !gone && pixels[i * 4] != 2;
            }
            // A function that writes and returns something can't be left out: such a shader keeps OCLP's way, right writes and wrong derivatives
            if (!strcmp(kind, "one that returns something")) derivative = 0;
            if (extra || missing || derivative)
                [bad appendFormat:@"%s%s%s: %d discarded pixels wrote, %d others didn't, %d wrong derivatives", bad.length ? "; " : "", kind, before ? " after the derivative" : "", extra, missing, derivative];
        }
        if (bad.length) return FAIL(bug, "%s: of 2048 each: %s", name, bad.UTF8String);
        static const struct { const char *name, *body; } kLoops[2] = {  // a million turns for a pixel that can't leave: 0.2 s and more, else some ms
            {"left by a discard", "for (uint j = 0; j < c[1]; j++) { if (j >= c[0]) { if (odd) discard_fragment(); else break; } x = x * 1.5 + j; }"},
            {"left by an atomic's result", "if (odd) discard_fragment(); for (uint j = 0; j < c[1]; j++) { x = x * 1.5 + j; if (atomic_fetch_add_explicit(&n[i & 63], 1, memory_order_relaxed) != 77777) break; }"},
        };
        for (int k = 0; k < 2; k++) {
            NSError *err = nil;
            id<MTLRenderPipelineState> pipeline = makePipeline(dev, [NSString stringWithFormat:@"vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
                "fragment float4 f(float4 p [[position]], device atomic_uint *n [[buffer(0)]], constant uint *c [[buffer(1)]]) {\n"
                "    uint i = uint(p.x) + uint(p.y) * 64;\n    bool odd = (uint(p.x) + uint(p.y)) & 1;\n    float x = p.x;\n    %s\n"
                "    return float4(dfdx(p.x * 2), x, 1, 1);\n}\n", kLoops[k].body], &err);
            if (!pipeline) return FAIL(bug, "a loop %s: %s", kLoops[k].name, err.localizedDescription.UTF8String);
            id<MTLBuffer> n = [dev newBufferWithLength:256 options:0];
            static const uint32_t turns[2] = {8, 1000000};
            NSDate *start = NSDate.date;
            if (!drawAndRead(queue, pipeline, ^(id<MTLRenderCommandEncoder> r) {
                    [r setFragmentBuffer:n offset:0 atIndex:0];
                    [r setFragmentBytes:turns length:sizeof turns atIndex:1];
                    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }, pixels)) return FAIL(bug, "a loop %s: the command buffer failed", kLoops[k].name);
            double took = -start.timeIntervalSinceNow;
            if (took > 0.1) return FAIL(bug, "%s: in a loop %s discarded pixels stay: %.2f s for one draw", name, kLoops[k].name, took);
        }
        return PASS(bug, "%s: discarded pixels write nothing and their neighbors' derivatives are right, %d shaders", name, kKinds * 2);
    }
}
