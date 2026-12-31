// n105-kepler-tiled-texture-atomics: Kepler's compiler has no texture atomics. n04's cure keeps a texture in rows, which only a 2D texture with one level
// can be: a shader with atomics on a 3D, array or 1D texture didn't compile (Godot 4.8 has 14 such pipelines), and on textures with more levels or in heaps they did
// nothing. Fix: LegacyMetalCompat, item 111, and the Kepler adapter: the shader works out where the texel is in the tiled texture. Checks, for uint and
// int, direct and through an argument buffer: four threads adding to each texel, every operation and what it returns, loops around
// compare-and-exchange also outside the texture, fragment functions, discarded pixels, and views of layers; what a later kernel and the CPU read; all other texels must stay.
// Argument: GPU name (default: NVIDIA). SHOW=1 prints all faults.
#import "repro.h"

typedef struct { const char *name; MTLTextureType type, viewed; NSUInteger width, height, depth, layers, levels, firstLayer, seenLayers; MTLStorageMode storage; BOOL inHeap; } Case;
enum { k1 = MTLTextureType1D, k1A = MTLTextureType1DArray, k2 = MTLTextureType2D, k2A = MTLTextureType2DArray, k3 = MTLTextureType3D, kCube = MTLTextureTypeCube,
       kPrivate = MTLStorageModePrivate, kManaged = MTLStorageModeManaged, kSame = 99 };
static const Case kCases[] = {
    {"3D", k3, kSame, 16, 16, 16, 1, 1, 0, 0, kPrivate, NO}, {"3D", k3, kSame, 65, 33, 21, 1, 1, 0, 0, kPrivate, NO}, {"3D", k3, kSame, 7, 90, 3, 1, 1, 0, 0, kManaged, NO},
    {"3D with levels", k3, kSame, 40, 24, 18, 1, 3, 0, 0, kPrivate, NO}, {"3D", k3, kSame, 128, 64, 32, 1, 1, 0, 0, kPrivate, NO}, {"3D in a heap", k3, kSame, 33, 17, 9, 1, 1, 0, 0, kPrivate, YES},
    {"2D array", k2A, kSame, 33, 70, 1, 5, 1, 0, 0, kPrivate, NO}, {"2D array", k2A, kSame, 130, 20, 1, 3, 1, 0, 0, kManaged, NO}, {"2D array with levels", k2A, kSame, 100, 60, 1, 4, 4, 0, 0, kPrivate, NO},
    {"layers 1 to 3 of a 2D array", k2A, k2A, 48, 40, 1, 6, 1, 1, 3, kPrivate, NO}, {"a layer of a 2D array", k2A, k2, 48, 40, 1, 6, 1, 4, 1, kPrivate, NO},
    {"a layer of a 2D array with levels", k2A, k2, 70, 50, 1, 4, 3, 2, 1, kPrivate, NO}, {"faces of a cube", kCube, k2A, 32, 32, 1, 6, 1, 0, 6, kPrivate, NO},
    {"2D with levels", k2, kSame, 90, 47, 1, 1, 5, 0, 0, kPrivate, NO}, {"2D in a heap", k2, kSame, 61, 35, 1, 1, 1, 0, 0, kPrivate, YES}, {"2D", k2, kSame, 61, 35, 1, 1, 1, 0, 0, kPrivate, NO},
    {"1D", k1, kSame, 300, 1, 1, 1, 1, 0, 0, kPrivate, NO}, {"1D array", k1A, kSame, 77, 1, 1, 4, 1, 0, 0, kPrivate, NO},
};
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "#ifdef THROUGH\nstruct Held { TEXTURE<T, access::read_write> t [[id(0)]]; };\n#define ARGUMENT constant Held &held [[buffer(2)]]\n#define t held.t\n"
    "#else\n#define ARGUMENT TEXTURE<T, access::read_write> t [[texture(0)]]\n#endif\n"
    "kernel void adds(ARGUMENT, uint3 g [[thread_position_in_grid]]) { const uint3 p = uint3(g.xy, g.z / 4); t.atomic_fetch_add(AT, T(1 << (g.z & 3))); }\n"
    "kernel void every(ARGUMENT, device T *old [[buffer(0)]], constant uint3 &size [[buffer(1)]], uint3 p [[thread_position_in_grid]]) {\n"
    "    const uint i = (p.z * size.y + p.y) * size.x + p.x;\n    T was = 0;\n    switch (i % 10) {\n"
    "        case 0: was = t.atomic_fetch_add(AT, T(5)).x; break;\n        case 1: was = t.atomic_fetch_sub(AT, T(3)).x; break;\n"
    "        case 2: was = t.atomic_fetch_min(AT, T(1000)).x; break;\n        case 3: was = t.atomic_fetch_max(AT, T(1000)).x; break;\n"
    "        case 4: was = t.atomic_fetch_and(AT, T(0xff0f)).x; break;\n        case 5: was = t.atomic_fetch_or(AT, T(0x10f0)).x; break;\n"
    "        case 6: was = t.atomic_fetch_xor(AT, T(0x1234)).x; break;\n        case 7: was = t.atomic_exchange(AT, T(i)).x; break;\n"
    "        case 8: { vec<T, 4> seen = t.atomic_load(AT); while (!t.atomic_compare_exchange_weak(AT, &seen, seen + T(9))) {} was = seen.x; break; }\n"
    "        case 9: { const vec<T, 4> seen = t.atomic_load(AT); t.atomic_store(seen + T(2), AT); was = seen.x; break; }\n    }\n    old[i] = was;\n}\n"
    "kernel void outside(ARGUMENT, constant uint3 &size [[buffer(1)]], uint3 g [[thread_position_in_grid]]) {\n"  // (a layer that's too high counts as the last one)
    "    const uint3 p = g + uint3(size.x, 0, 0); t.atomic_fetch_add(AT, T(1)); vec<T, 4> seen = 0; while (!t.atomic_compare_exchange_weak(AT, &seen, seen + T(1))) {} }\n"
    "kernel void reads(TEXTURE<T, access::read> later [[texture(0)]], device T *seen [[buffer(0)]], constant uint3 &size [[buffer(1)]], uint3 p [[thread_position_in_grid]]) {\n"
    "    seen[(p.z * size.y + p.y) * size.x + p.x] = later.read(AT).x; }\n"
    "struct Point { float4 at [[position]]; float size [[point_size]]; uint layer [[flat]]; };\n"
    "vertex Point box(uint i [[vertex_id]], uint layer [[instance_id]]) { return {float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1), 1, layer}; }\n"
    "fragment void gone(Point in [[stage_in]], ARGUMENT) {\n"
    "    const uint3 p = uint3(uint2(in.at.xy), in.layer); discard_fragment(); t.atomic_fetch_add(AT, T(1 + dfdx(in.at.x))); vec<T, 4> seen = t.atomic_load(AT); t.atomic_compare_exchange_weak(AT, &seen, seen + T(1)); }\n"
    "fragment void dots(Point in [[stage_in]], ARGUMENT) { const uint3 p = uint3(uint2(in.at.xy), in.layer); t.atomic_fetch_xor(AT, T(0x55)); }\n";

static uint32_t started(size_t i) { return (uint32_t)i * 2654435761u; }
static uint32_t after(size_t i, uint32_t v, BOOL isSigned) {
    switch (i % 10) {
        case 0: return v + 5;
        case 1: return v - 3;
        case 2: return isSigned ? (uint32_t)MIN((int32_t)v, 1000) : MIN(v, 1000u);
        case 3: return isSigned ? (uint32_t)MAX((int32_t)v, 1000) : MAX(v, 1000u);
        case 4: return v & 0xff0f;
        case 5: return v | 0x10f0;
        case 6: return v ^ 0x1234;
        case 7: return (uint32_t)i;
        case 8: return v + 9;
        default: return v + 2;
    }
}
static void copy(id<MTLBlitCommandEncoder> blit, id<MTLTexture> texture, const Case *c, id<MTLBuffer> buffer, BOOL out) {
    const NSUInteger row = (c->width * 4 + 255) / 256 * 256, slices = c->layers, image = row * c->height;
    const MTLSize size = MTLSizeMake(c->width, c->height, c->depth);
    for (NSUInteger s = 0; s < slices; s++) {
        if (out) [blit copyFromTexture:texture sourceSlice:s sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:size toBuffer:buffer destinationOffset:s * image
             destinationBytesPerRow:row destinationBytesPerImage:image];
        else [blit copyFromBuffer:buffer sourceOffset:s * image sourceBytesPerRow:row sourceBytesPerImage:image sourceSize:size toTexture:texture destinationSlice:s destinationLevel:0
                 destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n105-kepler-tiled-texture-atomics";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no NVIDIA GPU");
    const char *name = dev.name.UTF8String;
    MTLCompileOptions *options = [MTLCompileOptions new];
    if (@available(macOS 14.0, *)) options.languageVersion = MTLLanguageVersion3_1;
    else return SKIP(bug, "texture atomics need macOS 14");
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    int checks = 0, failures = 0;
    NSString *first = nil;
    NSMutableDictionary *built = [NSMutableDictionary dictionary];
    for (size_t k = 0; k < sizeof kCases / sizeof *kCases; k++) for (int way = 0; way < 6; way++) @autoreleasepool {  // way & 1: int; way / 2: direct, through an argument buffer, ushort coordinates
        const Case *c = &kCases[k];
        const BOOL isSigned = way & 1, through = way / 2 == 1, narrow = way / 2 == 2, isView = c->viewed != kSame;
        const MTLTextureType type = isView ? c->viewed : c->type;
        const char *const kKinds[][2] = {[k1] = {"texture1d", "p.x"}, [k1A] = {"texture1d_array", "p.x,p.y"}, [k2] = {"texture2d", "p.xy"}, [k2A] = {"texture2d_array", "p.xy,p.z"}, [k3] = {"texture3d", "p"}};
        NSString *at = @(kKinds[type][1]), *key = [NSString stringWithFormat:@"%lu.%d", (unsigned long)type, way];
        if (narrow) at = @{@"p.x": @"ushort(p.x)", @"p.x,p.y": @"ushort(p.x),ushort(p.y)", @"p.xy": @"ushort2(p.xy)", @"p.xy,p.z": @"ushort2(p.xy),ushort(p.z)", @"p": @"ushort3(p)"}[at];
        NSString *what = [NSString stringWithFormat:@"%s %lux%lux%lu, %s%s%s", c->name, (unsigned long)c->width, (unsigned long)c->height, (unsigned long)MAX(c->depth, c->layers), isSigned ? "int" : "uint",
                                                    through ? " in an argument buffer" : "", narrow ? ", ushort coordinates" : ""];
        NSString *wrong = nil;
        NSError *error = nil;
        checks++;
        NSArray *pipelines = built[key];
        if (!pipelines) {
            NSMutableDictionary *macros = [@{@"T": isSigned ? @"int" : @"uint", @"TEXTURE": @(kKinds[type][0]), @"AT": at} mutableCopy];
            if (through) macros[@"THROUGH"] = @"1";
            options.preprocessorMacros = macros;
            id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:options error:&error];
            if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
            NSMutableArray *made = [NSMutableArray array];
            for (NSString *function in @[@"adds", @"every", @"outside", @"reads"]) {
                id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:function] error:&error];
                if (p) [made addObject:p];
            }
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [library newFunctionWithName:@"box"], d.fragmentFunction = [library newFunctionWithName:@"dots"], d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
            id<MTLRenderPipelineState> dots = [dev newRenderPipelineStateWithDescriptor:d error:&error];
            if (dots) [made addObject:dots];
            d.fragmentFunction = [library newFunctionWithName:@"gone"];
            id<MTLRenderPipelineState> gone = [dev newRenderPipelineStateWithDescriptor:d error:&error];
            if (gone) [made addObject:gone];
            if (through) [made addObject:[[library newFunctionWithName:@"adds"] newArgumentEncoderWithBufferIndex:2]];
            built[key] = pipelines = made.count == (through ? 7 : 6) ? made : @[error.localizedDescription ?: @"no pipeline"];
        }
        if (pipelines.count == 1) wrong = pipelines[0];
        if (!wrong) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor new];
            d.textureType = c->type, d.pixelFormat = isSigned ? MTLPixelFormatR32Sint : MTLPixelFormatR32Uint;
            d.width = c->width, d.height = c->height, d.depth = c->depth, d.mipmapLevelCount = c->levels, d.storageMode = c->storage;
            if (c->type != kCube) d.arrayLength = c->layers;
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
            if (@available(macOS 14.0, *)) d.usage |= MTLTextureUsageShaderAtomic;
            id<MTLHeap> heap = nil;
            if (c->inHeap) {
                const MTLSizeAndAlign need = [dev heapTextureSizeAndAlignWithDescriptor:d];
                MTLHeapDescriptor *h = [MTLHeapDescriptor new];
                h.size = need.size * 2 + 4 * need.align, h.storageMode = c->storage;
                h.hazardTrackingMode = MTLHazardTrackingModeTracked;  // the passes below follow each other
                heap = [dev newHeapWithDescriptor:h];
                (void)[heap newBufferWithLength:4096 options:MTLResourceStorageModePrivate];
            }
            id<MTLTexture> root = heap ? [heap newTextureWithDescriptor:d] : [dev newTextureWithDescriptor:d];
            id<MTLTexture> seen = isView ? [root newTextureViewWithPixelFormat:d.pixelFormat textureType:type levels:NSMakeRange(0, 1) slices:NSMakeRange(c->firstLayer, c->seenLayers)] : root;
            if (!seen) return FAIL(bug, "%s: no texture for %s", name, what.UTF8String);
            const NSUInteger rowWords = (c->width * 4 + 255) / 256 * 64, deep = c->depth * c->layers, seenDeep = isView ? c->seenLayers : deep, begin = isView ? c->firstLayer : 0;
            id<MTLBuffer> in = [dev newBufferWithLength:rowWords * 4 * c->height * deep options:0], out = [dev newBufferWithLength:in.length options:0],
                          old = [dev newBufferWithLength:c->width * c->height * seenDeep * 4 options:0], later = [dev newBufferWithLength:old.length options:0];
            uint32_t *model = in.contents;
            for (NSUInteger i = 0; i < in.length / 4; i++) model[i] = started(i);
            const uint32_t size[4] = {(uint32_t)c->width, (uint32_t)(type == k1A ? seenDeep : c->height), (uint32_t)(type == k1A ? 1 : seenDeep), 0};
            const MTLSize grid = MTLSizeMake(size[0], size[1], size[2]), group = MTLSizeMake(MIN(8, grid.width), MIN(8, grid.height), 1);

            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            copy(blit, root, c, in, NO);
            [blit endEncoding];
            id<MTLBuffer> held = nil;
            if (through) {
                id<MTLArgumentEncoder> encoder = pipelines[6];
                held = [dev newBufferWithLength:encoder.encodedLength options:0];
                [encoder setArgumentBuffer:held offset:0];
                [encoder setTexture:seen atIndex:0];
            }
            id<MTLComputeCommandEncoder> compute = [commands computeCommandEncoder];
            if (through) [compute setBuffer:held offset:0 atIndex:2], [compute useResource:seen usage:MTLResourceUsageRead | MTLResourceUsageWrite];
            else [compute setTexture:seen atIndex:0];
            [compute setBuffer:old offset:0 atIndex:0];
            [compute setBytes:size length:sizeof size atIndex:1];
            [compute setComputePipelineState:pipelines[2]];
            [compute dispatchThreads:MTLSizeMake(20, size[1], size[2]) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
            [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
            if (type != k1A) {  // four threads a texel, by the third coordinate
                [compute setComputePipelineState:pipelines[0]];
                [compute dispatchThreads:MTLSizeMake(grid.width, grid.height, grid.depth * 4) threadsPerThreadgroup:MTLSizeMake(group.width, group.height, 4)];
                [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
            }
            [compute setComputePipelineState:pipelines[1]];
            [compute dispatchThreads:grid threadsPerThreadgroup:group];
            [compute endEncoding];
            const BOOL draws = c->width <= 128 && c->height <= 128 && type != k1 && type != k1A;
            if (draws) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:c->width height:c->height mipmapped:NO];
                td.usage = MTLTextureUsageRenderTarget, td.storageMode = MTLStorageModePrivate;
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:td], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                id<MTLRenderCommandEncoder> render = [commands renderCommandEncoderWithDescriptor:pass];
                [render setRenderPipelineState:pipelines[4]];
                if (through) [render setFragmentBuffer:held offset:0 atIndex:2], [render useResource:seen usage:MTLResourceUsageRead | MTLResourceUsageWrite stages:MTLRenderStageFragment];
                else [render setFragmentTexture:seen atIndex:0];
                [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:size[2]];
                [render setRenderPipelineState:pipelines[5]];
                [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:size[2]];
                [render endEncoding];
            }
            compute = [commands computeCommandEncoder];
            [compute setComputePipelineState:pipelines[3]];
            [compute setTexture:seen atIndex:0];
            [compute setBuffer:later offset:0 atIndex:0];
            [compute setBytes:size length:sizeof size atIndex:1];
            [compute dispatchThreads:grid threadsPerThreadgroup:group];
            [compute endEncoding];
            blit = [commands blitCommandEncoder];
            copy(blit, root, c, out, YES);
            if (c->storage == kManaged) [blit synchronizeResource:root];
            [blit endEncoding];
            if (!reproRun(commands)) return FAIL(bug, "%s: %s: %s", name, what.UTF8String, commands.error.localizedDescription.UTF8String ?: "the commands failed");

            const uint32_t *got = out.contents, *returned = old.contents, *read = later.contents;
            NSMutableData *mine = c->storage == kManaged ? [NSMutableData dataWithLength:out.length] : nil;
            for (NSUInteger s = 0; mine && s < c->layers; s++)
                [root getBytes:(char *)mine.mutableBytes + s * rowWords * 4 * c->height * c->depth bytesPerRow:rowWords * 4 bytesPerImage:rowWords * 4 * c->height
                    fromRegion:MTLRegionMake3D(0, 0, 0, c->width, c->height, c->depth) mipmapLevel:0 slice:s];
            for (NSUInteger z = 0; z < deep && !wrong; z++) for (NSUInteger y = 0; y < c->height && !wrong; y++) for (NSUInteger x = 0; x < c->width && !wrong; x++) {
                const NSUInteger at0 = (z * c->height + y) * rowWords + x;
                uint32_t want = started(at0);
                if (z >= begin && z < begin + seenDeep) {
                    const size_t i = ((z - begin) * c->height + y) * c->width + x;
                    if (type != k1A) want += 15;
                    if (returned[i] != want) wrong = [NSString stringWithFormat:@"operation %lu on texel (%lu, %lu, %lu) returned %x, not %x", (unsigned long)(i % 10), (unsigned long)x, (unsigned long)y, (unsigned long)z, returned[i], want];
                    want = after(i, want, isSigned) ^ (draws ? 0x55 : 0);
                    if (!wrong && read[i] != want) wrong = [NSString stringWithFormat:@"a later kernel reads %x from texel (%lu, %lu, %lu), not %x", read[i], (unsigned long)x, (unsigned long)y, (unsigned long)z, want];
                }
                if (!wrong && mine && ((const uint32_t *)mine.bytes)[at0] != want)
                    wrong = [NSString stringWithFormat:@"the CPU gets %x from texel (%lu, %lu, %lu), not %x", ((const uint32_t *)mine.bytes)[at0], (unsigned long)x, (unsigned long)y, (unsigned long)z, want];
                if (!wrong && got[at0] != want) wrong = [NSString stringWithFormat:@"texel (%lu, %lu, %lu) is %x, not %x", (unsigned long)x, (unsigned long)y, (unsigned long)z, got[at0], want];
            }
        }
        if (!wrong) continue;
        wrong = [NSString stringWithFormat:@"%@: %@", what, wrong];
        if (getenv("SHOW")) printf("%s\n", wrong.UTF8String);
        if (!failures++) first = wrong;
    }
    if (failures) return FAIL(bug, "%s: %d of %d wrong, first %s", name, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d kinds of textures with every texture atomic", name, checks);
}}
