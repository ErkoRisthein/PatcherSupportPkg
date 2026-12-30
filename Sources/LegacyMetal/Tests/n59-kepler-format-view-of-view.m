// n59-kepler-format-view-of-view: newTextureViewWithPixelFormat: on a view must keep its first level and the texture's distance between
// slices; the Kepler driver went back to level 0 and took the distance from the view's levels, so WebGL's blitFramebuffer copied the wrong
// stencil (ANGLE takes a stencil view of a view of one level).
// Fix: LegacyMetalCompat, Kepler.m item 56. Checks: every level and slice holds its own value and is read through views of views (kWays)
// of 2D arrays and cubes in color and stencil formats. Argument: GPU name.
#import "repro.h"

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void readViews(texture2d_array<uint> t [[texture(0)]], device uint *o [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {\n"
    "    if (g.x < t.get_num_mip_levels() && g.y < t.get_array_size()) o[g.y * 8 + g.x] = t.read(uint2(0), g.y, g.x).x;\n"
    "}\n";

enum { kSize = 32, kLevels = 4, kSlices = 6, kSubresource = kSize * kSize * 4 };
static const char *const kWays[] = {"a format-only view of a view", "a format-only view of a format-only view of a view",
    "a format-only view of a view in the other format", "a view of a range of a view in the other format"};
static uint32_t valueOf(NSUInteger level, NSUInteger slice) { return (uint32_t)(1 + level * 10 + slice); }

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n59-kepler-format-view-of-view";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
        if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
        id<MTLComputePipelineState> read = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"readViews"] error:&err];
        if (!read) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        static const struct { MTLPixelFormat format, view; int texel; MTLBlitOption option; const char *name; } kFormats[] = {
            {MTLPixelFormatRGBA8Unorm, MTLPixelFormatRGBA8Uint, 4, MTLBlitOptionNone, "RGBA8Unorm as RGBA8Uint"},
            {MTLPixelFormatR32Uint, MTLPixelFormatR32Uint, 4, MTLBlitOptionNone, "R32Uint as itself"},
            {MTLPixelFormatStencil8, MTLPixelFormatStencil8, 1, MTLBlitOptionNone, "Stencil8 as itself"},
            {MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatX32_Stencil8, 1, MTLBlitOptionStencilFromDepthStencil, "Depth32Float_Stencil8 as X32_Stencil8"},
            {MTLPixelFormatDepth24Unorm_Stencil8, MTLPixelFormatX24_Stencil8, 1, MTLBlitOptionStencilFromDepthStencil, "Depth24Unorm_Stencil8 as X24_Stencil8"},
        };
        static const struct { NSRange levels, slices; } kRanges[] = {
            {{0, 4}, {0, 6}}, {{0, 1}, {0, 6}}, {{0, 2}, {1, 4}}, {{1, 1}, {0, 6}}, {{1, 1}, {2, 1}},
            {{0, 1}, {3, 1}}, {{1, 2}, {1, 2}}, {{2, 2}, {0, 6}}, {{3, 1}, {5, 1}},
        };
        int views = 0;
        for (int f = 0; f < 5; f++) {
            if (kFormats[f].format == MTLPixelFormatDepth24Unorm_Stencil8 && !dev.depth24Stencil8PixelFormatSupported) continue;
            for (int cube = 0; cube < 2; cube++) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kFormats[f].format width:kSize height:kSize mipmapped:YES];
                td.mipmapLevelCount = kLevels;
                td.textureType = cube ? MTLTextureTypeCube : MTLTextureType2DArray;
                if (!cube) td.arrayLength = kSlices;
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
                td.storageMode = MTLStorageModePrivate;
                id<MTLTexture> t = [dev newTextureWithDescriptor:td];
                if (!t) return FAIL(bug, "%s: no texture for %s", name, kFormats[f].name);
                id<MTLBuffer> in = [dev newBufferWithLength:kSubresource * kLevels * kSlices options:MTLResourceStorageModeShared];
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                for (NSUInteger l = 0; l < kLevels; l++)
                    for (NSUInteger s = 0; s < kSlices; s++) {
                        NSUInteger w = kSize >> l, offset = kSubresource * (l * kSlices + s);
                        uint8_t *bytes = (uint8_t *)in.contents + offset;
                        for (NSUInteger i = 0; i < w * w; i++) {
                            if (kFormats[f].texel == 1) bytes[i] = (uint8_t)valueOf(l, s);
                            else ((uint32_t *)bytes)[i] = valueOf(l, s);
                        }
                        [b copyFromBuffer:in sourceOffset:offset sourceBytesPerRow:w * kFormats[f].texel sourceBytesPerImage:w * w * kFormats[f].texel
                               sourceSize:MTLSizeMake(w, w, 1) toTexture:t destinationSlice:s destinationLevel:l
                        destinationOrigin:MTLOriginMake(0, 0, 0) options:kFormats[f].option];
                    }
                [b endEncoding];
                if (!reproRun(cb)) return FAIL(bug, "%s: upload failed", name);
                for (size_t r = 0; r < sizeof kRanges / sizeof *kRanges; r++) {
                    NSRange levels = kRanges[r].levels, slices = kRanges[r].slices;
                    id<MTLTexture> first = [t newTextureViewWithPixelFormat:kFormats[f].format textureType:MTLTextureType2DArray levels:levels slices:slices];
                    id<MTLTexture> other = [t newTextureViewWithPixelFormat:kFormats[f].view textureType:MTLTextureType2DArray levels:levels slices:slices];
                    for (int way = 0; way < 4; way++) {
                        id<MTLTexture> from = way == 0 ? first : way == 1 ? [first newTextureViewWithPixelFormat:kFormats[f].format] : other;
                        id<MTLTexture> view = way < 3 ? [from newTextureViewWithPixelFormat:kFormats[f].view]
                            : [from newTextureViewWithPixelFormat:kFormats[f].view textureType:MTLTextureType2DArray levels:NSMakeRange(0, levels.length)
                                                           slices:NSMakeRange(0, slices.length)];
                        if (!view) return FAIL(bug, "%s: no view of %s", name, kFormats[f].name);
                        BOOL amdStandIn = kFormats[f].format == MTLPixelFormatStencil8 && view.pixelFormat == MTLPixelFormatX32_Stencil8;  // its driver has no Stencil8 of its own
                        if (view.pixelFormat != kFormats[f].view && !amdStandIn)
                            return FAIL(bug, "%s: %s, %s: it says pixel format %lu, want %lu", name, kFormats[f].name, kWays[way],
                                        (unsigned long)view.pixelFormat, (unsigned long)kFormats[f].view);
                        if (view.mipmapLevelCount != levels.length || view.arrayLength != slices.length || view.width != MAX(kSize >> levels.location, 1))
                            return FAIL(bug, "%s: %s, %s: it says %lu wide, %lu levels, %lu slices, want %d, %lu, %lu", name, kFormats[f].name, kWays[way],
                                        view.width, view.mipmapLevelCount, view.arrayLength, kSize >> levels.location, levels.length, slices.length);
                        id<MTLBuffer> out = [dev newBufferWithLength:8 * 8 * 4 options:MTLResourceStorageModeShared];
                        cb = [queue commandBuffer];
                        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                        [ce setComputePipelineState:read];
                        [ce setTexture:view atIndex:0];
                        [ce setBuffer:out offset:0 atIndex:0];
                        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                        [ce endEncoding];
                        if (!reproRun(cb)) return FAIL(bug, "%s: command buffer failed", name);
                        for (NSUInteger s = 0; s < slices.length; s++)
                            for (NSUInteger l = 0; l < levels.length; l++) {
                                uint32_t got = ((const uint32_t *)out.contents)[s * 8 + l], want = valueOf(levels.location + l, slices.location + s);
                                if (got != want)
                                    return FAIL(bug, "%s: %s of a %s, levels %lu+ and slices %lu+ through %s: level %lu slice %lu reads %u, want %u", name,
                                                kFormats[f].name, cube ? "cube" : "2D array", levels.location, slices.location, kWays[way], l, s, got, want);
                            }
                        views++;
                    }
                }
            }
        }
        return PASS(bug, "%s: %d views of views start at the right level and slice", name, views);
    }
}
