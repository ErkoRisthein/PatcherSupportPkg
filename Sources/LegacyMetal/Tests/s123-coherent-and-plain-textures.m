// s123-coherent-and-plain-textures: an MSL 3.2 shader that read a texture with device coherence and, after it, a plain one of the same kind
// and type couldn't be built ("Compiler encountered an internal error"): macOS's translation for the old compilers gives both reads one name.
// Godot 4.8's FSR 2 has such shaders. Fix: LegacyMetalCompat compiles the source with the default coherence (LEGACY_METAL_COHERENT_TEXTURES).
// Builds shaders of float, half, uint and int textures with both kinds in either order, sampled ones, writes, arrays and 3D textures, checks
// every value they read and write, and that a source which needs the coherence as it is still compiles. Argument: GPU name (default: Intel).
#import "repro.h"

enum { N = 16 };

static id<MTLLibrary> compile(id<MTLDevice> dev, NSString *source, BOOL async, NSError **error) {
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = (MTLLanguageVersion)0x30002;  // MTLLanguageVersion3_2
    source = [reproUniqueComment() stringByAppendingString:source];
    if (!async) return [dev newLibraryWithSource:source options:options error:error];
    __block id<MTLLibrary> library = nil;
    __block NSError *problem = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [dev newLibraryWithSource:source options:options completionHandler:^(id<MTLLibrary> l, NSError *e) { library = l; problem = e; dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (error) *error = problem;
    return library;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s123-coherent-and-plain-textures";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    if (!reproMacOSKnowsMSL32()) return SKIP(bug, "Metal 3.2 came with macOS 15");
    const char *name = dev.name.UTF8String;
    if (![dev supportsFamily:MTLGPUFamilyCommon2]) return SKIP(bug, "%s: no read_write textures", name);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    // What every texel holds: 10 * its texture's number (1 to 5) + its x. o[0..N) and o[N..2N): the two reads of the case
    static NSString *const head = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void f(texture2d<T, access::read_write, memory_coherence_device> c [[texture(0)]], texture2d<T, access::read_write> n [[texture(1)]],\n"
        "              texture2d<T> s [[texture(2)]], texture2d_array<T, access::read_write, memory_coherence_device> ca [[texture(3)]],\n"
        "              texture2d_array<T, access::read_write> na [[texture(4)]], device float *o [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
        "    uint2 p(i, 0), q(i, 1);\n";
    struct { NSString *what, *body; float first, second; BOOL writes; } cases[] = {
        {@"coherent, then plain", @"o[i] = float(c.read(p).x); o[i + 16] = float(n.read(p).x);", 10, 20, NO},
        {@"plain, then coherent", @"o[i] = float(n.read(p).x); o[i + 16] = float(c.read(p).x);", 20, 10, NO},
        {@"coherent, then sampled", @"o[i] = float(c.read(p).x); o[i + 16] = float(s.read(p).x);", 10, 30, NO},
        {@"arrays", @"o[i] = float(ca.read(p, 1).x); o[i + 16] = float(na.read(p, 1).x);", 40, 50, NO},
        {@"writes", @"T v = c.read(p).x; c.write(vec<T, 4>(v + T(5)), q); c.fence(); n.write(vec<T, 4>(n.read(p).x + T(6)), q); o[i] = float(c.read(q).x); o[i + 16] = float(s.read(p).x);", 15, 30, YES},
    };
    struct { const char *type; MTLPixelFormat format; } types[] = {
        {"float", MTLPixelFormatR32Float}, {"half", MTLPixelFormatR32Float}, {"uint", MTLPixelFormatR32Uint}, {"int", MTLPixelFormatR32Sint}};
    NSMutableArray<NSString *> *wrong = [NSMutableArray array];
    unsigned checks = 0, unbuilt = 0;  // two are enough: macOS starts the compiler service again only seconds after each crash
    for (size_t t = 0; t < sizeof types / sizeof *types; t++) for (size_t k = 0; k < sizeof cases / sizeof *cases && unbuilt < 2; k++) @autoreleasepool {
        NSString *label = [NSString stringWithFormat:@"%s %@", types[t].type, cases[k].what];
        NSString *source = [[head stringByReplacingOccurrencesOfString:@"T," withString:[@(types[t].type) stringByAppendingString:@","]] stringByReplacingOccurrencesOfString:@"<T>" withString:[NSString stringWithFormat:@"<%s>", types[t].type]];
        source = [[@"" stringByAppendingFormat:@"%@typedef %s T;\n", source, types[t].type] stringByAppendingFormat:@"%@\n}\n", cases[k].body];
        checks++;
        NSError *error = nil;
        id<MTLLibrary> library = compile(dev, source, k & 1, &error);
        id<MTLComputePipelineState> pipeline = library ? [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"f"] error:&error] : nil;
        if (!pipeline) { [wrong addObject:[NSString stringWithFormat:@"%@: %@", label, [error.localizedDescription componentsSeparatedByString:@"\n"][0]]]; unbuilt++; continue; }
        id<MTLTexture> textures[5];
        for (int n = 0; n < 5; n++) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:types[t].format width:N height:2 mipmapped:NO];
            if (n > 2) d.textureType = MTLTextureType2DArray, d.arrayLength = 2;
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            d.storageMode = MTLStorageModeManaged;
            textures[n] = [dev newTextureWithDescriptor:d];
            uint32_t texels[N * 2];
            for (int i = 0; i < N * 2; i++) {
                float value = 10 * (n + 1) + i % N;
                if (types[t].format == MTLPixelFormatR32Float) memcpy(&texels[i], &value, 4); else texels[i] = (uint32_t)value;
            }
            for (NSUInteger slice = 0; slice < d.arrayLength; slice++)
                [textures[n] replaceRegion:MTLRegionMake2D(0, 0, N, 2) mipmapLevel:0 slice:slice withBytes:texels bytesPerRow:N * 4 bytesPerImage:N * 8];
        }
        id<MTLBuffer> out = [dev newBufferWithLength:N * 8 options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:pipeline];
        [enc setTextures:textures withRange:NSMakeRange(0, 5)];
        [enc setBuffer:out offset:0 atIndex:0];
        [enc dispatchThreads:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(N, 1, 1)];
        [enc endEncoding];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit synchronizeResource:textures[0]];
        [blit synchronizeResource:textures[1]];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        const float *o = out.contents;
        unsigned bad = 0;
        for (int i = 0; i < N; i++) bad += o[i] != cases[k].first + i || o[i + N] != cases[k].second + i;
        for (int n = 0; n < 2 && cases[k].writes; n++) {
            uint32_t row[N];
            [textures[n] getBytes:row bytesPerRow:N * 4 fromRegion:MTLRegionMake2D(0, 1, N, 1) mipmapLevel:0];
            for (int i = 0; i < N; i++) {
                float value = types[t].format == MTLPixelFormatR32Float ? *(float *)&row[i] : (float)row[i];
                bad += value != 10 * (n + 1) + i + 5 + n;
            }
        }
        if (cb.error) [wrong addObject:[NSString stringWithFormat:@"%@: %@", label, cb.error.localizedDescription]];
        else if (bad) [wrong addObject:[NSString stringWithFormat:@"%@: %u values wrong, first reads %g and %g", label, bad, o[0], o[N]]];
    }
    // Two functions that differ in the coherence only: with one coherence for both this doesn't compile
    NSString *overloaded = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "int kind(texture2d<uint, access::read_write, memory_coherence_device>) { return 1; }\nint kind(texture2d<uint, access::read_write>) { return 2; }\n"
        "kernel void f(texture2d<uint, access::read_write, memory_coherence_device> c [[texture(0)]], texture2d<uint, access::read_write> n [[texture(1)]],\n"
        "              device int *o [[buffer(0)]]) { o[0] = kind(c); o[1] = kind(n); }\n";
    NSString *broken = @"#include <metal_stdlib>\nusing namespace metal;\nkernel void f(texture2d<uint, access::read_write, memory_coherence_device> c [[texture(0)]]) { nothing(c); }\n";
    for (int async = 0; async < 2; async++) {
        NSError *error = nil;
        checks += 2;
        if (![compile(dev, overloaded, async, &error) newFunctionWithName:@"f"]) [wrong addObject:[NSString stringWithFormat:@"overloaded functions%s: %@", async ? ", async" : "", error.localizedDescription]];
        error = nil;
        id<MTLLibrary> library = compile(dev, broken, async, &error);
        if (library || ![error.localizedDescription containsString:@"nothing"]) [wrong addObject:[NSString stringWithFormat:@"a source with an error%s: %@", async ? ", async" : "", error]];
    }
    if (wrong.count) return FAIL(bug, "%s: %lu of %u wrong: %s", name, wrong.count, checks, [[wrong subarrayWithRange:NSMakeRange(0, MIN(wrong.count, 6))] componentsJoinedByString:@"; "].UTF8String);
    return PASS(bug, "%s: %u shaders with coherent and plain textures right", name, checks);
} }
