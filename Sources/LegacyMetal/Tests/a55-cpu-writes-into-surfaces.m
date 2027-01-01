// a55-cpu-writes-into-surfaces: what the CPU writes into a texture on an IOSurface has to reach the GPU, also after the GPU has changed that texture.
// Apps share pictures through IOSurfaces. Of such a texture, a GPU with memory of its own has a copy besides the CPU's. The app does all that Metal asks
// for: it waits for the GPU, synchronizes the texture and calls replaceRegion. AMD's driver wrote the CPU's copy and the GPU kept its old texels.
// Each way is tried with the whole texture and with a part of it, whose surroundings must keep what the GPU put there. Argument: GPU name.
#import "repro.h"
#import <IOSurface/IOSurface.h>

enum { kSide = 64, kRowAlignment = 256, kRounds = 3 };
typedef enum { Clears, KernelWrites, CopiesFromBuffer, kChanges } GPUChange;
typedef enum { WholeLevel, WithSlice, ThroughView, kCalls } CPUCall;
static const char *const kChangeNames[] = {"a clear", "a kernel's writes", "a copy from a buffer"};
static const char *const kCallNames[] = {"replaceRegion", "replaceRegion with a slice", "replaceRegion on a view"};
static const struct { MTLPixelFormat format, view; const char *name; NSUInteger bytes; } kFormats[] = {
    {MTLPixelFormatR8Uint, MTLPixelFormatR8Sint, "R8Uint", 1}, {MTLPixelFormatRGBA8Uint, MTLPixelFormatR32Uint, "RGBA8Uint", 4},
    {MTLPixelFormatRGBA32Uint, MTLPixelFormatRGBA32Sint, "RGBA32Uint", 16}};
enum { kFormatCount = sizeof kFormats / sizeof *kFormats };

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLComputePipelineState> fill;

static void runBlit(void (^encode)(id<MTLBlitCommandEncoder> blit)) {
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    encode(blit);
    [blit endEncoding];
    reproRun(cb);
}
static id<MTLTexture> newSurfaceTexture(int format) {
    const NSUInteger row = (kSide * kFormats[format].bytes + kRowAlignment - 1) / kRowAlignment * kRowAlignment;
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)@{(id)kIOSurfaceWidth: @(kSide), (id)kIOSurfaceHeight: @(kSide),
        (id)kIOSurfaceBytesPerElement: @(kFormats[format].bytes), (id)kIOSurfaceBytesPerRow: @(row)});
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kFormats[format].format width:kSide height:kSide mipmapped:NO];
    d.storageMode = MTLStorageModeManaged;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
    id<MTLTexture> texture = surface ? [dev newTextureWithDescriptor:d iosurface:surface plane:0] : nil;
    if (surface) CFRelease(surface);
    return texture;
}
static void clearTo(id<MTLTexture> texture, uint8_t value) {
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    d.colorAttachments[0].texture = texture, d.colorAttachments[0].loadAction = MTLLoadActionClear, d.colorAttachments[0].storeAction = MTLStoreActionStore;
    d.colorAttachments[0].clearColor = MTLClearColorMake(value, value, value, value);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    [[cb renderCommandEncoderWithDescriptor:d] endEncoding];
    reproRun(cb);
}
static void writeWithKernel(id<MTLTexture> texture, uint8_t value) {
    const uint32_t color = value;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> pass = [cb computeCommandEncoder];
    [pass setComputePipelineState:fill];
    [pass setTexture:texture atIndex:0];
    [pass setBytes:&color length:sizeof color atIndex:0];
    [pass dispatchThreadgroups:MTLSizeMake(kSide / 8, kSide / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [pass endEncoding];
    reproRun(cb);
}
// A texel has `value` in the lowest byte of each channel; these copies fill all of a channel's bytes, so only the first byte of a texel is compared.
static void copyFromBuffer(id<MTLTexture> texture, int format, uint8_t value) {
    const NSUInteger row = kSide * kFormats[format].bytes < kRowAlignment ? kRowAlignment : kSide * kFormats[format].bytes;
    id<MTLBuffer> texels = [dev newBufferWithLength:row * kSide options:MTLResourceStorageModeShared];
    memset(texels.contents, value, texels.length);
    runBlit(^(id<MTLBlitCommandEncoder> blit) {
        [blit copyFromBuffer:texels sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:row * kSide sourceSize:MTLSizeMake(kSide, kSide, 1)
                   toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    });
}
static void changeOnGPU(id<MTLTexture> texture, int format, GPUChange change, uint8_t value) {
    if (change == Clears) clearTo(texture, value);
    else if (change == KernelWrites) writeWithKernel(texture, value);
    else copyFromBuffer(texture, format, value);
}
static void writeOnCPU(id<MTLTexture> texture, int format, CPUCall call, MTLRegion region, uint8_t value) {
    const NSUInteger row = region.size.width * kFormats[format].bytes;
    NSMutableData *texels = [NSMutableData dataWithLength:row * region.size.height];
    memset(texels.mutableBytes, value, texels.length);
    if (call == ThroughView) texture = [texture newTextureViewWithPixelFormat:kFormats[format].view];
    if (call == WithSlice) [texture replaceRegion:region mipmapLevel:0 slice:0 withBytes:texels.bytes bytesPerRow:row bytesPerImage:texels.length];
    else [texture replaceRegion:region mipmapLevel:0 withBytes:texels.bytes bytesPerRow:row];
}
static int wrongTexels(id<MTLTexture> texture, int format, MTLRegion written, uint8_t inside, uint8_t outside) {
    const NSUInteger bytes = kFormats[format].bytes, row = kSide * bytes < kRowAlignment ? kRowAlignment : kSide * bytes;
    id<MTLBuffer> read = [dev newBufferWithLength:row * kSide options:MTLResourceStorageModeShared];
    runBlit(^(id<MTLBlitCommandEncoder> blit) {
        [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
                     toBuffer:read destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * kSide];
    });
    int wrong = 0;
    for (NSUInteger y = 0; y < kSide; y++) for (NSUInteger x = 0; x < kSide; x++) {
        const BOOL isInside = x - written.origin.x < written.size.width && y - written.origin.y < written.size.height;
        wrong += ((const uint8_t *)read.contents)[y * row + x * bytes] != (isInside ? inside : outside);
    }
    return wrong;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a55-cpu-writes-into-surfaces";
    if (!(dev = reproDevice(argc, argv, "AMD"))) return SKIP(bug, "no such GPU");
    queue = [dev newCommandQueue];
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:
        @"kernel void fill(metal::texture2d<uint, metal::access::write> t [[texture(0)]], constant uint &color [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {"
         " t.write(metal::uint4(color), at); }"] options:nil error:&error];
    fill = library ? [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"fill"] error:&error] : nil;
    if (!fill) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);

    int ways = 0, wrongWays = 0;
    NSString *firstWrong = nil;
    for (int format = 0; format < kFormatCount; format++) for (GPUChange change = 0; change < kChanges; change++) for (CPUCall call = 0; call < kCalls; call++)
        for (int isPart = 0; isPart < 2; isPart++) @autoreleasepool {
            id<MTLTexture> texture = newSurfaceTexture(format);
            if (!texture) return FAIL(bug, "%s: no texture on an IOSurface", dev.name.UTF8String);
            const MTLRegion region = isPart ? MTLRegionMake2D(5, 9, 31, 22) : MTLRegionMake2D(0, 0, kSide, kSide);
            int wrong = 0;
            for (int round = 0; round < kRounds && !wrong; round++) {
                const uint8_t fromGPU = 20 + round, fromCPU = 90 + round;
                changeOnGPU(texture, format, change, fromGPU);
                runBlit(^(id<MTLBlitCommandEncoder> blit) { [blit synchronizeResource:texture]; });
                writeOnCPU(texture, format, call, region, fromCPU);
                wrong = wrongTexels(texture, format, region, fromCPU, fromGPU);
            }
            ways++, wrongWays += wrong > 0;
            if (wrong && !firstWrong) firstWrong = [NSString stringWithFormat:@"%s, %s of %s after %s: %d of %d texels", kFormats[format].name, kCallNames[call],
                                                    isPart ? "a part" : "everything", kChangeNames[change], wrong, kSide * kSide];
        }
    if (wrongWays) return FAIL(bug, "%s: %d of %d ways lose texels, first %s", dev.name.UTF8String, wrongWays, ways, firstWrong.UTF8String);
    return PASS(bug, "%s: the GPU gets what the CPU writes into a texture on an IOSurface, in %d ways", dev.name.UTF8String, ways);
}}
