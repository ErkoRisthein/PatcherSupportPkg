// n60-kepler-patch-draws: tessellated draws (drawPatches: and drawIndexedPatches:, direct and indirect) must count in visibility results
// and reach texture atomics; Kepler.m's items 58 and 59 wrapped only the other draws, so such a draw always counted as hidden.
// Checks, for each of the four methods: a slot's draws are summed, also with an ordinary draw among them, and every fragment adds 1 to
// a texel. Argument: GPU name.
#import "repro.h"

static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Corner { float2 at [[attribute(0)]]; };\n"
    "struct Quad { patch_control_point<Corner> corners; };\n"
    "struct Out { float4 position [[position]]; };\n"
    "[[patch(quad, 4)]] vertex Out patchVertex(Quad quad [[stage_in]], float2 uv [[position_in_patch]]) {\n"
    "    return {float4(mix(mix(quad.corners[0].at, quad.corners[1].at, uv.x), mix(quad.corners[2].at, quad.corners[3].at, uv.x), uv.y), 0.5, 1)};\n"
    "}\n"
    "fragment float4 plain() { return float4(1, 0, 0, 1); }\n"
    "vertex Out plainVertex(uint i [[vertex_id]]) { return {float4(i & 1 ? 1 : 0, i & 2 ? 1 : -1, 0.5, 1)}; }\n"  // the right half
    "#if __METAL_VERSION__ >= 310\n"
    "fragment float4 countFragments(texture2d<uint, access::read_write> counter [[texture(0)]]) {\n"
    "    counter.atomic_fetch_add(uint2(1, 0), 1u); return 1; }\n"
    "#endif\n";

enum { kSize = 64, kMethods = 4 };
static const char *const kNames[] = {"drawPatches", "drawPatches indirect", "drawIndexedPatches", "drawIndexedPatches indirect"};

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n60-kepler-patch-draws";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        NSError *err = nil;
        MTLCompileOptions *options = [MTLCompileOptions new];
        BOOL atomics = NO;
        if (@available(macOS 14.0, *)) {
            options.languageVersion = MTLLanguageVersion3_1;
            atomics = YES;
        }
        id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:options error:&err];
        if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
        id<MTLRenderPipelineState> pipelines[2][2];  // [indexed][counts fragments]
        for (int indexed = 0; indexed < 2; indexed++)
            for (int counting = 0; counting < 1 + atomics; counting++) {
                MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
                pd.vertexFunction = [lib newFunctionWithName:@"patchVertex"];
                pd.fragmentFunction = [lib newFunctionWithName:counting ? @"countFragments" : @"plain"];
                pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
                pd.vertexDescriptor.attributes[0].format = MTLVertexFormatFloat2;
                pd.vertexDescriptor.layouts[0].stride = 8;
                pd.vertexDescriptor.layouts[0].stepFunction = MTLVertexStepFunctionPerPatchControlPoint;
                pd.maxTessellationFactor = 1;
                pd.tessellationControlPointIndexType = indexed ? MTLTessellationControlPointIndexTypeUInt32 : MTLTessellationControlPointIndexTypeNone;
                pipelines[indexed][counting] = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
                if (!pipelines[indexed][counting]) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
            }
        MTLRenderPipelineDescriptor *ordinary = [MTLRenderPipelineDescriptor new];
        ordinary.vertexFunction = [lib newFunctionWithName:@"plainVertex"];
        ordinary.fragmentFunction = [lib newFunctionWithName:@"plain"];
        ordinary.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> rightHalf = [dev newRenderPipelineStateWithDescriptor:ordinary error:&err];
        if (!rightHalf) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
        id<MTLBuffer> factors = [dev newBufferWithLength:sizeof(MTLQuadTessellationFactorsHalf) options:MTLResourceStorageModeShared];
        for (int i = 0; i < 6; i++) ((uint16_t *)factors.contents)[i] = 0x3c00;  // 1.0
        static const float kCorners[2][8] = {{-1, -1, 0, -1, -1, 1, 0, 1}, {0, -1, 1, -1, 0, 1, 1, 1}};  // the left half, the right half
        id<MTLBuffer> corners = [dev newBufferWithBytes:kCorners length:sizeof kCorners options:MTLResourceStorageModeShared];
        id<MTLBuffer> indices = [dev newBufferWithBytes:(uint32_t[]){0, 1, 2, 3} length:16 options:MTLResourceStorageModeShared];
        MTLDrawPatchIndirectArguments arguments = {.patchCount = 1, .instanceCount = 1};
        id<MTLBuffer> indirect = [dev newBufferWithBytes:&arguments length:sizeof arguments options:MTLResourceStorageModeShared];
        void (^draw)(id<MTLRenderCommandEncoder>, int, int) = ^(id<MTLRenderCommandEncoder> re, int method, int half) {
            [re setVertexBuffer:corners offset:half * sizeof kCorners[0] atIndex:0];
            [re setTessellationFactorBuffer:factors offset:0 instanceStride:0];
            if (method == 0)
                [re drawPatches:4 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
            else if (method == 1)
                [re drawPatches:4 patchIndexBuffer:nil patchIndexBufferOffset:0 indirectBuffer:indirect indirectBufferOffset:0];
            else if (method == 2)
                [re drawIndexedPatches:4 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 controlPointIndexBuffer:indices
                    controlPointIndexBufferOffset:0 instanceCount:1 baseInstance:0];
            else
                [re drawIndexedPatches:4 patchIndexBuffer:nil patchIndexBufferOffset:0 controlPointIndexBuffer:indices controlPointIndexBufferOffset:0
                        indirectBuffer:indirect indirectBufferOffset:0];
        };
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSize height:kSize mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [dev newTextureWithDescriptor:td];
        td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:4 height:1 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        if (@available(macOS 14.0, *)) td.usage |= MTLTextureUsageShaderAtomic;
        td.storageMode = MTLStorageModeManaged;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        int wrong = 0;
        NSMutableString *what = [NSMutableString string];
        const uint64_t half = kSize * kSize / 2;
        for (int method = 0; method < kMethods; method++) {
            id<MTLTexture> counter = [dev newTextureWithDescriptor:td];
            [counter replaceRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0 withBytes:(uint32_t[]){7, 7, 7, 7} bytesPerRow:16];
            id<MTLBuffer> visible = [dev newBufferWithLength:32 options:MTLResourceStorageModeShared];
            memset(visible.contents, 0xAB, 32);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            for (int pass = 0; pass < 1 + atomics; pass++) {
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = target;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                if (!pass) rp.visibilityResultBuffer = visible;
                id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                [re setRenderPipelineState:pipelines[method / 2][pass]];
                if (pass) {
                    [re setFragmentTexture:counter atIndex:0];
                    draw(re, method, 0);
                    draw(re, method, 1);
                } else {  // slot 0: both halves, 1: the left half, 2: nothing, 3: the left half, and the right one by an ordinary draw
                    [re setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0];
                    draw(re, method, 0);
                    draw(re, method, 1);
                    [re setVisibilityResultMode:MTLVisibilityResultModeCounting offset:8];
                    draw(re, method, 0);
                    [re setVisibilityResultMode:MTLVisibilityResultModeCounting offset:16];
                    [re setVisibilityResultMode:MTLVisibilityResultModeCounting offset:24];
                    draw(re, method, 0);
                    [re setRenderPipelineState:rightHalf];
                    [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                }
                [re endEncoding];
            }
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b synchronizeResource:counter];
            [b endEncoding];
            if (!reproRun(cb)) return FAIL(bug, "%s: %s: command buffer failed", name, kNames[method]);
            const uint64_t *counts = visible.contents;
            if (counts[0] != 2 * half || counts[1] != half || counts[2] || counts[3] != 2 * half) {
                wrong++;
                [what appendFormat:@" %s: visibility %llu, %llu, %llu, %llu, want %llu, %llu, 0, %llu;", kNames[method], counts[0], counts[1], counts[2],
                                   counts[3], 2 * half, half, 2 * half];
            }
            uint32_t texels[4] = {0};
            [counter getBytes:texels bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
            if (atomics && (texels[0] != 7 || texels[1] != 7 + 2 * half || texels[2] != 7 || texels[3] != 7)) {
                wrong++;
                [what appendFormat:@" %s: atomics (%u, %u, %u, %u), want (7, %llu, 7, 7);", kNames[method], texels[0], texels[1], texels[2],
                                   texels[3], 7 + 2 * half];
            }
        }
        if (wrong) return FAIL(bug, "%s:%s", name, what.UTF8String);
        return PASS(bug, "%s: visibility results and texture atomics are right in all four kinds of tessellated draws", name);
    }
}
