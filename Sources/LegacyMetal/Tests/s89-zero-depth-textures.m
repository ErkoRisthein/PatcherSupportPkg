// s89-zero-depth-textures: new depth, stencil and 3D textures must read zero (Safari's WebGPU relies on it); the
// drivers handed out freed memory. Fix: LegacyMetalCompat's ZeroedTextures.m, LEGACY_METAL_ZERO_TEXTURES (the test turns it on);
// on the old stack MetalOldCompat item 84, MTLSHIM_ZERO_DEPTH.
// Checks: depth, stencil and 3D textures filled, freed and made again: all zero. Argument: GPU name.
#import "repro.h"
#include <mach-o/dyld.h>

static int check(const char *bug, const char *name, id<MTLDevice> dev, id<MTLCommandQueue> queue, MTLPixelFormat format,
                 const char *formatName, NSUInteger levels, NSUInteger slices) {
    BOOL depth = format != MTLPixelFormatStencil8, stencil = format == MTLPixelFormatStencil8 || format == MTLPixelFormatDepth32Float_Stencil8;
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = slices > 1 ? MTLTextureType2DArray : MTLTextureType2D;
    td.pixelFormat = format;
    td.width = 64;
    td.height = 64;
    td.mipmapLevelCount = levels;
    td.arrayLength = slices;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    for (int round = 0; round < 4; round++) {
        @autoreleasepool {  // the canary: textures of the same kind, written and freed
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            for (int k = 0; k < 4; k++) {
                id<MTLTexture> old = [dev newTextureWithDescriptor:td];
                for (NSUInteger level = 0; level < levels; level++)
                    for (NSUInteger slice = 0; slice < slices; slice++) {
                        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                        if (depth) {
                            pass.depthAttachment.texture = old;
                            pass.depthAttachment.level = level;
                            pass.depthAttachment.slice = slice;
                            pass.depthAttachment.loadAction = MTLLoadActionClear;
                            pass.depthAttachment.clearDepth = 0.7;
                            pass.depthAttachment.storeAction = MTLStoreActionStore;
                        }
                        if (stencil) {
                            pass.stencilAttachment.texture = old;
                            pass.stencilAttachment.level = level;
                            pass.stencilAttachment.slice = slice;
                            pass.stencilAttachment.loadAction = MTLLoadActionClear;
                            pass.stencilAttachment.clearStencil = 0x5a;
                            pass.stencilAttachment.storeAction = MTLStoreActionStore;
                        }
                        [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
                    }
            }
            if (!reproRun(cb)) return FAIL(bug, "%s: %s canary passes: command buffer failed", name, formatName);
        }
        id<MTLTexture> texture = [dev newTextureWithDescriptor:td];
        for (NSUInteger level = 0; level < levels; level++)
            for (NSUInteger slice = 0; slice < slices; slice++)
                for (int aspect = 0; aspect < 2; aspect++) {
                    if ((aspect == 0 && !depth) || (aspect == 1 && !stencil)) continue;
                    NSUInteger side = MAX((NSUInteger)64 >> level, (NSUInteger)1);
                    NSUInteger bytes = aspect ? 1 : format == MTLPixelFormatDepth16Unorm ? 2 : 4;
                    id<MTLBuffer> out = [dev newBufferWithLength:256 * side options:MTLResourceStorageModeShared];
                    memset(out.contents, 0xee, out.length);
                    MTLBlitOption option = format == MTLPixelFormatDepth32Float_Stencil8
                                               ? (aspect ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil)
                                               : MTLBlitOptionNone;
                    id<MTLCommandBuffer> cb = [queue commandBuffer];
                    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                    [blit copyFromTexture:texture sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0)
                               sourceSize:MTLSizeMake(side, side, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:256
                  destinationBytesPerImage:256 * side options:option];
                    [blit endEncoding];
                    if (!reproRun(cb)) return FAIL(bug, "%s: %s read back: command buffer failed", name, formatName);
                    const uint8_t *o = out.contents;
                    for (NSUInteger y = 0; y < side; y++)
                        for (NSUInteger x = 0; x < side * bytes; x++)
                            if (o[y * 256 + x])
                                return FAIL(bug, "%s: a new %s texture's %s at level %lu slice %lu, byte %lu of row %lu, is 0x%02x (try %d)",
                                            name, formatName, aspect ? "stencil" : "depth", (unsigned long)level, (unsigned long)slice,
                                            (unsigned long)x, (unsigned long)y, o[y * 256 + x], round + 1);
                }
    }
    return -1;
}

static int checkVolume(const char *bug, const char *name, id<MTLDevice> dev, id<MTLCommandQueue> queue) {  // a 3D color render target
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType3D;
    td.pixelFormat = MTLPixelFormatRGBA8Unorm;
    td.width = 16;
    td.height = 16;
    td.depth = 8;
    td.mipmapLevelCount = 2;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    for (int round = 0; round < 4; round++) {
        @autoreleasepool {  // the canary: 3D textures of the same kind, every level and plane written, and freed
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            for (int k = 0; k < 4; k++) {
                id<MTLTexture> old = [dev newTextureWithDescriptor:td];
                for (NSUInteger level = 0; level < 2; level++)
                    for (NSUInteger plane = 0; plane < (8u >> level); plane++) {
                        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                        pass.colorAttachments[0].texture = old;
                        pass.colorAttachments[0].level = level;
                        pass.colorAttachments[0].depthPlane = plane;
                        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.4, 0.6, 0.2, 1);
                        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                        [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
                    }
            }
            if (!reproRun(cb)) return FAIL(bug, "%s: 3D canary passes: command buffer failed", name);
        }
        id<MTLTexture> texture = [dev newTextureWithDescriptor:td];
        for (NSUInteger level = 0; level < 2; level++) {
            NSUInteger side = 16 >> level, planes = 8 >> level;
            id<MTLBuffer> out = [dev newBufferWithLength:side * 4 * side * planes options:MTLResourceStorageModeShared];
            memset(out.contents, 0xee, out.length);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit copyFromTexture:texture sourceSlice:0 sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(side, side, planes) toBuffer:out destinationOffset:0 destinationBytesPerRow:side * 4
          destinationBytesPerImage:side * 4 * side];
            [blit endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: 3D read back: command buffer failed", name);
            const uint8_t *o = out.contents;
            for (NSUInteger i = 0; i < out.length; i++)
                if (o[i])
                    return FAIL(bug, "%s: a new 16x16x8 RGBA8 3D render target's level %lu, plane %lu, byte %lu is 0x%02x (try %d)", name,
                                (unsigned long)level, (unsigned long)(i / (side * 4 * side)), (unsigned long)(i % (side * 4 * side)), o[i], round + 1);
        }
    }
    return -1;
}

static BOOL imageLoaded(const char *name) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++)
        if (strstr(_dyld_get_image_name(i), name)) return YES;
    return NO;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "s89-zero-depth-textures";
        // on by itself only in WebKit's GPU process (=0, the fix's switch, stays)
        setenv("LEGACY_METAL_ZERO_TEXTURES", "1", 0), setenv("MTLSHIM_ZERO_DEPTH", "1", 0);
        id<MTLDevice> dev = argc > 1 ? reproDevice(argc, argv, "") : MTLCreateSystemDefaultDevice();
        if (!dev) return SKIP(bug, "no such GPU");
        const char *driver = object_getClassName(dev);
        BOOL alwaysLoadsIt = !strncmp(driver, "NVMTL", 5) || !strncmp(driver, "MTLIGAccel", 10);  // on GCN only OCLP's set without AVX2 does
        if (!reproOnMetalOld() && !alwaysLoadsIt && !imageLoaded("LegacyMetalCompat"))
            return SKIP(bug, "the driver doesn't load LegacyMetalCompat.dylib");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        int r;
        if ((r = check(bug, name, dev, queue, MTLPixelFormatDepth32Float, "Depth32Float (5 levels, 3 slices)", 5, 3)) >= 0) return r;
        if ((r = check(bug, name, dev, queue, MTLPixelFormatDepth16Unorm, "Depth16Unorm", 1, 1)) >= 0) return r;
        if ((r = check(bug, name, dev, queue, MTLPixelFormatStencil8, "Stencil8", 1, 1)) >= 0) return r;
        if ((r = check(bug, name, dev, queue, MTLPixelFormatDepth32Float_Stencil8, "Depth32Float_Stencil8", 1, 1)) >= 0) return r;
        if ((r = checkVolume(bug, name, dev, queue)) >= 0) return r;
        return PASS(bug, "%s: new depth and stencil textures read zero on every level and slice (Depth32Float with 5 levels and 3 slices, "
                         "Depth16Unorm, Stencil8, Depth32Float_Stencil8; a 3D RGBA8 render target)", name);
    }
}
