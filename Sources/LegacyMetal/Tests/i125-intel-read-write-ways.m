// i125-intel-read-write-ways: the compiler adapter reads a read_write texture through the GPU's data port or through the sampler (n91), and
// LegacyMetalCompat tells which with a texture bound 64 further on. Checks the ways in: an array of textures by a changing index, a vertex
// function, a shader that reads what it wrote (R32Float only), other formats and R32Float in turn at one index, and an app's own texture at
// index 64, which has to stay. Not on the HD 4000 unless I125_ANY_GPU=1: without the fix its GPU hangs. Argument: GPU name (default: Intel).
#import "repro.h"

static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void fill(texture2d<float, access::write> t [[texture(0)]], constant float &first [[buffer(1)]], uint2 p [[thread_position_in_grid]]) { t.write(float4(first + p.y * 8 + p.x), p); }\n"
    "kernel void ofArray(array<texture2d<float, access::read_write>, 3> t [[texture(0)]], device float *out [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "    const uint i = p.y * 8 + p.x; out[i] = t[i % 3].read(p).x; }\n"
    "kernel void afterWriting(texture2d<float, access::read_write> t [[texture(0)]], device float *out [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "    const float before = t.read(p).x; t.write(float4(before + 1000), p); t.fence(); out[p.y * 8 + p.x] = OWN_WRITE ? t.read(p).x : before; }\n"
    "kernel void next(texture2d<float, access::read_write> t [[texture(0)]], texture2d<float> own [[texture(64)]], device float *out [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "    out[p.y * 8 + p.x] = own.read(p).x; if (p.x > 90) t.write(t.read(p), p); }\n"
    "struct Point { float4 at [[position]]; float size [[point_size]]; float value; };\n"
    "vertex Point corner(uint v [[vertex_id]], texture2d<float, access::read_write> t [[texture(0)]]) {\n"
    "    const uint2 p = uint2(v % 8, v / 8); return {float4((float2(p) + 0.5) / 4 - 1, 0, 1), 1, t.read(p).x}; }\n"
    "fragment float4 value(Point p [[stage_in]]) { return p.value; }\n";

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static const MTLSize kWhole = {8, 8, 1};

static id<MTLComputePipelineState> pipeline(NSString *name, BOOL ownWrite) {
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.preprocessorMacros = @{@"OWN_WRITE": @(ownWrite)};
    NSError *error = nil;
    id<MTLFunction> function = [[dev newLibraryWithSource:kSource options:options error:&error] newFunctionWithName:name];
    id<MTLComputePipelineState> p = function ? [dev newComputePipelineStateWithFunction:function error:&error] : nil;
    if (!p) printf("%s: %s\n", name.UTF8String, error.localizedDescription.UTF8String);
    return p;
}
static id<MTLTexture> texture(MTLPixelFormat format, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:8 height:8 mipmapped:NO];
    td.usage = usage, td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}
static void dispatch(id<MTLComputeCommandEncoder> x, id<MTLComputePipelineState> p, NSArray<id<MTLTexture>> *textures, id<MTLBuffer> out, float first) {
    if (!p) return;
    [x setComputePipelineState:p];
    for (NSUInteger i = 0; i < textures.count; i++) [x setTexture:textures[i] atIndex:i];
    [x setBuffer:out offset:0 atIndex:0]; [x setBytes:&first length:sizeof first atIndex:1];
    [x dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:kWhole];
}
// How many of the 64 values aren't first(i) + i
static int wrongIn(const float *values, int stride, float (^first)(int i)) {
    int wrong = 0;
    for (int i = 0; i < 64; i++) wrong += values[i * stride] != first(i) + i;
    return wrong;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *id_ = "i125-intel-read-write-ways";
    if (!(dev = reproDevice(argc, argv, "Intel"))) return SKIP(id_, "no such GPU");
    if (dev.readWriteTextureSupport == MTLReadWriteTextureTierNone) return SKIP(id_, "%s has no read_write textures", dev.name.UTF8String);
    if ([dev.name containsString:@"HD Graphics 4000"] && !getenv("I125_ANY_GPU")) return SKIP(id_, "without the fix this can hang %s (I125_ANY_GPU=1 runs it)", dev.name.UTF8String);
    if ([dev.name containsString:@"NVIDIA"]) return SKIP(id_, "Kepler reads these another way (n91)");
    queue = [dev newCommandQueue];
    NSMutableArray<NSString *> *bad = [NSMutableArray array];
    __block int checks = 0;
    void (^check)(NSString *, int) = ^(NSString *what, int wrong) { checks++; if (wrong) [bad addObject:[NSString stringWithFormat:@"%@ (%d of 64)", what, wrong]]; };
    id<MTLComputePipelineState> fill = pipeline(@"fill", NO), ofArray = pipeline(@"ofArray", NO), before = pipeline(@"afterWriting", NO), own = pipeline(@"afterWriting", YES), next = pipeline(@"next", NO);
    const MTLTextureUsage both = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const MTLPixelFormat formats[] = {MTLPixelFormatR32Float, MTLPixelFormatRGBA16Float, MTLPixelFormatR16Float, MTLPixelFormatRGBA32Float};
    NSArray<NSString *> *names = @[@"R32Float", @"RGBA16Float", @"R16Float", @"RGBA32Float"];
    id<MTLTexture> ofFormat[4];
    id<MTLBuffer> out[4];
    for (int f = 0; f < 4; f++) {
        NSMutableArray<id<MTLTexture>> *three = [NSMutableArray array];
        out[f] = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> c = [queue commandBuffer];
        id<MTLComputeCommandEncoder> x = [c computeCommandEncoder];
        for (int k = 0; k < 3; k++) [three addObject:texture(formats[f], both)], dispatch(x, fill, @[three[k]], out[f], 100 * k);
        dispatch(x, ofArray, three, out[f], 0);
        [x endEncoding]; [c commit]; [c waitUntilCompleted];
        check([names[f] stringByAppendingString:@" from an array"], wrongIn(out[f].contents, 1, ^(int i) { return 100.f * (i % 3); }));
        ofFormat[f] = three[1];
    }

    // in turn at one index of one encoder: each dispatch adds 1000, and the shader's own write is only there for R32Float
    id<MTLCommandBuffer> c = [queue commandBuffer];
    id<MTLComputeCommandEncoder> x = [c computeCommandEncoder];
    for (int round = 0; round < 2; round++) for (int f = 0; f < 4; f++) dispatch(x, f ? before : own, @[ofFormat[f]], out[f], 0);
    [x endEncoding]; [c commit]; [c waitUntilCompleted];
    for (int f = 0; f < 4; f++) check([names[f] stringByAppendingString:@" in turn"], wrongIn(out[f].contents, 1, ^(int i) { return f ? 1100.f : 2100.f; }));

    // an app's own texture at index 64, set before and after the one at index 0
    for (int after = 0; after < 2; after++) {
        c = [queue commandBuffer], x = [c computeCommandEncoder];
        id<MTLTexture> ownTexture = texture(MTLPixelFormatR32Float, both);
        dispatch(x, fill, @[ownTexture], out[0], 500);
        [x setTexture:nil atIndex:0];
        if (!after) [x setTexture:ownTexture atIndex:64];
        [x setTexture:ofFormat[0] atIndex:0];
        if (after) [x setTexture:ownTexture atIndex:64];
        [x setComputePipelineState:next]; [x setBuffer:out[0] offset:0 atIndex:0];
        [x dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:kWhole];
        [x endEncoding]; [c commit]; [c waitUntilCompleted];
        check(after ? @"own texture at 64, set last" : @"own texture at 64, set first", wrongIn(out[0].contents, 1, ^(int i) { return 500.f; }));
    }

    // a vertex function: one point for each texel
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:[@"#define OWN_WRITE 0\n" stringByAppendingString:kSource] options:nil error:&error];
    MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
    rd.vertexFunction = [library newFunctionWithName:@"corner"], rd.fragmentFunction = [library newFunctionWithName:@"value"];
    rd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> points = [dev newRenderPipelineStateWithDescriptor:rd error:&error];
    if (!points) return FAIL(id_, "%s", error.localizedDescription.UTF8String);
    for (int f = 0; f < 4; f++) {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = texture(MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget);
        pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        c = [queue commandBuffer], x = [c computeCommandEncoder];
        dispatch(x, fill, @[ofFormat[f]], out[f], 300);
        [x endEncoding];
        id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:pass];
        [r setRenderPipelineState:points]; [r setVertexTexture:ofFormat[f] atIndex:0];
        [r drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:64]; [r endEncoding];
        id<MTLBlitCommandEncoder> blit = [c blitCommandEncoder];
        [blit copyFromTexture:pass.colorAttachments[0].texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:kWhole
                     toBuffer:out[f] destinationOffset:0 destinationBytesPerRow:128 destinationBytesPerImage:1024];
        [blit endEncoding]; [c commit]; [c waitUntilCompleted];
        const float *rows = out[f].contents;
        float upright[64];  // clip space goes up, the texture down
        for (int i = 0; i < 64; i++) upright[i] = rows[4 * ((7 - i / 8) * 8 + i % 8)];
        check([names[f] stringByAppendingString:@" in a vertex function"], wrongIn(upright, 1, ^(int i) { return 300.f; }));
    }
    if (!bad.count) return PASS(id_, "%s: all %d ways to read a read_write texture are right", dev.name.UTF8String, checks);
    return FAIL(id_, "%s: %d of %d ways to read a read_write texture are wrong: %s", dev.name.UTF8String, (int)bad.count, checks, [bad componentsJoinedByString:@", "].UTF8String);
} }
