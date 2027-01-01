// storepatterns.h: runs short pieces of code that store to and read from eight numbers, in buffers, threadgroup memory, a function's own arrays and read_write
// textures, in kernels, vertex and fragment functions, and compares them with the same code run here (i172, a69, a70, a71). Before the #import, a test defines
//   PATTERNS(DO)   DO(name, { code }) for each. The code works on the numbers in d and may take u, the same numbers as they were. MEMORY is the kind of
//                  memory in the shader and nothing here. Code with pointers isn't run on textures.
// Arguments of these tests: GPU name; BUILD=1 only builds them; VERBOSE=1 names every wrong one.
#import "repro.h"

typedef uint32_t uint;
typedef uint8_t uchar;
enum { kSide = 16, kRows = kSide * kSide, kNumbers = 8 };

#define MEMORY
#define FUNCTION(name, ...) static void name(uint *d, const uint *u) __VA_ARGS__
PATTERNS(FUNCTION)
#undef MEMORY
typedef struct { const char *name, *code; void (*expected)(uint *d, const uint *u); } Pattern;
#define ENTRY(name, ...) {#name, #__VA_ARGS__, name},
static const Pattern kPatterns[] = {PATTERNS(ENTRY)};

typedef enum { kBuffer, kOwn, kThreadgroup, kTexture, kTextureBuffer, kMemories } Memory;
static const char *const kMemoryNames[kMemories] = {"a buffer", "an array of its own", "threadgroup memory", "a texture", "a texture buffer"},
    *const kSpaces[kMemories] = {"device", "thread", "threadgroup", "", ""};
typedef enum { kKernel, kVertex, kFragment, kStages } Stage;
static const char *const kStageNames[kStages] = {"kernel", "vertex function", "fragment function"};
#define COUNT(list) (sizeof list / sizeof *list)

static id<MTLDevice> device;

static BOOL isTexture(Memory memory) { return memory == kTexture || memory == kTextureBuffer; }
static BOOL canRun(const Pattern *pattern, Memory memory, Stage stage) {
    if (memory == kThreadgroup) return stage == kKernel;
    return !isTexture(memory) || (device.readWriteTextureSupport != MTLReadWriteTextureTierNone && !strstr(pattern->code, "MEMORY") && !strstr(pattern->code, "&d["));
}
// Lets a texture's texels be used like the numbers of an array
static NSString *numbersInTexture(Memory memory) {
    const BOOL isBuffer = memory == kTextureBuffer;
    return [NSString stringWithFormat:@"typedef %s<uint, access::read_write> Texture;\n"
        "struct Number { Texture t; uint row, k;\n"
        "  uint get() const { return t.read(%s).x; }\n"
        "  uint set(uint v) { t.write(uint4(v), %s); t.fence(); return v; }\n"
        "  operator uint() const { return get(); }\n"
        "  uint operator=(uint v) { return set(v); } uint operator=(Number n) { return set(n.get()); }\n"
        "  uint operator+=(uint v) { return set(get() + v); } uint operator-=(uint v) { return set(get() - v); }\n"
        "  uint operator*=(uint v) { return set(get() * v); } uint operator^=(uint v) { return set(get() ^ v); }\n"
        "  uint operator++() { return set(get() + 1); } uint operator--() { return set(get() - 1); }\n"
        "  uint operator++(int) { uint v = get(); set(v + 1); return v; } uint operator--(int) { uint v = get(); set(v - 1); return v; } };\n"
        "struct Numbers { Texture t; uint row; Number operator[](uint k) const { return Number{t, row, k}; } };\n",
        isBuffer ? "texture_buffer" : "texture2d", isBuffer ? "row * 8 + k" : "uint2(k, row)", isBuffer ? "row * 8 + k" : "uint2(k, row)"];
}
static id<MTLTexture> textureFor(Memory memory) {
    const MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    MTLTextureDescriptor *d = memory == kTextureBuffer
        ? [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kRows * kNumbers resourceOptions:0 usage:usage]
        : [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kNumbers height:kRows mipmapped:NO];
    d.usage = usage;
    return [device newTextureWithDescriptor:d];
}

static NSString *source(const Pattern *pattern, Memory memory, Stage stage) {
    NSString *const buffers = isTexture(memory) ? @"const device uint *in [[buffer(0)]], device uint *out [[buffer(1)]], Texture t [[texture(0)]]"
                                               : @"const device uint *in [[buffer(0)]], device uint *out [[buffer(1)]]";
    NSString *const numbers[kMemories] = {@"device uint *d = out + i * 8;", @"uint d[8];", @"threadgroup uint *d = shared + lane * 8;", @"Numbers d{t, i};", @"Numbers d{t, i};"};
    NSString *const signatures[kStages] = {
        [NSString stringWithFormat:@"kernel void f(%@, %@uint i [[thread_position_in_grid]], uint lane [[thread_index_in_threadgroup]]) {", buffers,
            memory == kThreadgroup ? @"threadgroup uint *shared [[threadgroup(0)]], " : @""],
        [NSString stringWithFormat:@"vertex void f(%@, uint i [[vertex_id]]) {", buffers],
        [NSString stringWithFormat:@"vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
            "fragment float4 f(%@, float4 p [[position]]) { uint i = uint(p.y) * %u + uint(p.x);", buffers, kSide]};
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n#define MEMORY %s\n%@%@ const device uint *u = in + i * 8; %@ for (uint k = 0; k < 8; k++) d[k] = u[k];\n"
        "%s\n%@ %@ }\n", reproUniqueComment(), kSpaces[memory], isTexture(memory) ? numbersInTexture(memory) : @"", signatures[stage], numbers[memory], pattern->code,
        memory == kBuffer ? @"" : @"for (uint k = 0; k < 8; k++) out[i * 8 + k] = d[k];", stage == kFragment ? @"return 0;" : @""];
}
typedef struct { id<MTLComputePipelineState> kernel; id<MTLRenderPipelineState> draw; } Pipeline;
static Pipeline pipelineFor(id<MTLLibrary> library, Stage stage, NSError **error) {
    id<MTLFunction> function = [library newFunctionWithName:@"f"];
    if (stage == kKernel) return (Pipeline){[device newComputePipelineStateWithFunction:function error:error], nil};
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if (stage == kVertex) d.vertexFunction = function, d.rasterizationEnabled = NO;
    else d.vertexFunction = [library newFunctionWithName:@"v"], d.fragmentFunction = function;
    return (Pipeline){nil, [device newRenderPipelineStateWithDescriptor:d error:error]};
}
static void run(Pipeline pipeline, Stage stage, id<MTLBuffer> in, id<MTLBuffer> out, id<MTLTexture> numbers) {
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    if (stage == kKernel) {
        enum { kGroup = 32 };
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline.kernel];
        [e setBuffer:in offset:0 atIndex:0], [e setBuffer:out offset:0 atIndex:1];
        if (numbers) [e setTexture:numbers atIndex:0];
        [e setThreadgroupMemoryLength:kGroup * kNumbers * sizeof(uint) atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake(kRows / kGroup, 1, 1) threadsPerThreadgroup:MTLSizeMake(kGroup, 1, 1)];
        [e endEncoding];
    } else {
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:pipeline.draw];
        [e setVertexBuffer:in offset:0 atIndex:0], [e setVertexBuffer:out offset:0 atIndex:1];
        [e setFragmentBuffer:in offset:0 atIndex:0], [e setFragmentBuffer:out offset:0 atIndex:1];
        if (numbers) [e setVertexTexture:numbers atIndex:0], [e setFragmentTexture:numbers atIndex:0];
        [e drawPrimitives:stage == kVertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:stage == kVertex ? kRows : 3];
        [e endEncoding];
    }
    reproRun(commands);
}
static id<MTLBuffer> numbersToWorkOn(void) {
    id<MTLBuffer> buffer = [device newBufferWithLength:kRows * kNumbers * sizeof(uint) options:MTLResourceStorageModeShared];
    uint x = 2463534242u;
    for (unsigned n = 0; n < kRows * kNumbers; n++) x ^= x << 13, x ^= x >> 17, x ^= x << 5, ((uint *)buffer.contents)[n] = x >> (n % 3 * 10);
    return buffer;
}
static NSString *firstWrong(Pipeline pipeline, Stage stage, Memory memory, const Pattern *pattern) {
    id<MTLBuffer> in = numbersToWorkOn(), out = [device newBufferWithLength:in.length options:MTLResourceStorageModeShared];
    run(pipeline, stage, in, out, isTexture(memory) ? textureFor(memory) : nil);
    for (unsigned row = 0; row < kRows; row++) {
        const uint *u = (const uint *)in.contents + row * kNumbers, *got = (const uint *)out.contents + row * kNumbers;
        uint d[kNumbers];
        memcpy(d, u, sizeof d);
        pattern->expected(d, u);
        for (unsigned n = 0; n < kNumbers; n++) if (got[n] != d[n]) return [NSString stringWithFormat:@"number %u of row %u is %u and not %u", n, row, got[n], d[n]];
    }
    return nil;
}

static int runStorePatterns(int argc, char **argv, const char *bug, const char *gpu, const char *fault, const char *success) {
    @autoreleasepool {
        device = reproDevice(argc, argv, gpu);
        if (!device) return SKIP(bug, "no such GPU");
        const BOOL onlyBuilds = getenv("BUILD") != NULL;
        unsigned functions = 0, faults = 0;
        NSString *first = nil;
        for (size_t p = 0; p < COUNT(kPatterns); p++) for (unsigned memory = 0; memory < kMemories; memory++) for (unsigned stage = 0; stage < kStages; stage++) @autoreleasepool {
            if (!canRun(&kPatterns[p], memory, stage)) continue;
            NSError *error = nil;
            id<MTLLibrary> library = [device newLibraryWithSource:source(&kPatterns[p], memory, stage) options:nil error:&error];
            if (!library) return FAIL(bug, "%s: %s: compile: %s", device.name.UTF8String, kPatterns[p].name, error.localizedDescription.UTF8String);
            Pipeline pipeline = pipelineFor(library, stage, &error);
            NSString *wrong = !pipeline.kernel && !pipeline.draw ? error.localizedDescription : onlyBuilds ? nil : firstWrong(pipeline, stage, memory, &kPatterns[p]);
            functions++;
            if (!wrong) continue;
            faults++;
            NSString *what = [NSString stringWithFormat:@"%s in %s, %s: %@", kPatterns[p].name, kMemoryNames[memory], kStageNames[stage], wrong];
            if (getenv("VERBOSE")) printf("  %s\n", what.UTF8String);
            if (!first) first = what;
        }
        if (faults) return FAIL(bug, "%s: %u of %u functions %s: %s", device.name.UTF8String, faults, functions, fault, first.UTF8String);
        return PASS(bug, "%s: %u functions %s", device.name.UTF8String, functions, onlyBuilds ? "build" : success);
    }
}
