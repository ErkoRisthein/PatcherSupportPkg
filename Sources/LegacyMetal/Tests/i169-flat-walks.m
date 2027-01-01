// i169: a shader's own small array or struct, walked as one flat list: `thread float *flat = &m[0][0]; flat[i]` over a float m[3][4], or
// `((thread uchar *)&s)[i]` over a struct of bytes. The index goes past the first row or member on purpose, and stays inside the variable.
// C++ only allows that for bytes: Apple's compiler for the M3 gets the others wrong as well (90 of 168). They're here because OCLP 3.0.0 alone gets them right in kernels.
// Each shape is filled flat and read by its members, and the other way round, and bytes also one at a time, in kernels, vertex and fragment functions.
#import "repro.h"
static const char *const bug = "i169-flat-walks";
typedef struct { const char *name, *declaration, *element, *flat; int count; const char *member; } Shape;  // member: the element at place k, by its members
static const Shape kShapes[] = {
    {"float m[3][4]", "float v[3][4]", "float", "&s.v[0][0]", 12, "s.v[k / 4][k % 4]"},
    {"int m[2][2]", "int v[2][2]", "int", "&s.v[0][0]", 4, "s.v[k / 2][k % 2]"},
    {"uint m[2][2][3]", "uint v[2][2][3]", "uint", "&s.v[0][0][0]", 12, "s.v[k / 6][k / 3 % 2][k % 3]"},
    {"float m[8][4]", "float v[8][4]", "float", "&s.v[0][0]", 32, "s.v[k / 4][k % 4]"},
    {"ushort m[4][3]", "ushort v[4][3]", "ushort", "&s.v[0][0]", 12, "s.v[k / 3][k % 3]"},
    {"the second row on", "int v[3][4]", "int", "&s.v[1][0]", 8, "s.v[1 + k / 4][k % 4]"},
    {"two arrays", "float a[4]; float b[4]", "float", "&s.a[0]", 8, "(k < 4 ? s.a[k & 3] : s.b[k & 3])"},
    {"an array and numbers", "int a[3]; int b; int c", "int", "s.a", 5, "(k < 3 ? s.a[min(k, 2u)] : k == 3 ? s.b : s.c)"},
    {"bytes", "uchar a[5]; uchar b[7]", "uchar", "(thread uchar *)&s", 12, "(k < 5 ? s.a[min(k, 4u)] : s.b[min(k - 5, 6u)])"},
    {"many bytes", "uchar a[9]; uchar b[15]", "uchar", "(thread uchar *)&s", 24, "(k < 9 ? s.a[min(k, 8u)] : s.b[min(k - 9, 14u)])"},
    {"vectors", "float4 a[2]; float4 b[3]", "float4", "s.a", 5, "(k < 2 ? s.a[k & 1] : s.b[min(k - 2, 2u)])"},
    {"long arrays", "int a[6]; int b[20]", "int", "s.a", 26, "(k < 6 ? s.a[min(k, 5u)] : s.b[min(k - 6, 19u)])"},
    {"numbers and a half3", "half a[4]; half3 b", "half", "s.a", 7, "(k < 4 ? s.a[k & 3] : s.b[min(k - 4, 2u)])"},
    {"numbers and a float3", "float a[4]; float3 b", "float", "s.a", 7, "(k < 4 ? s.a[k & 3] : s.b[min(k - 4, 2u)])"},
    {"uchar m[3][4]", "uchar v[3][4]", "uchar", "(thread uchar *)&s", 12, "s.v[k / 4][k % 4]"},
    {"uchar m[2][2][3]", "uchar v[2][2][3]", "uchar", "(thread uchar *)&s", 12, "s.v[k / 6][k / 3 % 2][k % 3]"},
    {"the bytes of uint m[3]", "uint v[3]", "uchar", "(thread uchar *)&s", 12, "(k < 12 ? as_type<uchar4>(s.v[min(k / 4, 2u)])[k & 3] : uchar(0))"},
    {"the bytes of float m[2][3]", "float v[2][3]", "uchar", "(thread uchar *)&s", 24, "(k < 24 ? as_type<uchar4>(s.v[k / 12 & 1][k / 4 % 3])[k & 3] : uchar(0))"},
};
enum { Shapes = sizeof kShapes / sizeof *kShapes, Threads = 32, Rounds = 4 };
static const char *const kWays[] = {"filled by members, read flat", "filled flat, read by members", "filled flat in a loop from i on, read flat", "one place changed flat, read by members",
                                    "one byte read flat", "one byte written flat, one read by members"};
enum { Ways = sizeof kWays / sizeof *kWays, FirstForBytes = 4 };  // without a loop libAMDIL902 picked among the first row's bytes (a67)

static NSString *bodyOf(const Shape *shape, int way) {  // gives `uint sum` of the variable's places, each weighted; v(k) is the value for place k
    NSMutableString *s = [NSMutableString stringWithFormat:@"struct S { %s; } s; thread %s *flat = %s; const uint count = %d; uint sum = 0;\n", shape->declaration, shape->element, shape->flat, shape->count];
    NSString *assign = [NSString stringWithFormat:@"%s(seed + k * 3)", shape->element];
    NSString *(^byMembers)(void) = ^{
        NSMutableString *all = [NSMutableString string];
        for (int k = 0; k < shape->count; k++) {  // constant places, as in an initializer
            NSString *member = [@(shape->member) stringByReplacingOccurrencesOfString:@"k" withString:[NSString stringWithFormat:@"%du", k]];
            if ([member containsString:@"?"] ) [all appendFormat:@"{ const uint k = %d; %@ }\n", k, [NSString stringWithFormat:@"flat[%d] = %@;", k, assign]];
            else [all appendFormat:@"{ const uint k = %d; %@ = %@; }\n", k, member, assign];
        }
        return (NSString *)all;
    };
    if (way == 0 || way >= 3) [s appendString:byMembers()];
    if (way == 4) [s appendString:@"sum = flat[(i * 5 + seed) % n];\n"];
    if (way == 5) [s appendFormat:@"flat[(i * 5 + seed) %% n] = 99; { uint k = (i * 3 + seed) %% n; sum = %s; }\n", shape->member];
    if (way >= FirstForBytes) return s;
    if (way == 1) [s appendFormat:@"for (uint k = 0; k < n; k++) flat[k] = %@;\n", assign];
    if (way == 2) [s appendFormat:@"for (uint j = 0; j < n; j++) { uint k = (i + j) %% n; flat[k] = %@; }\n", assign];
    if (way == 3) [s appendFormat:@"{ uint k = i %% n; flat[k] = %s(99); }\n", shape->element];
    NSString *read = way == 0 || way == 2 ? @"flat[k]" : @(shape->member);
    [s appendFormat:@"for (uint k = 0; k < n; k++) sum = sum * 31 + uint(%@%s);\n", read, strchr(shape->element, '4') ? ".w" : ""];
    return s;
}
static uint32_t expected(const Shape *shape, int way, uint32_t i, uint32_t seed) {
    const uint32_t n = shape->count, flat = (i * 5 + seed) % n, read = way == 4 ? flat : (i * 3 + seed) % n;
    if (way >= FirstForBytes) return way == 5 && read == flat ? 99 : seed + read * 3;
    uint32_t sum = 0;
    for (uint32_t k = 0; k < n; k++) sum = sum * 31 + (way == 3 && k == i % n ? 99 : seed + k * 3);
    return sum;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "Intel");
    if (!device) return SKIP(bug, "no such GPU");
    const char *const name = device.name.UTF8String;
    id<MTLCommandQueue> queue = [device newCommandQueue];
    const char *const onlyShape = getenv("SHAPE"), *const onlyWay = getenv("WAY");
    int cases = 0, wrong = 0, unbuilt = 0;
    NSMutableString *first = [NSMutableString string];
    for (int t = 0; t < Shapes; t++) for (int way = 0; way < Ways; way++) {
        if ((onlyShape && atoi(onlyShape) != t) || (onlyWay && atoi(onlyWay) != way)) continue;
        const Shape *const shape = &kShapes[t];
        if (way >= FirstForBytes && strcmp(shape->element, "uchar")) continue;
        NSString *const body = bodyOf(shape, way), *const head = @"#include <metal_stdlib>\nusing namespace metal;\n";
        NSString *const source = [head stringByAppendingFormat:
            @"kernel void k(device uint *out [[buffer(0)]], constant uint &n [[buffer(1)]], constant uint &seed [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n%@ out[i] = sum; }\n"
             "struct V { float4 at [[position]]; float size [[point_size]]; uint value [[flat]]; };\n"
             "vertex V v(uint i [[vertex_id]], constant uint &n [[buffer(1)]], constant uint &seed [[buffer(2)]]) {\n%@ return {float4((i + .5) / %d * 2 - 1, 0, 0, 1), 1, sum}; }\n"
             "vertex V plain(uint i [[vertex_id]]) { return {float4((i + .5) / %d * 2 - 1, 0, 0, 1), 1, i}; }\n"
             "fragment uint4 show(V in [[stage_in]]) { return in.value; }\n"
             "fragment uint4 f(V in [[stage_in]], constant uint &n [[buffer(1)]], constant uint &seed [[buffer(2)]]) { const uint i = in.value;\n%@ return sum; }\n", body, body, Threads, Threads, body];
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        id<MTLComputePipelineState> compute = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:&error];
        id<MTLRenderPipelineState> draw[2];
        for (int stage = 0; stage < 2; stage++) {
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [library newFunctionWithName:stage ? @"plain" : @"v"];
            d.fragmentFunction = [library newFunctionWithName:stage ? @"f" : @"show"];
            d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
            d.inputPrimitiveTopology = MTLPrimitiveTopologyClassPoint;
            draw[stage] = [device newRenderPipelineStateWithDescriptor:d error:&error];
        }
        const uint32_t n = shape->count;
        id<MTLBuffer> out = [device newBufferWithLength:Threads * 4 options:MTLResourceStorageModeShared];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:Threads height:1 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModeManaged;
        id<MTLTexture> picture = [device newTextureWithDescriptor:td];
        for (int stage = 0; stage < 3; stage++) {
            cases++;
            if (stage ? !draw[stage - 1] : !compute) { unbuilt++; if (!first.length) [first appendFormat:@"%s, %s: %@", shape->name, kWays[way], error.localizedDescription]; continue; }
            int bad = -1; uint32_t got = 0, want = 0;
            for (uint32_t seed = 1; seed <= Rounds && bad < 0; seed++) {
                id<MTLCommandBuffer> commands = [queue commandBuffer];
                if (!stage) {
                    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
                    [e setComputePipelineState:compute]; [e setBuffer:out offset:0 atIndex:0]; [e setBytes:&n length:4 atIndex:1]; [e setBytes:&seed length:4 atIndex:2];
                    [e dispatchThreadgroups:MTLSizeMake(Threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                    [e endEncoding];
                } else {
                    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
                    pass.colorAttachments[0].texture = picture; pass.colorAttachments[0].loadAction = MTLLoadActionClear; pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
                    [e setRenderPipelineState:draw[stage - 1]];
                    [e setVertexBytes:&n length:4 atIndex:1]; [e setVertexBytes:&seed length:4 atIndex:2]; [e setFragmentBytes:&n length:4 atIndex:1]; [e setFragmentBytes:&seed length:4 atIndex:2];
                    [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:Threads];
                    [e endEncoding];
                    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder]; [blit synchronizeResource:picture]; [blit endEncoding];
                }
                [commands commit]; [commands waitUntilCompleted];
                if (commands.error) return FAIL(bug, "%s: %s, %s: %s", name, shape->name, kWays[way], commands.error.localizedDescription.UTF8String);
                uint32_t pixels[Threads];
                if (stage) [picture getBytes:pixels bytesPerRow:sizeof pixels fromRegion:MTLRegionMake2D(0, 0, Threads, 1) mipmapLevel:0];
                const uint32_t *values = stage ? pixels : out.contents;
                for (uint32_t i = 0; i < Threads && bad < 0; i++) if (values[i] != expected(shape, way, i, seed)) bad = i, got = values[i], want = expected(shape, way, i, seed);
            }
            if (bad < 0) continue;
            wrong++;
            const char *const stages[] = {"kernel", "vertex", "fragment"};
            if (getenv("SHOW")) printf("%s, %s, %s\n", shape->name, kWays[way], stages[stage]);
            if (!first.length) [first appendFormat:@"%s, %s, %s function: i = %d gives %u instead of %u", shape->name, kWays[way], stages[stage], bad, got, want];
        }
    }
    if (wrong || unbuilt) return FAIL(bug, "%s: of %d walks %d are wrong and %d don't build: %s", name, cases, wrong, unbuilt, first.UTF8String);
    return PASS(bug, "%s: %d flat walks over a shader's own arrays and structs give every value", name, cases);
} }
