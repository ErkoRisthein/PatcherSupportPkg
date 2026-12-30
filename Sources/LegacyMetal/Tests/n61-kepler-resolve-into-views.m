// n61-kepler-resolve-into-views: an MSAA resolve into level 1+ must average the samples also through a view (in the texture's format or
// another), with a store action that comes only through setColorStoreAction:, and in a parallel encoder; and a store action set later that
// doesn't resolve must leave the level alone. The Kepler driver takes one sample there. Fix: LegacyMetalCompat, Kepler.m item 55. Checks:
// a pass that draws, resolved into every level and slice in each of these ways; the other levels and slices keep what they held.
// Argument: GPU name.
#import "repro.h"

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
    "struct Half { float4 color [[color(0)]]; uint mask [[sample_mask]]; };\n"
    "fragment Half f() { return {float4(1), 3}; }\n";  // 2 of 4 samples: a resolve that isn't averaged shows

enum { kSize = 16, kLevels = 3, kSlices = 2, kSamples = 4, kStep = kSize * kSize * 4 };
static const char *const kWays[] = {"the texture's level", "a view of the level", "a view of the level in the sRGB format", "a view of the level in the "
    "sRGB format that starts a level earlier", "the texture's level, the store action set later", "a view of the level, the store action set later",
    "the texture's level, no resolve after all", "the texture's level in a parallel encoder", "the texture's level in a parallel encoder, the store "
    "action set later"};
enum { kWayCount = sizeof kWays / sizeof *kWays };

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n61-kepler-resolve-into-views";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
        if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
        const MTLPixelFormat kFormats[2] = {MTLPixelFormatRGBA8Unorm, MTLPixelFormatRGBA8Unorm_sRGB};
        id<MTLRenderPipelineState> pipelines[2];
        for (int srgb = 0; srgb < 2; srgb++) {
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"v"];
            pd.fragmentFunction = [lib newFunctionWithName:@"f"];
            pd.colorAttachments[0].pixelFormat = kFormats[srgb];
            pd.rasterSampleCount = kSamples;
            pipelines[srgb] = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
            if (!pipelines[srgb]) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
        }
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        int wrong = 0, resolves = 0;
        NSMutableString *what = [NSMutableString string];
        for (int way = 0; way < kWayCount; way++)
            for (NSUInteger level = 0; level < kLevels; level++)
                for (NSUInteger slice = 0; slice < kSlices; slice++) {
                    BOOL srgb = way == 2 || way == 3, later = way > 3 && way != 7, parallel = way > 6, none = way == 6;
                    BOOL earlier = way == 3 && level;
                    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kFormats[0] width:kSize height:kSize
                                                                                              mipmapped:YES];
                    td.textureType = MTLTextureType2DArray;
                    td.arrayLength = kSlices;
                    td.mipmapLevelCount = kLevels;
                    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
                    td.storageMode = MTLStorageModePrivate;
                    id<MTLTexture> t = [dev newTextureWithDescriptor:td];
                    id<MTLBuffer> in = [dev newBufferWithLength:kStep options:MTLResourceStorageModeShared];
                    memset(in.contents, 0x33, kStep);
                    id<MTLCommandBuffer> cb = [queue commandBuffer];
                    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                    for (NSUInteger l = 0; l < kLevels; l++)
                        for (NSUInteger s = 0; s < kSlices; s++)
                            [b copyFromBuffer:in sourceOffset:0 sourceBytesPerRow:kSize * 4 sourceBytesPerImage:kStep
                                   sourceSize:MTLSizeMake(kSize >> l, kSize >> l, 1) toTexture:t destinationSlice:s destinationLevel:l destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [b endEncoding];
                    MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kFormats[srgb] width:kSize >> level
                                                                                                 height:kSize >> level
                                                                                              mipmapped:NO];
                    md.textureType = MTLTextureType2DMultisample;
                    md.sampleCount = kSamples;
                    md.usage = MTLTextureUsageRenderTarget;
                    md.storageMode = MTLStorageModePrivate;
                    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    MTLRenderPassColorAttachmentDescriptor *a = rp.colorAttachments[0];
                    a.texture = [dev newTextureWithDescriptor:md];
                    a.loadAction = MTLLoadActionClear;
                    a.storeAction = later ? MTLStoreActionUnknown : MTLStoreActionMultisampleResolve;
                    if (way == 0 || way == 4 || way > 5) {
                        a.resolveTexture = t;
                        a.resolveLevel = level;
                        a.resolveSlice = slice;
                    } else {
                        a.resolveTexture = [t newTextureViewWithPixelFormat:kFormats[srgb] textureType:MTLTextureType2DArray
                                                                     levels:NSMakeRange(level - earlier, 1 + earlier) slices:NSMakeRange(slice, 1)];
                        a.resolveLevel = earlier;
                    }
                    id<MTLParallelRenderCommandEncoder> pe = parallel ? [cb parallelRenderCommandEncoderWithDescriptor:rp] : nil;
                    id<MTLRenderCommandEncoder> re = parallel ? [pe renderCommandEncoder] : [cb renderCommandEncoderWithDescriptor:rp];
                    [re setRenderPipelineState:pipelines[srgb]];
                    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    MTLStoreAction action = none ? MTLStoreActionStore : MTLStoreActionMultisampleResolve;
                    if (later && !parallel) [re setColorStoreAction:action atIndex:0];
                    [re endEncoding];
                    if (later && parallel) [pe setColorStoreAction:action atIndex:0];
                    [pe endEncoding];
                    id<MTLBuffer> out = [dev newBufferWithLength:kStep * kLevels * kSlices options:MTLResourceStorageModeShared];
                    b = [cb blitCommandEncoder];
                    for (NSUInteger l = 0; l < kLevels; l++)
                        for (NSUInteger s = 0; s < kSlices; s++)
                            [b copyFromTexture:t sourceSlice:s sourceLevel:l sourceOrigin:MTLOriginMake(0, 0, 0)
                                    sourceSize:MTLSizeMake(kSize >> l, kSize >> l, 1) toBuffer:out destinationOffset:kStep * (l * kSlices + s)
                        destinationBytesPerRow:kSize * 4 destinationBytesPerImage:kStep];
                    [b endEncoding];
                    if (!reproRun(cb)) return FAIL(bug, "%s: command buffer failed", name);
                    resolves++;
                    for (NSUInteger l = 0; l < kLevels; l++)
                        for (NSUInteger s = 0; s < kSlices; s++) {
                            NSUInteger w = kSize >> l, last = (w - 1) * (kSize * 4 + 4);
                            const uint8_t *p = (const uint8_t *)out.contents + kStep * (l * kSlices + s);
                            uint8_t want = l != level || s != slice || none ? 0x33 : srgb ? 188 : 128;
                            if (abs(p[0] - want) < 4 && abs(p[last] - want) < 4) continue;
                            if (wrong++ < 6)
                                [what appendFormat:@" level %lu slice %lu through %s: level %lu slice %lu holds %02x, want %02x;", level, slice, kWays[way], l, s,
                                                   abs(p[0] - want) < 4 ? p[last] : p[0], want];
                        }
                }
        if (wrong) return FAIL(bug, "%s: %d wrong:%s", name, wrong, what.UTF8String);
        return PASS(bug, "%s: %d resolves into levels, slices and views arrive where they should", name, resolves);
    }
}
