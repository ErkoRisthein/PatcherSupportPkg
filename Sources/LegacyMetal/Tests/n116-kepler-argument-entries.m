// n116-kepler-argument-entries: an argument encoder's texture entries need a word of ours only for read_write textures of most formats (item 91) and for ones
// with atomics (item 110). Finding out took ten times as long as the driver needs for the entry, for sampled textures too.
// Checks: one encoder whose entries change between formats with and without that word, set one at a time and several at once; a sampled entry between them;
// and the program's first texture with atomics, made when the encoder has been in use, in an entry that had an ordinary one before and has one again after it.
// Fix: LegacyMetalCompat (Kepler.m), nvArgumentWord. Argument: GPU name (default: NVIDIA).
#import "repro.h"

static const char *const kBug = "n116-kepler-argument-entries";
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Entries { texture2d<float, access::read_write> color; texture2d<float> sampled; texture2d<uint, access::read_write> numbers, others; };\n"
    "kernel void reads(constant Entries &a [[buffer(0)]], device float4 *out [[buffer(1)]]) {\n"
    "    const uint2 at(1, 2);\n    out[0] = a.color.read(at);\n    out[1] = a.sampled.read(at);\n    out[2] = float4(a.numbers.read(at).x, a.others.read(at).x, 0, 0);\n}\n"
    "kernel void rewrites(constant Entries &a [[buffer(0)]], device float4 *out [[buffer(1)]]) {\n"  // a raw read sees it, one through the texture unit may not
    "    const uint2 at(3, 3);\n    a.color.write(float4(41), at);\n    a.color.fence();\n    a.color.write(a.color.read(at) + 1, at);\n    a.color.fence();\n    out[0] = a.color.read(at);\n}\n"
    "kernel void counts(constant Entries &a [[buffer(0)]]) { a.numbers.atomic_fetch_add(uint2(1, 2), 1u); }\n";
enum { kSide = 8, kThreads = 640, kRounds = 6 };

static id<MTLCommandQueue> queue;
static id<MTLTexture> made(MTLPixelFormat format, BOOL hasAtomics, const void *texel) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    if (@available(macOS 14.0, *)) if (hasAtomics) d.usage |= MTLTextureUsageShaderAtomic;
    d.storageMode = MTLStorageModeManaged;
    id<MTLTexture> texture = [queue.device newTextureWithDescriptor:d];
    [texture replaceRegion:MTLRegionMake2D(1, 2, 1, 1) mipmapLevel:0 withBytes:texel bytesPerRow:16];
    return texture;
}
static BOOL dispatch(id<MTLComputePipelineState> pipeline, id<MTLBuffer> arguments, id<MTLBuffer> out, NSArray<id<MTLTexture>> *textures, NSUInteger threads) {
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:arguments offset:0 atIndex:0];
    [encoder setBuffer:out offset:0 atIndex:1];
    for (id<MTLTexture> texture in textures) [encoder useResource:texture usage:MTLResourceUsageRead | MTLResourceUsageWrite];
    [encoder dispatchThreadgroups:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [encoder endEncoding];
    return reproRun(commands);
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "NVIDIA");
    if (!device) return SKIP(kBug, "no such GPU");
    if (device.argumentBuffersSupport != MTLArgumentBuffersTier2) return SKIP(kBug, "no writable textures in argument buffers");
    if (@available(macOS 14.0, *)) {} else return SKIP(kBug, "texture atomics need macOS 14");
    const char *gpu = device.name.UTF8String;
    queue = [device newCommandQueue];
    NSError *error = nil;
    MTLCompileOptions *options = [MTLCompileOptions new];
    if (@available(macOS 14.0, *)) options.languageVersion = MTLLanguageVersion3_1;
    id<MTLLibrary> library = [device newLibraryWithSource:kSource options:options error:&error];
    if (!library) return FAIL(kBug, "%s: %s", gpu, error.localizedDescription.UTF8String);
    id<MTLComputePipelineState> pipelines[3];
    NSString *const names[3] = {@"reads", @"rewrites", @"counts"};
    for (int i = 0; i < 3; i++) if (!(pipelines[i] = [device newComputePipelineStateWithFunction:[library newFunctionWithName:names[i]] error:&error]))
        return FAIL(kBug, "%s: %s", gpu, error.localizedDescription.UTF8String);
    id<MTLArgumentEncoder> entries = [[library newFunctionWithName:@"reads"] newArgumentEncoderWithBufferIndex:0];
    id<MTLBuffer> arguments = [device newBufferWithLength:entries.encodedLength options:MTLResourceStorageModeShared], out = [device newBufferWithLength:64 options:MTLResourceStorageModeShared];
    [entries setArgumentBuffer:arguments offset:0];
    const float *found = out.contents;

    static const uint8_t kBytes[4] = {51, 102, 153, 204};
    static const float kNumber = 7.5f, kHalves[4] = {0.5f, 1.5f, 2.5f, 3.5f};
    static const float kWanted[3][4] = {{0.2f, 0.4f, 0.6f, 0.8f}, {7.5f, 0, 0, 1}, {0.5f, 1.5f, 2.5f, 3.5f}};
    static const uint32_t kFive = 5, kNine = 9;
    id<MTLTexture> colors[3] = {made(MTLPixelFormatRGBA8Unorm, NO, kBytes), made(MTLPixelFormatR32Float, NO, &kNumber), made(MTLPixelFormatRGBA32Float, NO, kHalves)};
    id<MTLTexture> five = made(MTLPixelFormatR32Uint, NO, &kFive), nine = made(MTLPixelFormatR32Uint, NO, &kNine);
    for (int isLater = 0; isLater < 2; isLater++) {
        // The entries change: color, sampled and the two numbers
        for (int round = 0; round < kRounds; round++) for (int isSeveral = 0; isSeveral < 2; isSeveral++) {
            const int color = (round + isSeveral) % 3, sampled = (color + 1) % 3;
            id<MTLTexture> const set[4] = {colors[color], colors[sampled], round & 1 ? five : nine, round & 1 ? nine : five};
            if (isSeveral) [entries setTextures:set withRange:NSMakeRange(0, 1)], [entries setTextures:set + 1 withRange:NSMakeRange(1, 1)], [entries setTextures:set + 2 withRange:NSMakeRange(2, 2)];
            else for (int i = 0; i < 4; i++) [entries setTexture:set[i] atIndex:i];
            if (!dispatch(pipelines[0], arguments, out, @[set[0], set[1], set[2], set[3]], 1)) return FAIL(kBug, "%s: the reads' command buffer failed", gpu);
            const float numbers[4] = {round & 1 ? 5 : 9, round & 1 ? 9 : 5, 0, 0};
            for (int i = 0; i < 12; i++) {
                const float want = i < 4 ? kWanted[color][i] : i < 8 ? kWanted[sampled][i - 4] : numbers[i - 8];
                if (fabsf(found[i] - want) > 0.0001f)
                    return FAIL(kBug, "%s: %s atomics, round %d, %s: number %d of %s is %g, not %g", gpu, isLater ? "after" : "before", round, isSeveral ? "several at once" : "one at a time",
                                i & 3, i < 4 ? "the read_write texture" : i < 8 ? "the sampled one" : "the integer ones", found[i], want);
            }
            if (color != 1) continue;
            if (!dispatch(pipelines[1], arguments, out, @[set[0]], 1)) return FAIL(kBug, "%s: the writes' command buffer failed", gpu);
            if (found[0] != 42) return FAIL(kBug, "%s: round %d: an R32Float texture's read after the same dispatch's write is %g, not 42", gpu, round, found[0]);
        }
        if (isLater) break;
        // The first texture with atomics, in an entry that had another one
        id<MTLTexture> counter = made(MTLPixelFormatR32Uint, YES, &kFive);
        [entries setTexture:counter atIndex:2];
        if (!dispatch(pipelines[2], arguments, out, @[counter], kThreads) || !dispatch(pipelines[0], arguments, out, @[colors[2], colors[0], counter, five, nine], 1))
            return FAIL(kBug, "%s: the atomics' command buffer failed", gpu);
        if (found[8] != kFive + kThreads) return FAIL(kBug, "%s: %d threads that add 1 to %u made it %g", gpu, kThreads, kFive, found[8]);
    }
    return PASS(kBug, "%s: entries of one encoder right when their textures change, also after the first one with atomics", gpu);
} }
