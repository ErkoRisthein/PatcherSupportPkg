// i108-intel-missing-functions: functions of Metal's standard library that the compiler plugin lacks must compile and give what the CPU does.
// reverse_bits, extract_bits and insert_bits of 64-bit values, and rotate in vertex and fragment functions, ended the compiler service; addsat and
// subsat of 8- and 16-bit values didn't saturate in vertex and fragment functions, or didn't compile.
// Checks: each for one to four lanes in a kernel, a vertex and a fragment function, with fields of 0 to 64 bits. Argument: GPU name.
#import "repro.h"

enum { kItems = 256, kMaxLanes = 4, kSide = 16 };
typedef struct { uint64_t x[kMaxLanes], y[kMaxLanes]; uint32_t offset, bits, pad[2]; } Item;
typedef struct { const char *name, *type, *call; uint64_t (*expected)(uint64_t x, uint64_t y, uint32_t offset, uint32_t bits); } Function;

static uint64_t low(uint64_t v, uint32_t bits) { return bits > 63 ? v : v & ((1ull << bits) - 1); }
static uint64_t reversed(uint64_t x, uint64_t y, uint32_t offset, uint32_t bits) {
    uint64_t r = 0;
    for (int i = 0; i < 64; i++) r |= (x >> i & 1) << (63 - i);
    return r;
}
static uint64_t extracted(uint64_t x, uint64_t y, uint32_t offset, uint32_t bits) { return bits ? low(x >> offset, bits) : 0; }
static uint64_t extractedSigned(uint64_t x, uint64_t y, uint32_t offset, uint32_t bits) {
    uint64_t field = extracted(x, y, offset, bits);
    return bits && field >> (bits - 1) & 1 ? field | ~low(~0ull, bits) : field;
}
static uint64_t inserted(uint64_t x, uint64_t y, uint32_t offset, uint32_t bits) {
    if (!bits) return x;
    uint64_t mask = low(~0ull, bits) << offset;
    return (x & ~mask) | (y << offset & mask);
}
static uint64_t rotated(uint64_t x, uint64_t y, uint32_t offset, uint32_t bits) { return y & 63 ? x << (y & 63) | x >> (64 - (y & 63)) : x; }
static uint64_t saturated(int64_t v, int64_t least, int64_t most) { return (uint64_t)MAX(least, MIN(v, most)); }
#define SATURATED(name, type, operator, least, most) \
    static uint64_t name(uint64_t x, uint64_t y, uint32_t offset, uint32_t bits) { return saturated((int64_t)(type)x operator (int64_t)(type)y, least, most); }
SATURATED(ucharSum, uint8_t, +, 0, UINT8_MAX)
SATURATED(ushortSum, uint16_t, +, 0, UINT16_MAX)
SATURATED(charSum, int8_t, +, INT8_MIN, INT8_MAX)
SATURATED(shortSum, int16_t, +, INT16_MIN, INT16_MAX)
SATURATED(ucharDifference, uint8_t, -, 0, UINT8_MAX)
SATURATED(ushortDifference, uint16_t, -, 0, UINT16_MAX)
SATURATED(charDifference, int8_t, -, INT8_MIN, INT8_MAX)
SATURATED(shortDifference, int16_t, -, INT16_MIN, INT16_MAX)

static const Function kFunctions[] = {
    {"addsat", "uchar", "addsat(x, y)", ucharSum}, {"addsat", "ushort", "addsat(x, y)", ushortSum},
    {"addsat", "char", "addsat(x, y)", charSum}, {"addsat", "short", "addsat(x, y)", shortSum},
    {"subsat", "uchar", "subsat(x, y)", ucharDifference}, {"subsat", "ushort", "subsat(x, y)", ushortDifference},
    {"subsat", "char", "subsat(x, y)", charDifference}, {"subsat", "short", "subsat(x, y)", shortDifference},
    {"reverse_bits", "ulong", "reverse_bits(x)", reversed}, {"reverse_bits", "long", "reverse_bits(x)", reversed},
    {"extract_bits", "ulong", "extract_bits(x, t.offset, t.bits)", extracted}, {"extract_bits", "long", "extract_bits(x, t.offset, t.bits)", extractedSigned},
    {"insert_bits", "ulong", "insert_bits(x, y, t.offset, t.bits)", inserted}, {"insert_bits", "long", "insert_bits(x, y, t.offset, t.bits)", inserted},
    {"rotate", "ulong", "rotate(x, y)", rotated}, {"rotate", "long", "rotate(x, y)", rotated},
};
typedef enum { kKernel, kVertex, kFragment, kStages } Stage;
static const char *const kStageNames[] = {"kernel", "vertex function", "fragment function"};

static id<MTLDevice> dev;

static NSString *source(const Function *f, int lanes) {
    NSString *type = lanes > 1 ? [NSString stringWithFormat:@"%s%d", f->type, lanes] : @(f->type), *x = @"", *y = @"", *stores = @"";
    for (int i = 0; i < lanes; i++) {
        x = [x stringByAppendingFormat:@"%s%s(t.x[%d])", i ? ", " : "", f->type, i];
        y = [y stringByAppendingFormat:@"%s%s(t.y[%d])", i ? ", " : "", f->type, i];
        stores = [stores stringByAppendingFormat:@" out[i * 4 + %d] = ulong(r%@);", i, lanes > 1 ? [NSString stringWithFormat:@"[%d]", i] : @""];
    }
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Item { ulong x[4], y[4]; uint offset, bits, pad[2]; };\n"
        "static void work(uint i, constant Item *items, device ulong *out) {\n"
        "    constant Item &t = items[i];\n"
        "    %@ x(%@), y(%@), r = %s;\n   %@\n}\n"
        "kernel void inKernel(uint i [[thread_position_in_grid]], constant Item *items [[buffer(0)]], device ulong *out [[buffer(1)]]) { work(i, items, out); }\n"
        "vertex void inVertex(uint i [[vertex_id]], constant Item *items [[buffer(0)]], device ulong *out [[buffer(1)]]) { work(i, items, out); }\n"
        "vertex float4 corner(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment void inFragment(float4 at [[position]], constant Item *items [[buffer(0)]], device ulong *out [[buffer(1)]]) {\n"
        "    work(uint(at.y) * %d + uint(at.x), items, out);\n}\n", reproUniqueComment(), type, x, y, f->call, stores, kSide];
}

static BOOL run(id<MTLCommandQueue> queue, id<MTLLibrary> library, Stage stage, id<MTLBuffer> items, id<MTLBuffer> out, NSError **error) {
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    if (stage == kKernel) {
        id<MTLComputePipelineState> pipeline = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:error];
        if (!pipeline) return NO;
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        [e setBuffer:items offset:0 atIndex:0];
        [e setBuffer:out offset:0 atIndex:1];
        [e dispatchThreadgroups:MTLSizeMake(kItems / 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
        [e endEncoding];
        return reproRun(commands);
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:stage == kVertex ? @"inVertex" : @"corner"];
    if (stage == kFragment) d.fragmentFunction = [library newFunctionWithName:@"inFragment"];
    d.rasterizationEnabled = stage == kFragment;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:d error:error];
    if (!pipeline) return NO;
    MTLTextureDescriptor *target = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:kSide height:kSide mipmapped:NO];
    target.usage = MTLTextureUsageRenderTarget;
    target.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:target];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    if (stage == kVertex) {
        [e setVertexBuffer:items offset:0 atIndex:0];
        [e setVertexBuffer:out offset:0 atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kItems];
    } else {
        [e setFragmentBuffer:items offset:0 atIndex:0];
        [e setFragmentBuffer:out offset:0 atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [e endEncoding];
    return reproRun(commands);
}

static uint64_t random64(void) { return (uint64_t)random() << 42 ^ (uint64_t)random() << 21 ^ (uint64_t)random(); }

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "i108-intel-missing-functions";
        dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> items = [dev newBufferWithLength:kItems * sizeof(Item) options:MTLResourceStorageModeShared];
        Item *item = items.contents;
        srandom(108);
        for (int i = 0; i < kItems; i++) {
            for (int k = 0; k < kMaxLanes; k++) item[i].x[k] = random64(), item[i].y[k] = random64();
            item[i].offset = (uint32_t)(random() % 65);
            item[i].bits = i % 8 ? (uint32_t)(random() % (65 - item[i].offset)) : 64 - item[i].offset;  // some reach the last bit
        }
        item[0].offset = 0, item[0].bits = 64, item[1].offset = 0, item[1].bits = 0, item[2].offset = 64, item[2].bits = 0;
        item[3].y[0] = 0, item[4].y[0] = 64;
        NSString *first = nil;
        int checks = 0, failures = 0;
        for (const Function *f = kFunctions; f < kFunctions + sizeof kFunctions / sizeof *kFunctions; f++)
            for (int lanes = 1; lanes <= kMaxLanes; lanes++) @autoreleasepool {
                NSError *error = nil;
                id<MTLLibrary> library = [dev newLibraryWithSource:source(f, lanes) options:nil error:&error];
                if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
                for (Stage stage = 0; stage < kStages; stage++) {
                    id<MTLBuffer> out = [dev newBufferWithLength:kItems * kMaxLanes * sizeof(uint64_t) options:MTLResourceStorageModeShared];
                    NSString *problem = nil;
                    if (!run(queue, library, stage, items, out, &error)) problem = error ? @"doesn't compile" : @"the GPU failed";
                    const uint64_t *got = out.contents;
                    for (int i = 0; i < kItems * kMaxLanes && !problem; i++) {
                        const Item *t = &item[i / kMaxLanes];
                        const int lane = i % kMaxLanes;
                        uint64_t want = lane < lanes ? f->expected(t->x[lane], t->y[lane], t->offset, t->bits) : 0;
                        if (got[i] != want) problem = [NSString stringWithFormat:@"%#llx, %#llx, offset %u, %u bits gave %#llx, want %#llx", t->x[lane], t->y[lane],
                                                       t->offset, t->bits, got[i], want];
                    }
                    checks++;
                    if (!problem) continue;
                    failures++;
                    NSString *what = [NSString stringWithFormat:@"%s of %s with %d lane(s) in a %s: %@", f->name, f->type, lanes, kStageNames[stage], problem];
                    if (getenv("SHOW")) printf("%s\n", what.UTF8String);
                    if (!first) first = what;
                }
            }
        if (failures) return FAIL(bug, "%s: %d of %d shaders wrong, first %s", dev.name.UTF8String, failures, checks, first.UTF8String);
        return PASS(bug, "%s: all %d shaders right", dev.name.UTF8String, checks);
    }
}
