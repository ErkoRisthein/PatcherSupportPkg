// n67-kepler-call-chain: a fragment function that calls one large function several times in a row, each time on the last result, took the
// Kepler compiler minutes and gigabytes, because the plugin inlines every call: QuartzCore's shader for all cases ("Xgc", built
// ahead by WindowServer after the first login) 3 minutes and 12.6 GB. Fix: GeForceAIRCompat, rollCallChains (one call in a loop).
// Checks: a smaller shader of the same kind takes at most a few times as long to build as one with a single call, and every pixel is what
// the CPU computes, for random steps: the same ones for all pixels, and others in neighboring pixels.
// Argument: GPU name.
#import "repro.h"
#import <objc/runtime.h>

enum { kCases = 140, kSteps = 6, kChains = 2, kSide = 64, kTexture = 16, kSets = 24, kStride = 8, kParameters = kSteps * kStride + 8 };
enum { kMostTimes = 5, kGiveUpSeconds = 240 };  // 12 calls: about 2 times with the fix, 12 and more without
enum { kHash = 0x9e3779b9u };

// step(op, c, used, parameters, texels): kCases cases of the same form, each with numbers of its own; the same in Metal and C
static NSString *source(void) {
    NSMutableString *s = [NSMutableString stringWithString:reproUniqueComment()];
    [s appendString:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "static __attribute__((noinline)) uint4 step(uchar op, uint4 c, thread uint &used, constant uint4 *q, texture2d<uint> t) {\n"
        "    uint4 p = q[used & 7];\n    switch (op) {\n"];
    for (int i = 1; i <= kCases; i++)
        [s appendFormat:@"    case %d: {\n        uint a = (c.x ^ p.x) + c.y * p.y + %d;\n"
                         "        if (a %% 7 > 2) { c = (c + p.yzwx) ^ (a * %uu); used += 1; } else if (c.x > p.y) c = c.wzyx * %d + p;\n"
                         "        uint3 h = c.xyz >> %d;\n        if (h.x > h.y) { h = h.x > h.z ? h.xzy : h.zxy; } else if (h.y > h.z) h = h.yxz;\n"
                         "        c = uint4(h * (p.w | 1), c.w + h.x);\n        if (c.y & %d) c += t.read(c.xz & %d); else c.z = min(c.z, %uu);\n        break;\n    }\n",
                        i, i, kHash, 2 * i + 1, i % 5, 1 << i % 9, kTexture - 1, 0xffffffffu / (unsigned)i];
    [s appendFormat:@"    default: break;\n    }\n    return c;\n}\n"
        "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.5, 1); }\n"
        "struct Ops { uchar op[%d][%d]; uchar vary; };\n"
        "fragment uint4 chain(float4 at [[position]], constant Ops &o [[buffer(0)]], constant uint4 *q [[buffer(1)]], texture2d<uint> t [[texture(0)]]) {\n"
        "    uint2 xy = uint2(at.xy);\n    uint4 c = uint4(xy, xy.x * 77u, xy.y * 991u), other = c.yxwz;\n    uint used = 0, usedOther = 0;\n", kChains, kSteps];
    for (int i = 0; i < kSteps; i++) [s appendFormat:@"    c = step(o.op[0][%d] + (xy.x & o.vary), c, used, q + %d, t);\n", i, i * kStride];
    for (int i = 0; i < kSteps; i++) [s appendFormat:@"    other = step(o.op[1][%d] + (xy.y & o.vary), other, usedOther, q + %d, t);\n", i, i * kStride];
    [s appendString:@"    return uint4(c.xyz + other.yzw, c.w ^ other.x) + uint4(used, usedOther, 0, 0);\n}\n"
        "fragment uint4 single(float4 at [[position]], constant Ops &o [[buffer(0)]], constant uint4 *q [[buffer(1)]], texture2d<uint> t [[texture(0)]]) {\n"
        "    uint used = 0;\n    return step(o.op[0][0], uint4(at), used, q, t) + used;\n}\n"];
    return s;
}
typedef struct { uint32_t x, y, z, w; } Four;
static Four step(int i, Four c, uint32_t *used, const Four *q, const Four *texels) {
    if (i < 1 || i > kCases) return c;
    const Four p = q[*used & 7];
    const uint32_t a = (c.x ^ p.x) + c.y * p.y + i;
    if (a % 7 > 2) {
        const uint32_t m = a * kHash;
        c = (Four){(c.x + p.y) ^ m, (c.y + p.z) ^ m, (c.z + p.w) ^ m, (c.w + p.x) ^ m};
        ++*used;
    } else if (c.x > p.y) c = (Four){c.w * (2 * i + 1) + p.x, c.z * (2 * i + 1) + p.y, c.y * (2 * i + 1) + p.z, c.x * (2 * i + 1) + p.w};
    uint32_t h[3] = {c.x >> i % 5, c.y >> i % 5, c.z >> i % 5}, n[3] = {h[0], h[1], h[2]};
    if (h[0] > h[1]) {
        if (h[0] > h[2]) n[1] = h[2], n[2] = h[1];
        else n[0] = h[2], n[1] = h[0], n[2] = h[1];
    } else if (h[1] > h[2]) n[0] = h[1], n[1] = h[0];
    c = (Four){n[0] * (p.w | 1), n[1] * (p.w | 1), n[2] * (p.w | 1), c.w + n[0]};
    if (c.y & 1u << i % 9) {
        const Four t = texels[(c.z & (kTexture - 1)) * kTexture + (c.x & (kTexture - 1))];
        c = (Four){c.x + t.x, c.y + t.y, c.z + t.z, c.w + t.w};
    } else c.z = MIN(c.z, 0xffffffffu / (unsigned)i);
    return c;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n67-kepler-call-chain";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        if (strncmp(object_getClassName(dev), "NVMTL", 5)) return SKIP(bug, "Kepler's compiler only; Intel's and AMD's take as long, see FIXES.md");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:source() options:nil error:&err];
        if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
        id<MTLRenderPipelineState> chain = nil;
        double seconds[2];
        for (int which = 0; which < 2; which++) {
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"v"];
            pd.fragmentFunction = [lib newFunctionWithName:which ? @"chain" : @"single"];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Uint;
            __block id<MTLRenderPipelineState> state = nil;
            __block NSError *problem = nil;
            dispatch_semaphore_t built = dispatch_semaphore_create(0);
            const CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
            [dev newRenderPipelineStateWithDescriptor:pd completionHandler:^(id<MTLRenderPipelineState> made, NSError *error) {
                state = made;
                problem = error;
                dispatch_semaphore_signal(built);
            }];
            // it's waited for however long it takes, so that the compiler isn't busy with it during the next test
            if (dispatch_semaphore_wait(built, dispatch_time(DISPATCH_TIME_NOW, (int64_t)kGiveUpSeconds * NSEC_PER_SEC)))
                return FAIL(bug, "%s: %d calls of a function with %d cases: not built in %d s", name, which ? kSteps * kChains : 1, kCases, kGiveUpSeconds);
            if (!state) return FAIL(bug, "%s: pipeline: %s", name, problem.localizedDescription.UTF8String);
            seconds[which] = CFAbsoluteTimeGetCurrent() - start;
            chain = state;
        }

        srandom(67);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Uint width:kTexture height:kTexture mipmapped:NO];
        id<MTLTexture> texture = [dev newTextureWithDescriptor:td];
        static Four texels[kTexture * kTexture], parameters[kParameters];
        for (int i = 0; i < kTexture * kTexture * 4; i++) ((uint32_t *)texels)[i] = (uint32_t)random();
        [texture replaceRegion:MTLRegionMake2D(0, 0, kTexture, kTexture) mipmapLevel:0 withBytes:texels bytesPerRow:kTexture * sizeof(Four)];
        td.width = td.height = kSide;
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [dev newTextureWithDescriptor:td];
        id<MTLBuffer> back = [dev newBufferWithLength:kSide * kSide * sizeof(Four) options:0];
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        for (int set = 0; set < kSets; set++) {
            struct { uint8_t op[kChains][kSteps], vary; } ops;
            ops.vary = set % 2 ? 7 : 0;
            for (int i = 0; i < kChains * kSteps; i++) ops.op[0][i] = random() % (kCases + 4);  // the last ones have no case
            for (int i = 0; i < kParameters * 4; i++) ((uint32_t *)parameters)[i] = (uint32_t)random() * 2 + (random() & 1);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = target;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
            [r setRenderPipelineState:chain];
            [r setFragmentBytes:&ops length:sizeof ops atIndex:0];
            [r setFragmentBytes:parameters length:sizeof parameters atIndex:1];
            [r setFragmentTexture:texture atIndex:0];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [r endEncoding];
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
                      toBuffer:back destinationOffset:0 destinationBytesPerRow:kSide * sizeof(Four) destinationBytesPerImage:kSide * kSide * sizeof(Four)];
            [b endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) return FAIL(bug, "%s: %s", name, cb.error.localizedDescription.UTF8String);
            for (uint32_t i = 0; i < kSide * kSide; i++) {
                const uint32_t x = i % kSide, y = i / kSide;
                Four c = {x, y, x * 77, y * 991}, other = {c.y, c.x, c.w, c.z};
                uint32_t used = 0, usedOther = 0;
                for (int k = 0; k < kSteps; k++) c = step((uint8_t)(ops.op[0][k] + (x & ops.vary)), c, &used, parameters + k * kStride, texels);
                for (int k = 0; k < kSteps; k++) other = step((uint8_t)(ops.op[1][k] + (y & ops.vary)), other, &usedOther, parameters + k * kStride, texels);
                const Four want = {c.x + other.y + used, c.y + other.z + usedOther, c.z + other.w, c.w ^ other.x}, got = ((const Four *)back.contents)[i];
                if (memcmp(&want, &got, sizeof want))
                    return FAIL(bug, "%s: set %d, pixel (%u,%u) is %08x %08x %08x %08x, want %08x %08x %08x %08x", name, set, x, y, got.x, got.y, got.z, got.w,
                                want.x, want.y, want.z, want.w);
            }
        }
        const int calls = kSteps * kChains;
        if (seconds[1] > kMostTimes * seconds[0])
            return FAIL(bug, "%s: %d calls of a function with %d cases took %.1f s to build, one call %.1f s", name, calls, kCases, seconds[1], seconds[0]);
        return PASS(bug, "%s: %d calls of a function with %d cases built in %.1f s, one call in %.1f s; %d sets of steps right", name, calls, kCases, seconds[1], seconds[0], kSets);
    }
}
