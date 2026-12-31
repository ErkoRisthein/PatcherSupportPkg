// s140-intel-argument-buffer-arrays: on Ivy Bridge, arrays of textures and samplers in argument buffers were read at places that no texture has, as were
// buffers that a variable picks from an array there, and shaders that write to such arrays of textures failed to build. Checks: elements at fixed places,
// picked by a constant and picked by each thread, in kernels, fragment and vertex functions; arrays passed by reference and by value; arrays of one;
// members after the arrays; an array too long for the driver beside others; the app's own texture among the hidden ones, there before and after. Without the fix the GPU may hang: on Intel this runs only with S140_ANY_GPU=1 (WAY=<name's
// start>: one alone). Fix: LegacyMetalCompat (IvyBridgeArgumentBindings.m) and IntelTextureAtomics (ivbArgumentBuffers). Argument: GPU name.
#import "repro.h"

enum { kElements = 3, kSide = 8, kThreads = kSide * kSide, kOwnSlot = 29, kLong = 40, kPicked = 1 };
enum { kSingle = 3, kMore = 4, kIndex = 6, kSamplers = 7, kColorId = 9, kOut = 10, kBuffers = 11, kLone = 14, kHalves = 15 };  // ids in Set
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "typedef array<texture2d<uint>, 3> Three;\n"
    "struct Set { Three t [[id(0)]]; texture2d<uint> single [[id(3)]]; array<texture2d<uint>, 2> more [[id(4)]]; constant uint &e [[id(6)]];\n"
    "             array<sampler, 2> samplers [[id(7)]]; texture2d<float> color [[id(9)]]; device uint *out [[id(10)]];\n"
    "             array<constant uint *, 3> buffers [[id(11)]]; array<texture2d<uint>, 1> lone [[id(14)]];\n"
    "             array<device uint *, 2> halves [[id(15)]]; };\n"
    "struct Long { array<texture2d<uint>, 40> t [[id(0)]]; texture2d<uint> single [[id(40)]]; device uint *out [[id(41)]]; };\n"
    "struct Written { array<texture2d<uint, access::write>, 3> t [[id(0)]]; constant uint &e [[id(6)]]; };\n"
    "struct Both { array<texture2d<uint, access::read_write>, 3> t [[id(0)]]; constant uint &e [[id(6)]]; };\n"
    "struct Out { float4 at [[position]]; float size [[point_size]]; };\n"
    "static uint2 place(uint i) { return uint2(i % 8, i / 8); }\n"
    "static uint value(uint i, uint element) { return i * 8 + element + 1; }\n"
    "static uint byReference(constant Three &t, uint i) { return t[i % 3].read(place(i)).x; }\n"
    "static uint byValue(Three t, uint i) { return t[i % 3].read(place(i)).x; }\n"
    "#define PIXEL (uint(at.y) * 8 + uint(at.x))\n"
    "#define READS(name, ...) \\\n"
    "  static uint read_##name(constant Set &a, uint i) { return __VA_ARGS__; } \\\n"
    "  kernel void kernel_##name(uint i [[thread_position_in_grid]], constant Set &a [[buffer(0)]]) { a.out[i] = read_##name(a, i); } \\\n"
    "  fragment float4 fragment_##name(float4 at [[position]], constant Set &a [[buffer(0)]]) { a.out[PIXEL] = read_##name(a, PIXEL); return 1; } \\\n"
    "  vertex Out vertex_##name(uint i [[vertex_id]], constant Set &a [[buffer(0)]]) { a.out[i] = read_##name(a, i); return {float4(0), 1}; }\n"
    "READS(fixed, a.t[2].read(place(i)).x)\n"
    "READS(constant, a.t[a.e].read(place(i)).x)\n"
    "READS(picked, a.t[i % 3].read(place(i)).x)\n"
    "READS(two, a.t[i % 3].read(place(i)).x * 1000 + a.more[i & 1].read(place(i)).x)\n"
    "READS(single, a.single.read(place(i)).x)\n"
    "READS(reference, byReference(a.t, i))\n"
    "READS(copy, byValue(a.t, i))\n"
    "READS(buffers, a.buffers[i % 3][i])\n"
    "READS(bufferConstant, a.buffers[a.e][i])\n"
    "READS(bufferFixed, a.buffers[2][i])\n"
    "READS(lone, a.lone[0].read(place(i)).x)\n"
    "READS(samplers, uint(a.color.sample(a.samplers[i & 1], float2(1.5), level(0)).x * 8))\n"
    "#define WRITES(set, name, ...) \\\n"
    "  static void name(constant set &a, uint i) { __VA_ARGS__; } \\\n"
    "  kernel void kernel_##name(uint i [[thread_position_in_grid]], constant set &a [[buffer(0)]]) { name(a, i); } \\\n"
    "  fragment float4 fragment_##name(float4 at [[position]], constant set &a [[buffer(0)]]) { name(a, PIXEL); return 1; } \\\n"
    "  vertex Out vertex_##name(uint i [[vertex_id]], constant set &a [[buffer(0)]]) { name(a, i); return {float4(0), 1}; }\n"
    "WRITES(Set, halves, a.halves[i >> 5][i & 31] = value(i, 6))\n"  // of `out`
    "WRITES(Written, write_fixed, a.t[0].write(value(i, 0), place(i)); a.t[1].write(value(i, 1), place(i)); a.t[2].write(value(i, 2), place(i)))\n"
    "WRITES(Written, write_constant, a.t[a.e].write(value(i, a.e), place(i)))\n"
    "WRITES(Written, write_picked, a.t[i % 3].write(value(i, i % 3), place(i)))\n"
    "WRITES(Both, both_fixed, a.t[0].write(value(i, 0), place(i)); a.t[1].write(value(i, 1), place(i)); a.t[2].write(value(i, 2), place(i)))\n"
    "WRITES(Both, both_constant, a.t[a.e].write(value(i, a.e), place(i)))\n"
    "WRITES(Both, both_picked, a.t[i % 3].write(value(i, i % 3), place(i)))\n"
    "kernel void kernel_long(uint i [[thread_position_in_grid]], constant Long &a [[buffer(0)]]) { a.out[i] = a.single.read(place(i)).x; }\n"
    "kernel void kernel_among(uint i [[thread_position_in_grid]], constant Set &a [[buffer(0)]], texture2d<uint> own [[texture(29)]]) { a.out[i] = a.t[i % 3].read(place(i)).x * 1000 + own.read(place(i)).x; }\n"
    "kernel void ownAgain(uint i [[thread_position_in_grid]], device uint *out [[buffer(1)]], texture2d<uint> own [[texture(29)]]) { out[i] = own.read(place(i)).x; }\n"
    "vertex Out whole(uint i [[vertex_id]]) { return {float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1), 1}; }\n"
    "fragment float4 white() { return 1; }\n";

static id<MTLDevice> device;
static id<MTLLibrary> library;
static id<MTLBuffer> out, ownOut, picked, values;  // values: the texels of the elements, one after the other
static id<MTLTexture> elements[kElements], more[2], single, own, color;
static id<MTLSamplerState> samplers[2];
static id<MTLComputePipelineState> ownAgain;

static uint32_t valueOf(uint32_t i, uint32_t element) { return i * 8 + element + 1; }
static id<MTLTexture> textureOf(uint32_t element, BOOL isFilled) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, d.storageMode = MTLStorageModeManaged;
    uint32_t texels[kThreads];
    for (uint32_t i = 0; i < kThreads; i++) texels[i] = isFilled ? valueOf(i, element) : 0;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    [texture replaceRegion:MTLRegionMake2D(0, 0, kSide, kSide) mipmapLevel:0 withBytes:texels bytesPerRow:kSide * 4];
    return texture;
}
static void makeResources(void) {
    out = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
    ownOut = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
    const uint32_t index = kPicked;
    picked = [device newBufferWithBytes:&index length:4 options:MTLResourceStorageModeShared];
    values = [device newBufferWithLength:kElements * kThreads * 4 options:MTLResourceStorageModeShared];
    for (uint32_t k = 0; k < kElements * kThreads; k++) ((uint32_t *)values.contents)[k] = valueOf(k % kThreads, k / kThreads);
    more[0] = textureOf(4, YES), more[1] = textureOf(5, YES), single = textureOf(6, YES), own = textureOf(7, YES);
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:1 height:1 mipmapped:NO];
    d.storageMode = MTLStorageModeManaged;
    color = [device newTextureWithDescriptor:d];
    [color replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:"\xff" bytesPerRow:1];
    MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];
    s.supportArgumentBuffers = YES;
    for (int k = 0; k < 2; k++) {
        s.sAddressMode = s.tAddressMode = k ? MTLSamplerAddressModeClampToEdge : MTLSamplerAddressModeClampToZero;
        samplers[k] = [device newSamplerStateWithDescriptor:s];
    }
}
static id<MTLBuffer> argumentsFor(id<MTLFunction> function, BOOL isRead) {
    id<MTLArgumentEncoder> encoder = [function newArgumentEncoderWithBufferIndex:0];
    id<MTLBuffer> buffer = [device newBufferWithLength:encoder.encodedLength options:MTLResourceStorageModeShared];
    [encoder setArgumentBuffer:buffer offset:0];
    [encoder setTextures:elements withRange:NSMakeRange(0, kElements)];
    if ([function.name isEqual:@"kernel_long"]) {
        [encoder setTexture:single atIndex:kLong], [encoder setBuffer:out offset:0 atIndex:kLong + 1];
        return buffer;
    }
    [encoder setBuffer:picked offset:0 atIndex:kIndex];
    if (!isRead) return buffer;
    [encoder setTexture:single atIndex:kSingle], [encoder setTextures:more withRange:NSMakeRange(kMore, 2)];
    [encoder setSamplerStates:samplers withRange:NSMakeRange(kSamplers, 2)], [encoder setTexture:color atIndex:kColorId], [encoder setBuffer:out offset:0 atIndex:kOut];
    for (NSUInteger e = 0; e < kElements; e++) [encoder setBuffer:values offset:e * kThreads * 4 atIndex:kBuffers + e];
    [encoder setTexture:more[1] atIndex:kLone];
    for (NSUInteger half = 0; half < 2; half++) [encoder setBuffer:out offset:half * kThreads / 2 * 4 atIndex:kHalves + half];
    return buffer;
}
static void useAll(id encoder, BOOL isRead) {
    const MTLResourceUsage usage = isRead ? MTLResourceUsageRead | MTLResourceUsageSample : MTLResourceUsageWrite;
    for (int e = 0; e < kElements; e++) [encoder useResource:elements[e] usage:usage];
    for (id<MTLResource> r in @[more[0], more[1], single, color, picked, values]) [encoder useResource:r usage:MTLResourceUsageRead | MTLResourceUsageSample];
    [encoder useResource:out usage:MTLResourceUsageWrite];
}
static id<MTLRenderPipelineState> renderPipeline(id<MTLFunction> function, NSError **error) {
    const BOOL isVertex = function.functionType == MTLFunctionTypeVertex;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = isVertex ? function : [library newFunctionWithName:@"whole"];
    d.fragmentFunction = isVertex ? [library newFunctionWithName:@"white"] : function;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return [device newRenderPipelineStateWithDescriptor:d error:error];
}
static void encodeRender(id<MTLCommandBuffer> commands, id<MTLRenderPipelineState> pipeline, BOOL isVertex, id<MTLBuffer> arguments, BOOL isRead) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:d];
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    useAll(encoder, isRead);
    if (isVertex) [encoder setVertexBuffer:arguments offset:0 atIndex:0];
    else [encoder setFragmentBuffer:arguments offset:0 atIndex:0];
    [encoder drawPrimitives:isVertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:isVertex ? kThreads : 3];
    [encoder endEncoding];
}
static void encodeKernel(id<MTLCommandBuffer> commands, id<MTLComputePipelineState> pipeline, id<MTLBuffer> arguments, BOOL isRead) {
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setTexture:own atIndex:kOwnSlot], [encoder setBuffer:arguments offset:0 atIndex:0], [encoder setBuffer:ownOut offset:0 atIndex:1];
    useAll(encoder, isRead);
    for (id<MTLComputePipelineState> each in @[pipeline, ownAgain]) {
        [encoder setComputePipelineState:each];
        [encoder dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    }
    [encoder endEncoding];
}
static uint32_t wanted(NSString *way, uint32_t i) {
    if ([way isEqual:@"fixed"] || [way isEqual:@"bufferFixed"]) return valueOf(i, 2);
    if ([way isEqual:@"constant"] || [way isEqual:@"bufferConstant"]) return valueOf(i, kPicked);
    if ([way isEqual:@"two"]) return valueOf(i, i % 3) * 1000 + valueOf(i, 4 + (i & 1));
    if ([way isEqual:@"among"]) return valueOf(i, i % 3) * 1000 + valueOf(i, 7);
    if ([way isEqual:@"single"] || [way isEqual:@"long"] || [way isEqual:@"halves"]) return valueOf(i, 6);
    if ([way isEqual:@"lone"]) return valueOf(i, 5);
    if ([way isEqual:@"samplers"]) return i & 1 ? 8 : 0;
    return valueOf(i, i % 3);
}
static uint32_t wrongTexels(NSString *way) {
    const BOOL isFixed = [way hasSuffix:@"_fixed"], isConstant = [way hasSuffix:@"_constant"];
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
        const char *bug = "s140-intel-argument-buffer-arrays";
        device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        if ([device.name containsString:@"Intel"] && !getenv("S140_ANY_GPU")) return SKIP(bug, "without the fix this may hang %s (S140_ANY_GPU=1 runs it)", device.name.UTF8String);
        NSError *error = nil;
        library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
        ownAgain = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"ownAgain"] error:&error];
        makeResources();
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        uint32_t ways = 0;
        for (NSString *name in [library.functionNames sortedArrayUsingSelector:@selector(compare:)]) {
            const NSUInteger dash = [name rangeOfString:@"_"].location;
            if (dash == NSNotFound || (getenv("WAY") && ![name hasPrefix:@(getenv("WAY"))])) continue;
            NSString *way = [name substringFromIndex:dash + 1];
            const BOOL isRead = ![way hasPrefix:@"write_"] && ![way hasPrefix:@"both_"];
            id<MTLFunction> function = [library newFunctionWithName:name];
            const BOOL isKernel = function.functionType == MTLFunctionTypeKernel;
            ways++;
            id pipeline = isKernel ? (id)[device newComputePipelineStateWithFunction:function error:&error] : renderPipeline(function, &error);
            if (!pipeline) { [faults addObject:[name stringByAppendingString:@" (not built)"]]; continue; }
            if (getenv("BUILD")) continue;
            for (uint32_t e = 0; e < kElements; e++) elements[e] = textureOf(e, isRead);
            memset(out.contents, 0, out.length), memset(ownOut.contents, 0, ownOut.length);
            id<MTLBuffer> arguments = argumentsFor(function, isRead);
            id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
            if (isKernel) encodeKernel(commands, pipeline, arguments, isRead);
            else encodeRender(commands, pipeline, function.functionType == MTLFunctionTypeVertex, arguments, isRead);
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            for (uint32_t e = 0; e < kElements; e++) [blit synchronizeResource:elements[e]];
            [blit endEncoding];
            reproRun(commands);
            uint32_t wrong = isRead ? 0 : wrongTexels(way), lost = 0;
            for (uint32_t i = 0; isRead && i < kThreads; i++) wrong += ((const uint32_t *)out.contents)[i] != wanted(way, i);
            for (uint32_t i = 0; isKernel && i < kThreads; i++) lost += ((const uint32_t *)ownOut.contents)[i] != valueOf(i, 7);
            if (wrong) [faults addObject:[NSString stringWithFormat:@"%@ (%u of %u)", name, wrong, isRead ? kThreads : kThreads * kElements]];
            if (lost) [faults addObject:[NSString stringWithFormat:@"%@ (the app's own texture afterwards)", name]];
        }
        if (!ways) return FAIL(bug, "no way's name starts with %s", getenv("WAY"));
        if (faults.count) return FAIL(bug, "%s: %lu fault(s) in %u ways: %s", device.name.UTF8String, faults.count, ways, [faults componentsJoinedByString:@", "].UTF8String);
        return PASS(bug, "%s: %u ways to use arrays of textures, samplers and buffers in argument buffers right", device.name.UTF8String, ways);
    }
}
