// patchfuzz: random series of tessellated draws, compared with what Metal's rules say. Each patch of each instance covers one cell of a grid, whatever its
// factors, with its own ids, what it fetches by control point, patch and instance, and the place within the patch. Covers triangles and quads, all partition
// modes, windings, factor step functions and scales, patches with a factor of 0 (which draw nothing), up to 32 control points, their indexes, patch indexes,
// indirect draws and ordinary draws in between. The pattern within a patch isn't checked.
// patchfuzz <first seed> <last seed> [GPU name]; SHOW=1 prints each draw. Exit code: 0 all right, 1 something wrong.
#import "../repro.h"

enum { kCell = 16, kCells = 8, kSide = kCell * kCells, kGrid = kCells * kCells, kMostPoints = 32, kMostPatches = 24, kMostInstances = 4, kMostDraws = 6, kNumbers = 4096 };
typedef enum { kConstantFactors, kPerPatchFactors, kPerInstanceFactors, kPerPatchAndInstanceFactors } FactorStep;
typedef struct {
    BOOL isPlain, isQuad, isIndirect, hasIndexes, longIndexes, hasPatchIndexes, scales, isCounterclockwise;
    uint32_t points, start, count, baseInstance, instances, firstCell, indexOffset, patchIndexOffset;
    MTLTessellationPartitionMode partition;
    FactorStep step;
    uint32_t mostFactor;
    float scale;
} Draw;
typedef struct { uint32_t firstCell, start, baseInstance, instances; } Uniforms;
typedef struct { uint32_t ids[4]; const Draw *owner; } Cell;  // owner: the last draw there, or NULL

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static uint32_t randomState;
static BOOL showsDraws;
static id<MTLBuffer> pointNumbers, patchNumbers, instanceNumbers;

static uint32_t below(uint32_t n) { randomState = randomState * 1664525u + 1013904223u; return (randomState >> 8) % n; }
static BOOL chance(uint32_t percent) { return below(100) < percent; }
static uint32_t scrambled(uint32_t i, uint32_t salt) { return (i * 2654435761u ^ salt * 40503u) >> 7; }
static uint32_t pointWeight(uint32_t i) { return 2 * i + 1; }

static Draw someDraw(void) {
    Draw d = {.isPlain = chance(12), .isQuad = chance(50), .isIndirect = chance(35), .hasIndexes = chance(40), .longIndexes = chance(50), .hasPatchIndexes = chance(30), .scales = chance(30),
              .isCounterclockwise = chance(50), .count = 1 + below(kMostPatches), .instances = 1 + below(kMostInstances), .start = chance(50) ? below(20) : 0, .baseInstance = chance(50) ? below(9) : 0,
              .firstCell = below(kGrid), .indexOffset = below(3) * 4, .patchIndexOffset = below(3) * 4};
    d.points = chance(50) ? (d.isQuad ? 4 : 3) : 1 + below(kMostPoints);
    d.partition = (MTLTessellationPartitionMode)below(4), d.step = (FactorStep)below(4), d.mostFactor = 1u << below(5), d.scale = (1 + below(8)) / 4.0f;
    if (d.isPlain) d.isQuad = YES, d.hasPatchIndexes = NO;
    return d;
}
static NSString *described(const Draw *d) {
    static const char *const kPartitions[] = {"pow2", "integer", "odd", "even"}, *const kSteps[] = {"constant", "per patch", "per instance", "per patch and instance"};
    if (d->isPlain) return [NSString stringWithFormat:@"plain%s%s, %u quads from %u, %u instances from %u, cell %u", d->hasIndexes ? " indexed" : "", d->isIndirect ? " indirect" : "", d->count, d->start, d->instances,
                                                      d->baseInstance, d->firstCell];
    return [NSString stringWithFormat:@"%s of %u points%s%s%s, %u from %u, %u instances from %u, cell %u, %s, factors %s up to %u%s, %s", d->isQuad ? "quads" : "triangles", d->points,
                                      !d->hasIndexes ? "" : d->longIndexes ? " 32-bit indexes" : " 16-bit indexes", d->hasPatchIndexes ? " patch indexes" : "", d->isIndirect ? " indirect" : "", d->count, d->start, d->instances,
                                      d->baseInstance, d->firstCell, kPartitions[d->partition], kSteps[d->step], d->mostFactor, d->scales ? [NSString stringWithFormat:@" times %g", d->scale].UTF8String : "",
                                      d->isCounterclockwise ? "counterclockwise" : "clockwise"];
}

static id<MTLRenderPipelineState> pipelineFor(const Draw *d) {
    NSMutableString *s = [@"#include <metal_stdlib>\nusing namespace metal;\nstruct Uniforms { uint firstCell, start, baseInstance, instances; };\n"
        "struct Out { float4 position [[position]]; float2 place; uint4 ids [[flat]]; };\n"
        "static float4 inCell(uint cell, float2 at) { cell %= 64; at = (float2(cell % 8, cell / 8) + at) / 4 - 1; return float4(at.x, -at.y, 0.5, 1); }\n" mutableCopy];
    [s appendString:d->isPlain ? @"struct In { uint point [[attribute(0)]]; uint instance [[attribute(2)]]; };\n"
        "vertex Out draw(In in [[stage_in]], uint id [[vertex_id]], uint instance [[instance_id]], constant Uniforms &u [[buffer(3)]]) {\n"
        "    const uint corner = id % 6, quad = id / 6;\n    const float2 at = corner == 0 ? float2(0) : corner == 1 || corner == 3 ? float2(1, 0) : corner == 2 || corner == 5 ? float2(0, 1) : float2(1);\n"
        "    return {inCell(u.firstCell + (quad - u.start) * u.instances + instance - u.baseInstance, at), at, uint4(quad, instance, 0, in.instance)};\n}\n"
      : @"struct Point { uint number [[attribute(0)]]; };\nstruct PerPatch { uint number [[attribute(1)]]; };\nstruct PerInstance { uint number [[attribute(2)]]; };\n"];
    if (!d->isPlain) {
        [s appendFormat:@"struct Patch { patch_control_point<Point> points; PerPatch patch; PerInstance instance; };\n[[patch(%s, %u)]] vertex Out draw(Patch in [[stage_in]], %s uv [[position_in_patch]], uint patch [[patch_id]], "
                         "uint instance [[instance_id]], constant Uniforms &u [[buffer(3)]], device const uint *orders [[buffer(4)]]) {\n    uint points = 0;\n", d->isQuad ? "quad" : "triangle", d->points, d->isQuad ? "float2" : "float3"];
        for (uint32_t i = 0; i < d->points; i++) [s appendFormat:@"    points += in.points[%u].number * %u;\n", i, pointWeight(i)];
        [s appendFormat:@"    const float2 at = %s;\n    return {inCell(u.firstCell + orders[patch] * u.instances + instance - u.baseInstance, at), at, uint4(patch, instance, points, in.patch.number + in.instance.number * 3)};\n}\n",
                        d->isQuad ? "uv" : "uv.y * float2(1, 0) + uv.z * float2(0, 1)"];
    }
    [s appendString:@"struct Colors { uint4 ids [[color(0)]]; float4 place [[color(1)]]; };\nfragment Colors show(Out in [[stage_in]], bool isFront [[front_facing]]) { return {in.ids, float4(in.place, isFront, 1)}; }\n"];
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:s options:nil error:&error];
    if (!library) { printf("%s\n%s\n", s.UTF8String, error.localizedDescription.UTF8String); exit(2); }
    MTLVertexDescriptor *v = [MTLVertexDescriptor new];
    for (int i = 0; i < 3; i++) {
        if (i == 1 && d->isPlain) continue;
        v.attributes[i].format = MTLVertexFormatUInt, v.attributes[i].bufferIndex = i, v.layouts[i].stride = 4;
        v.layouts[i].stepFunction = i == 2 ? MTLVertexStepFunctionPerInstance : i == 1 ? MTLVertexStepFunctionPerPatch : d->isPlain ? MTLVertexStepFunctionPerVertex : MTLVertexStepFunctionPerPatchControlPoint;
    }
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexDescriptor = v;
    p.vertexFunction = [library newFunctionWithName:@"draw"], p.fragmentFunction = [library newFunctionWithName:@"show"];
    p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Uint, p.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA32Float;
    if (!d->isPlain) {
        static const MTLTessellationFactorStepFunction kSteps[] = {MTLTessellationFactorStepFunctionConstant, MTLTessellationFactorStepFunctionPerPatch, MTLTessellationFactorStepFunctionPerInstance,
                                                                   MTLTessellationFactorStepFunctionPerPatchAndPerInstance};
        p.tessellationPartitionMode = d->partition, p.tessellationFactorStepFunction = kSteps[d->step], p.maxTessellationFactor = 16, p.tessellationFactorScaleEnabled = d->scales;
        p.tessellationOutputWindingOrder = d->isCounterclockwise ? MTLWindingCounterClockwise : MTLWindingClockwise;
        p.tessellationControlPointIndexType = !d->hasIndexes ? MTLTessellationControlPointIndexTypeNone : d->longIndexes ? MTLTessellationControlPointIndexTypeUInt32 : MTLTessellationControlPointIndexTypeUInt16;
    }
    id<MTLRenderPipelineState> state = [device newRenderPipelineStateWithDescriptor:p error:&error];
    if (!state) printf("%s\n", error.localizedDescription.UTF8String), exit(2);
    return state;
}
static id<MTLBuffer> numbers(uint32_t salt) {
    id<MTLBuffer> buffer = [device newBufferWithLength:kNumbers * 4 options:MTLResourceStorageModeShared];
    for (uint32_t i = 0; i < kNumbers; i++) ((uint32_t *)buffer.contents)[i] = scrambled(i, salt);
    return buffer;
}
static id<MTLBuffer> empty(NSUInteger length) { return [device newBufferWithLength:length options:MTLResourceStorageModeShared]; }

static void encodePatches(id<MTLRenderCommandEncoder> encoder, const Draw *d, Cell *cells) {
    enum { kPatches = 64 };  // more than a draw can name
    id<MTLBuffer> patchIndexes = d->hasPatchIndexes ? empty(d->patchIndexOffset + kPatches * 4) : nil, orders = empty(kPatches * 4);
    uint32_t patches[kPatches];
    for (uint32_t i = 0; i < kPatches; i++) patches[i] = i;
    for (uint32_t i = kPatches - 1; d->hasPatchIndexes && i; i--) { const uint32_t other = below(i + 1), kept = patches[i]; patches[i] = patches[other], patches[other] = kept; }
    if (patchIndexes) memcpy((char *)patchIndexes.contents + d->patchIndexOffset, patches, sizeof patches);
    for (uint32_t i = 0; i < d->count; i++) ((uint32_t *)orders.contents)[patches[d->start + i]] = i;
    id<MTLBuffer> indexes = d->hasIndexes ? empty(d->indexOffset + kPatches * d->points * 4) : nil;
    uint32_t *named = calloc(kPatches * d->points, 4);
    for (uint32_t i = 0; i < kPatches * d->points; i++) {
        named[i] = d->hasIndexes ? below(kNumbers) : i;
        char *at = d->hasIndexes ? (char *)indexes.contents + d->indexOffset : NULL;
        if (at && d->longIndexes) ((uint32_t *)at)[i] = named[i];
        else if (at) ((uint16_t *)at)[i] = (uint16_t)named[i];
    }
    const NSUInteger halves = d->isQuad ? 6 : 4, instanceStride = d->step >= kPerInstanceFactors ? kPatches * halves * 2 : 0;
    id<MTLBuffer> factors = empty(kPatches * halves * 2 * 16);
    uint8_t culled[16][kPatches] = {{0}};  // of the factors' places
    for (uint32_t i = 0; i < 16; i++) for (uint32_t k = 0; k < kPatches; k++) {
        __fp16 *f = (__fp16 *)factors.contents + (i * kPatches + k) * halves;
        for (NSUInteger j = 0; j < halves; j++) f[j] = (__fp16)((1 + below(d->mostFactor * 4)) / 4.0);
        const NSUInteger edges = d->isQuad ? 4 : 3;
        if (chance(10)) f[below((uint32_t)edges)] = 0, culled[i][k] = 1;
    }
    for (uint32_t k = 0; k < d->instances; k++) for (uint32_t i = 0; i < d->count; i++) {
        const uint32_t patch = patches[d->start + i], instance = d->baseInstance + k;
        // factors go by a patch's place in the draw, also with patch indexes
        const uint32_t factorPatch = d->step == kPerPatchFactors || d->step == kPerPatchAndInstanceFactors ? d->start + i : 0, factorInstance = d->step >= kPerInstanceFactors ? instance : 0;
        if (culled[factorInstance][factorPatch]) continue;
        uint32_t points = 0;
        for (uint32_t p = 0; p < d->points; p++) points += scrambled(named[patch * d->points + p], 1) * pointWeight(p);
        cells[(d->firstCell + i * d->instances + k) % kGrid] = (Cell){{patch, instance, points, scrambled(patch, 2) + scrambled(instance, 3) * 3}, d};
    }
    free(named);
    [encoder setVertexBuffer:orders offset:0 atIndex:4];
    [encoder setTessellationFactorBuffer:factors offset:0 instanceStride:instanceStride];
    [encoder setTessellationFactorScale:d->scales ? d->scale : 1];
    const MTLDrawPatchIndirectArguments arguments = {d->count, d->instances, d->start, d->baseInstance};
    id<MTLBuffer> indirect = d->isIndirect ? [device newBufferWithBytes:&arguments length:sizeof arguments options:MTLResourceStorageModeShared] : nil;
    if (indirect && indexes) [encoder drawIndexedPatches:d->points patchIndexBuffer:patchIndexes patchIndexBufferOffset:d->patchIndexOffset controlPointIndexBuffer:indexes controlPointIndexBufferOffset:d->indexOffset
                                          indirectBuffer:indirect indirectBufferOffset:0];
    else if (indirect) [encoder drawPatches:d->points patchIndexBuffer:patchIndexes patchIndexBufferOffset:d->patchIndexOffset indirectBuffer:indirect indirectBufferOffset:0];
    else if (indexes) [encoder drawIndexedPatches:d->points patchStart:d->start patchCount:d->count patchIndexBuffer:patchIndexes patchIndexBufferOffset:d->patchIndexOffset controlPointIndexBuffer:indexes
                                controlPointIndexBufferOffset:d->indexOffset instanceCount:d->instances baseInstance:d->baseInstance];
    else [encoder drawPatches:d->points patchStart:d->start patchCount:d->count patchIndexBuffer:patchIndexes patchIndexBufferOffset:d->patchIndexOffset instanceCount:d->instances baseInstance:d->baseInstance];
}
static void encodePlain(id<MTLRenderCommandEncoder> encoder, const Draw *d, Cell *cells) {
    for (uint32_t k = 0; k < d->instances; k++) for (uint32_t i = 0; i < d->count; i++)
        cells[(d->firstCell + i * d->instances + k) % kGrid] = (Cell){{d->start + i, d->baseInstance + k, 0, scrambled(d->baseInstance + k, 3)}, d};
    const MTLPrimitiveType triangles = MTLPrimitiveTypeTriangle;
    const MTLDrawPrimitivesIndirectArguments plain = {d->count * 6, d->instances, d->start * 6, d->baseInstance};
    const MTLDrawIndexedPrimitivesIndirectArguments indexed = {d->count * 6, d->instances, 0, (int32_t)d->start * 6, d->baseInstance};
    id<MTLBuffer> indexes = empty(d->count * 6 * 4);
    for (uint32_t i = 0; i < d->count * 6; i++) ((uint32_t *)indexes.contents)[i] = i;
    id<MTLBuffer> indirect = [device newBufferWithBytes:d->hasIndexes ? (const void *)&indexed : (const void *)&plain length:d->hasIndexes ? sizeof indexed : sizeof plain options:MTLResourceStorageModeShared];
    if (d->isIndirect && d->hasIndexes) [encoder drawIndexedPrimitives:triangles indexType:MTLIndexTypeUInt32 indexBuffer:indexes indexBufferOffset:0 indirectBuffer:indirect indirectBufferOffset:0];
    else if (d->isIndirect) [encoder drawPrimitives:triangles indirectBuffer:indirect indirectBufferOffset:0];
    else if (d->hasIndexes) [encoder drawIndexedPrimitives:triangles indexCount:d->count * 6 indexType:MTLIndexTypeUInt32 indexBuffer:indexes indexBufferOffset:0 instanceCount:d->instances baseVertex:d->start * 6
                                              baseInstance:d->baseInstance];
    else [encoder drawPrimitives:triangles vertexStart:d->start * 6 vertexCount:d->count * 6 instanceCount:d->instances baseInstance:d->baseInstance];
}
static id<MTLTexture> target(MTLPixelFormat format) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kSide height:kSide mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}
static NSString *whatIsWrong(const uint32_t (*ids)[4], const float (*places)[4], const Draw *draws, const Cell *cells) {
    uint32_t wrong = 0;
    NSString *first = nil;
    for (uint32_t i = 0; i < kSide * kSide; i++) {
        const uint32_t x = i % kSide, y = i / kSide, cell = y / kCell * kCells + x / kCell;
        const float u = (x % kCell + 0.5f) / kCell, v = (y % kCell + 0.5f) / kCell;
        const Cell *c = &cells[cell];
        const Draw *d = c->owner;
        if (d && !d->isQuad && u + v >= 1) continue;  // behind a triangle's long side may be an older draw
        const BOOL hasIds = !memcmp(ids[i], c->ids, sizeof c->ids), hasPlace = !d || (fabsf(places[i][0] - u) < 0.002f && fabsf(places[i][1] - v) < 0.002f);
        // with u to the right and v up, as in the winding's definition; here v goes down
        const BOOL hasSide = !d || d->isPlain || places[i][2] == d->isCounterclockwise;
        if (hasIds && hasPlace && hasSide) continue;
        if (!wrong++) first = [NSString stringWithFormat:@"at %u,%u (cell %u, %@): %u %u %u %u at %g,%g side %g, not %u %u %u %u at %g,%g", x, y, cell, d ? [NSString stringWithFormat:@"draw %td", d - draws] : @"nothing", ids[i][0],
                                                         ids[i][1], ids[i][2], ids[i][3], places[i][0], places[i][1], places[i][2], c->ids[0], c->ids[1], c->ids[2], c->ids[3], u, v];
    }
    return wrong ? [NSString stringWithFormat:@"%u of %u wrong, first %@", wrong, kSide * kSide, first] : nil;
}

static BOOL run(uint32_t seed) {
    randomState = seed * 7919 + 1;
    const uint32_t drawCount = 1 + below(kMostDraws);
    Draw draws[kMostDraws];
    Cell cells[kGrid] = {{{0}}};
    id<MTLTexture> ids = target(MTLPixelFormatRGBA32Uint), places = target(MTLPixelFormatRGBA32Float);
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = ids, pass.colorAttachments[1].texture = places;
    for (int i = 0; i < 2; i++) pass.colorAttachments[i].loadAction = MTLLoadActionClear, pass.colorAttachments[i].storeAction = MTLStoreActionStore, pass.colorAttachments[i].clearColor = MTLClearColorMake(0, 0, 0, 0);
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    for (uint32_t i = 0; i < drawCount; i++) {
        draws[i] = someDraw();
        const Draw *d = &draws[i];
        if (showsDraws) printf("  draw %u: %s\n", i, described(d).UTF8String);
        const Uniforms uniforms = {d->firstCell, d->start, d->baseInstance, d->instances};
        [encoder setRenderPipelineState:pipelineFor(d)];
        [encoder setVertexBuffer:pointNumbers offset:0 atIndex:0];
        [encoder setVertexBuffer:patchNumbers offset:0 atIndex:1];
        [encoder setVertexBuffer:instanceNumbers offset:0 atIndex:2];
        [encoder setVertexBytes:&uniforms length:sizeof uniforms atIndex:3];
        d->isPlain ? encodePlain(encoder, d, cells) : encodePatches(encoder, d, cells);
    }
    [encoder endEncoding];
    id<MTLBuffer> foundIds = empty(kSide * kSide * 16), foundPlaces = empty(kSide * kSide * 16);
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (int i = 0; i < 2; i++) [blit copyFromTexture:i ? places : ids sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1) toBuffer:i ? foundPlaces : foundIds
                                    destinationOffset:0 destinationBytesPerRow:kSide * 16 destinationBytesPerImage:kSide * kSide * 16];
    [blit endEncoding];
    if (!reproRun(commands)) { printf("%u: the GPU failed: %s\n", seed, commands.error.localizedDescription.UTF8String); exit(1); }
    NSString *wrong = whatIsWrong(foundIds.contents, foundPlaces.contents, draws, cells);
    printf("%u: %s\n", seed, wrong ? wrong.UTF8String : "right");
    return !wrong;
}

int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 3) return fprintf(stderr, "usage: patchfuzz <first seed> <last seed> [GPU name]\n"), 2;
    device = reproDevice(argc - 2, argv + 2, "Intel");
    if (!device) return fprintf(stderr, "no such GPU\n"), 77;
    setvbuf(stdout, NULL, _IOLBF, 0);  // a crash of the compiler ends the process
    showsDraws = getenv("SHOW") != NULL;
    queue = [device newCommandQueue];
    pointNumbers = numbers(1), patchNumbers = numbers(2), instanceNumbers = numbers(3);
    BOOL allRight = YES;
    for (uint32_t seed = (uint32_t)atoi(argv[1]); seed <= (uint32_t)atoi(argv[2]); seed++) @autoreleasepool { allRight &= run(seed); }
    return !allRight;
} }
