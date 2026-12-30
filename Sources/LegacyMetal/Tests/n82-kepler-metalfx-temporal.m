// n82-kepler-metalfx-temporal: a temporal scaler MetalFX says is supported must encode; on Kepler it crashed the app, since the compiler
// plugin lacks the quad-group functions it uses. Fix: GeForceAIRCompat has them (n81), and LegacyMetalCompat/Kepler.m, item 44.
// Checks: if supported, a 256 -> 512 scaler encodes a frame; if not, none is created. Argument: GPU name.
#import "repro.h"
#import <MetalFX/MetalFX.h>

enum { IN = 256, OUT = 512 };

static id<MTLTexture> texture(id<MTLDevice> dev, MTLPixelFormat format, NSUInteger size, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:size height:size mipmapped:NO];
    d.usage = usage, d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n82-kepler-metalfx-temporal";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        BOOL supported = [MTLFXTemporalScalerDescriptor supportsDevice:dev];
        MTLFXTemporalScalerDescriptor *sd = [MTLFXTemporalScalerDescriptor new];
        sd.inputWidth = IN, sd.inputHeight = IN, sd.outputWidth = OUT, sd.outputHeight = OUT;
        sd.colorTextureFormat = sd.outputTextureFormat = MTLPixelFormatRGBA16Float;
        sd.depthTextureFormat = MTLPixelFormatDepth32Float, sd.motionTextureFormat = MTLPixelFormatRG16Float;
        id<MTLFXTemporalScaler> scaler = [sd newTemporalScalerWithDevice:dev];
        if (!supported)
            return scaler ? FAIL(bug, "%s: MetalFX says the temporal scaler is unsupported but made one", dev.name.UTF8String)
                          : PASS(bug, "%s: MetalFX reports its temporal scaler unsupported and doesn't make one", dev.name.UTF8String);
        if (!scaler) return FAIL(bug, "%s: MetalFX says the temporal scaler is supported but made none", dev.name.UTF8String);
        id<MTLTexture> color = texture(dev, MTLPixelFormatRGBA16Float, IN, scaler.colorTextureUsage);
        id<MTLTexture> depth = texture(dev, MTLPixelFormatDepth32Float, IN, scaler.depthTextureUsage);
        id<MTLTexture> motion = texture(dev, MTLPixelFormatRG16Float, IN, scaler.motionTextureUsage);
        id<MTLTexture> output = texture(dev, MTLPixelFormatRGBA16Float, OUT, scaler.outputTextureUsage);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLBuffer> pixels = [dev newBufferWithLength:IN * IN * 8 options:MTLResourceStorageModeShared];
        __fp16 *p = pixels.contents;
        for (int i = 0; i < IN * IN; i++) {
            float x = (i % IN + 0.5f) / IN, y = (i / IN + 0.5f) / IN;
            p[i * 4] = (__fp16)x, p[i * 4 + 1] = (__fp16)y, p[i * 4 + 2] = (__fp16)(0.5f * (x + y)), p[i * 4 + 3] = 1;
            if (getenv("S58_DISC")) {  // a sharp disc instead: flat colors, an edge to keep
                bool in = hypotf(x - 0.5f, y - 0.5f) < 0.3f;
                p[i * 4] = in ? 1 : (__fp16)0.1f, p[i * 4 + 1] = in ? (__fp16)0.25f : (__fp16)0.6f, p[i * 4 + 2] = in ? (__fp16)0.5f : (__fp16)0.9f;
            }
        }
        id<MTLBuffer> zeros = [dev newBufferWithLength:IN * IN * 4 options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromBuffer:pixels sourceOffset:0 sourceBytesPerRow:IN * 8 sourceBytesPerImage:IN * IN * 8 sourceSize:MTLSizeMake(IN, IN, 1)
                   toTexture:color destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromBuffer:zeros sourceOffset:0 sourceBytesPerRow:IN * 4 sourceBytesPerImage:IN * IN * 4 sourceSize:MTLSizeMake(IN, IN, 1)
                   toTexture:depth destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromBuffer:zeros sourceOffset:0 sourceBytesPerRow:IN * 4 sourceBytesPerImage:IN * IN * 4 sourceSize:MTLSizeMake(IN, IN, 1)
                   toTexture:motion destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        scaler.colorTexture = color, scaler.depthTexture = depth, scaler.motionTexture = motion, scaler.outputTexture = output;
        scaler.inputContentWidth = IN, scaler.inputContentHeight = IN, scaler.reset = YES;
        [scaler encodeToCommandBuffer:cb];
        id<MTLBuffer> back = [dev newBufferWithLength:OUT * OUT * 8 options:MTLResourceStorageModeShared];
        blit = [cb blitCommandEncoder];
        [blit copyFromTexture:output sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(OUT, OUT, 1) toBuffer:back
            destinationOffset:0 destinationBytesPerRow:OUT * 8 destinationBytesPerImage:OUT * OUT * 8];
        [blit endEncoding];
        if (!reproRun(cb)) return FAIL(bug, "%s: command buffer failed", dev.name.UTF8String);
        for (int frame = 1; frame < 4; frame++) {  // quad variant: three more frames with history, the same picture
            cb = [q commandBuffer];
            scaler.reset = NO;
            [scaler encodeToCommandBuffer:cb];
            blit = [cb blitCommandEncoder];
            [blit copyFromTexture:output sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(OUT, OUT, 1) toBuffer:back
                destinationOffset:0 destinationBytesPerRow:OUT * 8 destinationBytesPerImage:OUT * OUT * 8];
            [blit endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: command buffer of frame %d failed", dev.name.UTF8String, frame);
        }
        const __fp16 *o = back.contents;
        double worst = 0;
        for (int i = 0; i < OUT * OUT; i++) {  // the red channel of a smooth ramp should come back near x
            float x = (i % OUT + 0.5f) / OUT, y = (i / OUT + 0.5f) / OUT, want[3] = {x, y, 0.5f * (x + y)};
            if (getenv("S58_DISC")) {
                float d = hypotf(x - 0.5f, y - 0.5f) - 0.3f;
                if (fabsf(d) < 4.0f / OUT) continue;  // within 4 pixels of the edge: anything between
                want[0] = d < 0 ? 1 : 0.1f, want[1] = d < 0 ? 0.25f : 0.6f, want[2] = d < 0 ? 0.5f : 0.9f;
            }
            for (int c = 0; c < 3; c++) worst = fmax(worst, isnan(o[i * 4 + c]) ? 1 : fabs(o[i * 4 + c] - want[c]));
        }
        if (getenv("S58_DUMP")) [[NSData dataWithBytes:o length:OUT * OUT * 8] writeToFile:@(getenv("S58_DUMP")) atomically:YES];
        if (worst > 0.05) return FAIL(bug, "%s: the temporal scaler's output is off by up to %.3f on a ramp", dev.name.UTF8String, worst);
        return PASS(bug, "%s: MetalFX's temporal scaler is supported, builds and upscales a ramp in red, green and blue over 4 frames (max error %.3f)", dev.name.UTF8String, worst);
    }
}
