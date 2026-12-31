// s137-intel-tessellation-compiles: Intel's compiler crashed on tessellated pipelines whose shaders the adapter had changed: a tessellated draw's text holds
// two shaders, and the adapter's passes took them for one, so the second used registers that only the first declared. Plain OCLP 3.0.0-rc.6 is right.
// Fix: IntelAdapter, fixEachShader.
// Checks: triangles and quads of 1 to 32 control points, with factors for all or by patch, instance or both, whose vertex functions multiply what they fetch
// by small constants, build and get the right sums.
// Argument: GPU name (default: Intel).
#import "repro.h"

static const char *const bug = "s137-intel-tessellation-compiles";
enum { kSide = 8, kMostPoints = 32 };
static uint32_t numberOf(uint32_t point) { return point * 2654435761u >> 7; }
static uint32_t weightOf(uint32_t point) { return 2 * point + 1; }

static id<MTLRenderPipelineState> makePipeline(id<MTLDevice> device, BOOL isQuad, uint32_t points, MTLTessellationFactorStepFunction step, NSError **error) {
    NSMutableString *source = [NSMutableString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Point { uint number [[attribute(0)]]; };\nstruct PerPatch { uint number [[attribute(1)]]; };\nstruct PerInstance { uint number [[attribute(2)]]; };\n"
        "struct Patch { patch_control_point<Point> points; PerPatch patch; PerInstance instance; };\nstruct Out { float4 position [[position]]; uint sum [[flat]]; };\n"
        "[[patch(%s, %u)]] vertex Out draw(Patch in [[stage_in]], %s uv [[position_in_patch]], uint id [[patch_id]], device const uint *more [[buffer(3)]]) {\n"
        "    uint sum = in.patch.number + in.instance.number * 3 + more[id] * 5;\n", isQuad ? "quad" : "triangle", points, isQuad ? "float2" : "float3"];
    for (uint32_t i = 0; i < points; i++) [source appendFormat:@"    sum += in.points[%u].number * %u;\n", i, weightOf(i)];
    // a triangle twice as large as the target covers it
    [source appendFormat:@"    return {float4(%s, 0.5, 1), sum};\n}\nfragment uint show(Out in [[stage_in]]) { return in.sum; }\n", isQuad ? "uv * 2 - 1" : "uv.y * float2(4, 0) + uv.z * float2(0, 4) - 1"];
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:error];
    if (!library) return nil;
    MTLVertexDescriptor *v = [MTLVertexDescriptor new];
    static const MTLVertexStepFunction kSteps[] = {MTLVertexStepFunctionPerPatchControlPoint, MTLVertexStepFunctionPerPatch, MTLVertexStepFunctionPerInstance};
    for (int i = 0; i < 3; i++) v.attributes[i].format = MTLVertexFormatUInt, v.attributes[i].bufferIndex = i, v.layouts[i].stride = 4, v.layouts[i].stepFunction = kSteps[i];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexDescriptor = v;
    d.vertexFunction = [library newFunctionWithName:@"draw"], d.fragmentFunction = [library newFunctionWithName:@"show"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    d.tessellationFactorStepFunction = step;
    return [device newRenderPipelineStateWithDescriptor:d error:error];
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "Intel");
    if (!device) return SKIP(bug, "no such GPU");
    const char *name = device.name.UTF8String;
    static const uint32_t kPoints[] = {1, 4, 6, 21, kMostPoints};
    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLBuffer> numbers = [device newBufferWithLength:(kMostPoints + 4) * 4 options:MTLResourceStorageModeShared], found = [device newBufferWithLength:kSide * kSide * 4 options:MTLResourceStorageModeShared];
    for (uint32_t i = 0; i < kMostPoints + 4; i++) ((uint32_t *)numbers.contents)[i] = numberOf(i);
    static const __fp16 kFactors[6] = {2, 2, 2, 2, 2, 2};
    id<MTLBuffer> factors = [device newBufferWithBytes:kFactors length:sizeof kFactors options:MTLResourceStorageModeShared];
    static const MTLTessellationFactorStepFunction kSteps[] = {MTLTessellationFactorStepFunctionConstant, MTLTessellationFactorStepFunctionPerPatch, MTLTessellationFactorStepFunctionPerInstance,
                                                               MTLTessellationFactorStepFunctionPerPatchAndPerInstance};
    for (int step = 0; step < 4; step++) for (int isQuad = 0; isQuad < 2; isQuad++) for (size_t p = 0; p < sizeof kPoints / sizeof *kPoints; p++) @autoreleasepool {
        const uint32_t points = kPoints[p];
        const char *shape = isQuad ? "quad" : "triangle";
        NSError *error = nil;
        id<MTLRenderPipelineState> pipeline = makePipeline(device, isQuad, points, kSteps[step], &error);
        if (!pipeline) return FAIL(bug, "%s: a %s of %u points doesn't build: %s", name, shape, points, error.localizedDescription.UTF8String);
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kSide height:kSide mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [device newTextureWithDescriptor:d];
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        [encoder setRenderPipelineState:pipeline];
        for (int i = 0; i < 4; i++) [encoder setVertexBuffer:numbers offset:i * 4 atIndex:i];
        [encoder setTessellationFactorBuffer:factors offset:0 instanceStride:step < 2 ? 0 : sizeof kFactors];
        [encoder drawPatches:points patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
        [encoder endEncoding];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1) toBuffer:found destinationOffset:0
            destinationBytesPerRow:kSide * 4 destinationBytesPerImage:kSide * kSide * 4];
        [blit endEncoding];
        if (!reproRun(commands)) return FAIL(bug, "%s: %s", name, commands.error.localizedDescription.UTF8String);
        uint32_t wanted = numberOf(1) + numberOf(2) * 3 + numberOf(3) * 5;
        for (uint32_t i = 0; i < points; i++) wanted += numberOf(i) * weightOf(i);
        for (int i = 0; i < kSide * kSide; i++) {
            const uint32_t got = ((const uint32_t *)found.contents)[i];
            if (got != wanted) return FAIL(bug, "%s: the sum of a %s of %u points is %u at (%d,%d), not %u", name, shape, points, got, i % kSide, i / kSide, wanted);
        }
    }
    return PASS(bug, "%s: triangles and quads of 1 to %d points build and draw", name, kMostPoints);
} }
