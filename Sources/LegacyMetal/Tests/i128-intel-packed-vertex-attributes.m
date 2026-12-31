// i128-intel-packed-vertex-attributes: the w of an Int1010102Normalized vertex attribute came out unsigned (0.667 for -1), and another attribute got
// its sign instead (-1 for 1), unless each attribute's number was also its place among those the shader uses. Ivy Bridge and Haswell can't fetch the
// format, so the compiler adds the signs, and it went by the wrong number. Fix: IntelTextureAtomics, INTEL_PACKED_VERTEX_FIX.
// Checks: attributes with numbers in many orders, some of them packed or unused, the vertex's number first or last. Argument: GPU name.
#import "repro.h"

enum { kMostAttributes = 4, kVertices = 4, kStride = 16, kVertexBuffer = 5 };
typedef enum { kFloats, kSigned, kUnsigned, kUnused } Kind;  // four floats; packed; an attribute that the shader declares but doesn't read
typedef struct { NSUInteger number; Kind kind; int lanes; } Attribute;
typedef struct { Attribute attributes[kMostAttributes]; } Layout;  // in the order the shader declares them, up to the first without lanes
static const Layout kLayouts[] = {
    {{{0, kSigned, 4}}}, {{{1, kSigned, 4}}}, {{{16, kSigned, 4}}}, {{{0, kSigned, 4}, {1, kFloats, 4}}}, {{{1, kSigned, 4}, {0, kFloats, 4}}},
    {{{0, kFloats, 4}, {3, kSigned, 4}, {7, kFloats, 4}}}, {{{7, kFloats, 4}, {3, kSigned, 4}, {0, kFloats, 4}}}, {{{1, kFloats, 4}, {2, kSigned, 4}, {0, kFloats, 4}}},
    {{{1, kSigned, 3}, {2, kFloats, 4}, {3, kFloats, 4}}}, {{{0, kFloats, 4}, {17, kSigned, 4}, {30, kFloats, 4}}}, {{{4, kUnsigned, 4}, {0, kSigned, 4}, {2, kFloats, 4}}},
    {{{2, kSigned, 4}, {9, kUnsigned, 4}, {1, kSigned, 3}, {5, kFloats, 4}}}, {{{0, kUnused, 4}, {1, kSigned, 4}, {2, kFloats, 4}, {3, kSigned, 4}}},
    {{{3, kSigned, 4}, {0, kUnused, 4}, {1, kSigned, 4}, {5, kFloats, 4}}}, {{{0, kUnused, 4}, {1, kUnsigned, 4}, {2, kFloats, 4}}}};
static const float kFloatValues[] = {0.1f, 0.2f, 0.3f, 1};
static const int kPackedValues[] = {100, -200, 300};  // x, y, z; w is the vertex's number, so all four of its values come up

static int countOf(const Layout *layout) {
    int count = 0;
    while (count < kMostAttributes && layout->attributes[count].lanes) count++;
    return count;
}
static NSString *source(const Layout *layout, BOOL vertexFirst) {
    NSMutableString *members = [NSMutableString string], *work = [NSMutableString string];
    const int count = countOf(layout);
    for (int i = 0; i < count; i++) {
        const Attribute *a = &layout->attributes[i];
        [members appendFormat:@" float%d a%d [[attribute(%lu)]];", a->lanes, i, a->number];
        if (a->kind != kUnused) [work appendFormat:@" out[v * %d + %d] = float4(in.a%d%s);", count, i, i, a->lanes == 3 ? ", 0" : ""];
    }
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nstruct In {%@ };\nvertex void look(%sIn in [[stage_in]], device float4 *out [[buffer(1)]]%s) {%@ }\n",
                                      members, vertexFirst ? "uint v [[vertex_id]], " : "", vertexFirst ? "" : ", uint v [[vertex_id]]", work];
}
static MTLVertexDescriptor *descriptorFor(const Layout *layout) {
    static const MTLVertexFormat kFormats[] = {[kFloats] = MTLVertexFormatFloat4, [kSigned] = MTLVertexFormatInt1010102Normalized, [kUnsigned] = MTLVertexFormatUInt1010102Normalized,
                                               [kUnused] = MTLVertexFormatFloat4};
    MTLVertexDescriptor *descriptor = [MTLVertexDescriptor new];
    const int count = countOf(layout);
    for (int i = 0; i < count; i++) {
        MTLVertexAttributeDescriptor *a = descriptor.attributes[layout->attributes[i].number];
        a.format = kFormats[layout->attributes[i].kind], a.offset = (NSUInteger)i * kStride, a.bufferIndex = kVertexBuffer;
    }
    descriptor.layouts[kVertexBuffer].stride = (NSUInteger)count * kStride;
    return descriptor;
}
static uint32_t packedVertex(int vertex) {
    uint32_t bits = (uint32_t)vertex << 30;
    for (int lane = 0; lane < 3; lane++) bits |= ((uint32_t)kPackedValues[lane] & 1023) << 10 * lane;
    return bits;
}
static float wanted(const Attribute *a, int vertex, int lane) {
    static const float kSigns[kVertices] = {0, 1, -1, -1};  // of two bits: -2 counts as -1
    if (a->kind == kUnused || lane >= a->lanes) return 0;
    if (a->kind == kFloats) return kFloatValues[lane];
    if (lane == 3) return a->kind == kSigned ? kSigns[vertex] : vertex / 3.0f;
    return a->kind == kSigned ? kPackedValues[lane] / 511.0f : (kPackedValues[lane] & 1023) / 1023.0f;
}

static NSString *whatIsWrong(id<MTLCommandQueue> queue, const Layout *layout, BOOL vertexFirst) {
    id<MTLDevice> dev = queue.device;
    const int count = countOf(layout);
    NSError *error = nil;
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [[dev newLibraryWithSource:source(layout, vertexFirst) options:nil error:&error] newFunctionWithName:@"look"];
    p.vertexDescriptor = descriptorFor(layout), p.rasterizationEnabled = NO, p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pipeline = p.vertexFunction ? [dev newRenderPipelineStateWithDescriptor:p error:&error] : nil;
    if (!pipeline) return error.localizedDescription ?: @"no pipeline";
    id<MTLBuffer> vertices = [dev newBufferWithLength:(NSUInteger)(kVertices * count * kStride) options:0], out = [dev newBufferWithLength:vertices.length options:0];
    for (int i = 0; i < kVertices * count; i++) {
        const Kind kind = layout->attributes[i % count].kind;
        const uint32_t packed = packedVertex(i / count);
        const BOOL isPacked = kind == kSigned || kind == kUnsigned;
        memcpy((char *)vertices.contents + i * kStride, isPacked ? (const void *)&packed : kFloatValues, isPacked ? sizeof packed : sizeof kFloatValues);
    }
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:t];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    [encoder setVertexBuffer:vertices offset:0 atIndex:kVertexBuffer];
    [encoder setVertexBuffer:out offset:0 atIndex:1];
    [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kVertices];
    [encoder endEncoding];
    if (!reproRun(commands)) return commands.error.localizedDescription ?: @"the commands failed";
    for (int i = 0; i < kVertices * count * 4; i++) {
        const int vertex = i / 4 / count, attribute = i / 4 % count;
        const float got = ((const float *)out.contents)[i], want = wanted(&layout->attributes[attribute], vertex, i % 4);
        if (fabsf(got - want) > 0.001f) return [NSString stringWithFormat:@"vertex %d got %g, not %g, as %c of attribute %lu", vertex, got, want, "xyzw"[i % 4], layout->attributes[attribute].number];
    }
    return nil;
}
static NSString *nameOf(const Layout *layout, BOOL vertexFirst) {
    static const char *const kKinds[] = {"floats", "Int1010102", "UInt1010102", "unused"};
    NSMutableArray *names = [NSMutableArray array];
    const int count = countOf(layout);
    for (int i = 0; i < count; i++) [names addObject:[NSString stringWithFormat:@"%lu %s", layout->attributes[i].number, kKinds[layout->attributes[i].kind]]];
    return [NSString stringWithFormat:@"attributes %@%s", [names componentsJoinedByString:@", "], vertexFirst ? " after the vertex's number" : ""];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "i128-intel-packed-vertex-attributes";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (size_t i = 0; i < sizeof kLayouts / sizeof *kLayouts; i++) for (int vertexFirst = 0; vertexFirst < 2; vertexFirst++, checks++) @autoreleasepool {
        NSString *wrong = whatIsWrong(queue, &kLayouts[i], vertexFirst);
        if (!wrong) continue;
        wrong = [NSString stringWithFormat:@"%@: %@", nameOf(&kLayouts[i], vertexFirst), wrong];
        if (getenv("SHOW")) printf("%s\n", wrong.UTF8String);
        if (!failures++) first = wrong;
    }
    if (failures) return FAIL(bug, "%s: %d of %d layouts wrong, first %s", name, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d layouts of packed attributes read right", name, checks);
}}
