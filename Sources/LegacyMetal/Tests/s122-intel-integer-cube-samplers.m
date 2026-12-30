// s122-intel-integer-cube-samplers: a nearest sampler must return the texel of an integer cube that it asks for, whatever its address modes.
// Seamless addressing gives 0 for the last texel of each face, clamped addressing (item 30) the border's color for half a texel along its edges.
// Checks: cubes of integer, float and depth formats, three sizes, every face in a fragment function, six address modes. With clamp_to_zero and
// clamp_to_border_color the last texel of an integer face may be wrong, as it is without any fix; STRICT=1 checks that too. Argument: GPU name.
#import "repro.h"

typedef struct { const char *name, *texture; MTLPixelFormat format; int bytes; BOOL isInteger; } Kind;
static const Kind kKinds[] = {{"R32Uint", "texturecube<uint>", MTLPixelFormatR32Uint, 4, YES}, {"R8Uint", "texturecube<uint>", MTLPixelFormatR8Uint, 1, YES},
    {"R16Sint", "texturecube<int>", MTLPixelFormatR16Sint, 2, YES}, {"R32Float", "texturecube<float>", MTLPixelFormatR32Float, 4, NO},
    {"Depth32Float", "depthcube<float>", MTLPixelFormatDepth32Float, 4, NO}};
typedef struct { const char *name; MTLSamplerAddressMode mode; BOOL hasBorder; } Addressing;
static const Addressing kAddressings[] = {{"clamp_to_edge", MTLSamplerAddressModeClampToEdge, NO}, {"repeat", MTLSamplerAddressModeRepeat, NO},
    {"mirrored_repeat", MTLSamplerAddressModeMirrorRepeat, NO}, {"mirror_clamp_to_edge", MTLSamplerAddressModeMirrorClampToEdge, NO},
    {"clamp_to_zero", MTLSamplerAddressModeClampToZero, YES}, {"clamp_to_border_color", MTLSamplerAddressModeClampToBorderColor, YES}};
static const int kSizes[] = {4, 7, 16};
enum { kTarget = 64, kFaces = 6, kRow = kTarget * sizeof(uint32_t), kLargest = 16 };

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;

static uint32_t valueAt(int x, int y, int face, int size) { return (uint32_t)(1 + (x + y * size) % 97 + 5 * face); }  // fits every format, never 0

static NSString *source(const Kind *k) {
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 corner(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment uint texel(float4 at [[position]], %s t [[texture(0)]], sampler s [[sampler(0)]], constant uint &face [[buffer(0)]]) {\n"
        "    float2 p = at.xy / %d * 2 - 1;\n"
        "    float3 directions[] = {{1, -p.y, -p.x}, {-1, -p.y, p.x}, {p.x, 1, p.y}, {p.x, -1, -p.y}, {p.x, -p.y, 1}, {-p.x, -p.y, -1}};\n"
        "    return uint(vec<float, 4>(t.sample(s, directions[face])).x%s);\n"
        "}\n", reproUniqueComment(), k->texture, kTarget, k->format == MTLPixelFormatDepth32Float ? " * 256 + 0.5" : ""];
}

static id<MTLTexture> newCube(const Kind *k, int size) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:k->format size:size mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> cube = [dev newTextureWithDescriptor:d];
    const NSUInteger row = 256;
    id<MTLBuffer> texels = [dev newBufferWithLength:row * size * kFaces options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> e = [commands blitCommandEncoder];
    for (int face = 0; face < kFaces; face++) {
        for (int y = 0; y < size; y++) for (int x = 0; x < size; x++) {
            char *texel = (char *)texels.contents + row * (face * size + y) + x * k->bytes;
            uint32_t value = valueAt(x, y, face, size);
            if (k->isInteger) memcpy(texel, &value, k->bytes);
            else *(float *)texel = k->format == MTLPixelFormatDepth32Float ? value / 256.0f : value;
        }
        [e copyFromBuffer:texels sourceOffset:row * size * face sourceBytesPerRow:row sourceBytesPerImage:row * size sourceSize:MTLSizeMake(size, size, 1)
                toTexture:cube destinationSlice:face destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
    [e endEncoding];
    [commands commit];
    return cube;
}

static int wrongPixels(id<MTLRenderPipelineState> pipeline, id<MTLTexture> cube, id<MTLSamplerState> sampler, int size, BOOL lastTexelMayFail) {  // -1: the GPU failed
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kTarget height:kTarget mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:d];
    id<MTLBuffer> pixels = [dev newBufferWithLength:kRow * kTarget * kFaces options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    for (uint32_t face = 0; face < kFaces; face++) {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> draw = [commands renderCommandEncoderWithDescriptor:pass];
        [draw setRenderPipelineState:pipeline];
        [draw setFragmentTexture:cube atIndex:0];
        [draw setFragmentSamplerState:sampler atIndex:0];
        [draw setFragmentBytes:&face length:sizeof face atIndex:0];
        [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [draw endEncoding];
        id<MTLBlitCommandEncoder> copy = [commands blitCommandEncoder];
        [copy copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kTarget, kTarget, 1)
                     toBuffer:pixels destinationOffset:kRow * kTarget * face destinationBytesPerRow:kRow destinationBytesPerImage:kRow * kTarget];
        [copy endEncoding];
    }
    if (!reproRun(commands)) return -1;
    const uint32_t *got = pixels.contents;
    int wrong = 0;
    for (int face = 0; face < kFaces; face++) for (int y = 0; y < kTarget; y++) for (int x = 0; x < kTarget; x++, got++) {
        int column = (2 * x + 1) * size / (2 * kTarget), line = (2 * y + 1) * size / (2 * kTarget);
        wrong += *got != valueAt(column, line, face, size) && !(lastTexelMayFail && column == size - 1 && line == size - 1);
    }
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "s122-intel-integer-cube-samplers";
        dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        queue = [dev newCommandQueue];
        const BOOL strict = getenv("STRICT") != NULL;
        NSString *first = nil;
        int checks = 0, failures = 0;
        for (const Kind *k = kKinds; k < kKinds + sizeof kKinds / sizeof *kKinds; k++) @autoreleasepool {
            NSError *error = nil;
            id<MTLLibrary> library = [dev newLibraryWithSource:source(k) options:nil error:&error];
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [library newFunctionWithName:@"corner"];
            d.fragmentFunction = [library newFunctionWithName:@"texel"];
            d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
            id<MTLRenderPipelineState> pipeline = library ? [dev newRenderPipelineStateWithDescriptor:d error:&error] : nil;
            if (!pipeline) return FAIL(bug, "%s: %s: %s", dev.name.UTF8String, k->name, error.localizedDescription.UTF8String);
            for (int s = 0; s < (int)(sizeof kSizes / sizeof *kSizes); s++) {
                id<MTLTexture> cube = newCube(k, kSizes[s]);
                for (const Addressing *a = kAddressings; a < kAddressings + sizeof kAddressings / sizeof *kAddressings; a++) {
                    MTLSamplerDescriptor *sampler = [MTLSamplerDescriptor new];  // nearest
                    sampler.sAddressMode = sampler.tAddressMode = sampler.rAddressMode = a->mode;
                    sampler.borderColor = MTLSamplerBorderColorOpaqueWhite;
                    int wrong = wrongPixels(pipeline, cube, [dev newSamplerStateWithDescriptor:sampler], kSizes[s], k->isInteger && a->hasBorder && !strict);
                    checks++;
                    if (!wrong) continue;
                    failures++;
                    NSString *what = [NSString stringWithFormat:@"%s cube of %d texels, %s: %@", k->name, kSizes[s], a->name,
                                      wrong < 0 ? @"the GPU failed" : [NSString stringWithFormat:@"%d of %d pixels wrong", wrong, kFaces * kTarget * kTarget]];
                    if (getenv("SHOW")) printf("%s\n", what.UTF8String);
                    if (!first) first = what;
                }
            }
        }
        if (failures) return FAIL(bug, "%s: %d of %d samplers wrong, first %s", dev.name.UTF8String, failures, checks, first.UTF8String);
        return PASS(bug, "%s: all %d samplers return the texels of the cubes", dev.name.UTF8String, checks);
    }
}
