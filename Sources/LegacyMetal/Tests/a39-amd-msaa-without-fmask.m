// a39-amd-msaa-without-fmask: shaders must read every sample of a multisample texture that has no FMASK. The AMD driver describes a
// texture's FMASK to shaders only if it has one, which depth and stencil never do. On the FirePro D300 and D500, reads of the others
// reset the GPU. The R9 M370X passes with and without the fix, so there this test only shows that the fix does no harm.
// Depth comes first, while the driver has described nothing yet; then the same once color textures with an FMASK have come and
// gone. Each texture is read by a kernel and, only if that was right, by a fragment function.
// Fix: AMDBronzeCompat item 16. From turbogizzmo's AMDMTLFix and etho-ya's report. Argument: GPU name.
#import "repro.h"

static const char *const bug = "a39-amd-msaa-without-fmask";
enum { kSide = 16, kMaxSamples = 8 };

static NSString *const common = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 fullScreen(uint id [[vertex_id]]) { float2 p = float2((id << 1) & 2, id & 2); return float4(p * 2 - 1, 0, 1); }\n"
    "static float valueOf(uint sample, uint2 at) { return float(sample * 16 + (at.x + at.y * 3) % 16 + 1) / 255; }\n"
    "struct Depth { float depth [[depth(any)]]; };\n"
    "fragment Depth drawDepth(float4 at [[position]], uint sample [[sample_id]]) { return { valueOf(sample, uint2(at.xy)) }; }\n"
    "fragment float4 drawColor(float4 at [[position]], uint sample [[sample_id]]) { return valueOf(sample, uint2(at.xy)); }\n"
    // Draws only into every other sample: the hardware then keeps two colors and an FMASK that says which sample has which
    "struct Half { float4 color [[color(0)]]; uint mask [[sample_mask]]; };\n"
    "fragment Half drawEveryOtherSample() { return { float4(1), 0xaa }; }\n"
    "struct Only { uint mask [[sample_mask]]; };\n"
    "fragment Only drawOneSample(constant uint &sample [[buffer(0)]]) { return { 1u << sample }; }\n";
static NSString *const readers = @"kernel void readInKernel(TEXTURE t [[texture(0)]], device float *o [[buffer(0)]], uint3 at [[thread_position_in_grid]]) {\n"
    "    o[(at.y * 16 + at.x) * 8 + at.z] = float4(t.read(at.xy, at.z)).x / SCALE;\n"
    "}\n"
    "fragment void readInFragment(float4 at [[position]], TEXTURE t [[texture(0)]], device float *o [[buffer(0)]]) {\n"
    "    uint2 p = uint2(at.xy);\n"
    "    for (uint i = 0; i < t.get_num_samples(); i++) o[(p.y * 16 + p.x) * 8 + i] = float4(t.read(p, i)).x / SCALE;\n"
    "}\n";

typedef NS_ENUM(int, Kind) { kColorTexture, kDepthTexture, kStencilTexture };
static const char *const kindNames[] = {"color", "depth", "stencil"};
static const MTLPixelFormat formats[] = {MTLPixelFormatRGBA8Unorm, MTLPixelFormatDepth32Float, MTLPixelFormatStencil8};

static uint32_t stencilOf(NSUInteger sample) { return (uint32_t)sample * 16 + 1; }  // one value per sample, the same in the whole texture
static float expected(Kind kind, NSUInteger sample, int x, int y) {
    return kind == kStencilTexture ? stencilOf(sample) / 255.0f : (sample * 16 + (x + y * 3) % 16 + 1) / 255.0f;
}

static id<MTLTexture> multisampled(id<MTLDevice> device, MTLPixelFormat format, NSUInteger samples) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kSide height:kSide mipmapped:NO];
    descriptor.textureType = MTLTextureType2DMultisample;
    descriptor.sampleCount = samples;
    descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    descriptor.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:descriptor];
}

static id<MTLRenderPipelineState> drawing(id<MTLLibrary> library, NSString *fragment, Kind kind, NSUInteger samples) {
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:@"fullScreen"];
    descriptor.fragmentFunction = [library newFunctionWithName:fragment];
    if (kind == kDepthTexture) descriptor.depthAttachmentPixelFormat = formats[kind];
    else if (kind == kStencilTexture) descriptor.stencilAttachmentPixelFormat = formats[kind];
    else descriptor.colorAttachments[0].pixelFormat = formats[kind];
    descriptor.rasterSampleCount = samples;
    NSError *error = nil;
    id<MTLRenderPipelineState> state = [library.device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (!state) fprintf(stderr, "%s: %s\n", fragment.UTF8String, error.localizedDescription.UTF8String);
    return state;
}

static void fill(id<MTLCommandBuffer> commands, id<MTLTexture> texture, Kind kind, id<MTLRenderPipelineState> pipeline) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassAttachmentDescriptor *target = kind == kDepthTexture ? (id)pass.depthAttachment : kind == kStencilTexture ? (id)pass.stencilAttachment : (id)pass.colorAttachments[0];
    target.texture = texture;
    target.loadAction = MTLLoadActionClear;
    target.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    if (kind != kColorTexture) {
        MTLDepthStencilDescriptor *always = [MTLDepthStencilDescriptor new];
        always.depthCompareFunction = MTLCompareFunctionAlways;
        always.depthWriteEnabled = kind == kDepthTexture;
        if (kind == kStencilTexture) {
            MTLStencilDescriptor *replace = [MTLStencilDescriptor new];
            replace.depthStencilPassOperation = MTLStencilOperationReplace;
            always.frontFaceStencil = always.backFaceStencil = replace;
        }
        [encoder setDepthStencilState:[texture.device newDepthStencilStateWithDescriptor:always]];
    }
    for (uint32_t draw = 0; draw < (kind == kStencilTexture ? texture.sampleCount : 1); draw++) {
        if (kind == kStencilTexture) {
            [encoder setStencilReferenceValue:stencilOf(draw)];
            [encoder setFragmentBytes:&draw length:sizeof draw atIndex:0];
        }
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [encoder endEncoding];
}

static NSString *wrongSample(id<MTLBuffer> buffer, Kind kind, NSUInteger samples) {
    const float *read = buffer.contents;
    for (int y = 0; y < kSide; y++) for (int x = 0; x < kSide; x++) for (NSUInteger i = 0; i < samples; i++) {
        float value = read[(y * kSide + x) * kMaxSamples + i];
        if (!(fabsf(value - expected(kind, i, x, y)) < 0.6f / 255))
            return [NSString stringWithFormat:@"sample %lu at %d,%d is %.1f, not %.1f", (unsigned long)i, x, y, value * 255, expected(kind, i, x, y) * 255];
    }
    return nil;
}

// nil if a kernel and a fragment function read what was drawn into the texture
static NSString *readBack(id<MTLCommandQueue> queue, id<MTLLibrary> library, id<MTLTexture> texture, Kind kind) {
    id<MTLDevice> device = queue.device;
    NSUInteger samples = texture.sampleCount;
    NSError *error = nil;
    id<MTLRenderPipelineState> draw = drawing(library, kind == kDepthTexture ? @"drawDepth" : kind == kStencilTexture ? @"drawOneSample" : @"drawColor", kind, samples);
    id<MTLComputePipelineState> kernel = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"readInKernel"] error:&error];
    MTLRenderPipelineDescriptor *reading = [MTLRenderPipelineDescriptor new];
    reading.vertexFunction = [library newFunctionWithName:@"fullScreen"];
    reading.fragmentFunction = [library newFunctionWithName:@"readInFragment"];
    reading.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    id<MTLRenderPipelineState> fragment = [device newRenderPipelineStateWithDescriptor:reading error:&error];
    if (!draw || !kernel || !fragment) return [NSString stringWithFormat:@"no pipeline: %@", error.localizedDescription];

    id<MTLBuffer> result = [device newBufferWithLength:kSide * kSide * kMaxSamples * sizeof(float) options:MTLResourceStorageModeShared];
    memset(result.contents, 0xff, result.length);
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    fill(commands, texture, kind, draw);
    id<MTLComputeCommandEncoder> compute = [commands computeCommandEncoder];
    [compute setComputePipelineState:kernel];
    [compute setTexture:texture atIndex:0];
    [compute setBuffer:result offset:0 atIndex:0];
    [compute dispatchThreads:MTLSizeMake(kSide, kSide, samples) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [compute endEncoding];
    if (!reproRun(commands)) return @"the kernel's command buffer failed";
    NSString *wrong = wrongSample(result, kind, samples);
    if (wrong) return [@"kernel: " stringByAppendingString:wrong];

    memset(result.contents, 0xff, result.length);
    MTLTextureDescriptor *plain = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:kSide height:kSide mipmapped:NO];
    plain.usage = MTLTextureUsageRenderTarget;
    plain.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:plain];
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:fragment];
    [encoder setFragmentTexture:texture atIndex:0];
    [encoder setFragmentBuffer:result offset:0 atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    if (!reproRun(commands)) return @"the fragment function's command buffer failed";
    wrong = wrongSample(result, kind, samples);
    return wrong ? [@"fragment function: " stringByAppendingString:wrong] : nil;
}

// Color textures whose FMASK isn't the plain order, made, drawn into and given back, so that their resource indices are used again
static BOOL leaveOldFmasks(id<MTLCommandQueue> queue, id<MTLLibrary> library, NSUInteger samples) {
    @autoreleasepool {
        id<MTLRenderPipelineState> everyOther = drawing(library, @"drawEveryOtherSample", kColorTexture, samples);
        if (!everyOther) return NO;
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        for (int i = 0; i < 32; i++) fill(commands, multisampled(queue.device, formats[kColorTexture], samples), kColorTexture, everyOther);
        return reproRun(commands);
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> device = reproDevice(argc, argv, "AMD");
        if (!device) return SKIP(bug, "no such GPU");
        const char *name = device.name.UTF8String;
        id<MTLLibrary> libraries[3];
        NSString *const types[] = {@"texture2d_ms<float>", @"depth2d_ms<float>", @"texture2d_ms<uint>"}, *const scales[] = {@"1", @"1", @"255"};
        for (Kind kind = kColorTexture; kind <= kStencilTexture; kind++) {
            NSString *source = [[readers stringByReplacingOccurrencesOfString:@"TEXTURE" withString:types[kind]] stringByReplacingOccurrencesOfString:@"SCALE" withString:scales[kind]];
            NSError *error = nil;
            libraries[kind] = [device newLibraryWithSource:[NSString stringWithFormat:@"%@%@%@", reproUniqueComment(), common, source] options:nil error:&error];
            if (!libraries[kind]) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        }
        id<MTLCommandQueue> queue = [device newCommandQueue];
        int textures = 0;
        const Kind order[] = {kStencilTexture, kDepthTexture, kColorTexture};
        for (int afterOldFmasks = 0; afterOldFmasks < 2; afterOldFmasks++)
            for (int k = 0; k < 3; k++)
                for (NSUInteger samples = 2; samples <= kMaxSamples; samples *= 2) {
                    if (![device supportsTextureSampleCount:samples]) continue;
                    const Kind kind = order[k];
                    if (afterOldFmasks && !leaveOldFmasks(queue, libraries[kColorTexture], samples)) return FAIL(bug, "%s: drawing the color textures failed", name);
                    for (int i = 0; i < (afterOldFmasks ? 40 : 1); i++) @autoreleasepool {
                        NSString *wrong = readBack(queue, libraries[kind], multisampled(device, formats[kind], samples), kind);
                        if (wrong) return FAIL(bug, "%s: %lux %s %s: %s", name, (unsigned long)samples, kindNames[kind],
                                               afterOldFmasks ? "after color textures" : "in a new program", wrong.UTF8String);
                        textures++;
                    }
                }
        return PASS(bug, "%s: kernels and fragment functions read every sample of %d stencil, depth and color textures", name, textures);
    }
}
