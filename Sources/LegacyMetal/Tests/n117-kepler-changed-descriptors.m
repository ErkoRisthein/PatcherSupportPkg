// n117-kepler-changed-descriptors: some passes need a fix on Kepler (a resolve into a level: item 55, depth with layers: 90, counts: 59, a target in rows
// next to one in tiles: 105). LegacyMetalCompat looks at a pass once for all of them, and an app may change its descriptor and use it again.
// Checks: one descriptor for all passes of a command buffer, changed from each of these kinds, or an ordinary pass, to each other one, with ordinary and
// parallel encoders. The target in rows comes last, when the others were right: a draw with it ends in a GPU error without the fix.
// Argument: GPU name (default: NVIDIA).
#import "repro.h"

static const char *const kBug = "n117-kepler-changed-descriptors";
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 whole(uint i [[vertex_id]], constant float &depth [[buffer(0)]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, depth, 1); }\n"
    "fragment float4 five() { return 5; }\n"
    "fragment float4 samples(uint i [[sample_id]]) { return i; }\n"  // 1.5 on average
    "struct Two { float4 a [[color(0)]], b [[color(1)]]; };\n"
    "fragment Two both() { return {3, 4}; }\n";
enum { kSide = 64, kTexelBytes = 8, kRowBytes = 512, kBytes = kRowBytes * kSide };
typedef enum { kPlain, kResolveLevel, kResolveWhole, kDepthLayers, kCounts, kRows, kKinds } Kind;
static const char *const kNames[] = {"an ordinary pass", "a resolve into level 1", "a resolve into a whole texture", "depth with layers", "counts", "a target in rows"};
typedef struct { __unsafe_unretained id<MTLBuffer> color, second, counts; } Found;

static id<MTLDevice> device;
static id<MTLRenderPipelineState> flat, sampled, withDepth, two;
static id<MTLDepthStencilState> less;
static NSMutableArray *kept;  // until the round is done

static id<MTLRenderPipelineState> pipeline(id<MTLLibrary> library, NSString *fragment, int samples, BOOL hasDepth, int targets) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"whole"], d.fragmentFunction = [library newFunctionWithName:fragment];
    for (int i = 0; i < targets; i++) d.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA16Float;
    if (hasDepth) d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    d.rasterSampleCount = samples;
    return [device newRenderPipelineStateWithDescriptor:d error:nil];
}
static id<MTLTexture> texture(MTLTextureType type, MTLPixelFormat format, int side, int levels, int count) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = type, d.pixelFormat = format, d.width = d.height = side, d.mipmapLevelCount = levels;
    if (type == MTLTextureType2DMultisample) d.sampleCount = count;
    else d.arrayLength = count;
    d.usage = MTLTextureUsageRenderTarget | (type == MTLTextureType2DArray ? MTLTextureUsagePixelFormatView : 0), d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> made = [device newTextureWithDescriptor:d];
    [kept addObject:made];
    return made;
}
static id<MTLBuffer> buffer(NSUInteger bytes) {
    id<MTLBuffer> made = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    [kept addObject:made];
    return made;
}
static void draws(id<MTLCommandBuffer> commands, MTLRenderPassDescriptor *d, BOOL isParallel, id<MTLRenderPipelineState> with, float depth, int count, BOOL isCounted) {
    id<MTLParallelRenderCommandEncoder> all = isParallel ? [commands parallelRenderCommandEncoderWithDescriptor:d] : nil;
    id<MTLRenderCommandEncoder> encoder = isParallel ? [all renderCommandEncoder] : [commands renderCommandEncoderWithDescriptor:d];
    [encoder setRenderPipelineState:with];
    if (with == withDepth) [encoder setDepthStencilState:less];
    if (isCounted) [encoder setVisibilityResultMode:MTLVisibilityResultModeCounting offset:8];
    [encoder setVertexBytes:&depth length:sizeof depth atIndex:0];
    for (int i = 0; i < count; i++) [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    [all endEncoding];
}
static id<MTLBuffer> copyOf(id<MTLCommandBuffer> commands, id<MTLTexture> texture, int level) {
    id<MTLBuffer> found = buffer(kBytes);
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
                 toBuffer:found destinationOffset:0 destinationBytesPerRow:kRowBytes destinationBytesPerImage:kBytes];
    [blit endEncoding];
    return found;
}
// Sets what this kind of pass needs in the descriptor, and removes what the one before it left there.
static Found encode(id<MTLCommandBuffer> commands, MTLRenderPassDescriptor *d, Kind kind, BOOL isParallel) {
    const BOOL resolves = kind == kResolveLevel || kind == kResolveWhole;
    MTLRenderPassColorAttachmentDescriptor *color = d.colorAttachments[0], *second = d.colorAttachments[1];
    id<MTLTexture> target = texture(resolves ? MTLTextureType2DMultisample : MTLTextureType2D, MTLPixelFormatRGBA16Float, kSide, 1, resolves ? 4 : 1), checked = target;
    Found found = {nil, nil, nil};
    color.texture = target, color.loadAction = MTLLoadActionClear, color.clearColor = MTLClearColorMake(9, 9, 9, 9);
    color.storeAction = resolves ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
    if (resolves) checked = texture(MTLTextureType2D, MTLPixelFormatRGBA16Float, kind == kResolveLevel ? 2 * kSide : kSide, kind == kResolveLevel ? 2 : 1, 1);
    color.resolveTexture = resolves ? checked : nil, color.resolveLevel = kind == kResolveLevel;
    second.texture = nil, d.depthAttachment.texture = nil, d.visibilityResultBuffer = nil;
    switch (kind) {
        case kDepthLayers: {  // layer 0 has 0.25 and layer 1, through a view, has 0.75; 0.5 is in front of the second one only
            id<MTLTexture> layers = texture(MTLTextureType2DArray, MTLPixelFormatDepth32Float, kSide, 1, 2);
            id<MTLTexture> layer = [layers newTextureViewWithPixelFormat:layers.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(0, 1) slices:NSMakeRange(1, 1)];
            [kept addObject:layer];
            d.depthAttachment.storeAction = MTLStoreActionStore, d.depthAttachment.clearDepth = 1;
            for (int i = 0; i < 4; i++) {
                d.depthAttachment.texture = i & 1 ? layer : layers, d.depthAttachment.loadAction = i < 2 ? MTLLoadActionClear : MTLLoadActionLoad;
                if (i == 3) color.texture = checked = texture(MTLTextureType2D, MTLPixelFormatRGBA16Float, kSide, 1, 1);
                draws(commands, d, isParallel, withDepth, i < 2 ? 0.25f + 0.5f * i : 0.5f, 1, NO);
            }
            found.second = copyOf(commands, target, 0);  // the first layer's
            break;
        }
        case kCounts:
            d.visibilityResultBuffer = found.counts = buffer(16);
            draws(commands, d, isParallel, flat, 0.5f, 3, YES);
            break;
        case kRows: {
            id<MTLBuffer> rows = buffer(kBytes);
            MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:kSide height:kSide mipmapped:NO];
            t.usage = MTLTextureUsageRenderTarget, t.storageMode = rows.storageMode;
            id<MTLTexture> linear = [rows newTextureWithDescriptor:t offset:0 bytesPerRow:kRowBytes];
            [kept addObject:linear];
            second.texture = linear, second.loadAction = MTLLoadActionClear, second.storeAction = MTLStoreActionStore;
            draws(commands, d, isParallel, two, 0.5f, 1, NO);
            found.second = copyOf(commands, linear, 0);
            break;
        }
        default: draws(commands, d, isParallel, resolves ? sampled : flat, 0.5f, 1, NO);
    }
    found.color = copyOf(commands, checked, kind == kResolveLevel);
    return found;
}
static BOOL isAll(id<MTLBuffer> found, float want, float *got) {
    for (int y = 0; y < kSide; y++) for (int x = 0; x < kSide; x++)
        if ((*got = *(const __fp16 *)((const char *)found.contents + y * kRowBytes + x * kTexelBytes)) != want) return NO;
    return YES;
}

int main(int argc, char **argv) { @autoreleasepool {
    device = reproDevice(argc, argv, "NVIDIA");
    if (!device) return SKIP(kBug, "no such GPU");
    const char *gpu = device.name.UTF8String;
    if (reproIsKeplerWithoutFixes(device)) return SKIP(kBug, "%s: a GPU error without our fixes", gpu);
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(kBug, "%s: %s", gpu, error.localizedDescription.UTF8String);
    flat = pipeline(library, @"five", 1, NO, 1), sampled = pipeline(library, @"samples", 4, NO, 1), withDepth = pipeline(library, @"five", 1, YES, 1), two = pipeline(library, @"both", 1, NO, 2);
    if (!flat || !sampled || !withDepth || !two) return FAIL(kBug, "%s: no pipeline", gpu);
    MTLDepthStencilDescriptor *z = [MTLDepthStencilDescriptor new];
    z.depthCompareFunction = MTLCompareFunctionLess, z.depthWriteEnabled = YES;
    less = [device newDepthStencilStateWithDescriptor:z];
    id<MTLCommandQueue> queue = [device newCommandQueue];
    static const float kColors[kKinds] = {5, 1.5f, 1.5f, 5, 5, 3};
    int checked = 0;
    for (int kinds = kRows; kinds <= kKinds; kinds++) for (int isParallel = 0; isParallel < 2; isParallel++) for (int first = 0; first < kinds; first++) @autoreleasepool {
        if (kinds == kKinds && first != kRows) continue;
        // first, 0, first, 1, first, 2...: the same descriptor, on one command buffer
        kept = [NSMutableArray array];
        MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        Found found[2 * kKinds];
        for (int i = 0; i < 2 * kinds; i++) found[i] = encode(commands, d, i & 1 ? i / 2 : first, isParallel);
        if (!reproRun(commands)) return FAIL(kBug, "%s: %s: %s", gpu, kNames[first], commands.error.localizedDescription.UTF8String);
        for (int i = 0; i < 2 * kinds; i++, checked++) {
            const Kind kind = i & 1 ? i / 2 : first, before = i ? (i & 1 ? first : i / 2 - 1) : first;
            const char *const how = isParallel ? "parallel encoders" : "ordinary encoders";
            float got = 0;
            if (!isAll(found[i].color, kColors[kind], &got)) return FAIL(kBug, "%s: %s, %s after %s: a pixel is %g, not %g", gpu, how, kNames[kind], kNames[before], got, kColors[kind]);
            if (found[i].second && !isAll(found[i].second, kind == kRows ? 4 : 9, &got)) return FAIL(kBug, "%s: %s, %s after %s: a pixel of the %s is %g", gpu, how, kNames[kind], kNames[before],
                                                                                                     kind == kRows ? "target in rows" : "first layer's picture", got);
            const uint64_t count = found[i].counts ? ((const uint64_t *)found[i].counts.contents)[1] : 0;
            if (kind == kCounts && count != 3 * kSide * kSide) return FAIL(kBug, "%s: %s, %s after %s: %llu pixels counted, not %d", gpu, how, kNames[kind], kNames[before], count, 3 * kSide * kSide);
        }
    }
    return PASS(kBug, "%s: %d passes with one descriptor that changes in between are right", gpu, checked);
} }
