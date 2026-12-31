// n114-kepler-views-of-levels: on Kepler a write() at a level above 0 goes through a view of that level (item 101). The views were made again for every
// encoder, for textures that the shader only reads too, and again and again with more than 16 textures in turn: 4,096 dispatches with 24 textures made
// 96,000 views, which all stayed until the command buffer was done (0.5 GB, 60 us a dispatch instead of 1).
// Checks: a command buffer makes no more views than its written textures have levels above 0, in two encoders too (each of a parallel encoder's has a command
// buffer of its own, and so its own views); they're gone when it's done, though the app keeps it, and when it's never committed; and every write reaches
// its place: also after a change to a pipeline that writes other ones of the same textures, for textures that are read and written by turns in one encoder,
// and for one that is read and written through two views. The same for textures with levels that a sampler with pixel coordinates reads: item 103 needs
// one view of each, and made them again and again with more than 4 in turn. Fix: LegacyMetalCompat (Kepler.m), items 101 and 103.
// Argument: GPU name (default: NVIDIA).
#import "repro.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdatomic.h>

static const char *const kBug = "n114-kepler-views-of-levels";
enum { kTextures = 24, kLevels = 3, kSide = 32, kDispatches = 240, kThreads = 4, kDraws = 192, kOther = 100 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "typedef texture2d<uint, access::write> Written;\n"
    "kernel void one(texture2d<uint> other [[texture(0)]], Written t [[texture(1)]], constant uint4 &i [[buffer(0)]]) { t.write(i.x + other.read(uint2(0), 1).x, i.yz, i.w); }\n"
    "kernel void first(Written a [[texture(0)]], texture2d<uint> b [[texture(1)]], Written c [[texture(2)]]) { const uint v = 1 + b.read(uint2(0), 2).x; a.write(v, uint2(3, 0), 1); c.write(v, uint2(3, 0), 1); }\n"
    "kernel void second(texture2d<uint> a [[texture(0)]], Written b [[texture(1)]], Written c [[texture(2)]]) { const uint v = 2 + a.read(uint2(0), 2).x; b.write(v, uint2(5, 0), 1); c.write(v, uint2(5, 0), 1); }\n"
    "kernel void sampled(texture2d<float> t [[texture(0)]], sampler pixels [[sampler(0)]], device float *out [[buffer(0)]], constant uint &i [[buffer(1)]]) { out[i] = t.sample(pixels, float2(3.5, 5.5), level(0)).x; }\n"
    "struct Point { float4 at [[position]]; float size [[point_size]]; };\n"
    "vertex Point point() { return {float4(0, 0, 0, 1), 1}; }\n"
    "fragment void drawn(texture2d<uint> other [[texture(0)]], Written t [[texture(1)]], constant uint4 &i [[buffer(0)]]) { t.write(i.x + other.read(uint2(0), 1).x, i.yz, i.w); }\n";

// The driver's own method, counted
static atomic_long made, alive;
static IMP original;
@interface N114Counted : NSObject
@end
@implementation N114Counted
- (void)dealloc { atomic_fetch_sub(&alive, 1); }
@end
static id newView(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices) {
    static char key;
    id view = ((id (*)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange))original)(self, _cmd, format, type, levels, slices);
    if (!view) return nil;
    atomic_fetch_add(&made, 1), atomic_fetch_add(&alive, 1);
    objc_setAssociatedObject(view, &key, [N114Counted new], OBJC_ASSOCIATION_RETAIN);
    return view;
}

static id<MTLTexture> newTexture(id<MTLDevice> device, NSUInteger side, NSUInteger levels) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:side height:side mipmapped:YES];
    d.mipmapLevelCount = levels, d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, d.storageMode = MTLStorageModeManaged;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    uint32_t *zeros = calloc(side * side, 4);
    for (NSUInteger level = 0; level < levels; level++) [texture replaceRegion:MTLRegionMake2D(0, 0, side >> level, side >> level) mipmapLevel:level withBytes:zeros bytesPerRow:(side >> level) * 4];
    free(zeros);
    return texture;
}
static void set(id<MTLTexture> texture, NSUInteger level, uint32_t value) { [texture replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:level withBytes:&value bytesPerRow:4]; }
static void finish(id<MTLCommandBuffer> commands, NSArray<id<MTLTexture>> *textures) {
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (id<MTLTexture> texture in textures) [blit synchronizeResource:texture];
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
}
static uint32_t wanted[kTextures][kLevels][kSide * kSide];
static unsigned wrongTexels(NSArray<id<MTLTexture>> *textures, NSString **first) {  // against `wanted`
    unsigned wrong = 0;
    for (NSUInteger n = 0; n < textures.count; n++)
        for (NSUInteger level = 0; level < kLevels; level++) {
            uint32_t got[kSide * kSide];
            const NSUInteger side = kSide >> level;
            [textures[n] getBytes:got bytesPerRow:side * 4 fromRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:level];
            for (NSUInteger i = 0; i < side * side; i++)
                if (got[i] != wanted[n][level][i] && !wrong++)
                    *first = [NSString stringWithFormat:@"texture %lu, level %lu at %lu,%lu is %u, not %u", (unsigned long)n, (unsigned long)level, (unsigned long)(i % side), (unsigned long)(i / side), got[i], wanted[n][level][i]];
        }
    return wrong;
}
// What write number i puts where: a place of its own among those of its texture and level
static void placeOf(unsigned i, unsigned row, uint32_t in[4]) {
    const uint32_t level = 1 + i % 2, side = kSide >> level;
    in[0] = 1000 * (row + 1) + i, in[1] = i / (2 * kTextures) % side, in[2] = row, in[3] = level;
}
static void want(unsigned texture, const uint32_t in[4]) { wanted[texture][in[3]][in[2] * (kSide >> in[3]) + in[1]] = in[0] + kOther; }
static BOOL allGone(void) {
    for (int i = 0; i < 100 && atomic_load(&alive); i++) usleep(10000);
    return !atomic_load(&alive);
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "NVIDIA");
    if (!device) return SKIP(kBug, "no such GPU");
    const char *const gpu = device.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(kBug, "%s: %s", gpu, error.localizedDescription.UTF8String);
    id<MTLComputePipelineState> kernels[4];
    NSString *const names[4] = {@"one", @"first", @"second", @"sampled"};
    for (int i = 0; i < 4; i++)
        if (!(kernels[i] = [device newComputePipelineStateWithFunction:[library newFunctionWithName:names[i]] error:&error])) return FAIL(kBug, "%s: %s: %s", gpu, names[i].UTF8String, error.localizedDescription.UTF8String);
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [library newFunctionWithName:@"point"], p.fragmentFunction = [library newFunctionWithName:@"drawn"], p.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    id<MTLRenderPipelineState> drawn = [device newRenderPipelineStateWithDescriptor:p error:&error];
    if (!drawn) return FAIL(kBug, "%s: %s", gpu, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLTexture> other = newTexture(device, 1024, 11), target;
    set(other, 1, kOther);
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:4 height:4 mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    target = [device newTextureWithDescriptor:d];
    Method method = class_getInstanceMethod([(id)other class], @selector(newTextureViewWithPixelFormat:textureType:levels:slices:));
    original = method_setImplementation(method, (IMP)newView);

    const long most = kTextures * (kLevels - 1);
    NSString *first = nil;
    unsigned wrong = 0;
    for (int way = 0; way < 3; way++) {  // 0: dispatches in two encoders, 1: draws in parallel encoders, 2: dispatches, never committed
        static const char *const kWays[] = {"two compute encoders", "parallel render encoders", "a command buffer that isn't committed"};
        atomic_store(&made, 0);
        memset(wanted, 0, sizeof wanted);
        NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
        for (int n = 0; n < kTextures; n++) [textures addObject:newTexture(device, kSide, kLevels)];
        __attribute__((objc_precise_lifetime)) id<MTLCommandBuffer> kept = nil;
        @autoreleasepool {
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            if (way != 1) {
                for (unsigned row = 0; row < 2; row++) {
                    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
                    [encoder setComputePipelineState:kernels[0]];
                    [encoder setTexture:other atIndex:0];
                    for (unsigned i = 0; i < kDispatches; i++) {
                        uint32_t in[4];
                        placeOf(i, row, in);
                        const unsigned n = i / 2 % kTextures;
                        want(n, in);
                        [encoder setTexture:textures[n] atIndex:1];
                        [encoder setBytes:in length:sizeof in atIndex:0];
                        [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                    }
                    [encoder endEncoding];
                }
            } else {
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = target, pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                id<MTLParallelRenderCommandEncoder> parallel = [commands parallelRenderCommandEncoderWithDescriptor:pass];
                NSMutableArray<id<MTLRenderCommandEncoder>> *encoders = [NSMutableArray array];
                for (int t = 0; t < kThreads; t++) [encoders addObject:[parallel renderCommandEncoder]];
                dispatch_apply(kThreads, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t t) {
                    id<MTLRenderCommandEncoder> encoder = encoders[t];
                    [encoder setRenderPipelineState:drawn];
                    [encoder setFragmentTexture:other atIndex:0];
                    for (unsigned i = 0; i < kDraws; i++) {
                        uint32_t in[4];
                        placeOf(i, (unsigned)t, in);
                        const unsigned n = i / 2 % kTextures;
                        want(n, in);
                        [encoder setFragmentTexture:textures[n] atIndex:1];
                        [encoder setFragmentBytes:in length:sizeof in atIndex:0];
                        [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:1];
                    }
                    [encoder endEncoding];
                });
                [parallel endEncoding];
            }
            if (atomic_load(&made) > (way == 1 ? kThreads * most : most)) return FAIL(kBug, "%s: %s made %ld views for %d textures with %d levels above 0", gpu, kWays[way], atomic_load(&made), kTextures, kLevels - 1);
            if (way < 2) {
                finish(commands, textures);
                if (commands.error) return FAIL(kBug, "%s: %s: %s", gpu, kWays[way], commands.error.localizedDescription.UTF8String);
                kept = commands;
            }
        }
        if (!allGone()) return FAIL(kBug, "%s: %s: %ld views are still there afterwards", gpu, kWays[way], atomic_load(&alive));
        if (way < 2 && (wrong = wrongTexels(textures, &first))) return FAIL(kBug, "%s: %s: %u texels wrong, first %s", gpu, kWays[way], wrong, first.UTF8String);
    }

    // Read by turns through a sampler with pixel coordinates, in two encoders
    atomic_store(&made, 0);
    @autoreleasepool {
        MTLTextureDescriptor *levels = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:kSide height:kSide mipmapped:YES];
        MTLSamplerDescriptor *byPixel = [MTLSamplerDescriptor new];
        byPixel.normalizedCoordinates = NO;
        id<MTLSamplerState> pixels = [device newSamplerStateWithDescriptor:byPixel];
        NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
        for (int n = 0; n < kTextures; n++) {
            [textures addObject:[device newTextureWithDescriptor:levels]];
            [textures[n] replaceRegion:MTLRegionMake2D(3, 5, 1, 1) mipmapLevel:0 withBytes:(const float[1]){(float)n + 1} bytesPerRow:4];
        }
        id<MTLBuffer> out = [device newBufferWithLength:2 * kDispatches * 4 options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        for (uint32_t row = 0; row < 2; row++) {
            id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
            [encoder setComputePipelineState:kernels[3]];
            [encoder setSamplerState:pixels atIndex:0];
            [encoder setBuffer:out offset:0 atIndex:0];
            for (uint32_t i = row * kDispatches; i < (row + 1) * kDispatches; i++) {
                [encoder setTexture:textures[i % kTextures] atIndex:0];
                [encoder setBytes:&i length:4 atIndex:1];
                [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            }
            [encoder endEncoding];
        }
        if (atomic_load(&made) > kTextures) return FAIL(kBug, "%s: a sampler with pixel coordinates made %ld views for %d textures", gpu, atomic_load(&made), kTextures);
        finish(commands, @[]);
        if (commands.error) return FAIL(kBug, "%s: %s", gpu, commands.error.localizedDescription.UTF8String);
        for (int i = 0; i < 2 * kDispatches; i++)
            if (((const float *)out.contents)[i] != i % kTextures + 1)
                return FAIL(kBug, "%s: read %d through a sampler with pixel coordinates is %g, not %d", gpu, i, ((const float *)out.contents)[i], i % kTextures + 1);
    }
    if (!allGone()) return FAIL(kBug, "%s: a sampler with pixel coordinates: %ld views are still there afterwards", gpu, atomic_load(&alive));

    // Two pipelines, one after the other, with the same textures bound
    memset(wanted, 0, sizeof wanted);
    NSArray<id<MTLTexture>> *three = @[newTexture(device, kSide, kLevels), newTexture(device, kSide, kLevels), newTexture(device, kSide, kLevels)];
    set(three[0], 2, 60), set(three[1], 2, 50);
    wanted[0][2][0] = 60, wanted[1][2][0] = 50;
    wanted[0][1][3] = wanted[2][1][3] = 51, wanted[1][1][5] = wanted[2][1][5] = 62;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    for (NSUInteger n = 0; n < 3; n++) [encoder setTexture:three[n] atIndex:n];
    for (int i = 1; i < 3; i++) {
        [encoder setComputePipelineState:kernels[i]];
        [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    }
    [encoder endEncoding];
    finish(commands, three);
    if (commands.error) return FAIL(kBug, "%s: %s", gpu, commands.error.localizedDescription.UTF8String);
    if ((wrong = wrongTexels(three, &first))) return FAIL(kBug, "%s: two pipelines with the same textures: %u texels wrong, first %s", gpu, wrong, first.UTF8String);

    // Read and written by turns, each dispatch with what the one before wrote: two textures, and two views (levels 0 and 1, 1 and 2) of a third
    memset(wanted, 0, sizeof wanted);
    NSArray<id<MTLTexture>> *turns = @[newTexture(device, kSide, kLevels), newTexture(device, kSide, kLevels), newTexture(device, kSide, kLevels)];
    set(turns[0], 1, kOther), set(turns[2], 1, kOther);
    id<MTLTexture> upper = [turns[2] newTextureViewWithPixelFormat:MTLPixelFormatR32Uint textureType:MTLTextureType2D levels:NSMakeRange(0, 2) slices:NSMakeRange(0, 1)],
                   lower = [turns[2] newTextureViewWithPixelFormat:MTLPixelFormatR32Uint textureType:MTLTextureType2D levels:NSMakeRange(1, 2) slices:NSMakeRange(0, 1)];
    struct { __unsafe_unretained id<MTLTexture> read, written; uint32_t in[4]; } steps[] = {  // each: written = in[0] + level 1 of read, at in[1], in[2] of level in[3]
        {turns[0], turns[1], {1, 0, 0, 1}}, {turns[1], turns[0], {2, 0, 0, 1}}, {turns[0], turns[1], {3, 0, 0, 1}}, {turns[1], turns[0], {4, 1, 0, 2}},
        {upper, lower, {5, 0, 0, 1}}, {lower, upper, {6, 0, 0, 1}}, {upper, lower, {7, 1, 0, 1}}, {turns[2], turns[2], {8, 2, 0, 2}}};
    wanted[1][1][0] = 106, wanted[0][1][0] = 103, wanted[0][2][1] = 110;              // 101, 103, 106, 110
    wanted[2][2][0] = 105, wanted[2][1][0] = 111, wanted[2][2][1] = 118, wanted[2][2][2] = 119;
    commands = [queue commandBuffer];
    encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:kernels[0]];
    for (size_t i = 0; i < sizeof steps / sizeof *steps; i++) {
        [encoder setTexture:steps[i].read atIndex:0];
        [encoder setTexture:steps[i].written atIndex:1];
        [encoder setBytes:steps[i].in length:sizeof steps[i].in atIndex:0];
        [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    }
    [encoder endEncoding];
    finish(commands, turns);
    if (commands.error) return FAIL(kBug, "%s: %s", gpu, commands.error.localizedDescription.UTF8String);
    if ((wrong = wrongTexels(turns, &first))) return FAIL(kBug, "%s: read and written by turns: %u texels wrong, first %s", gpu, wrong, first.UTF8String);
    return PASS(kBug, "%s: at most %ld views for %d textures, all gone afterwards, and every write in its place", gpu, most, kTextures);
}}
