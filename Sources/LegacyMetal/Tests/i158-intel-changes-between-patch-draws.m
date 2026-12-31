// i158-intel-changes-between-patch-draws: Haswell's compiler moves what a tessellated vertex function reads for a whole patch into the hull shader, but
// the driver only tells the domain shader when the app binds something new. So of several draws with one pipeline the later ones read what the first
// one had bound: another buffer, texture or sampler changed nothing. Any other pipeline in between cured it. (LegacyMetalCompat/HaswellPatchBindings.m)
// Checks: for each kind of binding, five draws of one encoder with one pipeline that differ in this binding only, with reads that are the same for a
// whole patch and with ones that each vertex makes; then with each way to draw patches. SHOW=1 prints what is wrong. Argument: GPU name.
#import "repro.h"

typedef enum { kConstantRow, kConstantStruct, kDeviceBuffer, kAttribute, kBytes, kOffset, kBufferRange, kTexture, kTextureRange, kSampler, kSamplerRange, kBindings } Binding;
static const char *const kBindingNames[] = {"constants at a computed row", "a struct of constants", "a device buffer", "a vertex attribute", "bytes", "an offset", "a range of buffers",
    "a texture", "a range of textures", "a sampler", "a range of samplers"};
typedef enum { kDirect, kIndexed, kIndirect, kIndexedIndirect, kDrawKinds } DrawKind;
static const char *const kDrawNames[] = {"drawPatches", "drawIndexedPatches", "indirect drawPatches", "indirect drawIndexedPatches"};
enum { kDraws = 5, kRows = 16, kReadRow = 3, kChecks = (kBindings * 2 + kDrawKinds) * kDraws };

static BOOL readsTexture(Binding b) { return b >= kTexture; }
static BOOL picksLevel(Binding b) { return b >= kSampler; }
static uint32_t valueOf(int draw) { return 1000 + draw * 7; }

static id<MTLRenderPipelineState> pipelineFor(id<MTLDevice> dev, Binding binding, BOOL perVertex, NSString *__strong *error) {
    // zero is always 0, but the compiler can't know that
    NSString *const zero = perVertex ? @"(uint(uv.x * 0.5))" : @"(n >> 30)";
    NSString *parameter = @"constant uint4 *b [[buffer(0)]]", *read = [NSString stringWithFormat:@"b[%d + %@].x", kReadRow, zero];
    if (binding == kConstantStruct) parameter = @"constant Rows &b [[buffer(0)]]", read = [@"b.d.x + " stringByAppendingString:zero];
    if (binding == kDeviceBuffer) parameter = @"const device uint4 *b [[buffer(0)]]";
    if (binding == kAttribute) parameter = @"In in [[stage_in]]", read = [@"in.b.x + " stringByAppendingString:zero];
    if (readsTexture(binding)) parameter = @"texture2d<uint> t [[texture(0)]]", read = [NSString stringWithFormat:@"t.read(uint2(%@)).x", zero];
    if (picksLevel(binding)) parameter = @"texture2d<uint> t [[texture(0)]], sampler s [[sampler(0)]]", read = [NSString stringWithFormat:@"t.sample(s, float2(0.5 + %@), level(0)).x", zero];
    NSString *const source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct V { float4 at [[position]]; uint value [[flat]]; };\n"
        "struct In { uint4 b [[attribute(0)]]; };\nstruct Rows { uint4 a, b, c, d; };\n"
        "[[patch(quad, 4)]] vertex V corner(float2 uv [[position_in_patch]], uint n [[patch_id]], %@) { return {float4(uv * 2 - 1, 0, 1), %@}; }\n"
        "fragment uint show(V v [[stage_in]]) { return v.value; }\n", reproUniqueComment(), parameter, read];
    NSError *err = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:&err];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"corner"], d.fragmentFunction = [library newFunctionWithName:@"show"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    d.maxTessellationFactor = 1;
    if (binding == kAttribute) {
        MTLVertexDescriptor *layout = [MTLVertexDescriptor vertexDescriptor];
        layout.attributes[0].format = MTLVertexFormatUInt4;
        layout.layouts[0].stride = 16, layout.layouts[0].stepFunction = MTLVertexStepFunctionPerPatch;
        d.vertexDescriptor = layout;
    }
    id<MTLRenderPipelineState> pipeline = library ? [dev newRenderPipelineStateWithDescriptor:d error:&err] : nil;
    if (!pipeline) *error = [NSString stringWithFormat:@"%s, read %s: %@", kBindingNames[binding], perVertex ? "by each vertex" : "once for a patch", err.localizedDescription];
    return pipeline;
}

typedef struct { __unsafe_unretained id<MTLBuffer> buffers[kDraws], together; __unsafe_unretained id<MTLTexture> textures[kDraws], levels; __unsafe_unretained id<MTLSamplerState> samplers[kDraws]; } Things;

// Before the first draw everything is bound, before the others only what the check is about
static void bind(id<MTLRenderCommandEncoder> encoder, Binding binding, const Things *things, int draw) {
    const NSUInteger zero = 0;
    switch (binding) {
        case kBytes: [encoder setVertexBytes:things->buffers[draw].contents length:kRows * 16 atIndex:0]; break;
        case kOffset:
            if (!draw) [encoder setVertexBuffer:things->together offset:0 atIndex:0];
            else [encoder setVertexBufferOffset:draw * kRows * 16 atIndex:0];
            break;
        case kBufferRange: [encoder setVertexBuffers:&things->buffers[draw] offsets:&zero withRange:NSMakeRange(0, 1)]; break;
        case kTexture: [encoder setVertexTexture:things->textures[draw] atIndex:0]; break;
        case kTextureRange: [encoder setVertexTextures:&things->textures[draw] withRange:NSMakeRange(0, 1)]; break;
        case kSampler: case kSamplerRange:
            if (!draw) [encoder setVertexTexture:things->levels atIndex:0];
            if (binding == kSampler) [encoder setVertexSamplerState:things->samplers[draw] atIndex:0];
            else [encoder setVertexSamplerStates:&things->samplers[draw] withRange:NSMakeRange(0, 1)];
            break;
        default: [encoder setVertexBuffer:things->buffers[draw] offset:0 atIndex:0];
    }
}

static void drawPatch(id<MTLRenderCommandEncoder> encoder, DrawKind kind, id<MTLBuffer> indices, id<MTLBuffer> arguments) {
    switch (kind) {
        case kIndexed: [encoder drawIndexedPatches:4 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 controlPointIndexBuffer:indices controlPointIndexBufferOffset:0 instanceCount:1 baseInstance:0]; break;
        case kIndirect: [encoder drawPatches:4 patchIndexBuffer:nil patchIndexBufferOffset:0 indirectBuffer:arguments indirectBufferOffset:0]; break;
        case kIndexedIndirect: [encoder drawIndexedPatches:4 patchIndexBuffer:nil patchIndexBufferOffset:0 controlPointIndexBuffer:indices controlPointIndexBufferOffset:0 indirectBuffer:arguments indirectBufferOffset:0]; break;
        default: [encoder drawPatches:4 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
    }
}

static id<MTLTexture> textureWith(id<MTLDevice> dev, NSUInteger levels) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:1 << (levels - 1) height:1 << (levels - 1) mipmapped:levels > 1];
    d.storageMode = MTLStorageModeManaged;
    return [dev newTextureWithDescriptor:d];
}
static void fill(id<MTLTexture> texture, NSUInteger level, uint32_t value) {
    const NSUInteger side = texture.width >> level;
    uint32_t texels[1 << (kDraws - 1) * 2];
    for (NSUInteger i = 0; i < side * side; i++) texels[i] = value;
    [texture replaceRegion:MTLRegionMake2D(0, 0, side, side) mipmapLevel:level withBytes:texels bytesPerRow:side * 4];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *const bug = "i158-intel-changes-between-patch-draws";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *const name = dev.name.UTF8String;

    NSMutableArray *kept = [NSMutableArray array];
    Things things;
    id<MTLBuffer> together = [dev newBufferWithLength:kDraws * kRows * 16 options:MTLResourceStorageModeShared];
    id<MTLTexture> levels = textureWith(dev, kDraws);
    things.together = together, things.levels = levels;
    for (int i = 0; i < kDraws; i++) {
        uint32_t rows[kRows * 4];
        for (int k = 0; k < kRows * 4; k++) rows[k] = k == kReadRow * 4 ? valueOf(i) : 1;
        rows[0] = valueOf(i);  // what the attribute reads
        memcpy((char *)together.contents + i * sizeof rows, rows, sizeof rows);
        id<MTLBuffer> buffer = [dev newBufferWithBytes:rows length:sizeof rows options:MTLResourceStorageModeShared];
        id<MTLTexture> texture = textureWith(dev, 1);
        fill(texture, 0, valueOf(i)), fill(levels, i, valueOf(i));
        MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];
        s.mipFilter = MTLSamplerMipFilterNearest, s.lodMinClamp = i;  // reads level i
        id<MTLSamplerState> sampler = [dev newSamplerStateWithDescriptor:s];
        [kept addObjectsFromArray:@[buffer, texture, sampler]];
        things.buffers[i] = buffer, things.textures[i] = texture, things.samplers[i] = sampler;
    }
    id<MTLBuffer> factors = [dev newBufferWithLength:sizeof(MTLQuadTessellationFactorsHalf) options:MTLResourceStorageModeShared];
    for (int i = 0; i < 6; i++) ((uint16_t *)factors.contents)[i] = 0x3c00;  // 1.0
    const uint16_t corners[] = {0, 1, 2, 3};
    const MTLDrawPatchIndirectArguments onePatch = {.patchCount = 1, .instanceCount = 1};
    id<MTLBuffer> indices = [dev newBufferWithBytes:corners length:sizeof corners options:MTLResourceStorageModeShared], arguments = [dev newBufferWithBytes:&onePatch length:sizeof onePatch options:MTLResourceStorageModeShared];

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kDraws height:kChecks / kDraws mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget, td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> back = [dev newBufferWithLength:kChecks * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [[dev newCommandQueue] commandBuffer];
    NSMutableArray<NSString *> *names = [NSMutableArray array], *faults = [NSMutableArray array];
    for (int check = 0; check < kChecks / kDraws; check++) {
        const BOOL aboutDrawing = check >= kBindings * 2, perVertex = !aboutDrawing && check % 2;
        const Binding binding = aboutDrawing ? kDeviceBuffer : check / 2;
        const DrawKind kind = aboutDrawing ? check - kBindings * 2 : kDirect;
        [names addObject:[NSString stringWithFormat:@"%s, read %s, %s", kBindingNames[binding], perVertex ? "by each vertex" : "once for a patch", kDrawNames[kind]]];
        NSString *error = nil;
        id<MTLRenderPipelineState> pipeline = pipelineFor(dev, binding, perVertex, &error);
        if (!pipeline) return FAIL(bug, "%s: %s", name, error.UTF8String);
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = check ? MTLLoadActionLoad : MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        [encoder setTessellationFactorBuffer:factors offset:0 instanceStride:0];
        [encoder setRenderPipelineState:pipeline];
        for (int draw = 0; draw < kDraws; draw++) {
            bind(encoder, binding, &things, draw);
            [encoder setViewport:(MTLViewport){draw, check, 1, 1, 0, 1}];
            drawPatch(encoder, kind, indices, arguments);
        }
        [encoder endEncoding];
    }
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kDraws, kChecks / kDraws, 1) toBuffer:back
        destinationOffset:0 destinationBytesPerRow:kDraws * 4 destinationBytesPerImage:0];
    [blit endEncoding];
    if (!reproRun(commands)) return FAIL(bug, "%s: %s", name, commands.error.description.UTF8String);

    int wrong = 0;
    const uint32_t *got = back.contents;
    for (int check = 0; check < kChecks / kDraws; check++) {
        NSMutableString *values = [NSMutableString string];
        BOOL isRight = YES;
        for (int draw = 0; draw < kDraws; draw++) {
            const uint32_t value = got[check * kDraws + draw];
            if (value != valueOf(draw)) isRight = NO, wrong++;
            [values appendFormat:@" %u", value];
        }
        if (!isRight) [faults addObject:[NSString stringWithFormat:@"%@:%@, not 1000 1007 1014 1021 1028", names[check], values]];
    }
    if (getenv("SHOW")) for (NSString *fault in faults) printf("%s\n", fault.UTF8String);
    if (wrong) return FAIL(bug, "%s: %d of %d draws read what an earlier one had bound, first %s", name, wrong, kChecks, faults[0].UTF8String);
    return PASS(bug, "%s: %d draws of patches read what was bound for them", name, kChecks);
}}
