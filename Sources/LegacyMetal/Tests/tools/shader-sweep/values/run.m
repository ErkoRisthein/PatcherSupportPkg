// runall <GPU> <stage: K V F> <output folder> <file.metal>... : runs each kernel (or the same code as a vertex or fragment function) for 256 inputs and writes the raw results, 4 KB each.
#import <Metal/Metal.h>
enum { kItems = 256, kBytes = 1 << 19, kKept = 4096 };
static void fill(NSString *type, void *bytes) {  // floats: quarters to +-16 and some fractions; integers: random bits, every fourth small
    srandom(17); BOOL f = [type hasPrefix:@"float"], h = [type hasPrefix:@"half"];
    if (f) for (int i = 0; i < kBytes / 4; i++) ((float *)bytes)[i] = (float)(random() % 4097 - 2048) / 128 + (random() % 3 ? 0 : 0.001f);
    else if (h) for (int i = 0; i < kBytes / 2; i++) ((_Float16 *)bytes)[i] = (_Float16)((float)(random() % 1025 - 512) / 64);
    else { int w = [type containsString:@"char"] ? 1 : [type containsString:@"short"] ? 2 : [type containsString:@"long"] ? 8 : 4;
        for (int i = 0; i < kBytes / w; i++) { uint64_t v = (uint64_t)random() << 42 ^ (uint64_t)random() << 21 ^ (uint64_t)random(); if (random() % 4 == 0) v = (int64_t)(random() % 41 - 20); memcpy((char *)bytes + i * w, &v, w); } }
}
int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = nil; for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@(argv[1])]) dev = d;
    const char stage = argv[2][0]; id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLBuffer> in = [dev newBufferWithLength:kBytes options:MTLResourceStorageModeShared], out = [dev newBufferWithLength:kBytes options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:16 height:16 mipmapped:NO]; td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate; id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    for (int i = 4; i < argc; i++) { @autoreleasepool {
        NSString *path = @(argv[i]), *type = path.lastPathComponent.stringByDeletingPathExtension, *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil]; NSError *error = nil;
        NSString *at = @"uint i [[thread_position_in_grid]]) {";
        if (stage != 'K') text = [[text stringByReplacingOccurrencesOfString:@"kernel void " withString:stage == 'V' ? @"vertex void " : @"fragment void "] stringByReplacingOccurrencesOfString:at withString:stage == 'V' ? @"uint i [[vertex_id]]) {" : @"float4 at [[position]]) { uint i = uint(at.y) * 16 + uint(at.x);"];
        text = [text stringByReplacingOccurrencesOfString:@"threadgroup_barrier(mem_flags::mem_none);" withString:@""];
        text = [text stringByAppendingString:@"\nvertex float4 corner(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"];
        id<MTLLibrary> lib = [dev newLibraryWithSource:text options:nil error:&error]; if (!lib) { printf("%s: front end: %s\n", argv[i], error.localizedDescription.UTF8String); return 1; }
        NSMutableData *all = [NSMutableData data]; int n = 0, bad = 0; fill(type, in.contents);
        for (NSString *name in [lib.functionNames sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) { @autoreleasepool {
            if ([name isEqual:@"corner"] || [name isEqual:@"assume"]) continue;
            memset(out.contents, 0, kBytes); id<MTLFunction> f = [lib newFunctionWithName:name]; id<MTLCommandBuffer> c = [q commandBuffer]; BOOL built = NO;
            if (stage == 'K') { id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:f error:&error]; if ((built = p != nil)) { id<MTLComputeCommandEncoder> e = [c computeCommandEncoder]; [e setComputePipelineState:p]; [e setBuffer:out offset:0 atIndex:0]; [e setBuffer:in offset:0 atIndex:1]; [e dispatchThreadgroups:MTLSizeMake(kItems / 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)]; [e endEncoding]; } }
            else { MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new]; d.vertexFunction = stage == 'V' ? f : [lib newFunctionWithName:@"corner"]; if (stage == 'F') d.fragmentFunction = f; d.rasterizationEnabled = stage == 'F'; d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
                id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&error];
                if ((built = p != nil)) { MTLRenderPassDescriptor *r = [MTLRenderPassDescriptor renderPassDescriptor]; r.colorAttachments[0].texture = target; id<MTLRenderCommandEncoder> e = [c renderCommandEncoderWithDescriptor:r]; [e setRenderPipelineState:p];
                    if (stage == 'V') { [e setVertexBuffer:out offset:0 atIndex:0]; [e setVertexBuffer:in offset:0 atIndex:1]; [e drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kItems]; } else { [e setFragmentBuffer:out offset:0 atIndex:0]; [e setFragmentBuffer:in offset:0 atIndex:1]; [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; } [e endEncoding]; } }
            if (built) { [c commit]; [c waitUntilCompleted]; if (c.status == MTLCommandBufferStatusError) { printf("GPU ERROR %s %s: %s\n", type.UTF8String, name.UTF8String, c.error.localizedDescription.UTF8String); return 99; } } else { bad++; printf("BAD %s %s %c: %s\n", type.UTF8String, name.UTF8String, stage, [error.localizedDescription substringToIndex:MIN(110, error.localizedDescription.length)].UTF8String); memset(out.contents, 0xbb, kKept); }
            char label[64] = {0}; strlcpy(label, name.UTF8String, sizeof label); [all appendBytes:label length:sizeof label]; [all appendBytes:out.contents length:kKept]; n++;
        } }
        [all writeToFile:[NSString stringWithFormat:@"%s/%@-%c.bin", argv[3], type, stage] atomically:YES]; printf("DONE %s %c: %d run, %d not built\n", type.UTF8String, stage, n - bad, bad); fflush(stdout);
    } }
    return 0;
}}
