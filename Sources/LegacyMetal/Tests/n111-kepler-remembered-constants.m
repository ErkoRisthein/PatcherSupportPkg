// n111-kepler-remembered-constants: after a switch to a pipeline with other buffer slots the driver binds all vertex constants again, and pixels
// that start late can read other draws' constants while very many are bound. Kepler.m's item 118 remembers what the GPU's slots hold and binds
// only what differs, so what it remembers must be right after everything an app can do in between.
// Checks: the vertex constants of 48,000 draws with 12 pipelines, whose slots overlap in part, a third of them tessellating. In between: bytes,
// buffers, ranges, offsets and nil; several encoders at once, by turns; between encoders, buffers written by the CPU and by the GPU, buffers freed
// and made again, clears, resolves, mipmaps, depth and stencil copies. Argument: GPU name.
#import "repro.h"

enum { kSlots = 24, kPipelines = 12, kTile = 4, kAcross = 64, kRows = 25, kDraws = kAcross * kRows, kPasses = 30, kBuffers = 6, kValues = 64, kStep = 256, kAtOnce = 3 };
typedef struct { uint32_t value[4]; int buffer, at; } Slot;  // what the app set last; buffer -1: bytes, -2: nothing
static uint32_t uses[kPipelines];                            // the slots of each pipeline's vertex function
static uint32_t part(const uint32_t *v, int slot) { return (v[0] ^ v[1] >> 7) * (2 * slot + 1) + (v[2] ^ v[3] << 5) * (2 * slot + 65); }

static id<MTLRenderPipelineState> pipeline(id<MTLDevice> dev, int k, NSString *__strong *what) {
    NSMutableString *slots = [NSMutableString string], *sum = [NSMutableString stringWithString:@"0u"];
    for (int i = 0; i < kSlots; i++)
        if (uses[k] >> i & 1) {
            [slots appendFormat:@", constant uint4 &c%d [[buffer(%d)]]", i, i];
            [sum appendFormat:@" + (c%d.x ^ c%d.y >> 7) * %du + (c%d.z ^ c%d.w << 5) * %du", i, i, 2 * i + 1, i, i, 2 * i + 65];
        }
    NSString *src = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nstruct V { float4 at [[position]]; uint value [[flat]]; };\n"
        "%@%@) { return {float4(%@ * 2 - 1, 0, 1), %@}; }\nfragment uint show(V in [[stage_in]]) { return in.value; }\n",
        k % 3 == 2 ? @"[[patch(quad, 4)]] vertex V corner(float2 uv [[position_in_patch]]" : @"vertex V corner(uint i [[vertex_id]]", slots,
        k % 3 == 2 ? @"uv" : @"float2(i & 1, i >> 1)", sum];
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"corner"];
    pd.fragmentFunction = [lib newFunctionWithName:@"show"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    if (k % 3 == 2) pd.maxTessellationFactor = 1;
    id<MTLRenderPipelineState> made = lib ? [dev newRenderPipelineStateWithDescriptor:pd error:&err] : nil;
    if (!made) *what = err.localizedDescription;
    return made;
}

static id<MTLTexture> texture(id<MTLDevice> dev, MTLPixelFormat format, int width, int height, int samples, BOOL levels) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:levels];
    if (samples > 1) td.textureType = MTLTextureType2DMultisample, td.sampleCount = samples;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}

// Work of the driver's own between two encoders: it draws clears, resolves, mipmaps and stencil copies
static void otherWork(id<MTLDevice> dev, id<MTLCommandBuffer> cb, id<MTLBuffer> spare) {
    static id<MTLTexture> color, samples, depth, depthSamples, depthCopy;
    if (!color) {
        color = texture(dev, MTLPixelFormatRGBA8Unorm, 64, 64, 1, YES), samples = texture(dev, MTLPixelFormatRGBA8Unorm, 64, 64, 4, NO);
        depth = texture(dev, MTLPixelFormatDepth32Float_Stencil8, 64, 64, 1, NO), depthCopy = texture(dev, MTLPixelFormatDepth32Float_Stencil8, 64, 64, 1, NO);
        depthSamples = texture(dev, MTLPixelFormatDepth32Float_Stencil8, 64, 64, 4, NO);
    }
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.colorAttachments[0].texture = samples;
    p.colorAttachments[0].resolveTexture = color;
    p.colorAttachments[0].loadAction = MTLLoadActionClear;
    p.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
    p.depthAttachment.texture = p.stencilAttachment.texture = depthSamples;
    p.depthAttachment.resolveTexture = depth;
    p.depthAttachment.loadAction = p.stencilAttachment.loadAction = MTLLoadActionClear;
    p.depthAttachment.storeAction = MTLStoreActionMultisampleResolve;
    [[cb renderCommandEncoderWithDescriptor:p] endEncoding];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit generateMipmapsForTexture:color];
    [blit copyFromTexture:depth sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(64, 64, 1) toTexture:depthCopy destinationSlice:0
         destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit copyFromTexture:depth sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(64, 64, 1) toBuffer:spare destinationOffset:0
        destinationBytesPerRow:256 destinationBytesPerImage:256 * 64 options:MTLBlitOptionStencilFromDepthStencil];
    [blit endEncoding];
}

static int walk(id<MTLDevice> dev, NSString *__strong *what) {  // wrong draws, or -1: an error
    srandom(118);
    id<MTLRenderPipelineState> pipelines[kPipelines];
    for (int k = 0; k < kPipelines; k++) {
        // 0 to 24 slots; some differ from the one before in a single slot only
        uses[k] = k % 4 == 3 ? uses[k - 1] ^ 1u << random() % kSlots : (uint32_t)(random() & random() << (k & 1) * 32) & ((1u << kSlots) - 1);
        if (k == 0) uses[k] = 0;
        if (k == 1) uses[k] = (1u << kSlots) - 1;
        if (!(pipelines[k] = pipeline(dev, k, what))) return -1;
    }
    id<MTLBuffer> factors = [dev newBufferWithLength:sizeof(MTLQuadTessellationFactorsHalf) options:MTLResourceStorageModeShared];
    for (int i = 0; i < 6; i++) ((uint16_t *)factors.contents)[i] = 0x3c00;  // 1.0
    id<MTLTexture> target = texture(dev, MTLPixelFormatR32Uint, kAcross * kTile, kRows * kTile, 1, NO);
    id<MTLBuffer> back = [dev newBufferWithLength:kAcross * kTile * 4 * kRows * kTile options:MTLResourceStorageModeShared];
    id<MTLBuffer> spare = [dev newBufferWithLength:256 * 64 options:MTLResourceStorageModeShared], buffers[kBuffers] = {nil};
    id<MTLBuffer> source = [dev newBufferWithLength:kValues * kStep options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    static uint32_t values[kBuffers][kValues][4], want[kDraws];
    static int kinds[kDraws], before[kDraws];
    int wrong = 0;
    for (int p = 0; p < kPasses; p++) @autoreleasepool {
        // The GPU is idle: some buffers get new contents, some go away and others take their place
        for (int b = 0; b < kBuffers; b++) {
            if (!buffers[b] || random() % 3 == 0) {
                buffers[b] = nil;
                buffers[b] = [dev newBufferWithLength:kValues * kStep options:MTLResourceStorageModeShared];
            } else if (random() & 1) continue;
            for (int v = 0; v < kValues; v++) {
                for (int i = 0; i < 4; i++) values[b][v][i] = (uint32_t)random();
                memcpy((char *)buffers[b].contents + v * kStep, values[b][v], 16);
            }
        }
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        const int written = random() % kBuffers;  // by the GPU, between two encoders
        for (int half = 0; half < 2; half++) {
            const BOOL parallel = p % 3 == 2;
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = target;
            pass.colorAttachments[0].loadAction = half ? MTLLoadActionLoad : MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLParallelRenderCommandEncoder> all = parallel ? [cb parallelRenderCommandEncoderWithDescriptor:pass] : nil;
            const int encoders = parallel ? kAtOnce : 1;
            id<MTLRenderCommandEncoder> res[kAtOnce] = {nil};
            Slot slots[kAtOnce][kSlots];
            int kind[kAtOnce];
            for (int e = 0; e < encoders; e++) {
                res[e] = parallel ? [all renderCommandEncoder] : [cb renderCommandEncoderWithDescriptor:pass];
                [res[e] setTessellationFactorBuffer:factors offset:0 instanceStride:0];
                for (int i = 0; i < kSlots; i++) slots[e][i].buffer = -2;
                kind[e] = -1;
            }
            for (int k = half * kDraws / 2; k < (half + 1) * kDraws / 2; k++) {
                const int e = (int)(random() % encoders);  // encoders by turns
                __unsafe_unretained id<MTLRenderCommandEncoder> re = res[e];
                Slot *now = slots[e];
                before[k] = kind[e];
                const int next = kind[e] < 0 || random() % 4 ? (int)(random() % kPipelines) : kind[e];
                const BOOL first = random() & 1;  // the pipeline, then the buffers, or the other way round
                if (first && next != kind[e]) [re setRenderPipelineState:pipelines[next]];
                for (int changes = (int)(random() % 5); changes > 0; changes--) {
                    const int i = (int)(random() % kSlots), b = (int)(random() % kBuffers), at = (int)(random() % kValues), n = 1 + (int)(random() % MIN(4, kSlots - i));
                    switch (random() % 6) {
                        case 0:
                            for (int c = 0; c < 4; c++) if (now[i].buffer == -2 || random() & 1) now[i].value[c] = (uint32_t)random();  // often in part the same
                            now[i].buffer = -1;
                            [re setVertexBytes:now[i].value length:16 atIndex:i];
                            break;
                        case 1:
                            if (now[i].buffer >= 0) {
                                [re setVertexBufferOffset:at * kStep atIndex:i];
                                memcpy(now[i].value, values[now[i].buffer][now[i].at = at], 16);
                                break;
                            }  // else a buffer:
                        case 2:
                            [re setVertexBuffer:buffers[b] offset:at * kStep atIndex:i];
                            now[i].buffer = b;
                            memcpy(now[i].value, values[b][now[i].at = at], 16);
                            break;
                        case 3: {
                            id<MTLBuffer> some[4] = {nil};
                            NSUInteger offsets[4] = {0};
                            for (int j = 0; j < n; j++) {
                                some[j] = buffers[(b + j) % kBuffers];
                                offsets[j] = (at + j) % kValues * kStep;
                                now[i + j].buffer = (b + j) % kBuffers;
                                memcpy(now[i + j].value, values[now[i + j].buffer][now[i + j].at = (at + j) % kValues], 16);
                            }
                            [re setVertexBuffers:some offsets:offsets withRange:NSMakeRange(i, n)];
                            break;
                        }
                        case 4:
                            [re setVertexBuffer:nil offset:0 atIndex:i];
                            if (random() & 1 && now[i].buffer >= 0) [re setVertexBuffer:buffers[now[i].buffer] offset:now[i].at * kStep atIndex:i];  // the same again
                            else now[i].buffer = -2;
                            break;
                        default:  // the same again
                            if (now[i].buffer == -1) [re setVertexBytes:now[i].value length:16 atIndex:i];
                            else if (now[i].buffer >= 0) [re setVertexBuffer:buffers[now[i].buffer] offset:now[i].at * kStep atIndex:i];
                    }
                }
                for (int i = 0; i < kSlots; i++)
                    if (uses[next] >> i & 1 && now[i].buffer == -2) {  // what the pipeline reads must be there
                        const int b = (int)(random() % kBuffers), at = (int)(random() % kValues);
                        [re setVertexBuffer:buffers[b] offset:at * kStep atIndex:i];
                        now[i].buffer = b;
                        memcpy(now[i].value, values[b][now[i].at = at], 16);
                    }
                if (!first && next != kind[e]) [re setRenderPipelineState:pipelines[next]];
                kinds[k] = kind[e] = next;
                want[k] = 0;
                for (int i = 0; i < kSlots; i++) if (uses[next] >> i & 1) want[k] += part(now[i].value, i);
                [re setViewport:(MTLViewport){k % kAcross * kTile, k / kAcross * kTile, kTile, kTile, 0, 1}];
                if (next % 3 == 2) [re drawPatches:4 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
                else [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            }
            for (int e = 0; e < encoders; e++) [res[e] endEncoding];
            [all endEncoding];
            if (half) break;
            otherWork(dev, cb, spare);
            for (int v = 0; v < kValues; v++) {
                for (int i = 0; i < 4; i++) values[written][v][i] = (uint32_t)random();
                memcpy((char *)source.contents + v * kStep, values[written][v], 16);
            }
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit copyFromBuffer:source sourceOffset:0 toBuffer:buffers[written] destinationOffset:0 size:kValues * kStep];
            [blit endEncoding];
        }
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(target.width, target.height, 1) toBuffer:back
             destinationOffset:0 destinationBytesPerRow:target.width * 4 destinationBytesPerImage:0];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.error) { *what = cb.error.localizedDescription; return -1; }
        for (int k = 0; k < kDraws; k++) {
            const uint32_t got = ((const uint32_t *)back.contents)[(k / kAcross * kTile + 1) * target.width + k % kAcross * kTile + 1];
            if (got == want[k]) continue;
            if (!wrong++) *what = [NSString stringWithFormat:@"pass %d draw %d, slots %#x%s after %#x%s%s: %#x, not %#x", p, k, uses[kinds[k]], kinds[k] % 3 == 2 ? " tessellating" : "",
                before[k] < 0 ? 0 : uses[before[k]], before[k] >= 0 && before[k] % 3 == 2 ? " tessellating" : "", p % 3 == 2 ? ", encoders by turns" : "", got, want[k]];
        }
    }
    if (wrong) *what = [*what stringByAppendingFormat:@"; %d of %d draws wrong", wrong, kPasses * kDraws];
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n111-kepler-remembered-constants";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        NSString *what = nil;
        if (walk(dev, &what)) return FAIL(bug, "%s: %s", dev.name.UTF8String, what.UTF8String);
        return PASS(bug, "%s: each of %d draws reads the vertex constants set last", dev.name.UTF8String, kPasses * kDraws);
    }
}
