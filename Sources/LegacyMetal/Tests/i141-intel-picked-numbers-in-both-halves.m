// i141-intel-picked-numbers-in-both-halves: on Ivy Bridge, half of a kernel's threads (16 to 31, 48 to 63) used another texture of an array than the one asked
// for, in size queries, samples with gradients, reads of multisampled and of writable textures; t[1].get_height() already did. iCBE sends each such
// message in two halves and loads the texture's number for the first only. Checks: each of these with fixed and picked elements; shaders only read.
// Fix: IntelTextureAtomics (countOneHalf; INTEL_PICKED_NUMBER_FIX=0). Argument: GPU name.
#import "repro.h"

enum { kThreads = 64, kWidth = 8, kHeight = 10, kValue = 100 };  // element k of an array is 2 * k rows higher and holds 100 + k; a buffer has 8 * (k + 1) texels
static const uint32_t kOne = 1;                                    // the shader compiler doesn't know it
typedef enum { kFlat, kSamples, kWritable, kBuffer } Kind;
typedef struct { Kind kind; NSUInteger count, place; } Array;
static const Array kArrays[] = {{kFlat, 3, 0}, {kSamples, 2, 3}, {kWritable, 2, 5}, {kBuffer, 2, 7}};
static NSString *const kArguments = @"array<texture2d<float>, 3> flat [[texture(0)]], array<texture2d_ms<float>, 2> samples [[texture(3)]], "
    "array<texture2d<float, access::read_write>, 2> writable [[texture(5)]], array<texture_buffer<float>, 2> buffers [[texture(7)]], array<sampler, 2> s [[sampler(0)]], "
    "constant uint &one [[buffer(1)]], device uint *out [[buffer(0)]], uint i [[thread_position_in_grid]]";

typedef struct { const char *body; uint32_t expected; } Way;
static const Way kWays[] = {
    {"flat[1].get_height()", 12},
    {"flat[(one + 1) % 3].get_height()", 14},
    {"flat[(one + 1) % 3].get_height() * 100 + flat[one].get_height()", 1412},
    {"(i >> 2 & 1 ? uint(flat[2].read(uint2(i & 3)).x) : flat[(one + 1) % 3].get_height() + 88)", 102},
    {"writable[1].get_height()", 12},
    {"writable[one].get_height()", 12},
    {"buffers[1].get_width()", 16},
    {"buffers[one].get_width()", 16},
    {"uint(flat[(one + 1) % 3].sample(s[0], float2(0.5), gradient2d(float2(0), float2(0))).x)", 102},
    {"uint(flat[1].sample(s[one], float2(1.5), gradient2d(float2(0), float2(0))).x)", 0},  // sampler 1 clamps to zero
    {"uint(samples[1].read(uint2(i & 3), i & 1).x)", 101},
    {"uint(samples[one].read(uint2(i & 3), i & 1).x)", 101},
    {"uint(writable[1].read(uint2(i & 3)).x)", 101},
    {"uint(writable[one].read(uint2(i & 3)).x)", 101},
    {"uint(flat[(one + 1) % 3].read(uint2(i & 3)).x)", 102},
    {"uint(buffers[one].read(i & 7).x)", 101},
};

static id<MTLTexture> bufferTexture(id<MTLDevice> device, NSUInteger element) {
    enum { kLength = 256 };
    id<MTLBuffer> buffer = [device newBufferWithLength:kLength options:MTLResourceStorageModeShared];
    for (unsigned k = 0; k < kLength / sizeof(float); k++) ((float *)buffer.contents)[k] = kValue + element;
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Float width:kWidth * (element + 1)
                                                                           resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
    return [buffer newTextureWithDescriptor:d offset:0 bytesPerRow:kLength];
}
static id<MTLTexture> clearedTexture(id<MTLCommandBuffer> commands, Kind kind, NSUInteger element) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:kWidth height:kHeight + 2 * element mipmapped:NO];
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    if (kind == kSamples) d.textureType = MTLTextureType2DMultisample, d.sampleCount = 4;
    if (kind == kWritable) d.usage |= MTLTextureUsageShaderWrite;
    id<MTLTexture> texture = [commands.device newTextureWithDescriptor:d];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(kValue + element, 0, 0, 0);
    [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
    return texture;
}
static NSArray<id<MTLTexture>> *newTextures(id<MTLCommandQueue> queue) {
    NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    for (unsigned a = 0; a < sizeof kArrays / sizeof *kArrays; a++)
        for (NSUInteger k = 0; k < kArrays[a].count; k++)
            [textures addObject:kArrays[a].kind == kBuffer ? bufferTexture(queue.device, k) : clearedTexture(commands, kArrays[a].kind, k)];
    [commands commit];
    [commands waitUntilCompleted];
    return textures;
}
static NSString *faultOf(id<MTLCommandQueue> queue, NSArray<id<MTLTexture>> *textures, Way way) {
    id<MTLDevice> device = queue.device;
    NSError *error = nil;
    NSString *source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nkernel void run(%@) { out[i] = %s; }\n", reproUniqueComment(), kArguments, way.body];
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    id<MTLComputePipelineState> pipeline = library ? [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"run"] error:&error] : nil;
    if (!pipeline) return [NSString stringWithFormat:@"%s doesn't build: %@", way.body, error.localizedDescription];
    id<MTLBuffer> out = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
    [e setComputePipelineState:pipeline];
    for (NSUInteger k = 0; k < textures.count; k++) [e setTexture:textures[k] atIndex:k];
    MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];
    [e setSamplerState:[device newSamplerStateWithDescriptor:s] atIndex:0];
    s.sAddressMode = s.tAddressMode = MTLSamplerAddressModeClampToZero;
    [e setSamplerState:[device newSamplerStateWithDescriptor:s] atIndex:1];
    [e setBuffer:out offset:0 atIndex:0];
    [e setBytes:&kOne length:sizeof kOne atIndex:1];
    [e dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(kThreads, 1, 1)];
    [e endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    const uint32_t *values = out.contents;
    uint32_t wrong = 0, first = 0;
    for (uint32_t i = kThreads; i-- > 0;) if (values[i] != way.expected) wrong++, first = i;
    return wrong ? [NSString stringWithFormat:@"%s: %u of %u threads, first %u: %u, not %u", way.body, wrong, kThreads, first, values[first], way.expected] : nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i141-intel-picked-numbers-in-both-halves";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        if (device.readWriteTextureSupport == MTLReadWriteTextureTierNone) return SKIP(bug, "no read_write textures");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        NSArray<id<MTLTexture>> *textures = newTextures(queue);
        const unsigned count = sizeof kWays / sizeof *kWays;
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        for (unsigned k = 0; k < count; k++) {
            NSString *fault = faultOf(queue, textures, kWays[k]);
            if (fault) [faults addObject:fault];
            if (fault && getenv("SHOW")) printf("%s\n", fault.UTF8String);
        }
        if (faults.count) return FAIL(bug, "%s: %lu of %u kernels wrong, first %s", device.name.UTF8String, (unsigned long)faults.count, count, faults[0].UTF8String);
        return PASS(bug, "%s: %u kernels used the right texture in all threads", device.name.UTF8String, count);
    }
}
