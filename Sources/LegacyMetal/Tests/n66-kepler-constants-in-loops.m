// n66-kepler-constants-in-loops: many small draws whose fragment constants change in between, with a fragment function that reads a
// `device` buffer in a loop, lost the GPU after a few frames (WebGPU in Chrome, Godot's Forward+). When another constant buffer is
// selected, the Kepler driver's command programs send PIPE_NOP three times, and that ends in an MMU fault. Fix: they are taken out of
// the driver file (tools/fix_kepler_driver.py). Checks: no command buffer fails, and every draw has its own constants and loop result.
// Argument: GPU name.
#import "repro.h"

enum { kWidth = 960, kHeight = 600, kCell = 24, kColumns = kWidth / kCell, kDraws = kColumns * (kHeight / kCell), kFrames = 300, kRounds = 40, kWaitSeconds = 10 };
enum { kOffsetStep = 256, kRowBytes = kWidth * 16 };

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 p [[position]]; uint draw [[flat]]; };\n"
    "vertex V v(uint i [[vertex_id]], constant uint &draw [[buffer(0)]]) {\n"
    "    float2 corner = float2(i == 1 || i == 2 || i == 4, i == 2 || i == 4 || i == 5) + float2(draw % 40, draw / 40);\n"
    "    return {float4(corner * float2(24. / 480, -24. / 300) + float2(-1, 1), 0.5, 1), draw};\n}\n"
    "fragment uint4 f(V in [[stage_in]], constant uint &bytes [[buffer(0)]], constant uint4 *moved [[buffer(1)]], device const uint *ones [[buffer(2)]]) {\n"
    "    uint sum = 0;\n"
    "    for (uint i = 0; i < 40; i++) {\n        uint one = ones[(i * 61 + in.draw) & 1023];\n        if (one == 7) break;\n        sum += one;\n    }\n"
    "    return uint4(in.draw, bytes, moved[3].y, sum);\n}\n";

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n66-kepler-constants-in-loops";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
        if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"v"];
        pd.fragmentFunction = [lib newFunctionWithName:@"f"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Uint;
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pipeline) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);

        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Uint width:kWidth height:kHeight mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [dev newTextureWithDescriptor:td];
        id<MTLBuffer> moved = [dev newBufferWithLength:kDraws * kOffsetStep options:0], ones = [dev newBufferWithLength:4096 options:0];
        id<MTLBuffer> back = [dev newBufferWithLength:kRowBytes * kHeight options:0];
        for (uint32_t draw = 0; draw < kDraws; draw++) ((uint32_t *)((char *)moved.contents + draw * kOffsetStep))[13] = draw ^ 0x5a5a;
        for (int i = 0; i < 1024; i++) ((uint32_t *)ones.contents)[i] = 1;

        id<MTLCommandQueue> queue = [dev newCommandQueue];
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        for (int frame = 0; frame < kFrames; frame++) {
            @autoreleasepool {
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = target;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
                [r setRenderPipelineState:pipeline];
                [r setFragmentBuffer:moved offset:0 atIndex:1];
                [r setFragmentBuffer:ones offset:0 atIndex:2];
                for (uint32_t draw = 0; draw < kDraws; draw++) {
                    uint32_t bytes = draw * 3;
                    [r setVertexBytes:&draw length:4 atIndex:0];
                    [r setFragmentBytes:&bytes length:4 atIndex:0];
                    [r setFragmentBufferOffset:draw * kOffsetStep atIndex:1];
                    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                }
                [r endEncoding];
                id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                [b copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kWidth, kHeight, 1)
                          toBuffer:back destinationOffset:0 destinationBytesPerRow:kRowBytes destinationBytesPerImage:kRowBytes * kHeight];
                [b endEncoding];
                [cb addCompletedHandler:^(id<MTLCommandBuffer> c) { dispatch_semaphore_signal(done); }];
                [cb commit];
                // a lost GPU fails this command buffer or one after it; nothing more is sent then, so that the next test finds a GPU
                if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, kWaitSeconds * NSEC_PER_SEC)))
                    return FAIL(bug, "%s: frame %d of %d: no answer from the GPU in %d s", name, frame, kFrames, kWaitSeconds);
                if (cb.status != MTLCommandBufferStatusCompleted)
                    return FAIL(bug, "%s: frame %d of %d lost the GPU: %s", name, frame, kFrames, cb.error.localizedDescription.UTF8String);
                // reading the whole picture back takes the CPU 0.1 s, so all frames but the last are checked at one pixel of each draw
                const int step = frame == kFrames - 1 ? 1 : kCell, first = step == 1 ? 0 : kCell / 2;
                for (int y = first; y < kHeight; y += step)
                    for (int x = first; x < kWidth; x += step) {
                        const uint32_t *p = (const uint32_t *)((const char *)back.contents + y * kRowBytes) + x * 4;
                        const uint32_t draw = y / kCell * kColumns + x / kCell;
                        if (p[0] != draw || p[1] != draw * 3 || p[2] != (draw ^ 0x5a5a) || p[3] != kRounds)
                            return FAIL(bug, "%s: frame %d, pixel (%d,%d), draw %u: got draw %u, bytes %u, buffer 0x%x, sum %u, want %u, 0x%x, %d", name, frame, x, y, draw, p[0], p[1],
                                        p[2], p[3], draw * 3, draw ^ 0x5a5a, kRounds);
                    }
            }
        }
        return PASS(bug, "%s: %d frames of %d draws, each with its own constants, and a loop over a buffer in every pixel", name, kFrames, kDraws);
    }
}
