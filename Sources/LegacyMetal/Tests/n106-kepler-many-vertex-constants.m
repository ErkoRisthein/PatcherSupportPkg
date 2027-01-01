// n106-kepler-many-vertex-constants: the driver bound each constant buffer of the vertex function for both tessellation stages too, in use or
// not, and each pipeline unbound the slots it doesn't use for all of them. After some hundred of these the GPU reads other constants for pixels
// that still run: wrong pixels, wrong addresses, GPU errors. And it bound nothing again for a pipeline with the slots of the one before, though
// that one, without tessellation, had unbound them for these stages: the next tessellated draws had no constants. Kepler.m's item 114 and
// tools/fix_kepler_driver.py (item 113).
// Checks: 12 vertex constants are right in 20,000 draws with ordinary and tessellating pipelines in random order, with buffers, offsets and
// bytes set in between, or before the first pipeline; and pixels that take long see their own draw's constants, while the vertex function's 13
// are bound again by every third draw's pipeline changes, without tessellation and with it. Argument: GPU name.
#import "repro.h"

enum { kConstants = 13, kSide = 70, kDraws = 72, kFlight = 3, kNotes = 64 };         // the slow pixels
enum { kSlots = 12, kTile = 4, kAcross = 64, kPass = 250, kPasses = 80, kKinds = 4 };  // the random walk

static NSString *arguments(int count, NSString *type) {
    NSMutableString *s = [NSMutableString string];
    for (int i = 1; i <= count; i++) [s appendFormat:@", constant %@ &c%d [[buffer(%d)]]", type, i, i];
    return s;
}
static NSString *sum(void) {
    NSMutableString *s = [NSMutableString stringWithString:@"0u"];
    for (int i = 1; i <= kSlots; i++) [s appendFormat:@" + c%d * %du", i, 2 * i + 1];
    return s;
}

static int slowPixels(id<MTLDevice> dev, BOOL tessellating, double seconds, NSString *__strong *what) {  // draws with wrong pixels, or -1: an error
    NSError *err = nil;
    NSMutableString *check = [NSMutableString string];
    for (int i = 1; i <= kConstants; i++) [check appendFormat:@" + (c%d != 7)", i];
    NSString *src = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct V { float4 at [[position]]; uint serial [[flat]]; uint bad [[flat]]; };\n"
        "static float4 corner(uint i) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "vertex V none(uint i [[vertex_id]], uint n [[instance_id]]) { return {corner(i), n, 0}; }\n"
        "vertex V full(uint i [[vertex_id]], uint n [[instance_id]]%@) { return {corner(i), n, uint(0%@)}; }\n"
        "[[patch(triangle, 3)]] vertex V patch(float3 w [[position_in_patch]], uint n [[instance_id]]%@) {\n"
        "    return {corner(0) * w.x + corner(1) * w.y + corner(2) * w.z, n, uint(0%@)};\n"
        "}\n"
        "fragment void look(V in [[stage_in]], texture2d_array<uint> t [[texture(0)]], device atomic_uint *count [[buffer(0)]],\n"
        "                   constant uint4 &n [[buffer(1)]], device uint *notes [[buffer(2)]]) {\n"
        "    float f = in.at.x;\n"
        "    for (int i = 0; i < 300; i++) f = sin(f * 1.7f + in.at.y);\n"
        "    const uint texel = t.read(uint2(in.at.xy), n.y, n.z).x;\n"
        "    if (n.x != in.serial || in.bad || f > 100 || texel != 11 + 12 * (in.serial %% 18)) {\n"
        "        const uint k = atomic_fetch_add_explicit(count, 1, memory_order_relaxed);\n"
        "        if (k < 64) {\n"
        "            device uint *note = notes + 6 * k;\n"
        "            note[0] = in.serial, note[1] = n.x, note[2] = n.y, note[3] = n.z, note[4] = in.bad, note[5] = texel;\n"
        "        }\n"
        "    }\n"
        "}\n", arguments(kConstants, @"uint"), check, arguments(kConstants, @"uint"), check];
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
    if (!lib) { *what = err.localizedDescription; return -1; }
    id<MTLRenderPipelineState> pipelines[2];
    for (int k = 0; k < 2; k++) {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:!k ? @"none" : tessellating ? @"patch" : @"full"];
        pd.fragmentFunction = [lib newFunctionWithName:@"look"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
        if (k && tessellating) pd.maxTessellationFactor = 1;
        pipelines[k] = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pipelines[k]) { *what = err.localizedDescription; return -1; }
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType2DArray;
    td.pixelFormat = MTLPixelFormatR8Uint;
    td.width = td.height = kSide;
    td.mipmapLevelCount = 3;
    td.arrayLength = 6;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [dev newTextureWithDescriptor:td];
    td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:kSide height:kSide mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLCommandBuffer> clears = [queue commandBuffer];
    for (int k = 0; k < 18; k++) {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = texture;
        pass.colorAttachments[0].level = k / 6;
        pass.colorAttachments[0].slice = k % 6;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(11 + 12 * k, 0, 0, 0);
        [[clears renderCommandEncoderWithDescriptor:pass] endEncoding];
    }
    [clears commit];
    id<MTLBuffer> count[kFlight], notes[kFlight], own[kFlight], sevens = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    for (int k = 0; k < 1024; k++) ((uint32_t *)sevens.contents)[k] = 7;
    for (int k = 0; k < kFlight; k++) {
        count[k] = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        notes[k] = [dev newBufferWithLength:kNotes * 24 options:MTLResourceStorageModeShared];
        own[k] = [dev newBufferWithLength:kDraws * 256 options:MTLResourceStorageModeShared];
    }
    id<MTLBuffer> factors = [dev newBufferWithLength:sizeof(MTLTriangleTessellationFactorsHalf) options:MTLResourceStorageModeShared];
    for (int k = 0; k < 4; k++) ((uint16_t *)factors.contents)[k] = 0x3c00;  // 1.0
    id<MTLCommandBuffer> flying[kFlight] = {nil};
    NSMutableSet<NSNumber *> *wrong = [NSMutableSet set];
    NSDate *start = [NSDate date];
    uint32_t serial = 0;
    for (long b = 0, left = kFlight; left; b++) @autoreleasepool {
        const int f = b % kFlight;
        if (flying[f]) {
            [flying[f] waitUntilCompleted];
            if (flying[f].error) { *what = [NSString stringWithFormat:@"draws %u and before: %@", serial, flying[f].error.localizedDescription]; return -1; }
            const uint32_t n = *(const uint32_t *)count[f].contents, *note = notes[f].contents;
            for (uint32_t k = 0; k < MIN(n, (uint32_t)kNotes); k++) {
                const uint32_t *o = note + 6 * k, which = o[0] % 18;
                if (!wrong.count) *what = [NSString stringWithFormat:@"a pixel of draw %u read the constants %u, %u, %u instead of %u, %u, %u and the texel %u instead of %u, %u vertex constants wrong",
                                           o[0], o[1], o[2], o[3], o[0], which % 6, which / 6, o[5], 11 + 12 * which, o[4]];
                [wrong addObject:@(o[0])];
            }
        }
        if (-start.timeIntervalSinceNow > seconds) { flying[f] = nil; left--; continue; }
        *(uint32_t *)count[f].contents = 0;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:pass];
        [re setTessellationFactorBuffer:factors offset:0 instanceStride:0];
        [re setFragmentTexture:texture atIndex:0];
        [re setFragmentBuffer:count[f] offset:0 atIndex:0];
        [re setFragmentBuffer:notes[f] offset:0 atIndex:2];
        for (int i = 1; i <= kConstants; i++) [re setVertexBuffer:sevens offset:i * 256 atIndex:i];
        for (int k = 0; k < kDraws; k++, serial++) {
            const uint32_t which = serial % 18, constants[4] = {serial, which % 6, which / 6}, side = kSide >> constants[2];
            memcpy((char *)own[f].contents + k * 256, constants, sizeof constants);
            [re setFragmentBuffer:own[f] offset:k * 256 atIndex:1];
            if (k % 3 == 0) [re setRenderPipelineState:pipelines[0]];
            if (k % 3 == 0 && k) [re setRenderPipelineState:pipelines[1]];  // the first three draws are ordinary ones
            [re setScissorRect:(MTLScissorRect){0, 0, side, side}];
            if (k > 2 && tessellating) [re drawPatches:3 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:serial];
            else [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:1 baseInstance:serial];
        }
        [re endEncoding];
        [cb commit];
        flying[f] = cb;
    }
    if (wrong.count) *what = [*what stringByAppendingFormat:@"; %lu of %u draws wrong", wrong.count, serial];
    return (int)wrong.count;
}

static int randomWalk(id<MTLDevice> dev, NSString *__strong *what) {  // wrong draws, or -1: an error
    static const char *const kNames[kKinds] = {"ordinary", "another ordinary", "tessellating", "another tessellating"};
    NSError *err = nil;
    NSString *slots = arguments(kSlots, @"uint"), *src = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct V { float4 at [[position]]; uint value [[flat]]; };\n"
        "vertex V kind0(uint i [[vertex_id]]%@) { return {float4(i & 1 ? 1 : -1, i & 2 ? 1 : -1, 0, 1), %@}; }\n"
        "vertex V kind1(uint i [[vertex_id]]%@) { return {float4(i & 1 ? 1 : -1, i & 2 ? 1 : -1, 0.5, 1), %@}; }\n"
        "[[patch(quad, 4)]] vertex V kind2(float2 uv [[position_in_patch]]%@) { return {float4(uv * 2 - 1, 0, 1), %@}; }\n"
        "[[patch(quad, 4)]] vertex V kind3(float2 uv [[position_in_patch]]%@) { return {float4(uv * 2 - 1, 0.5, 1), %@}; }\n"
        "fragment uint show(V in [[stage_in]]) { return in.value; }\n", slots, sum(), slots, sum(), slots, sum(), slots, sum()];
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
    if (!lib) { *what = err.localizedDescription; return -1; }
    id<MTLRenderPipelineState> pipelines[kKinds];
    for (int k = 0; k < kKinds; k++) {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:[NSString stringWithFormat:@"kind%d", k]];
        pd.fragmentFunction = [lib newFunctionWithName:@"show"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
        if (k > 1) pd.maxTessellationFactor = 1;
        pipelines[k] = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pipelines[k]) { *what = [NSString stringWithFormat:@"%s: %@", kNames[k], err.localizedDescription]; return -1; }
    }
    id<MTLBuffer> factors = [dev newBufferWithLength:sizeof(MTLQuadTessellationFactorsHalf) options:MTLResourceStorageModeShared];
    for (int i = 0; i < 6; i++) ((uint16_t *)factors.contents)[i] = 0x3c00;  // 1.0
    enum { kValues = 1024, kRows = kPass / kAcross + 1 };
    id<MTLBuffer> buffers[2];
    srandom(113);
    for (int b = 0; b < 2; b++) {
        buffers[b] = [dev newBufferWithLength:kValues * 256 options:MTLResourceStorageModeShared];
        for (int k = 0; k < kValues * 64; k++) ((uint32_t *)buffers[b].contents)[k] = (uint32_t)random();
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kAcross * kTile height:kRows * kTile mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> back = [dev newBufferWithLength:kAcross * kTile * 4 * kRows * kTile options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int wrong = 0;
    for (int p = 0; p < kPasses; p++) @autoreleasepool {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:pass];
        uint32_t now[kSlots + 1] = {0}, want[kPass];
        int bound[kSlots + 1], kind = -1, kinds[kPass], before[kPass];  // bound: which buffer, -1: bytes
        if (p & 1) [re setRenderPipelineState:pipelines[kind = random() % kKinds]];
        for (int i = 1; i <= kSlots; i++) {
            const int at = random() % kValues;
            [re setVertexBuffer:buffers[bound[i] = random() & 1] offset:at * 256 atIndex:i];
            now[i] = ((const uint32_t *)buffers[bound[i]].contents)[at * 64];
        }
        [re setTessellationFactorBuffer:factors offset:0 instanceStride:0];
        for (int k = 0; k < kPass; k++) {
            before[k] = kind;
            const BOOL first = random() & 1;  // the pipeline, then the buffers, or the other way round
            const int next = kind < 0 || random() % 3 ? (int)(random() % kKinds) : kind;
            if (first && next != kind) [re setRenderPipelineState:pipelines[next]];
            for (int changes = random() % 4; changes; changes--) {
                const int i = 1 + random() % kSlots, at = random() % kValues;
                const uint32_t bytes = (uint32_t)random();
                switch (random() % 3) {
                    case 0: [re setVertexBuffer:buffers[bound[i] = random() & 1] offset:at * 256 atIndex:i]; break;
                    case 1:
                        if (bound[i] >= 0) { [re setVertexBufferOffset:at * 256 atIndex:i]; break; }  // else bytes:
                    default: [re setVertexBytes:&bytes length:4 atIndex:i]; bound[i] = -1;
                }
                now[i] = bound[i] < 0 ? bytes : ((const uint32_t *)buffers[bound[i]].contents)[at * 64];
            }
            if (!first && next != kind) [re setRenderPipelineState:pipelines[next]];
            kinds[k] = kind = next;
            want[k] = 0;
            for (int i = 1; i <= kSlots; i++) want[k] += now[i] * (2 * i + 1);
            [re setViewport:(MTLViewport){k % kAcross * kTile, k / kAcross * kTile, kTile, kTile, 0, 1}];
            if (kind > 1) [re drawPatches:4 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
            else [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
        [re endEncoding];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(td.width, td.height, 1) toBuffer:back
             destinationOffset:0 destinationBytesPerRow:td.width * 4 destinationBytesPerImage:0];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.error) { *what = cb.error.localizedDescription; return -1; }
        for (int k = 0; k < kPass; k++) {
            const uint32_t got = ((const uint32_t *)back.contents)[(k / kAcross * kTile + 1) * td.width + k % kAcross * kTile + 1];
            if (got == want[k]) continue;
            if (!wrong++) *what = [NSString stringWithFormat:@"pass %d draw %d, %s after %s: %#x, not %#x", p, k, kNames[kinds[k]], before[k] < 0 ? "none" : kNames[before[k]], got, want[k]];
        }
    }
    if (wrong) *what = [*what stringByAppendingFormat:@"; %d of %d draws wrong", wrong, kPasses * kPass];
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n106-kepler-many-vertex-constants";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        if (reproIsKeplerWithoutFixes(dev)) return SKIP(bug, "%s: a GPU error without our fixes", name);
        NSString *what = nil;
        NSString *failed = randomWalk(dev, &what) ? [@"random pipelines: " stringByAppendingString:what] : nil;
        for (int tessellating = 0; tessellating < 2; tessellating++)
            if (slowPixels(dev, tessellating, 5, &what))
                failed = [NSString stringWithFormat:@"%@slow pixels%s: %@", failed ? [failed stringByAppendingString:@"; "] : @"", tessellating ? " with tessellation" : "", what];
        if (failed) return FAIL(bug, "%s: %s", name, failed.UTF8String);
        return PASS(bug, "%s: vertex constants are right with ordinary and tessellating pipelines, and slow pixels keep their own", name);
    }
}
