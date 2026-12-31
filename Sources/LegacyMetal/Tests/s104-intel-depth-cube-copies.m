// s104-intel-depth-cube-copies: a copy out of a depth cube's face must hold what was last drawn into it. Ivy Bridge's driver brings a cube
// up to date for copies and kernels only when its first face was drawn as well: a face drawn alone was copied as it was before (Chrome's
// blitFramebuffer out of a cube map), and lost by a copy into the first face; a copy into the drawn face was lost itself. Fix:
// LegacyMetalCompat/IntelDepthTargets.m. Checks: every face of cubes and cube arrays, with one and four mip levels, drawn alone after a clear
// of that face or of all, copied into a texture and a buffer; every face drawn alone before a copy into any face, of all or a part of it,
// from a buffer and a texture; every face drawn alone after a copy or a kernel, then read by a kernel, in the same command buffer and the
// next; and stencil of faces drawn alone, into and out of buffers whose rows aren't aligned, which goes through a
// temporary texture (s41). Argument: GPU name.
#import "repro.h"

enum { kSize = 16 };
static const float kDepths[4] = {0.2f, 0.4f, 0.6f, 0.8f};  // one for each quadrant
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 full(uint i [[vertex_id]], constant float &z [[buffer(0)]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, z, 1); }\n"
    "kernel void readFaces(uint3 p [[thread_position_in_grid]], depthcube<float> cube [[texture(0)]], device float *out [[buffer(0)]]) {\n"
    "    out[(p.z * cube.get_height() + p.y) * cube.get_width() + p.x] = cube.read(p.xy, p.z);\n"
    "}\n";

typedef struct { MTLTextureType type; NSUInteger slices; const char *name; } Shape;

static void pass(id<MTLCommandBuffer> cb, id<MTLTexture> texture, NSUInteger slice, MTLLoadAction load, void (^draw)(id<MTLRenderCommandEncoder>)) {
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    d.depthAttachment.texture = texture, d.depthAttachment.slice = slice;
    d.depthAttachment.loadAction = load, d.depthAttachment.clearDepth = 1, d.depthAttachment.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:d];
    if (draw) draw(encoder);
    [encoder endEncoding];
}

// A face drawn alone, then a copy into one of the cube's faces: what both hold.
static NSString *drawingOrCopyLost(id<MTLCommandQueue> queue, MTLPixelFormat format, id<MTLRenderPipelineState> pipeline, id<MTLDepthStencilState> writes, NSUInteger drawn,
                                   NSUInteger copied, BOOL fromTexture, NSUInteger side) {
    id<MTLDevice> dev = queue.device;
    const float cleared = 1, isDrawn = 0.5f, isCopied = 0.25f;
    const NSUInteger texel = format == MTLPixelFormatDepth16Unorm ? 2 : 4, bytesPerRow = kSize * texel, corner = (kSize - side) / 2;
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:format size:kSize mipmapped:NO];
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> cube = [dev newTextureWithDescriptor:d];
    d.textureType = MTLTextureType2D;
    id<MTLTexture> source = [dev newTextureWithDescriptor:d];
    id<MTLBuffer> texels = [dev newBufferWithLength:bytesPerRow * kSize options:MTLResourceStorageModeShared], out[2];
    for (NSUInteger i = 0; i < kSize * kSize; i++) texel == 2 ? (((uint16_t *)texels.contents)[i] = lrintf(isCopied * 65535)) : (((float *)texels.contents)[i] = isCopied);
    const MTLOrigin origin = MTLOriginMake(0, 0, 0), place = MTLOriginMake(corner, corner, 0);
    const MTLSize all = MTLSizeMake(kSize, kSize, 1), part = MTLSizeMake(side, side, 1);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    for (NSUInteger i = 0; i < 6; i++) pass(cb, cube, i, MTLLoadActionClear, nil);
    pass(cb, cube, drawn, MTLLoadActionLoad, ^(id<MTLRenderCommandEncoder> encoder) {
        [encoder setRenderPipelineState:pipeline];
        [encoder setDepthStencilState:writes];
        [encoder setVertexBytes:&isDrawn length:sizeof isDrawn atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    });
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (fromTexture) {
        [blit copyFromBuffer:texels sourceOffset:0 sourceBytesPerRow:bytesPerRow sourceBytesPerImage:bytesPerRow * kSize sourceSize:all toTexture:source
            destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
        [blit copyFromTexture:source sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:part toTexture:cube destinationSlice:copied destinationLevel:0
            destinationOrigin:place];
    } else {
        [blit copyFromBuffer:texels sourceOffset:0 sourceBytesPerRow:bytesPerRow sourceBytesPerImage:bytesPerRow * kSize sourceSize:part toTexture:cube
            destinationSlice:copied destinationLevel:0 destinationOrigin:place];
    }
    for (int i = 0; i < 2; i++) {
        out[i] = [dev newBufferWithLength:bytesPerRow * kSize options:MTLResourceStorageModeShared];
        [blit copyFromTexture:cube sourceSlice:i ? copied : drawn sourceLevel:0 sourceOrigin:origin sourceSize:all toBuffer:out[i] destinationOffset:0
            destinationBytesPerRow:bytesPerRow destinationBytesPerImage:bytesPerRow * kSize];
    }
    [blit endEncoding];
    if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
    for (int i = 0; i < 2; i++) for (NSUInteger y = 0; y < kSize; y++) for (NSUInteger x = 0; x < kSize; x++) {
        const NSUInteger face = i ? copied : drawn, at = y * kSize + x;
        const BOOL inCopy = face == copied && x >= corner && x < corner + side && y >= corner && y < corner + side;
        const float want = inCopy ? isCopied : face == drawn ? isDrawn : cleared;
        const float got = texel == 2 ? ((uint16_t *)out[i].contents)[at] / 65535.f : ((float *)out[i].contents)[at];
        if (fabsf(got - want) > 1e-4f) return [NSString stringWithFormat:@"face %lu (%lu,%lu) is %.4f, want %.4f", face, x, y, got, want];
    }
    return nil;
}

static void readFaces(id<MTLCommandBuffer> cb, id<MTLComputePipelineState> reader, id<MTLTexture> cube, id<MTLBuffer> out) {
    id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
    [encoder setComputePipelineState:reader];
    [encoder setTexture:cube atIndex:0];
    [encoder setBuffer:out offset:0 atIndex:0];
    [encoder dispatchThreadgroups:MTLSizeMake(kSize / 4, kSize / 4, 6) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
    [encoder endEncoding];
}
// A face drawn alone after a kernel or a copy read the cube, then read by a kernel.
static NSString *kernelFindsOld(id<MTLCommandQueue> queue, MTLPixelFormat format, id<MTLRenderPipelineState> pipeline, id<MTLDepthStencilState> writes,
                                id<MTLComputePipelineState> reader, NSUInteger drawn, BOOL afterKernel, BOOL inNext) {
    const float cleared = 1, isDrawn = 0.5f;
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:format size:kSize mipmapped:NO];
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> cube = [queue.device newTextureWithDescriptor:d];
    id<MTLBuffer> out = [queue.device newBufferWithLength:kSize * kSize * 6 * sizeof(float) options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    for (NSUInteger i = 0; i < 6; i++) pass(cb, cube, i, MTLLoadActionClear, nil);
    if (afterKernel) {
        readFaces(cb, reader, cube, out);
    } else {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:cube sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1) toBuffer:out
            destinationOffset:0 destinationBytesPerRow:kSize * 4 destinationBytesPerImage:kSize * kSize * 4];
        [blit endEncoding];
    }
    pass(cb, cube, drawn, MTLLoadActionLoad, ^(id<MTLRenderCommandEncoder> encoder) {
        [encoder setRenderPipelineState:pipeline];
        [encoder setDepthStencilState:writes];
        [encoder setVertexBytes:&isDrawn length:sizeof isDrawn atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    });
    if (inNext) {
        if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
        cb = [queue commandBuffer];
    }
    readFaces(cb, reader, cube, out);
    if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
    for (NSUInteger face = 0; face < 6; face++) for (NSUInteger i = 0; i < kSize * kSize; i++) {
        const float want = face == drawn ? isDrawn : cleared, got = ((float *)out.contents)[face * kSize * kSize + i];
        if (fabsf(got - want) > 1e-4f) return [NSString stringWithFormat:@"face %lu (%lu,%lu) is %.4f, want %.4f", face, i % kSize, i / kSize, got, want];
    }
    return nil;
}

// Stencil of a face drawn alone, copied into a buffer, replaced from another and read back, with rows that aren't a multiple of 256.
static NSString *stencilWrong(id<MTLCommandQueue> queue, MTLPixelFormat format, Shape shape, NSUInteger slice) {
    id<MTLDevice> dev = queue.device;
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = shape.type, d.pixelFormat = format, d.width = d.height = kSize, d.arrayLength = shape.slices / 6;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> cube = [dev newTextureWithDescriptor:d];
    const NSUInteger bytesPerRow = kSize + 4, bytes = bytesPerRow * kSize;
    const uint8_t drawn = 100 + slice, copied = 30 + slice;
    const MTLOrigin origin = MTLOriginMake(0, 0, 0);
    const MTLSize size = MTLSizeMake(kSize, kSize, 1);
    id<MTLBuffer> first = [dev newBufferWithLength:bytes options:MTLResourceStorageModeShared], second = [dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> replacement = [dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    memset(replacement.contents, copied, bytes);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.depthAttachment.texture = p.stencilAttachment.texture = cube;
    p.depthAttachment.slice = p.stencilAttachment.slice = slice;
    p.depthAttachment.loadAction = p.stencilAttachment.loadAction = MTLLoadActionClear;
    p.depthAttachment.storeAction = p.stencilAttachment.storeAction = MTLStoreActionStore;
    p.stencilAttachment.clearStencil = drawn;
    [[cb renderCommandEncoderWithDescriptor:p] endEncoding];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    const MTLBlitOption stencil = MTLBlitOptionStencilFromDepthStencil;
    [blit copyFromTexture:cube sourceSlice:slice sourceLevel:0 sourceOrigin:origin sourceSize:size toBuffer:first destinationOffset:0
        destinationBytesPerRow:bytesPerRow destinationBytesPerImage:bytes options:stencil];
    [blit copyFromBuffer:replacement sourceOffset:0 sourceBytesPerRow:bytesPerRow sourceBytesPerImage:bytes sourceSize:size toTexture:cube
        destinationSlice:slice destinationLevel:0 destinationOrigin:origin options:stencil];
    [blit copyFromTexture:cube sourceSlice:slice sourceLevel:0 sourceOrigin:origin sourceSize:size toBuffer:second destinationOffset:0
        destinationBytesPerRow:bytesPerRow destinationBytesPerImage:bytes options:stencil];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.error) return cb.error.localizedDescription;
    for (NSUInteger y = 0; y < kSize; y++) for (NSUInteger x = 0; x < kSize; x++) {
        const uint8_t a = ((uint8_t *)first.contents)[y * bytesPerRow + x], b = ((uint8_t *)second.contents)[y * bytesPerRow + x];
        if (a != drawn) return [NSString stringWithFormat:@"stencil drawn as %d is copied as %d at (%lu,%lu)", drawn, a, x, y];
        if (b != copied) return [NSString stringWithFormat:@"stencil %d copied into the face reads back as %d at (%lu,%lu)", copied, b, x, y];
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s104-intel-depth-cube-copies";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    MTLDepthStencilDescriptor *state = [MTLDepthStencilDescriptor new];
    state.depthCompareFunction = MTLCompareFunctionAlways, state.depthWriteEnabled = YES;
    id<MTLDepthStencilState> writes = [dev newDepthStencilStateWithDescriptor:state];
    id<MTLComputePipelineState> reader = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"readFaces"] error:&error];
    if (!reader) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    const MTLPixelFormat formats[] = {MTLPixelFormatDepth32Float, MTLPixelFormatDepth16Unorm};
    const Shape shapes[] = {{MTLTextureTypeCube, 6, "cube"}, {MTLTextureTypeCubeArray, 12, "cube array"}};
    int checks = 0;
    for (int f = 0; f < 2; f++) {
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"], p.depthAttachmentPixelFormat = formats[f];
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:p error:&error];
        if (!pipeline) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        for (int s = 0; s < 2; s++) for (NSUInteger levels = 1; levels <= 4; levels += 3) for (NSUInteger slice = 0; slice < shapes[s].slices; slice++)
        for (int clearsAll = 0; clearsAll < 2; clearsAll++) for (int intoTexture = 0; intoTexture < 2; intoTexture++) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor new];
            d.textureType = shapes[s].type, d.pixelFormat = formats[f], d.width = d.height = kSize, d.mipmapLevelCount = levels, d.arrayLength = shapes[s].slices / 6;
            d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> cube = [dev newTextureWithDescriptor:d];
            const NSUInteger texel = f ? 2 : 4;
            id<MTLBuffer> out = [dev newBufferWithLength:kSize * kSize * texel options:MTLResourceStorageModeShared];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            for (NSUInteger i = 0; i < shapes[s].slices; i++) if (clearsAll || i == slice) pass(cb, cube, i, MTLLoadActionClear, nil);
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];  // brings the cube up to date, so that only the drawing below counts
            [blit copyFromTexture:cube sourceSlice:slice sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1)
                         toBuffer:out destinationOffset:0 destinationBytesPerRow:kSize * texel destinationBytesPerImage:kSize * kSize * texel];
            [blit endEncoding];
            pass(cb, cube, slice, MTLLoadActionLoad, ^(id<MTLRenderCommandEncoder> encoder) {
                [encoder setRenderPipelineState:pipeline];
                [encoder setDepthStencilState:writes];
                for (NSUInteger q = 0; q < 4; q++) {
                    [encoder setScissorRect:(MTLScissorRect){(q & 1) * kSize / 2, (q >> 1) * kSize / 2, kSize / 2, kSize / 2}];
                    [encoder setVertexBytes:&kDepths[q] length:sizeof(float) atIndex:0];
                    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
            });
            id<MTLTexture> from = cube;
            NSUInteger fromSlice = slice;
            blit = [cb blitCommandEncoder];
            if (intoTexture) {  // as Chrome 160 does
                d.textureType = MTLTextureType2D, d.mipmapLevelCount = d.arrayLength = 1;
                from = [dev newTextureWithDescriptor:d], fromSlice = 0;
                [blit copyFromTexture:cube sourceSlice:slice sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1)
                            toTexture:from destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            }
            [blit copyFromTexture:from sourceSlice:fromSlice sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1)
                         toBuffer:out destinationOffset:0 destinationBytesPerRow:kSize * texel destinationBytesPerImage:kSize * kSize * texel];
            [blit endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.error) return FAIL(bug, "%s: %s", name, cb.error.localizedDescription.UTF8String);
            for (NSUInteger y = 0; y < kSize; y++) for (NSUInteger x = 0; x < kSize; x++) {
                const NSUInteger at = y * kSize + x;
                const float want = kDepths[(y >= kSize / 2) * 2 + (x >= kSize / 2)], got = f ? ((uint16_t *)out.contents)[at] / 65535.f : ((float *)out.contents)[at];
                if (fabsf(got - want) > 1e-4f)
                    return FAIL(bug, "%s: %s %s, %lu levels, slice %lu drawn alone after %s, copied into a %s: (%lu,%lu) is %.4f, want %.4f", name, f ? "Depth16Unorm" : "Depth32Float",
                                shapes[s].name, levels, slice, clearsAll ? "a clear of all" : "its clear", intoTexture ? "texture" : "buffer", x, y, got, want);
            }
            checks++;
        }
    }
    for (int f = 0; f < 2; f++) {
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"], p.depthAttachmentPixelFormat = formats[f];
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:p error:&error];
        if (!pipeline) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        for (NSUInteger drawn = 0; drawn < 6; drawn++) for (NSUInteger copied = 0; copied < 6; copied++) for (int kind = 0; kind < 4; kind++, checks++) @autoreleasepool {
            const BOOL fromTexture = kind & 1, whole = kind & 2;
            NSString *wrong = drawingOrCopyLost(queue, formats[f], pipeline, writes, drawn, copied, fromTexture, whole ? kSize : 6);
            if (wrong) return FAIL(bug, "%s: %s cube, face %lu drawn alone, then a %s copied into %s of face %lu: %s", name, f ? "Depth16Unorm" : "Depth32Float", drawn,
                                   fromTexture ? "texture" : "buffer", whole ? "all" : "a part", copied, wrong.UTF8String);
        }
        for (NSUInteger drawn = 0; drawn < 6; drawn++) for (int kind = 0; kind < 4; kind++, checks++) @autoreleasepool {
            const BOOL afterKernel = kind & 1, inNext = kind & 2;
            NSString *wrong = kernelFindsOld(queue, formats[f], pipeline, writes, reader, drawn, afterKernel, inNext);
            if (wrong) return FAIL(bug, "%s: %s cube, face %lu drawn alone after a %s, then read by a kernel in the %s command buffer: %s", name,
                                   f ? "Depth16Unorm" : "Depth32Float", drawn, afterKernel ? "kernel" : "copy", inNext ? "next" : "same", wrong.UTF8String);
        }
    }
    const MTLPixelFormat packed[] = {MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatDepth24Unorm_Stencil8};
    for (int f = 0; f < 1 + dev.depth24Stencil8PixelFormatSupported; f++) for (int s = 0; s < 2; s++) for (NSUInteger slice = 0; slice < shapes[s].slices; slice++, checks++) {
        NSString *wrong = stencilWrong(queue, packed[f], shapes[s], slice);
        if (wrong) return FAIL(bug, "%s: %s %s, slice %lu: %s", name, f ? "Depth24Unorm_Stencil8" : "Depth32Float_Stencil8", shapes[s].name, slice, wrong.UTF8String);
    }
    return PASS(bug, "%s: %d copies out of and into cubes with a face drawn alone, and reads by kernels, hold what they should", name, checks);
}}
