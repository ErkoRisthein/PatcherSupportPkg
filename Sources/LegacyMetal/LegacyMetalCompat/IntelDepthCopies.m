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
    "kernel void readDepth4(depth2d_array<float> t [[texture(0)]], constant Region &r [[buffer(0)]], device uchar *d [[buffer(1)]],\n"
    "                       uint2 g [[thread_position_in_grid]]) {\n"
    "    ((device float *)(d + r.offset + g.y * r.bytesPerRow))[g.x] = t.read(g + uint2(r.x, r.y), r.slice, r.level);\n"
    "}\n"
    "kernel void readDepth2(depth2d_array<float> t [[texture(0)]], constant Region &r [[buffer(0)]], device uchar *d [[buffer(1)]],\n"
    "                       uint2 g [[thread_position_in_grid]]) {\n"
    "    ((device ushort *)(d + r.offset + g.y * r.bytesPerRow))[g.x] = ushort(rint(t.read(g + uint2(r.x, r.y), r.slice, r.level) * 65535.0f));\n"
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

// Render passes don't see stencil that a copy wrote, nor its depth where the texture has HiZ. Such a region is written again by a pass
// once the blit encoder has ended. Not stencil with several levels or slices, which passes get through a temporary
// (IntelStencilTargets.m). (s22, s32)
void rewriteCopied(id<MTLBlitCommandEncoder> encoder, Place to, MTLSize size, MTLBlitOption options) {
    id<MTLTexture> texture = to.texture;
    MTLPixelFormat format = texture.pixelFormat;
    BOOL combined = format == MTLPixelFormatDepth32Float_Stencil8, onePlane = texture.mipmapLevelCount == 1 && texture.arrayLength == 1;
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
            if (depth) copyToBuffer(copies, to, size, depthRows, depthOnly(format));
            if (stencil) copyToBuffer(copies, to, size, stencilRows, stencilOnly(format));
        });
        if (depth) drawDepth(commandBuffer, depthRows, size, to);
        if (stencil) drawStencil(commandBuffer, stencilRows, size, to);
        report("copied %s written again by a pass", depth && stencil ? "depth and stencil" : depth ? "depth" : "stencil");
    });
}

// On Ivy Bridge a copy at level 1+ of a mipmapped depth array or cube reads wrong texels, or leaves other slices wrong. These are read
// by a kernel and written by a pass instead, after the blit encoder's end. (s70)
BOOL copiesDepthLevelWrong(Place place, MTLSize size, MTLBlitOption options) {
    id<MTLTexture> texture = place.texture;
    MTLPixelFormat format = texture.pixelFormat;
    MTLTextureType type = texture.textureType;
    return place.level && size.width && size.height && size.depth == 1 && isIvyBridgeDriver() && !texture.parentTexture &&
           (type == MTLTextureType2DArray || type == MTLTextureTypeCube || type == MTLTextureTypeCubeArray) &&
           (format == MTLPixelFormatDepth16Unorm || format == MTLPixelFormatDepth32Float ||
            (format == MTLPixelFormatDepth32Float_Stencil8 && (options & MTLBlitOptionDepthFromDepthStencil)));
}
// On Ivy Bridge the driver brings a cube's depth up to date for a copy only when its first face was drawn since the last time: a face drawn
// alone is copied as it was before. An empty pass on the first face helps. (s104)
BOOL copiesFaceTooEarly(Place from) {
    id<MTLTexture> texture = from.texture;
    return from.slice && !from.level && (texture.textureType == MTLTextureTypeCube || texture.textureType == MTLTextureTypeCubeArray) &&
           isIvyBridgeDriver() && texture.pixelFormat != MTLPixelFormatStencil8 && (texture.usage & MTLTextureUsageRenderTarget) && !texture.parentTexture;
}
void copyAfterEmptyPass(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> cube, void (^copy)(id<MTLBlitCommandEncoder> encoder)) {
    MTLRenderPassDescriptor *empty = [MTLRenderPassDescriptor renderPassDescriptor];
    empty.depthAttachment.texture = cube;
    empty.depthAttachment.loadAction = MTLLoadActionLoad;
    empty.depthAttachment.storeAction = MTLStoreActionStore;
    [[commandBuffer renderCommandEncoderWithDescriptor:empty] endEncoding];
    blit(commandBuffer, copy);
    report("empty pass on a depth cube's first face before a copy of another");
}
void readDepth(id<MTLCommandBuffer> commandBuffer, Place from, MTLSize size, Rows to) {
    id<MTLTexture> texture = from.texture;
    MTLPixelFormat format = texture.pixelFormat;
    if (!copiesDepthLevelWrong(from, size, depthOnly(format)))
        return blit(commandBuffer, ^(id<MTLBlitCommandEncoder> encoder) { copyToBuffer(encoder, from, size, to, depthOnly(format)); });
    id<MTLDevice> device = commandBuffer.device;
    NSString *name = depthBytes(format) == 2 ? @"readDepth2" : @"readDepth4";
    id<MTLComputePipelineState> pipeline = madeOnce(name, ^id { return [device newComputePipelineStateWithFunction:function(device, name) error:nil]; });
    NSUInteger slices = texture.arrayLength * (texture.textureType == MTLTextureType2DArray ? 1 : 6);
    id<MTLTexture> array = texture.textureType == MTLTextureType2DArray ? texture
        : [texture newTextureViewWithPixelFormat:format textureType:MTLTextureType2DArray levels:NSMakeRange(0, texture.mipmapLevelCount) slices:NSMakeRange(0, slices)];
    if (!pipeline || !array) return;
    const Region where = region(from, to);
    id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    [encoder setTexture:array atIndex:0];
    [encoder setBytes:&where length:sizeof where atIndex:0];
    [encoder setBuffer:to.buffer offset:0 atIndex:1];
    [encoder dispatchThreads:MTLSizeMake(size.width, size.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [encoder endEncoding];
    report("depth of level %lu copied out by a kernel", (unsigned long)from.level);
}
void writeDepth(id<MTLCommandBuffer> commandBuffer, Rows from, MTLSize size, Place to) {
    MTLPixelFormat format = to.texture.pixelFormat;
    if (!copiesDepthLevelWrong(to, size, depthOnly(format)))
        return blit(commandBuffer, ^(id<MTLBlitCommandEncoder> encoder) { copyToTexture(encoder, from, size, to, depthOnly(format)); });
    drawDepth(commandBuffer, from, size, to);
    report("depth copied into level %lu by a pass", (unsigned long)to.level);
}

// On Ivy Bridge stencil copied into level 1 of a Depth32Float_Stencil8 texture can zero the depth of every deeper level, so that is
// copied out before and back in after. Not for arrays and cubes, which still lose it. (s90)
void keepingDeeperDepth(id<MTLBlitCommandEncoder> encoder, Place to, BOOL writesStencil, dispatch_block_t copy) {
    id<MTLTexture> texture = to.texture;
    NSUInteger levels = texture.mipmapLevelCount;
    if (!writesStencil || !to.level || to.level + 1 >= levels || texture.pixelFormat != MTLPixelFormatDepth32Float_Stencil8 ||
        texture.textureType != MTLTextureType2D || !isIvyBridgeDriver())
        return copy();
    NSMutableArray<id<MTLBuffer>> *kept = [NSMutableArray array];
    void (^eachDeeperLevel)(void (^)(Place, MTLSize, Rows)) = ^(void (^body)(Place, MTLSize, Rows)) {
        for (NSUInteger level = to.level + 1, i = 0; level < levels; level++, i++) {
            MTLSize size = MTLSizeMake(widthAt(texture, level), heightAt(texture, level), 1);
            NSUInteger bytesPerRow = (size.width * 4 + 255) & ~255ul, bytes = bytesPerRow * size.height;
            if (kept.count == i) [kept addObject:[texture.device newBufferWithLength:bytes options:MTLResourceStorageModePrivate]];
            body((Place){texture, to.slice, level, MTLOriginMake(0, 0, 0)}, size, (Rows){kept[i], 0, bytesPerRow, bytes});
        }
    };
    eachDeeperLevel(^(Place level, MTLSize size, Rows rows) { copyToBuffer(encoder, level, size, rows, MTLBlitOptionDepthFromDepthStencil); });
    copy();
    eachDeeperLevel(^(Place level, MTLSize size, Rows rows) { copyToTexture(encoder, rows, size, level, MTLBlitOptionDepthFromDepthStencil); });
    report("depth of the levels below %lu kept over a stencil copy", (unsigned long)to.level);
}
