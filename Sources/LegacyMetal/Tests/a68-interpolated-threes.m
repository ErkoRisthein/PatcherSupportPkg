// a68-interpolated-threes: AMD: a pixel function that interpolates an input of three numbers itself, interpolant<float3, ...> or half3, didn't build: the
// compiler service crashed ("interrupted connection"), whatever it asked for. MoltenVK writes such inputs for interpolateAtOffset, interpolateAtSample and
// interpolateAtCentroid in Vulkan's shaders. AMD's compiler looks the input's type up in a table of names that leaves out the threes. OCLP 3.0.0 alone does
// it, too. Fix: AMDTextureAtomics (threeInterpolatedNumbers).
// Checks: one to four numbers of float and half, with perspective and without, at the center, the centroid, two offsets and a sample, against numbers
// worked out here, and an ordinary float3 input beside them.
// Arguments: GPU name; BUILD=1 only builds them.
#import "repro.h"

enum { kSize = 8, kCorners = 3, kSamples = 4, kNumbers = 4, kSampleAsked = 2 };
static const float kTolerance = 0.02f;
static const char *const kScalars[] = {"float", "half"};
static const char *const kModes[] = {"perspective", "no_perspective"};
typedef enum { kCenter, kCentroid, kOffset, kComputedOffset, kSample, kPlaces } Place;
static const char *const kPlaceCode[kPlaces] = {"center()", "centroid()", "offset(float2(0.25, 0.75))", "offset(fract(in.position.yx * 0.3))", "sample(2)"};

// One big triangle over the whole picture, with a different w in every corner.
static const float kCorner[kCorners][2] = {{-1, -1}, {3, -1}, {-1, 3}}, kW[kCorners] = {1, 2, 4};
static const float kValues[kCorners][kNumbers] = {{-8, 7, 1, 3}, {8, -5, -7, 6}, {2, -8, 8, -6}}, kBeside[kCorners][3] = {{1, 5, -3}, {-6, 2, 7}, {4, -7, 0}};

static id<MTLDevice> device;

static NSString *typeName(unsigned scalar, unsigned numbers) { return [NSString stringWithFormat:numbers > 1 ? @"%s%u" : @"%s", kScalars[scalar], numbers]; }
static NSString *source(unsigned scalar, unsigned numbers, unsigned mode, Place place) {
    NSString *type = typeName(scalar, numbers), *swizzle = [@"xyzw" substringToIndex:numbers];
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Corner { float4 position, value, beside; };\n"
        "struct Out { float4 position [[position]]; %@ a [[user(a)]]; float3 beside [[user(b)]]; };\n"
        "struct In { float4 position [[position]]; interpolant<%@, interpolation::%s> a [[user(a)]]; float3 beside [[user(b), center_%s]]; };\n"
        "struct Colors { float4 a [[color(0)]], beside [[color(1)]]; };\n"
        "vertex Out v(uint i [[vertex_id]], const device Corner *c [[buffer(0)]]) { Out o; o.position = c[i].position; o.a = %@(c[i].value.%@); o.beside = c[i].beside.xyz; return o; }\n"
        "fragment Colors f(In in [[stage_in]]) { Colors c; c.a = 0; c.a.%@ = %@(in.a.interpolate_at_%s); c.beside = float4(in.beside, 1); return c; }\n",
        reproUniqueComment(), type, type, kModes[mode], kModes[mode], type, swizzle, swizzle, typeName(0, numbers), kPlaceCode[place]];
}
static MTLSamplePosition placeInPixel(Place place, unsigned x, unsigned y) {
    const MTLSamplePosition center = {0.5f, 0.5f};
    if (place == kOffset) return (MTLSamplePosition){0.25f, 0.75f};
    if (place == kComputedOffset) return (MTLSamplePosition){fmodf((y + 0.5f) * 0.3f, 1), fmodf((x + 0.5f) * 0.3f, 1)};
    if (place != kSample) return center;
    MTLSamplePosition positions[kSamples];
    [device getDefaultSamplePositions:positions count:kSamples];
    return positions[kSampleAsked];
}
static float interpolated(const float corners[kCorners], unsigned mode, unsigned x, unsigned y, MTLSamplePosition at) {
    const float right = (x + at.x) / kSize / 2, up = (kSize - y - at.y) / kSize / 2, share[kCorners] = {1 - right - up, right, up};
    float sum = 0, weights = 0;
    for (unsigned c = 0; c < kCorners; c++) {
        const float weight = mode ? share[c] : share[c] / kW[c];
        sum += weight * corners[c], weights += weight;
    }
    return sum / weights;
}

static id<MTLTexture> picture(NSUInteger samples) {
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:kSize height:kSize mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate, t.sampleCount = samples;
    if (samples > 1) t.textureType = MTLTextureType2DMultisample;
    return [device newTextureWithDescriptor:t];
}
static id<MTLRenderPipelineState> pipelineFor(id<MTLLibrary> library, NSUInteger samples, NSError **error) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"v"], d.fragmentFunction = [library newFunctionWithName:@"f"];
    d.colorAttachments[0].pixelFormat = d.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
    d.rasterSampleCount = samples;
    return [device newRenderPipelineStateWithDescriptor:d error:error];
}
static id<MTLBuffer> corners(void) {
    float c[kCorners][3][4];
    for (unsigned i = 0; i < kCorners; i++) {
        const float position[4] = {kCorner[i][0] * kW[i], kCorner[i][1] * kW[i], 0.5f * kW[i], kW[i]}, beside[4] = {kBeside[i][0], kBeside[i][1], kBeside[i][2], 0};
        memcpy(c[i][0], position, sizeof position), memcpy(c[i][1], kValues[i], sizeof kValues[i]), memcpy(c[i][2], beside, sizeof beside);
    }
    return [device newBufferWithBytes:c length:sizeof c options:MTLResourceStorageModeShared];
}
static id<MTLBuffer> drawn(id<MTLRenderPipelineState> pipeline, NSUInteger samples) {  // both pictures, one after the other
    enum { kRow = kSize * 8 * 4 };  // 256 bytes, which every GPU takes
    id<MTLBuffer> out = [device newBufferWithLength:2 * kRow * kSize options:MTLResourceStorageModeShared];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    id<MTLTexture> results[2];
    for (unsigned n = 0; n < 2; n++) {
        results[n] = picture(1);
        pass.colorAttachments[n].texture = samples > 1 ? picture(samples) : results[n];
        pass.colorAttachments[n].loadAction = MTLLoadActionClear;
        pass.colorAttachments[n].storeAction = samples > 1 ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
        if (samples > 1) pass.colorAttachments[n].resolveTexture = results[n];
    }
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline], [e setVertexBuffer:corners() offset:0 atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:kCorners];
    [e endEncoding];
    id<MTLBlitCommandEncoder> b = [commands blitCommandEncoder];
    for (unsigned n = 0; n < 2; n++)
        [b copyFromTexture:results[n] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1)
                  toBuffer:out destinationOffset:n * kRow * kSize destinationBytesPerRow:kRow destinationBytesPerImage:kRow * kSize];
    [b endEncoding];
    reproRun(commands);
    return out;
}
static NSString *firstWrong(id<MTLBuffer> out, unsigned numbers, unsigned mode, Place place) {
    const MTLSamplePosition center = {0.5f, 0.5f};
    for (unsigned picture = 0; picture < 2; picture++) for (unsigned y = 0; y < kSize; y++) for (unsigned x = 0; x < kSize; x++)
        for (unsigned n = 0; n < (picture ? 3 : numbers); n++) {
            const __fp16 *pixel = (const __fp16 *)((const char *)out.contents + (picture * kSize + y) * kSize * 8 * 4) + x * 4;
            float values[kCorners];
            for (unsigned c = 0; c < kCorners; c++) values[c] = picture ? kBeside[c][n] : kValues[c][n];
            const float wanted = interpolated(values, mode, x, y, picture ? center : placeInPixel(place, x, y));
            if (!(fabsf(pixel[n] - wanted) <= kTolerance))
                return [NSString stringWithFormat:@"%s number %u of pixel %u,%u is %.3f and not %.3f", picture ? "the ordinary input's" : "the interpolated", n, x, y, (float)pixel[n], wanted];
        }
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "a68-interpolated-threes";
        device = reproDevice(argc, argv, "AMD");
        if (!device) return SKIP(bug, "no such GPU");
        if (!device.supportsPullModelInterpolation) return SKIP(bug, "%s: pixel functions can't interpolate by themselves", device.name.UTF8String);
        const BOOL onlyBuilds = getenv("BUILD") != NULL;
        unsigned functions = 0, faults = 0;
        NSString *first = nil;
        for (unsigned scalar = 0; scalar < 2; scalar++) for (unsigned numbers = 1; numbers <= kNumbers; numbers++) for (unsigned mode = 0; mode < 2; mode++)
            for (Place place = kCenter; place < kPlaces; place++) @autoreleasepool {
                const NSUInteger samples = place == kSample ? kSamples : 1;
                NSError *error = nil;
                id<MTLLibrary> library = [device newLibraryWithSource:source(scalar, numbers, mode, place) options:nil error:&error];
                if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
                id<MTLRenderPipelineState> pipeline = pipelineFor(library, samples, &error);
                NSString *wrong = !pipeline ? error.localizedDescription : onlyBuilds ? nil : firstWrong(drawn(pipeline, samples), numbers, mode, place);
                functions++;
                if (!wrong) continue;
                faults++;
                if (getenv("VERBOSE")) printf("  %s, %s, %s: %s\n", typeName(scalar, numbers).UTF8String, kModes[mode], kPlaceCode[place], wrong.UTF8String);
                if (!first) first = [NSString stringWithFormat:@"%@, %s, at %s: %@", typeName(scalar, numbers), kModes[mode], kPlaceCode[place], wrong];
            }
        if (faults) return FAIL(bug, "%s: %u of %u pixel functions are wrong: %s", device.name.UTF8String, faults, functions, first.UTF8String);
        return PASS(bug, "%s: %u pixel functions that interpolate by themselves %s", device.name.UTF8String, functions, onlyBuilds ? "build" : "right");
    }
}
