// n123-arguments-after-a-barrier: after a memory barrier inside a render pass, an indirect draw gets the arguments that an earlier draw has written.
// Kepler's front end reads the command stream ahead of the draws, and the arguments are part of it, so they were fetched before the barrier.
// a54 tests barriers for all ways to read, with one kind of draw. Here are all four: with and without indices, with and without tessellation.
// Checks: 16 rounds in each pass; in each, a pixel writes a new number of instances over the one that the last round has used, and after a barrier (by scope or
// by resource) a draw adds 1 to its own cell per instance. Arguments: GPU name.
#import "repro.h"

static const char *const bug = "n123-arguments-after-a-barrier";
enum { kRounds = 16, kPasses = 10, kCell = 4, kWords = 5 };
typedef enum { Plain, Indexed, Patches, IndexedPatches, kKinds } Kind;
static const char *const kKindNames[kKinds] = {"draw", "indexed draw", "patches", "indexed patches"};
typedef struct { uint32_t words[kWords], round; } Settings;  // the arguments to write, and the round, which is the cell
static NSString *const kSource = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct Settings { uint words[5], round; };\n"
"static float4 corner(uint round, float2 at) { return float4((float(round) + at.x) / 8 - 1, at.y * 2 - 1, 0, 1); }\n"
"vertex float4 cell(uint i [[vertex_id]], constant Settings &s [[buffer(0)]]) { return corner(s.round, float2(i % 3 == 1 ? 2 : 0, i % 3 == 2 ? 2 : 0)); }\n"
"[[patch(triangle, 3)]] vertex float4 patch(float3 at [[position_in_patch]], constant Settings &s [[buffer(0)]]) { return corner(s.round, at.xy * 2); }\n"
"fragment float one() { return 1; }\n"
"fragment void write(constant Settings &s [[buffer(0)]], device uint *arguments [[buffer(1)]]) {\n"
"    uint x = s.round;\n"
"    for (uint i = 0; i < 500; i++) x = x * 1664525 + 1013904223;\n"  // so that the draw after it would be too early
"    for (uint i = 0; i < 5; i++) arguments[i] = s.words[i] + (x == 12345 ? 1 : 0);\n"
"}\n";

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *const name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLRenderPipelineState> writer = nil, draws[kKinds] = {nil};
    for (int kind = -1; kind < kKinds; kind++) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        const BOOL hasPatches = kind >= Patches;
        d.vertexFunction = [library newFunctionWithName:hasPatches ? @"patch" : @"cell"];
        d.fragmentFunction = [library newFunctionWithName:kind < 0 ? @"write" : @"one"];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
        if (kind < 0) d.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
        d.colorAttachments[0].blendingEnabled = kind >= 0;
        d.colorAttachments[0].sourceRGBBlendFactor = d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
        if (kind == IndexedPatches) d.tessellationControlPointIndexType = MTLTessellationControlPointIndexTypeUInt16;
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:d error:&error];
        if (!pipeline) return hasPatches ? SKIP(bug, "%s: no tessellation (%s)", name, error.localizedDescription.UTF8String) : FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        if (kind < 0) writer = pipeline;
        else draws[kind] = pipeline;
    }
    const uint16_t indices[3] = {0, 1, 2}, factors[4] = {0x3c00, 0x3c00, 0x3c00, 0x3c00};  // 1.0 in half precision
    id<MTLBuffer> indexBuffer = [dev newBufferWithBytes:indices length:sizeof indices options:0], factorBuffer = [dev newBufferWithBytes:factors length:sizeof factors options:0];
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:kRounds * kCell height:kCell mipmapped:NO];
    t.storageMode = MTLStorageModePrivate;
    t.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> target = [dev newTextureWithDescriptor:t];
    id<MTLBuffer> result = [dev newBufferWithLength:kRounds * kCell * kCell * sizeof(float) options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    NSMutableString *report = [NSMutableString string];
    NSUInteger bad = 0, cases = 0;
    for (Kind kind = 0; kind < kKinds; kind++) for (int isShared = 0; isShared < 2; isShared++) for (int byResource = 0; byResource < 2; byResource++) {
        id<MTLBuffer> arguments = [dev newBufferWithLength:256 options:isShared ? MTLResourceStorageModeShared : MTLResourceStorageModePrivate];
        NSUInteger wrong = 0;
        for (uint32_t pass = 0; pass < kPasses; pass++) @autoreleasepool {
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            [blit fillBuffer:arguments range:NSMakeRange(0, arguments.length) value:0];  // the first round would draw nothing
            [blit endEncoding];
            MTLRenderPassDescriptor *descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
            descriptor.colorAttachments[0].texture = target;
            descriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
            descriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
            descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:descriptor];
            [encoder setTessellationFactorBuffer:factorBuffer offset:0 instanceStride:0];
            for (uint32_t round = 0; round < kRounds; round++) {
                const uint32_t instances = (round + pass) % 7 + 1;
                // vertices or indices, or 1 patch; instances; the first ones and the first instance are 0
                const Settings settings = {{kind >= Patches ? 1 : 3, instances, 0, 0, 0}, round};
                [encoder setScissorRect:(MTLScissorRect){round * kCell, 0, kCell, kCell}];
                [encoder setVertexBytes:&settings length:sizeof settings atIndex:0];
                [encoder setRenderPipelineState:writer];
                [encoder setFragmentBytes:&settings length:sizeof settings atIndex:0];
                [encoder setFragmentBuffer:arguments offset:0 atIndex:1];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                if (byResource) [encoder memoryBarrierWithResources:&arguments count:1 afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageVertex];
                else [encoder memoryBarrierWithScope:MTLBarrierScopeBuffers afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageVertex];
                [encoder setRenderPipelineState:draws[kind]];
                if (kind == Plain) [encoder drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:arguments indirectBufferOffset:0];
                if (kind == Indexed)
                    [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt16 indexBuffer:indexBuffer indexBufferOffset:0
                                    indirectBuffer:arguments indirectBufferOffset:0];
                if (kind == Patches) [encoder drawPatches:3 patchIndexBuffer:nil patchIndexBufferOffset:0 indirectBuffer:arguments indirectBufferOffset:0];
                if (kind == IndexedPatches)
                    [encoder drawIndexedPatches:3 patchIndexBuffer:nil patchIndexBufferOffset:0 controlPointIndexBuffer:indexBuffer controlPointIndexBufferOffset:0
                                 indirectBuffer:arguments indirectBufferOffset:0];
                // the next round writes the arguments only after this draw has read them
                [encoder memoryBarrierWithScope:MTLBarrierScopeBuffers afterStages:MTLRenderStageFragment beforeStages:MTLRenderStageFragment];
            }
            [encoder endEncoding];
            blit = [commands blitCommandEncoder];
            [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kRounds * kCell, kCell, 1)
                         toBuffer:result destinationOffset:0 destinationBytesPerRow:kRounds * kCell * sizeof(float) destinationBytesPerImage:0];
            [blit endEncoding];
            [commands commit];
            [commands waitUntilCompleted];
            if (commands.error) return FAIL(bug, "%s: GPU error with %s (%s)", name, kKindNames[kind], commands.error.localizedDescription.UTF8String);
            const float *pixels = result.contents;
            for (uint32_t round = 0; round < kRounds; round++) {
                const float expected = (round + pass) % 7 + 1;
                BOOL isRight = YES;
                for (int i = 0; i < kCell * kCell; i++) isRight &= pixels[(i / kCell) * kRounds * kCell + round * kCell + i % kCell] == expected;
                wrong += !isRight;
            }
        }
        cases++;
        if (!wrong) continue;
        bad++;
        [report appendFormat:@"%s%s, %s arguments, barrier by %s: %lu", report.length ? "; " : "", kKindNames[kind], isShared ? "shared" : "private", byResource ? "resource" : "scope",
                             (unsigned long)wrong];
    }
    if (bad) return FAIL(bug, "%s: %lu of %lu kinds of indirect draws had other arguments than the draw before the barrier wrote (rounds of %d): %s", name, (unsigned long)bad,
                         (unsigned long)cases, kRounds * kPasses, report.UTF8String);
    return PASS(bug, "%s: %lu kinds of indirect draws after a barrier, %d rounds each, all right", name, (unsigned long)cases, kRounds * kPasses);
}}
