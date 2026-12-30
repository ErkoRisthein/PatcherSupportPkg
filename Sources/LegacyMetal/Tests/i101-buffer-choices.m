// i101-buffer-choices: `c ? a[i] : b[j]` must read the buffer that was chosen.
// The front end makes one load through a chosen pointer of it. In vertex and fragment functions Intel's plugin names an access's buffer when it
// compiles the shader, and always named the first one, so b[j] read a[j]. In kernels it loops over the buffers the threads chose; now and then
// that loop never ended and the GPU was reset, and pointers swapped in a loop read the wrong buffer (INTEL_BUFFER_CHOICE_FIX).
// Checks: 20 ways to choose between two or three buffers for loads, stores and atomics, in kernel, vertex and fragment functions, 1024 elements
// each; the first three in kernels 40 times. Argument: GPU name.
#import "repro.h"

static const char *const bug = "i101-buffer-choices";
enum { kSide = 32, kCount = kSide * kSide, kElements = 4096, kOftenRun = 3, kKernelRuns = 40 };
enum { kA, kB, kC, kPick, kAt, kAt2, kWrittenA, kWrittenB, kConstantA, kConstantB, kOut };  // buffer indices
typedef enum { kKernel, kVertex, kFragment, kStages } Stage;
static const char *const kStageNames[kStages] = {"kernel", "vertex", "fragment"};

typedef struct { int i, pick, at, at2; } Element;
static int a(int n) { return 100000 + n; }  // element n of each buffer
static int b(int n) { return 200000 + n; }
static int c(int n) { return 300000 + n; }
static int ownIndex(Element e) { return e.pick == 0 ? a(e.at) : b(e.at2); }
static int sameIndex(Element e) { return e.pick == 0 ? a(e.at) : b(e.at); }
static int plainIndex(Element e) { return e.pick == 0 ? a(e.i) : b(e.i + 1); }
static int bothIndices(Element e) { return e.pick == 0 ? a(e.at) + a(e.at2) : b(e.at) + b(e.at2); }
static int ofThree(Element e) { return e.pick == 0 ? a(e.at) : e.pick == 1 ? b(e.at2) : c(e.at + 1); }
static int secondOfFour(Element e) { return e.pick == 0 ? a((e.at & ~3) + 1) : b((e.at2 & ~3) + 1); }
static int firstOrThirdOfFour(Element e) { return e.pick == 0 ? a(e.at & ~3) : b((e.at2 & ~3) + 2); }
static int inOneBuffer(Element e) { return e.pick == 0 ? a(e.at) : a(e.at2 + 1024); }
static int inTurns(Element e) {
    int sum = 0;
    for (int k = 0; k <= e.pick; k++) sum += (k & 1 ? b(e.at + k) : a(e.at + k)) - 100000;
    return sum;
}

static int pickedInLoop(Element e) {
    int sum = 0;
    for (int k = 0, n = 0; k < e.at % 9; k++) {
        sum += a(n);
        n = sum & 1 ? n + 3 : k;
    }
    return sum;
}

typedef struct { const char *name, *body; int (*want)(Element); } Choice;  // no want: at[i] goes to element i of the written buffer that was chosen
static const Choice kChoices[] = {
    {"?: of two loads", "got = pick[i] == 0 ? a[at[i]] : b[at2[i]];", ownIndex},
    {"?:, plain indices", "got = pick[i] == 0 ? a[i] : b[i + 1];", plainIndex},
    {"stores through a chosen pointer", "device int *p = pick[i] == 0 ? writtenA : writtenB; p[i] = at[i];", NULL},
    {"if and else", "if (pick[i] == 0) { int k = at[i]; got = a[k]; } else { int k = at2[i]; got = b[k]; }", ownIndex},
    {"a chosen pointer", "device const int *p = pick[i] == 0 ? a : b; got = p[at[i]];", sameIndex},
    {"two loads through a chosen pointer", "device const int *p = pick[i] == 0 ? a : b; got = p[at[i]] + p[at2[i]];", bothIndices},
    {"three buffers", "if (pick[i] == 0) got = a[at[i]]; else if (pick[i] == 1) got = b[at2[i]]; else got = c[at[i] + 1];", ofThree},
    {"a switch", "switch (pick[i]) { case 0: got = a[at[i]]; break; case 1: got = b[at2[i]]; break; default: got = c[at[i] + 1]; }", ofThree},
    {"pointers swapped in a loop", "device const int *p = a, *q = b; for (int k = 0; k <= pick[i]; k++) { got += p[at[i] + k] - 100000; device const int *t = p; p = q; q = t; }", inTurns},
    {"constant buffers", "got = pick[i] == 0 ? constantA[at[i]] : constantB[at2[i]];", ownIndex},
    {"a chosen constant pointer", "constant int *p = pick[i] == 0 ? constantA : constantB; got = p[at[i]];", sameIndex},
    {"float4", "device const float4 *va = (device const float4 *)a, *vb = (device const float4 *)b; got = as_type<int>((pick[i] == 0 ? va[at[i] >> 2] : vb[at2[i] >> 2]).y);", secondOfFour},
    {"struct fields", "device const Four *sa = (device const Four *)a, *sb = (device const Four *)b; got = pick[i] == 0 ? sa[at[i] >> 2].x : sb[at2[i] >> 2].z;", firstOrThirdOfFour},
    {"a function called for each", "got = pick[i] == 0 ? load(a, at[i]) : load(b, at2[i]);", ownIndex},
    {"a function given a chosen pointer", "got = load(pick[i] == 0 ? a : b, at[i]);", sameIndex},
    {"a pointer picked again in a loop", "device const int *p = a; for (int k = 0; k < at[i] % 9; k++) { got += *p; p = got & 1 ? p + 3 : a + k; }", pickedInLoop},
    {"one buffer", "got = pick[i] == 0 ? a[at[i]] : a[at2[i] + 1024];", inOneBuffer},
    {"stores", "if (pick[i] == 0) writtenA[i] = at[i]; else writtenB[i] = at[i];", NULL},
    {"atomic adds", "if (pick[i] == 0) atomic_fetch_add_explicit((device atomic_int *)writtenA + i, at[i], memory_order_relaxed);"
                    " else atomic_fetch_add_explicit((device atomic_int *)writtenB + i, at[i], memory_order_relaxed);", NULL},
    {"atomic adds through a chosen pointer", "device atomic_int *p = (device atomic_int *)(pick[i] == 0 ? writtenA : writtenB); atomic_fetch_add_explicit(p + i, at[i], memory_order_relaxed);", NULL},
};
enum { kChoiceCount = sizeof kChoices / sizeof *kChoices };

static id<MTLLibrary> makeLibrary(id<MTLDevice> dev, const Choice *choice, NSError **err) {
    NSString *source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nstruct Four { int x, y, z, w; };\n"
        "__attribute__((noinline)) int load(device const int *p, int i) { return p[i]; }\n"
        "#define READ device const int *a [[buffer(0)]], device const int *b [[buffer(1)]], device const int *c [[buffer(2)]], device const int *pick [[buffer(3)]], \\\n"
        "    device const int *at [[buffer(4)]], device const int *at2 [[buffer(5)]], constant int *constantA [[buffer(8)]], constant int *constantB [[buffer(9)]]\n"
        "#define WRITTEN device int *writtenA [[buffer(6)]], device int *writtenB [[buffer(7)]]\n"
        "#define CHOOSE int got = 0; %s\n"
        "kernel void k(uint i [[thread_position_in_grid]], device int *out [[buffer(10)]], READ, WRITTEN) { CHOOSE out[i] = got; }\n"
        "vertex float4 all(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment int f(float4 at_ [[position]], READ, WRITTEN) { int i = int(at_.y) * 32 + int(at_.x); CHOOSE return got; }\n"
        "struct Point { float4 at [[position]]; float size [[point_size]]; int got [[flat]]; };\n"
        "fragment int gotten(Point p [[stage_in]]) { return p.got; }\n"
        "%s", reproUniqueComment(), choice->body, !choice->want ? "" :
        "vertex Point v(uint i [[vertex_id]], READ) { CHOOSE return {float4((float(i & 31) + 0.5) / 16 - 1, 1 - (float(i >> 5) + 0.5) / 16, 0, 1), 1, got}; }\n"];
    return [dev newLibraryWithSource:source options:nil error:err];
}
static bool runKernel(id<MTLCommandQueue> queue, id<MTLLibrary> library, NSArray<id<MTLBuffer>> *buffers, NSError **err) {
    id<MTLComputePipelineState> pipeline = [queue.device newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:err];
    if (!pipeline) return false;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    for (NSUInteger k = 0; k < buffers.count; k++) [encoder setBuffer:buffers[k] offset:0 atIndex:k];
    [encoder dispatchThreads:MTLSizeMake(kCount, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    [encoder endEncoding];
    return reproRun(cb);
}
// Element i is pixel i of a kSide x kSide target: one point per element, or one triangle over all of them
static bool runDraw(id<MTLCommandQueue> queue, id<MTLLibrary> library, Stage stage, NSArray<id<MTLBuffer>> *buffers, NSError **err) {
    id<MTLDevice> dev = queue.device;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [library newFunctionWithName:stage == kVertex ? @"v" : @"all"];
    pd.fragmentFunction = [library newFunctionWithName:stage == kVertex ? @"gotten" : @"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Sint;
    id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:pd error:err];
    if (!pipeline) return false;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Sint width:kSide height:kSide mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    for (NSUInteger k = 0; k < kOut; k++) {
        if (stage == kVertex) [encoder setVertexBuffer:buffers[k] offset:0 atIndex:k];
        else [encoder setFragmentBuffer:buffers[k] offset:0 atIndex:k];
    }
    if (stage == kVertex) [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kCount];
    else [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
                 toBuffer:buffers[kOut] destinationOffset:0 destinationBytesPerRow:kSide * 4 destinationBytesPerImage:kCount * 4];
    [blit endEncoding];
    return reproRun(cb);
}
static int countWrong(const Choice *choice, NSArray<id<MTLBuffer>> *buffers) {
    const int *pick = buffers[kPick].contents, *at = buffers[kAt].contents, *at2 = buffers[kAt2].contents;
    const int *writtenA = buffers[kWrittenA].contents, *writtenB = buffers[kWrittenB].contents, *out = buffers[kOut].contents;
    int wrong = 0;
    for (int i = 0; i < kCount; i++) {
        Element e = {i, pick[i], at[i], at2[i]};
        if (choice->want) wrong += out[i] != choice->want(e);
        else wrong += writtenA[i] != (e.pick == 0 ? e.at : 0) || writtenB[i] != (e.pick == 0 ? 0 : e.at);
    }
    return wrong;
}
static NSArray<id<MTLBuffer>> *makeBuffers(id<MTLDevice> dev) {
    NSMutableArray<id<MTLBuffer>> *buffers = [NSMutableArray array];
    for (int k = 0; k <= kOut; k++) [buffers addObject:[dev newBufferWithLength:kElements * sizeof(int) options:0]];
    buffers[kConstantA] = buffers[kA], buffers[kConstantB] = buffers[kB];
    int *elements[kOut + 1];
    for (int k = 0; k <= kOut; k++) elements[k] = buffers[k].contents;
    srandom(7);
    for (int n = 0; n < kElements; n++) {
        elements[kA][n] = a(n), elements[kB][n] = b(n), elements[kC][n] = c(n);
        elements[kPick][n] = random() % 3, elements[kAt][n] = random() % 1024, elements[kAt2][n] = random() % 1024;
    }
    return buffers;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        NSArray<id<MTLBuffer>> *buffers = makeBuffers(dev);
        int tried = 0, wrongOnes = 0;
        NSString *first = nil;
        for (const Choice *choice = kChoices; choice < kChoices + kChoiceCount; choice++) {
            for (int stage = 0; stage < kStages; stage++) {
                if (stage == kVertex && !choice->want) continue;
                for (int run = 0; run < (stage == kKernel && choice < kChoices + kOftenRun ? kKernelRuns : 1); run++) @autoreleasepool {
                    NSError *err = nil;
                    id<MTLLibrary> library = makeLibrary(dev, choice, &err);
                    if (!library) return FAIL(bug, "%s: %s", choice->name, err.localizedDescription.UTF8String);
                    memset(buffers[kWrittenA].contents, 0, kElements * sizeof(int));
                    memset(buffers[kWrittenB].contents, 0, kElements * sizeof(int));
                    bool ran = stage == kKernel ? runKernel(queue, library, buffers, &err) : runDraw(queue, library, stage, buffers, &err);
                    if (!ran) return FAIL(bug, "%s: %s in a %s function, run %d: %s", name, choice->name, kStageNames[stage], run, err ? err.localizedDescription.UTF8String : "the command buffer failed");
                    int wrong = countWrong(choice, buffers);
                    tried++;
                    if (wrong && !wrongOnes++) first = [NSString stringWithFormat:@"%s in a %s function, %d of %d elements", choice->name, kStageNames[stage], wrong, kCount];
                }
            }
        }
        if (wrongOnes) return FAIL(bug, "%s: %d of %d shaders used the wrong buffer, first %s", name, wrongOnes, tried, first.UTF8String);
        return PASS(bug, "%s: %d shaders used the buffer that was chosen", name, tried);
    }
}
