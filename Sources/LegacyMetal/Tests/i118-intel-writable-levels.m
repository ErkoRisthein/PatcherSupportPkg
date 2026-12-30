// i118-intel-writable-levels: a read of a read_write texture at a level above 0 read level 0, and a fragment function's write at one went
// nowhere in arrays and cubes. The plugin drops the level of such reads, and the driver's state for these textures has one level.
// Fix: IntelTextureAtomics (INTEL_READ_LEVEL_FIX) and LegacyMetalCompat (LEGACY_METAL_INTEL_WRITABLE_LEVELS). Every texel of every level of
// 2D, 2D array, 3D and cube textures, read by all three kinds of functions, written by kernels and fragment functions (a vertex function's
// writes reach level 0 only, a known limit; VERTEX_WRITES=1 checks them too). Argument: GPU name (default: Intel).
#import "repro.h"

enum { kSide = 16, kLevels = 5, kSlices = 6 };
typedef struct { const char *name, *type, *texel; MTLTextureType metalType; } Kind;
static const Kind kKinds[] = {{"2D", "texture2d", "p.xy", MTLTextureType2D}, {"2D array", "texture2d_array", "p.xy, p.z", MTLTextureType2DArray},
                              {"3D", "texture3d", "p", MTLTextureType3D}, {"cube", "texturecube", "p.xy, p.z", MTLTextureTypeCube}};
static const char *const kStages[] = {"kernel", "vertex", "fragment"};
static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;

static NSUInteger slicesAt(const Kind *kind, int level) {
    return kind->metalType == MTLTextureType2D ? 1 : kind->metalType == MTLTextureType3D ? (NSUInteger)kSide >> level : kSlices;
}
static float valueOf(NSUInteger texel, int level) { return 10000.f * (float)(level + 1) + (float)texel; }

// `i` counts a level's texels; the level is a buffer's value, so that no compiler can know it
static id<MTLLibrary> libraryFor(const Kind *kind, BOOL reads) {
    NSString *body = [NSString stringWithFormat:@"const uint side = 16u >> level; const uint3 p(i %% side, i / side %% side, i / (side * side)); %@",
        reads ? [NSString stringWithFormat:@"out[i] = t.read(%s, level).x;", kind->texel] : [NSString stringWithFormat:@"t.write(float4(10000 * (level + 1) + i), %s, level);", kind->texel]];
    NSString *arguments = [NSString stringWithFormat:@"%s<float, access::%s> t [[texture(0)]], constant uint &level [[buffer(0)]], device float *out [[buffer(1)]]", kind->type, reads ? "read_write" : "write"];
    NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void compute(%@, uint i [[thread_position_in_grid]]) { %@ }\n"
        "vertex void points(%@, uint i [[vertex_id]]) { %@ }\n"
        "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"
        "fragment void pixels(%@, constant uint &count [[buffer(2)]], float4 at [[position]]) { const uint i = uint(at.y) * 64 + uint(at.x); if (i >= count) return; %@ }\n",
        arguments, body, arguments, body, arguments, body];
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:&error];
    if (!library) printf("%s\n", error.localizedDescription.UTF8String);
    return library;
}

static NSString *failure;
static BOOL runStage(int stage, id<MTLLibrary> library, id<MTLTexture> texture, id<MTLBuffer> out, uint32_t level, uint32_t count) {
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    NSError *error = nil;
    if (stage == 0) {
        id<MTLComputePipelineState> pipeline = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"compute"] error:&error];
        if (!pipeline) return failure = error.localizedDescription, NO;
        id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        [encoder setTexture:texture atIndex:0];
        [encoder setBytes:&level length:4 atIndex:0];
        [encoder setBuffer:out offset:0 atIndex:1];
        [encoder dispatchThreadgroups:MTLSizeMake(count, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [encoder endEncoding];
    } else {
        MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
        const BOOL isVertex = stage == 1;
        descriptor.vertexFunction = [library newFunctionWithName:isVertex ? @"points" : @"whole"];
        descriptor.fragmentFunction = isVertex ? nil : [library newFunctionWithName:@"pixels"];
        descriptor.rasterizationEnabled = !isVertex;
        descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:descriptor error:&error];
        if (!pipeline) return failure = error.localizedDescription, NO;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget, td.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
        pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        [encoder setRenderPipelineState:pipeline];
        if (isVertex) {
            [encoder setVertexTexture:texture atIndex:0];
            [encoder setVertexBytes:&level length:4 atIndex:0];
            [encoder setVertexBuffer:out offset:0 atIndex:1];
            [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:count];
        } else {
            [encoder setFragmentTexture:texture atIndex:0];
            [encoder setFragmentBytes:&level length:4 atIndex:0];
            [encoder setFragmentBuffer:out offset:0 atIndex:1];
            [encoder setFragmentBytes:&count length:4 atIndex:2];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        [encoder endEncoding];
    }
    if (!reproRun(commands)) return failure = @"the GPU reported an error", NO;
    return YES;
}

static void copyLevel(id<MTLTexture> texture, const Kind *kind, int level, id<MTLBuffer> buffer, BOOL intoTexture) {
    enum { kRow = 256 };
    const NSUInteger side = (NSUInteger)kSide >> level, slices = slicesAt(kind, level);
    const BOOL isDeep = kind->metalType == MTLTextureType3D;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (NSUInteger s = 0; s < slices; s++) {
        const NSUInteger slice = isDeep ? 0 : s, offset = s * kRow * side;
        const MTLOrigin origin = MTLOriginMake(0, 0, isDeep ? s : 0);
        const MTLSize size = MTLSizeMake(side, side, 1);
        if (intoTexture) [blit copyFromBuffer:buffer sourceOffset:offset sourceBytesPerRow:kRow sourceBytesPerImage:kRow * side sourceSize:size toTexture:texture destinationSlice:slice destinationLevel:(NSUInteger)level destinationOrigin:origin];
        else [blit copyFromTexture:texture sourceSlice:slice sourceLevel:(NSUInteger)level sourceOrigin:origin sourceSize:size toBuffer:buffer destinationOffset:offset destinationBytesPerRow:kRow destinationBytesPerImage:kRow * side];
    }
    [blit endEncoding];
    reproRun(commands);
}

// How many texels of all levels are wrong, or -1 if a stage fails
static int check(const Kind *kind, int stage, BOOL reads) {
    id<MTLLibrary> library = libraryFor(kind, reads);
    if (!library) return failure = @"library", -1;
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = kind->metalType, td.pixelFormat = MTLPixelFormatR32Float, td.width = td.height = kSide;
    td.depth = kind->metalType == MTLTextureType3D ? kSide : 1, td.arrayLength = kind->metalType == MTLTextureType2DArray ? kSlices : 1;
    td.mipmapLevelCount = kLevels, td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> staging = [dev newBufferWithLength:256 * kSide * kSide options:MTLResourceStorageModeShared], out = [dev newBufferWithLength:staging.length options:MTLResourceStorageModeShared];
    float *texels = staging.contents, *results = out.contents;
    #define TEXEL(i, side) texels[(i) / (side) * 64 + (i) % (side)]
    for (int level = 0; level < kLevels; level++) {
        const NSUInteger side = (NSUInteger)kSide >> level, count = side * side * slicesAt(kind, level);
        for (NSUInteger i = 0; i < count; i++) TEXEL(i, side) = reads ? valueOf(i, level) : -1;
        copyLevel(texture, kind, level, staging, YES);
    }
    int wrong = 0;
    if (!reads) for (int level = 0; level < kLevels; level++) {
        const NSUInteger side = (NSUInteger)kSide >> level;
        if (!runStage(stage, library, texture, out, (uint32_t)level, (uint32_t)(side * side * slicesAt(kind, level)))) return -1;
    }
    for (int level = 0; level < kLevels; level++) {
        const NSUInteger side = (NSUInteger)kSide >> level, count = side * side * slicesAt(kind, level);
        if (reads) {
            memset(results, 0, out.length);
            if (!runStage(stage, library, texture, out, (uint32_t)level, (uint32_t)count)) return -1;
        } else copyLevel(texture, kind, level, staging, NO);
        for (NSUInteger i = 0; i < count; i++) {
            const float got = reads ? results[i] : TEXEL(i, side);
            if (got == valueOf(i, level)) continue;
            if (!wrong++) failure = [NSString stringWithFormat:@"level %d, texel %lu: got %g, want %g", level, (unsigned long)i, got, valueOf(i, level)];
        }
    }
    return wrong;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "i118-intel-writable-levels";
    dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    queue = [dev newCommandQueue];
    NSMutableArray<NSString *> *failures = [NSMutableArray new];
    int checks = 0;
    for (size_t k = 0; k < sizeof kKinds / sizeof *kKinds; k++) for (int stage = 0; stage < 3; stage++) for (int reads = 0; reads < 2; reads++) @autoreleasepool {
        if (stage == 1 && !reads && !getenv("VERTEX_WRITES")) continue;
        checks++;
        const int wrong = check(&kKinds[k], stage, reads);
        if (wrong) [failures addObject:[NSString stringWithFormat:@"%s %s %s: %@", kKinds[k].name, kStages[stage], reads ? "read" : "write", failure]];
    }
    if (getenv("VERBOSE")) for (NSString *line in failures) printf("  %s\n", line.UTF8String);
    if (failures.count) return FAIL(bug, "%s: %lu of %d kinds of access wrong, first %s", dev.name.UTF8String, failures.count, checks, failures[0].UTF8String);
    return PASS(bug, "%s: all %d kinds of access reach their level", dev.name.UTF8String, checks);
} }
