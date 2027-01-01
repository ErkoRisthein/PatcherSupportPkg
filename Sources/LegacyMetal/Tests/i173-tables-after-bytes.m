// i173-tables-after-bytes: a shader with two constant tables, where the second asks for an alignment that the end of the first doesn't have, `constant char
// kLetters[19]` and `constant int kSquare[3][4]`. Haswell, Ivy Bridge: Apple's compiler writes the second right behind the first and reads it from where it should
// be, so that every number is made of the bytes of two. Plain OCLP 3.0.0 has it, too. Fix: IntelTextureAtomics (orderTables).
// Checks: every two of the tables below in both orders, in a kernel and a fragment function, against the numbers that were written down.
// Arguments: GPU name; BUILD=1 only builds them; VERBOSE=1 names every wrong one.
#import "repro.h"

enum { kSide = 8, kReads = kSide * kSide };
typedef struct { const char *name, *declaration, *entry; unsigned count; int (*expected)(unsigned i); } Table;
static int letterAt(unsigned i) { return "metal on old cards"[i]; }
static int fromOne(unsigned i) { return (int)i + 1; }
static int signedOne(unsigned i) { return i & 1 ? -((int)i + 1) : (int)i + 1; }
static int oddOnes(unsigned i) { return (i & 1) != 0; }
static const Table kTables[] = {
    {"19 chars", "char N[19] = \"metal on old cards\"", "N[i]", 18, letterAt},
    {"3 bytes", "uchar N[3] = {1, 2, 3}", "N[i]", 3, fromOne},
    {"5 bools", "bool N[5] = {false, true, false, true, false}", "N[i]", 5, oddOnes},
    {"5 shorts", "short N[5] = {1, -2, 3, -4, 5}", "N[i]", 5, signedOne},
    {"3 halves", "half N[3] = {1, 2, 3}", "N[i]", 3, fromOne},
    {"a packed_short3", "packed_short3 N[1] = {packed_short3(1, 2, 3)}", "N[0][i]", 3, fromOne},
    {"3 by 4 ints", "int N[3][4] = {{1, -2, 3, -4}, {5, -6, 7, -8}, {9, -10, 11, -12}}", "N[i / 4][i % 4]", 12, signedOne},
    {"5 floats", "float N[5] = {1, 2, 3, 4, 5}", "N[i]", 5, fromOne},
    {"structs of a char and an int", "struct { char a; int b; } N[3] = {{1, 1}, {1, 2}, {1, 3}}", "N[i].b", 3, fromOne},
    {"3 longs", "long N[3] = {1, -2, 3}", "N[i]", 3, signedOne},
    {"2 int2", "int2 N[2] = {int2(1, -2), int2(3, -4)}", "N[i / 2][i % 2]", 4, signedOne},
    {"2 float4", "float4 N[2] = {float4(1, 2, 3, 4), float4(5, 6, 7, 8)}", "N[i / 4][i % 4]", 8, fromOne},
    {"2 short3", "short3 N[2] = {short3(1, -2, 3), short3(-4, 5, -6)}", "N[i / 3][i % 3]", 6, signedOne},
    {"a float3x3", "float3x3 N = float3x3(1, 2, 3, 4, 5, 6, 7, 8, 9)", "N[i / 3][i % 3]", 9, fromOne}};
#define COUNT(list) (sizeof list / sizeof *list)

static id<MTLDevice> device;

static NSString *named(const char *text, NSString *name) { return [@(text) stringByReplacingOccurrencesOfString:@"N" withString:name]; }
static NSString *source(const Table *first, const Table *second) {
    NSString *reads = [NSString stringWithFormat:@"{ uint at = in[n], i = at %% %u; int a = int(%@); i = at %% %u; int b = int(%@); out[n * 2] = a; out[n * 2 + 1] = b; }",
        first->count, named(first->entry, @"kFirst"), second->count, named(second->entry, @"kSecond")];
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nconstant %@;\nconstant %@;\n"
        "kernel void k(const device uint *in [[buffer(0)]], device int *out [[buffer(1)]], uint n [[thread_position_in_grid]]) %@\n"
        "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment float4 f(const device uint *in [[buffer(0)]], device int *out [[buffer(1)]], float4 p [[position]]) { uint n = uint(p.y) * %u + uint(p.x); %@ return 0; }\n",
        reproUniqueComment(), named(first->declaration, @"kFirst"), named(second->declaration, @"kSecond"), reads, kSide, reads];
}
static NSString *firstWrong(const int *got, const Table *first, const Table *second) {
    for (unsigned n = 0; n < kReads; n++) {
        const int wanted[2] = {first->expected(n % first->count), second->expected(n % second->count)};
        for (unsigned t = 0; t < 2; t++) if (got[n * 2 + t] != wanted[t])
            return [NSString stringWithFormat:@"entry %u of the %s table is %d and not %d", n % (t ? second : first)->count, t ? "second" : "first", got[n * 2 + t], wanted[t]];
    }
    return nil;
}
static NSString *check(const Table *first, const Table *second, BOOL isKernel, BOOL onlyBuilds) {
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source(first, second) options:nil error:&error];
    if (!library) return error.localizedDescription;
    id<MTLComputePipelineState> kernel = nil;
    id<MTLRenderPipelineState> draw = nil;
    if (isKernel) kernel = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:&error];
    else {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"v"], d.fragmentFunction = [library newFunctionWithName:@"f"], d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        draw = [device newRenderPipelineStateWithDescriptor:d error:&error];
    }
    if (!kernel && !draw) return error.localizedDescription;
    if (onlyBuilds) return nil;
    uint32_t places[kReads];
    for (unsigned n = 0; n < kReads; n++) places[n] = n;
    id<MTLBuffer> in = [device newBufferWithBytes:places length:sizeof places options:MTLResourceStorageModeShared], out = [device newBufferWithLength:kReads * 8 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    if (isKernel) {
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:kernel], [e setBuffer:in offset:0 atIndex:0], [e setBuffer:out offset:0 atIndex:1];
        [e dispatchThreadgroups:MTLSizeMake(kReads / 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
        [e endEncoding];
    } else {
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:draw], [e setFragmentBuffer:in offset:0 atIndex:0], [e setFragmentBuffer:out offset:0 atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
    }
    reproRun(commands);
    return firstWrong(out.contents, first, second);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i173-tables-after-bytes";
        device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        const BOOL onlyBuilds = getenv("BUILD") != NULL;
        unsigned functions = 0, faults = 0;
        NSString *example = nil;
        for (size_t a = 0; a < COUNT(kTables); a++) for (size_t b = 0; b < COUNT(kTables); b++) for (unsigned stage = 0; stage < 2; stage++) @autoreleasepool {
            NSString *wrong = check(&kTables[a], &kTables[b], stage == 0, onlyBuilds);
            functions++;
            if (!wrong) continue;
            faults++;
            NSString *what = [NSString stringWithFormat:@"%s and %s, %s: %@", kTables[a].name, kTables[b].name, stage ? "fragment function" : "kernel", wrong];
            if (getenv("VERBOSE")) printf("  %s\n", what.UTF8String);
            if (!example) example = what;
        }
        if (faults) return FAIL(bug, "%s: %u of %u functions with two tables are wrong: %s", device.name.UTF8String, faults, functions, example.UTF8String);
        return PASS(bug, "%s: %u functions with two constant tables %s", device.name.UTF8String, functions, onlyBuilds ? "build" : "read what was written down");
    }
}
