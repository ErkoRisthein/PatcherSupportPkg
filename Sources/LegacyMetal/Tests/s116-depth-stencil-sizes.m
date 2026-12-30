// s116-depth-stencil-sizes: depth and stencil textures of any size must hold what copies and passes put into them. The AMD driver takes memory
// for 1D tiling for private ones up to 32 texels wide or 16 high, but tells the GPU that Stencil8 is 2D tiled, so its texels were read and
// written outside the texture. Fix: tools/fix_bronze_driver.py, item 3.
// Checks: Stencil8, Depth16Unorm, Depth32Float and Depth32Float_Stencil8 (its depth), 2D with one level, 225 sizes: copied in from a buffer or
// cleared by a pass, then read by a kernel and copied out. Two textures at a time, so that one can't reach into the other. Argument: GPU name.
#import "repro.h"

static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void readStencil(texture2d<uint> t [[texture(0)]], device float *out [[buffer(0)]], constant uint &width [[buffer(1)]],\n"
    "                        uint2 at [[thread_position_in_grid]]) { out[at.y * width + at.x] = t.read(at).x; }\n"
    "kernel void readDepth(depth2d<float> t [[texture(0)]], device float *out [[buffer(0)]], constant uint &width [[buffer(1)]],\n"
    "                      uint2 at [[thread_position_in_grid]]) { out[at.y * width + at.x] = t.read(at); }\n";

typedef struct { MTLPixelFormat format; const char *name; int bytes; } Format;
static const Format kFormats[] = {{MTLPixelFormatStencil8, "Stencil8", 1}, {MTLPixelFormatDepth16Unorm, "Depth16Unorm", 2},
                                  {MTLPixelFormatDepth32Float, "Depth32Float", 4}, {MTLPixelFormatDepth32Float_Stencil8, "Depth32Float_Stencil8", 4}};
static const int kSides[] = {1, 3, 8, 16, 17, 31, 32, 33, 64, 73, 100, 128, 129, 200, 300};
enum { kSideCount = sizeof kSides / sizeof *kSides, kTextures = 2 };

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLComputePipelineState> readingStencil, readingDepth;

static BOOL isStencil(const Format *f) { return f->format == MTLPixelFormatStencil8; }
static int step(int texture, int x, int y) { return 1 + (texture * 101 + x * 3 + y * 7) % 250; }
static float copiedValue(const Format *f, int texture, int x, int y) {
    const int value = step(texture, x, y);
    return isStencil(f) ? value : f->bytes == 2 ? value * 257 / 65535.f : value / 256.f;
}
static float clearedValue(const Format *f, int texture) { return isStencil(f) ? 77 + texture : (texture + 1) / 4.f; }
static float stored(const Format *f, const void *texel) {
    return f->bytes == 1 ? *(const uint8_t *)texel : f->bytes == 2 ? *(const uint16_t *)texel / 65535.f : *(const float *)texel;
}

typedef struct { int width, height, bytesPerRow; MTLBlitOption plane; } Extent;
static id<MTLBuffer> texelsToCopy(const Format *f, Extent size, int texture) {
    id<MTLBuffer> rows = [dev newBufferWithLength:(NSUInteger)size.bytesPerRow * size.height options:0];
    for (int y = 0; y < size.height; y++)
        for (int x = 0; x < size.width; x++) {
            void *texel = (char *)rows.contents + y * size.bytesPerRow + x * f->bytes;
            if (f->bytes == 1) *(uint8_t *)texel = step(texture, x, y);
            else if (f->bytes == 2) *(uint16_t *)texel = step(texture, x, y) * 257;
            else *(float *)texel = copiedValue(f, texture, x, y);
        }
    return rows;
}
static void clearInPass(id<MTLCommandBuffer> cb, const Format *f, id<MTLTexture> t, int texture) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassAttachmentDescriptor *target = isStencil(f) ? (id)pass.stencilAttachment : (id)pass.depthAttachment;
    target.texture = t;
    target.loadAction = MTLLoadActionClear;
    target.storeAction = MTLStoreActionStore;
    if (isStencil(f)) pass.stencilAttachment.clearStencil = (uint32_t)clearedValue(f, texture);
    else pass.depthAttachment.clearDepth = clearedValue(f, texture);
    [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
}

static NSString *fault(const Format *f, int width, int height, BOOL cleared) {
    const Extent size = {width, height, (width * f->bytes + 15) & ~15,
                       f->format == MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone};
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f->format width:width height:height mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> textures[kTextures];
    id<MTLBuffer> read[kTextures], copied[kTextures];
    for (int t = 0; t < kTextures; t++) textures[t] = [dev newTextureWithDescriptor:d];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    const MTLSize all = MTLSizeMake(width, height, 1);
    const MTLOrigin start = MTLOriginMake(0, 0, 0);
    const NSUInteger bytesPerImage = (NSUInteger)size.bytesPerRow * height;
    for (int t = 0; t < kTextures; t++) {
        if (cleared) {
            clearInPass(cb, f, textures[t], t);
            continue;
        }
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromBuffer:texelsToCopy(f, size, t) sourceOffset:0 sourceBytesPerRow:size.bytesPerRow sourceBytesPerImage:bytesPerImage
                  sourceSize:all toTexture:textures[t] destinationSlice:0 destinationLevel:0 destinationOrigin:start options:size.plane];
        [blit endEncoding];
    }
    for (int t = 0; t < kTextures; t++) {
        const uint32_t rowLength = width;
        read[t] = [dev newBufferWithLength:(NSUInteger)width * height * sizeof(float) options:0];
        copied[t] = [dev newBufferWithLength:bytesPerImage options:0];
        id<MTLComputeCommandEncoder> compute = [cb computeCommandEncoder];
        [compute setComputePipelineState:isStencil(f) ? readingStencil : readingDepth];
        [compute setTexture:textures[t] atIndex:0];
        [compute setBuffer:read[t] offset:0 atIndex:0];
        [compute setBytes:&rowLength length:sizeof rowLength atIndex:1];
        [compute dispatchThreads:all threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [compute endEncoding];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:textures[t] sourceSlice:0 sourceLevel:0 sourceOrigin:start sourceSize:all toBuffer:copied[t] destinationOffset:0
            destinationBytesPerRow:size.bytesPerRow destinationBytesPerImage:bytesPerImage options:size.plane];
        [blit endEncoding];
    }
    if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
    for (int t = 0; t < kTextures; t++)
        for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++) {
                const float want = cleared ? clearedValue(f, t) : copiedValue(f, t, x, y);
                const float seen[] = {((const float *)read[t].contents)[y * width + x],
                                      stored(f, (const char *)copied[t].contents + y * size.bytesPerRow + x * f->bytes)};
                for (int way = 0; way < 2; way++)
                    if (fabsf(seen[way] - want) > 2e-5f)
                        return [NSString stringWithFormat:@"%s, %s at (%d,%d): %g instead of %g", cleared ? "cleared" : "copied in",
                                                          way ? "then copied out" : "then read by a kernel", x, y, seen[way], want];
            }
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "s116-depth-stencil-sizes";
        dev = reproDevice(argc, argv, "AMD");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        queue = [dev newCommandQueue];
        NSError *error = nil;
        id<MTLLibrary> library = [dev newLibraryWithSource:[source stringByAppendingString:reproUniqueComment()] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", name, error.localizedDescription.UTF8String);
        readingStencil = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"readStencil"] error:&error];
        readingDepth = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"readDepth"] error:&error];
        if (!readingStencil || !readingDepth) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);

        int checked = 0, wrong = 0;
        NSString *first = nil;
        for (size_t f = 0; f < sizeof kFormats / sizeof *kFormats; f++)
            for (int size = 0; size < kSideCount * kSideCount; size++)
                for (int cleared = 0; cleared < 2; cleared++)
                    @autoreleasepool {
                        const int width = kSides[size / kSideCount], height = kSides[size % kSideCount];
                        NSString *found = fault(&kFormats[f], width, height, cleared);
                        checked++;
                        if (!found) continue;
                        wrong++;
                        if (!first) first = [NSString stringWithFormat:@"%s %dx%d %@", kFormats[f].name, width, height, found];
                    }
        if (wrong) return FAIL(bug, "%s: %d of %d wrong, first %s", name, wrong, checked, first.UTF8String);
        return PASS(bug, "%s: depth and stencil textures of %d sizes hold what copies and passes put into them", name, kSideCount * kSideCount);
    }
}
