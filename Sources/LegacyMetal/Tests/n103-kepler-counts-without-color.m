// n103-kepler-counts-without-color: after a pass that clears its color, visibility results of small draws that write no color (mask 0, a fragment
// function that returns nothing, or none), in passes without depth, were 0 on Kepler, or only the 16x16 tiles the draw covers were counted, with float,
// integer and A8Unorm targets, and with others too when the pipeline has no color output. While it tests after the fragment function, the GPU doesn't
// count such samples, and it left that mode only after 512 pixels of draws.
// Runs passes that clear, load or don't care, one after another in one or in several command buffers, or as parts of parallel passes, with ordinary,
// masked and discarding draws and rectangles or points of several sizes; every count must be the draw's samples.
// Fix: LegacyMetalCompat, item 109, LEGACY_METAL_KEPLER_VISIBILITY_EARLY. Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kSide = 64, kSizes = 9, kPasses = 12, kSlots = kPasses * 2 };
static NSString *const kSource = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct Out { float4 position [[position]]; float size [[point_size]]; };\n"
    "vertex float4 rectangle(uint i [[vertex_id]], constant float &size [[buffer(0)]]) {\n"
    "    const float2 at = float2(i == 1 || i == 2 || i == 4, i == 2 || i == 4 || i == 5) * size / 32;\n"
    "    return float4(at.x - 1, 1 - at.y, 0.5, 1);\n"
    "}\n"
    "vertex Out dot(constant float &size [[buffer(0)]]) { return {float4(0, 0, 0.5, 1), size}; }\n"
    "fragment float4 floats() { return 1; }\n"
    "fragment uint4 uints() { return 1; }\n"
    "fragment void nothing() {}\n"
    "fragment float4 floatsDiscarding(float4 at [[position]]) { if (at.x < 0) discard_fragment(); return 1; }\n"
    "fragment uint4 uintsDiscarding(float4 at [[position]]) { if (at.x < 0) discard_fragment(); return 1; }\n";

int main(int argc, char **argv) { @autoreleasepool {
    const char *const bug = "n103-kepler-counts-without-color";
    id<MTLDevice> device = reproDevice(argc, argv, "NVIDIA");
    if (!device) return SKIP(bug, "no such GPU");
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s", error.localizedDescription.UTF8String);
    static const struct { MTLPixelFormat format; const char *name; BOOL uints; int samples; } kFormats[] = {
        {MTLPixelFormatR32Float, "R32Float", NO, 1}, {MTLPixelFormatRGBA16Float, "RGBA16Float", NO, 1}, {MTLPixelFormatA8Unorm, "A8Unorm", NO, 1}, {MTLPixelFormatRGBA32Uint, "RGBA32Uint", YES, 1},
        {MTLPixelFormatRG11B10Float, "RG11B10Float", NO, 1}, {MTLPixelFormatRGBA8Unorm, "RGBA8Unorm", NO, 1}, {MTLPixelFormatRGBA16Float, "RGBA16Float", NO, 4}};
    static const int kSizeOf[kSizes] = {1, 2, 4, 8, 15, 16, 17, 24, 40};
    static const MTLLoadAction kLoads[3] = {MTLLoadActionClear, MTLLoadActionLoad, MTLLoadActionDontCare};
    id<MTLCommandQueue> queue = [device newCommandQueue];
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (size_t f = 0; f < sizeof kFormats / sizeof *kFormats; f++) for (int points = 0; points < 2; points++) {
        const int samples = kFormats[f].samples;
        NSMutableArray<id<MTLRenderPipelineState>> *pipelines = [NSMutableArray array];
        for (int k = 0; k < 5; k++) {  // 0 writes nothing (mask 0), 1 writes, 2 writes nothing and may discard, 3 returns nothing, 4 has no fragment function
            MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
            p.vertexFunction = [library newFunctionWithName:points ? @"dot" : @"rectangle"];
            if (k == 3) p.fragmentFunction = [library newFunctionWithName:@"nothing"];
            else if (k < 3) p.fragmentFunction = [library newFunctionWithName:[kFormats[f].uints ? @"uints" : @"floats" stringByAppendingString:k == 2 ? @"Discarding" : @""]];
            p.colorAttachments[0].pixelFormat = kFormats[f].format, p.colorAttachments[0].writeMask = k == 1 ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
            p.rasterSampleCount = (NSUInteger)samples;
            id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:p error:&error];
            if (!pipeline) return FAIL(bug, "%s", error.localizedDescription.UTF8String);
            [pipelines addObject:pipeline];
        }
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kFormats[f].format width:kSide height:kSide mipmapped:NO];
        d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget;
        if (samples > 1) d.textureType = MTLTextureType2DMultisample, d.sampleCount = (NSUInteger)samples;
        id<MTLTexture> texture = [device newTextureWithDescriptor:d];
        for (int way = 0; way < 3; way++) for (int s = 0; s < kSizes; s++) @autoreleasepool {  // way: a command buffer each, one for all, parallel passes
            id<MTLBuffer> counts = [device newBufferWithLength:kSlots * 8 options:MTLResourceStorageModeShared];
            memset(counts.contents, 0xff, kSlots * 8);
            id<MTLCommandBuffer> commands = nil;
            for (int i = 0; i < kPasses; i++) {
                if (!commands) commands = [queue commandBuffer];
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = texture, pass.colorAttachments[0].loadAction = i < 2 ? MTLLoadActionClear : kLoads[i % 5 % 3];
                pass.colorAttachments[0].storeAction = MTLStoreActionStore, pass.visibilityResultBuffer = counts;
                id<MTLParallelRenderCommandEncoder> parallel = way == 2 ? [commands parallelRenderCommandEncoderWithDescriptor:pass] : nil;
                id<MTLRenderCommandEncoder> encoder = way == 2 ? nil : [commands renderCommandEncoderWithDescriptor:pass];
                const float size = kSizeOf[s];
                for (int j = 0; j < 2; j++) {  // the second draw always writes nothing
                    if (parallel) encoder = [parallel renderCommandEncoder];
                    [encoder setVertexBytes:&size length:sizeof size atIndex:0];
                    [encoder setRenderPipelineState:pipelines[j ? (NSUInteger)(i % 3 ? 2 + i % 3 : 0) : (NSUInteger)(i * 7 % 4 % 3)]];
                    [encoder setVisibilityResultMode:MTLVisibilityResultModeCounting offset:(NSUInteger)(i * 2 + j) * 8];
                    if (points) [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:1];
                    else [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                    if (parallel) [encoder endEncoding];
                }
                if (parallel) [parallel endEncoding];
                else [encoder endEncoding];
                if (way == 0 || i == kPasses - 1) {
                    [commands commit];
                    [commands waitUntilCompleted];
                    if (commands.error) return FAIL(bug, "%s", commands.error.localizedDescription.UTF8String);
                    commands = nil;
                }
            }
            const uint64_t expected = (uint64_t)(kSizeOf[s] * kSizeOf[s] * samples), *const found = counts.contents;
            for (int i = 0; i < kSlots; i++, checks++)
                if (found[i] != expected && !failures++)
                    first = [NSString stringWithFormat:@"%s, %d sample(s), %s of %d, %s: draw %d of pass %d counted %llu, not %llu", kFormats[f].name, samples, points ? "a point" : "a square", kSizeOf[s],
                                                       way == 0 ? "several command buffers" : way == 1 ? "one command buffer" : "parallel passes", i % 2, i / 2, found[i], expected];
        }
    }
    if (failures) return FAIL(bug, "%s: %d of %d counts wrong, first %s", device.name.UTF8String, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d counts of draws with and without color right", device.name.UTF8String, checks);
}}
