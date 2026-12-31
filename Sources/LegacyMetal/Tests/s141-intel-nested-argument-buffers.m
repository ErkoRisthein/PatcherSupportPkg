// s141-intel-nested-argument-buffers: on Ivy Bridge, shaders that read textures or buffers through an argument buffer that another one points to failed to
// build, and the other members were bound at wrong places. Checks: textures, constants, buffers and arrays of textures of the inner one, through a pointer,
// a reference and an array of pointers, constants of one that a variable picks, three levels deep, and the outer one's own members, in kernels, fragment and
// vertex functions; encoders from newArgumentEncoderForBufferAtIndex:. Without the fix the GPU may hang: on Intel this runs only with S141_ANY_GPU=1
// (WAY=<name's start>: one alone). Fix: LegacyMetalCompat (IvyBridgeArgument*.m) and IntelTextureAtomics (ivbArgumentBuffers). Argument: GPU name.
#import "repro.h"

enum { kSide = 8, kThreads = kSide * kSide, kInners = 4, kStep = 256 };
enum { kPointer = 0, kReference = 1, kSeveral = 2, kOut = 4, kOwnTexture = 5 };            // ids in Outer
enum { kTexture = 0, kConstant = 1, kMore = 2, kDeep = 3, kList = 4, kDeepTexture = 0, kDeepValue = 1 };  // in Inner and Deep
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Deep { texture2d<uint> t [[id(0)]]; uint value [[id(1)]]; };\n"
    "struct Inner { texture2d<uint> t [[id(0)]]; uint k [[id(1)]]; constant uint *more [[id(2)]]; constant Deep *deep [[id(3)]]; array<texture2d<uint>, 2> list [[id(4)]]; };\n"
    "struct Outer { constant Inner *in [[id(0)]]; constant Inner &ref [[id(1)]]; array<constant Inner *, 2> several [[id(2)]]; device uint *out [[id(4)]]; texture2d<uint> t [[id(5)]]; };\n"
    "struct Out { float4 at [[position]]; float size [[point_size]]; };\n"
    "static uint2 place(uint i) { return uint2(i % 8, i / 8); }\n"
    "#define PIXEL (uint(at.y) * 8 + uint(at.x))\n"
    "#define READS(name, ...) \\\n"
    "  static uint read_##name(constant Outer &a, uint i) { return __VA_ARGS__; } \\\n"
    "  kernel void kernel_##name(uint i [[thread_position_in_grid]], constant Outer &a [[buffer(0)]]) { a.out[i] = read_##name(a, i); } \\\n"
    "  fragment float4 fragment_##name(float4 at [[position]], constant Outer &a [[buffer(0)]]) { a.out[PIXEL] = read_##name(a, PIXEL); return 1; } \\\n"
    "  vertex Out vertex_##name(uint i [[vertex_id]], constant Outer &a [[buffer(0)]]) { a.out[i] = read_##name(a, i); return {float4(0), 1}; }\n"
    "READS(texture, a.in->t.read(place(i)).x)\n"
    "READS(constant, a.in->k)\n"
    "READS(buffer, a.in->more[i])\n"
    "READS(reference, a.ref.t.read(place(i)).x + a.ref.k + a.ref.more[i])\n"
    "READS(several, a.several[0]->t.read(place(i)).x * 1000 + a.several[1]->t.read(place(i)).x)\n"
    "READS(picked, a.several[i & 1]->k)\n"
    "READS(deep, a.in->deep->t.read(place(i)).x + a.several[1]->deep->value)\n"
    "READS(list, a.in->list[i & 1].read(place(i)).x)\n"
    "READS(own, a.t.read(place(i)).x)\n"
    "READS(beside, a.t.read(place(i)).x * 1000 + a.ref.list[1].read(place(i)).x)\n"
    "vertex Out whole(uint i [[vertex_id]]) { return {float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1), 1}; }\n"
    "fragment float4 white() { return 1; }\n";

static id<MTLDevice> device;
static id<MTLLibrary> library;
static id<MTLBuffer> out;
static NSMutableArray<id<MTLResource>> *used;

// Texture n holds n * 100 + i; inner set s has textures s * 4 + 1 (t), + 2, + 3 (list), + 4 (its deep one's); the outer one's own is 40.
static uint32_t texel(uint32_t texture, uint32_t i) { return texture * 100 + i; }
static uint32_t constantOf(uint32_t set) { return (set + 1) * 7000; }
static uint32_t moreOf(uint32_t set, uint32_t i) { return (set + 1) * 11000 + i; }
static uint32_t deepValueOf(uint32_t set) { return (set + 1) * 13000; }
static id<MTLTexture> textureOf(uint32_t number) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kSide height:kSide mipmapped:NO];
    d.storageMode = MTLStorageModeManaged;
    uint32_t texels[kThreads];
    for (uint32_t i = 0; i < kThreads; i++) texels[i] = texel(number, i);
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    [texture replaceRegion:MTLRegionMake2D(0, 0, kSide, kSide) mipmapLevel:0 withBytes:texels bytesPerRow:kSide * 4];
    [used addObject:texture];
    return texture;
}
static id<MTLBuffer> bufferOf(NSUInteger length) {
    id<MTLBuffer> buffer = [device newBufferWithLength:length options:MTLResourceStorageModeShared];
    [used addObject:buffer];
    return buffer;
}
static id<MTLBuffer> makeArguments(id<MTLFunction> function) {  // nil if there are no encoders for the inner ones
    id<MTLArgumentEncoder> outer = [function newArgumentEncoderWithBufferIndex:0], inner = [outer newArgumentEncoderForBufferAtIndex:kPointer], deep = [inner newArgumentEncoderForBufferAtIndex:kDeep];
    if (!deep || inner.encodedLength > kStep || deep.encodedLength > kStep) return nil;
    id<MTLBuffer> arguments = bufferOf(outer.encodedLength), inners = bufferOf(kInners * kStep), deeps = bufferOf(kInners * kStep), more = bufferOf(kInners * kStep);
    [outer setArgumentBuffer:arguments offset:0];
    for (uint32_t s = 0; s < kInners; s++) {
        const NSUInteger offset = s * kStep;
        [deep setArgumentBuffer:deeps offset:offset];
        [deep setTexture:textureOf(s * 4 + 4) atIndex:kDeepTexture];
        *(uint32_t *)[deep constantDataAtIndex:kDeepValue] = deepValueOf(s);
        [inner setArgumentBuffer:inners offset:offset];
        [inner setTexture:textureOf(s * 4 + 1) atIndex:kTexture];
        *(uint32_t *)[inner constantDataAtIndex:kConstant] = constantOf(s);
        for (uint32_t i = 0; i < kThreads; i++) ((uint32_t *)((char *)more.contents + offset))[i] = moreOf(s, i);
        [inner setBuffer:more offset:offset atIndex:kMore];
        [inner setBuffer:deeps offset:offset atIndex:kDeep];
        [inner setTexture:textureOf(s * 4 + 2) atIndex:kList], [inner setTexture:textureOf(s * 4 + 3) atIndex:kList + 1];
        [outer setBuffer:inners offset:offset atIndex:kPointer + s];  // in, ref, several[0], several[1]
    }
    [outer setBuffer:out offset:0 atIndex:kOut];
    [outer setTexture:textureOf(40) atIndex:kOwnTexture];
    return arguments;
}
static uint32_t wanted(NSString *way, uint32_t i) {
    if ([way isEqual:@"texture"]) return texel(1, i);
    if ([way isEqual:@"constant"]) return constantOf(0);
    if ([way isEqual:@"buffer"]) return moreOf(0, i);
    if ([way isEqual:@"reference"]) return texel(5, i) + constantOf(1) + moreOf(1, i);
    if ([way isEqual:@"several"]) return texel(9, i) * 1000 + texel(13, i);
    if ([way isEqual:@"picked"]) return constantOf(2 + (i & 1));
    if ([way isEqual:@"deep"]) return texel(4, i) + deepValueOf(3);
    if ([way isEqual:@"list"]) return texel(2 + (i & 1), i);
    if ([way isEqual:@"own"]) return texel(40, i);
    return texel(40, i) * 1000 + texel(7, i);
}
static void useAll(id encoder) {
    for (id<MTLResource> r in used) [encoder useResource:r usage:MTLResourceUsageRead];
    [encoder useResource:out usage:MTLResourceUsageWrite];
}
static void encodeRender(id<MTLCommandBuffer> commands, id<MTLRenderPipelineState> pipeline, BOOL isVertex, id<MTLBuffer> arguments) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [device newTextureWithDescriptor:d], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    useAll(encoder);
    if (isVertex) [encoder setVertexBuffer:arguments offset:0 atIndex:0];
    else [encoder setFragmentBuffer:arguments offset:0 atIndex:0];
    [encoder drawPrimitives:isVertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:isVertex ? kThreads : 3];
    [encoder endEncoding];
}
static void encodeKernel(id<MTLCommandBuffer> commands, id<MTLComputePipelineState> pipeline, id<MTLBuffer> arguments) {
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    [encoder setComputePipelineState:pipeline], [encoder setBuffer:arguments offset:0 atIndex:0];
    useAll(encoder);
    [encoder dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    [encoder endEncoding];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "s141-intel-nested-argument-buffers";
        device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        if ([device.name containsString:@"Intel"] && !getenv("S141_ANY_GPU")) return SKIP(bug, "without the fix this may hang %s (S141_ANY_GPU=1 runs it)", device.name.UTF8String);
        NSError *error = nil;
        library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:kSource] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", device.name.UTF8String, error.localizedDescription.UTF8String);
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        uint32_t ways = 0;
        for (NSString *name in [library.functionNames sortedArrayUsingSelector:@selector(compare:)]) {
            const NSUInteger dash = [name rangeOfString:@"_"].location;
            if (dash == NSNotFound || (getenv("WAY") && ![name hasPrefix:@(getenv("WAY"))])) continue;
            ways++;
            id<MTLFunction> function = [library newFunctionWithName:name];
            const BOOL isKernel = function.functionType == MTLFunctionTypeKernel, isVertex = function.functionType == MTLFunctionTypeVertex;
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            if (!isKernel) d.vertexFunction = isVertex ? function : [library newFunctionWithName:@"whole"], d.fragmentFunction = isVertex ? [library newFunctionWithName:@"white"] : function;
            id pipeline = isKernel ? (id)[device newComputePipelineStateWithFunction:function error:&error] : [device newRenderPipelineStateWithDescriptor:d error:&error];
            if (!pipeline) { [faults addObject:[name stringByAppendingString:@" (not built)"]]; continue; }
            if (getenv("BUILD")) continue;
            used = [NSMutableArray array];
            out = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> arguments = makeArguments(function);
            if (!arguments) return FAIL(bug, "%s: no encoders for the inner argument buffers", device.name.UTF8String);
            id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
            if (isKernel) encodeKernel(commands, pipeline, arguments);
            else encodeRender(commands, pipeline, isVertex, arguments);
            reproRun(commands);
            uint32_t wrong = 0;
            for (uint32_t i = 0; i < kThreads; i++) wrong += ((const uint32_t *)out.contents)[i] != wanted([name substringFromIndex:dash + 1], i);
            if (wrong) [faults addObject:[NSString stringWithFormat:@"%@ (%u of %u, first %u, not %u)", name, wrong, kThreads, ((const uint32_t *)out.contents)[0], wanted([name substringFromIndex:dash + 1], 0)]];
        }
        if (!ways) return FAIL(bug, "no way's name starts with %s", getenv("WAY"));
        if (faults.count) return FAIL(bug, "%s: %lu of %u ways wrong: %s", device.name.UTF8String, faults.count, ways, [faults componentsJoinedByString:@", "].UTF8String);
        return PASS(bug, "%s: %u ways to read through nested argument buffers right", device.name.UTF8String, ways);
    }
}
