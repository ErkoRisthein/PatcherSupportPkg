// callcost [GPU] [part of a name]: what ordinary Metal calls cost, to compare two builds, or ours with plain rc.6: nanoseconds of CPU time while encoding
// (or calling), and of GPU time, for one of each; the best of 15 rounds. A line for each: name, CPU, GPU, with tabs between; "n/a" if the GPU or the
// build can't do it. Run it a few times on each build and compare the files with callcost-compare.py. Default: the first GPU.
// Our fixes track some things only once a program uses them, and then everything costs a little more: the ordinary cases come first, those with textures that
// kernels write, argument buffers and samplers with pixel coordinates last.
// The GPU times of passes that do next to nothing jump between 0 and 4000 ns on the GTX 770, on plain rc.6 as well: only their CPU time says something.
// SKIP=<part of a name>|<another>: leaves those out, for what hangs or aborts: plain rc.6 aborts at "without attachments", and with Ivy Bridge, which has no
// argument buffers, at "argument".
#import <Metal/Metal.h>
#include <time.h>

typedef id<MTLTexture> Texture;
typedef id<MTLCommandBuffer> Commands;
typedef id<MTLRenderCommandEncoder> Render;
typedef id<MTLComputeCommandEncoder> Compute;
typedef id<MTLBlitCommandEncoder> Blit;
enum { kRounds = 15, kCalls = 500, kPasses = 100, kCopies = 100, kBufferBytes = 1 << 22 };
static const MTLTextureType k2D = MTLTextureType2D, k3D = MTLTextureType3D, kSamples = MTLTextureType2DMultisample;
static const MTLPixelFormat kNone = MTLPixelFormatInvalid, kRGBA8 = MTLPixelFormatRGBA8Unorm, kDepth = MTLPixelFormatDepth32Float,
                            kStencil = MTLPixelFormatDepth32Float_Stencil8, kUint = MTLPixelFormatR32Uint;
static const MTLTextureUsage kRead = MTLTextureUsageShaderRead, kWrite = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                             kTarget = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
static const float kZeros[1024];
static const uint32_t kInput[4] = {1, 2};

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLBuffer> buffer, shared, managed;  // private, shared and managed ones
static const char *onlyPart, *skipPart;

static id<MTLSamplerState> samplerWith(BOOL isNormalized, float leastLevel, float mostLevel) {
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    d.normalizedCoordinates = isNormalized, d.lodMinClamp = leastLevel, d.lodMaxClamp = mostLevel;
    return [device newSamplerStateWithDescriptor:d];
}
static double now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static BOOL isWanted(NSString *name) {
    for (NSString *part in skipPart ? [@(skipPart) componentsSeparatedByString:@"|"] : @[]) if ([name containsString:part]) return NO;
    return !onlyPart || [name containsString:@(onlyPart)];
}
static void notAvailable(NSString *name) {
    if (isWanted(name)) printf("%s\tn/a\tn/a\n", name.UTF8String);
}
static void measure(NSString *name, int count, void (^encode)(Commands)) {
    if (!isWanted(name)) return;
    double cpu = INFINITY, gpu = INFINITY;
    for (int round = 0; round < kRounds; round++) @autoreleasepool {
        Commands commands = [queue commandBuffer];
        const double start = now();
        encode(commands);
        cpu = MIN(cpu, now() - start);
        [commands commit];
        [commands waitUntilCompleted];
        if (commands.error) {
            printf("%s\tERROR %s\n", name.UTF8String, commands.error.localizedDescription.UTF8String);
            exit(1);
        }
        gpu = MIN(gpu, (commands.GPUEndTime - commands.GPUStartTime) * 1e9);
    }
    printf("%s\t%.0f\t%.0f\n", name.UTF8String, cpu / count, gpu / count);
    fflush(stdout);
}
static void measureCalls(NSString *name, int count, void (^call)(int i)) {
    if (!isWanted(name)) return;
    double cpu = INFINITY;
    for (int round = 0; round < kRounds; round++) @autoreleasepool {
        const double start = now();
        for (int i = 0; i < count; i++) @autoreleasepool { call(i); }
        cpu = MIN(cpu, now() - start);
    }
    printf("%s\t%.0f\t-\n", name.UTF8String, cpu / count);
    fflush(stdout);
}

static Texture textureWith(MTLTextureType type, MTLPixelFormat format, int side, int levels, int count, MTLTextureUsage usage, MTLStorageMode mode) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = type, d.pixelFormat = format, d.width = d.height = side, d.mipmapLevelCount = levels, d.usage = usage, d.storageMode = mode;
    if (type == k3D) d.depth = count;
    else if (type == kSamples) d.sampleCount = count;
    else d.arrayLength = count;
    return type == kSamples && ![device supportsTextureSampleCount:count] ? nil : [device newTextureWithDescriptor:d];
}
static Texture texture(MTLPixelFormat format, int side, int levels, MTLTextureUsage usage) {
    return textureWith(k2D, format, side, levels, 1, usage, MTLStorageModePrivate);
}
static id<MTLLibrary> library(NSString *source) {
    NSError *error = nil;
    id<MTLLibrary> made = [device newLibraryWithSource:[@"#include <metal_stdlib>\nusing namespace metal;\n" stringByAppendingString:source] options:nil error:&error];
    if (!made) fprintf(stderr, "library: %s\n", error.localizedDescription.UTF8String);
    return made;
}
static id<MTLComputePipelineState> kernel(NSString *source) {  // its function is called k
    NSError *error = nil;
    id<MTLFunction> function = [library(source) newFunctionWithName:@"k"];
    id<MTLComputePipelineState> made = function ? [device newComputePipelineStateWithFunction:function error:&error] : nil;
    if (error) fprintf(stderr, "kernel: %s\n", error.localizedDescription.UTF8String);
    return made;
}
static id<MTLRenderPipelineState> drawing(NSString *fragment, MTLPixelFormat format, int targets, MTLPixelFormat depth, int samples, BOOL blends) {
    if (![device supportsTextureSampleCount:samples]) return nil;
    NSString *const vertex = @"struct V { float4 at [[position]]; float2 uv; };\n"
                              "vertex V v(uint i [[vertex_id]], constant float4 *move [[buffer(0)]]) {\n"
                              "    return {float4(float(i & 1) * 0.01 + move[0].x, float(i >> 1) * 0.01, 0.5, 1), float2(i & 1, i >> 1)};\n"
                              "}\n";
    id<MTLLibrary> functions = library([vertex stringByAppendingString:fragment]);
    if (!functions) return nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [functions newFunctionWithName:@"v"];
    d.fragmentFunction = [functions newFunctionWithName:@"f"];
    for (int i = 0; i < targets; i++) {
        d.colorAttachments[i].pixelFormat = format;
        d.colorAttachments[i].blendingEnabled = blends;
        d.colorAttachments[i].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        d.colorAttachments[i].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    }
    d.depthAttachmentPixelFormat = depth;
    if (depth == kStencil) d.stencilAttachmentPixelFormat = depth;
    d.rasterSampleCount = samples;
    NSError *error = nil;
    id<MTLRenderPipelineState> made = [device newRenderPipelineStateWithDescriptor:d error:&error];
    if (!made) fprintf(stderr, "pipeline: %s\n", error.localizedDescription.UTF8String);
    return made;
}
static MTLRenderPassDescriptor *pass(NSArray<Texture> *colors, Texture depth, Texture resolve, MTLLoadAction load) {
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    for (NSUInteger i = 0; i < colors.count; i++) {
        d.colorAttachments[i].texture = colors[i];
        d.colorAttachments[i].loadAction = load;
        d.colorAttachments[i].storeAction = resolve ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
        d.colorAttachments[i].resolveTexture = resolve;
    }
    d.depthAttachment.texture = depth;
    d.depthAttachment.loadAction = load;
    d.depthAttachment.storeAction = MTLStoreActionStore;
    if (depth.pixelFormat == kStencil) {
        d.stencilAttachment.texture = depth;
        d.stencilAttachment.loadAction = load;
        d.stencilAttachment.storeAction = MTLStoreActionStore;
    }
    return d;
}

// Kernels

static void dispatch(Compute encoder) { [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)]; }
static void measureKernels(void) {
    id<MTLComputePipelineState> first = kernel(@"kernel void k(device uint *o [[buffer(0)]], constant uint4 &i [[buffer(1)]]) { o[i.x] = i.y; }");
    id<MTLComputePipelineState> second = kernel(@"kernel void k(device uint *o [[buffer(0)]], constant uint4 &i [[buffer(1)]]) { o[i.x] = i.y + 7; }");
    id<MTLComputePipelineState> otherSlots = kernel(@"kernel void k(device uint *o [[buffer(3)]], constant uint4 &i [[buffer(5)]]) { o[i.x] = i.y + 9; }");
    void (^begin)(Compute) = ^(Compute e) {
        [e setComputePipelineState:first];
        [e setBuffer:buffer offset:0 atIndex:0];
        [e setBytes:kInput length:sizeof kInput atIndex:1];
    };
    void (^dispatches)(NSString *, void (^)(Compute, int)) = ^(NSString *name, void (^before)(Compute, int)) {
        measure(name, kCalls, ^(Commands commands) {
            Compute e = [commands computeCommandEncoder];
            begin(e);
            for (int i = 0; i < kCalls; i++) {
                before(e, i);
                dispatch(e);
            }
            [e endEncoding];
        });
    };
    measure(@"command buffer, empty", 1, ^(Commands commands) {});
    measure(@"compute encoder, 1 dispatch", kPasses, ^(Commands commands) {
        for (int i = 0; i < kPasses; i++) {
            Compute e = [commands computeCommandEncoder];
            begin(e);
            dispatch(e);
            [e endEncoding];
        }
    });
    dispatches(@"dispatch", ^(Compute e, int i) {});
    dispatches(@"dispatch, setBytes 16", ^(Compute e, int i) { [e setBytes:kInput length:16 atIndex:1]; });
    dispatches(@"dispatch, setBytes 4096", ^(Compute e, int i) { [e setBytes:kZeros length:4096 atIndex:1]; });
    dispatches(@"dispatch, setBuffer", ^(Compute e, int i) { [e setBuffer:i & 1 ? buffer : shared offset:0 atIndex:0]; });
    dispatches(@"dispatch, setBufferOffset", ^(Compute e, int i) { [e setBufferOffset:(i & 7) * 256 atIndex:0]; });
    dispatches(@"dispatch, pipeline changes", ^(Compute e, int i) { [e setComputePipelineState:i & 1 ? first : second]; });
    dispatches(@"dispatch, pipeline with other slots", ^(Compute e, int i) {
        [e setComputePipelineState:i & 1 ? first : otherSlots];
        if (i & 1) return;
        [e setBuffer:buffer offset:0 atIndex:3];
        [e setBytes:kInput length:16 atIndex:5];
    });
    dispatches(@"dispatch, barrier", ^(Compute e, int i) { [e memoryBarrierWithScope:MTLBarrierScopeBuffers]; });
    measure(@"dispatch, indirect", kCalls, ^(Commands commands) {
        memcpy(shared.contents, (uint32_t[3]){1, 1, 1}, 12);
        Compute e = [commands computeCommandEncoder];
        begin(e);
        for (int i = 0; i < kCalls; i++) [e dispatchThreadgroupsWithIndirectBuffer:shared indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [e endEncoding];
    });
    measureCalls(@"commit + wait, empty", 1, ^(int i) {
        Commands commands = [queue commandBuffer];
        [commands commit];
        [commands waitUntilCompleted];
    });
    measureCalls(@"commit + wait, 1 dispatch", 1, ^(int i) {
        Commands commands = [queue commandBuffer];
        Compute e = [commands computeCommandEncoder];
        begin(e);
        dispatch(e);
        [e endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
    });
}
// A kernel with textures in three ways: bound once for many dispatches, bound for each one (the first two change places if they can), an encoder for each.
static void measureTextures(NSString *what, NSString *source, NSArray<Texture> *textures, id<MTLSamplerState> sampler) {
    NSString *const ways[] = {@", bound once", @", bound each time", @", encoder each time"};
    BOOL isAnyWanted = NO;
    for (int way = 0; way < 3; way++) isAnyWanted |= isWanted([what stringByAppendingString:ways[way]]);
    if (!isAnyWanted) return;  // not even compiled
    id<MTLComputePipelineState> pipeline = source ? kernel(source) : nil;
    const BOOL canSwap = textures.count > 1 && textures[0].pixelFormat == textures[1].pixelFormat && textures[0].usage == textures[1].usage;
    for (int way = 0; way < 3; way++) {
        NSString *name = [what stringByAppendingString:ways[way]];
        if (!pipeline) {
            notAvailable(name);
            continue;
        }
        const int count = way == 2 ? kPasses : kCalls;
        measure(name, count, ^(Commands commands) {
            Compute e = nil;
            for (int i = 0; i < count; i++) {
                if (!e) {
                    e = [commands computeCommandEncoder];
                    [e setComputePipelineState:pipeline];
                    [e setBuffer:buffer offset:0 atIndex:0];
                    if (sampler) [e setSamplerState:sampler atIndex:0];
                }
                if (way || !i)
                    for (NSUInteger n = 0; n < textures.count; n++) [e setTexture:textures[way == 1 && i & 1 && canSwap && n < 2 ? 1 - n : n] atIndex:n];
                dispatch(e);
                if (way < 2 && i < count - 1) continue;
                [e endEncoding];
                e = nil;
            }
        });
    }
}
static NSString *const kSampled = @"kernel void k(texture2d<float> a [[texture(0)]], sampler s [[sampler(0)]], texture2d<float, access::write> o [[texture(1)]]) {"
                                   " o.write(a.sample(s, float2(AT), level(0)), uint2(0)); }";
static void measureKernelsWithTextures(void) {
    Texture levels = texture(kRGBA8, 256, 9, kRead), levels2 = texture(kRGBA8, 256, 9, kRead);
    Texture out = texture(kRGBA8, 256, 1, kWrite), out2 = texture(kRGBA8, 256, 1, kWrite);
    NSString *const normalized = [kSampled stringByReplacingOccurrencesOfString:@"AT" withString:@"0.5"];
    measureTextures(@"kernel samples 2", @"kernel void k(texture2d<float> a [[texture(0)]], texture2d<float> b [[texture(1)]], device float4 *o [[buffer(0)]]) {"
                                          " constexpr sampler s; o[0] = a.sample(s, float2(0.5), level(0)) + b.sample(s, float2(0.5), level(0)); }", @[levels, levels2], nil);
    measureTextures(@"kernel samples, app's sampler", normalized, @[levels, out], samplerWith(YES, 0, FLT_MAX));
    measureTextures(@"kernel samples, clamped levels", normalized, @[levels, out], samplerWith(YES, 1, 3));
    measureTextures(@"kernel reads and writes level 0", @"kernel void k(texture2d<float> a [[texture(0)]], texture2d<float, access::write> o [[texture(1)]]) {"
                                                         " o.write(a.read(uint2(1)), uint2(0)); }", @[levels, out], nil);
    measureTextures(@"kernel writes a level", @"kernel void k(texture2d<float, access::write> a [[texture(0)]], texture2d<float, access::write> b [[texture(1)]]) {"
                                               " a.write(1, uint2(0), 2); b.write(1, uint2(0), 1); }", @[texture(kRGBA8, 256, 9, kWrite), texture(kRGBA8, 256, 9, kWrite)], nil);
    measureTextures(@"kernel writes a 3D texture", @"kernel void k(texture3d<float, access::write> a [[texture(0)]]) { a.write(1, uint3(0)); }",
                    @[textureWith(k3D, kRGBA8, 64, 1, 64, kWrite, MTLStorageModePrivate)], nil);
    measureTextures(@"kernel reads and writes read_write R32Float", @"kernel void k(texture2d<float, access::read_write> a [[texture(0)]]) {"
                                                                     " a.write(a.read(uint2(0)) + 1, uint2(0)); }", @[texture(MTLPixelFormatR32Float, 256, 1, kWrite)], nil);
    NSString *const both = @"kernel void k(texture2d<T, access::read_write> a [[texture(0)]], texture2d<T, access::read_write> b [[texture(1)]]) {"
                            " a.write(b.read(uint2(0)) + 1, uint2(0)); }";
    const BOOL canReadAll = device.readWriteTextureSupport == MTLReadWriteTextureTier2;
    measureTextures(@"kernel reads and writes read_write RGBA8", canReadAll ? [both stringByReplacingOccurrencesOfString:@"T," withString:@"float,"] : nil, @[out, out2], nil);
    measureTextures(@"kernel reads and writes read_write R32Uint", [both stringByReplacingOccurrencesOfString:@"T," withString:@"uint,"],
                    @[texture(kUint, 256, 1, kWrite), texture(kUint, 256, 1, kWrite)], nil);
    measureTextures(@"kernel writes 8 textures in an array", @"kernel void k(array<texture2d<float, access::write>, 8> a [[texture(0)]]) {"
                                                              " for (uint i = 0; i < 8; i++) a[i].write(1, uint2(0)); }",
                    @[out, out2, out, out2, out, out2, out, out2], nil);
}
static void measureArgumentBuffers(void) {
    NSString *const encoding = @"argument encoder, 10 things", *const using = @"dispatch, argument buffer + useResource";
    if (!isWanted(encoding) && !isWanted(using)) return;  // before making an encoder
    id<MTLFunction> function = [library(@"struct A { texture2d<float> t[8]; sampler s; device float4 *o; };\n"
                                         "kernel void k(constant A &a [[buffer(0)]], constant uint &i [[buffer(1)]]) { a.o[0] = a.t[i].sample(a.s, float2(0.5), level(0)); }")
        newFunctionWithName:@"k"];
    id<MTLComputePipelineState> pipeline = function ? [device newComputePipelineStateWithFunction:function error:nil] : nil;
    id<MTLArgumentEncoder> arguments = pipeline ? [function newArgumentEncoderWithBufferIndex:0] : nil;
    if (!arguments) {
        notAvailable(encoding);
        notAvailable(using);
        return;
    }
    Texture levels = texture(kRGBA8, 256, 9, kRead), levels2 = texture(kRGBA8, 256, 9, kRead);
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    d.supportArgumentBuffers = YES;
    id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:d];
    const NSUInteger bytes = arguments.encodedLength;
    id<MTLBuffer> encoded = [device newBufferWithLength:bytes * kCalls options:MTLResourceStorageModeShared];
    void (^encode)(int) = ^(int i) {
        [arguments setArgumentBuffer:encoded offset:i * bytes];
        for (int n = 0; n < 8; n++) [arguments setTexture:n & 1 ? levels : levels2 atIndex:n];
        [arguments setSamplerState:sampler atIndex:8];
        [arguments setBuffer:buffer offset:0 atIndex:9];
    };
    for (int i = 0; i < kCalls; i++) encode(i);
    measureCalls(encoding, kCalls, encode);
    measure(using, kCalls, ^(Commands commands) {
        Compute e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        [e setBytes:kInput length:4 atIndex:1];
        for (int i = 0; i < kCalls; i++) {
            [e setBuffer:encoded offset:i * bytes atIndex:0];
            [e useResource:levels usage:MTLResourceUsageRead];
            [e useResource:levels2 usage:MTLResourceUsageRead];
            [e useResource:buffer usage:MTLResourceUsageWrite];
            dispatch(e);
        }
        [e endEncoding];
    });
}

// Passes and draws

static NSString *const kFlat = @"fragment float4 f() { return float4(1, 0, 0, 0.5); }";
static NSString *const kSamplingFragment = @"fragment float4 f(V i [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return t.sample(s, i.uv); }";
static void draw(Render e) { [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; }
static void beginDraws(Render e, id<MTLRenderPipelineState> pipeline) {
    [e setRenderPipelineState:pipeline];
    [e setVertexBytes:kZeros length:16 atIndex:0];
}
static void measureClears(NSString *name, MTLRenderPassDescriptor *descriptor) {
    measure(name, kPasses, ^(Commands commands) {
        for (int i = 0; i < kPasses; i++) [[commands renderCommandEncoderWithDescriptor:descriptor] endEncoding];
    });
}
static void measurePasses(NSString *name, id<MTLRenderPipelineState> pipeline, MTLRenderPassDescriptor *descriptor) {  // with one draw each
    if (!pipeline) return notAvailable(name);
    measure(name, kPasses, ^(Commands commands) {
        for (int i = 0; i < kPasses; i++) {
            Render e = [commands renderCommandEncoderWithDescriptor:descriptor];
            beginDraws(e, pipeline);
            draw(e);
            [e endEncoding];
        }
    });
}
static void measureDraws(NSString *name, id<MTLRenderPipelineState> pipeline, MTLRenderPassDescriptor *descriptor, void (^drawOne)(Render, int)) {
    if (!pipeline) return notAvailable(name);
    measure(name, kCalls, ^(Commands commands) {
        Render e = [commands renderCommandEncoderWithDescriptor:descriptor];
        beginDraws(e, pipeline);
        for (int i = 0; i < kCalls; i++) drawOne(e, i);
        [e endEncoding];
    });
}
static void measureAllPasses(void) {
    const MTLLoadAction clear = MTLLoadActionClear;
    Texture color = texture(kRGBA8, 512, 1, kTarget), depth = texture(kDepth, 512, 1, kTarget), stencil = texture(kStencil, 512, 1, kTarget);
    id<MTLRenderPipelineState> flat = drawing(kFlat, kRGBA8, 1, kNone, 1, NO);
    measureClears(@"pass, only clears", pass(@[color], nil, nil, clear));
    measureClears(@"pass, only clears depth", pass(@[], depth, nil, clear));
    measureClears(@"pass, clears depth and stencil", pass(@[], stencil, nil, clear));
    measurePasses(@"pass, clear + draw", flat, pass(@[color], nil, nil, clear));
    measure(@"pass, clear + draw, new descriptor", kPasses, ^(Commands commands) {  // as most apps do
        for (int i = 0; i < kPasses; i++) @autoreleasepool {
            Render e = [commands renderCommandEncoderWithDescriptor:pass(@[color], nil, nil, clear)];
            beginDraws(e, flat);
            draw(e);
            [e endEncoding];
        }
    });
    measurePasses(@"pass, load + draw", flat, pass(@[color], nil, nil, MTLLoadActionLoad));
    measurePasses(@"pass, don't care + draw", flat, pass(@[color], nil, nil, MTLLoadActionDontCare));
    measurePasses(@"pass, RGBA16Float", drawing(kFlat, MTLPixelFormatRGBA16Float, 1, kNone, 1, NO),
                  pass(@[texture(MTLPixelFormatRGBA16Float, 512, 1, kTarget)], nil, nil, clear));
    measurePasses(@"pass, with depth", drawing(kFlat, kRGBA8, 1, kDepth, 1, NO), pass(@[color], depth, nil, clear));
    measurePasses(@"pass, with depth + stencil", drawing(kFlat, kRGBA8, 1, kStencil, 1, NO), pass(@[color], stencil, nil, clear));
    NSString *const four = @"struct O { float4 a [[color(0)]], b [[color(1)]], c [[color(2)]], d [[color(3)]]; }; fragment O f() { return {1, 1, 1, 1}; }";
    measurePasses(@"pass, 4 targets", drawing(four, kRGBA8, 4, kNone, 1, NO),
                  pass(@[color, texture(kRGBA8, 512, 1, kTarget), texture(kRGBA8, 512, 1, kTarget), texture(kRGBA8, 512, 1, kTarget)], nil, nil, clear));
    for (int samples = 2; samples <= 8; samples *= 2) {
        Texture many = textureWith(kSamples, kRGBA8, 512, 1, samples, kTarget, MTLStorageModePrivate);
        measurePasses([NSString stringWithFormat:@"pass, %d samples resolved", samples], many ? drawing(kFlat, kRGBA8, 1, kNone, samples, NO) : nil,
                      many ? pass(@[many], nil, color, clear) : nil);
        if (samples == 4)
            measurePasses(@"pass, 4 samples with depth", many ? drawing(kFlat, kRGBA8, 1, kDepth, 4, NO) : nil,
                          many ? pass(@[many], textureWith(kSamples, kDepth, 512, 1, 4, kTarget, MTLStorageModePrivate), color, clear) : nil);
    }
    MTLRenderPassDescriptor *atLevel = pass(@[texture(kRGBA8, 512, 10, kTarget)], nil, nil, clear);
    atLevel.colorAttachments[0].level = 3;
    measurePasses(@"pass, at level 3", flat, atLevel);
    if (isWanted(@"pass, without attachments")) {
        MTLRenderPassDescriptor *nothing = [MTLRenderPassDescriptor renderPassDescriptor];
        nothing.renderTargetWidth = nothing.renderTargetHeight = 64;
        nothing.defaultRasterSampleCount = 1;
        measurePasses(@"pass, without attachments", drawing(@"fragment void f() {}", kNone, 0, kNone, 1, NO), nothing);
    }
    enum { kParallel = 8 };  // plain rc.6 waits forever with 64 parts and more in a command buffer (Kepler)
    measure(@"pass, parallel with 4 encoders", kParallel, ^(Commands commands) {
        for (int i = 0; i < kParallel; i++) {
            id<MTLParallelRenderCommandEncoder> all = [commands parallelRenderCommandEncoderWithDescriptor:pass(@[color], nil, nil, clear)];
            for (int n = 0; n < 4; n++) {
                Render e = [all renderCommandEncoder];
                beginDraws(e, flat);
                draw(e);
                [e endEncoding];
            }
            [all endEncoding];
        }
    });
}
static void measureAllDraws(void) {
    Texture color = texture(kRGBA8, 512, 1, kTarget), depth = texture(kDepth, 512, 1, kTarget), stencil = texture(kStencil, 512, 1, kTarget);
    MTLRenderPassDescriptor *target = pass(@[color], nil, nil, MTLLoadActionClear);
    id<MTLRenderPipelineState> flat = drawing(kFlat, kRGBA8, 1, kNone, 1, NO), blending = drawing(kFlat, kRGBA8, 1, kNone, 1, YES);
    void (^draws)(NSString *, void (^)(Render, int)) = ^(NSString *name, void (^before)(Render, int)) {
        measureDraws(name, flat, target, ^(Render e, int i) {
            before(e, i);
            draw(e);
        });
    };
    draws(@"draw", ^(Render e, int i) {});
    measureDraws(@"draw, instanced", flat, target, ^(Render e, int i) {
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:4 baseInstance:1];
    });
    memcpy((char *)shared.contents + 4096, (uint16_t[3]){0, 1, 2}, 6);
    measureDraws(@"draw, indexed", flat, target, ^(Render e, int i) {
        [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16 indexBuffer:shared indexBufferOffset:4096];
    });
    memcpy((char *)shared.contents + 8192, (uint32_t[4]){3, 1, 0, 0}, 16);
    measureDraws(@"draw, indirect", flat, target, ^(Render e, int i) {
        [e drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:shared indirectBufferOffset:8192];
    });
    draws(@"draw, setVertexBytes 16", ^(Render e, int i) { [e setVertexBytes:kZeros length:16 atIndex:0]; });
    draws(@"draw, setVertexBytes 4096", ^(Render e, int i) { [e setVertexBytes:kZeros length:4096 atIndex:0]; });
    draws(@"draw, setVertexBuffer", ^(Render e, int i) { [e setVertexBuffer:shared offset:16384 + (i & 7) * 256 atIndex:0]; });
    draws(@"draw, pipeline changes", ^(Render e, int i) { [e setRenderPipelineState:i & 1 ? flat : blending]; });
    draws(@"draw, barrier for pixels", ^(Render e, int i) {
        [e memoryBarrierWithScope:MTLBarrierScopeBuffers afterStages:MTLRenderStageVertex beforeStages:MTLRenderStageFragment];
    });
    draws(@"draw, barrier for both stages", ^(Render e, int i) {
        [e memoryBarrierWithScope:MTLBarrierScopeBuffers afterStages:MTLRenderStageVertex | MTLRenderStageFragment beforeStages:MTLRenderStageVertex | MTLRenderStageFragment];
    });
    draws(@"draw, viewport + scissor", ^(Render e, int i) {
        [e setViewport:(MTLViewport){0, 0, 512 - (i & 1), 512, 0, 1}];
        [e setScissorRect:(MTLScissorRect){0, 0, 512 - (i & 1), 512}];
    });
    draws(@"draw, cull + winding + bias", ^(Render e, int i) {
        [e setCullMode:i & 1 ? MTLCullModeBack : MTLCullModeNone];
        [e setFrontFacingWinding:i & 2 ? MTLWindingClockwise : MTLWindingCounterClockwise];
        [e setDepthBias:i & 1 slopeScale:0 clamp:0];
    });
    measureDraws(@"draw, blend color", blending, target, ^(Render e, int i) {
        [e setBlendColorRed:i & 1 green:0 blue:0 alpha:1];
        draw(e);
    });
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
    d.depthCompareFunction = MTLCompareFunctionLess;
    d.depthWriteEnabled = YES;
    id<MTLDepthStencilState> writes = [device newDepthStencilStateWithDescriptor:d];
    d.depthWriteEnabled = NO;
    d.frontFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
    id<MTLDepthStencilState> compares = [device newDepthStencilStateWithDescriptor:d];
    measureDraws(@"draw, depth state changes", drawing(kFlat, kRGBA8, 1, kDepth, 1, NO), pass(@[color], depth, nil, MTLLoadActionClear), ^(Render e, int i) {
        [e setDepthStencilState:i & 1 ? writes : compares];
        draw(e);
    });
    measureDraws(@"draw, stencil reference", drawing(kFlat, kRGBA8, 1, kStencil, 1, NO), pass(@[color], stencil, nil, MTLLoadActionClear), ^(Render e, int i) {
        if (!i) [e setDepthStencilState:compares];
        [e setStencilReferenceValue:i & 1];
        draw(e);
    });
    MTLRenderPassDescriptor *counting = pass(@[color], nil, nil, MTLLoadActionClear);
    counting.visibilityResultBuffer = [device newBufferWithLength:kCalls * 8 options:MTLResourceStorageModeShared];
    measureDraws(@"draw, counted (occlusion)", flat, counting, ^(Render e, int i) {
        [e setVisibilityResultMode:MTLVisibilityResultModeCounting offset:i * 8];
        draw(e);
    });
    measureDraws(@"draw, boolean occlusion", flat, counting, ^(Render e, int i) {
        [e setVisibilityResultMode:MTLVisibilityResultModeBoolean offset:i * 8];
        draw(e);
    });

    Texture levels = texture(kRGBA8, 256, 9, kRead), levels2 = texture(kRGBA8, 256, 9, kRead);
    Texture out = texture(kRGBA8, 256, 1, kWrite), out2 = texture(kRGBA8, 256, 1, kWrite);
    id<MTLRenderPipelineState> samples = drawing(kSamplingFragment, kRGBA8, 1, kNone, 1, NO);
    id<MTLSamplerState> plain = samplerWith(YES, 0, FLT_MAX), clamped = samplerWith(YES, 1, 3);
    void (^sampling)(NSString *, void (^)(Render, int)) = ^(NSString *name, void (^before)(Render, int)) {
        measureDraws(name, samples, target, ^(Render e, int i) {
            if (!i) [e setFragmentTexture:levels atIndex:0];
            if (!i) [e setFragmentSamplerState:plain atIndex:0];
            before(e, i);
            draw(e);
        });
    };
    sampling(@"draw, texture changes", ^(Render e, int i) { [e setFragmentTexture:i & 1 ? levels : levels2 atIndex:0]; });
    sampling(@"draw, sampler changes", ^(Render e, int i) { [e setFragmentSamplerState:i & 1 ? plain : clamped atIndex:0]; });
    sampling(@"draw, sampler with lod clamps", ^(Render e, int i) { [e setFragmentSamplerState:plain lodMinClamp:i & 1 lodMaxClamp:4 atIndex:0]; });
    measureDraws(@"draw, 4 textures change", drawing(@"fragment float4 f(V i [[stage_in]], array<texture2d<float>, 4> t [[texture(0)]], sampler s [[sampler(0)]]) {"
                                                      " return t[0].sample(s, i.uv) + t[1].sample(s, i.uv) + t[2].sample(s, i.uv) + t[3].sample(s, i.uv); }",
                                                     kRGBA8, 1, kNone, 1, NO), target, ^(Render e, int i) {
        if (!i) [e setFragmentSamplerState:plain atIndex:0];
        for (int n = 0; n < 4; n++) [e setFragmentTexture:(i + n) & 1 ? levels : levels2 atIndex:n];
        draw(e);
    });
    measureDraws(@"draw, compares depth", drawing(@"fragment float4 f(V i [[stage_in]], depth2d<float> t [[texture(0)]]) {"
                                                   " constexpr sampler s(compare_func::less); return t.sample_compare(s, i.uv, 0.5); }", kRGBA8, 1, kNone, 1, NO),
                 target, ^(Render e, int i) {
        if (!i) [e setFragmentTexture:depth atIndex:0];
        draw(e);
    });
    measureDraws(@"draw, writes a texture", drawing(@"fragment float4 f(V i [[stage_in]], texture2d<float, access::write> t [[texture(0)]]) {"
                                                     " t.write(1, uint2(i.at.xy) & 255); return 1; }", kRGBA8, 1, kNone, 1, NO), target, ^(Render e, int i) {
        [e setFragmentTexture:i & 1 ? out : out2 atIndex:0];
        draw(e);
    });
    id<MTLRenderPipelineState> buffers = drawing(@"fragment float4 f(constant float4 *a [[buffer(0)]], constant float4 *b [[buffer(1)]], constant float4 *c [[buffer(2)]],"
                                                  " constant float4 *d [[buffer(3)]]) { return a[0] + b[0] + c[0] + d[0]; }", kRGBA8, 1, kNone, 1, NO);
    id<MTLRenderPipelineState> otherBuffers = drawing(@"fragment float4 f(constant float4 *a [[buffer(4)]], constant float4 *b [[buffer(6)]]) { return a[0] + b[0]; }",
                                                      kRGBA8, 1, kNone, 1, NO);
    measureDraws(@"draw, 4 fragment buffers", buffers, target, ^(Render e, int i) {
        for (int n = 0; n < 4; n++) [e setFragmentBuffer:shared offset:16384 + ((i + n) & 7) * 256 atIndex:n];
        draw(e);
    });
    measureDraws(@"draw, pipelines with other slots", buffers, target, ^(Render e, int i) {
        for (int n = 0; n < 8 && !i; n++) [e setFragmentBuffer:shared offset:16384 + n * 256 atIndex:n];
        [e setRenderPipelineState:i & 1 ? buffers : otherBuffers];
        draw(e);
    });
}

static void measurePixelCoordinates(void) {
    Texture levels = texture(kRGBA8, 256, 9, kRead), out = texture(kRGBA8, 256, 1, kWrite), out2 = texture(kRGBA8, 256, 1, kWrite);
    NSString *const byPixel = [kSampled stringByReplacingOccurrencesOfString:@"AT" withString:@"3.5"];
    id<MTLSamplerState> pixels = samplerWith(NO, 0, FLT_MAX), plain = samplerWith(YES, 0, FLT_MAX);
    measureTextures(@"kernel samples, pixel coordinates", byPixel, @[levels, out], pixels);
    measureTextures(@"kernel samples, pixel coordinates, no levels", byPixel, @[out2, out], pixels);
    measureTextures(@"kernel samples, own pixel coordinates", @"kernel void k(texture2d<float> a [[texture(0)]], texture2d<float, access::write> o [[texture(1)]]) {"
                                                               " constexpr sampler s(coord::pixel); o.write(a.sample(s, float2(3.5)), uint2(0)); }", @[levels, out], nil);
    id<MTLRenderPipelineState> samples = drawing(kSamplingFragment, kRGBA8, 1, kNone, 1, NO);
    measureDraws(@"draw, pixel sampler by turns", samples, pass(@[texture(kRGBA8, 512, 1, kTarget)], nil, nil, MTLLoadActionClear), ^(Render e, int i) {
        if (!i) [e setFragmentTexture:levels atIndex:0];
        [e setFragmentSamplerState:i & 1 ? plain : pixels atIndex:0];
        draw(e);
    });
}

// Copies

static void measureCopies(void) {
    const MTLOrigin origin = MTLOriginMake(0, 0, 0);
    const MTLSize part = MTLSizeMake(64, 64, 1), whole = MTLSizeMake(512, 512, 1);
    void (^copies)(NSString *, int, void (^)(Blit)) = ^(NSString *name, int count, void (^copy)(Blit)) {
        measure(name, count, ^(Commands commands) {
            Blit e = [commands blitCommandEncoder];
            for (int i = 0; i < count; i++) copy(e);
            [e endEncoding];
        });
    };
    void (^between)(NSString *, Texture, Texture, int, MTLSize) = ^(NSString *name, Texture from, Texture to, int level, MTLSize size) {
        if (!from || !to) return notAvailable(name);
        copies(name, kCopies, ^(Blit e) {
            [e copyFromTexture:from sourceSlice:0 sourceLevel:level sourceOrigin:origin sourceSize:size
                     toTexture:to destinationSlice:0 destinationLevel:level destinationOrigin:origin];
        });
    };
    void (^upload)(NSString *, Texture, int) = ^(NSString *name, Texture to, int rowBytes) {
        copies(name, kCopies, ^(Blit e) {
            [e copyFromBuffer:shared sourceOffset:0 sourceBytesPerRow:rowBytes sourceBytesPerImage:0 sourceSize:part
                    toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
        });
    };
    void (^download)(NSString *, Texture, MTLSize, int, MTLBlitOption) = ^(NSString *name, Texture from, MTLSize size, int rowBytes, MTLBlitOption options) {
        copies(name, kCopies, ^(Blit e) {
            [e copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size
                      toBuffer:shared destinationOffset:0 destinationBytesPerRow:rowBytes destinationBytesPerImage:0 options:options];
        });
    };
    Texture color = texture(kRGBA8, 512, 1, kTarget), color2 = texture(kRGBA8, 512, 1, kTarget), levels = texture(kRGBA8, 512, 10, kTarget),
            levels2 = texture(kRGBA8, 512, 10, kTarget), depth = texture(kDepth, 512, 1, kTarget), stencil = texture(kStencil, 512, 1, kTarget);
    Texture (^many)(void) = ^{ return textureWith(kSamples, kRGBA8, 512, 1, 4, kTarget, MTLStorageModePrivate); };
    Texture (^volume)(void) = ^{ return textureWith(k3D, kRGBA8, 64, 1, 64, kWrite, MTLStorageModePrivate); };
    measure(@"blit encoder, 1 copy", kPasses, ^(Commands commands) {
        for (int i = 0; i < kPasses; i++) {
            Blit e = [commands blitCommandEncoder];
            [e copyFromBuffer:shared sourceOffset:0 toBuffer:buffer destinationOffset:0 size:256];
            [e endEncoding];
        }
    });
    copies(@"copy, buffer to buffer", kCopies, ^(Blit e) { [e copyFromBuffer:shared sourceOffset:0 toBuffer:buffer destinationOffset:0 size:4096]; });
    copies(@"copy, buffer to buffer, odd size", kCopies, ^(Blit e) { [e copyFromBuffer:shared sourceOffset:0 toBuffer:buffer destinationOffset:4 size:4092]; });
    copies(@"fill buffer", kCopies, ^(Blit e) { [e fillBuffer:buffer range:NSMakeRange(0, 4096) value:1]; });
    upload(@"copy, buffer to texture", levels, 256);
    upload(@"copy, BC1", texture(MTLPixelFormatBC1_RGBA, 256, 1, kRead), 128);
    download(@"copy, texture to buffer", levels, part, 256, MTLBlitOptionNone);
    download(@"copy, depth to buffer", depth, whole, 2048, MTLBlitOptionNone);
    download(@"copy, stencil to buffer", stencil, whole, 512, MTLBlitOptionStencilFromDepthStencil);
    between(@"copy, texture to texture", color, levels, 0, part);
    between(@"copy, at a level", levels, levels2, 2, part);
    between(@"copy, depth to depth", depth, texture(kDepth, 512, 1, kTarget), 0, whole);
    between(@"copy, depth + stencil", stencil, texture(kStencil, 512, 1, kTarget), 0, whole);
    between(@"copy, 4 samples", many(), many(), 0, whole);
    between(@"copy, 3D", volume(), volume(), 0, MTLSizeMake(64, 64, 8));
    copies(@"copy, whole texture", kCopies, ^(Blit e) { [e copyFromTexture:color toTexture:color2]; });
    copies(@"generate mipmaps 512", 50, ^(Blit e) { [e generateMipmapsForTexture:levels]; });
    Texture inBoth = textureWith(k2D, kRGBA8, 256, 1, 1, kRead, MTLStorageModeManaged);
    copies(@"synchronize texture", kCopies, ^(Blit e) { [e synchronizeResource:inBoth]; });
    copies(@"synchronize buffer", kCopies, ^(Blit e) { [e synchronizeResource:managed]; });
    static char texels[256 * 256 * 4];
    const MTLRegion all = MTLRegionMake2D(0, 0, 256, 256);
    measureCalls(@"replaceRegion 256 x 256", 50, ^(int i) { [inBoth replaceRegion:all mipmapLevel:0 withBytes:texels bytesPerRow:1024]; });
    measureCalls(@"replaceRegion 8 x 8", 200, ^(int i) { [inBoth replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 withBytes:texels bytesPerRow:32]; });
    measureCalls(@"getBytes 256 x 256", 50, ^(int i) { [inBoth getBytes:texels bytesPerRow:1024 fromRegion:all mipmapLevel:0]; });
}

// New objects

static void measureObjects(void) {
    const MTLStorageMode private = MTLStorageModePrivate;
    measureCalls(@"new buffer, shared 4 KB", 100, ^(int i) { (void)[device newBufferWithLength:4096 options:MTLResourceStorageModeShared]; });
    measureCalls(@"new buffer, private 64 KB", 100, ^(int i) { (void)[device newBufferWithLength:65536 options:MTLResourceStorageModePrivate]; });
    measureCalls(@"new texture, sampled", 50, ^(int i) { (void)texture(kRGBA8, 256, 1, kRead); });
    measureCalls(@"new texture, with levels", 50, ^(int i) { (void)texture(kRGBA8, 256, 9, kRead); });
    measureCalls(@"new texture, managed", 50, ^(int i) { (void)textureWith(k2D, kRGBA8, 256, 1, 1, kRead, MTLStorageModeManaged); });
    measureCalls(@"new texture, target", 50, ^(int i) { (void)texture(kRGBA8, 512, 1, kTarget); });
    measureCalls(@"new texture, depth", 50, ^(int i) { (void)texture(kDepth, 512, 1, kTarget); });
    measureCalls(@"new texture, 4 samples", 50, ^(int i) { (void)textureWith(kSamples, kRGBA8, 512, 1, 4, kTarget, private); });
    measureCalls(@"new texture, writable", 50, ^(int i) { (void)texture(kRGBA8, 256, 1, kWrite); });
    measureCalls(@"new texture, R32Uint writable", 50, ^(int i) { (void)texture(kUint, 256, 1, kWrite); });
    measureCalls(@"new texture, R32Uint 3D writable", 50, ^(int i) { (void)textureWith(k3D, kUint, 64, 1, 64, kWrite, private); });
    measureCalls(@"new texture, array of 6", 50, ^(int i) { (void)textureWith(MTLTextureType2DArray, kRGBA8, 256, 1, 6, kRead, private); });
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:kRGBA8 width:256 height:256 mipmapped:YES];
    d.usage = kWrite | MTLTextureUsagePixelFormatView;
    d.storageMode = private;
    Texture levels = [device newTextureWithDescriptor:d];
    Texture (^view)(Texture, int, int) = ^(Texture of, int level, int count) {
        return [of newTextureViewWithPixelFormat:kRGBA8 textureType:k2D levels:NSMakeRange(level, count) slices:NSMakeRange(0, 1)];
    };
    Texture someLevels = view(levels, 1, 4);
    measureCalls(@"new view, format", 50, ^(int i) { (void)[levels newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB]; });
    measureCalls(@"new view, one level", 50, ^(int i) { (void)view(levels, 2, 1); });
    measureCalls(@"new view, of a view", 50, ^(int i) { (void)view(someLevels, 1, 1); });
    measureCalls(@"new sampler", 100, ^(int i) {
        MTLSamplerDescriptor *sampler = [MTLSamplerDescriptor new];
        sampler.minFilter = i & 1;
        sampler.lodMaxClamp = i;
        (void)[device newSamplerStateWithDescriptor:sampler];
    });
    measureCalls(@"new depth state", 100, ^(int i) {
        MTLDepthStencilDescriptor *state = [MTLDepthStencilDescriptor new];
        state.depthCompareFunction = i & 7;
        (void)[device newDepthStencilStateWithDescriptor:state];
    });
}
static void measureCompiling(void) {
    __block uint32_t number = arc4random() >> 8;  // new code each time, or the shader cache has it
    measureCalls(@"compile a small kernel", 1, ^(int i) {
        (void)kernel([NSString stringWithFormat:@"kernel void k(device uint *o [[buffer(0)]]) { o[0] = o[1] * %uu; }", number++]);
    });
    measureCalls(@"compile a small pipeline", 1, ^(int i) {
        (void)drawing([NSString stringWithFormat:@"fragment float4 f(V i [[stage_in]], texture2d<float> t [[texture(0)]]) {"
                                                  " constexpr sampler s; return t.sample(s, i.uv) + %u.0; }", number++], kRGBA8, 1, kNone, 1, NO);
    });
    measureCalls(@"compile a kernel that writes textures", 1, ^(int i) {
        (void)kernel([NSString stringWithFormat:@"kernel void k(array<texture2d<uint, access::read_write>, 4> a [[texture(0)]], uint2 p [[thread_position_in_grid]]) {"
                                                 " for (uint i = 0; i < 4; i++) a[i].write(a[(i + 1) & 3].read(p) + %uu, p); }", number++]);
    });
}

int main(int count, char **arguments) {
    @autoreleasepool {
        for (id<MTLDevice> each in MTLCopyAllDevices())
            if (!device && (count < 2 || [each.name containsString:@(arguments[1])])) device = each;
        if (!device) return fprintf(stderr, "no such GPU\n"), 2;
        fprintf(stderr, "%s\n", device.name.UTF8String);
        onlyPart = count > 2 ? arguments[2] : NULL;
        skipPart = getenv("SKIP");
        queue = [device newCommandQueue];
        buffer = [device newBufferWithLength:kBufferBytes options:MTLResourceStorageModePrivate];
        shared = [device newBufferWithLength:kBufferBytes options:MTLResourceStorageModeShared];
        managed = [device newBufferWithLength:kBufferBytes options:MTLResourceStorageModeManaged];
        memset(shared.contents, 0, kBufferBytes);
        measureKernels();
        measureAllPasses();
        measureCopies();
        measureObjects();
        measureAllDraws();
        measureKernelsWithTextures();
        measureCompiling();
        measureArgumentBuffers();
        measurePixelCoordinates();
        return 0;
    }
}
