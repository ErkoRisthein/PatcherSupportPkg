// s138-intel-patch-argument-buffers: Ivy Bridge's driver has no argument buffers, and LegacyMetalCompat didn't bind what they refer to for tessellated
// draws (s61 and others: ordinary ones). Fix: IvyBridgeArgumentBindings.m (LEGACY_METAL_ARGUMENT_BUFFERS=0 turns argument buffers off).
// On Haswell such draws crashed the compiler, then the app. Fix: IntelAdapter, compileDomainKeepingMembers (INTEL_PATCH_MEMBERS_FIX=0 turns it off), and
// HaswellPatchArguments.m (LEGACY_METAL_HASWELL_PATCH_ARGUMENTS=0).
// Checks: all four kinds of tessellated draws, whose vertex and fragment functions read a buffer, a texture and a sampler through an argument buffer each,
// with the control points in a low buffer slot and in the highest, and an ordinary draw after them that reads what the app bound itself.
// Argument: GPU name (default: Intel).
#import "repro.h"

static const char *const bug = "s138-intel-patch-argument-buffers";
static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Resources { constant float4 *scale [[id(0)]]; texture2d<float> colors [[id(1)]]; sampler nearest [[id(2)]]; };\n"
    "struct Corner { float2 at [[attribute(0)]]; };\n"
    "struct Quad { patch_control_point<Corner> corners; };\n"
    "struct Out { float4 position [[position]]; float4 color; };\n"
    "[[patch(quad, 4)]] vertex Out patchVertex(Quad quad [[stage_in]], float2 uv [[position_in_patch]], constant Resources &r [[buffer(0)]]) {\n"
    "    const float2 at = mix(mix(quad.corners[0].at, quad.corners[1].at, uv.x), mix(quad.corners[2].at, quad.corners[3].at, uv.x), uv.y);\n"
    "    return {float4(at, 0.5, 1), *r.scale * r.colors.sample(r.nearest, float2(0.25), level(0))};\n"
    "}\n"
    "fragment float4 patchFragment(Out in [[stage_in]], constant Resources &r [[buffer(0)]]) {\n"
    "    return in.color + *r.scale * r.colors.sample(r.nearest, float2(0.75), level(0));\n"
    "}\n"
    "vertex Out plainVertex(uint id [[vertex_id]], constant float4 &color [[buffer(30)]]) { return {float4(id & 1 ? 1 : -1, id & 2 ? 1 : -1, 0.5, 1), color}; }\n"
    "fragment float4 plainFragment(Out in [[stage_in]]) { return in.color; }\n";
enum { kSide = 8, kIndexed = 1, kIndirect = 2, kKinds = 4, kHighestSlot = 30 };
static const float kScales[2][4] = {{0.5f, 0.25f, 1, 1}, {0.25f, 1, 0.5f, 1}};    // of the vertex and of the fragment function
static const float kTexels[4][4] = {{0.5f, 1, 0.25f, 0.5f}, {9, 9, 9, 9}, {9, 9, 9, 9}, {1, 0.5f, 0.25f, 0.25f}};  // at 0.25 and at 0.75
static const float kPlainColor[4] = {0.125f, 0.375f, 0.625f, 0.875f};

static id<MTLRenderPipelineState> patchPipeline(id<MTLLibrary> library, NSUInteger slot, BOOL isIndexed, NSError **error) {
    MTLVertexDescriptor *v = [MTLVertexDescriptor new];
    v.attributes[0].format = MTLVertexFormatFloat2, v.attributes[0].bufferIndex = slot;
    v.layouts[slot].stride = 8, v.layouts[slot].stepFunction = MTLVertexStepFunctionPerPatchControlPoint;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexDescriptor = v;
    d.vertexFunction = [library newFunctionWithName:@"patchVertex"], d.fragmentFunction = [library newFunctionWithName:@"patchFragment"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    d.tessellationControlPointIndexType = isIndexed ? MTLTessellationControlPointIndexTypeUInt16 : MTLTessellationControlPointIndexTypeNone;
    return [library.device newRenderPipelineStateWithDescriptor:d error:error];
}
static id<MTLBuffer> argumentsFor(id<MTLFunction> function, id<MTLBuffer> scale, id<MTLTexture> colors, id<MTLSamplerState> sampler) {
    id<MTLArgumentEncoder> encoder = [function newArgumentEncoderWithBufferIndex:0];
    id<MTLBuffer> arguments = [function.device newBufferWithLength:encoder.encodedLength options:MTLResourceStorageModeShared];
    [encoder setArgumentBuffer:arguments offset:0];
    [encoder setBuffer:scale offset:0 atIndex:0];
    [encoder setTexture:colors atIndex:1];
    [encoder setSamplerState:sampler atIndex:2];
    return arguments;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "Intel");
    if (!device) return SKIP(bug, "no such GPU");
    const char *name = device.name.UTF8String;
    const MTLResourceOptions shared = MTLResourceStorageModeShared;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    static const float kCorners[4][2] = {{-1, -1}, {1, -1}, {-1, 1}, {1, 1}};
    static const uint16_t kIndexes[4] = {0, 1, 2, 3};
    static const __fp16 kFactors[6] = {2, 2, 2, 2, 2, 2};
    static const MTLDrawPatchIndirectArguments kPatch = {1, 1, 0, 0};
    id<MTLBuffer> corners = [device newBufferWithBytes:kCorners length:sizeof kCorners options:shared], indexes = [device newBufferWithBytes:kIndexes length:sizeof kIndexes options:shared];
    id<MTLBuffer> factors = [device newBufferWithBytes:kFactors length:sizeof kFactors options:shared], indirect = [device newBufferWithBytes:&kPatch length:sizeof kPatch options:shared];
    id<MTLBuffer> plainColor = [device newBufferWithBytes:kPlainColor length:sizeof kPlainColor options:shared];
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:2 height:2 mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead, d.storageMode = MTLStorageModeManaged;
    id<MTLTexture> colors = [device newTextureWithDescriptor:d];
    [colors replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 withBytes:kTexels bytesPerRow:32];
    MTLSamplerDescriptor *nearest = [MTLSamplerDescriptor new];
    nearest.supportArgumentBuffers = YES;
    id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:nearest];
    id<MTLBuffer> scales[2], arguments[2];
    for (int i = 0; i < 2; i++) {
        scales[i] = [device newBufferWithBytes:kScales[i] length:sizeof kScales[i] options:shared];
        arguments[i] = argumentsFor([library newFunctionWithName:i ? @"patchFragment" : @"patchVertex"], scales[i], colors, sampler);
    }
    MTLRenderPipelineDescriptor *plain = [MTLRenderPipelineDescriptor new];
    plain.vertexFunction = [library newFunctionWithName:@"plainVertex"], plain.fragmentFunction = [library newFunctionWithName:@"plainFragment"];
    plain.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> plainPipeline = [device newRenderPipelineStateWithDescriptor:plain error:&error];
    if (!plainPipeline) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    float wanted[2][4];
    for (int c = 0; c < 4; c++) wanted[0][c] = kScales[0][c] * kTexels[0][c] + kScales[1][c] * kTexels[3][c], wanted[1][c] = kPlainColor[c];
    id<MTLCommandQueue> queue = [device newCommandQueue];
    static const NSUInteger kSlots[] = {1, kHighestSlot};
    for (int kind = 0; kind < kKinds; kind++) for (int s = 0; s < 2; s++) @autoreleasepool {
        const NSUInteger slot = kSlots[s];
        id<MTLRenderPipelineState> pipeline = patchPipeline(library, slot, kind & kIndexed, &error);
        if (!pipeline) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:2 * kSide height:kSide mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [device newTextureWithDescriptor:t];
        id<MTLBuffer> found = [device newBufferWithLength:2 * kSide * kSide * 16 options:shared];
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        [encoder setViewport:(MTLViewport){0, 0, kSide, kSide, 0, 1}];
        [encoder setRenderPipelineState:pipeline];
        if (slot != kHighestSlot) [encoder setVertexBuffer:plainColor offset:0 atIndex:kHighestSlot];
        [encoder setVertexBuffer:arguments[0] offset:0 atIndex:0];
        [encoder setFragmentBuffer:arguments[1] offset:0 atIndex:0];
        [encoder setVertexBuffer:corners offset:0 atIndex:slot];
        [encoder useResources:(const id<MTLResource>[]){scales[0], scales[1], colors} count:3 usage:MTLResourceUsageRead | MTLResourceUsageSample stages:MTLRenderStageVertex | MTLRenderStageFragment];
        [encoder setTessellationFactorBuffer:factors offset:0 instanceStride:0];
        switch (kind) {
            case 0: [encoder drawPatches:4 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0]; break;
            case kIndexed: [encoder drawIndexedPatches:4 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 controlPointIndexBuffer:indexes controlPointIndexBufferOffset:0
                                         instanceCount:1 baseInstance:0]; break;
            case kIndirect: [encoder drawPatches:4 patchIndexBuffer:nil patchIndexBufferOffset:0 indirectBuffer:indirect indirectBufferOffset:0]; break;
            default: [encoder drawIndexedPatches:4 patchIndexBuffer:nil patchIndexBufferOffset:0 controlPointIndexBuffer:indexes controlPointIndexBufferOffset:0 indirectBuffer:indirect indirectBufferOffset:0];
        }
        if (slot == kHighestSlot) [encoder setVertexBuffer:plainColor offset:0 atIndex:kHighestSlot];
        [encoder setViewport:(MTLViewport){kSide, 0, kSide, kSide, 0, 1}];
        [encoder setRenderPipelineState:plainPipeline];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [encoder endEncoding];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(2 * kSide, kSide, 1) toBuffer:found destinationOffset:0
            destinationBytesPerRow:2 * kSide * 16 destinationBytesPerImage:2 * kSide * kSide * 16];
        [blit endEncoding];
        if (!reproRun(commands)) return FAIL(bug, "%s: %s", name, commands.error.localizedDescription.UTF8String);
        for (int i = 0; i < 2 * kSide * kSide; i++) for (int c = 0; c < 4; c++) {
            const int isPlain = i % (2 * kSide) >= kSide;
            const float got = ((const float *)found.contents)[i * 4 + c];
            if (fabsf(got - wanted[isPlain][c]) > 0.001f)
                return FAIL(bug, "%s: %s%s patches, corners in buffer %lu: channel %d of the %s draw at (%d,%d) is %g, not %g", name, kind & kIndirect ? "indirect" : "direct", kind & kIndexed ? " indexed" : "",
                            slot, c, isPlain ? "ordinary" : "tessellated", i % (2 * kSide), i / (2 * kSide), got, wanted[isPlain][c]);
        }
    }
    return PASS(bug, "%s: tessellated draws read buffers, textures and samplers through argument buffers", name);
} }
