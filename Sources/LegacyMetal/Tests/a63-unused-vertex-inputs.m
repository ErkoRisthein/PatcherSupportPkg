// a63-unused-vertex-inputs: AMD: a vertex function that declares inputs ([[stage_in]]) and uses none of them didn't build with an empty vertex descriptor:
// the compiler service crashed ("interrupted connection"). Chrome's shader compiler, Tint, has such functions among its tests. The driver reads the inputs
// that the descriptor gives in the function itself, and leaves the others as they are; for those AMD's compiler looks for the address of a fetch function,
// which nobody passed. OCLP 3.0.0 alone does it, too. Fix: AMDTextureAtomics (zeroUnfetchedInputs).
// Checks: one to 31 inputs of every kind, in functions that use the vertex's number, a buffer or neither, with an empty, a partial and a full descriptor.
// Arguments: GPU name; BUILD=1 only builds them.
#import "repro.h"

enum { kVertices = 64 };
typedef enum { kEmpty, kPartial, kFull, kDescriptors } Descriptor;
static const char *const kDescriptorNames[kDescriptors] = {"an empty", "a partial", "a full"};
static const struct { const char *type; MTLVertexFormat format; } kInputs[] = {
    {"float4", MTLVertexFormatFloat4}, {"uint", MTLVertexFormatUInt}, {"half2", MTLVertexFormatHalf2}, {"int3", MTLVertexFormatInt3}, {"float", MTLVertexFormatFloat},
    {"ushort4", MTLVertexFormatUShort4}, {"short2", MTLVertexFormatShort2}, {"float3", MTLVertexFormatFloat3}, {"half4", MTLVertexFormatUChar4Normalized}, {"uchar4", MTLVertexFormatUChar4}};
static const unsigned kCounts[] = {1, 2, 5, 16, 31};
static const struct { const char *name, *value; } kUses[] = {{"the vertex's number", "i * 3 + 1"}, {"a buffer", "b[i] + 7"}, {"neither", "5"}, {"the instance's number", "i * 2 + k"}};
#define COUNT(list) (sizeof list / sizeof *list)

static id<MTLDevice> device;

static uint32_t bufferValue(uint32_t i) { return i * 1001 + 17; }
static uint32_t wanted(size_t use, uint32_t i) { return (const uint32_t[]){i * 3 + 1, bufferValue(i) + 7, 5, i * 2}[use]; }

static NSString *source(unsigned count, size_t use) {
    NSMutableString *inputs = [NSMutableString string];
    for (unsigned n = 0; n < count; n++) [inputs appendFormat:@"%s v%u [[attribute(%u)]]; ", kInputs[n % COUNT(kInputs)].type, n, n];
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct In { %@};\n"
        "vertex void v(In in [[stage_in]], uint i [[vertex_id]], uint k [[instance_id]], device uint *out [[buffer(0)]], const device uint *b [[buffer(1)]]) { out[i] = %s; }\n",
        reproUniqueComment(), inputs, kUses[use].value];
}
static MTLVertexDescriptor *vertexDescriptor(Descriptor kind, unsigned count) {
    enum { kInputBuffer = 2, kBytesEach = 16 };
    MTLVertexDescriptor *d = [MTLVertexDescriptor vertexDescriptor];
    const unsigned given = kind == kFull ? count : kind == kPartial ? (count + 1) / 2 : 0;
    for (unsigned n = 0; n < given; n++) {
        d.attributes[n].format = kInputs[n % COUNT(kInputs)].format;
        d.attributes[n].offset = n * kBytesEach;
        d.attributes[n].bufferIndex = kInputBuffer;
    }
    if (given) d.layouts[kInputBuffer].stride = given * kBytesEach;
    return d;
}
static id<MTLRenderPipelineState> pipelineFor(id<MTLFunction> function, Descriptor kind, unsigned count, NSError **error) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = function;
    d.vertexDescriptor = vertexDescriptor(kind, count);
    d.rasterizationEnabled = NO;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return [device newRenderPipelineStateWithDescriptor:d error:error];
}
static uint32_t wrongVertices(id<MTLRenderPipelineState> pipeline, size_t use) {
    id<MTLBuffer> out = [device newBufferWithLength:kVertices * 4 options:MTLResourceStorageModeShared], values = [device newBufferWithLength:kVertices * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> inputs = [device newBufferWithLength:kVertices * 31 * 16 options:MTLResourceStorageModeShared];
    for (uint32_t i = 0; i < kVertices; i++) ((uint32_t *)values.contents)[i] = bufferValue(i), ((uint32_t *)out.contents)[i] = UINT32_MAX;
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    [e setVertexBuffer:out offset:0 atIndex:0], [e setVertexBuffer:values offset:0 atIndex:1], [e setVertexBuffer:inputs offset:0 atIndex:2];
    [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kVertices];
    [e endEncoding];
    reproRun(commands);
    uint32_t wrong = 0;
    for (uint32_t i = 0; i < kVertices; i++) wrong += ((const uint32_t *)out.contents)[i] != wanted(use, i);
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "a63-unused-vertex-inputs";
        device = reproDevice(argc, argv, "AMD");
        if (!device) return SKIP(bug, "no such GPU");
        const BOOL onlyBuilds = getenv("BUILD") != NULL;
        unsigned functions = 0, faults = 0;
        NSString *first = nil;
        for (size_t c = 0; c < COUNT(kCounts); c++) for (size_t use = 0; use < COUNT(kUses); use++) {
            NSError *error = nil;
            id<MTLLibrary> library = [device newLibraryWithSource:source(kCounts[c], use) options:nil error:&error];
            if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
            for (Descriptor kind = kEmpty; kind < kDescriptors; kind++) {
                error = nil;
                id<MTLRenderPipelineState> pipeline = pipelineFor([library newFunctionWithName:@"v"], kind, kCounts[c], &error);
                const uint32_t wrong = pipeline && !onlyBuilds ? wrongVertices(pipeline, use) : 0;
                functions++;
                if (pipeline && !wrong) continue;
                faults++;
                if (!first) first = [NSString stringWithFormat:@"%u unused inputs, %s descriptor, a function that uses %s: %@", kCounts[c], kDescriptorNames[kind], kUses[use].name,
                    pipeline ? [NSString stringWithFormat:@"%u of %u vertices wrong", wrong, kVertices] : error.localizedDescription];
            }
        }
        if (faults) return FAIL(bug, "%s: %u of %u vertex functions are wrong: %s", device.name.UTF8String, faults, functions, first.UTF8String);
        return PASS(bug, "%s: %u vertex functions with unused inputs %s", device.name.UTF8String, functions, onlyBuilds ? "build" : "right");
    }
}
