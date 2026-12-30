// s108-intel-parallel-passes: the Haswell and Ivy Bridge drivers split a parallel render pass into a part that clears, the app's parts and a
// part that stores, and in between they neither store nor load. That lost depth clears in the HiZ, and all that LegacyMetalCompat keeps in
// temporaries for a pass. Fix: LegacyMetalCompat/IntelRenderPasses.m makes every part store and load. Checks: passes with 0 to 3 sub-encoders
// that clear, load or don't care, into depth, stencil and color (levels, slices, 3D planes, two attachments, all layers at once), with
// resolves, store actions given later and visibility counts. Each part keeps a command buffer until its pool drains, and a queue has only 64
// of them: hence the pools. Argument: GPU name.
#import "repro.h"

enum { kSize = 64, kStrip = 16, kSamples = 4, kLayers = 3 };  // the AMD driver only compresses depth from 33 texels on, unless changed
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Corner { float4 position [[position]]; uint layer [[render_target_array_index]]; };\n"
    "float4 corner(uint i) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.25, 1); }\n"
    "vertex float4 full(uint i [[vertex_id]]) { return corner(i); }\n"
    "vertex Corner layered(uint i [[vertex_id]], uint layer [[instance_id]]) { return { corner(i), layer }; }\n"
    "struct Colors { float4 first [[color(0)]]; float second [[color(2)]]; };\n"
    "fragment Colors both() { return { float4(0.75), 0.75 }; }\n"
    "fragment float4 one() { return float4(0.75); }\n"
    "fragment float depthOf(float4 p [[position]], depth2d_ms<float> t [[texture(0)]]) { return t.read(uint2(p.xy), 3); }\n";

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;
static int checks, wrong;
static NSString *firstWrong;
static void check(NSString *what, double got, double want) {
    checks++;
    if (fabs(got - want) <= 1.0 / 255 || wrong++) return;
    firstWrong = [NSString stringWithFormat:@"%@ is %.3f, want %.3f", what, got, want];
}

typedef struct { const char *name; MTLTextureType type; NSUInteger levels, level, slice; } Place;
static const Place kPlaces[] = {{"one level", MTLTextureType2D, 1, 0, 0}, {"level 0 of 3", MTLTextureType2D, 3, 0, 0}, {"level 1 of 3", MTLTextureType2D, 3, 1, 0},
                                {"slice 0 of 3", MTLTextureType2DArray, 1, 0, 0}, {"slice 2 of 3", MTLTextureType2DArray, 1, 0, 2}};
static const Place kPlane = {"level 1 plane 1 of a 3D texture", MTLTextureType3D, 2, 1, 1};

static id<MTLTexture> texture(MTLPixelFormat format, Place place, NSUInteger samples) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = samples > 1 ? MTLTextureType2DMultisample : place.type, d.pixelFormat = format, d.sampleCount = samples;
    d.width = d.height = kSize << place.level, d.mipmapLevelCount = place.levels;
    d.arrayLength = place.type == MTLTextureType2DArray ? kLayers : 1, d.depth = place.type == MTLTextureType3D ? 4 : 1;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:d];
}
static void attach(MTLRenderPassAttachmentDescriptor *attachment, id<MTLTexture> target, Place place, MTLLoadAction load) {
    attachment.texture = target, attachment.level = place.level, attachment.loadAction = load, attachment.storeAction = MTLStoreActionStore;
    if (place.type == MTLTextureType3D) attachment.depthPlane = place.slice; else attachment.slice = place.slice;
}
static id<MTLRenderPipelineState> pipeline(NSString *fragment, MTLRenderPassDescriptor *pass) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:pass.renderTargetArrayLength ? @"layered" : @"full"];
    d.fragmentFunction = fragment ? [library newFunctionWithName:fragment] : nil;
    d.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
    for (int i = 0; i < 3; i++) {
        d.colorAttachments[i].pixelFormat = pass.colorAttachments[i].texture.pixelFormat;
        if (pass.colorAttachments[i].texture) d.rasterSampleCount = pass.colorAttachments[i].texture.sampleCount;
    }
    d.depthAttachmentPixelFormat = pass.depthAttachment.texture.pixelFormat, d.stencilAttachmentPixelFormat = pass.stencilAttachment.texture.pixelFormat;
    if (pass.depthAttachment.texture) d.rasterSampleCount = pass.depthAttachment.texture.sampleCount;
    return [dev newRenderPipelineStateWithDescriptor:d error:nil];
}
static id<MTLDepthStencilState> writesAll(MTLRenderPassDescriptor *pass) {
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
    d.depthWriteEnabled = pass.depthAttachment.texture != nil, d.depthCompareFunction = MTLCompareFunctionAlways;
    if (pass.stencilAttachment.texture) {
        d.frontFaceStencil = [MTLStencilDescriptor new];
        d.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
        d.backFaceStencil = d.frontFaceStencil;
    }
    return [dev newDepthStencilStateWithDescriptor:d];
}
// Sub-encoder n draws the n-th strip of 8 columns, in all layers. `later`: work on the parallel encoder before it ends
static void runParallel(id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *pass, NSString *fragment, int parts, void (^later)(id<MTLParallelRenderCommandEncoder>)) {
    id<MTLParallelRenderCommandEncoder> parallel = [cb parallelRenderCommandEncoderWithDescriptor:pass];
    id<MTLRenderPipelineState> state = pipeline(fragment, pass);
    for (int part = 0; part < parts; part++) {
        id<MTLRenderCommandEncoder> encoder = [parallel renderCommandEncoder];
        [encoder setRenderPipelineState:state];
        if (pass.depthAttachment.texture || pass.stencilAttachment.texture) [encoder setDepthStencilState:writesAll(pass)];
        [encoder setStencilReferenceValue:191];  // 0.75 of 255
        if (pass.visibilityResultBuffer) [encoder setVisibilityResultMode:MTLVisibilityResultModeCounting offset:part * 8];
        [encoder setScissorRect:(MTLScissorRect){part * kStrip, 0, kStrip, kSize}];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:MAX(pass.renderTargetArrayLength, 1ul)];
        [encoder endEncoding];
    }
    if (later) later(parallel);
    [parallel endEncoding];
}

typedef enum { Red8, Number, Stencil } Kind;
static void (^readBack(id<MTLCommandBuffer> cb, id<MTLTexture> source, Place place, Kind kind))(NSString *what, int parts, double drawn, double rest) {
    id<MTLBuffer> out = [dev newBufferWithLength:kSize * kSize * 4 options:MTLResourceStorageModeShared];
    const NSUInteger row = kSize * (kind == Stencil ? 1 : 4);
    const BOOL combined = source.pixelFormat == MTLPixelFormatDepth32Float_Stencil8, volume = place.type == MTLTextureType3D;
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:source sourceSlice:volume ? 0 : place.slice sourceLevel:place.level sourceOrigin:MTLOriginMake(0, 0, volume ? place.slice : 0)
               sourceSize:MTLSizeMake(kSize, kSize, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * kSize
                  options:!combined ? MTLBlitOptionNone : kind == Stencil ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil];
    [blit endEncoding];
    return ^(NSString *what, int parts, double drawn, double rest) {
        double worstDrawn = drawn, worstRest = rest;
        for (int i = 0; i < kSize * kSize; i++) {
            const void *bytes = out.contents;
            const double got = kind == Number ? ((const float *)bytes)[i] : ((const uint8_t *)bytes)[kind == Red8 ? i * 4 : i] / 255.0;
            double *worst = i % kSize < parts * kStrip ? &worstDrawn : &worstRest, want = i % kSize < parts * kStrip ? drawn : rest;
            if (fabs(got - want) > fabs(*worst - want)) *worst = got;
        }
        if (parts) check([what stringByAppendingString:@", where it was drawn,"], worstDrawn, drawn);
        if (!isnan(rest)) check([what stringByAppendingString:@", where nothing was drawn,"], worstRest, rest);
    };
}
static BOOL finish(id<MTLCommandBuffer> cb) {
    [cb commit];
    [cb waitUntilCompleted];
    check([@"a command buffer's status, " stringByAppendingString:cb.error.localizedDescription ?: @"no error,"], cb.status, MTLCommandBufferStatusCompleted);
    return !cb.error;
}

static void depthAndStencil(MTLPixelFormat format, Place place, BOOL used, int parts) { @autoreleasepool {
    const BOOL hasDepth = format != MTLPixelFormatStencil8, hasStencil = format != MTLPixelFormatDepth32Float;
    id<MTLTexture> target = texture(format, place, 1);
    MTLRenderPassDescriptor *(^clearing)(double) = ^(double value) {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        if (hasDepth) attach(pass.depthAttachment, target, place, MTLLoadActionClear), pass.depthAttachment.clearDepth = value;
        if (hasStencil) attach(pass.stencilAttachment, target, place, MTLLoadActionClear), pass.stencilAttachment.clearStencil = value * 255;
        return pass;
    };
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    if (used) [[cb renderCommandEncoderWithDescriptor:clearing(1)] endEncoding];
    runParallel(cb, clearing(0.5), nil, parts, nil);
    NSString *what = [NSString stringWithFormat:@"%s %s, format %lu, %d parts:", used ? "used" : "new", place.name, (unsigned long)format, parts];
    void (^depth)(NSString *, int, double, double) = hasDepth ? readBack(cb, target, place, Number) : nil;
    void (^stencil)(NSString *, int, double, double) = hasStencil ? readBack(cb, target, place, Stencil) : nil;
    if (!finish(cb)) return;
    if (depth) depth([what stringByAppendingString:@" depth"], parts, 0.25, 0.5);
    if (stencil) stencil([what stringByAppendingString:@" stencil"], parts, 191 / 255.0, 127 / 255.0);
}}
static void colors(Place place, MTLLoadAction load, int parts) { @autoreleasepool {
    id<MTLTexture> first = texture(MTLPixelFormatRGBA8Unorm, place, 1), second = texture(MTLPixelFormatR32Float, place, 1);
    MTLRenderPassDescriptor *(^pass)(MTLLoadAction, double) = ^(MTLLoadAction action, double value) {
        MTLRenderPassDescriptor *made = [MTLRenderPassDescriptor renderPassDescriptor];
        attach(made.colorAttachments[0], first, place, action), attach(made.colorAttachments[2], second, place, action);
        made.colorAttachments[0].clearColor = made.colorAttachments[2].clearColor = MTLClearColorMake(value, value, value, value);
        return made;
    };
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    [[cb renderCommandEncoderWithDescriptor:pass(MTLLoadActionClear, 1)] endEncoding];
    runParallel(cb, pass(load, 0.5), @"both", parts, nil);
    void (^red)(NSString *, int, double, double) = readBack(cb, first, place, Red8), (^number)(NSString *, int, double, double) = readBack(cb, second, place, Number);
    if (!finish(cb)) return;
    NSString *what = [NSString stringWithFormat:@"%s, load action %lu, %d parts: color", place.name, (unsigned long)load, parts];
    const double rest = load == MTLLoadActionClear ? 0.5 : load == MTLLoadActionLoad ? 1 : NAN;
    red([what stringByAppendingString:@" 0"], parts, 0.75, rest);
    number([what stringByAppendingString:@" 2"], parts, 0.75, rest);
}}
static void resolves(Place place, MTLStoreAction action, BOOL later, int parts) { @autoreleasepool {
    id<MTLTexture> multisampled = texture(MTLPixelFormatRGBA8Unorm, kPlaces[0], kSamples), resolved = texture(MTLPixelFormatRGBA8Unorm, place, 1);
    id<MTLTexture> again = texture(MTLPixelFormatRGBA8Unorm, kPlaces[0], 1);
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassColorAttachmentDescriptor *color = pass.colorAttachments[0];
    attach(color, multisampled, kPlaces[0], MTLLoadActionClear);
    color.clearColor = MTLClearColorMake(0.5, 0.5, 0.5, 0.5);
    color.resolveTexture = resolved, color.resolveLevel = place.level, color.resolveSlice = place.slice;
    color.storeAction = later ? MTLStoreActionUnknown : action;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    runParallel(cb, pass, @"one", parts, !later ? nil : ^(id<MTLParallelRenderCommandEncoder> parallel) { [parallel setColorStoreAction:action atIndex:0]; });
    const BOOL stores = action == MTLStoreActionStoreAndMultisampleResolve;
    if (stores) {  // what it stored, resolved by a second pass
        color.loadAction = MTLLoadActionLoad, color.storeAction = MTLStoreActionMultisampleResolve;
        color.resolveTexture = again, color.resolveLevel = color.resolveSlice = 0;
        [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
    }
    void (^read)(NSString *, int, double, double) = readBack(cb, resolved, place, Red8), (^kept)(NSString *, int, double, double) = readBack(cb, again, kPlaces[0], Red8);
    if (!finish(cb)) return;
    NSString *what = [NSString stringWithFormat:@"%s, %d parts, store action %lu given %s:", place.name, parts, (unsigned long)action, later ? "later" : "at once"];
    read([what stringByAppendingString:@" the resolved color"], parts, 0.75, 0.5);
    if (stores) kept([what stringByAppendingString:@" the stored color"], parts, 0.75, 0.5);
}}
static void multisampledDepth(int parts) { @autoreleasepool {
    id<MTLTexture> depth = texture(MTLPixelFormatDepth32Float, kPlaces[0], kSamples), shown = texture(MTLPixelFormatR32Float, kPlaces[0], 1);
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor], *show = [MTLRenderPassDescriptor renderPassDescriptor];
    attach(pass.depthAttachment, depth, kPlaces[0], MTLLoadActionClear);
    pass.depthAttachment.clearDepth = 0.5;
    attach(show.colorAttachments[0], shown, kPlaces[0], MTLLoadActionDontCare);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    runParallel(cb, pass, nil, parts, nil);
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:show];
    [encoder setRenderPipelineState:pipeline(@"depthOf", show)];
    [encoder setFragmentTexture:depth atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    void (^read)(NSString *, int, double, double) = readBack(cb, shown, kPlaces[0], Number);
    if (finish(cb)) read([NSString stringWithFormat:@"%d parts: multisampled depth", parts], parts, 0.25, 0.5);
}}
static void layersAndCounts(int parts) { @autoreleasepool {
    const Place all = {"all layers", MTLTextureType2DArray, 1, 0, 0};
    id<MTLTexture> color = texture(MTLPixelFormatRGBA8Unorm, all, 1), depth = texture(MTLPixelFormatDepth32Float, all, 1);
    id<MTLBuffer> counts = [dev newBufferWithLength:4 * 8 options:MTLResourceStorageModeShared];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    attach(pass.colorAttachments[0], color, all, MTLLoadActionClear), attach(pass.depthAttachment, depth, all, MTLLoadActionClear);
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0.5, 0.5, 0.5), pass.depthAttachment.clearDepth = 0.5;
    pass.renderTargetArrayLength = kLayers, pass.visibilityResultBuffer = counts;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    runParallel(cb, pass, @"one", parts, nil);
    void (^read[kLayers][2])(NSString *, int, double, double);
    for (NSUInteger layer = 0; layer < kLayers; layer++) {
        const Place place = {"", MTLTextureType2DArray, 1, 0, layer};
        read[layer][0] = readBack(cb, color, place, Red8), read[layer][1] = readBack(cb, depth, place, Number);
    }
    if (!finish(cb)) return;
    for (int layer = 0; layer < kLayers; layer++) {
        read[layer][0]([NSString stringWithFormat:@"%d parts: color of layer %d of a layered pass", parts, layer], parts, 0.75, 0.5);
        read[layer][1]([NSString stringWithFormat:@"%d parts: depth of layer %d of a layered pass", parts, layer], parts, 0.25, 0.5);
    }
    for (int part = 0; part < parts; part++)
        check([NSString stringWithFormat:@"%d parts: the visibility count of part %d", parts, part], ((uint64_t *)counts.contents)[part], kStrip * kSize * kLayers);
}}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "s108-intel-parallel-passes";
        dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *error = nil;
        library = [dev newLibraryWithSource:kSource options:nil error:&error];
        if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        queue = [dev newCommandQueue];
        const MTLPixelFormat formats[] = {MTLPixelFormatDepth32Float, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatStencil8};
        for (int parts = 0; parts <= 3; parts++) @autoreleasepool {
            for (int p = 0; p < 5; p++) {
                for (int f = 0; f < 3; f++) depthAndStencil(formats[f], kPlaces[p], NO, parts), depthAndStencil(formats[f], kPlaces[p], YES, parts);
                for (int load = MTLLoadActionDontCare; load <= MTLLoadActionClear; load++) colors(kPlaces[p], load, parts);
                for (int later = 0; later < 2; later++)
                    resolves(kPlaces[p], MTLStoreActionMultisampleResolve, later, parts), resolves(kPlaces[p], MTLStoreActionStoreAndMultisampleResolve, later, parts);
            }
            for (int load = MTLLoadActionDontCare; load <= MTLLoadActionClear; load++) colors(kPlane, load, parts);
            multisampledDepth([dev.name hasSuffix:@"4000"] ? 0 : parts);  // Ivy Bridge: a known limit, not only of parallel passes
            layersAndCounts(parts);
        }
        if (wrong) return FAIL(bug, "%s: %d of %d checks wrong, first: %s", name, wrong, checks, firstWrong.UTF8String);
        return PASS(bug, "%s: parallel passes clear, load, draw, store, resolve and count right (%d checks)", name, checks);
    }
}
