// s105-intel-depth-level-draws: what is drawn into a level of a depth texture must stay there. With HiZ, Ivy Bridge's driver lost a draw into
// level 1 or 2 in every 8x4 block that it covers completely, once the pass had cleared the level or drawn over it, and level 0 of 2D
// textures after a pass on a deeper level (WebGL's blitFramebuffer, depth pyramids). Fix: LegacyMetalCompat/IntelTextures.m takes the HiZ
// from such a texture before a level above 0 is first used. Checks: a clear and a corner drawn into every level and slice of 2D, array and
// cube textures, up and down the levels, read afterwards by fragment functions, by kernels and by blits; and level 0 drawn again, against
// the depth it had before the texture lost its HiZ, also through views, whose clears the driver lost even in textures with one level.
// Argument: GPU name.
#import "repro.h"

enum { kBase = 32, kLevels = 3 };
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 full(uint i [[vertex_id]], constant float &z [[buffer(0)]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, z, 1); }\n"
    "fragment float show(float4 p [[position]], depth2d_array<float> t [[texture(0)]], constant uint2 &at [[buffer(0)]]) {\n"
    "    return t.read(uint2(p.xy), at.y, at.x);\n"
    "}\n"
    "kernel void copy(uint2 p [[thread_position_in_grid]], depth2d_array<float> t [[texture(0)]], constant uint2 &at [[buffer(0)]],\n"
    "                 device float *out [[buffer(1)]]) { out[p.y * (32 >> at.x) + p.x] = t.read(p, at.y, at.x); }\n";
typedef struct { MTLTextureType type; NSUInteger slices; const char *name; } Shape;
typedef struct { id<MTLRenderPipelineState> draw, show; id<MTLComputePipelineState> copy; id<MTLDepthStencilState> writes, less; } Pipelines;
static NSUInteger sizeAt(NSUInteger level) { return kBase >> level; }
static float outside(NSUInteger level, NSUInteger slice) { return (1 + level * 6 + slice) / 64.f; }
static float corner(NSUInteger level, NSUInteger slice) { return 0.5f + outside(level, slice); }

static void drawLevel(id<MTLCommandBuffer> cb, Pipelines p, id<MTLTexture> texture, NSUInteger level, NSUInteger slice) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = texture, pass.depthAttachment.level = level, pass.depthAttachment.slice = slice;
    pass.depthAttachment.loadAction = MTLLoadActionClear, pass.depthAttachment.clearDepth = outside(level, slice);
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    const float depth = corner(level, slice);
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:p.draw];
    [encoder setDepthStencilState:p.writes];
    [encoder setScissorRect:(MTLScissorRect){0, 0, sizeAt(level) / 2, sizeAt(level) / 4}];
    [encoder setVertexBytes:&depth length:sizeof depth atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
static void blitOut(id<MTLCommandBuffer> cb, id<MTLTexture> texture, NSUInteger level, NSUInteger slice, NSUInteger size, NSUInteger texel,
                    id<MTLBuffer> out) {
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:texture sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(size, size, 1)
                 toBuffer:out destinationOffset:0 destinationBytesPerRow:size * texel destinationBytesPerImage:size * size * texel];
    [blit endEncoding];
}
static const char *const kWays[] = {"a fragment function", "a kernel", "a blit"};
static id<MTLBuffer> readLevel(id<MTLCommandQueue> queue, Pipelines p, id<MTLTexture> texture, id<MTLTexture> array, uint32_t level,
                               uint32_t slice, int way) {
    const NSUInteger size = sizeAt(level);
    const uint32_t at[2] = {level, slice};
    id<MTLBuffer> out = [queue.device newBufferWithLength:size * size * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    if (way == 0) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                      width:size
                                                                                     height:size
                                                                                  mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [queue.device newTextureWithDescriptor:d];
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        const float depth = 0;
        id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
        [encoder setRenderPipelineState:p.show];
        [encoder setVertexBytes:&depth length:sizeof depth atIndex:0];
        [encoder setFragmentTexture:array atIndex:0];
        [encoder setFragmentBytes:at length:sizeof at atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [encoder endEncoding];
        blitOut(cb, pass.colorAttachments[0].texture, 0, 0, size, 4, out);
    } else if (way == 1) {
        id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
        [encoder setComputePipelineState:p.copy];
        [encoder setTexture:array atIndex:0];
        [encoder setBytes:at length:sizeof at atIndex:0];
        [encoder setBuffer:out offset:0 atIndex:1];
        [encoder dispatchThreads:MTLSizeMake(size, size, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
        [encoder endEncoding];
    } else blitOut(cb, texture, level, slice, size, texture.pixelFormat == MTLPixelFormatDepth16Unorm ? 2 : 4, out);
    [cb commit];
    [cb waitUntilCompleted];
    return cb.error ? nil : out;
}

// Level 0, then level 1 if there is one, then level 0 again with a depth test: in one command buffer, in one for each pass, or in three that
// are all encoded before the first runs.
enum { kOneBuffer, kOneEach, kEncodedAhead, kOrders };
static const char *const kOrderNames[] = {"in one command buffer", "in a command buffer each", "in command buffers encoded ahead"};
static const float kFirst = 0.25f, kCorner = 0.75f, kDeeper = 0.5f, kSecond = 0.4f;
static void drawInto(id<MTLCommandBuffer> cb, Pipelines p, id<MTLTexture> target, NSUInteger level, NSUInteger slice, float clear, float depth,
                     MTLScissorRect rect) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = target, pass.depthAttachment.level = level, pass.depthAttachment.slice = slice;
    pass.depthAttachment.loadAction = clear < 0 ? MTLLoadActionLoad : MTLLoadActionClear, pass.depthAttachment.clearDepth = MAX(clear, 0);
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    if (rect.width) {
        [encoder setRenderPipelineState:p.draw];
        [encoder setDepthStencilState:clear < 0 ? p.less : p.writes];
        [encoder setScissorRect:rect];
        [encoder setVertexBytes:&depth length:sizeof depth atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [encoder endEncoding];
}
static id<MTLTexture> viewOf(id<MTLTexture> texture, MTLTextureType type, NSRange levels, NSRange slices) {
    return [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:type levels:levels slices:slices];
}
static NSString *drawnAgain(id<MTLCommandQueue> queue, Pipelines p, MTLTextureDescriptor *descriptor, NSUInteger slices, NSUInteger slice, int order,
                            BOOL clearOnly, BOOL views) {
    id<MTLTexture> texture = [queue.device newTextureWithDescriptor:descriptor];
    const NSUInteger levels[] = {0, 1, 0}, levelCount = texture.mipmapLevelCount;
    id<MTLTexture> array = viewOf(texture, MTLTextureType2DArray, NSMakeRange(0, levelCount), NSMakeRange(0, slices));
    id<MTLTexture> targets[2] = {texture, texture};
    if (views) for (NSUInteger level = 0; level < MIN(levelCount, 2); level++)  // made while the texture has its HiZ
        targets[level] = viewOf(texture, MTLTextureType2D, NSMakeRange(level, 1), NSMakeRange(slice, 1));
    NSMutableArray<id<MTLCommandBuffer>> *buffers = [NSMutableArray array];
    for (int i = 0; i < 3; i++) {
        if (!i || order != kOneBuffer) [buffers addObject:[queue commandBuffer]];
        const NSUInteger level = levels[i], size = sizeAt(level);
        if (level >= levelCount) continue;
        const MTLScissorRect corner = {0, 0, i == 0 && clearOnly ? 0 : size / 2, size / 4}, left = {0, 0, size / 2, size};
        const float clear = i == 0 ? (clearOnly ? kCorner : kFirst) : i == 1 ? kDeeper : -1;
        drawInto(buffers.lastObject, p, targets[level], views ? 0 : level, views ? 0 : slice, clear, i == 2 ? kSecond : kCorner, i == 2 ? left : corner);
        if (order == kOneEach) [buffers.lastObject commit];
    }
    if (order != kOneEach) for (id<MTLCommandBuffer> cb in buffers) [cb commit];
    [buffers.lastObject waitUntilCompleted];
    if (buffers.lastObject.error) return buffers.lastObject.error.localizedDescription;
    for (int way = 0; way < 3; way++) for (uint32_t level = 0; level < MIN(levelCount, 2); level++) {
        id<MTLBuffer> out = readLevel(queue, p, texture, array, level, (uint32_t)slice, way);
        if (!out) return @"reading it back failed";
        const NSUInteger size = sizeAt(level);
        for (NSUInteger y = 0; y < size; y++) for (NSUInteger x = 0; x < size; x++) {
            const NSUInteger at = y * size + x;
            const BOOL sixteen = texture.pixelFormat == MTLPixelFormatDepth16Unorm && way == 2, inCorner = x < size / 2 && y < size / 4;
            const float got = sixteen ? ((uint16_t *)out.contents)[at] / 65535.f : ((float *)out.contents)[at];
            const float before = clearOnly || inCorner ? kCorner : kFirst;
            const float want = level ? (inCorner ? kCorner : kDeeper) : x < size / 2 ? MIN(before, kSecond) : before;
            if (fabsf(got - want) > 1e-4f)
                return [NSString stringWithFormat:@"%s drawn %s%s%s: level %u slice %lu read by %s: (%lu,%lu) is %.4f, want %.4f",
                        levelCount > 1 ? "level 0, 1 and 0 again" : "one level twice", kOrderNames[order], clearOnly ? ", only cleared at first" : "",
                        views ? ", through views" : "", level, slice, kWays[way], x, y, got, want];
        }
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s105-intel-depth-level-draws";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    Pipelines p = {0};
    MTLDepthStencilDescriptor *state = [MTLDepthStencilDescriptor new];
    state.depthCompareFunction = MTLCompareFunctionAlways, state.depthWriteEnabled = YES;
    p.writes = [dev newDepthStencilStateWithDescriptor:state];
    state.depthCompareFunction = MTLCompareFunctionLess;
    p.less = [dev newDepthStencilStateWithDescriptor:state];
    MTLRenderPipelineDescriptor *show = [MTLRenderPipelineDescriptor new];
    show.vertexFunction = [library newFunctionWithName:@"full"], show.fragmentFunction = [library newFunctionWithName:@"show"];
    show.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
    p.show = [dev newRenderPipelineStateWithDescriptor:show error:&error];
    p.copy = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"copy"] error:&error];
    if (!p.show || !p.copy) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    const Shape shapes[] = {{MTLTextureType2D, 1, "2D"}, {MTLTextureType2DArray, 3, "2D array"}, {MTLTextureTypeCube, 6, "cube"}};
    const MTLPixelFormat formats[] = {MTLPixelFormatDepth32Float, MTLPixelFormatDepth16Unorm};
    int checks = 0, sequences = 0;
    for (int f = 0; f < 2; f++) for (int s = 0; s < 3; s++) for (int down = 0; down < 2; down++) {
        MTLRenderPipelineDescriptor *draw = [MTLRenderPipelineDescriptor new];
        draw.vertexFunction = [library newFunctionWithName:@"full"], draw.depthAttachmentPixelFormat = formats[f];
        p.draw = [dev newRenderPipelineStateWithDescriptor:draw error:&error];
        if (!p.draw) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        MTLTextureDescriptor *d = [MTLTextureDescriptor new];
        d.textureType = shapes[s].type, d.pixelFormat = formats[f], d.width = d.height = kBase, d.mipmapLevelCount = kLevels;
        d.arrayLength = shapes[s].type == MTLTextureType2DArray ? shapes[s].slices : 1;
        d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> texture = [dev newTextureWithDescriptor:d];
        const NSUInteger slices = shapes[s].slices, count = kLevels * slices;
        id<MTLTexture> array = viewOf(texture, MTLTextureType2DArray, NSMakeRange(0, kLevels), NSMakeRange(0, slices));
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        for (NSUInteger i = 0; i < count; i++) {
            const NSUInteger n = down ? count - 1 - i : i;
            drawLevel(cb, p, texture, n / slices, n % slices);
        }
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.error) return FAIL(bug, "%s: %s", name, cb.error.localizedDescription.UTF8String);
        for (int way = 0; way < 3; way++) for (uint32_t i = 0; i < count; i++, checks++) {
            const uint32_t level = i / slices, slice = i % slices;
            id<MTLBuffer> out = readLevel(queue, p, texture, array, level, slice, way);
            if (!out) return FAIL(bug, "%s: reading by %s failed", name, kWays[way]);
            const NSUInteger size = sizeAt(level);
            for (NSUInteger y = 0; y < size; y++) for (NSUInteger x = 0; x < size; x++) {
                const NSUInteger at = y * size + x;
                const float got = f && way == 2 ? ((uint16_t *)out.contents)[at] / 65535.f : ((float *)out.contents)[at];
                const float want = x < size / 2 && y < size / 4 ? corner(level, slice) : outside(level, slice);
                if (fabsf(got - want) > 1e-4f)
                    return FAIL(bug, "%s: %s %s drawn %s, level %u slice %u read by %s: (%lu,%lu) is %.4f, want %.4f", name,
                                f ? "Depth16Unorm" : "Depth32Float", shapes[s].name, down ? "from the last level up" : "from level 0 down", level, slice,
                                kWays[way], x, y, got, want);
            }
        }
        d.mipmapLevelCount = down ? 1 : kLevels;
        for (NSUInteger i = 0; i < slices * kOrders * 4; i++, sequences++) {
            NSString *wrong = drawnAgain(queue, p, d, slices, i / 4 / kOrders, i / 4 % kOrders, i & 1, i & 2);
            if (wrong) return FAIL(bug, "%s: %s %s: %s", name, f ? "Depth16Unorm" : "Depth32Float", shapes[s].name, wrong.UTF8String);
        }
    }
    return PASS(bug, "%s: %d levels and slices hold what was drawn into them, also in %d sequences that return to level 0", name, checks, sequences);
}}
