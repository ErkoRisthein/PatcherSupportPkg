// n122-first-constant-of-a-slow-function: the first constant a function reads is the one its draw set, when the function needs scratch memory.
// On Kepler, functions with more values than registers, or with an array indexed by a variable, now and then got what was at the constant's place in the
// driver's ring before: the one from 62 or 128 draws earlier, or nothing. Later reads in the same function were right, and addresses were never seen to be
// late. Here it's only a number that is written down, so the test is safe on every build. Fix: tools/fix_kepler_driver.py binds twice.
// Checks: 256 draws a pass, each with a number of its own (setVertexBytes, setFragmentBytes), which the vertex or the fragment function puts through an
// array of 24 or 119 numbers; every pixel has to have its draw's. Arguments: GPU name, passes per case (default 300, about 8 s per case on a GTX 770).
#import "repro.h"

static const char *const bug = "n122-first-constant-of-a-slow-function";
enum { kSide = 512, kCell = 32, kDraws = 256, kCases = 4, kFirst = 1000 };
static const struct { BOOL vertex; int size, turns; } kCase[kCases] = {{NO, 24, 100}, {NO, 119, 1000}, {YES, 24, 100}, {YES, 119, 300}};
typedef struct { uint32_t draw, turns, unused, number; } Constants;

static NSString *sourceOf(BOOL vertex, int size) {
    NSString *work = [NSString stringWithFormat:
        @"    float a[%d];\n    for (uint i = 0; i < %du; i++) a[i] = float(k.number);\n    uint x = k.draw;\n"
         "    for (uint t = 0; t < k.turns; t++) { x = (x * 5 + steps[t & 15] + 1) %% %du; a[x] = a[(x + steps[t & 7]) %% %du]; }\n"
         "    const uint number = uint(a[(x + steps[3]) %% %du]);\n", size, size, size, size, size];
    return [NSString stringWithFormat:
        @"#include <metal_stdlib>\nusing namespace metal;\nstruct Constants { uint draw, turns, unused, number; };\n"
         "struct Corner { float4 position [[position]]; uint number [[flat]]; };\n"
         "vertex Corner corner(uint i [[vertex_id]], constant Constants &k [[buffer(0)]], constant uint *steps [[buffer(1)]]) {\n%@"
         "    const float2 at = float2(k.draw %% 16, k.draw / 16) * 32 + 4 + float2(i == 1 ? 23 : 0, i == 2 ? 19 : 0);\n"
         "    return {float4(at / 256 - 1, 0, 1), number};\n}\n"
         "fragment uint2 slow(constant Constants &k [[buffer(0)]], constant uint *steps [[buffer(1)]]) {\n%@    return uint2(number, 1);\n}\n"
         "fragment uint2 handOn(Corner in [[stage_in]]) { return uint2(in.number, 1); }\n", vertex ? work : @"    const uint number = 0;\n", vertex ? @"    const uint number = 0;\n" : work];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const int passes = argc > 2 ? MAX(atoi(argv[2]), 1) : 300;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG32Uint width:kSide height:kSide mipmapped:NO];
        descriptor.storageMode = MTLStorageModePrivate;
        descriptor.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [dev newTextureWithDescriptor:descriptor];
        id<MTLBuffer> result = [dev newBufferWithLength:kSide * kSide * 8 options:MTLResourceStorageModeShared];
        uint32_t steps[16], number = 0;
        for (uint32_t i = 0; i < 16; i++) steps[i] = i * 7 + 3;
        NSMutableArray<NSString *> *wrong = [NSMutableArray array];
        for (int c = 0; c < kCases; c++) {
            const BOOL vertex = kCase[c].vertex;
            NSError *error = nil;
            id<MTLLibrary> library = [dev newLibraryWithSource:sourceOf(vertex, kCase[c].size) options:nil error:&error];
            if (!library) return FAIL(bug, "case %d didn't compile: %s", c, error.localizedDescription.UTF8String);
            MTLRenderPipelineDescriptor *made = [MTLRenderPipelineDescriptor new];
            made.vertexFunction = [library newFunctionWithName:@"corner"];
            made.fragmentFunction = [library newFunctionWithName:vertex ? @"handOn" : @"slow"];
            made.colorAttachments[0].pixelFormat = MTLPixelFormatRG32Uint;
            id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:made error:&error];
            if (!pipeline) return FAIL(bug, "no pipeline for case %d: %s", c, error.localizedDescription.UTF8String);
            long draws = 0, missing = 0, earlier = 0;
            for (int pass = 0; pass < passes; pass++) @autoreleasepool {
                const uint32_t before = number;
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                MTLRenderPassDescriptor *to = [MTLRenderPassDescriptor renderPassDescriptor];
                to.colorAttachments[0].texture = target;
                to.colorAttachments[0].loadAction = MTLLoadActionClear;
                to.colorAttachments[0].storeAction = MTLStoreActionStore;
                to.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
                id<MTLRenderCommandEncoder> render = [cb renderCommandEncoderWithDescriptor:to];
                [render setRenderPipelineState:pipeline];
                [render setVertexBytes:steps length:sizeof steps atIndex:1];
                if (!vertex) [render setFragmentBytes:steps length:sizeof steps atIndex:1];
                for (uint32_t i = 0; i < kDraws; i++) {
                    const Constants k = {i, kCase[c].turns, 0, kFirst + number++};
                    [render setVertexBytes:&k length:sizeof k atIndex:0];
                    if (!vertex) [render setFragmentBytes:&k length:sizeof k atIndex:0];
                    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
                [render endEncoding];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
                             toBuffer:result destinationOffset:0 destinationBytesPerRow:kSide * 8 destinationBytesPerImage:kSide * kSide * 8];
                [blit endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.error) return FAIL(bug, "case %d: %s", c, cb.error.localizedDescription.UTF8String);
                const uint32_t *pixels = result.contents;
                for (uint32_t i = 0; i < kDraws; i++) {
                    const uint32_t want = kFirst + before + i;
                    int drawn = 0, other = 0;
                    uint32_t got = 0;
                    for (int y = 0; y < kCell; y++)
                        for (int x = 0; x < kCell; x++) {
                            const uint32_t *v = pixels + 2 * ((kSide - 1 - ((int)i / 16 * kCell + y)) * kSide + (int)i % 16 * kCell + x);  // the number, 1 if drawn
                            drawn += v[1];
                            if (v[1] && v[0] != want) other++, got = v[0];
                        }
                    missing += !drawn;
                    draws += other != 0;
                    earlier += other && got >= kFirst && got < want;
                }
            }
            if (draws || missing)
                [wrong addObject:[NSString stringWithFormat:@"%s function, %d numbers: %ld of %d draws (%ld with an earlier draw's number)%@", vertex ? "vertex" : "fragment", kCase[c].size,
                                                            draws, passes * kDraws, earlier, missing ? [NSString stringWithFormat:@", %ld not drawn", missing] : @""]];
        }
        if (wrong.count) return FAIL(bug, "another number than the draw's own: %s", [wrong componentsJoinedByString:@"; "].UTF8String);
        return PASS(bug, "%d draws in each of %d cases have their own number", passes * kDraws, kCases);
    }
}
