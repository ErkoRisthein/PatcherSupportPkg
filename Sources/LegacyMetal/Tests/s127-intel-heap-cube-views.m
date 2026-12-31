// s127-intel-heap-cube-views: a compute kernel must reach every face of a cube from a heap through a 2D or 2D-array view. Ivy Bridge's and Haswell's kernel
// driver took the heap for a texture with one face: kernels that used faces 1 to 5 ended in a GPU error ("Internal Error"), and everything
// after them in the command buffer was lost. Fix: LegacyMetalCompat/IntelTextures.m. Checks: a kernel reads each face through a view and
// writes it through another one; a copy later in the same command buffer finds what it wrote, there and nowhere else. Cubes and cube arrays,
// in levels 0 and 1, from a heap and without one. Argument: GPU name.
#import "repro.h"

enum { kSize = 24, kBytesPerRow = 256, kLevels = 2 };
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void flat2D(texture2d<float, access::read> from [[texture(0)]], texture2d<float, access::write> to [[texture(1)]], uint2 at [[thread_position_in_grid]]) {\n"
    "    if (at.x < to.get_width() && at.y < to.get_height()) to.write(from.read(at) + 0.25, at);\n}\n"
    "kernel void flatArray(texture2d_array<float, access::read> from [[texture(0)]], texture2d_array<float, access::write> to [[texture(1)]], uint2 at [[thread_position_in_grid]]) {\n"
    "    if (at.x < to.get_width() && at.y < to.get_height()) to.write(from.read(at, 0) + 0.25, at, 0);\n}\n";

typedef struct { MTLTextureType cube, view; BOOL inHeap; NSUInteger level, slice; } Case;

static NSString *describe(const Case *c) {
    return [NSString stringWithFormat:@"slice %lu, level %lu of a cube%s %s, through a 2D%s view", c->slice, c->level, c->cube == MTLTextureTypeCube ? "" : " array",
                                      c->inHeap ? "from a heap" : "without a heap", c->view == MTLTextureType2D ? "" : "-array"];
}
static NSUInteger sliceCount(const Case *c) { return c->cube == MTLTextureTypeCube ? 6 : 12; }
static float cleared(NSUInteger slice) { return slice / 16.f; }

// The heap has to live as long as its texture is used: the caller keeps it.
static id<MTLTexture> newCube(id<MTLDevice> dev, const Case *c, id<MTLHeap> *heap) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = c->cube, d.pixelFormat = MTLPixelFormatR32Float, d.width = d.height = kSize, d.mipmapLevelCount = kLevels;
    if (c->cube == MTLTextureTypeCubeArray) d.arrayLength = 2;
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    if (!c->inHeap) return [dev newTextureWithDescriptor:d];
    MTLHeapDescriptor *size = [MTLHeapDescriptor new];
    size.size = [dev heapTextureSizeAndAlignWithDescriptor:d].size, size.storageMode = MTLStorageModePrivate, size.hazardTrackingMode = MTLHazardTrackingModeTracked;
    *heap = [dev newHeapWithDescriptor:size];
    return [*heap newTextureWithDescriptor:d];
}
static id<MTLTexture> flatView(id<MTLTexture> texture, const Case *c) {
    return [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:c->view levels:NSMakeRange(c->level, 1) slices:NSMakeRange(c->slice, 1)];
}
static void clearSlices(id<MTLCommandBuffer> cb, id<MTLTexture> texture, const Case *c) {
    for (NSUInteger slice = 0; slice < sliceCount(c); slice++) {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        MTLRenderPassColorAttachmentDescriptor *color = pass.colorAttachments[0];
        color.texture = texture, color.level = c->level, color.slice = slice, color.clearColor = MTLClearColorMake(cleared(slice), 0, 0, 0);
        color.loadAction = MTLLoadActionClear, color.storeAction = MTLStoreActionStore;
        [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
    }
}
static NSString *whatIsWrong(id<MTLCommandQueue> queue, const Case *c, id<MTLComputePipelineState> kernel) {
    id<MTLHeap> fromHeap, toHeap;
    id<MTLTexture> from = newCube(queue.device, c, &fromHeap), to = newCube(queue.device, c, &toHeap);
    if (!from || !to) return @"no texture";
    const NSUInteger size = kSize >> c->level, bytes = kBytesPerRow * size;
    id<MTLBuffer> out = [queue.device newBufferWithLength:bytes * sliceCount(c) options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    clearSlices(cb, from, c);
    clearSlices(cb, to, c);
    id<MTLComputeCommandEncoder> compute = [cb computeCommandEncoder];
    [compute setComputePipelineState:kernel];
    [compute setTexture:flatView(from, c) atIndex:0];
    [compute setTexture:flatView(to, c) atIndex:1];
    [compute dispatchThreadgroups:MTLSizeMake((size + 7) / 8, (size + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [compute endEncoding];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    for (NSUInteger slice = 0; slice < sliceCount(c); slice++)
        [blit copyFromTexture:to sourceSlice:slice sourceLevel:c->level sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(size, size, 1) toBuffer:out
            destinationOffset:slice * bytes destinationBytesPerRow:kBytesPerRow destinationBytesPerImage:bytes];
    [blit endEncoding];
    if (!reproRun(cb)) return cb.error.localizedDescription ?: @"the commands failed";
    for (NSUInteger slice = 0; slice < sliceCount(c); slice++) for (NSUInteger y = 0; y < size; y++) for (NSUInteger x = 0; x < size; x++) {
        const float got = ((const float *)((const char *)out.contents + slice * bytes + y * kBytesPerRow))[x];
        const float want = cleared(slice) + (slice == c->slice ? 0.25f : 0);
        if (fabsf(got - want) > 1e-6f) return [NSString stringWithFormat:@"(%lu,%lu) of slice %lu is %g, want %g", x, y, slice, got, want];
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s127-intel-heap-cube-views";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    const MTLTextureType cubes[] = {MTLTextureTypeCube, MTLTextureTypeCubeArray}, views[] = {MTLTextureType2D, MTLTextureType2DArray};
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (int v = 0; v < 2; v++) {
        id<MTLComputePipelineState> kernel = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:v ? @"flatArray" : @"flat2D"] error:&error];
        if (!kernel) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        for (int k = 0; k < 2; k++) for (int inHeap = 0; inHeap < 2; inHeap++) for (NSUInteger level = 0; level < kLevels; level++)
        for (NSUInteger slice = 0; slice < (k ? 12 : 6); slice++, checks++) @autoreleasepool {
            const Case c = {cubes[k], views[v], inHeap, level, slice};
            NSString *wrong = whatIsWrong(queue, &c, kernel);
            if (wrong && !failures++) first = [NSString stringWithFormat:@"%@: %@", describe(&c), wrong];
        }
    }
    if (failures) return FAIL(bug, "%s: %d of %d wrong, first %s", name, failures, checks, first.UTF8String);
    return PASS(bug, "%s: kernels read and wrote %d faces of cubes through flat views", name, checks);
}}
