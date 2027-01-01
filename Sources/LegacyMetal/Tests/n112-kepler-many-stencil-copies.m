// n112-kepler-many-stencil-copies: copies from stencil textures draw, and for each the driver binds its table of constants for all five shader
// stages, though a copy has two. The GPU doesn't wait for pixels that still need constants once some hundred bindings for the other stages came
// after them (as in n106), so under load a copy now and then read another level or slice, or memory that isn't the texture's. Fix: the driver
// file (tools/fix_kepler_driver.py) binds it for the two stages in copies, and a copy waits for the work before it.
// Checks: first, before anything else in the process, a copy and then a tessellated draw, whose stages need that table; ordinary and tessellated
// draws and copies in many orders after that, in one command buffer, with buffers, constants and textures of their own. Then 15 seconds of copies of
// random levels and slices of 13 depth and stencil textures, large and tiny ones in turns, three command buffers at once. That fault is rare:
// without the fix this part fails in some runs only. Argument: GPU name.
#import "repro.h"

enum { kTextures = 13, kLevels = 3, kSlices = 6, kSide = 96, kSmall = 4, kCopies = 100, kLargeEvery = 3, kFlight = 3, kSeconds = 15 };
typedef struct { int texture, level, slice; NSUInteger side, at, row; } Copy;
static int levelsOf(int t) { return 1 + t % kLevels; }
static int slicesOf(int t) { return 1 + t * 5 % kSlices; }
static uint8_t valueOf(int t, int level, int slice) { return (uint8_t)(3 + kLevels * kSlices * t + kSlices * level + slice); }

// Copies between draws whose vertex functions read a buffer, a constant, a texture and the base instance. NULL: all right.
static NSString *drawsAndCopies(id<MTLDevice> dev, id<MTLCommandQueue> queue) {
    enum { kSteps = 400, kTile = 4, kAcross = 32, kRows = 64, kValues = 32 };
    NSError *err = nil;
    static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\nstruct V { float4 at [[position]]; uint value [[flat]]; };\n"
        "static uint value(const device uint *d, constant uint &c, texture2d<uint> t, uint n) { return d[n % 32] + c * 3 + t.read(uint2(n % 8, 0)).x * 5 + n * 7; }\n"
        "vertex V plain(uint i [[vertex_id]], uint n [[instance_id]], const device uint *d [[buffer(0)]], constant uint &c [[buffer(1)]], texture2d<uint> t [[texture(0)]]) {\n"
        "    return {float4(float2(i & 1, i >> 1) * 2 - 1, 0, 1), value(d, c, t, n)};\n}\n"
        "[[patch(quad, 4)]] vertex V patch(float2 uv [[position_in_patch]], uint n [[instance_id]], const device uint *d [[buffer(0)]], constant uint &c [[buffer(1)]],\n"
        "                                  texture2d<uint> t [[texture(0)]]) {\n    return {float4(uv * 2 - 1, 0, 1), value(d, c, t, n)};\n}\n"
        "fragment uint show(V in [[stage_in]]) { return in.value; }\n";
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
    if (!lib) return err.localizedDescription;
    id<MTLRenderPipelineState> pipelines[2];
    for (int k = 0; k < 2; k++) {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:k ? @"patch" : @"plain"];
        pd.fragmentFunction = [lib newFunctionWithName:@"show"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
        if (k) pd.maxTessellationFactor = 1;
        pipelines[k] = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pipelines[k]) return err.localizedDescription;
    }
    id<MTLBuffer> factors = [dev newBufferWithLength:sizeof(MTLQuadTessellationFactorsHalf) options:MTLResourceStorageModeShared];
    for (int i = 0; i < 6; i++) ((uint16_t *)factors.contents)[i] = 0x3c00;  // 1.0
    id<MTLBuffer> data = [dev newBufferWithLength:kValues * 256 options:MTLResourceStorageModeShared];
    srandom(1120);
    for (int i = 0; i < kValues * 64; i++) ((uint32_t *)data.contents)[i] = (uint32_t)random();
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:8 height:1 mipmapped:NO];
    id<MTLTexture> small[2];
    uint32_t texels[2][8];
    for (int t = 0; t < 2; t++) {
        for (int i = 0; i < 8; i++) texels[t][i] = (uint32_t)random();
        small[t] = [dev newTextureWithDescriptor:td];
        [small[t] replaceRegion:MTLRegionMake2D(0, 0, 8, 1) mipmapLevel:0 withBytes:texels[t] bytesPerRow:32];
    }
    td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kAcross * kTile height:kRows * kTile mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:16 height:16 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> stencil = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> copied = [dev newBufferWithLength:kSteps * 256 * 16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> back = [dev newBufferWithLength:kAcross * kTile * 4 * kRows * kTile options:MTLResourceStorageModeShared];
    static uint32_t want[kAcross * kRows];
    static BOOL tessellated[kAcross * kRows];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    MTLRenderPassDescriptor *clear = [MTLRenderPassDescriptor renderPassDescriptor];
    clear.stencilAttachment.texture = clear.depthAttachment.texture = stencil;
    clear.stencilAttachment.loadAction = MTLLoadActionClear;
    clear.stencilAttachment.storeAction = MTLStoreActionStore;
    clear.stencilAttachment.clearStencil = 112;
    [[cb renderCommandEncoderWithDescriptor:clear] endEncoding];
    int draws = 0;
    for (int step = 0; step < kSteps; step++) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:stencil sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(16, 16, 1) toBuffer:copied
            destinationOffset:step * 256 * 16 destinationBytesPerRow:256 destinationBytesPerImage:256 * 16 options:MTLBlitOptionStencilFromDepthStencil];
        [blit endEncoding];
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = step ? MTLLoadActionLoad : MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:pass];
        [re setTessellationFactorBuffer:factors offset:0 instanceStride:0];
        for (int k = 0, n = 1 + step % 5; k < n; k++, draws++) {
            // tessellated right after the copy in half of the passes, the first one too; then ordinary and tessellated by turns, or as it comes
            const BOOL patch = k == 0 ? step % 2 == 0 : step % 3 ? !tessellated[draws - 1] : random() & 1;
            const int at = (int)(random() % kValues), t = (int)(random() & 1), base = (int)(random() % 1000);
            const uint32_t constant = (uint32_t)random();
            tessellated[draws] = patch;
            want[draws] = ((const uint32_t *)data.contents)[at * 64 + base % 32] + constant * 3 + texels[t][base % 8] * 5 + base * 7;
            [re setRenderPipelineState:pipelines[patch]];
            [re setVertexBuffer:data offset:at * 256 atIndex:0];
            [re setVertexBytes:&constant length:4 atIndex:1];
            [re setVertexTexture:small[t] atIndex:0];
            [re setViewport:(MTLViewport){draws % kAcross * kTile, draws / kAcross * kTile, kTile, kTile, 0, 1}];
            if (patch) [re drawPatches:4 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:base];
            else [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1 baseInstance:base];
        }
        [re endEncoding];
    }
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(target.width, target.height, 1) toBuffer:back
         destinationOffset:0 destinationBytesPerRow:target.width * 4 destinationBytesPerImage:0];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.error) return cb.error.localizedDescription;
    for (int k = 0; k < draws; k++) {
        const uint32_t got = ((const uint32_t *)back.contents)[(k / kAcross * kTile + 1) * target.width + k % kAcross * kTile + 1];
        if (got != want[k]) return [NSString stringWithFormat:@"draw %d of %d, %s: %#x, not %#x", k, draws, tessellated[k] ? "tessellated" : "ordinary", got, want[k]];
    }
    for (int i = 0; i < kSteps * 16; i++)
        for (int x = 0; x < 16; x++)
            if (((const uint8_t *)copied.contents)[i * 256 + x] != 112) return [NSString stringWithFormat:@"copy %d: %d, not 112", i / 16, ((const uint8_t *)copied.contents)[i * 256 + x]];
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n112-kepler-many-stencil-copies";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        if (reproIsKeplerWithoutFixes(dev)) return SKIP(bug, "%s: a GPU error without our fixes", name);
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        NSString *between = drawsAndCopies(dev, queue);
        if (between) return FAIL(bug, "%s: draws and copies by turns: %s", name, between.UTF8String);
        id<MTLCommandBuffer> clears = [queue commandBuffer];
        id<MTLTexture> textures[kTextures];
        MTLTextureDescriptor *td = [MTLTextureDescriptor new];
        td.textureType = MTLTextureType2DArray;
        td.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        td.width = td.height = kSide;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        for (int t = 0; t < kTextures; t++) {
            td.mipmapLevelCount = levelsOf(t);
            td.arrayLength = slicesOf(t);
            textures[t] = [dev newTextureWithDescriptor:td];
            for (int level = 0; level < levelsOf(t); level++)
                for (int slice = 0; slice < slicesOf(t); slice++) {
                    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                    pass.depthAttachment.texture = pass.stencilAttachment.texture = textures[t];
                    pass.depthAttachment.level = pass.stencilAttachment.level = level;
                    pass.depthAttachment.slice = pass.stencilAttachment.slice = slice;
                    pass.depthAttachment.loadAction = pass.stencilAttachment.loadAction = MTLLoadActionClear;
                    pass.depthAttachment.storeAction = pass.stencilAttachment.storeAction = MTLStoreActionStore;
                    pass.stencilAttachment.clearStencil = valueOf(t, level, slice);
                    [[clears renderCommandEncoderWithDescriptor:pass] endEncoding];
                }
        }
        [clears commit];
        [clears waitUntilCompleted];
        if (clears.error) return FAIL(bug, "%s: %s", name, clears.error.localizedDescription.UTF8String);

        const NSUInteger room = kCopies * 256 * kSide;
        static Copy copies[kFlight][kCopies];
        id<MTLBuffer> outs[kFlight];
        id<MTLCommandBuffer> flying[kFlight] = {nil};
        for (int f = 0; f < kFlight; f++) outs[f] = [dev newBufferWithLength:room options:MTLResourceStorageModeShared];
        srandom(112);
        NSDate *start = [NSDate date];
        long done = 0, wrong = 0;
        NSString *what = nil;
        for (int f = 0, left = 1; left; f = (f + 1) % kFlight) @autoreleasepool {
            if (flying[f]) {
                [flying[f] waitUntilCompleted];
                if (flying[f].error) return FAIL(bug, "%s: %s", name, flying[f].error.localizedDescription.UTF8String);
                flying[f] = nil;
                for (int i = 0; i < kCopies; i++) {
                    const Copy *c = &copies[f][i];
                    const uint8_t *out = (const uint8_t *)outs[f].contents + c->at, want = valueOf(c->texture, c->level, c->slice);
                    NSUInteger bad = 0;
                    uint8_t got = 0;
                    for (NSUInteger y = 0; y < c->side; y++)
                        for (NSUInteger x = 0; x < c->side; x++)
                            if (out[y * c->row + x] != want && !bad++) got = out[y * c->row + x];
                    done++;
                    if (bad && !wrong++)
                        what = [NSString stringWithFormat:@"copy %ld, level %d slice %d of texture %d: %lu of %lu pixels wrong, %d instead of %d", done, c->level, c->slice, c->texture,
                                bad, c->side * c->side, got, want];
                }
            }
            if (-start.timeIntervalSinceNow < kSeconds) {
                memset(outs[f].contents, 0xfa, room);
                flying[f] = [queue commandBuffer];
                id<MTLBlitCommandEncoder> blit = [flying[f] blitCommandEncoder];
                NSUInteger at = 0;
                for (int i = 0; i < kCopies; i++) {
                    const int t = (int)(random() % kTextures), level = (int)(random() % levelsOf(t)), slice = (int)(random() % slicesOf(t));
                    const NSUInteger levelSide = kSide >> level, side = i % kLargeEvery ? kSmall : levelSide, steps = (levelSide - side) / 4 + 1;
                    copies[f][i] = (Copy){t, level, slice, side, at, 256};
                    [blit copyFromTexture:textures[t] sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(random() % steps * 4, random() % steps * 4, 0)
                               sourceSize:MTLSizeMake(side, side, 1) toBuffer:outs[f] destinationOffset:at destinationBytesPerRow:256 destinationBytesPerImage:256 * side
                                  options:MTLBlitOptionStencilFromDepthStencil];
                    at += 256 * side;
                }
                [blit endEncoding];
                [flying[f] commit];
            }
            left = flying[0] || flying[1] || flying[2];
        }
        if (wrong) return FAIL(bug, "%s: %s; %ld of %ld copies wrong", name, what.UTF8String, wrong, done);
        return PASS(bug, "%s: %ld stencil copies are right, and draws with and without tessellation between them", name, done);
    }
}
