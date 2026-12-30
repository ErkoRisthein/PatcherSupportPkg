// s107-intel-depth-encoding-order: command buffers may be encoded in another order than they run, for example on several threads. Ivy Bridge's
// driver prepares a depth texture's HiZ in the first pass that is encoded on it: what passes that run before that one had drawn was lost. And
// LegacyMetalCompat wrote a mipmapped texture's HiZ out where a level above 0 was first used (s105), over newer drawings. Fix:
// LegacyMetalCompat/IntelTextures.m runs both at once, ahead of all that isn't committed yet. Checks: 2D, array and cube textures with one and
// three levels, new ones and ones that hold a picture, drawn by three command buffers, a fourth using level 1, encoded in three orders; read
// by a fragment function, since a copy writes the HiZ out. Argument: GPU name.
#import "repro.h"

enum { kSize = 32, kTimes = 8, kDrawers = 3, kDeeper = kDrawers, kBuffers };
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 full(uint i [[vertex_id]], constant float &z [[buffer(0)]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, z, 1); }\n"
    "fragment float show(float4 p [[position]], depth2d_array<float> t [[texture(0)]]) { return t.read(uint2(p.xy) % 32, uint(p.x) / 32); }\n";
// Others for each texture, whose memory may still hold the last one. Of 64ths: finer depths are cleared without the HiZ
typedef struct { float old, cleared, drawn; } Depths;
typedef struct { MTLTextureType type; NSUInteger slices; const char *name; } Shape;
typedef struct { id<MTLRenderPipelineState> draw, show; id<MTLDepthStencilState> less; } States;
static const int kOrders[][kBuffers] = {{0, 1, 2, kDeeper}, {2, 1, 0, kDeeper}, {kDeeper, 0, 1, 2}};
static const char *const kOrderNames[] = {"in the order they run", "last drawing first", "level 1 first"};

static void drawTriangle(id<MTLRenderCommandEncoder> encoder, float depth) {
    [encoder setVertexBytes:&depth length:sizeof depth atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
static id<MTLRenderCommandEncoder> clearing(id<MTLCommandBuffer> cb, id<MTLTexture> texture, NSUInteger level, NSUInteger slice, float depth) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = texture, pass.depthAttachment.level = level, pass.depthAttachment.slice = slice;
    pass.depthAttachment.loadAction = MTLLoadActionClear, pass.depthAttachment.clearDepth = depth;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    return [cb renderCommandEncoderWithDescriptor:pass];
}
// Level 0 of all slices, side by side
static id<MTLBuffer> readSlices(id<MTLCommandBuffer> cb, States states, id<MTLTexture> texture, NSUInteger slices) {
    const NSUInteger width = kSize * slices;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:width height:kSize mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    id<MTLTexture> target = pass.colorAttachments[0].texture = [cb.device newTextureWithDescriptor:d];
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:states.show];
    [encoder setFragmentTexture:[texture newTextureViewWithPixelFormat:texture.pixelFormat
                                                           textureType:MTLTextureType2DArray
                                                                levels:NSMakeRange(0, 1)
                                                                slices:NSMakeRange(0, slices)]
                        atIndex:0];
    drawTriangle(encoder, 0);
    id<MTLBuffer> out = [cb.device newBufferWithLength:width * kSize * 4 options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(width, kSize, 1)
                 toBuffer:out destinationOffset:0 destinationBytesPerRow:width * 4 destinationBytesPerImage:width * kSize * 4];
    [blit endEncoding];
    return out;
}
static NSString *drawnIn(const int order[kBuffers], id<MTLCommandQueue> queue, States states, id<MTLTexture> texture, NSUInteger slices, BOOL used,
                         Depths depths) {
    if (used) {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        for (NSUInteger slice = 0; slice < slices; slice++) [clearing(cb, texture, 0, slice, depths.old) endEncoding];
        [cb commit];
    }
    NSMutableArray<id<MTLCommandBuffer>> *buffers = [NSMutableArray array];
    for (int i = 0; i < kBuffers; i++) [buffers addObject:[queue commandBuffer]];
    for (int i = 0; i < kBuffers; i++) {
        const int n = order[i];
        if (n == kDeeper && texture.mipmapLevelCount > 1) [clearing(buffers[n], texture, 1, 0, 0.5) endEncoding];
        for (NSUInteger slice = n; n < kDrawers && slice < slices; slice += kDrawers) {
            id<MTLRenderCommandEncoder> encoder = clearing(buffers[n], texture, 0, slice, depths.cleared);
            [encoder setRenderPipelineState:states.draw];
            [encoder setDepthStencilState:states.less];
            [encoder setScissorRect:(MTLScissorRect){0, 0, kSize / 2, kSize}];
            drawTriangle(encoder, depths.drawn);
        }
    }
    [buffers addObject:[queue commandBuffer]];
    id<MTLBuffer> out = readSlices(buffers.lastObject, states, texture, slices);
    for (id<MTLCommandBuffer> cb in buffers) [cb commit];
    [buffers.lastObject waitUntilCompleted];
    if (buffers.lastObject.error) return buffers.lastObject.error.localizedDescription;
    for (NSUInteger i = 0; i < slices * kSize * kSize; i++) {
        const NSUInteger x = i % (slices * kSize), y = i / (slices * kSize);
        const float got = ((float *)out.contents)[i], want = x % kSize < kSize / 2 ? depths.drawn : depths.cleared;
        if (fabsf(got - want) > 1e-4f)
            return [NSString stringWithFormat:@"slice %lu (%lu,%lu) is %.4f, want %.4f", x / kSize, x % kSize, y, got, want];
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s107-intel-depth-encoding-order";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    States states = {0};
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [library newFunctionWithName:@"full"], p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    states.draw = [dev newRenderPipelineStateWithDescriptor:p error:&error];
    p.fragmentFunction = [library newFunctionWithName:@"show"], p.depthAttachmentPixelFormat = MTLPixelFormatInvalid;
    p.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
    states.show = [dev newRenderPipelineStateWithDescriptor:p error:&error];
    if (!states.draw || !states.show) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    MTLDepthStencilDescriptor *less = [MTLDepthStencilDescriptor new];
    less.depthCompareFunction = MTLCompareFunctionLess, less.depthWriteEnabled = YES;
    states.less = [dev newDepthStencilStateWithDescriptor:less];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    const Shape shapes[] = {{MTLTextureType2D, 1, "2D"}, {MTLTextureType2DArray, 6, "2D array"}, {MTLTextureTypeCube, 6, "cube"}};
    int count = 0, bad = 0;
    NSString *first = nil;
    for (int s = 0; s < 3; s++) for (int levels = 1; levels <= 3; levels += 2) for (int used = 0; used < 2; used++) for (int o = 0; o < 3; o++) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor new];
        d.textureType = shapes[s].type, d.pixelFormat = MTLPixelFormatDepth32Float, d.width = d.height = kSize, d.mipmapLevelCount = levels;
        d.arrayLength = shapes[s].type == MTLTextureType2DArray ? shapes[s].slices : 1;
        d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        for (int time = 0; time < kTimes; time++, count++) @autoreleasepool {
            const Depths depths = {(50 + count % 13) / 64.f, (30 + count % 17) / 64.f, (4 + count % 23) / 64.f};
            NSString *wrong = drawnIn(kOrders[o], queue, states, [dev newTextureWithDescriptor:d], shapes[s].slices, used, depths);
            if (wrong && !bad++)
                first = [NSString stringWithFormat:@"%s %s with %d level(s), encoded %s: %@", used ? "used" : "new", shapes[s].name, levels,
                                                   kOrderNames[o], wrong];
        }
    }
    if (bad) return FAIL(bug, "%s: %d of %d depth textures are wrong, first a %s", name, bad, count, first.UTF8String);
    return PASS(bug, "%s: %d depth textures hold what was drawn, in whatever order it was encoded", name, count);
}}
