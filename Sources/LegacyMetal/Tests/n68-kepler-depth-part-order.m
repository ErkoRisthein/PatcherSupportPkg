// n68-kepler-depth-part-order: the Kepler driver doesn't order a small upload into the depth part of a combined depth and stencil texture
// before the blit encoder's next command, so a copy out right after reads the old contents (up to 128x128; larger ones were right). Fix:
// LegacyMetalCompat/Kepler.m, item 53. Checks: both parts of Depth32Float_Stencil8, uploaded and copied out in one encoder, eight times with
// other values, hold the last values in seven sizes. Argument: GPU name.
#import "repro.h"

static const char *const bug = "n68-kepler-depth-part-order";
enum { kRounds = 8 };
static const NSUInteger kSizes[][2] = {{4, 3}, {16, 16}, {33, 17}, {64, 64}, {100, 73}, {128, 128}, {256, 256}};
typedef struct { const char *name; MTLBlitOption option; NSUInteger bytes; } Part;
static const Part kParts[] = {{"depth", MTLBlitOptionDepthFromDepthStencil, 4}, {"stencil", MTLBlitOptionStencilFromDepthStencil, 1}};

static void fill(void *to, Part part, NSUInteger texels, NSUInteger round) {
    for (NSUInteger i = 0; i < texels; i++) {
        const NSUInteger value = (i * 7 + round * 31) % 251;
        if (part.bytes == 4) ((float *)to)[i] = value / 256.f;
        else ((uint8_t *)to)[i] = value;
    }
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    NSUInteger checks = 0, wrong = 0;
    NSString *first = nil;
    for (int p = 0; p < 2; p++) for (size_t s = 0; s < sizeof kSizes / sizeof *kSizes; s++) {
        const Part part = kParts[p];
        const NSUInteger w = kSizes[s][0], h = kSizes[s][1], row = (w * part.bytes + 255) & ~255ul;
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:w height:h mipmapped:NO];
        d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> texture = [dev newTextureWithDescriptor:d];
        id<MTLBuffer> in = [dev newBufferWithLength:row * h options:0], out = [dev newBufferWithLength:row * h options:0];
        for (NSUInteger round = 0; round < kRounds; round++, checks++) @autoreleasepool {
            char *from = in.contents, *to = out.contents;
            for (NSUInteger y = 0; y < h; y++) fill(from + y * row, part, w, round + y);
            memset(to, 0xee, row * h);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit copyFromBuffer:in sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:row * h sourceSize:MTLSizeMake(w, h, 1)
                       toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0) options:part.option];
            [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                         toBuffer:out destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * h options:part.option];
            [blit endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: %s", dev.name.UTF8String, cb.error.localizedDescription.UTF8String ?: "the commands failed");
            NSUInteger rows = 0;
            for (NSUInteger y = 0; y < h; y++) rows += memcmp(from + y * row, to + y * row, w * part.bytes) != 0;
            wrong += rows != 0;
            if (rows && !first) first = [NSString stringWithFormat:@"%s part, %lux%lu, upload %lu: %lu of %lu rows", part.name, w, h, round, rows, h];
        }
    }
    if (wrong) return FAIL(bug, "%s: %lu of %lu copies out miss the upload before them, first %s", dev.name.UTF8String, wrong, checks, first.UTF8String);
    return PASS(bug, "%s: %lu copies out of depth and stencil parts hold the upload before them", dev.name.UTF8String, checks);
}}
