// Depth comparisons at a level in vertex functions, tessellated ones too: Intel's compiler lost the level of a cube's comparison there and compared with another one.
// (n109 checks the comparisons of ordinary functions.) Each patch, or each point, looks at a level and a layer of its own, just in front of its depth and just behind it.
// Argument: GPU name (default: Intel).
#import "repro.h"

enum { kPatches = 64, kSide = 16, kLevels = 5, kLayers = 2, kFaces = 6, kCorners = 4, kRight = 2 };
static const char *const kBug = "i152-intel-comparisons-in-tessellated-functions";
static float depthOf(uint32_t level, uint32_t layer) { return (1 + level + kLevels * layer) / 16.0f; }  // DEPTH in the shaders
typedef struct { const char *name, *type, *place; MTLTextureType textureType; uint32_t layers; } Shape;
static const Shape kShapes[] = {
    {"2D", "depth2d<float>", "float2(0.5)", MTLTextureType2D, 1},
    {"2D array", "depth2d_array<float>", "float2(0.5), layer", MTLTextureType2DArray, kLayers},
    {"cube", "depthcube<float>", "side(i)", MTLTextureTypeCube, 1},
    {"cube array", "depthcube_array<float>", "side(i), layer", MTLTextureTypeCubeArray, kLayers},
};
typedef struct { const char *name, *body; } Way;
static const Way kWays[] = {
    {"a comparison", "r = LOOK(level(n));"},
    {"a comparison at level(2)", "n = 2; r = LOOK(level(2));"},
    {"a sample", "r = abs(t.sample(s, PLACE, level(n)) - DEPTH) < 0.001 ? 2 : 0;"},
};
static NSString *sourceOf(Shape shape, Way way) {
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct Out { float4 p [[position]]; uint value [[flat]]; float size [[point_size]]; };\n"
        "#define PLACE %s\n#define DEPTH ((1 + n + 5 * layer) / 16.0)\n"
        "#define LOOK(...) (uint(t.sample_compare(s, PLACE, DEPTH - 0.01, __VA_ARGS__)) * 2 + uint(t.sample_compare(s, PLACE, DEPTH + 0.01, __VA_ARGS__)))\n"
        "constexpr sampler s(mip_filter::nearest, compare_func::less);\n"
        "static float3 side(uint i) { const float at = i & 1 ? -1 : 1; return i / 2 %% 3 == 0 ? float3(at, 0.1, 0.2) : i / 2 %% 3 == 1 ? float3(0.1, at, 0.2) : float3(0.1, 0.2, at); }\n"
        "static uint look(uint i, %s t) { uint n = i %% 5, r = 0; const uint layer = %u > 1 ? i / 5 %% 2 : 0; (void)layer; %s return r; }\n"
        "[[patch(quad, 4)]] vertex Out corner(uint i [[patch_id]], float2 at [[position_in_patch]], %s t [[texture(0)]]) {\n"
        "    return {float4((i + at.x) / 32 - 1, at.y * 2 - 1, 0, 1), look(i, t), 1}; }\n"
        "vertex Out point(uint i [[vertex_id]], %s t [[texture(0)]]) { return {float4((i + 0.5) / 32 - 1, 0, 0, 1), look(i, t), 1}; }\n"
        "fragment uint4 show(Out in [[stage_in]]) { return in.value; }\n", reproUniqueComment(), shape.place, shape.type, shape.layers, way.body, shape.type, shape.type];
}
static id<MTLTexture> newDepths(id<MTLCommandQueue> queue, Shape shape) {
    const BOOL isCube = shape.textureType == MTLTextureTypeCube || shape.textureType == MTLTextureTypeCubeArray;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:kSide height:kSide mipmapped:YES];
    d.textureType = shape.textureType, d.arrayLength = shape.layers, d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> texture = [queue.device newTextureWithDescriptor:d];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    for (uint32_t slice = 0; slice < shape.layers * (isCube ? kFaces : 1); slice++)
        for (uint32_t level = 0; level < kLevels; level++) {
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.depthAttachment.texture = texture, pass.depthAttachment.slice = slice, pass.depthAttachment.level = level;
            pass.depthAttachment.loadAction = MTLLoadActionClear, pass.depthAttachment.storeAction = MTLStoreActionStore;
            pass.depthAttachment.clearDepth = depthOf(level, isCube ? slice / kFaces : slice);
            [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
        }
    reproRun(commands);
    return texture;
}
static NSString *faultOf(id<MTLCommandQueue> queue, Shape shape, Way way, BOOL isTessellated) {
    id<MTLDevice> device = queue.device;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:sourceOf(shape, way) options:nil error:&error];
    if (!library) return error.localizedDescription;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:isTessellated ? @"corner" : @"point"], d.fragmentFunction = [library newFunctionWithName:@"show"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:d error:&error];
    if (!pipeline) return [@"doesn't build: " stringByAppendingString:error.localizedDescription];
    if (getenv("BUILD_ONLY")) return nil;

    MTLTextureDescriptor *c = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kPatches height:1 mipmapped:NO];
    c.usage = MTLTextureUsageRenderTarget, c.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:c], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    static const uint16_t kOnes[6] = {0x3c00, 0x3c00, 0x3c00, 0x3c00, 0x3c00, 0x3c00};  // MTLQuadTessellationFactorsHalf: one quad for each patch
    id<MTLTexture> depths = newDepths(queue, shape);
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    [e setVertexTexture:depths atIndex:0];
    if (isTessellated) {
        [e setTessellationFactorBuffer:[device newBufferWithBytes:kOnes length:sizeof kOnes options:MTLResourceStorageModeShared] offset:0 instanceStride:0];
        [e drawPatches:kCorners patchStart:0 patchCount:kPatches patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
    } else {
        [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kPatches];
    }
    [e endEncoding];
    id<MTLBuffer> pixels = [device newBufferWithLength:kPatches * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> copy = [commands blitCommandEncoder];
    [copy copyFromTexture:pass.colorAttachments[0].texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kPatches, 1, 1)
        toBuffer:pixels destinationOffset:0 destinationBytesPerRow:kPatches * sizeof(uint32_t) destinationBytesPerImage:kPatches * sizeof(uint32_t)];
    [copy endEncoding];
    reproRun(commands);
    const uint32_t *drawn = pixels.contents;
    uint32_t wrong = 0, first = 0;
    for (uint32_t i = kPatches; i-- > 0;) if (drawn[i] != kRight) wrong++, first = i;
    return wrong ? [NSString stringWithFormat:@"%u of %d wrong, number %u gives %u", wrong, kPatches, first, drawn[first]] : nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(kBug, "no such GPU");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        enum { kShapeCount = sizeof kShapes / sizeof *kShapes, kWayCount = sizeof kWays / sizeof *kWays, kCount = kShapeCount * kWayCount * 2 };
        unsigned faults = 0;
        NSString *first = nil;
        for (unsigned k = 0; k < kCount; k++) @autoreleasepool {
            const Shape shape = kShapes[k / 2 % kShapeCount];
            const Way way = kWays[k / 2 / kShapeCount];
            NSString *fault = faultOf(queue, shape, way, k % 2);
            if (!fault) continue;
            fault = [NSString stringWithFormat:@"%s of a %s texture in %s function: %@", way.name, shape.name, k % 2 ? "a tessellated" : "an ordinary", fault];
            if (getenv("SHOW")) printf("%s\n", fault.UTF8String);
            if (!faults++) first = fault;
        }
        if (faults) return FAIL(kBug, "%s: %u of %d functions wrong, first %s", device.name.UTF8String, faults, kCount, first.UTF8String);
        return PASS(kBug, "%s: %d functions looked at the right levels", device.name.UTF8String, kCount);
    }
}
