// a52-constants-beside-read-ones: a shader must see what the CPU wrote into a shared buffer, or passed with setBytes, before the commit, also when an earlier
// command buffer has read the same place or the one beside it. GPUs cache constants, and somebody has to clear that cache before the next command buffer.
// On the R9 a fragment function sometimes gets the setFragmentBytes constants of the command buffer before, if that one was finished: 1 in about 1,500.
// Apps do this all the time: each frame's constants lie beside those of the frame before.
// Checks: vertex, fragment and compute functions, with the next number written while the command buffer before may still run, and after it has finished.
// Argument: GPU name.
#import "repro.h"

typedef enum { Vertex, Fragment, Compute, kStages } Stage;
static const char *const kStageNames[] = {"vertex", "fragment", "compute"};
typedef enum { WhileRunning, AfterTheEnd, kMoments } Moment;
static const char *const kMomentNames[] = {"written meanwhile", "written afterwards"};
enum { kNumbers = 1024, kSpread = 7 };
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "struct Corner { float4 position [[position]]; uint number [[flat]]; };\n"
     "vertex Corner corner(uint id [[vertex_id]], constant uint *numbers [[buffer(0)]], constant uint &which [[buffer(1)]]) {\n"
     "    float2 p = float2((id << 1) & 2, id & 2); return {float4(p * 2 - 1, 0, 1), numbers[which]}; }\n"
     "fragment uint fromVertex(Corner in [[stage_in]]) { return in.number; }\n"
     "fragment uint fromFragment(Corner in [[stage_in]], constant uint *numbers [[buffer(0)]], constant uint &which [[buffer(1)]]) { return numbers[which]; }\n"
     "kernel void fromKernel(constant uint *numbers [[buffer(0)]], constant uint &which [[buffer(1)]], device uint *found [[buffer(2)]]) { found[which] = numbers[which]; }\n";

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;
static id<MTLComputePipelineState> kernel;

static uint32_t numberAt(NSUInteger i) { return (uint32_t)(i * kSpread + 1); }  // never 0, which the buffer starts with
static id<MTLRenderPipelineState> newPipeline(NSString *fragment) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"corner"], d.fragmentFunction = [library newFunctionWithName:fragment];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    return [dev newRenderPipelineStateWithDescriptor:d error:nil];
}
static id<MTLTexture> newTarget(void) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kNumbers height:1 mipmapped:NO];
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget;
    return [dev newTextureWithDescriptor:d];
}
static void encodePixel(id<MTLCommandBuffer> cb, id<MTLRenderPipelineState> pipeline, id<MTLTexture> target, id<MTLBuffer> numbers, uint32_t which) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].loadAction = which ? MTLLoadActionLoad : MTLLoadActionClear;
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    [encoder setScissorRect:(MTLScissorRect){which, 0, 1, 1}];
    [encoder setVertexBuffer:numbers offset:0 atIndex:0];
    [encoder setVertexBytes:&which length:sizeof which atIndex:1];
    [encoder setFragmentBuffer:numbers offset:0 atIndex:0];
    [encoder setFragmentBytes:&which length:sizeof which atIndex:1];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
}
static void encodeKernel(id<MTLCommandBuffer> cb, id<MTLBuffer> numbers, uint32_t which, id<MTLBuffer> found) {
    id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
    [encoder setComputePipelineState:kernel];
    [encoder setBuffer:numbers offset:0 atIndex:0];
    [encoder setBytes:&which length:sizeof which atIndex:1];
    [encoder setBuffer:found offset:0 atIndex:2];
    [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [encoder endEncoding];
}
static BOOL copyTarget(id<MTLTexture> target, id<MTLBuffer> found) {
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kNumbers, 1, 1)
                 toBuffer:found destinationOffset:0 destinationBytesPerRow:kNumbers * sizeof(uint32_t) destinationBytesPerImage:kNumbers * sizeof(uint32_t)];
    [blit endEncoding];
    return reproRun(cb);
}
// How many of the numbers the GPU read were old; NSNotFound after a GPU error.
static NSUInteger oldNumbers(Stage stage, Moment moment, id<MTLRenderPipelineState> pipeline) {
    id<MTLBuffer> numbers = [dev newBufferWithLength:kNumbers * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLBuffer> found = [dev newBufferWithLength:kNumbers * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLTexture> target = newTarget();
    id<MTLCommandBuffer> last = nil;
    memset(numbers.contents, 0, numbers.length);
    for (uint32_t i = 0; i < kNumbers; i++) @autoreleasepool {
        ((volatile uint32_t *)numbers.contents)[i] = numberAt(i);
        last = [queue commandBuffer];
        if (stage == Compute) encodeKernel(last, numbers, i, found);
        else encodePixel(last, pipeline, target, numbers, i);
        [last commit];
        if (moment == AfterTheEnd) [last waitUntilCompleted];
    }
    [last waitUntilCompleted];
    if (last.status != MTLCommandBufferStatusCompleted || (stage != Compute && !copyTarget(target, found))) return NSNotFound;
    NSUInteger old = 0;
    for (NSUInteger i = 0; i < kNumbers; i++) old += ((const uint32_t *)found.contents)[i] != numberAt(i);
    return old;
}
int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "a52-constants-beside-read-ones";
    if (!(dev = reproDevice(argc, argv, "AMD"))) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    queue = [dev newCommandQueue];
    library = [dev newLibraryWithSource:kSource options:nil error:nil];
    kernel = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"fromKernel"] error:nil];
    id<MTLRenderPipelineState> pipelines[kStages] = {newPipeline(@"fromVertex"), newPipeline(@"fromFragment")};
    if (!kernel || !pipelines[Vertex] || !pipelines[Fragment]) return FAIL(bug, "%s: no pipeline", name);
    NSMutableString *report = [NSMutableString string];
    NSUInteger wrong = 0;
    for (Stage stage = 0; stage < kStages; stage++) for (Moment moment = 0; moment < kMoments; moment++) @autoreleasepool {
        const NSUInteger old = oldNumbers(stage, moment, pipelines[stage]);
        if (old == NSNotFound) return FAIL(bug, "%s: GPU error in the %s function, %s", name, kStageNames[stage], kMomentNames[moment]);
        wrong += old;
        [report appendFormat:@"%s%s, %s: %lu", report.length ? "; " : "", kStageNames[stage], kMomentNames[moment], old];
    }
    if (wrong) return FAIL(bug, "%s: shaders read old numbers (of %d each): %s", name, kNumbers, report.UTF8String);
    return PASS(bug, "%s: 6 x %d numbers written beside ones already read are all new", name, kNumbers);
}}
