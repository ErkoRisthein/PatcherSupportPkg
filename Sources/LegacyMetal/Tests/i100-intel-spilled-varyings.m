// i100-intel-spilled-varyings: a fragment function that keeps more values than the GPU has registers must still get its varyings right.
// Out of registers, iCBE keeps some values in scratch memory and drops the saves nobody loads again. Of a load that fills two registers it
// only counted the first, so the barycentric coordinates came back half as another thread's leftovers (INTEL_KEEP_SAVES_FIX), and with the
// allocator INTEL_DISPLACE_FIX avoids still more went wrong. dEQP's ubo.random failed on it now and then in WebGL 2.
// Checks: 40 to 280 values that live until the end, 1 to 4 varyings with a gradient, read at the end only or at the start too, in the three
// math modes; every pixel against the plane the vertices span. Argument: GPU name.
#import "repro.h"

enum { kWidth = 64, kHeight = 32, kConstants = 512 };
static const int kValues[] = {40, 90, 120, 150, 180, 200, 240, 280}, kVaryings[] = {1, 2, 3, 4};
typedef struct { const char *name; NSInteger mode; } Math;  // MTLMathMode, macOS 15
static const Math kMaths[] = {{"safe", 0}, {"relaxed", 1}, {"fast", 2}};
#define COUNT(array) ((int)(sizeof array / sizeof *array))

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLBuffer> constants;  // constants[i] is i

static NSString *source(int values, int varyings, BOOL readsEarly) {
    NSMutableString *s = [NSMutableString stringWithString:@"#include <metal_stdlib>\nusing namespace metal;\nstruct V { float4 position [[position]];"];
    for (int i = 0; i < varyings; i++) [s appendFormat:@" float2 u%d;", i];
    [s appendFormat:@" };\nvertex V corner(uint id [[vertex_id]]) {\n    V v;\n    v.position = float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);\n"
                     "    float2 pixel = (v.position.xy * float2(0.5, -0.5) + 0.5) * float2(%d, %d);\n", kWidth, kHeight];
    for (int i = 0; i < varyings; i++) [s appendFormat:@"    v.u%d = pixel * %d + %d;\n", i, i + 1, i * 3];
    [s appendFormat:@"    return v;\n}\nfragment float4 manyValues(V v [[stage_in]], constant float *c [[buffer(0)]]) {\n    float early = %s;\n",
                    readsEarly ? "v.u0.x * 1e-7" : "c[0]"];
    for (int i = 0; i < values; i++)
        [s appendFormat:@"    float x%d = fabs(c[%d] - %d.0%s) < 0.05 ? 1.0 : 0.0;\n", i, i, i, i % 7 ? "" : " + early"];
    [s appendString:@"    float product = 1;\n"];
    for (int i = 0; i < values; i++) [s appendFormat:@"    product *= x%d;\n", i * 37 % values];  // 37 divides none of kValues
    [s appendString:@"    float2 sum = 0;\n"];
    for (int i = 0; i < varyings; i++) [s appendFormat:@"    sum += v.u%d;\n", i];
    [s appendString:@"    return float4(product, sum, 1);\n}\n"];
    return s;
}

static id<MTLRenderPipelineState> newPipeline(NSString *text, Math math, NSError **error) {
    MTLCompileOptions *options = [MTLCompileOptions new];
    if ([options respondsToSelector:sel_registerName("setMathMode:")]) [options setValue:@(math.mode) forKey:@"mathMode"];
    else options.fastMathEnabled = math.mode != 0;
    id<MTLLibrary> library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:text] options:options error:error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"corner"];
    d.fragmentFunction = [library newFunctionWithName:@"manyValues"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    return library ? [dev newRenderPipelineStateWithDescriptor:d error:error] : nil;
}

static int wrongPixels(id<MTLRenderPipelineState> pipeline, int varyings) {  // -1: the GPU failed
    const NSUInteger row = kWidth * 4 * sizeof(float);
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:kWidth height:kHeight mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:d];
    id<MTLBuffer> pixels = [dev newBufferWithLength:row * kHeight options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> render = [commands renderCommandEncoderWithDescriptor:pass];
    [render setRenderPipelineState:pipeline];
    [render setFragmentBuffer:constants offset:0 atIndex:0];
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render endEncoding];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kWidth, kHeight, 1)
                 toBuffer:pixels destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * kHeight];
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.error) return -1;
    int wrong = 0;
    for (int y = 0; y < kHeight; y++) for (int x = 0; x < kWidth; x++) {
        const float *got = (const float *)pixels.contents + (y * kWidth + x) * 4;
        float across = 0, down = 0;
        for (int i = 0; i < varyings; i++) across += (x + 0.5f) * (i + 1) + i * 3, down += (y + 0.5f) * (i + 1) + i * 3;
        wrong += got[0] != 1 || !(fabsf(got[1] - across) < 0.05f) || !(fabsf(got[2] - down) < 0.05f);  // NaN is wrong too
    }
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "i100-intel-spilled-varyings";
        dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        queue = [dev newCommandQueue];
        constants = [dev newBufferWithLength:kConstants * sizeof(float) options:MTLResourceStorageModeShared];
        for (int i = 0; i < kConstants; i++) ((float *)constants.contents)[i] = i;
        int shaders = 0, wrongShaders = 0;
        NSString *first = nil;
        for (int m = 0; m < COUNT(kMaths); m++) for (int n = 0; n < COUNT(kValues); n++) for (int k = 0; k < COUNT(kVaryings); k++) for (int early = 0; early < 2; early++) @autoreleasepool {
            NSError *error = nil;
            id<MTLRenderPipelineState> pipeline = newPipeline(source(kValues[n], kVaryings[k], early), kMaths[m], &error);
            const int wrong = pipeline ? wrongPixels(pipeline, kVaryings[k]) : -1;
            shaders++;
            if (!wrong) continue;
            wrongShaders++;
            NSString *what = [NSString stringWithFormat:@"%d values, %d varying(s) read %s, %s math: %@", kValues[n], kVaryings[k], early ? "early too" : "at the end",
                              kMaths[m].name, !pipeline ? error.localizedDescription : wrong < 0 ? @"the GPU failed" : [NSString stringWithFormat:@"%d of %d pixels wrong", wrong, kWidth * kHeight]];
            if (getenv("SHOW")) printf("%s\n", what.UTF8String);
            if (!first) first = what;
        }
        if (wrongShaders) return FAIL(bug, "%s: %d of %d shaders wrong, first %s", dev.name.UTF8String, wrongShaders, shaders, first.UTF8String);
        return PASS(bug, "%s: varyings right in %d shaders with up to %d values", dev.name.UTF8String, shaders, kValues[COUNT(kValues) - 1]);
    }
}
