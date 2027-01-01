// shapes.m <library> <GPU> [function]: runs each kernel of shapes.metal over the same 512 threads; prints the function and a line per thread, or the error. First an edge-value half, then pseudo-random
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
enum { N = 512 };
int main(int c, char **v) { @autoreleasepool {
    id<MTLDevice> d = nil; for (id<MTLDevice> x in MTLCopyAllDevices()) if ([x.name containsString:@(v[2])]) d = x; if (!d) { puts("no such GPU"); return 2; }
    NSError *e = nil; id<MTLLibrary> l = [d newLibraryWithURL:[NSURL fileURLWithPath:@(v[1])] error:&e]; if (!l) { puts(e.description.UTF8String); return 2; }
    const BOOL onlyBuild = getenv("BUILD") != NULL; id<MTLCommandQueue> q = [d newCommandQueue];
    id<MTLBuffer> in = [d newBufferWithLength:N * 32 options:0], out = [d newBufferWithLength:N * 32 options:0]; uint32_t *w = in.contents, x = 2463534242u;
    static const uint32_t kEdges[] = {0, 1, 2, 3, 5, 7, 31, 32, 255, 256, 65535, 65536, 0x7fffffff, 0x80000000, 0x80000001, 0xffffffff, 0xfffffffe, 0xffff0000, 97, 122, 1000000};
    for (int i = 0; i < N * 8; i++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; w[i] = i < N * 4 ? kEdges[(x >> 8) % 21] : x; }
    for (NSString *name in [l.functionNames sortedArrayUsingSelector:@selector(compare:)]) { if (c > 3 && ![name isEqualToString:@(v[3])]) continue;
        e = nil; printf("== %s", name.UTF8String); fflush(stdout); id<MTLComputePipelineState> p = [d newComputePipelineStateWithFunction:[l newFunctionWithName:name] error:&e]; if (!p) { printf(" NOT BUILT: %s\n", [[e.localizedDescription componentsSeparatedByString:@"\n"] componentsJoinedByString:@" "].UTF8String); continue; }
        puts(onlyBuild ? " built" : ""); if (onlyBuild) continue; memset(out.contents, 0xee, out.length);
        id<MTLCommandBuffer> b = [q commandBuffer]; id<MTLComputeCommandEncoder> k = [b computeCommandEncoder]; [k setComputePipelineState:p]; [k setBuffer:in offset:0 atIndex:0]; [k setBuffer:out offset:0 atIndex:1]; [k setThreadgroupMemoryLength:512 atIndex:0]; [k setThreadgroupMemoryLength:64 atIndex:1];
        [k dispatchThreadgroups:MTLSizeMake(N / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)]; [k endEncoding]; [b commit]; [b waitUntilCompleted]; if (b.status != MTLCommandBufferStatusCompleted) { printf("GPU ERROR: %s\n", b.error.description.UTF8String); return 99; }
        const int32_t *o = out.contents; for (int i = 0; i < N; i++) { printf("%d:", i); for (int j = 0; j < 8; j++) printf(" %08x", (uint32_t)o[i * 8 + j]); puts(""); } fflush(stdout); }
    return 0; } }
