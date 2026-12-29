// s98-placement-heaps: MoltenVK 1.4 puts private Vulkan memory in placement heaps on every GPU but AMD's; family-1 GPUs have none, and
// Metal ended the app (Godot, RetroArch, PPSSPP) at the first allocation. Fix: LegacyMetalCompat's PlacementHeaps.m makes the heap's
// resources separately (LEGACY_METAL_PLACEMENT_HEAPS=0). Checks what MoltenVK does with one: a buffer and a texture placed at
// offsets, written and copied back, makeAliasable, the heap's properties, and that an automatic heap still works. Also what other apps
// do: useHeap: and useHeaps:count: on both encoders, with a kernel that writes the placed buffer. Run in a child, since Metal aborts.
// Argument: GPU name.
#import "repro.h"
#include <sys/wait.h>
#include <unistd.h>

static const char *check(id<MTLDevice> dev) {
    enum { SIZE = 1 << 20, W = 64, H = 32 };
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypePlacement, hd.storageMode = MTLStorageModePrivate, hd.size = SIZE, hd.hazardTrackingMode = MTLHazardTrackingModeTracked;
    id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
    if (!heap) return "the placement heap is nil";
    heap.label = @"s98";
    if (heap.size < SIZE || heap.storageMode != MTLStorageModePrivate || heap.type != MTLHeapTypePlacement) return "the heap's properties are wrong";
    id<MTLBuffer> placed = [heap newBufferWithLength:W * H * 4 options:MTLResourceStorageModePrivate offset:65536];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
    td.storageMode = MTLStorageModePrivate, td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> texture = [heap newTextureWithDescriptor:td offset:131072];
    if (!placed || !texture) return "a placed resource is nil";
    id<MTLBuffer> in = [dev newBufferWithLength:W * H * 4 options:MTLResourceStorageModeShared], out = [dev newBufferWithLength:W * H * 4 options:MTLResourceStorageModeShared];
    for (int i = 0; i < W * H; i++) ((uint32_t *)in.contents)[i] = i * 2654435761u;
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromBuffer:in sourceOffset:0 toBuffer:placed destinationOffset:0 size:W * H * 4];
    [blit copyFromBuffer:placed sourceOffset:0 sourceBytesPerRow:W * 4 sourceBytesPerImage:W * H * 4 sourceSize:MTLSizeMake(W, H, 1)
               toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                 toBuffer:out destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4];
    [blit endEncoding];
    if (!reproRun(cb)) return "the command buffer failed";
    if (memcmp(in.contents, out.contents, W * H * 4)) return "the texels came back wrong";
    id<MTLLibrary> lib = [dev newLibraryWithSource:@"kernel void k(device uint *b [[buffer(0)]], uint i [[thread_position_in_grid]]) { b[i] += i; }" options:nil error:nil];
    id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:nil];
    if (!ps) return "no pipeline";
    const id<MTLHeap> heaps[] = {heap};
    cb = [[dev newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:ps];
    [ce useHeap:heap], [ce useHeaps:heaps count:1];
    [ce setBuffer:placed offset:0 atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake(W * H, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [ce endEncoding];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = [dev newTextureWithDescriptor:td], rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    [re useHeap:heap stages:MTLRenderStageFragment], [re useHeaps:heaps count:1 stages:MTLRenderStageVertex];
    [re endEncoding];
    blit = [cb blitCommandEncoder];
    [blit copyFromBuffer:placed sourceOffset:0 toBuffer:out destinationOffset:0 size:W * H * 4];
    [blit endEncoding];
    if (!reproRun(cb)) return "the command buffer that uses the heap failed";
    for (uint32_t i = 0; i < W * H; i++)
        if (((uint32_t *)out.contents)[i] != i * 2654435761u + i) return "a kernel wrote the placed buffer wrong";
    [placed makeAliasable];
    hd.type = MTLHeapTypeAutomatic;
    id<MTLHeap> automatic = [dev newHeapWithDescriptor:hd];
    if (!automatic || ![automatic newBufferWithLength:4096 options:MTLResourceStorageModePrivate]) return "an automatic heap doesn't work";
    return NULL;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s98-placement-heaps";
    if (argc > 2 && !strcmp(argv[2], "child")) {
        const char *problem = check(reproDevice(argc, argv, ""));
        if (problem) printf("%s\n", problem);
        return problem ? 3 : 0;
    }
    id<MTLDevice> dev = argc > 1 ? reproDevice(argc, argv, "") : MTLCreateSystemDefaultDevice();
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    int fds[2];
    pipe(fds);
    pid_t child = fork();
    if (!child) {
        dup2(fds[1], 1), dup2(fds[1], 2), close(fds[0]);
        execl(argv[0], argv[0], argc > 1 ? argv[1] : name, "child", NULL);
        _exit(127);
    }
    close(fds[1]);
    NSData *said = [[[NSFileHandle alloc] initWithFileDescriptor:fds[0] closeOnDealloc:YES] readDataToEndOfFile];
    int status = 0;
    waitpid(child, &status, 0);
    NSString *text = [[[NSString alloc] initWithData:said encoding:NSUTF8StringEncoding] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    if (WIFSIGNALED(status)) return FAIL(bug, "%s: a placement heap ended the app (signal %d): %s", name, WTERMSIG(status), text.UTF8String);
    if (status) return FAIL(bug, "%s: %s", name, text.UTF8String);
    return PASS(bug, "%s: a buffer and a texture placed in a placement heap hold what was copied to them, encoders can use the heap, and an automatic heap works", name);
}}
