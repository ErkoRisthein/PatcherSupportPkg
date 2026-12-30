// s106-intel-later-store-actions: what is drawn has to arrive also when the pass starts with MTLStoreActionUnknown and the app sets the
// store action on the encoder. The fixes that render into a temporary texture (s23, s47) copied it back only for MTLStoreActionStore, so
// the drawing was lost. Fix: LegacyMetalCompat, IntelColorTargets.m and IntelStencilTargets.m. Checks: clears of a 3D texture's planes and
// of a stencil array's slices at each level, with the store action given at the start and later; the others keep what they held.
// On Ivy Bridge stencil only at levels 0 and 1: level 2 holds nothing there, whatever the store action (s37). Argument: GPU name.
#import "repro.h"

enum { Side = 16, Levels = 3, Slices = 2, Row = 256, Image = Row * Side };

static id<MTLDevice> gpu;
static id<MTLCommandQueue> queue;
static NSUInteger stencilLevels;

static id<MTLTexture> newTexture(BOOL stencil) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = stencil ? MTLTextureType2DArray : MTLTextureType3D;
    td.pixelFormat = stencil ? MTLPixelFormatStencil8 : MTLPixelFormatRGBA8Unorm;
    td.width = td.height = Side;
    if (stencil) td.arrayLength = Slices;
    else td.depth = Slices << (Levels - 1);
    td.mipmapLevelCount = stencil ? stencilLevels : Levels;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    return [gpu newTextureWithDescriptor:td];
}

static void clear(id<MTLCommandBuffer> cb, id<MTLTexture> texture, BOOL stencil, NSUInteger level, NSUInteger part, uint8_t value, BOOL later) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassAttachmentDescriptor *a = stencil ? rp.stencilAttachment : rp.colorAttachments[0];
    a.texture = texture;
    a.level = level;
    if (stencil) a.slice = part;
    else a.depthPlane = part;
    a.loadAction = MTLLoadActionClear;
    a.storeAction = later ? MTLStoreActionUnknown : MTLStoreActionStore;
    rp.stencilAttachment.clearStencil = value;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(value / 255.0, value / 255.0, value / 255.0, value / 255.0);
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    if (later && stencil) [re setStencilStoreAction:MTLStoreActionStore];
    if (later && !stencil) [re setColorStoreAction:MTLStoreActionStore atIndex:0];
    [re endEncoding];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s106-intel-later-store-actions";
    if (!(gpu = reproDevice(argc, argv, "Intel"))) return SKIP(bug, "no such GPU");
    const char *name = gpu.name.UTF8String;
    queue = [gpu newCommandQueue];
    const BOOL ivyBridge = [gpu.name containsString:@"HD Graphics 4000"];
    stencilLevels = ivyBridge ? 2 : Levels;
    int wrong = 0, clears = 0;
    NSMutableString *what = [NSMutableString string];
    for (int stencil = 0; stencil < 2; stencil++) {
        const NSUInteger levels = stencil ? stencilLevels : Levels;
        for (int later = 0; later < 2; later++)
            for (NSUInteger level = 0; level < levels; level++)
                for (NSUInteger part = 0; part < Slices; part++) {
                    id<MTLTexture> texture = newTexture(stencil);
                    id<MTLBuffer> held = [gpu newBufferWithLength:Image options:MTLResourceStorageModeShared];
                    id<MTLBuffer> out = [gpu newBufferWithLength:Image * Levels * Slices options:MTLResourceStorageModeShared];
                    memset(held.contents, 0x33, held.length);
                    id<MTLCommandBuffer> cb = [queue commandBuffer];
                    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
                    for (NSUInteger l = 0; l < levels; l++)
                        for (NSUInteger p = 0; p < Slices; p++)
                            [be copyFromBuffer:held sourceOffset:0 sourceBytesPerRow:Row sourceBytesPerImage:Image
                                    sourceSize:MTLSizeMake(Side >> l, Side >> l, 1) toTexture:texture destinationSlice:stencil ? p : 0
                              destinationLevel:l destinationOrigin:MTLOriginMake(0, 0, stencil ? 0 : p)];
                    [be endEncoding];
                    clear(cb, texture, stencil, level, part, 0x80, later);
                    clears++;
                    be = [cb blitCommandEncoder];
                    for (NSUInteger l = 0; l < levels; l++)
                        for (NSUInteger p = 0; p < Slices; p++)
                            [be copyFromTexture:texture sourceSlice:stencil ? p : 0 sourceLevel:l sourceOrigin:MTLOriginMake(0, 0, stencil ? 0 : p)
                                     sourceSize:MTLSizeMake(Side >> l, Side >> l, 1) toBuffer:out destinationOffset:Image * (l * Slices + p)
                         destinationBytesPerRow:Row destinationBytesPerImage:Image];
                    [be endEncoding];
                    if (!reproRun(cb)) return FAIL(bug, "%s: command buffer failed", name);
                    for (NSUInteger l = 0; l < levels; l++)
                        for (NSUInteger p = 0; p < Slices; p++) {
                            uint8_t got = ((const uint8_t *)out.contents)[Image * (l * Slices + p) + Row + 1], want = l == level && p == part ? 0x80 : 0x33;
                            if (abs(got - want) < 2 || wrong++ > 4) continue;
                            [what appendFormat:@" %s level %lu %s %lu cleared, store action %s: level %lu %s %lu holds %02x, want %02x;", stencil ? "stencil" : "3D",
                                               level, stencil ? "slice" : "plane", part, later ? "set later" : "given", l, stencil ? "slice" : "plane", p, got, want];
                        }
                }
    }
    if (wrong) return FAIL(bug, "%s: %d wrong:%s", name, wrong, what.UTF8String);
    return PASS(bug, "%s: %d clears of 3D planes and stencil slices arrive, also with store actions set later%s", name, clears,
                ivyBridge ? " (stencil level 2 left out: s37)" : "");
}}
