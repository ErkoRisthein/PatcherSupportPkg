// i123-intel-temporal-scaler-motion: MetalFX's temporal scaler needs quad-group functions. Without them it crashed the app
// on Haswell and Ivy Bridge (s58); s58 and n82 scale a still picture. Fix: IntelTextureAtomics, INTEL_SIMD_GROUP_FIX (n81).
// Checks: a pattern that moves 1.25 pixels a frame, drawn with jitter as games do, comes out closer to the true picture than each frame scaled
// up by itself. Argument: GPU name.
#import "repro.h"
#import <MetalFX/MetalFX.h>

static const char *const bug = "i123-intel-temporal-scaler-motion";
enum { kIn = 256, kOut = 512, kFrames = 24, kEdge = 32 };  // kEdge: output pixels left out at the borders, where new content comes in
static const float kStep = 1.25f;  // input pixels to the right per frame

static float halton(int i, int base) {
    float f = 1, r = 0;
    for (; i > 0; i /= base) f /= base, r += f * (i % base);
    return r;
}
static float pattern(float x, float y) {  // x, y in input pixels: stripes finer than the input can hold in one frame, on a slow ramp
    return 0.5f + 0.2f * sinf(x * 1.9f + y * 0.7f) + 0.2f * sinf(y * 0.31f - x * 0.17f);
}

static id<MTLTexture> texture(id<MTLDevice> dev, MTLPixelFormat format, NSUInteger size, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:size height:size mipmapped:NO];
    d.usage = usage, d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}
static void upload(id<MTLBlitCommandEncoder> blit, id<MTLBuffer> from, id<MTLTexture> to, NSUInteger texelBytes) {
    [blit copyFromBuffer:from sourceOffset:0 sourceBytesPerRow:kIn * texelBytes sourceBytesPerImage:kIn * kIn * texelBytes sourceSize:MTLSizeMake(kIn, kIn, 1)
               toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
}
static float bilinear(const __fp16 *in, float x, float y) {  // x, y in input pixels
    const float fx = x - 0.5f, fy = y - 0.5f;
    const int ix = (int)floorf(fx), iy = (int)floorf(fy);
    const float ax = fx - ix, ay = fy - iy;
#define AT(X, Y) in[((Y) * kIn + (X)) * 4]
    return (AT(ix, iy) * (1 - ax) + AT(ix + 1, iy) * ax) * (1 - ay) + (AT(ix, iy + 1) * (1 - ax) + AT(ix + 1, iy + 1) * ax) * ay;
#undef AT
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        MTLFXTemporalScalerDescriptor *sd = [MTLFXTemporalScalerDescriptor new];
        sd.inputWidth = sd.inputHeight = kIn, sd.outputWidth = sd.outputHeight = kOut;
        sd.colorTextureFormat = sd.outputTextureFormat = MTLPixelFormatRGBA16Float;
        sd.depthTextureFormat = MTLPixelFormatDepth32Float, sd.motionTextureFormat = MTLPixelFormatRG16Float;
        if (![MTLFXTemporalScalerDescriptor supportsDevice:dev]) return FAIL(bug, "%s: MetalFX reports the temporal scaler as not supported", dev.name.UTF8String);
        id<MTLFXTemporalScaler> scaler = [sd newTemporalScalerWithDevice:dev];
        if (!scaler) return FAIL(bug, "%s: no temporal scaler", dev.name.UTF8String);
        id<MTLTexture> color = texture(dev, MTLPixelFormatRGBA16Float, kIn, scaler.colorTextureUsage), depth = texture(dev, MTLPixelFormatDepth32Float, kIn, scaler.depthTextureUsage);
        id<MTLTexture> motion = texture(dev, MTLPixelFormatRG16Float, kIn, scaler.motionTextureUsage), output = texture(dev, MTLPixelFormatRGBA16Float, kOut, scaler.outputTextureUsage);
        id<MTLBuffer> pixels = [dev newBufferWithLength:kIn * kIn * 8 options:0], depths = [dev newBufferWithLength:kIn * kIn * 4 options:0];
        id<MTLBuffer> motions = [dev newBufferWithLength:kIn * kIn * 4 options:0], back = [dev newBufferWithLength:kOut * kOut * 8 options:0];
        for (int i = 0; i < kIn * kIn; i++) {
            ((float *)depths.contents)[i] = 0.5f;
            ((__fp16 *)motions.contents)[i * 2] = -kStep, ((__fp16 *)motions.contents)[i * 2 + 1] = 0;  // to where the pixel was a frame ago
        }
        scaler.colorTexture = color, scaler.depthTexture = depth, scaler.motionTexture = motion, scaler.outputTexture = output;
        scaler.inputContentWidth = scaler.inputContentHeight = kIn;
        scaler.motionVectorScaleX = scaler.motionVectorScaleY = 1;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        for (int frame = 0; frame < kFrames; frame++) @autoreleasepool {
            const float jx = halton(frame % 16 + 1, 2) - 0.5f, jy = halton(frame % 16 + 1, 3) - 0.5f;
            __fp16 *p = pixels.contents;
            for (int i = 0; i < kIn * kIn; i++) {
                p[i * 4] = p[i * 4 + 1] = p[i * 4 + 2] = (__fp16)pattern(i % kIn + 0.5f + jx - frame * kStep, i / kIn + 0.5f + jy);
                p[i * 4 + 3] = 1;
            }
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            upload(blit, pixels, color, 8), upload(blit, depths, depth, 4), upload(blit, motions, motion, 4);
            [blit endEncoding];
            scaler.jitterOffsetX = -jx, scaler.jitterOffsetY = -jy, scaler.reset = frame == 0;
            [scaler encodeToCommandBuffer:commands];
            blit = [commands blitCommandEncoder];
            [blit copyFromTexture:output sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kOut, kOut, 1) toBuffer:back
                destinationOffset:0 destinationBytesPerRow:kOut * 8 destinationBytesPerImage:kOut * kOut * 8];
            [blit endEncoding];
            if (!reproRun(commands)) return FAIL(bug, "%s: the command buffer of frame %d failed", dev.name.UTF8String, frame);
        }
        double scaled = 0, single = 0;
        long n = 0;
        for (int y = kEdge; y < kOut - kEdge; y++)
            for (int x = kEdge; x < kOut - kEdge; x++, n++) {
                const float inX = (x + 0.5f) * kIn / kOut, inY = (y + 0.5f) * kIn / kOut, truth = pattern(inX - (kFrames - 1) * kStep, inY);
                const float value = ((const __fp16 *)back.contents)[(y * kOut + x) * 4], alone = bilinear(pixels.contents, inX, inY);
                scaled += isfinite(value) ? (value - truth) * (value - truth) : 1, single += (alone - truth) * (alone - truth);
            }
        scaled = sqrt(scaled / n), single = sqrt(single / n);
        if (scaled > single * 0.8) return FAIL(bug, "%s: off by %.4f on average, a single frame scaled up by %.4f", dev.name.UTF8String, scaled, single);
        return PASS(bug, "%s: a moving picture comes out off by %.4f on average, a single frame scaled up by %.4f", dev.name.UTF8String, scaled, single);
    }
}
