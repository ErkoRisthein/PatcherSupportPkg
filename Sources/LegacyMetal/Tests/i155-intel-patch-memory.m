// i155-intel-patch-memory: Intel's GPUs keep what vertex, hull and domain functions hand on in one memory, and the driver says which part each of them
// gets, in blocks of 8 KB. Ivy Bridge's driver adds the size of the hull and domain functions' parts to where they start. From 10 values of four numbers
// that a tessellated function hands on, its part goes past the last block: the likely cause of a GPU hang. Fix: tools/fix_ivy_bridge_patch_memory.py.
// Nothing runs on the GPU: the driver writes the commands of a pass that isn't committed, and they are read from this process's memory.
// Checks: with 1 to 30 values handed on, by ordinary and by tessellated functions, no two parts overlap and none goes past the last block.
// SHOW=1 prints the parts. Argument: GPU name.
#import "repro.h"
#include <mach/mach.h>
#include <mach/mach_vm.h>

enum { kMostValues = 30, kLongestEntry = 512, kBlock = 8192, kFirstCommand = 0x7830, kLargestBuffer = 16 << 20 };
typedef enum { kVertex, kHull, kDomain, kGeometry, kParts } Part;
typedef struct { uint32_t words[2 * kParts]; } Split;  // the four commands, as they are sent
typedef struct { unsigned entries, bytes, from, to; } Range;

static BOOL isSplit(const uint32_t *words) {
    for (int part = 0; part < kParts; part++) if (words[2 * part] != (uint32_t)(kFirstCommand + part) << 16) return NO;
    return (words[1] & 0xffff) != 0;
}
static Range rangeOf(const Split *split, Part part) {
    const uint32_t word = split->words[2 * part + 1];
    const unsigned entries = word & 0xffff, bytes = 64 * ((word >> 16 & 0x1ff) + 1), from = (word >> 25) * kBlock;
    return (Range){entries, bytes, from, from + entries * bytes};
}

// Every different split in this process's memory, the driver's own draws' too.
static int readSplits(Split *splits, int most) {
    int found = 0;
    mach_vm_address_t at = 0;
    mach_vm_size_t size = 0;
    for (;; at += size) {
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object;
        if (mach_vm_region(mach_task_self(), &at, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object)) return found;
        if ((info.protection & (VM_PROT_READ | VM_PROT_WRITE)) != (VM_PROT_READ | VM_PROT_WRITE) || size > kLargestBuffer) continue;
        NSMutableData *copy = [NSMutableData dataWithLength:size];
        mach_vm_size_t got = 0;
        if (mach_vm_read_overwrite(mach_task_self(), at, size, (mach_vm_address_t)copy.mutableBytes, &got)) continue;
        const uint32_t *words = copy.bytes;
        for (size_t i = 0; i + 2 * kParts <= got / 4; i++) {
            if (!isSplit(words + i)) continue;
            BOOL isKnown = NO;
            for (int k = 0; k < found; k++) isKnown |= !memcmp(&splits[k], words + i, sizeof(Split));
            if (!isKnown && found < most) memcpy(&splits[found++], words + i, sizeof(Split));
        }
    }
}

static NSString *partsText(const Split *split) {
    static const char *const kNames[] = {"vertex", "hull", "domain", "geometry"};
    NSMutableString *text = [NSMutableString string];
    for (int part = 0; part < kParts; part++) {
        const Range r = rangeOf(split, part);
        if (r.entries) [text appendFormat:@"%s%s %u x %u bytes in blocks %.1f to %.1f", text.length ? ", " : "", kNames[part], r.entries, r.bytes, r.from / (double)kBlock, r.to / (double)kBlock];
    }
    return text;
}
static BOOL isRight(const Split *split, unsigned blocks) {
    for (int a = 0; a < kParts; a++) {
        const Range one = rangeOf(split, a);
        if (one.entries && one.to > blocks * kBlock) return NO;
        for (int b = 0; b < a; b++) {
            const Range other = rangeOf(split, b);
            if (one.entries && other.entries && one.from < other.to && other.from < one.to) return NO;
        }
    }
    return YES;
}

static NSString *sourceWith(int values) {
    NSMutableString *members = [NSMutableString string], *sets = [NSMutableString string], *sum = [NSMutableString string];
    for (int i = 0; i < values; i++) {
        [members appendFormat:@" float4 v%d;", i];
        [sets appendFormat:@" v.v%d = k[%d] * at.xyxy;", i, i];
        [sum appendFormat:@" + v.v%d * %d.5", i, i];
    }
    return [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct V { float4 position [[position]];%@ };\n"
        "static V corner(float2 at, constant float4 *k) { V v; v.position = float4(at * 2 - 1, 0, 1);%@ return v; }\n"
        "vertex V ordinary(uint i [[vertex_id]], constant float4 *k [[buffer(0)]]) { return corner(float2(i & 1, i >> 1), k); }\n"
        "[[patch(quad, 4)]] vertex V tessellated(float2 at [[position_in_patch]], constant float4 *k [[buffer(0)]]) { return corner(at, k); }\n"
        "fragment float4 add(V v [[stage_in]]) { return float4(0)%@; }\n", reproUniqueComment(), members, sets, sum];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "i155-intel-patch-memory";
    id<MTLDevice> dev = reproDevice(argc, argv, "HD Graphics 4000");
    const char *name = dev.name.UTF8String;
    const BOOL isIvyBridge = [dev.name containsString:@"HD Graphics 4000"], isLargeHaswell = [dev.name containsString:@"Iris"] || [dev.name containsString:@"HD Graphics 5000"];
    if (!isIvyBridge && !isLargeHaswell) return SKIP(bug, "%s: needs an Ivy Bridge GPU, or a Haswell one with 512 KB of vertex memory", name);
    const unsigned blocks = isIvyBridge ? 32 : 64;

    MTLTextureDescriptor *description = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:64 height:64 mipmapped:NO];
    description.usage = MTLTextureUsageRenderTarget;
    description.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:description];
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLBuffer> values = [dev newBufferWithLength:kMostValues * 16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> factors = [dev newBufferWithLength:sizeof(MTLQuadTessellationFactorsHalf) options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [[dev newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setVertexBuffer:values offset:0 atIndex:0];
    [encoder setTessellationFactorBuffer:factors offset:0 instanceStride:0];
    for (int count = 1; count <= kMostValues; count++) {
        NSError *error = nil;
        id<MTLLibrary> library = [dev newLibraryWithSource:sourceWith(count) options:nil error:&error];
        if (!library) return FAIL(bug, "%s: library with %d values: %s", name, count, error.localizedDescription.UTF8String);
        for (int tessellates = 0; tessellates < 2; tessellates++) {
            MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
            descriptor.vertexFunction = [library newFunctionWithName:tessellates ? @"tessellated" : @"ordinary"];
            descriptor.fragmentFunction = [library newFunctionWithName:@"add"];
            descriptor.colorAttachments[0].pixelFormat = description.pixelFormat;
            id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:descriptor error:&error];
            if (!pipeline) return FAIL(bug, "%s: pipeline with %d values: %s", name, count, error.localizedDescription.UTF8String);
            [encoder setRenderPipelineState:pipeline];
            if (tessellates) [encoder drawPatches:4 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
            else [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
    }
    [encoder endEncoding];  // and no commit

    static Split splits[256];
    const int found = readSplits(splits, 256);
    int wrong = 0, ordinary = 0, tessellated = 0, firstWrong = -1;
    BOOL hasBytes[kLongestEntry / 64 + 1] = {NO};
    for (int i = 0; i < found; i++) {
        const Range domain = rangeOf(&splits[i], kDomain);
        const BOOL right = isRight(&splits[i], blocks);
        if (getenv("SHOW")) printf("  %s: %s\n", right ? "right" : "WRONG", partsText(&splits[i]).UTF8String);
        domain.entries ? tessellated++ : ordinary++;
        if (domain.entries && domain.bytes <= kLongestEntry) hasBytes[domain.bytes / 64] = YES;
        if (!right && !wrong++) firstWrong = i;
    }
    for (int k = 1; k <= kLongestEntry / 64; k++)
        if (!hasBytes[k]) return FAIL(bug, "%s: no command for tessellated functions with %d bytes a corner is in this process's memory (%d splits found)", name, 64 * k, found);
    if (wrong) return FAIL(bug, "%s: %d of %d ways to divide the vertex memory's %u blocks are wrong, first %s", name, wrong, found, blocks, partsText(&splits[firstWrong]).UTF8String);
    return PASS(bug, "%s: %d ways to divide the vertex memory for ordinary functions and %d for tessellated ones, all right", name, ordinary, tessellated);
} }
