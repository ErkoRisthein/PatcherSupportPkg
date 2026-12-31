// i154-intel-buffers-as-constants-and-device: Intel's drivers keep one description of each buffer that is bound at offset 0, and share it between
// constants and device buffers, though they describe device buffers with rows of 5 bytes and constants with rows of 16. A buffer that was read as a
// device buffer first gave wrong constants for the rest of the encoder: row 1 came from byte 5. Fix: tools/fix_intel_buffer_rows.py.
// Checks: for each pair of ways to read a buffer (as constants at a computed row, as a struct of constants, as a device buffer, written as one, as
// a vertex attribute), in vertex functions, tessellated ones and fragment functions, three draws of one encoder that read it the first way, the
// second way and the first way again, each from a buffer of its own. Then the ends of buffers of many sizes, described as constants or as device
// buffers first: the last words and bytes read, written and changed atomically, and the ones just past the end, where the HD 4000 stops nothing (it
// reads the rest of the page, which is 0 here); they must leave what the buffer holds alone. SHOW=1 prints what each of these reads gave. Argument: GPU name.
#import "repro.h"

enum { kRows = 8, kStages = 3, kWays = 5, kDraws = 3, kCases = kStages * kWays * kStages * kWays, kAcross = 64, kDown = (kCases * kDraws + kAcross - 1) / kAcross };
typedef enum { kConstantRow, kConstantStruct, kDeviceRow, kDeviceWritten, kAttribute } Way;
static const char *const kWayNames[] = {"constants at a computed row", "a struct of constants", "a device buffer", "a device buffer it writes", "a vertex attribute"};
static const char *const kStageNames[] = {"vertex", "tessellated vertex", "fragment"};

static BOOL isPossible(int stage, Way way) { return way == kAttribute ? stage != 2 : way != kDeviceWritten || stage == 2; }
static int rowRead(Way way) { return way == kAttribute ? 0 : way == kConstantStruct ? 5 : 3; }

static id<MTLRenderPipelineState> pipelineFor(id<MTLDevice> dev, int stage, Way way, NSString *__strong *error) {
    static NSString *const kParameters[] = {@"constant uint4 *b [[buffer(0)]]", @"constant Rows &b [[buffer(0)]]", @"const device uint4 *b [[buffer(0)]]", @"device uint4 *b [[buffer(0)]]", @"In in [[stage_in]]"};
    static NSString *const kReads[] = {@"b[3 + (n >> 30)]", @"b.f", @"b[3 + (n >> 30)]", @"b[3 + (n >> 30)]", @"in.b"};
    NSString *const sum = [NSString stringWithFormat:@"const uint4 r = %@; const uint value = r.x + r.y * 3 + r.z * 5 + r.w * 7;", kReads[way]];
    NSString *const head = stage == 1 ? @"[[patch(quad, 4)]] vertex V corner(float2 uv [[position_in_patch]], uint n [[patch_id]]" : @"vertex V corner(uint n [[vertex_id]]";
    NSString *const at = stage == 1 ? @"float4(uv * 2 - 1, 0, 1)" : @"float4(float2(n & 1, n >> 1) * 2 - 1, 0, 1)";
    NSString *const inVertex = stage == 2 ? @"const uint value = 0;" : sum, *const inFragment = stage == 2 ? [@"const uint n = uint(v.at.x) >> 20; " stringByAppendingString:sum] : @"const uint value = v.value;";
    NSString *const source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct V { float4 at [[position]]; uint value [[flat]]; };\n"
        "struct In { uint4 b [[attribute(0)]]; };\nstruct Rows { uint4 a, b, c, d, e, f; };\n%@%@%@) { %@ return {%@, value}; }\n"
        "fragment uint show(V v [[stage_in]]%@%@) { %@%@ return value; }\n",
        reproUniqueComment(), head, stage == 2 ? @"" : @", ", stage == 2 ? @"" : kParameters[way], inVertex, at,
        stage == 2 ? @", " : @"", stage == 2 ? kParameters[way] : @"", inFragment, way == kDeviceWritten ? @" b[7] = 1234;" : @""];
    NSError *err = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:&err];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"corner"], d.fragmentFunction = [library newFunctionWithName:@"show"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    if (stage == 1) d.maxTessellationFactor = 1;
    if (way == kAttribute) {
        MTLVertexDescriptor *layout = [MTLVertexDescriptor vertexDescriptor];
        layout.attributes[0].format = MTLVertexFormatUInt4;
        layout.layouts[0].stride = 16;
        layout.layouts[0].stepFunction = stage == 1 ? MTLVertexStepFunctionPerPatch : MTLVertexStepFunctionPerInstance;
        d.vertexDescriptor = layout;
    }
    id<MTLRenderPipelineState> pipeline = library ? [dev newRenderPipelineStateWithDescriptor:d error:&err] : nil;
    if (!pipeline) *error = [NSString stringWithFormat:@"%s function with %s: %@", kStageNames[stage], kWayNames[way], err.localizedDescription];
    return pipeline;
}

// The ends of buffers. Each word holds its buffer's number and its own, so that a wrong one tells where it comes from.
typedef enum { kReadDevice, kReadConstant, kReadByte, kWriteWord, kWriteByte, kAdd, kVertexDevice, kVertexConstant, kVertexAttribute, kAccesses } Access;
static const char *const kAccessNames[] = {"device word", "constant word", "device byte", "written word", "written byte", "atomic word", "device word in a vertex function", "constant word in a vertex function", "vertex attribute"};
static const NSUInteger kSizes[] = {20, 36, 52, 64, 100, 101, 116, 1000, 1003, 4100};
enum { kSizeCount = sizeof kSizes / sizeof *kSizes, kPlaces = 8, kChecks = kSizeCount * kPlaces * kAccesses * 2, kNewWord = 0x7e57, kNewByte = 0xa5, kAdded = 5 };
static uint32_t wordOf(NSUInteger buffer, NSUInteger word) { return (uint32_t)(buffer + 1) << 16 | (uint32_t)(word + 1); }

static id<MTLRenderPipelineState> endPipeline(id<MTLDevice> dev, Access access, NSString *__strong *error) {
    static NSString *const kTypes[] = {@"const device uint *b", @"constant uint *b", @"const device uchar *b", @"device uint *b", @"device uchar *b", @"device atomic_uint *b", @"const device uint *b", @"constant uint *b", @""};
    static NSString *const kUses[] = {@"b[at]", @"b[at]", @"b[at]", @"(b[at] = 0x7e57, 1u)", @"(b[at] = 0xa5, 1u)", @"atomic_fetch_add_explicit(b + at, 5u, memory_order_relaxed)", @"b[at]", @"b[at]", @"in.b"};
    const BOOL inVertex = access >= kVertexDevice, isAttribute = access == kVertexAttribute;
    NSString *const buffer = isAttribute ? @"In in [[stage_in]]" : [NSString stringWithFormat:@"%@ [[buffer(0)]], constant uint &at [[buffer(1)]]", kTypes[access]];
    NSString *const source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct V { float4 at [[position]]; uint value [[flat]]; };\nstruct In { uint b [[attribute(0)]]; };\n"
        "vertex V corner(uint n [[vertex_id]]%@%@) { return {float4(float2(n & 1, n >> 1) * 2 - 1, 0, 1), %@}; }\nfragment uint show(V v [[stage_in]]%@%@) { return %@; }\n",
        reproUniqueComment(), inVertex ? @", " : @"", inVertex ? buffer : @"", inVertex ? kUses[access] : @"0", inVertex ? @"" : @", ", inVertex ? @"" : buffer, inVertex ? @"v.value" : kUses[access]];
    NSError *err = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:&err];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"corner"], d.fragmentFunction = [library newFunctionWithName:@"show"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    if (isAttribute) {
        MTLVertexDescriptor *layout = [MTLVertexDescriptor vertexDescriptor];
        layout.attributes[0].format = MTLVertexFormatUInt;
        layout.layouts[0].stride = 4, layout.layouts[0].stepFunction = MTLVertexStepFunctionPerInstance;
        d.vertexDescriptor = layout;
    }
    id<MTLRenderPipelineState> pipeline = library ? [dev newRenderPipelineStateWithDescriptor:d error:&err] : nil;
    if (!pipeline) *error = [NSString stringWithFormat:@"%s: %@", kAccessNames[access], err.localizedDescription];
    return pipeline;
}
static BOOL isByte(Access a) { return a == kReadByte || a == kWriteByte; }
static BOOL changes(Access a) { return a == kWriteWord || a == kWriteByte || a == kAdd; }

// Wrong accesses to the ends of buffers, or -1: an error
static int wrongEnds(id<MTLDevice> dev, const id<MTLRenderPipelineState> __strong *pipelines, int *checked, NSString *__strong *what) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kAcross height:2 * kChecks / kAcross + 1 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget, td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> back = [dev newBufferWithLength:kAcross * 4 * td.height options:MTLResourceStorageModeShared];
    static struct { Access access; NSUInteger size, at; BOOL deviceFirst; } done[kChecks];
    NSMutableArray<id<MTLBuffer>> *buffers = [NSMutableArray array];
    id<MTLCommandBuffer> commands = [[dev newCommandQueue] commandBuffer];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    void (^draw)(Access, id<MTLBuffer>, uint32_t, NSUInteger) = ^(Access access, id<MTLBuffer> buffer, uint32_t at, NSUInteger pixel) {
        [encoder setRenderPipelineState:pipelines[access]];
        if (access >= kVertexDevice) [encoder setVertexBuffer:buffer offset:0 atIndex:0], [encoder setVertexBytes:&at length:4 atIndex:1];
        else [encoder setFragmentBuffer:buffer offset:0 atIndex:0], [encoder setFragmentBytes:&at length:4 atIndex:1];
        [encoder setViewport:(MTLViewport){pixel % kAcross, pixel / kAcross, 1, 1, 0, 1}];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1 baseInstance:access == kVertexAttribute ? at : 0];
    };
    int count = 0;
    for (int s = 0; s < kSizeCount; s++) for (Access access = 0; access < kAccesses; access++) for (int deviceFirst = 0; deviceFirst < 2; deviceFirst++) for (int place = 0; place < kPlaces; place++) {
        // the last four words or bytes that are whole, and the first four that begin past the end
        const NSUInteger unit = isByte(access) ? 1 : 4, inside = kSizes[s] / unit, outside = (kSizes[s] + unit - 1) / unit, at = place < 4 ? inside - 4 + place : outside + place - 4;
        id<MTLBuffer> buffer = [dev newBufferWithLength:kSizes[s] options:MTLResourceStorageModeShared];
        for (NSUInteger w = 0; w * 4 < kSizes[s]; w++) { const uint32_t word = wordOf(buffers.count, w); memcpy((char *)buffer.contents + w * 4, &word, MIN(4, kSizes[s] - w * 4)); }
        [buffers addObject:buffer];
        done[count].access = access, done[count].size = kSizes[s], done[count].at = at, done[count].deviceFirst = deviceFirst;
        draw(deviceFirst ? kReadDevice : kReadConstant, buffer, 0, kChecks + count);  // decides how the driver describes it
        draw(access, buffer, (uint32_t)at, count);
        count++;
    }
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kAcross, td.height, 1) toBuffer:back
        destinationOffset:0 destinationBytesPerRow:kAcross * 4 destinationBytesPerImage:0];
    [blit endEncoding];
    if (!reproRun(commands)) { *what = commands.error.description; return -1; }
    int wrong = 0;
    for (int k = 0; k < count; k++) {
        const Access access = done[k].access;
        const NSUInteger unit = isByte(access) ? 1 : 4, size = done[k].size, at = done[k].at;
        const BOOL isInside = (at + 1) * unit <= size;
        const uint32_t got = ((const uint32_t *)back.contents)[k], old = isByte(access) ? wordOf(k, at / 4) >> (at % 4 * 8) & 255 : wordOf(k, at);
        const BOOL own = isByte(access) ? got < 256 : got >> 16 == (uint32_t)k + 1 && (got & 0xffff) <= size / 4 + 1;
        BOOL isRight = access == kWriteWord || access == kWriteByte ? got == 1 : isInside ? got == old : !got || own;
        for (NSUInteger b = 0; b < size && isRight; b++) {  // what the buffer holds now
            uint8_t want = wordOf(k, b / 4) >> (b % 4 * 8);
            if (changes(access) && b / unit == at && isInside) want = access == kWriteByte ? kNewByte : (access == kWriteWord ? kNewWord : wordOf(k, at) + kAdded) >> (b % 4 * 8);
            isRight = ((const uint8_t *)buffers[k].contents)[b] == want;
        }
        NSString *const line = [NSString stringWithFormat:@"%s %lu of a buffer of %lu bytes%s, described as %s first: %#x", kAccessNames[access], at, size, isInside ? "" : " (past the end)", done[k].deviceFirst ? "device" : "constants", got];
        if (getenv("SHOW")) printf("%s%s\n", [line stringByReplacingOccurrencesOfString:[NSString stringWithFormat:@"%#x", got] withString:access == kWriteWord || access == kWriteByte ? (isRight ? @"right" : @"WRONG") : !got ? @"0" : isInside ? (isRight ? @"right" : @"WRONG") : own ? @"its own data" : @"SOMETHING ELSE"].UTF8String, isRight ? "" : " !");
        if (!isRight && !wrong++) *what = line;
    }
    *checked = count;
    return wrong;
}
static uint32_t valueOf(const uint32_t *rows, int row) { const uint32_t *r = rows + row * 4; return r[0] + r[1] * 3 + r[2] * 5 + r[3] * 7; }

int main(int argc, char **argv) { @autoreleasepool {
    const char *const bug = "i154-intel-buffers-as-constants-and-device";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *const name = dev.name.UTF8String;
    id<MTLRenderPipelineState> pipelines[kStages][kWays] = {{nil}};
    NSString *error = nil;
    for (int stage = 0; stage < kStages; stage++) for (int way = 0; way < kWays; way++)
        if (isPossible(stage, way) && !(pipelines[stage][way] = pipelineFor(dev, stage, way, &error))) return FAIL(bug, "%s: %s", name, error.UTF8String);
    id<MTLRenderPipelineState> endPipelines[kAccesses];
    for (Access access = 0; access < kAccesses; access++) if (!(endPipelines[access] = endPipeline(dev, access, &error))) return FAIL(bug, "%s: %s", name, error.UTF8String);
    if (getenv("BUILD")) return printf("built\n"), 0;

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kAcross height:kDown mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget, td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    id<MTLBuffer> back = [dev newBufferWithLength:kAcross * 4 * kDown options:MTLResourceStorageModeShared];
    id<MTLBuffer> factors = [dev newBufferWithLength:sizeof(MTLQuadTessellationFactorsHalf) options:MTLResourceStorageModeShared];
    for (int i = 0; i < 6; i++) ((uint16_t *)factors.contents)[i] = 0x3c00;  // 1.0
    static uint32_t want[kCases * kDraws];
    static int stages[kCases * kDraws], ways[kCases * kDraws];
    NSMutableArray<id<MTLBuffer>> *buffers = [NSMutableArray array];
    id<MTLCommandBuffer> commands = [[dev newCommandQueue] commandBuffer];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setTessellationFactorBuffer:factors offset:0 instanceStride:0];
    int draws = 0;
    for (int first = 0; first < kStages * kWays; first++) for (int second = 0; second < kStages * kWays; second++) {
        if (!pipelines[first / kWays][first % kWays] || !pipelines[second / kWays][second % kWays]) continue;
        uint32_t rows[kRows * 4];
        for (int i = 0; i < kRows * 4; i++) rows[i] = (uint32_t)(buffers.count + 1) * 2654435761u ^ (uint32_t)(i + 1) * 40503u;
        id<MTLBuffer> buffer = [dev newBufferWithBytes:rows length:sizeof rows options:MTLResourceStorageModeShared];
        [buffers addObject:buffer];
        for (int k = 0; k < kDraws; k++, draws++) {
            const int stage = (k == 1 ? second : first) / kWays, way = (k == 1 ? second : first) % kWays;
            stages[draws] = stage, ways[draws] = way, want[draws] = valueOf(rows, rowRead(way));
            [encoder setRenderPipelineState:pipelines[stage][way]];
            if (stage == 2) [encoder setFragmentBuffer:buffer offset:0 atIndex:0]; else [encoder setVertexBuffer:buffer offset:0 atIndex:0];
            [encoder setViewport:(MTLViewport){draws % kAcross, draws / kAcross, 1, 1, 0, 1}];
            if (stage == 1) [encoder drawPatches:4 patchStart:0 patchCount:1 patchIndexBuffer:nil patchIndexBufferOffset:0 instanceCount:1 baseInstance:0];
            else [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
    }
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kAcross, kDown, 1) toBuffer:back
        destinationOffset:0 destinationBytesPerRow:kAcross * 4 destinationBytesPerImage:0];
    [blit endEncoding];
    if (!reproRun(commands)) return FAIL(bug, "%s: %s", name, commands.error.description.UTF8String);
    int wrong = 0;
    NSString *what = nil;
    for (int k = 0; k < draws; k++) {
        const uint32_t got = ((const uint32_t *)back.contents)[k];
        const BOOL writes = ways[k - k % kDraws] == kDeviceWritten || ways[k - k % kDraws + 1] == kDeviceWritten;
        const BOOL wrote = ((const uint32_t *)buffers[k / kDraws].contents)[7 * 4] == 1234;
        if (got == want[k] && writes == wrote) continue;
        const int before = k % kDraws ? k - 1 : k;
        if (!wrong++) what = [NSString stringWithFormat:@"%s function that reads %s after %s with %s: %#x, not %#x%s", kStageNames[stages[k]], kWayNames[ways[k]],
            kStageNames[stages[before]], kWayNames[ways[before]], got, want[k], writes == wrote ? "" : ", and the write went elsewhere"];
    }
    int ends = 0;
    NSString *whatAtEnds = nil;
    const int wrongAtEnds = wrongEnds(dev, endPipelines, &ends, &whatAtEnds);
    if (wrong) return FAIL(bug, "%s: %d of %d draws wrong, first a %s; %d of %d wrong at the ends of buffers", name, wrong, draws, what.UTF8String, wrongAtEnds, ends);
    if (wrongAtEnds) return FAIL(bug, "%s: %d of %d accesses at the ends of buffers wrong, first %s", name, wrongAtEnds, ends, whatAtEnds.UTF8String);
    return PASS(bug, "%s: %d draws read their buffers right, as constants and as device buffers by turns, and so did %d at the ends of buffers", name, draws, ends);
}}
