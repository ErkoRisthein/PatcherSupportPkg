// i171-computed-place-in-packed: `row.normal[k] += 7`, where normal is a packed_short3 or the like in a struct and k is computed. Xcode's newer compilers
// state the alignment of the vector's first number for whichever one is taken. Haswell, Ivy Bridge: an earlier fix of IntelTextureAtomics (c03) believed it in
// a function's own variable, and changed the wrong half of a 32-bit word. OCLP 3.0.0 alone gets others of them wrong or doesn't compile them.
// Fix: IntelTextureAtomics (wordPrivateSubwords, isAtWordAsStated).
// Checks: nine packed types at three places of a struct, in a function's own variable, in threadgroup, device and constant memory, in kernels and vertex
// functions, against numbers worked out here.
// Arguments: GPU name; BUILD=1 only builds them; VERBOSE=1 names every wrong one.
#import "repro.h"

enum { kRows = 96, kMostNumbers = 4, kOut = kMostNumbers * 4 };
typedef struct { const char *name, *number; unsigned count, size; BOOL isSigned, isHalf; } Packed;
static const Packed kPacked[] = {
    {"packed_short3", "short", 3, 2, YES}, {"packed_ushort3", "ushort", 3, 2}, {"packed_half3", "half", 3, 2, YES, YES}, {"packed_short2", "short", 2, 2, YES}, {"packed_half4", "half", 4, 2, YES, YES},
    {"packed_uchar3", "uchar", 3, 1}, {"packed_char3", "char", 3, 1, YES}, {"packed_uchar4", "uchar", 4, 1}, {"packed_uchar2", "uchar", 2, 1}};
static const struct { const char *name, *before, *after; unsigned offset, shortsAfter, alignment; } kPlaces[] = {  // of the packed numbers in the struct
    {"behind a float3 and four bytes", "packed_float3 p; uchar4 c;", "short after[6];", 16, 6, 4}, {"behind a float4", "float4 p;", "", 16, 0, 16}, {"behind a short", "short p;", "", 2, 0, 2}};
typedef enum { kOwn, kThreadgroup, kDevice, kConstant, kMemories } Memory;
static const char *const kMemoryNames[kMemories] = {"its own variable", "threadgroup memory", "a buffer", "constant memory"};
#define COUNT(list) (sizeof list / sizeof *list)

static id<MTLDevice> device;

static NSString *source(const Packed *type, size_t place, Memory memory, BOOL isVertex) {
    NSString *body[kMemories] = {
        @"Row r = rows[i]; r.s[k] = N(r.s[k] + N(7)); for (uint n = 0; n < kCount; n++) out[i * 4 + n] = int(r.s[n]);",
        @"shared[l] = rows[i]; threadgroup Row &r = shared[l]; r.s[k] = N(r.s[k] + N(7)); for (uint n = 0; n < kCount; n++) out[i * 4 + n] = int(r.s[n]);",
        @"device Row &r = rows[i]; r.s[k] = N(r.s[k] + N(7)); for (uint n = 0; n < kCount; n++) out[i * 4 + n] = int(r.s[n]);",
        @"constant Row &r = rows[i]; out[i * 4] = int(r.s[k]); for (uint n = 1; n < kCount; n++) out[i * 4 + n] = int(r.s[(k + n) % kCount]);"};
    NSString *head = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\ntypedef %s N;\nstruct Row { %s %s s; %s };\nconstant uint kCount = %u;\n",
        reproUniqueComment(), type->number, kPlaces[place].before, type->name, kPlaces[place].after, type->count];
    NSString *buffers = [NSString stringWithFormat:@"%s Row *rows [[buffer(0)]], const device uint *places [[buffer(1)]], device int *out [[buffer(2)]]",
        memory == kConstant ? "constant" : memory == kDevice ? "device" : "const device"];
    if (isVertex) return [NSString stringWithFormat:@"%@vertex void f(%@, uint i [[vertex_id]]) { uint k = places[i]; %@ }\n", head, buffers, body[memory]];
    return [NSString stringWithFormat:@"%@kernel void f(%@, %@uint i [[thread_position_in_grid]], uint l [[thread_index_in_threadgroup]]) { uint k = places[i]; %@ }\n",
        head, buffers, memory == kThreadgroup ? @"threadgroup Row *shared [[threadgroup(0)]], " : @"", body[memory]];
}
static int valueAt(const Packed *type, unsigned row, unsigned n) {  // small enough for each of the types, and with 7 more, too
    const int value = (int)((row * 37 + n * 53 + 11) % 113);
    return type->isSigned && (row + n) & 1 ? -value : value;
}
static unsigned placeIn(const Packed *type, unsigned row) { return (row * 5 + row / 7) % type->count; }
static void fillRows(unsigned char *bytes, NSUInteger stride, const Packed *type, size_t place) {
    for (unsigned row = 0; row < kRows; row++) for (unsigned n = 0; n < type->count; n++) {
        unsigned char *to = bytes + row * stride + kPlaces[place].offset + n * type->size;
        const int value = valueAt(type, row, n);
        const __fp16 half = value;
        if (type->isHalf) memcpy(to, &half, 2); else memcpy(to, &value, type->size);
    }
}
static id<MTLBuffer> buffer(NSUInteger bytes) { return [device newBufferWithLength:bytes options:MTLResourceStorageModeShared]; }

typedef struct { id<MTLComputePipelineState> kernel; id<MTLRenderPipelineState> vertex; } Pipeline;
static Pipeline pipelineFor(id<MTLFunction> function, BOOL isVertex, NSError **error) {
    if (!isVertex) return (Pipeline){[device newComputePipelineStateWithFunction:function error:error], nil};
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = function, d.rasterizationEnabled = NO, d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return (Pipeline){nil, [device newRenderPipelineStateWithDescriptor:d error:error]};
}
static void run(Pipeline pipeline, NSArray<id<MTLBuffer>> *buffers, NSUInteger stride) {
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    if (pipeline.kernel) {
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline.kernel];
        for (NSUInteger n = 0; n < buffers.count; n++) [e setBuffer:buffers[n] offset:0 atIndex:n];
        enum { kGroup = 32 };
        [e setThreadgroupMemoryLength:(stride * kGroup + 15) & ~15ul atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake(kRows / kGroup, 1, 1) threadsPerThreadgroup:MTLSizeMake(kGroup, 1, 1)];
        [e endEncoding];
    } else {
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:pipeline.vertex];
        for (NSUInteger n = 0; n < buffers.count; n++) [e setVertexBuffer:buffers[n] offset:0 atIndex:n];
        [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kRows];
        [e endEncoding];
    }
    reproRun(commands);
}
static NSUInteger strideOf(const Packed *type, size_t place) {
    const NSUInteger behind = kPlaces[place].offset + type->count * type->size, alignment = kPlaces[place].alignment;
    const NSUInteger end = ((behind + 1) & ~1ul) + kPlaces[place].shortsAfter * 2;
    return (end + alignment - 1) / alignment * alignment;
}
static NSString *firstWrong(Pipeline pipeline, const Packed *type, size_t place, Memory memory) {
    const NSUInteger stride = strideOf(type, place);
    id<MTLBuffer> rows = buffer(stride * kRows), places = buffer(kRows * 4), out = buffer(kRows * kOut);
    fillRows(rows.contents, stride, type, place);
    for (unsigned row = 0; row < kRows; row++) ((uint32_t *)places.contents)[row] = placeIn(type, row);
    run(pipeline, @[rows, places, out], stride);
    for (unsigned row = 0; row < kRows; row++) for (unsigned n = 0; n < type->count; n++) {
        const unsigned k = placeIn(type, row), taken = memory == kConstant ? (k + n) % type->count : n;
        const int wanted = valueAt(type, row, taken) + (memory != kConstant && n == k ? 7 : 0), got = ((const int *)out.contents)[row * 4 + n];
        if (got != wanted) return [NSString stringWithFormat:@"number %u of row %u is %d and not %d, place %u changed", taken, row, got, wanted, k];
    }
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i171-computed-place-in-packed";
        device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        const BOOL onlyBuilds = getenv("BUILD") != NULL;
        unsigned functions = 0, faults = 0;
        NSString *first = nil;
        for (size_t t = 0; t < COUNT(kPacked); t++) for (size_t place = 0; place < COUNT(kPlaces); place++) for (Memory memory = kOwn; memory < kMemories; memory++)
            for (unsigned stage = 0; stage < 2; stage++) @autoreleasepool {
                const BOOL isVertex = stage == 1;
                if (isVertex && memory == kThreadgroup) continue;
                NSError *error = nil;
                id<MTLLibrary> library = [device newLibraryWithSource:source(&kPacked[t], place, memory, isVertex) options:nil error:&error];
                if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
                Pipeline pipeline = pipelineFor([library newFunctionWithName:@"f"], isVertex, &error);
                NSString *wrong = !pipeline.kernel && !pipeline.vertex ? error.localizedDescription : onlyBuilds ? nil : firstWrong(pipeline, &kPacked[t], place, memory);
                functions++;
                if (!wrong) continue;
                faults++;
                NSString *what = [NSString stringWithFormat:@"a %s %s in %s, %s: %@", kPacked[t].name, kPlaces[place].name, kMemoryNames[memory], isVertex ? "vertex function" : "kernel", wrong];
                if (getenv("VERBOSE")) printf("  %s\n", what.UTF8String);
                if (!first) first = what;
            }
        if (faults) return FAIL(bug, "%s: %u of %u functions are wrong: %s", device.name.UTF8String, faults, functions, first.UTF8String);
        return PASS(bug, "%s: %u functions that change or read a computed place %s", device.name.UTF8String, functions, onlyBuilds ? "build" : "right");
    }
}
