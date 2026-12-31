// n104-kepler-texture-atomics-in-argument-buffers: MSL 3.1 texture atomics on textures of an argument buffer, as MoltenVK 1.4 makes them for every Vulkan
// app (Godot 4.7's FSR 2). Kepler's plugin has no texture atomics; item 58 gave the shader the buffer of a texture bound directly, so these still failed
// to compile. Now the handle in the argument buffer has the address of the texture's buffer.
// Checks: every operation, a texture picked from an array, a nested argument buffer, signed textures, a fragment function, one counter for all threads,
// in managed and private textures and ones that are render targets too (as MoltenVK's are), and plain reads and writes of the same textures.
// Fix: LegacyMetalCompat and GeForceAIRCompat, item 110 (NVAIR_TEXTURE_ATOMICS). Argument: GPU name (default: NVIDIA).
#import "repro.h"

static NSString *const kSource = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct Textures { texture2d<uint, access::read_write> first; array<texture2d<uint, access::read_write>, 3> several; texture2d<int, access::read_write> numbers; };\n"
    "struct Outer { float unused; constant Textures *textures; };\n"
    "kernel void ops(constant Textures &a [[buffer(3)]], device uint *r [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
    "    if (i >= 333u) return;\n"
    "    const uint2 c = uint2(i % 37u, i / 37u);\n"
    "    device uint *o = r + i * 16u;\n"
    "    o[0] = a.first.atomic_fetch_add(c, 5u).x; o[1] = a.first.atomic_fetch_sub(c, 2u).x;\n"
    "    o[2] = a.first.atomic_fetch_max(c, 7000u).x; o[3] = a.first.atomic_fetch_min(c, 6500u).x;\n"
    "    o[4] = a.first.atomic_fetch_and(c, 0xff0fu).x; o[5] = a.first.atomic_fetch_or(c, 0x30u).x;\n"
    "    o[6] = a.first.atomic_fetch_xor(c, 5u).x; o[7] = a.first.atomic_exchange(c, i * 3u).x;\n"
    "    uint4 e = uint4(i * 3u); o[8] = a.first.atomic_compare_exchange_weak(c, &e, i * 3u + 1u) ? 1u : 0u; o[9] = e.x;\n"
    "    uint4 f = uint4(12345u); o[10] = a.first.atomic_compare_exchange_weak(c, &f, 9u) ? 1u : 0u; o[11] = f.x;\n"
    "    o[12] = a.first.atomic_load(c).x; a.first.atomic_store(uint4(i + 77u), c); o[13] = a.first.atomic_load(c).x;\n"
    "    a.first.atomic_fetch_add(uint2(37u + i, 0u), 1u); a.first.atomic_fetch_add(uint2(0u, 9u + i), 1u);\n"  // outside the texture
    "}\n"
    "kernel void picks(constant Textures &a [[buffer(0)]], uint i [[thread_position_in_grid]]) { a.several[i % 3u].atomic_fetch_add(uint2(i % 7u, 1u), i); }\n"
    "kernel void nested(constant Outer &o [[buffer(1)]], uint i [[thread_position_in_grid]]) { o.textures->first.atomic_fetch_max(uint2(3u, 2u), i * 100u); }\n"
    "kernel void numbers(constant Textures &a [[buffer(0)]], ushort2 at [[thread_position_in_grid]]) { a.numbers.atomic_fetch_min(at, -int(at.x) - 5); a.numbers.atomic_fetch_add(at, -7); }\n"
    "kernel void counts(constant Textures &a [[buffer(0)]], device uint *seen [[buffer(1)]], uint i [[thread_position_in_grid]]) { seen[i] = a.several[2].atomic_fetch_add(uint2(0u), 1u).x; }\n"
    "kernel void plain(constant Textures &a [[buffer(0)]], uint2 at [[thread_position_in_grid]]) { a.several[1].write(uint4(a.several[1].read(at).x * 2u + at.x), at); }\n"
    "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
    "fragment float4 marks(float4 at [[position]], constant Textures &a [[buffer(0)]]) { a.first.atomic_fetch_add(uint2(1u, 0u), 1u); a.first.atomic_fetch_max(uint2(2u, 0u), uint(at.x)); return 1; }\n";
enum { kWide = 37, kHigh = 9, kTexels = kWide * kHigh, kTextures = 5, kSide = 24 };

int main(int argc, char **argv) { @autoreleasepool {
    const char *const bug = "n104-kepler-texture-atomics-in-argument-buffers";
    id<MTLDevice> device = reproDevice(argc, argv, "NVIDIA");
    if (!device) return SKIP(bug, "no such GPU");
    if (@available(macOS 14.0, *)) {} else return SKIP(bug, "texture atomics are MSL 3.1 (macOS 14)");
    if (device.argumentBuffersSupport != MTLArgumentBuffersTier2) return SKIP(bug, "no writable textures in argument buffers");
    const char *const gpu = device.name.UTF8String;
    NSError *error = nil;
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = MTLLanguageVersion3_1;
    id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:options error:&error];
    if (!library) return FAIL(bug, "%s: compile: %s", gpu, error.localizedDescription.UTF8String);
    NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *pipelines = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"ops", @"picks", @"nested", @"numbers", @"counts", @"plain"]) {
        pipelines[name] = [device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:&error];
        if (!pipelines[name]) return FAIL(bug, "%s: %s: %s", gpu, name.UTF8String, error.localizedDescription.UTF8String);
    }
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [library newFunctionWithName:@"full"], p.fragmentFunction = [library newFunctionWithName:@"marks"], p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> marks = [device newRenderPipelineStateWithDescriptor:p error:&error];
    if (!marks) return FAIL(bug, "%s: marks: %s", gpu, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [device newCommandQueue];

    for (int way = 0; way < 3; way++) {
        const BOOL private = way > 0, isTarget = way == 2;
        const char *const kind = isTarget ? "private and a target" : private ? "private" : "managed";
        uint32_t start[kTexels];
        for (uint32_t i = 0; i < kTexels; i++) start[i] = i % kWide + 1000 * (i / kWide);
        id<MTLBuffer> starts = [device newBufferWithBytes:start length:sizeof start options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
        for (int i = 0; i < kTextures; i++) {  // first, several[3], numbers
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:i == 4 ? MTLPixelFormatR32Sint : MTLPixelFormatR32Uint width:kWide height:kHigh mipmapped:NO];
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            if (@available(macOS 14.0, *)) d.usage |= MTLTextureUsageShaderAtomic;
            if (isTarget) d.usage |= MTLTextureUsageRenderTarget;
            d.storageMode = private ? MTLStorageModePrivate : MTLStorageModeManaged;
            [textures addObject:[device newTextureWithDescriptor:d]];
            [blit copyFromBuffer:starts sourceOffset:0 sourceBytesPerRow:kWide * 4 sourceBytesPerImage:sizeof start sourceSize:MTLSizeMake(kWide, kHigh, 1) toTexture:textures[(NSUInteger)i]
                destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        [blit endEncoding];
        if (isTarget) {  // picked texture 0 is cleared to 5
            MTLRenderPassDescriptor *clear = [MTLRenderPassDescriptor renderPassDescriptor];
            clear.colorAttachments[0].texture = textures[1], clear.colorAttachments[0].loadAction = MTLLoadActionClear, clear.colorAttachments[0].storeAction = MTLStoreActionStore;
            clear.colorAttachments[0].clearColor = MTLClearColorMake(5, 0, 0, 0);
            [[commands renderCommandEncoderWithDescriptor:clear] endEncoding];
        }
        id<MTLArgumentEncoder> inner = [[library newFunctionWithName:@"picks"] newArgumentEncoderWithBufferIndex:0], outer = [[library newFunctionWithName:@"nested"] newArgumentEncoderWithBufferIndex:1];
        id<MTLBuffer> arguments = [device newBufferWithLength:inner.encodedLength options:MTLResourceStorageModeShared], outerArguments = [device newBufferWithLength:outer.encodedLength options:MTLResourceStorageModeShared];
        [inner setArgumentBuffer:arguments offset:0];
        [inner setTexture:textures[0] atIndex:0];
        [inner setTextures:(const id<MTLTexture>[]){textures[1], textures[2], textures[3]} withRange:NSMakeRange(1, 3)];
        [inner setTexture:textures[4] atIndex:4];
        if (@available(macOS 13.0, *))
            for (NSUInteger i = 0; private && !isTarget && i < kTextures; i++) ((MTLResourceID *)arguments.contents)[i] = textures[i].gpuResourceID;  // as apps may do it themselves
        [outer setArgumentBuffer:outerArguments offset:0];
        [outer setBuffer:arguments offset:0 atIndex:1];
        id<MTLBuffer> results = [device newBufferWithLength:kTexels * 64 options:MTLResourceStorageModeShared], seen = [device newBufferWithLength:4096 * 4 options:MTLResourceStorageModeShared];
        NSMutableArray<id<MTLBuffer>> *copies = [NSMutableArray array];
        void (^copy)(int) = ^(int i) {
            id<MTLBuffer> to = [device newBufferWithLength:sizeof start options:MTLResourceStorageModeShared];
            id<MTLBlitCommandEncoder> b = [commands blitCommandEncoder];
            [b copyFromTexture:textures[(NSUInteger)i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kWide, kHigh, 1) toBuffer:to destinationOffset:0
                destinationBytesPerRow:kWide * 4 destinationBytesPerImage:sizeof start];
            [b endEncoding];
            [copies addObject:to];
        };
        void (^run)(NSString *, NSUInteger, MTLSize, MTLSize) = ^(NSString *name, NSUInteger at, MTLSize grid, MTLSize group) {
            id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
            [e setComputePipelineState:pipelines[name]];
            const BOOL isOps = [name isEqualToString:@"ops"], isNested = [name isEqualToString:@"nested"];
            if (!isNested) [e setBuffer:arguments offset:0 atIndex:at];
            if (isOps) [e setBuffer:results offset:0 atIndex:0];
            else [e setBuffer:isNested ? outerArguments : seen offset:0 atIndex:1];
            for (id<MTLTexture> t in textures) [e useResource:t usage:MTLResourceUsageRead | MTLResourceUsageWrite];
            [e useResource:arguments usage:MTLResourceUsageRead];
            [e dispatchThreads:grid threadsPerThreadgroup:group];
            [e endEncoding];
        };
        run(@"ops", 3, MTLSizeMake(352, 1, 1), MTLSizeMake(32, 1, 1));
        copy(0);
        run(@"picks", 0, MTLSizeMake(2100, 1, 1), MTLSizeMake(64, 1, 1));
        copy(1), copy(2), copy(3);
        run(@"numbers", 0, MTLSizeMake(kWide, kHigh, 1), MTLSizeMake(8, 8, 1));
        copy(4);
        run(@"nested", 1, MTLSizeMake(500, 1, 1), MTLSizeMake(50, 1, 1));
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [device newTextureWithDescriptor:d], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> render = [commands renderCommandEncoderWithDescriptor:pass];
        [render setRenderPipelineState:marks];
        [render setFragmentBuffer:arguments offset:0 atIndex:0];
        [render useResource:textures[0] usage:MTLResourceUsageRead | MTLResourceUsageWrite stages:MTLRenderStageFragment];
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [render endEncoding];
        copy(0);
        run(@"counts", 0, MTLSizeMake(4096, 1, 1), MTLSizeMake(64, 1, 1));
        copy(3);
        run(@"plain", 0, MTLSizeMake(kWide, kHigh, 1), MTLSizeMake(8, 8, 1));
        copy(2);
        if (!reproRun(commands)) return FAIL(bug, "%s, %s: the GPU failed: %s", gpu, kind, commands.error.localizedDescription.UTF8String);

        static const char *const kOps[14] = {"fetch_add", "fetch_sub", "fetch_max", "fetch_min", "fetch_and", "fetch_or", "fetch_xor", "exchange",
                                             "compare_exchange (match)", "its expected", "compare_exchange (no match)", "its expected", "load", "load after store"};
        for (uint32_t i = 0; i < kTexels; i++) {
            uint32_t v = start[i], want[14];
            want[0] = v; v += 5; want[1] = v; v -= 2; want[2] = v; v = MAX(v, 7000u); want[3] = v; v = MIN(v, 6500u);
            want[4] = v; v &= 0xff0f; want[5] = v; v |= 0x30; want[6] = v; v ^= 5; want[7] = v;
            want[8] = 1; want[9] = i * 3; want[10] = 0; want[11] = i * 3 + 1; want[12] = i * 3 + 1; want[13] = i + 77;
            const uint32_t *const got = (const uint32_t *)results.contents + i * 16;
            for (int k = 0; k < 14; k++)
                if (got[k] != want[k]) return FAIL(bug, "%s, %s: %s on texel %u returned %u, not %u", gpu, kind, kOps[k], i, got[k], want[k]);
        }
        uint32_t sums[3 * 7] = {0};
        for (uint32_t i = 0; i < 2100; i++) sums[i % 3 * 7 + i % 7] += i;
        const uint32_t *const started = start, *const summed = sums;  // blocks can't use arrays
        uint32_t (^wants)(int, uint32_t) = ^uint32_t(int copied, uint32_t i) {
            const uint32_t x = i % kWide, y = i / kWide, *const s = summed + 7 * (copied >= 1 && copied <= 3 ? copied - 1 : copied == 7 ? 1 : 2);
            const uint32_t picked = (isTarget && copied == 1 ? 5 : started[i]) + (y == 1 && x < 7 ? s[x] : 0);
            switch (copied) {
            case 0: return i + 77;
            case 4: return (uint32_t)(MIN((int)started[i], -(int)x - 5) - 7);
            case 5: return x == 3 && y == 2 ? 49900 : i == 1 ? 1 + 77 + kSide * kSide : i == 2 ? 2 + 77 : i + 77;
            case 6: return picked + (i ? 0 : 4096);
            case 7: return picked * 2 + x;
            default: return picked;
            }
        };
        static const char *const kCopies[] = {"every operation", "picked texture 0", "picked texture 1", "picked texture 2", "signed", "nested buffer and fragment function", "counter", "plain read and write"};
        for (int c = 0; c < (int)copies.count; c++)
            for (uint32_t i = 0; i < kTexels; i++) {
                const uint32_t got = ((const uint32_t *)copies[(NSUInteger)c].contents)[i], want = wants(c, i);
                if (got != want) return FAIL(bug, "%s, %s, %s: texel %u is %d, not %d", gpu, kind, kCopies[c], i, (int)got, (int)want);
            }
        uint64_t sum = 0;
        for (int i = 0; i < 4096; i++) sum += ((const uint32_t *)seen.contents)[i];
        if (sum != 4096ull * 4095 / 2) return FAIL(bug, "%s, %s: the counter's threads didn't get every number once", gpu, kind);
    }
    return PASS(bug, "%s: texture atomics in argument buffers right", gpu);
}}
