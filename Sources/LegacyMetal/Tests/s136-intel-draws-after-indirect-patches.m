// s136-intel-draws-after-indirect-patches: a direct draw after an indirect one kept its first instance, vertex or patch on Ivy Bridge. i13 cured that for
// ordinary draws after ordinary ones, but not where either was tessellated. Fix: LegacyMetalCompat, IvyBridgeDraws.m (LEGACY_METAL_IVY_BRIDGE_DRAWS=0).
// Checks: every pair of the eight kinds of draws (tessellated or not, indexed or not, direct or indirect) in one encoder, each with a start and a base
// instance of its own: the ids that the vertex functions get, and what they fetch by vertex, patch and instance. Argument: GPU name (default: Intel).
#import "repro.h"

static const char *const bug = "s136-intel-draws-after-indirect-patches";
static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Corner { float2 at [[attribute(0)]]; };\n"
    "struct PerPatch { uint number [[attribute(1)]]; };\n"
    "struct PerInstance { uint number [[attribute(2)]]; };\n"
    "struct Quad { patch_control_point<Corner> corners; PerPatch patch; PerInstance instance; };\n"
    "struct Out { float4 position [[position]]; uint4 found [[flat]]; };\n"
    "[[patch(quad, 4)]] vertex Out patchVertex(Quad quad [[stage_in]], float2 uv [[position_in_patch]], uint patch [[patch_id]], uint instance [[instance_id]]) {\n"
    "    const float2 at = mix(mix(quad.corners[0].at, quad.corners[1].at, uv.x), mix(quad.corners[2].at, quad.corners[3].at, uv.x), uv.y);\n"
    "    return {float4(at, 0.5, 1), uint4(patch, instance, quad.patch.number, quad.instance.number)};\n"
    "}\n"
    "struct In { float2 at [[attribute(0)]]; uint number [[attribute(2)]]; };\n"
    "vertex Out plainVertex(In in [[stage_in]], uint id [[vertex_id]], uint instance [[instance_id]]) {\n"
    "    return {float4(in.at, 0.5, 1), uint4(id / 4, instance, 1000 + id / 4, in.number)};\n"
    "}\n"
    "fragment uint4 show(Out in [[stage_in]]) { return in.found; }\n";
enum { kIndexed = 1, kPatches = 2, kIndirect = 4, kKinds = 8, kQuads = 32, kSide = 8 };
static const char *const kNames[kKinds] = {"a draw", "an indexed draw", "patches", "indexed patches", "an indirect draw", "an indexed indirect draw", "indirect patches", "indexed indirect patches"};
typedef struct { id<MTLRenderPipelineState> plain, patches, indexedPatches; } Pipelines;
typedef struct { id<MTLBuffer> corners, byPatch, byInstance, indexes, factors; } Buffers;

static id<MTLBuffer> numbersFrom(id<MTLDevice> device, uint32_t first) {
    id<MTLBuffer> buffer = [device newBufferWithLength:kQuads * 4 options:MTLResourceStorageModeShared];
    for (uint32_t i = 0; i < kQuads; i++) ((uint32_t *)buffer.contents)[i] = first + i;
    return buffer;
}
static Buffers makeBuffers(id<MTLDevice> device) {
    Buffers b = {.corners = [device newBufferWithLength:kQuads * 4 * 8 options:MTLResourceStorageModeShared], .indexes = [device newBufferWithLength:kQuads * 4 * 2 options:MTLResourceStorageModeShared],
                 .factors = [device newBufferWithLength:kQuads * sizeof(MTLQuadTessellationFactorsHalf) options:MTLResourceStorageModeShared], .byPatch = numbersFrom(device, 1000), .byInstance = numbersFrom(device, 2000)};
    for (int i = 0; i < kQuads * 4; i++) {
        ((float *)b.corners.contents)[i * 2] = i & 1 ? 1 : -1, ((float *)b.corners.contents)[i * 2 + 1] = i & 2 ? 1 : -1;
        ((uint16_t *)b.indexes.contents)[i] = (uint16_t)i;
    }
    for (NSUInteger i = 0; i < b.factors.length / 2; i++) ((__fp16 *)b.factors.contents)[i] = 2;
    return b;
}
static id<MTLRenderPipelineState> makePipeline(id<MTLLibrary> library, int kind, NSError **error) {
    MTLVertexDescriptor *v = [MTLVertexDescriptor new];
    v.attributes[0].format = MTLVertexFormatFloat2, v.layouts[0].stride = 8;
    v.attributes[2].format = MTLVertexFormatUInt, v.attributes[2].bufferIndex = 2, v.layouts[2].stride = 4, v.layouts[2].stepFunction = MTLVertexStepFunctionPerInstance;
    if (kind & kPatches) {
        v.layouts[0].stepFunction = MTLVertexStepFunctionPerPatchControlPoint;
        v.attributes[1].format = MTLVertexFormatUInt, v.attributes[1].bufferIndex = 1, v.layouts[1].stride = 4, v.layouts[1].stepFunction = MTLVertexStepFunctionPerPatch;
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexDescriptor = v;
    d.vertexFunction = [library newFunctionWithName:kind & kPatches ? @"patchVertex" : @"plainVertex"];
    d.fragmentFunction = [library newFunctionWithName:@"show"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Uint;
    if (kind & kPatches) d.maxTessellationFactor = 4, d.tessellationControlPointIndexType = kind & kIndexed ? MTLTessellationControlPointIndexTypeUInt16 : MTLTessellationControlPointIndexTypeNone;
    return [library.device newRenderPipelineStateWithDescriptor:d error:error];
}
static void encodeDraw(id<MTLRenderCommandEncoder> encoder, const Pipelines *pipelines, const Buffers *b, int kind, uint32_t quad, uint32_t instance) {
    const MTLPrimitiveType strip = MTLPrimitiveTypeTriangleStrip;
    const MTLIndexType shorts = MTLIndexTypeUInt16;
    const MTLDrawPrimitivesIndirectArguments plain = {4, 1, quad * 4, instance};
    const MTLDrawIndexedPrimitivesIndirectArguments indexed = {4, 1, 0, (int32_t)quad * 4, instance};
    const MTLDrawPatchIndirectArguments patches = {1, 1, quad, instance};
    const void *arguments = kind & kPatches ? (const void *)&patches : kind & kIndexed ? (const void *)&indexed : (const void *)&plain;
    const NSUInteger length = kind & kPatches ? sizeof patches : kind & kIndexed ? sizeof indexed : sizeof plain;
    id<MTLBuffer> indirect = [encoder.device newBufferWithBytes:arguments length:length options:MTLResourceStorageModeShared];
    [encoder setRenderPipelineState:!(kind & kPatches) ? pipelines->plain : kind & kIndexed ? pipelines->indexedPatches : pipelines->patches];
    [encoder setVertexBuffer:b->corners offset:0 atIndex:0];
    [encoder setVertexBuffer:b->byPatch offset:0 atIndex:1];
    [encoder setVertexBuffer:b->byInstance offset:0 atIndex:2];
    if (kind & kPatches) [encoder setTessellationFactorBuffer:b->factors offset:0 instanceStride:0];
    switch (kind) {
        case 0: [encoder drawPrimitives:strip vertexStart:quad * 4 vertexCount:4 instanceCount:1 baseInstance:instance]; break;
        case kIndexed: [encoder drawIndexedPrimitives:strip indexCount:4 indexType:shorts indexBuffer:b->indexes indexBufferOffset:0 instanceCount:1 baseVertex:quad * 4 baseInstance:instance]; break;
        case kPatches: [encoder drawPatches:4 patchStart:quad patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:instance]; break;
        case kPatches | kIndexed: [encoder drawIndexedPatches:4 patchStart:quad patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 controlPointIndexBuffer:b->indexes controlPointIndexBufferOffset:0
                                                instanceCount:1 baseInstance:instance]; break;
        case kIndirect: [encoder drawPrimitives:strip indirectBuffer:indirect indirectBufferOffset:0]; break;
        case kIndirect | kIndexed: [encoder drawIndexedPrimitives:strip indexType:shorts indexBuffer:b->indexes indexBufferOffset:0 indirectBuffer:indirect indirectBufferOffset:0]; break;
        case kIndirect | kPatches: [encoder drawPatches:4 patchIndexBuffer:nil patchIndexBufferOffset:0 indirectBuffer:indirect indirectBufferOffset:0]; break;
        default: [encoder drawIndexedPatches:4 patchIndexBuffer:nil patchIndexBufferOffset:0 controlPointIndexBuffer:b->indexes controlPointIndexBufferOffset:0 indirectBuffer:indirect indirectBufferOffset:0];
    }
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "Intel");
    if (!device) return SKIP(bug, "no such GPU");
    const char *name = device.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    const Pipelines pipelines = {makePipeline(library, 0, &error), makePipeline(library, kPatches, &error), makePipeline(library, kPatches | kIndexed, &error)};
    if (!pipelines.plain || !pipelines.patches || !pipelines.indexedPatches) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    const Buffers buffers = makeBuffers(device);
    id<MTLCommandQueue> queue = [device newCommandQueue];
    int wrongCount = 0;
    NSString *first = nil;
    for (int pair = 0; pair < kKinds * kKinds; pair++) @autoreleasepool {
        static const uint32_t kQuadOf[2] = {5, 2}, kInstanceOf[2] = {7, 3};
        const int kinds[2] = {pair / kKinds, pair % kKinds};
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Uint width:2 * kSide height:kSide mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [device newTextureWithDescriptor:d];
        id<MTLBuffer> found = [device newBufferWithLength:2 * kSide * kSide * 16 options:MTLResourceStorageModeShared];
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        for (int i = 0; i < 2; i++) {
            [encoder setViewport:(MTLViewport){i * kSide, 0, kSide, kSide, 0, 1}];
            encodeDraw(encoder, &pipelines, &buffers, kinds[i], kQuadOf[i], kInstanceOf[i]);
        }
        [encoder endEncoding];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(2 * kSide, kSide, 1) toBuffer:found destinationOffset:0
            destinationBytesPerRow:2 * kSide * 16 destinationBytesPerImage:2 * kSide * kSide * 16];
        [blit endEncoding];
        if (!reproRun(commands)) return FAIL(bug, "%s: %s", name, commands.error.localizedDescription.UTF8String);
        for (int i = 0; i < 2; i++) {
            const uint32_t wanted[4] = {kQuadOf[i], kInstanceOf[i], 1000 + kQuadOf[i], 2000 + kInstanceOf[i]};
            const uint32_t *wrong = NULL;
            for (int t = 0; t < 2 * kSide * kSide && !wrong; t++) {
                const uint32_t *texel = (const uint32_t *)found.contents + t * 4;
                if (t % (2 * kSide) / kSide == i && memcmp(texel, wanted, sizeof wanted)) wrong = texel;
            }
            if (!wrong || wrongCount++) continue;
            first = [NSString stringWithFormat:@"%s then %s: draw %d is of quad %u, instance %u, fetches %u and %u, not %u, %u, %u and %u", kNames[kinds[0]], kNames[kinds[1]], i + 1, wrong[0], wrong[1], wrong[2],
                     wrong[3], wanted[0], wanted[1], wanted[2], wanted[3]];
        }
    }
    if (wrongCount) return FAIL(bug, "%s: %d of %d draws wrong, first %s", name, wrongCount, 2 * kKinds * kKinds, first.UTF8String);
    return PASS(bug, "%s: all %d pairs of draws have their own vertices, patches and instances", name, kKinds * kKinds);
} }
