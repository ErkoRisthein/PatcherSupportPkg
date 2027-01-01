// i176-read-after-write-several-textures: a kernel that writes several read_write textures and fences them must read the new texels back from all of them.
// On Ivy Bridge every texture after the first gave its old texel, though all writes had arrived. Only candidates for build 19 had it, never the PR: reads go through
// the port that writes, or through a sampler for formats that the port can't read. One new line for the sampler's way was enough to spoil the port's (why isn't
// known), and writes to u[r5.x] weren't taken for writes to u1, so its reads went to the sampler. n132 and a69 to a71 use one texture at a time and saw neither.
// Fix: IntelTextureAtomics (readsOfWritableTextures, ReadableTwins::isWritten).
// Checks: each choice of a 2D, a 3D, a 2D-array and a buffer texture (R32Uint), at places that the compiler knows and at ones from a buffer: what each thread reads
// back, and where its number has landed. Arguments: GPU name. SHOW=1 lists all that is wrong, BUILD=1 only builds.
#import "repro.h"

static const char *const kBug = "i176-read-after-write-several-textures";
enum { kWidth = 64, kRows = 2, kMostLayers = 3, kThread = 3 };
enum { kTexelsOfLayer = kWidth * kRows, kBytesPerRow = kWidth * 4, kBytesOfLayer = kTexelsOfLayer * 4, kBytesOfTexture = kBytesOfLayer * kMostLayers };
enum { kOld = 1000000, kOfRow = 100, kOfLayer = 10000 };  // a texel before: kOld + x + row * kOfRow + layer * kOfLayer
typedef struct { const char *name, *type, *knownPlace, *hiddenPlace; MTLTextureType kind; uint32_t layers, layer, times; } Kind;  // thread i writes i * times + 7
static const Kind kKinds[] = {
    {"2D", "texture2d", "uint2(i, 0)", "uint2(i, at.x)", MTLTextureType2D, 1, 0, 3},
    {"3D", "texture3d", "uint3(i, 0, 1)", "uint3(i, at.x, at.y)", MTLTextureType3D, 2, 1, 5},
    {"2D array", "texture2d_array", "uint2(i, 0), 2", "uint2(i, at.x), at.z", MTLTextureType2DArray, 3, 2, 7},
    {"buffer", "texture_buffer", "i", "i", MTLTextureTypeTextureBuffer, 1, 0, 11}};
enum { kKindCount = sizeof kKinds / sizeof *kKinds, kChoices = 1 << kKindCount };
static const uint32_t kPlace[4] = {0, 1, 2, 0};

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static uint32_t numberOf(const Kind *kind, uint32_t thread) { return thread * kind->times + 7; }

static NSString *sourceOf(unsigned choice, BOOL isHidden) {
    NSMutableString *arguments = [NSMutableString new], *writes = [NSMutableString new], *fences = [NSMutableString new], *reads = [NSMutableString new];
    for (int k = 0; k < kKindCount; k++) {
        if (!(choice >> k & 1)) continue;
        const char *place = isHidden ? kKinds[k].hiddenPlace : kKinds[k].knownPlace;
        [arguments appendFormat:@"%s<uint, access::read_write> t%d [[texture(%d)]], ", kKinds[k].type, k, k];
        [writes appendFormat:@"    t%d.write(uint4(i * %u + 7), %s);\n", k, kKinds[k].times, place];
        [fences appendFormat:@"    t%d.fence();\n", k];
        [reads appendFormat:@"    out[i * %d + %d] = t%d.read(%s).x;\n", kKindCount, k, k, place];
    }
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void f(%@device uint *out [[buffer(0)]], constant uint4 &at [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n%@%@%@}\n",
        reproUniqueComment(), arguments, writes, fences, reads];
}
static id<MTLTexture> newTexture(const Kind *kind) {
    const MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    MTLTextureDescriptor *d = kind->kind == MTLTextureTypeTextureBuffer
        ? [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kWidth resourceOptions:MTLResourceStorageModePrivate usage:usage]
        : [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kWidth height:kRows mipmapped:NO];
    d.textureType = kind->kind, d.usage = usage, d.storageMode = MTLStorageModePrivate;
    if (kind->kind == MTLTextureType3D) d.depth = kind->layers;
    if (kind->kind == MTLTextureType2DArray) d.arrayLength = kind->layers;
    return [device newTextureWithDescriptor:d];
}
static id<MTLBuffer> newOldTexels(void) {
    id<MTLBuffer> texels = [device newBufferWithLength:kBytesOfTexture options:MTLResourceStorageModeShared];
    for (uint32_t n = 0; n < kTexelsOfLayer * kMostLayers; n++)
        ((uint32_t *)texels.contents)[n] = kOld + n % kWidth + n / kWidth % kRows * kOfRow + n / kTexelsOfLayer * kOfLayer;
    return texels;
}
// All layers of a texture, in or out. A buffer texture isn't copied: its old texels are 0.
static void copyLayers(id<MTLBlitCommandEncoder> blit, const Kind *kind, id<MTLTexture> texture, id<MTLBuffer> buffer, NSUInteger offset, BOOL isIntoTexture) {
    if (kind->kind == MTLTextureTypeTextureBuffer) return;
    for (uint32_t layer = 0; layer < kind->layers; layer++) {
        const BOOL is3D = kind->kind == MTLTextureType3D;
        const NSUInteger slice = is3D ? 0 : layer, at = offset + layer * kBytesOfLayer;
        const MTLOrigin origin = MTLOriginMake(0, 0, is3D ? layer : 0);
        const MTLSize size = MTLSizeMake(kWidth, kRows, 1);
        if (isIntoTexture) [blit copyFromBuffer:buffer sourceOffset:at sourceBytesPerRow:kBytesPerRow sourceBytesPerImage:kBytesOfLayer sourceSize:size
                                      toTexture:texture destinationSlice:slice destinationLevel:0 destinationOrigin:origin];
        else [blit copyFromTexture:texture sourceSlice:slice sourceLevel:0 sourceOrigin:origin sourceSize:size
                          toBuffer:buffer destinationOffset:at destinationBytesPerRow:kBytesPerRow destinationBytesPerImage:kBytesOfLayer];
    }
}
static NSString *described(uint32_t number) {
    if (number < kOld) return [NSString stringWithFormat:@"%u", number];
    return [NSString stringWithFormat:@"the old texel of row %u, layer %u", (number - kOld) / kOfRow % kOfRow, (number - kOld) / kOfLayer];
}
// What is wrong with one texture of a choice, or nil
static NSString *faultOf(const Kind *kind, uint32_t readBack, const uint32_t *texels) {
    const uint32_t right = numberOf(kind, kThread);
    if (kind->kind != MTLTextureTypeTextureBuffer && texels[kind->layer * kTexelsOfLayer + kThread] != right) return @"the write didn't arrive";
    return readBack == right ? nil : [NSString stringWithFormat:@"read %@ and not %u", described(readBack), right];
}

int main(int argc, char **argv) { @autoreleasepool {
    if (!(device = reproDevice(argc, argv, "Intel"))) return SKIP(kBug, "no such GPU");
    const char *const gpu = device.name.UTF8String;
    if (device.readWriteTextureSupport == MTLReadWriteTextureTierNone) return SKIP(kBug, "%s: no read_write textures", gpu);
    queue = [device newCommandQueue];
    id<MTLBuffer> oldTexels = newOldTexels();
    int reads = 0, wrong = 0;
    NSString *first = nil;
    for (unsigned way = 2; way < kChoices * 2; way++) @autoreleasepool {
        const unsigned choice = way / 2;
        const BOOL isHidden = way & 1;
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:sourceOf(choice, isHidden) options:nil error:&error];
        id<MTLComputePipelineState> pipeline = library ? [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"f"] error:&error] : nil;
        if (!pipeline) return FAIL(kBug, "%s: choice %u doesn't build: %s", gpu, choice, error.localizedDescription.UTF8String);
        if (getenv("BUILD")) continue;
        id<MTLBuffer> out = [device newBufferWithLength:kWidth * kKindCount * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> after = [device newBufferWithLength:kBytesOfTexture * kKindCount options:MTLResourceStorageModeShared];
        id<MTLTexture> textures[kKindCount] = {};
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        for (int k = 0; k < kKindCount; k++) if (choice >> k & 1) copyLayers(blit, &kKinds[k], textures[k] = newTexture(&kKinds[k]), oldTexels, 0, YES);
        [blit endEncoding];
        id<MTLComputeCommandEncoder> compute = [commands computeCommandEncoder];
        [compute setComputePipelineState:pipeline];
        for (int k = 0; k < kKindCount; k++) if (textures[k]) [compute setTexture:textures[k] atIndex:k];
        [compute setBuffer:out offset:0 atIndex:0];
        [compute setBytes:kPlace length:sizeof kPlace atIndex:1];
        [compute dispatchThreadgroups:MTLSizeMake(kWidth, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [compute endEncoding];
        blit = [commands blitCommandEncoder];
        for (int k = 0; k < kKindCount; k++) if (textures[k]) copyLayers(blit, &kKinds[k], textures[k], after, k * kBytesOfTexture, NO);
        [blit endEncoding];
        if (!reproRun(commands)) return FAIL(kBug, "%s: the command buffer of choice %u failed", gpu, choice);
        for (int k = 0; k < kKindCount; k++) {
            if (!textures[k]) continue;
            reads++;
            NSString *fault = faultOf(&kKinds[k], ((uint32_t *)out.contents)[kThread * kKindCount + k], (uint32_t *)((char *)after.contents + k * kBytesOfTexture));
            if (!fault) continue;
            NSMutableArray<NSString *> *names = [NSMutableArray new];
            for (int n = 0; n < kKindCount; n++) if (textures[n]) [names addObject:@(kKinds[n].name)];
            NSString *what = [NSString stringWithFormat:@"%s of (%@), %s places: %@", kKinds[k].name, [names componentsJoinedByString:@", "], isHidden ? "hidden" : "known", fault];
            if (getenv("SHOW")) printf("  %s\n", what.UTF8String);
            if (!wrong++) first = what;
        }
    }
    if (getenv("BUILD")) return SKIP(kBug, "%s: %d kernels built; nothing run (BUILD)", gpu, 2 * (kChoices - 1));
    if (wrong) return FAIL(kBug, "%s: %d of %d textures don't give what was written: %s", gpu, wrong, reads, first.UTF8String);
    return PASS(kBug, "%s: %d kernels read back what they wrote into up to %d textures", gpu, 2 * (kChoices - 1), kKindCount);
}}
