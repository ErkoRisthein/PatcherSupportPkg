// Numbers that change places in a loop, and then pick by branches which texture of an array is written (`if (u == 0) t[0].write(...); else if ...`): writes went to
// another texture or got lost, depending on what ran before. Intel's compiler took the texture's own fixed number for one that differs between lanes, as the loop
// started with an equal constant, and read it at a place that it never worked out. On plain rc.6 too.
// Also textures that change places in a loop themselves, one of them picked by a variable (i146). Every form runs several times, among the others, in kernels and
// fragment functions. Argument: GPU name (default: Intel).
#import "repro.h"

enum { kSide = 16, kElements = 3, kRounds = 4, kRowBytes = 256 };
static const char *const kBug = "i148-intel-fixed-elements-after-loops";
// Layer z is to write value() to texture z, and nowhere else
static float valueOf(unsigned layer, unsigned x, unsigned y) { return 1000 * (layer + 1) + kSide * y + x; }
typedef struct { const char *name, *body; } Way;
#define PICK " if (u == 0) t[0].write(v, at); else if (u == 1) t[1].write(v, at); else t[2].write(v, at);"
#define TURN "{ const Target first = x; x = y; y = z; z = first; }"
static const Way kWays[] = {
    {"numbers that rotate", "uint u = 0, b = 1, c = two; for (uint n = 0; n < layer; n++) { const uint first = u; u = b; b = c; c = first; }" PICK},
    {"two numbers that swap", "uint u = 0, b = 1; for (uint n = 0; n < layer; n++) { const uint first = u; u = b; b = first + two; }" PICK},
    {"a number that counts", "uint u = 0; for (uint n = 0; n < layer * two / 2; n++) u += two - 1;" PICK},
    {"an element picked by rotated numbers", "uint u = 0, b = 1, c = two; for (uint n = 0; n < layer; n++) { const uint first = u; u = b; b = c; c = first; } t[u].write(v, at);"},
    {"textures that rotate", "Target x = t[0], y = t[1], z = t[two]; for (uint n = 0; n < layer; n++) " TURN " x.write(v, at);"},
    {"textures that rotate, written in the loop", "Target x = t[0], y = t[1], z = t[two]; for (uint n = 0; n < 5; n++) { if (n % 3 == layer) x.write(v, at); " TURN " }"},
    {"textures that rotate, written at a level", "Target x = t[0], y = t[1], z = t[two]; for (uint n = 0; n < 5; n++) { if (n % 3 == layer) x.write(v, at, two - 2); " TURN " }"},
};
static NSString *sourceOf(Way way) {
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\ntypedef texture2d<float, access::write> Target;\n"
        "static void put(array<Target, 3> t, uint layer, uint2 at, constant uint &two) { const float4 v = float4(1000 * (layer + 1) + 16 * at.y + at.x); %s }\n"
        "kernel void inKernel(array<Target, 3> t [[texture(0)]], constant uint &two [[buffer(0)]], uint3 p [[thread_position_in_grid]]) { put(t, p.z, p.xy, two); }\n"
        "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"
        "fragment void inFragment(array<Target, 3> t [[texture(0)]], constant uint &two [[buffer(0)]], float4 p [[position]]) { put(t, uint(p.y) / 16, uint2(p.xy) %% 16, two); }\n",
        reproUniqueComment(), way.body];
}
typedef struct { id<MTLComputePipelineState> kernel; id<MTLRenderPipelineState> fragment; } Pipelines;
static NSString *build(id<MTLDevice> device, Way way, Pipelines *pipelines) {
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:sourceOf(way) options:nil error:&error];
    if (!library) return error.localizedDescription;
    pipelines->kernel = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:&error];
    if (!pipelines->kernel) return error.localizedDescription;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"whole"], d.fragmentFunction = [library newFunctionWithName:@"inFragment"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    pipelines->fragment = [device newRenderPipelineStateWithDescriptor:d error:&error];
    return pipelines->fragment ? nil : error.localizedDescription;
}
static id<MTLTexture> newTexture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger height, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kSide height:height mipmapped:NO];
    d.usage = usage, d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}
static unsigned wrongTexels(id<MTLCommandQueue> queue, const Pipelines *pipelines, BOOL isKernel, NSError **error) {
    id<MTLDevice> device = queue.device;
    const uint32_t two = 2;
    id<MTLTexture> textures[kElements];
    id<MTLBuffer> zeros = [device newBufferWithLength:kSide * kRowBytes options:MTLResourceStorageModeShared], out = [device newBufferWithLength:kElements * kSide * kRowBytes options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> copies = [commands blitCommandEncoder];
    for (unsigned e = 0; e < kElements; e++) {
        textures[e] = newTexture(device, MTLPixelFormatR32Float, kSide, MTLTextureUsageShaderWrite);
        [copies copyFromBuffer:zeros sourceOffset:0 sourceBytesPerRow:kRowBytes sourceBytesPerImage:kSide * kRowBytes sourceSize:MTLSizeMake(kSide, kSide, 1)
            toTexture:textures[e] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
    [copies endEncoding];
    if (isKernel) {
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipelines->kernel];
        [e setTextures:textures withRange:NSMakeRange(0, kElements)], [e setBytes:&two length:sizeof two atIndex:0];
        [e dispatchThreads:MTLSizeMake(kSide, kSide, kElements) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [e endEncoding];
    } else {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = newTexture(device, MTLPixelFormatR8Unorm, kSide * kElements, MTLTextureUsageRenderTarget);
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:pipelines->fragment];
        [e setFragmentTextures:textures withRange:NSMakeRange(0, kElements)], [e setFragmentBytes:&two length:sizeof two atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
    }
    copies = [commands blitCommandEncoder];
    for (unsigned e = 0; e < kElements; e++)
        [copies copyFromTexture:textures[e] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
            toBuffer:out destinationOffset:e * kSide * kRowBytes destinationBytesPerRow:kRowBytes destinationBytesPerImage:kSide * kRowBytes];
    [copies endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    *error = commands.error;
    unsigned wrong = 0;
    for (unsigned e = 0; e < kElements; e++)
        for (unsigned y = 0; y < kSide; y++)
            for (unsigned x = 0; x < kSide; x++) wrong += ((const float *)((const char *)out.contents + (e * kSide + y) * kRowBytes))[x] != valueOf(e, x, y);
    return wrong;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(kBug, "no such GPU");
        enum { kCount = sizeof kWays / sizeof *kWays };
        Pipelines pipelines[kCount] = {};
        for (unsigned w = 0; w < kCount; w++) {
            NSString *fault = build(device, kWays[w], &pipelines[w]);
            if (fault) return FAIL(kBug, "%s: %s: doesn't build: %s", device.name.UTF8String, kWays[w].name, fault.UTF8String);
        }
        id<MTLCommandQueue> queue = [device newCommandQueue];
        unsigned faults = 0;
        NSString *first = nil;
        for (unsigned round = 0; round < kRounds; round++)
            for (unsigned w = 0; w < kCount; w++)
                for (int isKernel = 1; isKernel >= 0; isKernel--) @autoreleasepool {
                    NSError *error = nil;
                    const unsigned wrong = wrongTexels(queue, &pipelines[w], isKernel, &error);
                    if (error) return FAIL(kBug, "%s: %s: %s", device.name.UTF8String, kWays[w].name, error.localizedDescription.UTF8String);
                    if (!wrong) continue;
                    NSString *fault = [NSString stringWithFormat:@"%s in a %s: %u of %d texels wrong", kWays[w].name, isKernel ? "kernel" : "fragment function", wrong, kElements * kSide * kSide];
                    if (getenv("SHOW")) printf("%s\n", fault.UTF8String);
                    if (!faults++) first = fault;
                }
        if (faults) return FAIL(kBug, "%s: %u of %d runs wrong, first %s", device.name.UTF8String, faults, kRounds * kCount * 2, first.UTF8String);
        return PASS(kBug, "%s: every write in %d runs of %d shaders got to its texture", device.name.UTF8String, kRounds, kCount * 2);
    }
}
