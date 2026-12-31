// s125-ivy-bridge-vertex-waits: Ivy Bridge GPUs need a wait with a write (PIPE_CONTROL with a post-sync operation) right before any state of
// the vertex shader. The driver sends one, but not where the pixel shader's number of threads changes too: from a fragment function that
// keeps values in scratch memory (128 threads) to one that doesn't (170), or back. Godot's 3D scenes have over 100 such changes in a pass.
// Nothing runs on the GPU: the driver writes the commands of a pass that isn't committed, and they are read from this process's memory.
// Checks: between two draws, the last wait before the first vertex state has the write. Argument: GPU name.
#import "repro.h"
#include <mach/mach.h>
#include <mach/mach_vm.h>

enum { DRAWS = 12, kFirstCount = 45678, kLongest = 1024 };  // vertices of the first draw: a number to know the draws by; words between two draws
enum { kPipeControl = 0x7a00, kPrimitive = 0x7b00, kPixelShader = 0x7820, kPostSync = 3 << 14, kStall = 1 << 20 | 1 << 13 };

static BOOL isVertexState(uint32_t opcode) {  // 3DSTATE_VS, _CONSTANT_VS, _BINDING_TABLE_POINTERS_VS, _SAMPLER_STATE_POINTERS_VS, _URB_VS
    return opcode == 0x7810 || opcode == 0x7815 || opcode == 0x7826 || opcode == 0x782b || opcode == 0x7830;
}
static int vertexCount(int draw) { return kFirstCount + 3 * draw; }

// The commands after each draw but the last, up to the next draw.
static int readCommands(uint32_t after[DRAWS][kLongest]) {
    int found = 0;
    BOOL seen[DRAWS] = {NO};
    mach_vm_address_t at = 0;
    mach_vm_size_t size = 0;
    for (;; at += size) {
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object;
        if (mach_vm_region(mach_task_self(), &at, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object)) return found;
        enum { kLargestBuffer = 16 << 20 };
        if ((info.protection & (VM_PROT_READ | VM_PROT_WRITE)) != (VM_PROT_READ | VM_PROT_WRITE) || size > kLargestBuffer) continue;
        NSMutableData *copy = [NSMutableData dataWithLength:size];
        mach_vm_size_t got = 0;
        if (mach_vm_read_overwrite(mach_task_self(), at, size, (mach_vm_address_t)copy.mutableBytes, &got)) continue;
        const uint32_t *words = copy.bytes;
        for (size_t i = 0; i + 7 + kLongest <= got / 4; i++) {
            const int draw = words[i] == (kPrimitive << 16 | 5) ? ((int)words[i + 2] - kFirstCount) / 3 : -1;
            if (draw < 0 || draw >= DRAWS - 1 || words[i + 2] != (uint32_t)vertexCount(draw) || seen[draw]) continue;
            memcpy(after[draw], words + i + 7, sizeof after[draw]);
            seen[draw] = YES, found++;
        }
    }
}

typedef struct { BOOL sendsVertexState, isRight; uint32_t wait, threads; } Change;
static int lengthOf(uint32_t command) {
    const uint32_t type = command >> 29, operation = command >> 23 & 63;
    return type == 3 ? (int)(command & 0xff) + 2 : operation < 16 ? 1 : (int)(command & 63) + 2;
}
static Change changeIn(const uint32_t *words) {
    Change change = {NO, NO, 0, 0};
    for (int i = 0; i < kLongest - 8; i += lengthOf(words[i])) {
        const uint32_t opcode = words[i] >> 16;
        if (opcode == kPrimitive || (words[i] >> 29 && words[i] >> 29 != 3)) break;
        if (opcode == kPipeControl && !change.sendsVertexState) change.wait = words[i + 1];
        if (opcode == kPixelShader) change.threads = (words[i + 4] >> 24) + 1;
        change.sendsVertexState |= isVertexState(opcode);
    }
    change.isRight = change.wait & kPostSync && change.wait & kStall;
    return change;
}
// Keeps more values than the GPU has registers, so the compiler puts some into scratch memory.
static NSString *scratchFunction(void) {
    enum { kValues = 60 };
    NSMutableString *body = [NSMutableString stringWithString:@"fragment float4 scratch(V v [[stage_in]], device float4 *k [[buffer(0)]]) {\n    k[1] = v.uv.xyxy;\n"];
    for (int i = 0; i < kValues; i++) [body appendFormat:@"    float4 a%d = sin(v.uv.xyxy * *k + %d.5);\n", i, i];
    [body appendString:@"    float4 sum = 0;\n"];
    for (int i = 0; i < kValues; i++) [body appendFormat:@"    sum = fract(sum * a%d + a%d);\n", i, (i * 37 + 11) % kValues];
    return [body stringByAppendingString:@"    return sum;\n}\n"];
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s125";
    id<MTLDevice> dev = reproDevice(argc, argv, "HD Graphics 4000");
    if (![dev.name containsString:@"HD Graphics 4000"]) return SKIP(bug, "needs an Ivy Bridge GPU");
    const char *name = dev.name.UTF8String;
    NSString *source = [reproUniqueComment() stringByAppendingString:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct V { float4 position [[position]]; float2 uv; };\n"
        "vertex V small(uint i [[vertex_id]], constant float4 &k [[buffer(0)]]) { return {float4(k.xy * i, 0, 1), k.zw}; }\n"
        "vertex V moved(uint i [[vertex_id]], constant float4 &k [[buffer(0)]]) { return {float4(k.yx + i, 0, 1), k.wz * i}; }\n"
        "fragment float4 plain(V v [[stage_in]], device float4 *k [[buffer(0)]]) { k[1] = v.uv.xyxy; return *k; }\n"];  // both functions use the data cache
    source = [source stringByAppendingString:scratchFunction()];
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:&error];
    if (!library) return FAIL(bug, "%s: library: %s", name, error.localizedDescription.UTF8String);
    id<MTLRenderPipelineState> pipelines[2];
    for (int i = 0; i < 2; i++) {
        MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.vertexFunction = [library newFunctionWithName:i ? @"moved" : @"small"];
        descriptor.fragmentFunction = [library newFunctionWithName:i ? @"scratch" : @"plain"];
        descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        if (!(pipelines[i] = [dev newRenderPipelineStateWithDescriptor:descriptor error:&error])) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);
    }
    MTLTextureDescriptor *description = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    description.usage = MTLTextureUsageRenderTarget;
    description.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:description];
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLBuffer> values = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [[dev newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    for (int i = 0; i < DRAWS; i++) {
        const float vertexValues[4] = {i, 1, 2, 3};
        [encoder setRenderPipelineState:pipelines[i % 2]];
        [encoder setVertexBytes:vertexValues length:sizeof vertexValues atIndex:0];
        [encoder setFragmentBuffer:values offset:0 atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:vertexCount(i)];
    }
    [encoder endEncoding];  // and no commit

    static uint32_t after[DRAWS][kLongest];
    const int found = readCommands(after);
    if (found < DRAWS - 1) return FAIL(bug, "%s: the commands of only %d of %d draws are in this process's memory", name, found, DRAWS - 1);
    int wrong = 0, changes = 0;
    Change example = {NO, NO, 0, 0};
    for (int i = 0; i < DRAWS - 1; i++) {
        const Change change = changeIn(after[i]);
        if (!change.threads) return FAIL(bug, "%s: no pixel shader state before draw %d", name, i + 1);
        changes += change.sendsVertexState;
        if (change.sendsVertexState && !change.isRight && !wrong++) example = change;
    }
    if (wrong) return FAIL(bug, "%s: %d of %d changes send vertex state after a wait without the write (%08x, pixel shader with %u threads)", name, wrong, changes, example.wait, example.threads);
    return PASS(bug, "%s: all %d changes of the vertex shader send the wait it needs", name, changes);
} }
