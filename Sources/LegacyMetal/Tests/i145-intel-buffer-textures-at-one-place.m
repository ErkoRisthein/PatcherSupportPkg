// Intel's compiler gives up on a vertex function that reads two buffer textures of an array at the same place if the array's index names them: `t[pick].read(at)` and
// `t[pick + 1].read(at)`, or one of them a texture of its own ("Compilation failed"). Fixed elements get such an index too where a variable picks another one; the plugin then used to join their two loads,
// which compiled and read 0 (i135). At two different places, in kernels and in fragment functions it always worked. With a buffer texture as the function's first texture
// it gave up on arrays of 2D textures, too: a loop over the elements at one place, next to one that each vertex picks.
#import "repro.h"

enum { kFew = 3, kMost = 4, kSingle = 1, kWidth = 64, kSide = 8, kFirstSquare = 10, kVertices = 64, kPick = 1, kValue = 1000 };
typedef uint32_t (*Expected)(uint32_t i);
typedef struct { const char *name; uint32_t elements; const char *body; Expected expected; } Way;
static uint32_t texel(uint32_t element, uint32_t x) { return kValue * (element + 1) + x % kWidth; }
static uint32_t few(uint32_t element, uint32_t x) { return texel(element % kFew, x); }
static uint32_t most(uint32_t element, uint32_t x) { return texel(element % kMost, x); }
static uint32_t constants(uint32_t i) { return few(kPick, i) * 7 + few(kPick + 1, i); }
static uint32_t threeConstants(uint32_t i) { return (few(kPick, i) * 7 + few(kPick + 1, i)) * 7 + few(kPick + 2, i); }
static uint32_t fixedAfterPicked(uint32_t i) { return (few(i, i) * 7 + few(0, i)) * 7 + few(1, i); }
static uint32_t fixedBeforePicked(uint32_t i) { return (few(0, i) * 7 + few(1, i)) * 7 + few(i, i); }
static uint32_t loop(uint32_t i) { return ((few(i, i) * 7 + few(0, i)) * 7 + few(1, i)) * 7 + few(2, i); }
static uint32_t fixedAndSingle(uint32_t i) { return (most(2, i + 3) * 7 + texel(kSingle, i + 3)) * 7 + most(i >> 1, i + 9); }
static uint32_t singleAndFixed(uint32_t i) { return (texel(kSingle, i + 3) * 7 + most(2, i + 3)) * 7 + most(i >> 1, i + 9); }
static uint32_t sizeOfPicked(uint32_t i) { return (most(2, i) * 7 + texel(kSingle, i)) * 7 + kWidth; }
static uint32_t squares(uint32_t i) { return ((few(0, i) * 7 + few(1, i)) * 7 + few(2, i)) * 7 + few(i, i + 4); }
static uint32_t constantSquare(uint32_t i) { return ((few(0, i) * 7 + few(1, i)) * 7 + few(2, i)) * 7 + few(kPick, i); }
static uint32_t besideLoop(uint32_t i) {
    uint32_t r = texel(kSingle, i + 2) * 7 + most(kPick, i + 2);
    for (int n = 0; n < 3; n++) r = r * 7 + texel(kSingle, i + 4);
    return r * 7 + most(i >> 1, i + 2);
}
static uint32_t twoPlaces(uint32_t i) { return (few(i, i) * 7 + few(0, i)) * 7 + few(1, i ^ 1); }
static const Way kWays[] = {
    {"two that a constant picks", kFew, "r = READ(pick, i) * 7 + READ(pick + 1, i);", constants},
    {"three that a constant picks", kFew, "r = (READ(pick, i) * 7 + READ(pick + 1, i)) * 7 + READ(pick + 2, i);", threeConstants},
    {"two fixed ones after a picked one", kFew, "r = (READ(i, i) * 7 + READ(0, i)) * 7 + READ(1, i);", fixedAfterPicked},
    {"two fixed ones before a picked one", kFew, "r = (READ(0, i) * 7 + READ(1, i)) * 7 + READ(i, i);", fixedBeforePicked},
    {"fixed ones in a loop", kFew, "r = READ(i, i); for (uint n = 0; n < 3; n++) r = r * 7 + READ(n, i);", loop},
    {"a fixed one and a single one", kMost, "r = (READ(2, i + 3) * 7 + ALONE(i + 3)) * 7 + READ(i >> 1, i + 9);", fixedAndSingle},
    {"a single one and a fixed one", kMost, "r = (ALONE(i + 3) * 7 + READ(2, i + 3)) * 7 + READ(i >> 1, i + 9);", singleAndFixed},
    {"both, and the size of a picked one", kMost, "r = (READ(2, i) * 7 + ALONE(i)) * 7 + t[(i >> 1) % 4].get_width();", sizeOfPicked},
    {"a loop over 2D textures", kFew, "r = 0; for (uint n = 0; n < 3; n++) r = r * 7 + SQUARE(n, i); r = r * 7 + SQUARE(i, i + 4);", squares},
    {"a loop over 2D textures and a constant", kFew, "r = 0; for (uint n = 0; n < 3; n++) r = r * 7 + SQUARE(n, i); r = r * 7 + SQUARE(pick, i);", constantSquare},
    {"one place worked out twice", kMost, "r = ALONE(i + 2) * 7 + apart(t, pick, i + 2); for (uint n = 0; n < 3; n++) r = r * 7 + ALONE(i + 4); r = r * 7 + READ(i >> 1, i + 2);", besideLoop},
    {"two places", kFew, "r = (READ(i, i) * 7 + READ(0, i)) * 7 + READ(1, i ^ 1);", twoPlaces},
};
static const char *const kTypes[] = {"uint", "float"};
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "#define READ(E, X) uint(t[(E) %% %u].read(uint((X) %% 64)).x)\n#define ALONE(X) uint(u.read(uint((X) %% 64)).x)\n"
    "#define SQUARE(E, X) uint(squares[(E) %% 3].read(uint2((X) %% 8, (X) / 8 %% 8)).x)\n"
    "#define ARGUMENTS texture_buffer<%s> u [[texture(9)]], array<texture_buffer<%s>, %u> t [[texture(4)]], array<texture2d<%s>, 3> squares [[texture(10)]], constant uint &pick [[buffer(1)]]\n"
    "__attribute__((noinline)) static uint apart(thread const array<texture_buffer<%s>, %u> &t, uint e, uint x) { return READ(e, x); }\n"
    "struct Out { float4 p [[position]]; float size [[point_size]]; };\nstruct Corner { float4 p [[attribute(0)]]; };\nstruct Patch { patch_control_point<Corner> corners; };\n"
    "vertex Out run(uint i [[vertex_id]], ARGUMENTS, device uint *out [[buffer(0)]]) { uint r; %s out[i] = r; return {float4(0, 0, 0, 1), 1}; }\n"
    "[[patch(triangle, 3)]] vertex float4 tessellated(Patch patch [[stage_in]], uint i [[patch_id]], ARGUMENTS) { uint r; %s return patch.corners[0].p * r; }\n"
    "fragment float4 white() { return 1; }\n";

static id<MTLTexture> bufferTexture(id<MTLDevice> device, uint32_t element, BOOL isFloat) {
    id<MTLBuffer> buffer = [device newBufferWithLength:kWidth * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    for (uint32_t x = 0; x < kWidth; x++) {
        if (isFloat) ((float *)buffer.contents)[x] = texel(element, x);
        else ((uint32_t *)buffer.contents)[x] = texel(element, x);
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:isFloat ? MTLPixelFormatR32Float : MTLPixelFormatR32Uint width:kWidth
                                                                           resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
    return [buffer newTextureWithDescriptor:d offset:0 bytesPerRow:kWidth * sizeof(uint32_t)];
}
static id<MTLTexture> squareTexture(id<MTLDevice> device, uint32_t element, BOOL isFloat) {  // the same numbers, in rows
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:isFloat ? MTLPixelFormatR32Float : MTLPixelFormatR32Uint width:kSide height:kSide mipmapped:NO];
    d.storageMode = MTLStorageModeManaged, d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    [texture replaceRegion:MTLRegionMake2D(0, 0, kSide, kSide) mipmapLevel:0 withBytes:bufferTexture(device, element, isFloat).buffer.contents bytesPerRow:kSide * sizeof(uint32_t)];
    return texture;
}
static id<MTLRenderPipelineState> pipelineOf(id<MTLLibrary> library, NSString *vertexName, NSError **error) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:vertexName], d.fragmentFunction = [library newFunctionWithName:@"white"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if ([vertexName isEqual:@"tessellated"]) {
        MTLVertexDescriptor *v = [MTLVertexDescriptor new];
        v.attributes[0].format = MTLVertexFormatFloat4, v.attributes[0].bufferIndex = 2, v.layouts[2].stride = 16;
        v.layouts[2].stepFunction = MTLVertexStepFunctionPerPatchControlPoint, d.vertexDescriptor = v;
    }
    return [library.device newRenderPipelineStateWithDescriptor:d error:error];
}
static void draw(id<MTLCommandQueue> queue, id<MTLRenderPipelineState> pipeline, BOOL isFloat, id<MTLBuffer> out) {
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];
    t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [queue.device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:pipeline];
    for (uint32_t k = 0; k < kMost; k++) [e setVertexTexture:bufferTexture(queue.device, k, isFloat) atIndex:4 + k];
    for (uint32_t k = 0; k < kFew; k++) [e setVertexTexture:squareTexture(queue.device, k, isFloat) atIndex:kFirstSquare + k];
    [e setVertexTexture:bufferTexture(queue.device, kSingle, isFloat) atIndex:9];
    const uint32_t pick = kPick;
    [e setVertexBuffer:out offset:0 atIndex:0], [e setVertexBytes:&pick length:sizeof pick atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kVertices];
    [e endEncoding];
    reproRun(commands);
}
static NSString *faultOf(id<MTLCommandQueue> queue, Way way, const char *type) {
    NSError *error = nil;
    NSString *source = [reproUniqueComment() stringByAppendingFormat:kSource, way.elements, type, type, way.elements, type, type, way.elements, way.body, way.body];
    id<MTLLibrary> library = [queue.device newLibraryWithSource:source options:nil error:&error];
    if (!library) return error.localizedDescription;
    id<MTLRenderPipelineState> pipeline = pipelineOf(library, @"run", &error);
    if (!pipeline) return [NSString stringWithFormat:@"doesn't build: %@", error.localizedDescription];
    if (!pipelineOf(library, @"tessellated", &error)) return [NSString stringWithFormat:@"doesn't build with tessellation: %@", error.localizedDescription];
    id<MTLBuffer> out = [queue.device newBufferWithLength:kVertices * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    draw(queue, pipeline, !strcmp(type, "float"), out);
    const uint32_t *values = out.contents;
    for (uint32_t i = 0; i < kVertices; i++)
        if (values[i] != way.expected(i)) return [NSString stringWithFormat:@"vertex %u: %u, not %u", i, values[i], way.expected(i)];
    return nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i145-intel-buffer-textures-at-one-place";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        const int ways = sizeof kWays / sizeof *kWays, types = sizeof kTypes / sizeof *kTypes;
        for (int k = 0; k < ways * types; k++) {
            NSString *fault = faultOf(queue, kWays[k / types], kTypes[k % types]);
            if (fault) [faults addObject:[NSString stringWithFormat:@"%s (%s): %@", kWays[k / types].name, kTypes[k % types], fault]];
        }
        if (getenv("SHOW")) for (NSString *fault in faults) printf("%s\n", fault.UTF8String);
        if (faults.count) return FAIL(bug, "%s: %lu of %d shaders wrong, %s", device.name.UTF8String, (unsigned long)faults.count, ways * types, faults[0].UTF8String);
        return PASS(bug, "%s: %d vertex functions read the right textures", device.name.UTF8String, ways * types);
    }
}
