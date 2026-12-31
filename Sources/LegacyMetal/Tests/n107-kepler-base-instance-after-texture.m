// n107-kepler-base-instance-after-texture: a draw's base vertex and base instance reach the vertex function through a table of constants. The
// driver writes them into the table selected at the time. Setting the viewport, as every pass does at first, selects the right one; changed
// textures, sent after it, select the fragment function's, and the driver doesn't note that. So in a pass that starts with a fragment texture
// [[instance_id]], [[base_instance]] and [[base_vertex]] are 0 or start at 0, in all draws up to the next one with another buffer, texture or
// pipeline. tools/fix_kepler_driver.py (item 115).
// Checks: these numbers, [[vertex_id]] and the texture are right in ordinary, indexed, indirect and tessellated draws after changes of nothing,
// the scissor, a texture, both in either order, and a buffer. Argument: GPU name.
#import "repro.h"

static const char *ID = "n107-kepler-base-instance-after-texture";
enum { kDraws = 10, kSide = 4 };
static NSString *const kSource = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 at [[position]]; uint n [[flat]], base [[flat]], first [[flat]], vertexID [[flat]]; };\n"
    "static float4 corner(uint i) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.5, 1); }\n"
    "vertex V plain(uint i [[vertex_id]], uint n [[instance_id]], uint base [[base_instance]], uint first [[base_vertex]]) {\n"
    "    return {corner(i % 3), n, base, first, i};\n"
    "}\n"
    "[[patch(triangle, 3)]] vertex V patch(float3 w [[position_in_patch]], uint n [[instance_id]], uint base [[base_instance]]) {\n"
    "    return {corner(0) * w.x + corner(1) * w.y + corner(2) * w.z, n, base, 0, 0};\n"
    "}\n"
    "fragment uint4 show(V in [[stage_in]], texture2d<uint> t [[texture(0)]], constant uint &zero [[buffer(1)]]) {\n"
    "    return uint4(in.n, in.base, in.first, t.read(uint2(0)).x + zero + 1000 * in.vertexID);\n"
    "}\n";
static const char *const kKinds[] = {"ordinary", "indexed", "tessellated", "indirect", "indexed indirect"};
static const char *const kChanges[] = {"nothing", "scissor", "texture", "scissor and texture", "texture and scissor", "scissor, texture and buffer"};

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "GeForce");
        if (!dev) return SKIP(ID, "no Kepler GPU");
        const char *gpu = dev.name.UTF8String;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:nil error:&err];
        if (!lib) return FAIL(ID, "%s: %s", gpu, err.localizedDescription.UTF8String);
        id<MTLRenderPipelineState> pipelines[2];
        for (int k = 0; k < 2; k++) {
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:k ? @"patch" : @"plain"];
            pd.fragmentFunction = [lib newFunctionWithName:@"show"];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Uint;
            if (k) pd.maxTessellationFactor = 1;
            if (!(pipelines[k] = [dev newRenderPipelineStateWithDescriptor:pd error:&err])) return FAIL(ID, "%s: %s", gpu, err.localizedDescription.UTF8String);
        }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:1 height:1 mipmapped:NO];
        td.storageMode = MTLStorageModeManaged;
        id<MTLTexture> textures[kDraws];
        for (uint32_t k = 0, value = 100; k < kDraws; k++, value++)
            [textures[k] = [dev newTextureWithDescriptor:td] replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&value bytesPerRow:4];
        td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Uint width:kDraws * kSide height:kSide mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [dev newTextureWithDescriptor:td];
        id<MTLBuffer> back = [dev newBufferWithLength:kDraws * kSide * kSide * 16 options:MTLResourceStorageModeShared];
        id<MTLBuffer> zeros = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        id<MTLBuffer> indices = [dev newBufferWithLength:12 options:MTLResourceStorageModeShared];
        for (uint32_t k = 0; k < 3; k++) ((uint32_t *)indices.contents)[k] = k;
        id<MTLBuffer> factors = [dev newBufferWithLength:sizeof(MTLTriangleTessellationFactorsHalf) options:MTLResourceStorageModeShared];
        for (int k = 0; k < 4; k++) ((uint16_t *)factors.contents)[k] = 0x3c00;  // 1.0
        id<MTLBuffer> arguments = [dev newBufferWithLength:kDraws * 32 options:MTLResourceStorageModeShared];
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        int wrong = 0, checked = 0;
        NSString *what = @"";
        for (int kind = 0; kind < 5; kind++)
            for (int change = 0; change < 6; change++) {
                for (uint32_t k = 0; k < kDraws; k++) {
                    char *at = (char *)arguments.contents + k * 32;
                    if (kind == 3) *(MTLDrawPrimitivesIndirectArguments *)at = (MTLDrawPrimitivesIndirectArguments){3, 1, 3 + 3 * k, 7 + 3 * k};
                    else *(MTLDrawIndexedPrimitivesIndirectArguments *)at = (MTLDrawIndexedPrimitivesIndirectArguments){3, 1, 0, 3 + 3 * k, 7 + 3 * k};
                }
                BOOL scissor = change == 1 || change > 2, texture = change > 1;
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = target;
                pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:pass];
                [re setRenderPipelineState:pipelines[kind == 2]];
                [re setTessellationFactorBuffer:factors offset:0 instanceStride:0];
                [re setFragmentBuffer:zeros offset:0 atIndex:1];
                [re setFragmentTexture:textures[0] atIndex:0];
                for (NSUInteger k = 0; k < kDraws; k++) {
                    if (texture && change == 4) [re setFragmentTexture:textures[k] atIndex:0];
                    // without a change of scissor each draw covers all, so the last one is seen
                    if (scissor) [re setScissorRect:(MTLScissorRect){k * kSide, 0, kSide, kSide}];
                    if (texture && change != 4) [re setFragmentTexture:textures[k] atIndex:0];
                    if (change == 5) [re setFragmentBuffer:zeros offset:k * 256 atIndex:1];
                    NSUInteger base = 7 + 3 * k, first = 3 + 3 * k;
                    if (kind == 0) [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:first vertexCount:3 instanceCount:1 baseInstance:base];
                    else if (kind == 1) [re drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt32 indexBuffer:indices indexBufferOffset:0 instanceCount:1 baseVertex:first baseInstance:base];
                    else if (kind == 3) [re drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:arguments indirectBufferOffset:k * 32];
                    else if (kind == 4) [re drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt32 indexBuffer:indices indexBufferOffset:0 indirectBuffer:arguments indirectBufferOffset:k * 32];
                    else [re drawPatches:3 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:base];
                }
                [re endEncoding];
                id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
                [be copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kDraws * kSide, kSide, 1) toBuffer:back destinationOffset:0 destinationBytesPerRow:kDraws * kSide * 16 destinationBytesPerImage:0];
                [be endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.error) return FAIL(ID, "%s: %s", gpu, cb.error.localizedDescription.UTF8String);
                for (uint32_t k = scissor ? 0 : kDraws - 1; k < kDraws; k++) {
                    const uint32_t *got = (const uint32_t *)back.contents + (k * kSide + 1) * 4;
                    uint32_t want[4] = {7 + 3 * k, 7 + 3 * k, kind == 2 ? 0 : 3 + 3 * k, 100 + (texture ? k : 0) + (kind == 2 ? 0 : 1000 * (3 + 3 * k))};
                    checked++;
                    if (!memcmp(got, want, sizeof want)) continue;
                    if (!wrong++)
                        what = [NSString stringWithFormat:@"%s draw %u after a change of %s: instance %u, base instance %u, base vertex %u, 1000 * vertex ID + texture %u, not %u, %u, %u, %u",
                                         kKinds[kind], k, kChanges[change], got[0], got[1], got[2], got[3], want[0], want[1], want[2], want[3]];
                }
            }
        if (wrong) return FAIL(ID, "%s: %s; %d of %d draws wrong", gpu, what.UTF8String, wrong, checked);
        return PASS(ID, "%s: base vertex, base instance, both IDs and the texture are right in %d draws", gpu, checked);
    }
}
