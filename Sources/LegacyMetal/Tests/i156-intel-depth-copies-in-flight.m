// i156-intel-depth-copies-in-flight: depth copied into textures by several command buffers in flight at once must be there for the depth test, every texel.
// On Haswell and Ivy Bridge a pass writes copied depth again out of a buffer in between, and those buffers are used again (IntelDepthCopies.m): one that goes
// to the next copy too early, or is taken for a bigger copy, would show another copy's depth.
// Checks: 24 command buffers on 2 queues, each with 3 copies of other sizes and places, and 3 with 24 in one encoder; from a buffer and from a texture,
// Depth32Float and Depth16Unorm.
// Argument: GPU name.
#import "repro.h"

enum { kCommandBuffers = 24, kCopies = 3, kSide = 512, kTexels = kSide * kSide };
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "struct Region { uint x, y, width, height, seed; };\n"
     "vertex float4 v(uint i [[vertex_id]]) { return float4(float2((i << 1) & 2, i & 2) * 2 - 1, 0, 1); }\n"
     "struct Out { float4 color [[color(0)]]; float depth [[depth(any)]]; };\n"
     "fragment Out f(float4 at [[position]], constant Region &r [[buffer(0)]], constant float &steps [[buffer(1)]]) {\n"
     "    uint2 p = uint2(at.xy);\n"
     "    bool isInside = p.x >= r.x && p.y >= r.y && p.x < r.x + r.width && p.y < r.y + r.height;\n"
     "    return { 1, isInside ? float((p.x * 7 + p.y * 131 + r.seed * 977) & 65535) / steps : 1.0f };\n"
     "}\n";
typedef struct { uint32_t x, y, width, height, seed; } Region;
static float steps(MTLPixelFormat format) { return format == MTLPixelFormatDepth16Unorm ? 65535 : 65536; }
static uint32_t valueAt(Region r, uint32_t x, uint32_t y) { return (x * 7 + y * 131 + r.seed * 977) & 65535; }

static id<MTLTexture> target(id<MTLDevice> dev, MTLPixelFormat format) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}
static id<MTLRenderCommandEncoder> passOn(id<MTLCommandBuffer> cb, id<MTLTexture> color, id<MTLTexture> depth, BOOL clears) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = color;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.depthAttachment.texture = depth;
    pass.depthAttachment.clearDepth = 1;
    pass.depthAttachment.loadAction = clears ? MTLLoadActionClear : MTLLoadActionLoad;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    return [cb renderCommandEncoderWithDescriptor:pass];
}
static Region regionFor(int n) {  // from 1 x 1 to the whole texture
    const uint32_t sides[] = {512, 64, 200, 1, 384, 17, 128, 333};
    Region r = {0, 0, sides[n % 8], sides[(n * 3 + 1) % 8], (uint32_t)n + 1};
    r.x = (uint32_t)n * 37 % (kSide - r.width + 1);
    r.y = (uint32_t)n * 53 % (kSide - r.height + 1);
    return r;
}

typedef struct { id<MTLTexture> depth, first, color; id<MTLBuffer> from, result; Region region; } Copy;
static NSUInteger texelBytes(MTLPixelFormat format) { return format == MTLPixelFormatDepth16Unorm ? 2 : 4; }
static NSUInteger rowBytes(Copy *c) { return (c->region.width * texelBytes(c->depth.pixelFormat) + 255) & ~255ul; }

// Textures cleared to 1, and a buffer with the region's depth
static Copy prepare(id<MTLCommandBuffer> cb, MTLPixelFormat format, BOOL fromTexture, int number) {
    id<MTLDevice> dev = cb.device;
    Copy c = {.depth = target(dev, format), .color = target(dev, MTLPixelFormatR8Unorm), .region = regionFor(number)};
    [passOn(cb, c.color, c.depth, YES) endEncoding];
    c.first = fromTexture ? target(dev, format) : c.depth;
    if (fromTexture) [passOn(cb, c.color, c.first, YES) endEncoding];
    c.from = [dev newBufferWithLength:rowBytes(&c) * c.region.height options:MTLResourceStorageModeShared];
    for (uint32_t y = 0; y < c.region.height; y++)
        for (uint32_t x = 0; x < c.region.width; x++) {
            const uint32_t value = valueAt(c.region, x + c.region.x, y + c.region.y);
            char *texel = (char *)c.from.contents + y * rowBytes(&c) + x * texelBytes(format);
            if (format == MTLPixelFormatDepth16Unorm) *(uint16_t *)texel = (uint16_t)value;
            else *(float *)texel = value / steps(format);
        }
    return c;
}
static void copyFromBuffer(id<MTLBlitCommandEncoder> blit, Copy *c) {
    const MTLSize size = MTLSizeMake(c->region.width, c->region.height, 1);
    [blit copyFromBuffer:c->from sourceOffset:0 sourceBytesPerRow:rowBytes(c) sourceBytesPerImage:rowBytes(c) * size.height sourceSize:size
               toTexture:c->first destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(c->region.x, c->region.y, 0)];
}
static void copyFromTexture(id<MTLBlitCommandEncoder> blit, Copy *c) {
    const MTLOrigin at = MTLOriginMake(c->region.x, c->region.y, 0);
    if (c->first == c->depth) return;
    [blit copyFromTexture:c->first sourceSlice:0 sourceLevel:0 sourceOrigin:at sourceSize:MTLSizeMake(c->region.width, c->region.height, 1)
                toTexture:c->depth destinationSlice:0 destinationLevel:0 destinationOrigin:at];
}
static void testDepth(id<MTLCommandBuffer> cb, id<MTLRenderPipelineState> pipeline, id<MTLDepthStencilState> isEqual, Copy *c) {
    id<MTLRenderCommandEncoder> check = passOn(cb, c->color, c->depth, NO);
    const float most = steps(c->depth.pixelFormat);
    [check setRenderPipelineState:pipeline];
    [check setDepthStencilState:isEqual];
    [check setFragmentBytes:&c->region length:sizeof c->region atIndex:0];
    [check setFragmentBytes:&most length:sizeof most atIndex:1];
    [check drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [check endEncoding];
    c->result = [cb.device newBufferWithLength:kTexels options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> out = [cb blitCommandEncoder];
    [out copyFromTexture:c->color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
                toBuffer:c->result destinationOffset:0 destinationBytesPerRow:kSide destinationBytesPerImage:kTexels];
    [out endEncoding];
}

static int largerFirst(const void *a, const void *b) {
    const Region first = regionFor(*(const int *)a), second = regionFor(*(const int *)b);
    return (int)(second.width * second.height) - (int)(first.width * first.height);
}
// How many texels the depth test found wrong. inOneEncoder: a command buffer's copies follow each other directly, the largest first, those between
// textures after all those from buffers.
static long wrongTexels(id<MTLRenderPipelineState> pipeline, MTLPixelFormat format, BOOL fromTexture, BOOL inOneEncoder, int *firstWrong) {
    id<MTLDevice> dev = pipeline.device;
    id<MTLCommandQueue> queues[] = {[dev newCommandQueue], [dev newCommandQueue]};
    MTLDepthStencilDescriptor *equal = [MTLDepthStencilDescriptor new];
    equal.depthCompareFunction = MTLCompareFunctionEqual;
    id<MTLDepthStencilState> isEqual = [dev newDepthStencilStateWithDescriptor:equal];
    const int commandBuffers = inOneEncoder ? kCopies : kCommandBuffers, copies = kCommandBuffers * kCopies / commandBuffers;
    NSMutableArray<id<MTLBuffer>> *results = [NSMutableArray array];
    NSMutableArray<id<MTLCommandBuffer>> *committed = [NSMutableArray array];
    for (int n = 0; n < commandBuffers; n++) @autoreleasepool {
        id<MTLCommandBuffer> cb = [queues[n & 1] commandBuffer];
        Copy all[kCommandBuffers];
        int numbers[kCommandBuffers];
        for (int k = 0; k < copies; k++) numbers[k] = n * copies + k;
        if (inOneEncoder) qsort(numbers, copies, sizeof *numbers, largerFirst);
        for (int k = 0; k < copies; k++) all[k] = prepare(cb, format, fromTexture, numbers[k]);
        for (int k = 0; k < copies; k += inOneEncoder ? copies : 1) {
            const int end = inOneEncoder ? copies : k + 1;
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            for (int i = k; i < end; i++) copyFromBuffer(blit, &all[i]);
            for (int i = k; i < end; i++) copyFromTexture(blit, &all[i]);
            [blit endEncoding];
            for (int i = k; i < end; i++) testDepth(cb, pipeline, isEqual, &all[i]);
        }
        for (int k = 0; k < copies; k++) [results addObject:all[k].result];
        [cb commit];
        [committed addObject:cb];
    }
    for (id<MTLCommandBuffer> cb in committed) {
        [cb waitUntilCompleted];
        if (cb.error) return -1;
    }
    long wrong = 0;
    for (NSUInteger n = 0; n < results.count; n++) {
        const uint8_t *found = results[n].contents;
        long here = 0;
        for (int i = 0; i < kTexels; i++) here += found[i] != 255;
        if (here && !wrong) *firstWrong = (int)n;
        wrong += here;
    }
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i156-intel-depth-copies-in-flight";
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *error = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:nil error:&error];
        if (!lib) return FAIL(bug, "%s: compile: %s", name, error.localizedDescription.UTF8String);
        const MTLPixelFormat formats[] = {MTLPixelFormatDepth32Float, MTLPixelFormatDepth16Unorm};
        for (int way = 0; way < 8; way++) {
            const MTLPixelFormat format = formats[way & 1];
            const BOOL fromTexture = way & 2, inOneEncoder = way & 4;
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [lib newFunctionWithName:@"v"];
            d.fragmentFunction = [lib newFunctionWithName:@"f"];
            d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
            d.depthAttachmentPixelFormat = format;
            id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:d error:&error];
            if (!pipeline) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);
            int first = 0;
            const long wrong = wrongTexels(pipeline, format, fromTexture, inOneEncoder, &first);
            const char *what = way & 1 ? "Depth16Unorm" : "Depth32Float", *source = fromTexture ? "another texture" : "a buffer",
                       *where = inOneEncoder ? ", many in an encoder" : "";
            if (wrong < 0) return FAIL(bug, "%s: %s from %s%s: a command buffer failed", name, what, source, where);
            if (wrong) return FAIL(bug, "%s: %s from %s%s: the depth test finds %ld texels wrong, first in copy %d", name, what, source, where, wrong, first);
        }
        return PASS(bug, "%s: the depth test sees every texel of %d copies, in %d command buffers at once or many in an encoder", name, 8 * kCommandBuffers * kCopies, kCommandBuffers);
    }
}
