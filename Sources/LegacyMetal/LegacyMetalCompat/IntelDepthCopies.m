// Copies into and out of depth and stencil textures on the Haswell and Ivy Bridge drivers.
#import "IntelDrivers.h"

static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Region { uint x, y, slice, level, offset, bytesPerRow; };\n"
    "vertex float4 copyFullScreen(uint id [[vertex_id]]) { float2 p = float2((id << 1) & 2, id & 2); return float4(p * 2 - 1, 0, 1); }\n"
    "struct Depth { float value [[depth(any)]]; };\n"
    "static uint row(float4 p, constant Region &r) { return r.offset + (uint(p.y) - r.y) * r.bytesPerRow; }\n"
    "fragment Depth writeDepth4(float4 p [[position]], constant Region &r [[buffer(0)]], device const uchar *d [[buffer(1)]]) {\n"
    "    return { ((device const float *)(d + row(p, r)))[uint(p.x) - r.x] };\n"
    "}\n"
    "fragment Depth writeDepth2(float4 p [[position]], constant Region &r [[buffer(0)]], device const uchar *d [[buffer(1)]]) {\n"
    "    return { float(((device const ushort *)(d + row(p, r)))[uint(p.x) - r.x]) / 65535.0f };\n"
    "}\n"
    "fragment void writeStencilBit(float4 p [[position]], constant Region &r [[buffer(0)]], device const uchar *s [[buffer(1)]],\n"
    "                              constant uint &bit [[buffer(2)]]) {\n"
    "    if (bit && !(s[row(p, r) + uint(p.x) - r.x] & bit)) discard_fragment();\n"
    "}\n"
    "kernel void readStencil(uint2 at [[thread_position_in_grid]], constant Region &r [[buffer(0)]], device uchar *s [[buffer(1)]],\n"
    "                        texture2d<uint> t [[texture(0)]]) {\n"
    "    s[r.offset + at.y * r.bytesPerRow + at.x] = t.read(at + uint2(r.x, r.y)).x;\n"
    "}\n"
    "kernel void writeStencil(uint2 at [[thread_position_in_grid]], constant Region &r [[buffer(0)]], device const uchar *s [[buffer(1)]],\n"
    "                         texture2d<uint, access::write> t [[texture(0)]]) {\n"
    "    t.write(uint4(s[r.offset + at.y * r.bytesPerRow + at.x]), at + uint2(r.x, r.y));\n"
    "}\n"
    "kernel void copyStencil(uint2 at [[thread_position_in_grid]], constant uint4 &corners [[buffer(0)]],\n"
    "                        texture2d<uint> from [[texture(0)]], texture2d<uint, access::write> to [[texture(1)]]) {\n"
    "    to.write(from.read(at + corners.xy), at + corners.zw);\n"
    "}\n";
typedef struct { uint32_t x, y, slice, level, offset, bytesPerRow; } Region;
static Region region(Place place, Rows rows) {
    return (Region){(uint32_t)place.origin.x, (uint32_t)place.origin.y, (uint32_t)place.slice, (uint32_t)place.level, (uint32_t)rows.offset,
                    (uint32_t)rows.bytesPerRow};
}
static id<MTLFunction> function(id<MTLDevice> device, NSString *name) {
    id<MTLLibrary> library = madeOnce(@"depth copies", ^id { return [device newLibraryWithSource:kSource options:nil error:nil]; });
    return [library newFunctionWithName:name];
}
static Rows tightRows(id<MTLDevice> device, MTLSize size, NSUInteger bytesPerTexel) {
    NSUInteger bytesPerRow = size.width * bytesPerTexel, bytes = bytesPerRow * size.height;
    return (Rows){[device newBufferWithLength:bytes options:MTLResourceStorageModePrivate], 0, bytesPerRow, bytes};
}
static MTLBlitOption depthOnly(MTLPixelFormat format) {
    return format == MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone;
}
static MTLBlitOption stencilOnly(MTLPixelFormat format) {
    return format == MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionNone;
}
static void blit(id<MTLCommandBuffer> commandBuffer, void (^copy)(id<MTLBlitCommandEncoder>)) {
    id<MTLBlitCommandEncoder> encoder = [commandBuffer blitCommandEncoder];
    copy(encoder);
    [encoder endEncoding];
}

// Draws the region full of the rows' depth, or of their stencil: these GPUs have no stencil output, so it is cleared and drawn bit by bit.
static id<MTLRenderPipelineState> writer(id<MTLDevice> device, MTLPixelFormat format, NSString *fragment) {
    return madeOnce([NSString stringWithFormat:@"%@ %lu", fragment, (unsigned long)format], ^id {
        MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.vertexFunction = function(device, @"copyFullScreen");
        descriptor.fragmentFunction = function(device, fragment);
        if (format != MTLPixelFormatStencil8) descriptor.depthAttachmentPixelFormat = format;
        if (format == MTLPixelFormatStencil8 || format == MTLPixelFormatDepth32Float_Stencil8) descriptor.stencilAttachmentPixelFormat = format;
        return [device newRenderPipelineStateWithDescriptor:descriptor error:nil];
    });
}
static id<MTLDepthStencilState> writing(id<MTLDevice> device, uint32_t stencilBits) {  // 0: depth
    return madeOnce([NSString stringWithFormat:@"copies write %x", stencilBits], ^id {
        MTLDepthStencilDescriptor *descriptor = [MTLDepthStencilDescriptor new];
        descriptor.depthCompareFunction = MTLCompareFunctionAlways;
        descriptor.depthWriteEnabled = !stencilBits;
        MTLStencilDescriptor *stencil = [MTLStencilDescriptor new];
        stencil.depthStencilPassOperation = MTLStencilOperationReplace;
        stencil.writeMask = stencilBits;
        if (stencilBits) descriptor.frontFaceStencil = descriptor.backFaceStencil = stencil;
        return [device newDepthStencilStateWithDescriptor:descriptor];
    });
}
static id<MTLRenderCommandEncoder> passOn(id<MTLCommandBuffer> commandBuffer, Place to, MTLSize size, Rows from) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLPixelFormat format = to.texture.pixelFormat;
    MTLRenderPassAttachmentDescriptor *attachments[] = {format != MTLPixelFormatStencil8 ? pass.depthAttachment : nil,
                                                        stencilOnly(format) || format == MTLPixelFormatStencil8 ? pass.stencilAttachment : nil};
    for (int i = 0; i < 2; i++) {
        attachments[i].texture = to.texture;
        attachments[i].level = to.level;
        attachments[i].slice = to.slice;
        attachments[i].loadAction = MTLLoadActionLoad;
        attachments[i].storeAction = MTLStoreActionStore;
    }
    id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
    const Region where = region(to, from);
    [encoder setScissorRect:(MTLScissorRect){to.origin.x, to.origin.y, size.width, size.height}];
    [encoder setFragmentBytes:&where length:sizeof where atIndex:0];
    [encoder setFragmentBuffer:from.buffer offset:0 atIndex:1];
    return encoder;
}
static void drawDepth(id<MTLCommandBuffer> commandBuffer, Rows from, MTLSize size, Place to) {
    id<MTLDevice> device = commandBuffer.device;
    MTLPixelFormat format = to.texture.pixelFormat;
    id<MTLRenderPipelineState> pipeline = writer(device, format, depthBytes(format) == 2 ? @"writeDepth2" : @"writeDepth4");
    if (!pipeline) return;
    id<MTLRenderCommandEncoder> encoder = passOn(commandBuffer, to, size, from);
    [encoder setRenderPipelineState:pipeline];
    [encoder setDepthStencilState:writing(device, 0)];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
static void drawStencil(id<MTLCommandBuffer> commandBuffer, Rows from, MTLSize size, Place to) {
    id<MTLDevice> device = commandBuffer.device;
    id<MTLRenderPipelineState> pipeline = writer(device, to.texture.pixelFormat, @"writeStencilBit");
    if (!pipeline) return;
    id<MTLRenderCommandEncoder> encoder = passOn(commandBuffer, to, size, from);
    [encoder setRenderPipelineState:pipeline];
    for (uint32_t bit = 0; bit < 0x100; bit = bit ? bit << 1 : 1) {  // 0: every texel becomes 0, then each bit goes where the rows have it
        [encoder setDepthStencilState:writing(device, bit ?: 0xff)];
        [encoder setFragmentBytes:&bit length:sizeof bit atIndex:2];
        [encoder setStencilReferenceValue:bit];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [encoder endEncoding];
}

BOOL hasSeveralParts(id<MTLTexture> texture) {
    return texture.mipmapLevelCount > 1 || texture.arrayLength > 1 || isCube(texture);
}

// Render passes don't see stencil that a copy wrote, nor its depth where the texture has HiZ. Such a region is written again by a pass
// once the blit encoder has ended. Not stencil with several levels or slices, which passes get through a temporary
// (IntelStencilTargets.m). (s22, s32)
void rewriteCopied(id<MTLBlitCommandEncoder> encoder, Place to, MTLSize size, MTLBlitOption options) {
    id<MTLTexture> texture = to.texture;
    MTLPixelFormat format = texture.pixelFormat;
    BOOL combined = format == MTLPixelFormatDepth32Float_Stencil8, onePlane = !hasSeveralParts(texture);
    BOOL depth = format == MTLPixelFormatDepth16Unorm || format == MTLPixelFormatDepth32Float ||
                 (combined && onePlane && !(options & MTLBlitOptionStencilFromDepthStencil));
    BOOL stencil = onePlane && (format == MTLPixelFormatStencil8 || (combined && !(options & MTLBlitOptionDepthFromDepthStencil)));
    depth = depth && hasHiZ(texture);
    if ((!depth && !stencil) || texture.parentTexture || texture.sampleCount > 1 || !(texture.usage & MTLTextureUsageRenderTarget) ||
        texture.textureType == MTLTextureType3D || !size.width || !size.height)
        return;
    afterBlit(encoder, NO, ^(id<MTLCommandBuffer> commandBuffer) {
        Rows depthRows = tightRows(texture.device, size, depthBytes(format)), stencilRows = tightRows(texture.device, size, 1);
        blit(commandBuffer, ^(id<MTLBlitCommandEncoder> copies) {
            if (depth) driverToBuffer(copies, to, size, depthRows, depthOnly(format));  // an empty pass here would draw over what was copied (s104)
            if (stencil) copyToBuffer(copies, to, size, stencilRows, stencilOnly(format));
        });
        if (depth) drawDepth(commandBuffer, depthRows, size, to);
        if (stencil) drawStencil(commandBuffer, stencilRows, size, to);
        report("copied %s written again by a pass", depth && stencil ? "depth and stencil" : depth ? "depth" : "stencil");
    });
}

// On Ivy Bridge the driver brings a cube's depth up to date for a copy only when its first face was drawn since the last time: a face drawn
// alone is copied as it was before, and lost by a copy into the first face. An empty pass on the first face before the copy helps. (s104)
static BOOL updatesWithFirstFace(id<MTLTexture> texture) {
    return isCube(texture) && isIvyBridgeDriver() && hasHiZ(texture) && texture.pixelFormat != MTLPixelFormatStencil8 &&
           (texture.usage & MTLTextureUsageRenderTarget) && !texture.parentTexture;
}
BOOL copiesFaceTooEarly(Place from) { return from.slice && updatesWithFirstFace(from.texture); }
// Not with stencil: passes on such a cube draw into a temporary, which is copied into it, so none of its faces has a drawing to lose.
BOOL losesFacesToCopies(id<MTLTexture> into) { return into.pixelFormat != MTLPixelFormatDepth32Float_Stencil8 && updatesWithFirstFace(into); }
void emptyPassOnFirstSlice(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture) {
    MTLRenderPassDescriptor *empty = [MTLRenderPassDescriptor renderPassDescriptor];
    empty.depthAttachment.texture = texture;
    empty.depthAttachment.loadAction = MTLLoadActionLoad;
    empty.depthAttachment.storeAction = MTLStoreActionStore;
    [[commandBuffer renderCommandEncoderWithDescriptor:empty] endEncoding];
}
void copyAfterEmptyPass(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> cube, void (^copy)(id<MTLBlitCommandEncoder> encoder)) {
    emptyPassOnFirstSlice(commandBuffer, cube);
    blit(commandBuffer, copy);
    report("empty pass on a depth cube's first face before a copy");
}

// Before the next copy or compute read of a texture the kernel driver writes what passes left in the HiZ out, over all levels: a copy of
// one texel makes it do that now.
void settleDepth(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture) {
    if (isCube(texture)) emptyPassOnFirstSlice(commandBuffer, texture);
    id<MTLBuffer> scratch = madeOnce(@"settled depth", ^id {
        return [texture.device newBufferWithLength:16 options:MTLResourceStorageModePrivate];
    });
    const Place corner = {texture, 0, 0, MTLOriginMake(0, 0, 0)};
    blit(commandBuffer, ^(id<MTLBlitCommandEncoder> encoder) {
        copyToBuffer(encoder, corner, MTLSizeMake(1, 1, 1), (Rows){scratch, 0, 16, 16}, depthOnly(texture.pixelFormat));
    });
}

// On Ivy Bridge the driver's copies miss the stencil of levels above 1, and of others where a level's sides aren't multiples of 8. Shaders
// find all of it, and can write it through a view of one level and slice. (s114, n59)
BOOL kernelsCopyStencil(id<MTLTexture> texture) {
    MTLPixelFormat format = texture.pixelFormat;
    return hasSeveralParts(texture) && (format == MTLPixelFormatStencil8 || format == MTLPixelFormatDepth32Float_Stencil8) &&
           texture.sampleCount == 1 && !texture.parentTexture && isIvyBridgeDriver();
}
typedef void (^Bindings)(id<MTLComputeCommandEncoder> compute);
static void runStencilKernel(id<MTLCommandBuffer> commandBuffer, NSString *name, MTLSize size, Bindings bind) {
    id<MTLDevice> device = commandBuffer.device;
    id<MTLComputePipelineState> pipeline = madeOnce(name, ^id {
        return [device newComputePipelineStateWithFunction:function(device, name) error:nil];
    });
    if (!pipeline) return;
    id<MTLComputeCommandEncoder> compute = [commandBuffer computeCommandEncoder];
    [compute setComputePipelineState:pipeline];
    bind(compute);
    [compute dispatchThreads:MTLSizeMake(size.width, size.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [compute endEncoding];
    report("%s: stencil of a level or slice", name.UTF8String);
}
static void runStencilKernelOnRows(id<MTLCommandBuffer> commandBuffer, NSString *name, Place place, MTLSize size, Rows rows) {
    runStencilKernel(commandBuffer, name, size, ^(id<MTLComputeCommandEncoder> compute) {
        const Region where = region(place, rows);
        [compute setTexture:stencilOf(place.texture, place.level, place.slice) atIndex:0];
        [compute setBytes:&where length:sizeof where atIndex:0];
        [compute setBuffer:rows.buffer offset:0 atIndex:1];
    });
}
void copyStencilWithKernel(id<MTLBlitCommandEncoder> encoder, Place place, MTLSize size, Rows rows, BOOL intoTexture) {
    if (!size.width || !size.height) return;
    afterBlit(encoder, YES, ^(id<MTLCommandBuffer> commandBuffer) {
        runStencilKernelOnRows(commandBuffer, intoTexture ? @"writeStencil" : @"readStencil", place, size, rows);
    });
}
void copyDepthRows(id<MTLBlitCommandEncoder> encoder, Place from, MTLSize size, Place to) {
    if (!size.width || !size.height) return;
    Rows rows = tightRows(to.texture.device, size, depthBytes(to.texture.pixelFormat));
    copyToBuffer(encoder, from, size, rows, depthOnly(from.texture.pixelFormat));
    copyToTexture(encoder, rows, size, to, depthOnly(to.texture.pixelFormat));
}
// The driver's copy between textures writes stencil even when told to copy depth only, which clears the depth of deeper levels. (s90)
void copyDepthThroughBuffer(id<MTLCommandBuffer> commandBuffer, Place from, MTLSize size, Place to) {
    blit(commandBuffer, ^(id<MTLBlitCommandEncoder> encoder) { copyDepthRows(encoder, from, size, to); });
}
// On Ivy Bridge the driver's copy of depth between textures takes the columns in fours, and twice as many as asked for: it writes over what is
// to the right of the region. Beyond the edge of level 1 that's the smaller levels, beyond the other levels' it's nothing. (s118)
BOOL writesPastDepth(Place to, MTLSize size) {
    const MTLPixelFormat format = to.texture.pixelFormat;
    const BOOL hasDepth = format == MTLPixelFormatDepth16Unorm || format == MTLPixelFormatDepth32Float || format == MTLPixelFormatDepth32Float_Stencil8;
    const BOOL reachesEdge = to.origin.x + size.width >= widthAt(to.texture, to.level);
    const BOOL isBesideLevels = to.level == 1 && to.texture.mipmapLevelCount > 2;
    return hasDepth && (!reachesEdge || isBesideLevels) && to.texture.sampleCount == 1 && isIvyBridgeDriver();
}
void copyStencilBetween(id<MTLCommandBuffer> commandBuffer, Place from, MTLSize size, Place to) {
    if (!size.width || !size.height) return;
    const BOOL readsWithKernel = kernelsCopyStencil(from.texture), writesWithKernel = kernelsCopyStencil(to.texture);
    if (writesWithKernel && !from.texture.heap)  // shaders don't find the stencil of a heap's textures
        return runStencilKernel(commandBuffer, @"copyStencil", size, ^(id<MTLComputeCommandEncoder> compute) {
            const uint32_t corners[] = {(uint32_t)from.origin.x, (uint32_t)from.origin.y, (uint32_t)to.origin.x, (uint32_t)to.origin.y};
            [compute setTexture:stencilOf(from.texture, from.level, from.slice) atIndex:0];
            [compute setTexture:stencilOf(to.texture, to.level, to.slice) atIndex:1];
            [compute setBytes:corners length:sizeof corners atIndex:0];
        });
    Rows rows = tightRows(to.texture.device, size, 1);
    const MTLBlitOption stencil = stencilOnly(to.texture.pixelFormat);
    if (readsWithKernel) runStencilKernelOnRows(commandBuffer, @"readStencil", from, size, rows);
    else blit(commandBuffer, ^(id<MTLBlitCommandEncoder> encoder) { copyToBuffer(encoder, from, size, rows, stencil); });
    // Passes and copies on a texture with one part don't see what a kernel wrote
    if (writesWithKernel) runStencilKernelOnRows(commandBuffer, @"writeStencil", to, size, rows);
    else if (to.texture.usage & MTLTextureUsageRenderTarget) drawStencil(commandBuffer, rows, size, to);
    else blit(commandBuffer, ^(id<MTLBlitCommandEncoder> encoder) { copyToTexture(encoder, rows, size, to, stencil); });
}
