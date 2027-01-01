// n128-struct-loops: loops that set whole structs to zero or copy them: for (uint k = i; k < n; k++) w[k] = T{}; or w[k] = u[k ^ 1]. Kepler's compiler plugin
// makes each fill a loop that stores a byte a turn, and its back end takes time that grows with the cube of the struct's size when that is inside another loop: 1.5
// seconds for 64 bytes, 14 for 128, and no end in sight for 188. Copies of less than 64 bytes, or of bytes and half-words, the same. WGSL's workgroup memory starts
// as zeros, so Chrome puts such a loop in front of every WebGPU shader that uses some. Fix: GeForceAIRCompat, NVAIR_FILL_WORDS.
// Each pipeline has 10 seconds to build, 30 on Intel: kept2 (129 half-words by way of a thread's own array) keeps Haswell's register allocator busy for 14, as it does on
// plain OCLP 3.0.0 (13). Then every byte is checked, in buffers, threadgroup memory and a thread's own array: the written ones and those between
// them, which have to keep what they held. Argument: GPU name (default: NVIDIA).
// Also twelve textures that change places between two arrays, one copied whole into the other now and then: their references have to stay in one piece.
#import "repro.h"

static const char *const bug = "n128-struct-loops";
enum { Slots = 24, First = 3, End = 21, Guard = 12, Threads = 8 };  // a slot: the struct, then bytes that no one may touch; slots 3..20 are filled
static const struct { const char *type, *member; int bytes, align; } kTypes[] = {
    {"int", "int p[6]", 24, 4},    {"bytes", "uchar p[61]", 61, 1},  {"halves", "ushort p[129]", 258, 2}, {"ints", "int p[47]", 188, 4},
    {"vectors", "float4 p[8]", 128, 16}, {"many", "int p[300]", 1200, 4}, {"mixed", "float4 p[2]; packed_float3 q; float r[9]", 80, 16}, {"bytesof4", "uchar4 p[17]", 68, 4},
    {"three", "float4 p[3]", 48, 16}, {"few", "int p[15]", 60, 4}, {"shorts", "short p[32]", 64, 2}, {"chars", "char p[64]", 64, 1},
};
enum { Types = sizeof kTypes / sizeof *kTypes, Textures = 12 };
static const char *const kTextures =
    "kernel void textures(array<texture2d<uint>, 12> t [[texture(0)]], constant uint &n [[buffer(1)]], device uint *w [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
    "    array<texture2d<uint>, 12> a = t, b = t;\n"
    "    for (uint k = 0; k < n; k++) { const texture2d<uint> first = a[k % 12]; a[k % 12] = b[(k + 1) % 12]; b[(k * 5) % 12] = first; if (k % 3 == 1) a = b; }\n"
    "    w[i] = a[i % 12].read(uint2(0)).x;\n}\n";
// Which texture is in place i of a after n turns of it
static uint32_t textureAt(unsigned i, unsigned n) {
    uint32_t a[Textures], b[Textures];
    for (unsigned k = 0; k < Textures; k++) a[k] = b[k] = k;
    for (unsigned k = 0; k < n; k++) {
        const uint32_t first = a[k % Textures];
        a[k % Textures] = b[(k + 1) % Textures], b[k * 5 % Textures] = first;
        if (k % 3 == 1) memcpy(a, b, sizeof a);
    }
    return a[i];
}

static NSString *sourceText(void) {
    NSMutableString *s = [NSMutableString stringWithString:@"#include <metal_stdlib>\nusing namespace metal;\n"];
    for (int t = 0; t < Types; t++) {
        [s appendFormat:@"struct T%d { %s; }; struct S%d { T%d body; uchar guard[%d]; };\n", t, kTypes[t].member, t, t, Guard];
        // thread i fills from slot 3 + i on, so most slots are set to zero by several threads. Plain loops: the compiler unrolls them, and only then it's slow
        [s appendFormat:@"kernel void device%d(uint i [[thread_position_in_grid]], constant uint &n [[buffer(1)]], device S%d *w [[buffer(0)]]) {\n"
                         "    for (uint k = i + 3; k < n; k++) w[k].body = T%d{};\n}\n", t, t, t];
        [s appendFormat:@"kernel void shared%d(uint i [[thread_index_in_threadgroup]], constant uint &n [[buffer(1)]], device uchar *out [[buffer(0)]], threadgroup S%d *w [[threadgroup(0)]]) {\n"
                         "    threadgroup uchar *b = (threadgroup uchar *)w; uint size = 24 * sizeof(S%d);\n"
                         "    for (uint k = i; k < size; k += 8) b[k] = out[k];\n    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
                         "    for (uint k = i + 3; k < n; k++) w[k].body = T%d{};\n    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
                         "    for (uint k = i; k < size; k += 8) out[k] = b[k];\n}\n", t, t, t, t];
        // slot k gets the struct of slot k ^ 1 (2..21), straight from buffer to buffer and by way of threadgroup memory
        [s appendFormat:@"kernel void copied%d(uint i [[thread_position_in_grid]], constant uint &n [[buffer(1)]], device S%d *w [[buffer(0)]], const device S%d *from [[buffer(2)]]) {\n"
                         "    for (uint k = i + 3; k < n; k++) w[k].body = from[k ^ 1].body;\n}\n", t, t, t];
        [s appendFormat:@"kernel void carried%d(uint i [[thread_index_in_threadgroup]], constant uint &n [[buffer(1)]], device S%d *w [[buffer(0)]], const device S%d *from [[buffer(2)]], threadgroup S%d *m [[threadgroup(0)]]) {\n"
                         "    for (uint k = i; k < 24; k++) m[k].body = from[k ^ 1].body;\n    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
                         "    for (uint k = i + 3; k < n; k++) w[k].body = m[k].body;\n}\n", t, t, t, t];
        // through a thread's own array, with writes at computed places between two reads of the same one. All threads do the same, the array ends up as ownSlots() says
        [s appendFormat:@"kernel void kept%d(uint i [[thread_position_in_grid]], constant uint &n [[buffer(1)]], device S%d *w [[buffer(0)]], const device S%d *from [[buffer(2)]]) {\n"
                         "    T%d a[6]; for (uint k = 0; k < 6; k++) a[k] = from[k].body;\n"
                         "    for (uint k = 0; k < n; k++) { a[(k * 5) %% 6] = from[k ^ 1].body; a[k %% 6] = a[(k * 5 + 1) %% 6]; }\n"
                         "    T%d x = a[2]; a[(n + 5) %% 6] = from[1].body; T%d y = a[2];\n"
                         "    for (uint k = i + 3; k < n; k++) { if (k %% 4 == 0) w[k].body = x; else if (k %% 4 == 1) w[k].body = y; else w[k].body = a[k %% 6]; }\n}\n", t, t, t, t, t, t];
    }
    // one thread's own array, zeroed again and again between uses; and bytes set to something else than zero
    [s appendString:@"kernel void own(uint i [[thread_position_in_grid]], constant uint &n [[buffer(1)]], device int *out [[buffer(0)]]) {\n"
                     "    T3 w[6]; for (uint k = 0; k < 6; k++) for (uint j = 0; j < 47; j++) w[k].p[j] = int(k * 47 + j + i);\n"
                     "    for (uint t = 0; t < 3; t++) { for (uint k = i % 3; k < n; k++) w[k] = T3{}; w[(i + t) % 6].p[(i * 7 + t) % 47] += 5; }\n"
                     "    for (uint j = 0; j < 282; j++) out[i * 282 + j] = w[j / 47].p[j % 47];\n}\n"
                     "kernel void sevens(uint i [[thread_position_in_grid]], constant uint &n [[buffer(1)]], device S1 *w [[buffer(0)]]) {\n"
                     "    for (uint k = i + 3; k < n; k++) for (uint j = 0; j < 61; j++) w[k].body.p[j] = 7;\n}\n"];
    [s appendString:@(kTextures)];
    return s;
}
// Which of the slots that kept<t> copied from is in slot k after it
static size_t ownSlots(size_t k) {
    size_t a[6], x;
    for (size_t j = 0; j < 6; j++) a[j] = j;
    for (size_t j = 0; j < End; j++) a[j * 5 % 6] = j ^ 1, a[j % 6] = a[(j * 5 + 1) % 6];
    x = a[2], a[(End + 5) % 6] = 1;
    return k % 4 == 0 ? x : k % 4 == 1 ? a[2] : a[k % 6];
}
static uint8_t before(size_t i) { return (uint8_t)(i * 31 + 129) | 1; }  // never 0

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *const name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:sourceText()] options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *pipelines = [NSMutableDictionary dictionary];
    double slowest = 0;
    const int limit = [dev.name containsString:@"Intel"] ? 30 : 10;
    for (NSString *function in [library.functionNames sortedArrayUsingSelector:@selector(compare:)]) {
        __block id<MTLComputePipelineState> made = nil;
        __block NSError *problem = nil;
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        const CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
        [dev newComputePipelineStateWithFunction:[library newFunctionWithName:function] completionHandler:^(id<MTLComputePipelineState> p, NSError *e) { made = p; problem = e; dispatch_semaphore_signal(ready); }];
        if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, limit * NSEC_PER_SEC))) {
            FAIL(bug, "%s: the function %s wasn't built after %d seconds", name, function.UTF8String, limit);
            fflush(NULL);
            _exit(1);  // without waiting for the compiler
        }
        if (!made) return FAIL(bug, "%s: the function %s: %s", name, function.UTF8String, problem.localizedDescription.UTF8String);
        slowest = MAX(slowest, CFAbsoluteTimeGetCurrent() - start);
        if (getenv("SHOW")) printf("%-10s %.2f s\n", function.UTF8String, CFAbsoluteTimeGetCurrent() - start);
        pipelines[function] = made;
    }
    if (getenv("BUILD")) return SKIP(bug, "%s: %lu functions built, the slowest in %.1f s; nothing run (BUILD)", name, pipelines.count, slowest);

    id<MTLCommandQueue> queue = [dev newCommandQueue];
    const uint32_t slots = End, few = 4;
    size_t checked = 0;
    BOOL (^run)(NSString *, id<MTLBuffer>, id<MTLBuffer>, uint32_t, size_t) = ^(NSString *function, id<MTLBuffer> buffer, id<MTLBuffer> from, uint32_t count, size_t shared) {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setComputePipelineState:pipelines[function]];
        [e setBuffer:buffer offset:0 atIndex:0];
        [e setBytes:&count length:4 atIndex:1];
        if (from) [e setBuffer:from offset:0 atIndex:2];
        if (shared) [e setThreadgroupMemoryLength:(shared + 15) / 16 * 16 atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(Threads, 1, 1)];
        [e endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        return (BOOL)(cb.status == MTLCommandBufferStatusCompleted);
    };
    static const char *const kWays[] = {"device", "shared", "copied", "carried", "kept"};
    for (int t = 0; t <= Types; t++)  // the last one: `sevens`, on the bytes' slots
        for (int way = 0; way < (t < Types ? 5 : 1); way++) {
            const int type = t < Types ? t : 1, align = kTypes[type].align, body = kTypes[type].bytes;
            const size_t stride = (body + Guard + align - 1) / align * align, size = stride * Slots, shared = way & 1 ? size : 0;
            if (shared > dev.maxThreadgroupMemoryLength) continue;
            id<MTLBuffer> buffer = [dev newBufferWithLength:size + 64 options:MTLResourceStorageModeShared], from = [dev newBufferWithLength:size options:MTLResourceStorageModeShared];
            uint8_t *bytes = buffer.contents, *source = from.contents;
            for (size_t i = 0; i < size + 64; i++) bytes[i] = before(i);
            for (size_t i = 0; i < size; i++) source[i] = (uint8_t)(i * 73 + i / 251 + 5);
            NSString *function = t == Types ? @"sevens" : [NSString stringWithFormat:@"%s%d", kWays[way], t];
            if (!run(function, buffer, way > 1 ? from : nil, slots, shared)) return FAIL(bug, "%s: GPU error in %s", name, function.UTF8String);
            for (size_t i = 0; i < size + 64; i++, checked++) {
                const size_t slot = i / stride, at = i % stride;
                const BOOL written = i < size && at < (size_t)body && slot >= First && slot < End;
                const uint8_t want = !written ? before(i) : t == Types ? 7 : way > 1 ? source[(way == 4 ? ownSlots(slot) : slot ^ 1) * stride + at] : 0;
                if (bytes[i] != want)
                    return FAIL(bug, "%s: %s (%d bytes of %s): byte %zu of slot %zu is %d instead of %d", name, function.UTF8String, body, kTypes[type].type, at, slot, bytes[i], want);
            }
        }
    id<MTLBuffer> out = [dev newBufferWithLength:Threads * 282 * 4 options:MTLResourceStorageModeShared];
    memset(out.contents, 0xff, out.length);
    if (!run(@"own", out, nil, few, 0)) return FAIL(bug, "%s: GPU error in own", name);
    for (int i = 0; i < Threads; i++) {
        int w[282];
        for (int j = 0; j < 282; j++) w[j] = j + i;
        for (int turn = 0; turn < 3; turn++) {
            for (uint32_t k = i % 3; k < few; k++) memset(w + k * 47, 0, 47 * 4);
            w[(i + turn) % 6 * 47 + (i * 7 + turn) % 47] += 5;
        }
        for (int j = 0; j < 282; j++, checked += 4)
            if (((const int *)out.contents)[i * 282 + j] != w[j])
                return FAIL(bug, "%s: thread %d's own array holds %d instead of %d at %d", name, i, ((const int *)out.contents)[i * 282 + j], w[j], j);
    }
    // the textures: each has one texel, 1000 + its number
    id<MTLTexture> all[Textures];
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:1 height:1 mipmapped:NO];
    d.storageMode = MTLStorageModeManaged, d.usage = MTLTextureUsageShaderRead;
    for (uint32_t t = 0; t < Textures; t++) {
        const uint32_t texel = 1000 + t;
        [all[t] = [dev newTextureWithDescriptor:d] replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&texel bytesPerRow:4];
    }
    for (uint32_t turns = 0; turns < 40; turns++) {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setComputePipelineState:pipelines[@"textures"]];
        [e setTextures:all withRange:NSMakeRange(0, Textures)], [e setBuffer:out offset:0 atIndex:0], [e setBytes:&turns length:4 atIndex:1];
        [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(Textures, 1, 1)];
        [e endEncoding], [cb commit], [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) return FAIL(bug, "%s: GPU error with the textures", name);
        for (uint32_t i = 0; i < Textures; i++) {
            const uint32_t is = ((const uint32_t *)out.contents)[i], want = 1000 + textureAt(i, turns);
            if (is != want) return FAIL(bug, "%s: after %u turns, place %u has the texture with %u instead of %u", name, turns, i, is, want);
        }
    }
    return PASS(bug, "%s: %lu functions built, the slowest in %.1f s; %zu bytes and %d textures as they should be", name, pipelines.count, slowest, checked, Textures);
} }
