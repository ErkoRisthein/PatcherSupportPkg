// A choice between a texture of an array and one that is an argument of its own (`c ? t[i] : u`), or between those of two arrays, ended Intel's compiler service.
// On AMD what was read from or written to u got lost. On plain rc.6 too.
// Checks every form in kernels, vertex and fragment functions: an element that a variable picks and a fixed one, on either side of the choice, two arrays, textures
// that change places in a loop, reads, samples and size queries. Argument: GPU name (default: Intel).
#import "repro.h"

enum { kThreads = 96, kListA = 2, kListB = 3, kSingle = kListA + kListB, kSingles = 3, kTextures = kSingle + kSingles };
// Thread or vertex or pixel n picks: c is the condition, i and j the elements
static BOOL conditionOf(unsigned n) { return n >> 2 & 1; }
static float valueOf(unsigned texture) { return 100 * (texture + 1); }
static float widthOf(unsigned texture) { return 4 + texture; }
typedef float (^Expected)(BOOL c, unsigned a, unsigned b);  // a, b: the numbers of the picked textures of both arrays
typedef struct { const char *name, *body; Expected expected; } Way;

static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\nconstexpr sampler nearest(coord::normalized, filter::nearest);\n"
    "static float picked(array<texture2d<float>, 2> t, array<texture2d<float>, 3> s, texture2d<float> u, texture2d<float> v, texture2d<float> w, uint n, constant uint &one) {\n"
    "    const bool c = n >> 2 & 1; const uint i = n * one %% 2, j = n * one %% 3; const uint2 at = uint2(n %% 4, n %% 3);\n    %s }\n"
    "#define ARGUMENTS array<texture2d<float>, 2> t [[texture(0)]], array<texture2d<float>, 3> s [[texture(2)]], texture2d<float> u [[texture(5)]], texture2d<float> v [[texture(6)]], texture2d<float> w [[texture(7)]], constant uint &one [[buffer(1)]]\n"
    "kernel void inKernel(ARGUMENTS, device float *out [[buffer(0)]], uint n [[thread_position_in_grid]]) { out[n] = picked(t, s, u, v, w, n, one); }\n"
    "vertex void inVertex(ARGUMENTS, device float *out [[buffer(0)]], uint n [[vertex_id]]) { out[n] = picked(t, s, u, v, w, n, one); }\n"
    "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"
    "fragment void inFragment(ARGUMENTS, device float *out [[buffer(0)]], float4 at [[position]]) { const uint n = uint(at.x); out[n] = picked(t, s, u, v, w, n, one); }\n";

static id<MTLTexture> filledTexture(id<MTLCommandBuffer> commands, unsigned number) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:(NSUInteger)widthOf(number) height:4 mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [commands.device newTextureWithDescriptor:d];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(valueOf(number), 0, 0, 0);
    [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
    return texture;
}
static NSString *faultIn(const float *out, Way way, const char *stage) {
    unsigned wrong = 0, first = 0;
    for (unsigned n = 0; n < kThreads; n++)
        if (out[n] != way.expected(conditionOf(n), n % kListA, kListA + n % kListB) && !wrong++) first = n;
    return wrong ? [NSString stringWithFormat:@"%s in a %s: %u of %u wrong, first number %u: %g, not %g", way.name, stage, wrong, kThreads, first, out[first],
                    way.expected(conditionOf(first), first % kListA, kListA + first % kListB)] : nil;
}
static NSString *run(id<MTLCommandQueue> queue, NSArray<id<MTLTexture>> *textures, Way way, const char *stage) {
    id<MTLDevice> device = queue.device;
    const BOOL isKernel = !strcmp(stage, "kernel"), isVertex = !strcmp(stage, "vertex function");
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingFormat:kSource, way.body] options:nil error:&error];
    if (!library) return [NSString stringWithFormat:@"%s doesn't compile: %@", way.name, error.localizedDescription];
    id<MTLBuffer> out = [device newBufferWithLength:kThreads * sizeof(float) options:MTLResourceStorageModeShared];
    const uint32_t one = 1;
    const NSRange all = NSMakeRange(0, kTextures);
    id<MTLTexture> list[kTextures];
    for (unsigned k = 0; k < kTextures; k++) list[k] = textures[k];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    if (isKernel) {
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"inKernel"] error:&error];
        if (!pipeline) return [NSString stringWithFormat:@"%s in a %s doesn't build: %@", way.name, stage, error.localizedDescription];
        id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        [e setTextures:list withRange:all], [e setBuffer:out offset:0 atIndex:0], [e setBytes:&one length:sizeof one atIndex:1];
        [e dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [e endEncoding];
    } else {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:isVertex ? @"inVertex" : @"whole"], d.rasterizationEnabled = !isVertex;
        if (!isVertex) d.fragmentFunction = [library newFunctionWithName:@"inFragment"];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:d error:&error];
        if (!pipeline) return [NSString stringWithFormat:@"%s in a %s doesn't build: %@", way.name, stage, error.localizedDescription];
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kThreads height:1 mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:pipeline];
        if (isVertex) [e setVertexTextures:list withRange:all], [e setVertexBuffer:out offset:0 atIndex:0], [e setVertexBytes:&one length:sizeof one atIndex:1];
        else [e setFragmentTextures:list withRange:all], [e setFragmentBuffer:out offset:0 atIndex:0], [e setFragmentBytes:&one length:sizeof one atIndex:1];
        [e drawPrimitives:isVertex ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:isVertex ? kThreads : 3];
        [e endEncoding];
    }
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.error) return [NSString stringWithFormat:@"%s in a %s: %@", way.name, stage, commands.error.localizedDescription];
    return faultIn(out.contents, way, stage);
}
int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i146-choices-between-lists-of-textures";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        const Way ways[] = {
            {"a picked element or a texture", "return (c ? t[i] : u).read(at).x;", ^(BOOL c, unsigned a, unsigned b) { return valueOf(c ? a : kSingle); }},
            {"a texture or a picked element", "return (c ? u : t[i]).read(at).x;", ^(BOOL c, unsigned a, unsigned b) { return valueOf(c ? kSingle : a); }},
            {"a fixed element or a texture", "return (c ? t[1] : u).read(at).x;", ^(BOOL c, unsigned a, unsigned b) { return valueOf(c ? 1 : kSingle); }},
            {"picked elements of two arrays", "return (c ? t[i] : s[j]).read(at).x;", ^(BOOL c, unsigned a, unsigned b) { return valueOf(c ? a : b); }},
            {"a fixed and a picked element of two arrays", "return (c ? t[1] : s[j]).read(at).x;", ^(BOOL c, unsigned a, unsigned b) { return valueOf(c ? 1 : b); }},
            {"fixed elements of two arrays", "return (c ? t[1] : s[2]).read(at).x;", ^(BOOL c, unsigned a, unsigned b) { return valueOf(c ? 1 : kListA + 2); }},
            {"one of three places", "return (c ? t[i] : n & 1 ? s[j] : u).sample(nearest, float2(0.5), level(0)).x;",
                ^(BOOL c, unsigned a, unsigned b) { return valueOf(c ? a : a == 1 ? b : kSingle); }},
            {"a size", "return (c ? t[i] : u).get_width();", ^(BOOL c, unsigned a, unsigned b) { return widthOf(c ? a : kSingle); }},
            {"textures that change places in a loop", "texture2d<float> x = u; float r = 0; for (uint k = 0; k < 3 * one; k++) { r = r * 8 + x.read(at).x; x = k & 1 ? u : t[i]; } return r;",
                ^(BOOL c, unsigned a, unsigned b) { return (valueOf(kSingle) * 8 + valueOf(a)) * 8 + valueOf(kSingle); }},
            {"elements of one array that rotate in a loop", "texture2d<float> x = s[0], y = s[1], z = s[one + 1]; float r = 0; for (uint k = 0; k < 4 * one; k++) { r = r * 8 + x.read(at).x; const texture2d<float> first = x; x = y; y = z; z = first; } return r;",
                ^(BOOL c, unsigned a, unsigned b) { return ((valueOf(kListA) * 8 + valueOf(kListA + 1)) * 8 + valueOf(kListA + 2)) * 8 + valueOf(kListA); }},
            {"textures of their own that rotate in a loop", "texture2d<float> x = u, y = v, z = w; float r = 0; for (uint k = 0; k < 4 * one; k++) { r = r * 8 + x.read(at).x; const texture2d<float> first = x; x = y; y = z; z = first; } return r;",
                ^(BOOL c, unsigned a, unsigned b) { return ((valueOf(kSingle) * 8 + valueOf(kSingle + 1)) * 8 + valueOf(kSingle + 2)) * 8 + valueOf(kSingle); }},
            {"elements that rotate, read in a branch", "texture2d<float> x = s[0], y = s[1], z = s[one + 1]; float r = 0; for (uint k = 0; k < 5 * one; k++) { if (k % 3 == n % 3) r += x.read(at).x * (k + 1); const texture2d<float> first = x; x = y; y = z; z = first; } return r;",
                ^(BOOL c, unsigned a, unsigned b) { const float turns[] = {1 + 4, 2 + 5, 3}; return valueOf(b) * turns[b - kListA]; }},
            {"two elements that swap in a loop", "texture2d<float> x = t[0], y = t[1]; float r = 0; for (uint k = 0; k < 3 * one; k++) { r = r * 8 + x.read(at).x; const texture2d<float> first = x; x = y; y = first; } return r;",
                ^(BOOL c, unsigned a, unsigned b) { return (valueOf(0) * 8 + valueOf(1)) * 8 + valueOf(0); }},
        };
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        NSMutableArray<id<MTLTexture>> *textures = [NSMutableArray array];
        for (unsigned k = 0; k < kTextures; k++) [textures addObject:filledTexture(commands, k)];
        [commands commit];
        [commands waitUntilCompleted];
        const char *const stages[] = {"kernel", "vertex function", "fragment function"};
        const unsigned count = sizeof ways / sizeof *ways * 3;
        NSMutableArray<NSString *> *faults = [NSMutableArray array];
        for (size_t w = 0; w < sizeof ways / sizeof *ways; w++)
            for (int k = 0; k < 3; k++) @autoreleasepool {
                NSString *fault = run(queue, textures, ways[w], stages[k]);
                if (fault) [faults addObject:fault];
                if (fault && getenv("SHOW")) printf("%s\n", fault.UTF8String), fflush(stdout);
            }
        if (faults.count) return FAIL(bug, "%s: %lu of %u shaders wrong, %s", device.name.UTF8String, (unsigned long)faults.count, count, faults[0].UTF8String);
        return PASS(bug, "%s: all %u shaders used the right texture", device.name.UTF8String, count);
    }
}
