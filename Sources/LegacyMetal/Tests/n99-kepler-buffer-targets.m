// n99-kepler-buffer-targets: Kepler can't draw into a texture on a buffer (stored in rows) in a pass that also has an ordinary color target (stored
// in tiles), depth or stencil: the draw ends in a GPU error, after which all GPU work of the process fails. Checks such passes with each load action
// and store action (also one set at the encoder's end), views, parallel encoders and two passes in a row; what the pass doesn't touch must stay. Fix:
// LegacyMetalCompat, item 105, LEGACY_METAL_KEPLER_LINEAR_TARGETS. Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kW = 40, kH = 24, kRow = 256, kOld = 0x33, kClear = 0x66 };  // color bytes: before the pass, and what it clears to; it draws 0xff into the left half
typedef enum { kBuffer, kView, kOrdinary, kNone } Kind;
static id<MTLDevice> device;
static id<MTLLibrary> library;

static id<MTLTexture> target(Kind kind, MTLPixelFormat format) {
    if (kind == kNone) return nil;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kW height:kH mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
    d.storageMode = MTLStorageModePrivate;
    if (kind == kOrdinary) return [device newTextureWithDescriptor:d];
    id<MTLTexture> texture = [[device newBufferWithLength:kRow * (kH + 1) options:MTLResourceStorageModePrivate] newTextureWithDescriptor:d offset:kRow bytesPerRow:kRow];
    return kind == kView ? [texture newTextureViewWithPixelFormat:format] : texture;
}
static MTLRenderPassDescriptor *passOver(id<MTLTexture> const colors[2], id<MTLTexture> depth, MTLLoadAction load, MTLStoreAction store) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    for (int i = 0; i < 2; i++) {
        pass.colorAttachments[i].texture = colors[i];
        pass.colorAttachments[i].loadAction = load;
        pass.colorAttachments[i].storeAction = store;
        pass.colorAttachments[i].clearColor = MTLClearColorMake(kClear / 255.0, kClear / 255.0, kClear / 255.0, kClear / 255.0);
    }
    const BOOL stencil = depth.pixelFormat == MTLPixelFormatStencil8;
    MTLRenderPassAttachmentDescriptor *z = stencil ? (id)pass.stencilAttachment : (id)pass.depthAttachment;
    if (depth) z.texture = depth, z.loadAction = MTLLoadActionClear, z.storeAction = MTLStoreActionDontCare;
    return pass;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *const bug = "n99-kepler-buffer-targets";
    device = reproDevice(argc, argv, "NVIDIA");
    if (!device) return SKIP(bug, "no such GPU");
    if (reproIsKeplerWithoutFixes(device)) return SKIP(bug, "%s: a GPU error without our fixes", device.name.UTF8String);
    NSError *error = nil;
    library = [device newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Two { float4 a [[color(0)]], b [[color(1)]]; }; struct One { float4 a [[color(0)]]; };\n"
        "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.5, 1); }\n"
        "fragment Two two() { return {float4(1), float4(1)}; }\nfragment One one() { return {float4(1)}; }\n" options:nil error:&error];
    if (!library) return FAIL(bug, "%s", error.localizedDescription.UTF8String);
    static const struct { Kind first, second; MTLPixelFormat depth; const char *name; } kPasses[] = {
        {kBuffer, kOrdinary, 0, "buffer + ordinary"}, {kOrdinary, kBuffer, 0, "ordinary + buffer"}, {kView, kOrdinary, 0, "view + ordinary"}, {kBuffer, kBuffer, 0, "two buffers"},
        {kBuffer, kNone, MTLPixelFormatDepth32Float, "buffer + depth"}, {kView, kNone, MTLPixelFormatDepth32Float, "view + depth"}, {kBuffer, kNone, MTLPixelFormatStencil8, "buffer + stencil"},
        {kBuffer, kBuffer, MTLPixelFormatDepth32Float, "two buffers + depth"}, {kBuffer, kNone, 0, "buffer alone"},
    };
    enum { kStored, kStoredLate, kDroppedLate, kStores };
    static const char *const kStoreNames[] = {"stored", "stored by the encoder", "dropped by the encoder"};
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (unsigned p = 0; p < sizeof kPasses / sizeof *kPasses; p++) for (int clears = 0; clears < 2; clears++) for (int store = 0; store < kStores; store++) for (int parallel = 0; parallel < 2; parallel++)
        for (int passes = 1; passes < 3; passes++) @autoreleasepool {
            const MTLPixelFormat color = MTLPixelFormatRGBA8Unorm, depthFormat = kPasses[p].depth;
            id<MTLCommandQueue> queue = [device newCommandQueue];
            id<MTLTexture> colors[2] = {target(kPasses[p].first, color), target(kPasses[p].second, color)}, depth = depthFormat ? target(kOrdinary, depthFormat) : nil;
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [library newFunctionWithName:@"full"], d.fragmentFunction = [library newFunctionWithName:colors[1] ? @"two" : @"one"];
            d.colorAttachments[0].pixelFormat = color;
            if (colors[1]) d.colorAttachments[1].pixelFormat = color;
            if (depthFormat == MTLPixelFormatStencil8) d.stencilAttachmentPixelFormat = depthFormat;
            else d.depthAttachmentPixelFormat = depthFormat;
            id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:d error:&error];
            if (!pipeline) return FAIL(bug, "%s", error.localizedDescription.UTF8String);
            id<MTLBuffer> old = [device newBufferWithLength:kRow * kH options:MTLResourceStorageModeShared], found[2] = {nil, nil};
            memset(old.contents, kOld, old.length);
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            for (int i = 0; i < 2 && colors[i]; i++)
                [blit copyFromBuffer:old sourceOffset:0 sourceBytesPerRow:kRow sourceBytesPerImage:kRow * kH sourceSize:MTLSizeMake(kW, kH, 1) toTexture:colors[i] destinationSlice:0
                    destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            for (int n = 0; n < passes; n++) {  // the first draws the left half's upper part, the second the lower one
                MTLRenderPassDescriptor *pass = passOver(colors, depth, clears && !n ? MTLLoadActionClear : MTLLoadActionLoad, store == kStored ? MTLStoreActionStore : MTLStoreActionUnknown);
                id<MTLParallelRenderCommandEncoder> whole = parallel ? [commands parallelRenderCommandEncoderWithDescriptor:pass] : nil;
                id<MTLRenderCommandEncoder> encoder = parallel ? [whole renderCommandEncoder] : [commands renderCommandEncoderWithDescriptor:pass];
                [encoder setRenderPipelineState:pipeline];
                [encoder setScissorRect:(MTLScissorRect){0, n * kH / 2, kW / 2, kH / 2}];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                if (parallel) [encoder endEncoding];
                for (int i = 0; i < 2 && colors[i] && store != kStored; i++)
                    [parallel ? (id)whole : (id)encoder setColorStoreAction:store == kStoredLate ? MTLStoreActionStore : MTLStoreActionDontCare atIndex:i];
                [parallel ? (id)whole : (id)encoder endEncoding];
            }
            blit = [commands blitCommandEncoder];
            for (int i = 0; i < 2 && colors[i]; i++) {
                found[i] = [device newBufferWithLength:kRow * kH options:MTLResourceStorageModeShared];
                [blit copyFromTexture:colors[i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kW, kH, 1) toBuffer:found[i] destinationOffset:0
                    destinationBytesPerRow:kRow destinationBytesPerImage:kRow * kH];
            }
            [blit endEncoding];
            [commands commit];
            [commands waitUntilCompleted];
            NSString *fault = commands.error.localizedDescription;
            for (int i = 0; i < 2 && colors[i] && !fault && store != kDroppedLate; i++)  // a dropped target may hold anything, but must not cost the GPU
                for (int y = 0; y < kH && !fault; y++) for (int x = 0; x < kW * 4 && !fault; x++) {
                    const uint8_t want = x < kW * 2 && y < passes * kH / 2 ? 0xff : clears ? kClear : kOld, got = ((const uint8_t *)found[i].contents)[y * kRow + x];
                    if (got != want) fault = [NSString stringWithFormat:@"target %d, %d,%d: %02x instead of %02x", i, x / 4, y, got, want];
                }
            checks++;
            if (!fault) continue;
            fault = [NSString stringWithFormat:@"%s, %s, %s, %d %s: %@", kPasses[p].name, clears ? "cleared" : "loaded", kStoreNames[store], passes, parallel ? "parallel" : "in order", fault];
            if (!failures++) first = fault;
            if (getenv("SHOW")) printf("%s\n", fault.UTF8String);
        }
    if (failures) return FAIL(bug, "%s: %d of %d passes wrong, e.g. %s", device.name.UTF8String, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d passes with a target on a buffer", device.name.UTF8String, checks);
}}
