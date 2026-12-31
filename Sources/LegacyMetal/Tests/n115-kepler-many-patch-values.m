// n115-kepler-many-patch-values: how much a tessellated function can hand on to the fragment function. Ivy Bridge's driver gave it too little memory from
// 10 values of four numbers on (i155), and no test here had more than 4. Kepler is right without a fix.
// Checks: four quad patches with 1 to 30 values each, tessellated 1 to 64 times, and the same values from an ordinary function: every value in the picture.
// Argument: GPU name (default: NVIDIA).
#import "repro.h"

static const char *const bug = "n115-kepler-many-patch-values";
enum { kMostValues = 30, kSide = 120, kPatches = 4 };
static const float kFactors[] = {1, 5, 16, 64};
enum { kWays = sizeof kFactors / sizeof *kFactors + 1 };  // the last one: an ordinary function

// Value i of patch p at uv is (i + 1, p, uv * (i + 1)); the fragment function shows one value for each column of pixels.
static NSString *sourceWith(int values) {
    NSMutableString *members = [NSMutableString string], *sets = [NSMutableString string], *list = [NSMutableString string];
    for (int i = 0; i < values; i++) {
        [members appendFormat:@" float4 v%d;", i];
        [sets appendFormat:@" out.v%d = float4(k[%d], patch, uv * k[%d]);", i, i, i];
        [list appendFormat:@"%sin.v%d", i ? ", " : "", i];
    }
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Out { float4 position [[position]];%@ };\n"
        "static Out made(float2 uv, uint patch, constant float *k) {\n"
        "    Out out;\n    out.position = float4((float2(patch & 1, patch >> 1) + uv) - 1, 0.5, 1);\n   %@\n    return out;\n}\n"
        "struct Corner { float2 at [[attribute(0)]]; };\n"
        "struct Quad { patch_control_point<Corner> corners; };\n"
        "[[patch(quad, 4)]] vertex Out patchVertex(Quad quad [[stage_in]], float2 uv [[position_in_patch]], uint patch [[patch_id]], constant float *k [[buffer(0)]]) {\n"
        "    return made(mix(mix(quad.corners[0].at, quad.corners[1].at, uv.x), mix(quad.corners[2].at, quad.corners[3].at, uv.x), uv.y), patch, k);\n}\n"
        "vertex Out plainVertex(uint id [[vertex_id]], uint patch [[instance_id]], constant float *k [[buffer(0)]]) { return made(float2(id & 1, id >> 1), patch, k); }\n"
        "fragment float4 shown(Out in [[stage_in]]) { const float4 all[%d] = {%@}; return all[uint(in.position.x) %% %d]; }\n", members, sets, values, list, values];
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "NVIDIA");
    if (!device) return SKIP(bug, "no such GPU");
    const char *name = device.name.UTF8String;
    const MTLResourceOptions shared = MTLResourceStorageModeShared;
    id<MTLCommandQueue> queue = [device newCommandQueue];
    static const float kCorners[4][2] = {{0, 0}, {1, 0}, {0, 1}, {1, 1}};
    float numbers[kMostValues];
    for (int i = 0; i < kMostValues; i++) numbers[i] = i + 1;
    float corners[kPatches][4][2];
    for (int p = 0; p < kPatches; p++) memcpy(corners[p], kCorners, sizeof kCorners);
    id<MTLBuffer> cornerBuffer = [device newBufferWithBytes:corners length:sizeof corners options:shared];
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:kSide height:kSide mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [device newTextureWithDescriptor:t];
    long checks = 0;
    for (int values = 1; values <= kMostValues; values++) @autoreleasepool {
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:sourceWith(values) options:nil error:&error];
        if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        id<MTLRenderPipelineState> pipelines[2];
        for (int isPlain = 0; isPlain < 2; isPlain++) {
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [library newFunctionWithName:isPlain ? @"plainVertex" : @"patchVertex"], d.fragmentFunction = [library newFunctionWithName:@"shown"];
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
            if (!isPlain) {
                MTLVertexDescriptor *v = [MTLVertexDescriptor new];
                v.attributes[0].format = MTLVertexFormatFloat2, v.attributes[0].bufferIndex = 1;
                v.layouts[1].stride = 8, v.layouts[1].stepFunction = MTLVertexStepFunctionPerPatchControlPoint;
                d.vertexDescriptor = v;
                d.maxTessellationFactor = 64;
            }
            pipelines[isPlain] = [device newRenderPipelineStateWithDescriptor:d error:&error];
            if (!pipelines[isPlain]) return FAIL(bug, "%s: %d values: %s", name, values, error.localizedDescription.UTF8String);
        }
        for (int way = 0; way < kWays; way++) @autoreleasepool {
            const BOOL isPlain = way == kWays - 1;
            id<MTLBuffer> found = [device newBufferWithLength:kSide * kSide * 16 options:shared], factors = [device newBufferWithLength:kPatches * 12 options:shared];
            for (int i = 0; i < kPatches * 6 && !isPlain; i++) ((__fp16 *)factors.contents)[i] = kFactors[way];
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = target, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
            [encoder setRenderPipelineState:pipelines[isPlain]];
            [encoder setVertexBytes:numbers length:sizeof numbers atIndex:0];
            if (isPlain) [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:kPatches];
            else {
                [encoder setVertexBuffer:cornerBuffer offset:0 atIndex:1];
                [encoder setTessellationFactorBuffer:factors offset:0 instanceStride:0];
                [encoder drawPatches:4 patchStart:0 patchCount:kPatches patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
            }
            [encoder endEncoding];
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
                         toBuffer:found destinationOffset:0 destinationBytesPerRow:kSide * 16 destinationBytesPerImage:kSide * kSide * 16];
            [blit endEncoding];
            if (!reproRun(commands)) return FAIL(bug, "%s: %d values: %s", name, values, commands.error.localizedDescription.UTF8String);
            for (int y = 0; y < kSide; y++) for (int x = 0; x < kSide; x++) {
                const int half = kSide / 2, value = x % values, up = kSide - 1 - y, patch = up / half * 2 + x / half;
                const float u = (x % half + 0.5f) / half, v = (up % half + 0.5f) / half, k = numbers[value], wanted[4] = {k, patch, u * k, v * k};
                const float *got = (const float *)found.contents + (y * kSide + x) * 4;
                for (int c = 0; c < 4; c++, checks++) if (!(fabsf(got[c] - wanted[c]) <= 0.0001f * k))
                    return FAIL(bug, "%s: %d values, %s, number %d of value %d at (%d,%d) is %g, not %g", name, values, isPlain ? "an ordinary function" :
                                [NSString stringWithFormat:@"tessellated %g times", kFactors[way]].UTF8String, c, value, x, y, got[c], wanted[c]);
            }
        }
    }
    return PASS(bug, "%s: 1 to %d values from tessellated and ordinary functions, all %ld numbers right", name, kMostValues, checks);
} }
