// s135-intel-layered-stencil-loads: passes on Haswell and Ivy Bridge don't see what copies wrote into the stencil of an array or cube, only the other way
// round. Our cure for layered passes (s129) copies the slices into a temporary array, so a layered pass that loads stencil found old memory there, and stored it
// into all slices. Fix: LegacyMetalCompat/IntelStencilTargets.m, which draws the stencil into the temporary's layers. Checks: stencil written by a copy or by
// passes, then a layered pass that loads it, alone or with the depth loaded or cleared, and keeps or inverts it; all slices of all levels are copied out.
// Argument: GPU name. SHOW=1 prints all faults.
#import "repro.h"

enum { kSlices = 6, kMostLevels = 3 };
typedef enum { kStencilAlone, kDepthLoaded, kDepthCleared, kDepthUses } DepthUse;
static const char *const kUseNames[] = {"without depth", "with the depth loaded", "with the depth cleared"};
static const NSUInteger kSides[] = {16, 33, 64, 70, 200};
typedef struct { MTLPixelFormat format; const char *name; NSUInteger side, levels, level; BOOL isCube, byCopy, inverts; DepthUse use; } Case;
static BOOL holdsDepth(const Case *c) { return c->format != MTLPixelFormatStencil8; }
static NSUInteger rowBytes(NSUInteger side) { return (side + 255) / 256 * 256; }
static uint8_t written(const Case *c, NSUInteger x, NSUInteger y, NSUInteger slice, NSUInteger level) {  // a pass writes one value, a copy any
    const NSUInteger ofSlice = 37 * slice + 101 * level + 3;
    return (uint8_t)(c->byCopy ? ofSlice + 7 * x + 13 * y : ofSlice);
}
static MTLRenderPassDescriptor *passOn(id<MTLTexture> texture, NSUInteger level, NSUInteger slice, MTLLoadAction stencilLoad, BOOL usesDepth, MTLLoadAction depthLoad) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    for (MTLRenderPassAttachmentDescriptor *a in @[pass.stencilAttachment, pass.depthAttachment]) {
        const BOOL isDepth = a == pass.depthAttachment;
        if (isDepth && !usesDepth) continue;
        a.texture = texture, a.level = level, a.slice = slice, a.loadAction = isDepth ? depthLoad : stencilLoad, a.storeAction = MTLStoreActionStore;
    }
    return pass;
}
static id<MTLDepthStencilState> inverting(id<MTLDevice> dev) {
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
    d.frontFaceStencil = d.backFaceStencil = [MTLStencilDescriptor new];
    d.frontFaceStencil.depthStencilPassOperation = d.backFaceStencil.depthStencilPassOperation = MTLStencilOperationInvert;
    return [dev newDepthStencilStateWithDescriptor:d];
}
static NSString *whatIsWrong(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, const Case *c) {
    id<MTLDevice> dev = queue.device;
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = c->isCube ? MTLTextureTypeCube : MTLTextureType2DArray, d.pixelFormat = c->format, d.width = d.height = c->side, d.mipmapLevelCount = c->levels;
    if (!c->isCube) d.arrayLength = kSlices;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [dev newTextureWithDescriptor:d];
    const MTLBlitOption options = holdsDepth(c) ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionNone;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    for (NSUInteger level = 0; level < c->levels; level++) for (NSUInteger slice = 0; slice < kSlices; slice++) {
        const NSUInteger side = c->side >> level, row = rowBytes(side);
        MTLRenderPassDescriptor *clear = passOn(texture, level, slice, MTLLoadActionClear, holdsDepth(c), MTLLoadActionClear);
        clear.stencilAttachment.clearStencil = written(c, 0, 0, slice, level);
        [[commands renderCommandEncoderWithDescriptor:clear] endEncoding];
        if (!c->byCopy) continue;
        id<MTLBuffer> rows = [dev newBufferWithLength:row * side options:0];
        for (NSUInteger y = 0; y < side; y++) for (NSUInteger x = 0; x < side; x++) ((uint8_t *)rows.contents)[y * row + x] = written(c, x, y, slice, level);
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromBuffer:rows sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:row * side sourceSize:MTLSizeMake(side, side, 1) toTexture:texture destinationSlice:slice
            destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, 0) options:options];
        [blit endEncoding];
    }
    MTLRenderPassDescriptor *layered = passOn(texture, c->level, 0, MTLLoadActionLoad, c->use != kStencilAlone, c->use == kDepthLoaded ? MTLLoadActionLoad : MTLLoadActionClear);
    layered.renderTargetArrayLength = kSlices;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:layered];
    if (c->inverts) {
        [encoder setRenderPipelineState:pipeline];
        [encoder setDepthStencilState:inverting(dev)];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:kSlices];
    }
    [encoder endEncoding];
    id<MTLBuffer> found[kMostLevels][kSlices];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (NSUInteger level = 0; level < c->levels; level++) for (NSUInteger slice = 0; slice < kSlices; slice++) {
        const NSUInteger side = c->side >> level, row = rowBytes(side);
        found[level][slice] = [dev newBufferWithLength:row * side options:0];
        [blit copyFromTexture:texture sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(side, side, 1) toBuffer:found[level][slice]
            destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * side options:options];
    }
    [blit endEncoding];
    if (!reproRun(commands)) return commands.error.localizedDescription ?: @"the commands failed";
    for (NSUInteger level = 0; level < c->levels; level++) for (NSUInteger slice = 0; slice < kSlices; slice++) {
        const NSUInteger side = c->side >> level, row = rowBytes(side);
        const uint8_t *got = found[level][slice].contents;
        for (NSUInteger y = 0; y < side; y++) for (NSUInteger x = 0; x < side; x++) {
            const uint8_t before = written(c, x, y, slice, level), want = level == c->level && c->inverts ? (uint8_t)~before : before;
            if (got[y * row + x] != want) return [NSString stringWithFormat:@"level %lu, slice %lu is %u at (%lu,%lu), want %u", level, slice, got[y * row + x], x, y, want];
        }
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s135-intel-layered-stencil-loads";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nstruct Corner { float4 position [[position]]; uint layer [[render_target_array_index]]; };\n"
        "vertex Corner full(uint i [[vertex_id]], uint layer [[instance_id]]) { return {float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.5, 1), layer}; }\n" options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (int combined = 0; combined < 2; combined++) for (DepthUse use = kStencilAlone; use < (combined ? kDepthUses : kDepthLoaded); use++) {
        const MTLPixelFormat format = combined ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatStencil8;
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"], p.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
        p.stencilAttachmentPixelFormat = format;
        if (use != kStencilAlone) p.depthAttachmentPixelFormat = format;
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:p error:&error];
        if (!pipeline) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        for (int k = 0; k < (int)(sizeof kSides / sizeof *kSides); k++) for (NSUInteger levels = 1; levels <= kMostLevels; levels += kMostLevels - 1) for (NSUInteger level = 0; level < levels; level++)
            for (int way = 0; way < 8; way++, checks++) @autoreleasepool {
                const Case c = {format, combined ? "Depth32Float_Stencil8" : "Stencil8", kSides[k], levels, level, way & 1, way & 2, way & 4, use};
                NSString *wrong = whatIsWrong(queue, pipeline, &c);
                if (!wrong) continue;
                wrong = [NSString stringWithFormat:@"%s %s %lux%lu of %lu levels written by %s, level %lu %s %s: %@", c.name, c.isCube ? "cube" : "array", c.side, c.side, levels, c.byCopy ? "copies" : "passes",
                                                   level, c.inverts ? "inverted" : "kept", kUseNames[use], wrong];
                if (getenv("SHOW")) printf("%s\n", wrong.UTF8String);
                if (!failures++) first = wrong;
            }
    }
    if (failures) return FAIL(bug, "%s: %d of %d layered passes wrong, first %s", name, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d layered passes loaded the stencil of every layer", name, checks);
}}
