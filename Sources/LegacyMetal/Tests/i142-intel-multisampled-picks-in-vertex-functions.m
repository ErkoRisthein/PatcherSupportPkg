// i142-intel-multisampled-picks-in-vertex-functions: in vertex functions, as soon as anything was picked from an array of multisampled textures at run time,
// also a size, every read from the array took its last texture, fixed elements too. iCBE never sets the register that should hold the element's number.
// Checks: fixed and picked reads, sizes and both together, beside picks from an array of plain textures; the shaders only read, one vertex each.
// Fix: IntelTextureAtomics (accessesToPickedElements branches for each element). Argument: GPU name.
#import "repro.h"

enum { kVertices = 64, kTextures = 3, kWidth = 8, kHeight = 8, kSamples = 4, kValue = 1000 };  // element k is 4 * k rows higher and holds 1000 * (k + 1)
static const uint32_t kOne = 1;                                                               // the shader compiler doesn't know it
typedef struct { const char *body, *expected; } Way;
#define READ(ELEMENT) "samples[" ELEMENT "].read(uint2(i & 7, i >> 3), i & 3).x"
static const Way kWays[] = {
    {READ("1"), "2000"},
    {READ("i % 3"), "1000 + i % 3 * 1000"},
    {READ("one"), "2000"},
    {READ("(one + 1) % 3") " + " READ("0"), "4000"},
    {READ("1") " + samples[i % 3].get_height()", "2008 + i % 3 * 4"},
    {READ("0") " + samples[one].get_num_samples()", "1004"},
    {READ("i % 3") " + samples[(i + 1) % 3].get_width()", "1008 + i % 3 * 1000"},
    {READ("1") " + flat[i % 3].read(uint2(i & 7, 0)).x", "3000 + i % 3 * 1000"},
    {READ("i % 3") " + flat[(i + 1) % 3].read(uint2(i & 7, 0)).x", "1000 + i % 3 * 1000 + 1000 + (i + 1) % 3 * 1000"},
    {"(i >> 3 & 1 ? " READ("i % 3") " : " READ("2") ")", "i >> 3 & 1 ? 1000 + i % 3 * 1000 : 3000"},
};
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\nstruct Out { float4 p [[position]]; float size [[point_size]]; };\n"
    "vertex Out run(uint i [[vertex_id]], array<texture2d_ms<uint>, 3> samples [[texture(0)]], array<texture2d<uint>, 3> flat [[texture(3)]], constant uint &one [[buffer(1)]],\n"
    "               device uint *out [[buffer(0)]]) { out[i * 2] = %s; out[i * 2 + 1] = %s; return {float4(0, 0, 0, 1), 1}; }\n"
    "fragment float4 white() { return 1; }\n";

static id<MTLTexture> clearedTexture(id<MTLCommandBuffer> commands, BOOL isMultisampled, NSUInteger element) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kWidth height:kHeight + 4 * element mipmapped:NO];
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    if (isMultisampled) d.textureType = MTLTextureType2DMultisample, d.sampleCount = kSamples;
    id<MTLTexture> texture = [commands.device newTextureWithDescriptor:d];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(kValue * (element + 1), 0, 0, 0);
    [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
    return texture;
}
static NSString *faultOf(id<MTLCommandQueue> queue, NSArray<id<MTLTexture>> *textures, Way way) {
    id<MTLDevice> device = queue.device;
    NSError *error = nil;
    NSString *source = [reproUniqueComment() stringByAppendingFormat:kSource, way.body, way.expected];
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"run"], d.fragmentFunction = [library newFunctionWithName:@"white"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pipeline = library ? [device newRenderPipelineStateWithDescriptor:d error:&error] : nil;
    if (!pipeline) return [NSString stringWithFormat:@"%s doesn't build: %@", way.body, error.localizedDescription];
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kWidth height:kHeight mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLBuffer> out = [device newBufferWithLength:kVertices * 8 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    for (NSUInteger k = 0; k < textures.count; k++) [e setVertexTexture:textures[k] atIndex:k];
    [e setVertexBuffer:out offset:0 atIndex:0];
    [e setVertexBytes:&kOne length:sizeof kOne atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kVertices];
    [e endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.error) return [NSString stringWithFormat:@"%s: %@", way.body, commands.error.localizedDescription];
    const uint32_t *values = out.contents;
    uint32_t wrong = 0, first = 0;
    for (uint32_t i = kVertices; i-- > 0;) if (!values[i * 2 + 1] || values[i * 2] != values[i * 2 + 1]) wrong++, first = i;
    return wrong ? [NSString stringWithFormat:@"%s: %u of %u vertices, first %u: %u, not %u", way.body, wrong, kVertices, first, values[first * 2], values[first * 2 + 1]] : nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i142-intel-multisampled-picks-in-vertex-functions";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        if (![device supportsTextureSampleCount:kSamples]) return SKIP(bug, "no 4x multisampling");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
        for (NSUInteger k = 0; k < 2 * kTextures; k++) [textures addObject:clearedTexture(commands, k < kTextures, k % kTextures)];
        [commands commit];
        [commands waitUntilCompleted];
        const unsigned count = sizeof kWays / sizeof *kWays;
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        for (unsigned k = 0; k < count; k++) {
            NSString *fault = faultOf(queue, textures, kWays[k]);
            if (fault) [faults addObject:fault];
            if (fault && getenv("SHOW")) printf("%s\n", fault.UTF8String);
        }
        if (faults.count) return FAIL(bug, "%s: %lu of %u vertex functions wrong, first %s", device.name.UTF8String, (unsigned long)faults.count, count, faults[0].UTF8String);
        return PASS(bug, "%s: %u vertex functions read the right multisampled texture", device.name.UTF8String, count);
    }
}
