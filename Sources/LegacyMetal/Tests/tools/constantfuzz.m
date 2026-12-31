// constantfuzz <first seed> <last seed> [GPU name]: n111 with other seeds and more ways to read. For each seed, 12 pipelines whose vertex functions read
// some of 31 buffer slots, each as a constant, a constant at a computed index, a device buffer or a vertex attribute, a third of them tessellating, and
// whose fragment functions read some of 8 slots; draws with bytes, buffers, ranges, offsets and nil in between, several encoders by turns, buffers of
// other sizes, written by the CPU and the GPU, freed and made again, and work of the driver's own. Prints seed: right, or the first wrong draw.
// Exit code: 0 all right, 1 something wrong. A library that ignores offsets when it compares constants fails with every seed.
#import "../repro.h"

enum { kSlots = 31, kPixelSlots = 8, kPipelines = 12, kTile = 4, kAcross = 64, kRows = 25, kDraws = kAcross * kRows, kPasses = 6, kBuffers = 6, kValues = 64, kStep = 256, kAtOnce = 3 };
typedef struct { uint32_t value[4]; int buffer, at; } Slot;  // what the app set last; buffer -1: bytes, -2: nothing
static uint32_t uses[kPipelines], pixelUses[kPipelines];     // the slots of each pipeline's vertex and fragment functions
static int ways[kPipelines][kSlots], pixelWays[kPipelines][kPixelSlots];  // how each is read: 0 constant, 1 at an index, 2 device, 3 vertex attribute
static uint32_t part(const uint32_t *v, int slot) { return (v[0] ^ v[1] >> 7) * (2 * slot + 1) + (v[2] ^ v[3] << 5) * (2 * slot + 65); }

static id<MTLRenderPipelineState> pipeline(id<MTLDevice> dev, int k, NSString *__strong *what) {
    static const char *const kTypes[] = {"constant uint4 &", "constant uint4 *", "const device uint4 &"};
    const BOOL patch = k % 3 == 2;
    MTLVertexDescriptor *vd = nil;
    NSMutableString *slots = [NSMutableString string], *sum = [NSMutableString stringWithString:@"0u"], *in = [NSMutableString string];
    NSMutableString *pixelSlots = [NSMutableString string], *pixelSum = [NSMutableString string];
    for (int i = 0; i < kSlots; i++) {
        if (!(uses[k] >> i & 1)) continue;
        const int way = ways[k][i];
        NSString *c = [NSString stringWithFormat:way == 3 ? @"in.c%d" : way == 1 ? @"c%d[1 + (n >> 30)]" : @"c%d", i];
        if (way == 3) {
            if (!vd) vd = [MTLVertexDescriptor vertexDescriptor];
            [in appendFormat:@" uint4 c%d [[attribute(%d)]];", i, i];
            vd.attributes[i].format = MTLVertexFormatUInt4;
            vd.attributes[i].bufferIndex = i;
            vd.layouts[i].stride = kStep;
            vd.layouts[i].stepFunction = patch ? MTLVertexStepFunctionPerPatch : MTLVertexStepFunctionPerInstance;
        } else [slots appendFormat:@", %sc%d [[buffer(%d)]]", kTypes[way], i, i];
        [sum appendFormat:@" + (%@.x ^ %@.y >> 7) * %du + (%@.z ^ %@.w << 5) * %du", c, c, 2 * i + 1, c, c, 2 * i + 65];
    }
    for (int i = 0; i < kPixelSlots; i++) {
        if (!(pixelUses[k] >> i & 1)) continue;
        NSString *c = [NSString stringWithFormat:pixelWays[k][i] == 1 ? @"p%d[1 + (uint(in.at.x) >> 20)]" : @"p%d", i];
        [pixelSlots appendFormat:@", %sp%d [[buffer(%d)]]", kTypes[pixelWays[k][i]], i, i];
        [pixelSum appendFormat:@" + (%@.x ^ %@.y >> 7) * %du + (%@.z ^ %@.w << 5) * %du", c, c, 2 * (i + 32) + 1, c, c, 2 * (i + 32) + 65];
    }
    if (vd) [slots insertString:@", In in [[stage_in]]" atIndex:0];
    NSString *src = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nstruct V { float4 at [[position]]; uint value [[flat]]; };\n%@\n"
        "%@%@) { return {float4(%@ * 2 - 1, 0, 1), %@}; }\nfragment uint show(V in [[stage_in]]%@) { return in.value%@; }\n",
        vd ? [NSString stringWithFormat:@"struct In {%@ };", in] : @"",
        patch ? @"[[patch(quad, 4)]] vertex V corner(float2 uv [[position_in_patch]], uint n [[patch_id]]" : @"vertex V corner(uint n [[vertex_id]]", slots,
        patch ? @"uv" : @"float2(n & 1, n >> 1)", sum, pixelSlots, pixelSum];
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&err];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"corner"];
    pd.fragmentFunction = [lib newFunctionWithName:@"show"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    pd.vertexDescriptor = vd;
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

static int walk(id<MTLDevice> dev, unsigned seed, NSString *__strong *what) {  // wrong draws, or -1: an error
    srandom(seed);
    const int most = (int)(random() % 3);  // how many slots: few, some, many
    id<MTLRenderPipelineState> pipelines[kPipelines];
    for (int k = 0; k < kPipelines; k++) {
        const uint32_t some = (uint32_t)(random() & (most ? -1 : random()) & (random() | (most == 2 ? random() : 0)));
        const BOOL like = k % 4 == 3;  // like the one before, but for one slot or one way
        uses[k] = like ? uses[k - 1] ^ (random() & 1) << random() % kSlots : some & ((1u << kSlots) - 1);
        pixelUses[k] = (uint32_t)(random() & random()) & ((1u << kPixelSlots) - 1);
        for (int i = 0; i < kSlots; i++) ways[k][i] = like && random() % 8 ? ways[k - 1][i] : random() % 5 ? (int)(random() % 5 % 3) : 3;
        for (int i = 0; i < kPixelSlots; i++) pixelWays[k][i] = (int)(random() % 3);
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
                buffers[b] = [dev newBufferWithLength:kValues * kStep + random() % 4 * 32768 options:MTLResourceStorageModeShared];
            } else if (random() & 1) continue;
            for (int v = 0; v < kValues; v++) {
                for (int i = 0; i < 4; i++) values[b][v][i] = (uint32_t)random();
                for (int i = 0; i < 2; i++) memcpy((char *)buffers[b].contents + v * kStep + i * 16, values[b][v], 16);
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
            Slot slots[kAtOnce][kSlots], pixels[kAtOnce][kPixelSlots];
            uint32_t twice[8];
            int kind[kAtOnce];
            for (int e = 0; e < encoders; e++) {
                res[e] = parallel ? [all renderCommandEncoder] : [cb renderCommandEncoderWithDescriptor:pass];
                [res[e] setTessellationFactorBuffer:factors offset:0 instanceStride:0];
                for (int i = 0; i < kSlots; i++) slots[e][i].buffer = -2;
                for (int i = 0; i < kPixelSlots; i++) pixels[e][i].buffer = -2;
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
                            { memcpy(twice, now[i].value, 16), memcpy(twice + 4, now[i].value, 16); [re setVertexBytes:twice length:32 atIndex:i]; }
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
                            if (now[i].buffer == -1) { memcpy(twice, now[i].value, 16), memcpy(twice + 4, now[i].value, 16); [re setVertexBytes:twice length:32 atIndex:i]; } else if (now[i].buffer >= 0) [re setVertexBuffer:buffers[now[i].buffer] offset:now[i].at * kStep atIndex:i];
                    }
                }
                for (int i = 0; i < kSlots; i++)
                    if (uses[next] >> i & 1 && now[i].buffer == -2) {  // what the pipeline reads must be there
                        const int b = (int)(random() % kBuffers), at = (int)(random() % kValues);
                        [re setVertexBuffer:buffers[b] offset:at * kStep atIndex:i];
                        now[i].buffer = b;
                        memcpy(now[i].value, values[b][now[i].at = at], 16);
                    }
                for (int i = 0; i < kPixelSlots; i++) {
                    Slot *one = &pixels[e][i];
                    if (random() % 6 && !(pixelUses[next] >> i & 1 && one->buffer == -2)) continue;
                    if (one->buffer >= 0 && random() & 1) {
                        one->at = (int)(random() % kValues);
                        [re setFragmentBufferOffset:one->at * kStep atIndex:i];
                        memcpy(one->value, values[one->buffer][one->at], 16);
                    } else if (random() & 1) {
                        for (int c = 0; c < 4; c++) one->value[c] = (uint32_t)random();
                        memcpy(twice, one->value, 16), memcpy(twice + 4, one->value, 16);
                        [re setFragmentBytes:twice length:32 atIndex:i];
                        one->buffer = -1;
                    } else {
                        one->buffer = (int)(random() % kBuffers), one->at = (int)(random() % kValues);
                        [re setFragmentBuffer:buffers[one->buffer] offset:one->at * kStep atIndex:i];
                        memcpy(one->value, values[one->buffer][one->at], 16);
                    }
                }
                if (!first && next != kind[e]) [re setRenderPipelineState:pipelines[next]];
                kinds[k] = kind[e] = next;
                want[k] = 0;
                for (int i = 0; i < kSlots; i++) if (uses[next] >> i & 1) want[k] += part(now[i].value, i);
                for (int i = 0; i < kPixelSlots; i++) if (pixelUses[next] >> i & 1) want[k] += part(pixels[e][i].value, i + 32);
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
                for (int i = 0; i < 2; i++) memcpy((char *)source.contents + v * kStep + i * 16, values[written][v], 16);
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
        if (argc < 3) return fprintf(stderr, "usage: constantfuzz <first seed> <last seed> [GPU name]\n"), 2;
        id<MTLDevice> dev = reproDevice(argc > 3 ? 2 : 1, argc > 3 ? argv + 2 : argv, "NVIDIA");
        if (!dev) return fprintf(stderr, "no such GPU\n"), 2;
        int bad = 0;
        for (int seed = atoi(argv[1]); seed <= atoi(argv[2]); seed++) @autoreleasepool {
            NSString *what = nil;
            const int wrong = walk(dev, seed, &what);
            printf("%d: %s\n", seed, wrong ? what.UTF8String : "right");
            fflush(stdout);
            bad += wrong != 0;
        }
        return bad != 0;
    }
}
