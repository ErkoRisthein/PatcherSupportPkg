// i132-intel-writable-elements: on Ivy Bridge, vertex and fragment functions wrote and read every element of an array of writable textures in the first one,
// and where the threads of a kernel or fragment function pick different elements, their writes went to the one that the first of them picked. Where a
// constant picks, writes got lost or hung the GPU: on Intel this runs only with I132_ANY_GPU=1, and only with the fix (WAY=<name's start>: one alone).
// Checks: arrays of write and read_write textures, at fixed elements, at one that a constant picks and at one that each thread picks, in all three kinds
// of functions; every texel of every element. Fix: IntelTextureAtomics. Argument: GPU name.
#import "repro.h"

enum { kElements = 3, kSide = 8, kFirstSlot = 2, kThreads = kSide * kSide };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "typedef array<texture2d<uint, access::write>, 3> Written;\n"
    "typedef array<texture2d<uint, access::read_write>, 3> Both;\n"
    "struct Out { float4 at [[position]]; float size [[point_size]]; };\n"
    "static uint value(uint i, uint element) { return i * 8 + element + 1; }\n"
    "template <typename T> void fixedElements(thread T &t, uint i) { const uint2 p(i % 8, i / 8); t[0].write(value(i, 0), p); t[1].write(value(i, 1), p); t[2].write(value(i, 2), p); }\n"
    "template <typename T> void oneElement(thread T &t, uint i, uint e) { t[e].write(value(i, e), uint2(i % 8, i / 8)); }\n"
    "#define WAYS(array, name) \\\n"
    "  kernel void kernel_##name##_fixed(uint i [[thread_position_in_grid]], array t [[texture(2)]]) { fixedElements(t, i); } \\\n"
    "  kernel void kernel_##name##_constant(uint i [[thread_position_in_grid]], array t [[texture(2)]], constant uint &e [[buffer(1)]]) { oneElement(t, i, e); } \\\n"
    "  kernel void kernel_##name##_picked(uint i [[thread_position_in_grid]], array t [[texture(2)]]) { oneElement(t, i, i % 3); } \\\n"
    "  fragment float4 fragment_##name##_fixed(float4 at [[position]], array t [[texture(2)]]) { fixedElements(t, uint(at.y) * 8 + uint(at.x)); return 1; } \\\n"
    "  fragment float4 fragment_##name##_constant(float4 at [[position]], array t [[texture(2)]], constant uint &e [[buffer(1)]]) { oneElement(t, uint(at.y) * 8 + uint(at.x), e); return 1; } \\\n"
    "  fragment float4 fragment_##name##_picked(float4 at [[position]], array t [[texture(2)]]) { const uint i = uint(at.y) * 8 + uint(at.x); oneElement(t, i, i % 3); return 1; } \\\n"
    "  vertex Out vertex_##name##_fixed(uint i [[vertex_id]], array t [[texture(2)]]) { fixedElements(t, i); return {float4(0), 1}; } \\\n"
    "  vertex Out vertex_##name##_constant(uint i [[vertex_id]], array t [[texture(2)]], constant uint &e [[buffer(1)]]) { oneElement(t, i, e); return {float4(0), 1}; } \\\n"
    "  vertex Out vertex_##name##_picked(uint i [[vertex_id]], array t [[texture(2)]]) { oneElement(t, i, i % 3); return {float4(0), 1}; }\n"
    "WAYS(Written, write)\nWAYS(Both, readWrite)\n"
    "kernel void kernel_reads(uint i [[thread_position_in_grid]], Both t [[texture(2)]], device uint *out [[buffer(0)]]) { out[i] = t[i % 3].read(uint2(i % 8, i / 8)).x; }\n"
    "fragment float4 fragment_reads(float4 at [[position]], Both t [[texture(2)]], device uint *out [[buffer(0)]]) { const uint i = uint(at.y) * 8 + uint(at.x); out[i] = t[i % 3].read(uint2(i % 8, i / 8)).x; return 1; }\n"
    "vertex Out vertex_reads(uint i [[vertex_id]], Both t [[texture(2)]], device uint *out [[buffer(0)]]) { out[i] = t[i % 3].read(uint2(i % 8, i / 8)).x; return {float4(0), 1}; }\n"
    "kernel void kernel_readConstant(uint i [[thread_position_in_grid]], Both t [[texture(2)]], device uint *out [[buffer(0)]], constant uint &e [[buffer(1)]]) { out[i] = t[e].read(uint2(i % 8, i / 8)).x; }\n"
    "fragment float4 fragment_readConstant(float4 at [[position]], Both t [[texture(2)]], device uint *out [[buffer(0)]], constant uint &e [[buffer(1)]]) { const uint i = uint(at.y) * 8 + uint(at.x); out[i] = t[e].read(uint2(i % 8, i / 8)).x; return 1; }\n"
    "vertex Out vertex_readConstant(uint i [[vertex_id]], Both t [[texture(2)]], device uint *out [[buffer(0)]], constant uint &e [[buffer(1)]]) { out[i] = t[e].read(uint2(i % 8, i / 8)).x; return {float4(0), 1}; }\n"
    "vertex Out whole(uint i [[vertex_id]]) { return {float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1), 1}; }\n"
    "fragment float4 white() { return 1; }\n";

static id<MTLDevice> device;
static id<MTLLibrary> library;
static id<MTLBuffer> out;
static id<MTLTexture> elements[kElements];
static const uint32_t kPicked = 1;

static uint32_t valueOf(uint32_t i, uint32_t element) { return i * 8 + element + 1; }
static void makeElements(BOOL filled) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, d.storageMode = MTLStorageModeManaged;
    for (uint32_t e = 0; e < kElements; e++) {
        uint32_t texels[kThreads];
        for (uint32_t i = 0; i < kThreads; i++) texels[i] = filled ? valueOf(i, e) : 0;
        elements[e] = [device newTextureWithDescriptor:d];
        [elements[e] replaceRegion:MTLRegionMake2D(0, 0, kSide, kSide) mipmapLevel:0 withBytes:texels bytesPerRow:kSide * 4];
    }
}
static id<MTLRenderPipelineState> renderPipeline(id<MTLFunction> function, NSError **error) {
    const BOOL isVertex = function.functionType == MTLFunctionTypeVertex;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = isVertex ? function : [library newFunctionWithName:@"whole"];
    d.fragmentFunction = isVertex ? [library newFunctionWithName:@"white"] : function;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return [device newRenderPipelineStateWithDescriptor:d error:error];
}
static void encodeRender(id<MTLCommandBuffer> commands, id<MTLRenderPipelineState> pipeline, BOOL isVertex) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:d];
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    if (isVertex) [encoder setVertexTextures:elements withRange:NSMakeRange(kFirstSlot, kElements)], [encoder setVertexBuffer:out offset:0 atIndex:0], [encoder setVertexBytes:&kPicked length:4 atIndex:1];
    else [encoder setFragmentTextures:elements withRange:NSMakeRange(kFirstSlot, kElements)], [encoder setFragmentBuffer:out offset:0 atIndex:0], [encoder setFragmentBytes:&kPicked length:4 atIndex:1];
    [encoder drawPrimitives:isVertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:isVertex ? kThreads : 3];
    [encoder endEncoding];
}
static void encodeKernel(id<MTLCommandBuffer> commands, id<MTLComputePipelineState> pipeline) {
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    [encoder setTextures:elements withRange:NSMakeRange(kFirstSlot, kElements)], [encoder setBuffer:out offset:0 atIndex:0], [encoder setBytes:&kPicked length:4 atIndex:1];
    [encoder dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    [encoder endEncoding];
}
static uint32_t wrongTexels(NSString *name) {
    const BOOL isFixed = [name hasSuffix:@"_fixed"], isConstant = [name hasSuffix:@"_constant"];
    uint32_t wrong = 0;
    for (uint32_t e = 0; e < kElements; e++) {
        uint32_t texels[kThreads];
        [elements[e] getBytes:texels bytesPerRow:kSide * 4 fromRegion:MTLRegionMake2D(0, 0, kSide, kSide) mipmapLevel:0];
        for (uint32_t i = 0; i < kThreads; i++) wrong += texels[i] != (isFixed || e == (isConstant ? kPicked : i % kElements) ? valueOf(i, e) : 0);
    }
    return wrong;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i132-intel-writable-elements";
        device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        if ([device.name containsString:@"Intel"] && !getenv("I132_ANY_GPU")) return SKIP(bug, "without the fix this hangs %s (I132_ANY_GPU=1 runs it)", device.name.UTF8String);
        NSError *error = nil;
        library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
        out = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        uint32_t ways = 0;
        for (NSString *name in [library.functionNames sortedArrayUsingSelector:@selector(compare:)]) {
            if ([name isEqual:@"whole"] || [name isEqual:@"white"]) continue;
            if (getenv("WAY") && ![name hasPrefix:@(getenv("WAY"))]) continue;
            const BOOL readsPicked = [name hasSuffix:@"_reads"], isRead = readsPicked || [name hasSuffix:@"_readConstant"];
            id<MTLFunction> function = [library newFunctionWithName:name];
            const BOOL isKernel = function.functionType == MTLFunctionTypeKernel;
            id pipeline = isKernel ? (id)[device newComputePipelineStateWithFunction:function error:&error] : renderPipeline(function, &error);
            if (!pipeline) return FAIL(bug, "%s: %s: %s", device.name.UTF8String, name.UTF8String, error.localizedDescription.UTF8String);
            makeElements(isRead);
            id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
            if (isKernel) encodeKernel(commands, pipeline);
            else encodeRender(commands, pipeline, function.functionType == MTLFunctionTypeVertex);
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            for (uint32_t e = 0; e < kElements; e++) [blit synchronizeResource:elements[e]];
            [blit endEncoding];
            reproRun(commands);
            uint32_t wrong = 0;
            for (uint32_t i = 0; isRead && i < kThreads; i++) wrong += ((const uint32_t *)out.contents)[i] != valueOf(i, readsPicked ? i % kElements : kPicked);
            if (!isRead) wrong = wrongTexels(name);
            if (wrong) [faults addObject:[NSString stringWithFormat:@"%@ (%u texels)", name, wrong]];
            ways++;
        }
        if (!ways) return FAIL(bug, "no way's name starts with %s", getenv("WAY"));
        if (faults.count) return FAIL(bug, "%s: %lu of %u ways wrong: %s", device.name.UTF8String, faults.count, ways, [faults componentsJoinedByString:@", "].UTF8String);
        return PASS(bug, "%s: %u ways to write and read elements of arrays of textures right", device.name.UTF8String, ways);
    }
}
