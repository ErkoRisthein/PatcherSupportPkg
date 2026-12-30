// n58-kepler-encoder-state: LegacyMetalCompat keeps what each Kepler encoder has bound, to put a mask of the depth textures at a buffer
// index that ANGLE's shaders leave free (item 62) and later the app's own buffer back. Each thread remembers its last encoder's, and
// the mask is set again only after a change: a new encoder at an old one's address must not get the old one's.
// Checks: render encoders made on one thread and used and freed on four, two at a time by turns, for 6 s. Eight draws each: depth and
// color textures by turns, the app's buffer, offset and bytes set at the hidden index while the mask is there. Argument: GPU name.
#import "repro.h"

static NSString *const source =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct ANGLEUniformBlock { float2 depthRange; uint misc; };\n"
    "struct VO { float4 p [[position]]; };\n"
    "vertex VO vs(uint id [[vertex_id]]) { VO o; o.p = float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1); return o; }\n"
    "fragment float4 angle(VO in [[stage_in]], constant ANGLEUniformBlock &ANGLE_angleUniforms [[buffer(17)]], texture2d<float> t [[texture(0)]]) {\n"
    "    return t.read(uint2(0)) + float(ANGLE_angleUniforms.misc); }\n"
    "fragment float4 plain(VO in [[stage_in]], constant float4 &app [[buffer(30)]]) { return app; }\n";
enum { kThreads = 4, kEncoders = 2, kDraws = 8 };
typedef struct {
    id<MTLCommandBuffer> commandBuffer;
    id<MTLRenderCommandEncoder> encoder;
    id<MTLTexture> target;
    id<MTLBuffer> app;
    float bytes[4];
} Work;

static void draw(id<MTLRenderCommandEncoder> encoder, NSUInteger pixel) {
    [encoder setScissorRect:(MTLScissorRect){pixel, 0, 1, 1}];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n58-kepler-encoder-state";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    if ([dev supportsFamily:MTLGPUFamilyMac2]) return SKIP(bug, "%s: family 2, where depth reads give undefined other channels", name);
    NSError *error = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error];
    if (!lib) return FAIL(bug, "%s: library: %s", name, error.localizedDescription.UTF8String);
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"angle"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> angle = [dev newRenderPipelineStateWithDescriptor:pd error:&error];
    pd.fragmentFunction = [lib newFunctionWithName:@"plain"];
    id<MTLRenderPipelineState> plain = [dev newRenderPipelineStateWithDescriptor:pd error:&error];
    if (!angle || !plain) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueueWithMaxCommandBufferCount:64];

    // a depth texture of 0.25 and a color texture
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:4 height:4 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> depth = [dev newTextureWithDescriptor:td];
    td.pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLTexture> color = [dev newTextureWithDescriptor:td];
    id<MTLCommandBuffer> clear = [queue commandBuffer];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = color;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0.125, 0.75, 2);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.depthAttachment.texture = depth;
    pass.depthAttachment.loadAction = MTLLoadActionClear;
    pass.depthAttachment.clearDepth = 0.25;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    [[clear renderCommandEncoderWithDescriptor:pass] endEncoding];
    if (!reproRun(clear)) return FAIL(bug, "%s: the clears failed", name);

    Work work[kThreads][kEncoders];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModeManaged;
    td.width = kDraws, td.height = 1;
    for (int t = 0; t < kThreads; t++)
        for (int e = 0; e < kEncoders; e++) {
            work[t][e].target = [dev newTextureWithDescriptor:td];
            work[t][e].app = [dev newBufferWithLength:1024 options:MTLResourceStorageModeShared];
        }
    pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(-1, -1, -1, -1);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    Work(*shared)[kEncoders] = work;
    static const char *const kWhat[kDraws] = {"depth, the encoder's first draw", "color, the app's buffer set at the hidden index", "depth, its offset set there",
        "the app's buffer read there", "the app's bytes read there", "color, after those", "the app's bytes again", "depth, the last draw"};
    unsigned rounds = 0;
    for (CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 6; CFAbsoluteTimeGetCurrent() < end; rounds++) @autoreleasepool {
        for (int t = 0; t < kThreads; t++)
            for (int e = 0; e < kEncoders; e++) {
                Work *w = &work[t][e];
                float *app = w->app.contents;
                for (int i = 0; i < 4; i++) {
                    app[i] = -7;
                    app[128 + i] = rounds * 64 + t * 8 + e * 4 + i;  // at offset 512
                    w->bytes[i] = -app[128 + i] - 1;
                }
                w->commandBuffer = [queue commandBuffer];
                pass.colorAttachments[0].texture = w->target;
                w->encoder = [w->commandBuffer renderCommandEncoderWithDescriptor:pass];
            }
        dispatch_apply(kThreads, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t t) { @autoreleasepool {
            Work *w = shared[t];
            static const uint32_t uniforms[4] = {0};
            for (int e = 0; e < kEncoders; e++) {
                [w[e].encoder setRenderPipelineState:angle];
                [w[e].encoder setFragmentBytes:uniforms length:sizeof uniforms atIndex:17];
            }
            for (int e = 0; e < kEncoders; e++) [w[e].encoder setFragmentTexture:depth atIndex:0], draw(w[e].encoder, 0);
            for (int e = 0; e < kEncoders; e++) {
                [w[e].encoder setFragmentBuffer:w[e].app offset:0 atIndex:30];
                [w[e].encoder setFragmentTexture:color atIndex:0];
                draw(w[e].encoder, 1);
            }
            for (int e = 0; e < kEncoders; e++) {
                [w[e].encoder setFragmentBufferOffset:512 atIndex:30];
                [w[e].encoder setFragmentTexture:depth atIndex:0];
                draw(w[e].encoder, 2);
            }
            for (int e = 0; e < kEncoders; e++) {
                [w[e].encoder setRenderPipelineState:plain];
                draw(w[e].encoder, 3);
                [w[e].encoder setFragmentBytes:w[e].bytes length:16 atIndex:30];
                draw(w[e].encoder, 4);
            }
            for (int e = 0; e < kEncoders; e++) {
                [w[e].encoder setRenderPipelineState:angle];
                [w[e].encoder setFragmentTexture:color atIndex:0];
                draw(w[e].encoder, 5);
                [w[e].encoder setRenderPipelineState:plain];
                draw(w[e].encoder, 6);
                [w[e].encoder setRenderPipelineState:angle];
                [w[e].encoder setFragmentTexture:depth atIndex:0];
                draw(w[e].encoder, 7);
                [w[e].encoder endEncoding];
                w[e].encoder = nil;
                id<MTLBlitCommandEncoder> blit = [w[e].commandBuffer blitCommandEncoder];
                [blit synchronizeResource:w[e].target];
                [blit endEncoding];
                [w[e].commandBuffer commit];
            }
        } });
        for (int t = 0; t < kThreads; t++)
            for (int e = 0; e < kEncoders; e++) {
                Work *w = &work[t][e];
                [w->commandBuffer waitUntilCompleted];
                if (w->commandBuffer.error) return FAIL(bug, "%s: round %u: %s", name, rounds, w->commandBuffer.error.localizedDescription.UTF8String);
                w->commandBuffer = nil;
                float got[kDraws][4];
                [w->target getBytes:got bytesPerRow:sizeof got fromRegion:MTLRegionMake2D(0, 0, kDraws, 1) mipmapLevel:0];
                static const float kDepth[4] = {0.25f, 0, 0, 1}, kColor[4] = {0.5f, 0.125f, 0.75f, 2};
                const float *want[kDraws] = {kDepth, kColor, kDepth, (float *)w->app.contents + 128, w->bytes, kColor, w->bytes, kDepth};
                for (int i = 0; i < kDraws; i++)
                    if (memcmp(got[i], want[i], 16))
                        return FAIL(bug, "%s: round %u, thread %d, encoder %d, draw %d (%s): (%g, %g, %g, %g), want (%g, %g, %g, %g)", name, rounds, t, e, i,
                                    kWhat[i], got[i][0], got[i][1], got[i][2], got[i][3], want[i][0], want[i][1], want[i][2], want[i][3]);
            }
    }
    return PASS(bug, "%s: %u rounds of %d encoders, used on other threads than they were made on: depth masks and the app's own buffers right in every draw",
                name, rounds, kThreads * kEncoders);
}}
