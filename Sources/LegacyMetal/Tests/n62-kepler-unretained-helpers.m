// n62-kepler-unretained-helpers: in a command buffer that retains nothing (commandBufferWithUnretainedReferences, or a descriptor that
// says so: MoltenVK has both) the library's own temporary objects must live until the GPU is done. Fix: LegacyMetalCompat, Kepler.m
// (visibility slots and records of item 59, resolve textures of item 55). Checks: visibility results and a resolve into level 1 in such
// command buffers, with everything the app itself uses kept alive, and other buffers and textures made and written between encoding and
// commit, which must keep what they hold. Argument: GPU name.
#import "repro.h"

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
    "struct Half { float4 color [[color(0)]]; uint mask [[sample_mask]]; };\n"
    "fragment Half f() { return {float4(1), 3}; }\n";

enum { kSize = 32, kRounds = 40, kDraws = 5, kLargest = 1 << 20 };

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n62-kepler-unretained-helpers";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
        if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"v"];
        pd.fragmentFunction = [lib newFunctionWithName:@"f"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        pd.rasterSampleCount = 4;
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pipeline) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSize height:kSize
                                                                                  mipmapped:NO];
        td.textureType = MTLTextureType2DMultisample;
        td.sampleCount = 4;
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> samples = [dev newTextureWithDescriptor:td];
        td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSize * 2 height:kSize * 2
                                                            mipmapped:YES];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [dev newTextureWithDescriptor:td];
        td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSize height:kSize mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLCommandQueue> queue = [dev newCommandQueue], other = [dev newCommandQueue];
        id<MTLBuffer> visible = [dev newBufferWithLength:kRounds * 8 options:MTLResourceStorageModeShared];
        id<MTLBuffer> out = [dev newBufferWithLength:kSize * kSize * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> contents = [dev newBufferWithLength:kLargest * 8 + kSize * kSize * 16 options:MTLResourceStorageModeShared];
        MTLCommandBufferDescriptor *nothingRetained = [MTLCommandBufferDescriptor new];
        nothingRetained.retainedReferences = NO;
        int wrongCounts = 0, wrongPixels = 0, overwritten = 0;
        uint64_t badCount = 0;
        unsigned badPixel = 0;
        const uint64_t want = kDraws * kSize * kSize * 2;  // 2 of 4 samples
        for (int round = 0; round < kRounds; round++) {
            id<MTLCommandBuffer> cb = round & 1 ? [queue commandBufferWithDescriptor:nothingRetained] : [queue commandBufferWithUnretainedReferences];
            @autoreleasepool {
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = samples;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
                rp.colorAttachments[0].resolveTexture = target;
                rp.colorAttachments[0].resolveLevel = 1;
                rp.visibilityResultBuffer = visible;
                id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                [re setRenderPipelineState:pipeline];
                [re setVisibilityResultMode:MTLVisibilityResultModeCounting offset:round * 8];
                for (int i = 0; i < kDraws; i++) [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [re endEncoding];
                id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                [b copyFromTexture:target sourceSlice:0 sourceLevel:1 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1)
                          toBuffer:out destinationOffset:0 destinationBytesPerRow:kSize * 4 destinationBytesPerImage:kSize * kSize * 4];
                [b endEncoding];
            }
            // take over whatever has been freed, and write to it
            NSMutableArray *buffers = [NSMutableArray array], *textures = [NSMutableArray array];
            @autoreleasepool {
                id<MTLCommandBuffer> fill = [other commandBuffer];
                id<MTLBlitCommandEncoder> b = [fill blitCommandEncoder];
                for (NSUInteger length = 16; length <= kLargest; length *= 2)
                    for (int copy = 0; copy < 4; copy++) {
                        id<MTLBuffer> taker = [dev newBufferWithLength:length options:copy & 1 ? MTLResourceStorageModePrivate
                                                                                               : MTLResourceStorageModeShared];
                        [b fillBuffer:taker range:NSMakeRange(0, length) value:0x5a];
                        [buffers addObject:taker];
                    }
                for (int copy = 0; copy < 4; copy++) {
                    id<MTLTexture> taker = [dev newTextureWithDescriptor:td];
                    [b copyFromBuffer:buffers.lastObject sourceOffset:0 sourceBytesPerRow:kSize * 4 sourceBytesPerImage:kSize * kSize * 4
                           sourceSize:MTLSizeMake(kSize, kSize, 1) toTexture:taker destinationSlice:0 destinationLevel:0
                    destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [textures addObject:taker];
                }
                [b endEncoding];
                [fill commit];
                [fill waitUntilCompleted];
            }
            if (!reproRun(cb)) return FAIL(bug, "%s: round %d: command buffer failed: %s", name, round, cb.error.localizedDescription.UTF8String);
            // nothing of it may have been written by the command buffer
            @autoreleasepool {
                id<MTLCommandBuffer> read = [other commandBuffer];
                id<MTLBlitCommandEncoder> b = [read blitCommandEncoder];
                NSUInteger end = 0;
                for (id<MTLBuffer> taker in buffers) {
                    [b copyFromBuffer:taker sourceOffset:0 toBuffer:contents destinationOffset:end size:taker.length];
                    end += taker.length;
                }
                for (id<MTLTexture> taker in textures) {
                    [b copyFromTexture:taker sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1)
                              toBuffer:contents destinationOffset:end destinationBytesPerRow:kSize * 4 destinationBytesPerImage:kSize * kSize * 4];
                    end += kSize * kSize * 4;
                }
                [b endEncoding];
                if (!reproRun(read)) return FAIL(bug, "%s: round %d: reading back failed", name, round);
                const uint8_t *p = contents.contents;
                BOOL written = NO;
                for (NSUInteger k = 0; !written && k < end; k++) written = p[k] != 0x5a;
                overwritten += written;
            }
            uint64_t count = ((uint64_t *)visible.contents)[round];
            if (count != want && !wrongCounts++) badCount = count;
            unsigned pixel = ((uint8_t *)out.contents)[kSize * kSize * 2 + kSize * 2];
            if ((pixel < 125 || pixel > 131) && !wrongPixels++) badPixel = pixel;
        }
        if (wrongCounts || wrongPixels || overwritten)
            return FAIL(bug, "%s: of %d rounds %d with a wrong visibility result (the first %llu, want %llu), %d with a wrong resolve (the first %u, "
                             "want 128), %d that wrote to memory of new buffers or textures", name, kRounds, wrongCounts, badCount, want, wrongPixels,
                        badPixel, overwritten);
        return PASS(bug, "%s: %d command buffers without references, made in both ways: visibility results and resolves right", name, kRounds);
    }
}
