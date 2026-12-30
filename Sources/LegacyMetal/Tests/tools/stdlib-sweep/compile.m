// compile.m <GPU name> <file.metal> <first line> [only]: makes a pipeline state of every shader function in a file by gen.py from that line
// on, or of the one there. "BEGIN <line>
// <function>" comes before each one, so run.sh can go on after one that ends the process; then "OK <function>" or "BAD <function> <error>".
// With values.py's <file>.in it also runs each one on its arguments there, writes the results into <file>.out and says "RAN <function>".
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *functionName(NSString *line) {  // "kernel void f12(...": f12; nil for another line
    NSArray<NSString *> *words = [[line componentsSeparatedByString:@"("][0] componentsSeparatedByString:@" "];
    return words.count == 3 && [words[1] isEqualToString:@"void"] ? words[2] : nil;
}
enum { kItems = 64, kSpan = 4 * 2048, kFirstLine = 3 };  // as in values.py; the lines before the first shader function
static bool run(id<MTLCommandQueue> queue, id state, MTLFunctionType type, const void *in, void *out) {
    id<MTLBuffer> arguments = [queue.device newBufferWithBytes:in length:kSpan options:MTLResourceStorageModeShared];
    id<MTLBuffer> results = [queue.device newBufferWithBytes:out length:kSpan options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    if (type == MTLFunctionTypeKernel) {
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:state];
        [ce setBuffer:arguments offset:0 atIndex:0];
        [ce setBuffer:results offset:0 atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(kItems, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [ce endEncoding];
    } else {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kItems height:1 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = [queue.device newTextureWithDescriptor:td];
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:state];
        if (type == MTLFunctionTypeVertex) {
            [re setVertexBuffer:arguments offset:0 atIndex:0];
            [re setVertexBuffer:results offset:0 atIndex:1];
            [re drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kItems];
        } else {
            [re setFragmentBuffer:arguments offset:0 atIndex:0];
            [re setFragmentBuffer:results offset:0 atIndex:1];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        [re endEncoding];
    }
    [cb commit];
    [cb waitUntilCompleted];
    memcpy(out, results.contents, kSpan);
    return !cb.error;
}
int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 4) return fprintf(stderr, "usage: %s <GPU name> <file.metal> <first line> [only]\n", argv[0]), 2;
    setvbuf(stdout, NULL, _IONBF, 0);
    id<MTLDevice> dev = nil;
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name rangeOfString:@(argv[1]) options:NSCaseInsensitiveSearch].length) dev = d;
    NSError *err = nil;
    NSString *text = [NSString stringWithContentsOfFile:@(argv[2]) encoding:NSUTF8StringEncoding error:&err];
    if (!dev || !text) return printf("NOLIB %s\n", dev ? err.localizedDescription.UTF8String : "no such GPU"), 2;
    NSMutableArray<NSString *> *lines = [[text componentsSeparatedByString:@"\n"] mutableCopy];
    const int start = atoi(argv[3]);
    NSString *base = [@(argv[2]) stringByDeletingPathExtension];
    NSData *in = [NSData dataWithContentsOfFile:[base stringByAppendingString:@".in"]];
    const int out = in ? open([base stringByAppendingString:@".out"].fileSystemRepresentation, O_WRONLY) : -1;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLLibrary> lib = nil;
    // a function the front end refuses is taken out, and the rest compiled again
    // (an error in the compiler's own headers is followed by a note with the line that led there)
    NSRegularExpression *place = [NSRegularExpression regularExpressionWithPattern:@"program_source:(\\d+):\\d+: (?:error|note): ([^\n]*)" options:0 error:nil];
    while (!(lib = [dev newLibraryWithSource:[lines componentsJoinedByString:@"\n"] options:nil error:&err])) {
        NSString *errors = err.localizedDescription;
        int removed = 0;
        for (NSTextCheckingResult *m in [place matchesInString:errors options:0 range:NSMakeRange(0, errors.length)]) {
            NSUInteger line = (NSUInteger)[errors substringWithRange:[m rangeAtIndex:1]].integerValue - 1;
            NSString *name = line < lines.count ? functionName(lines[line]) : nil;
            if (!name) continue;  // among others a line taken out already
            if (!start && argc < 5) printf("FRONTEND %s %s\n", name.UTF8String, [errors substringWithRange:[m rangeAtIndex:2]].UTF8String);
            lines[line] = @"", removed++;
        }
        if (!removed) return printf("NOLIB %s\n", errors.UTF8String), 2;
    }
    for (NSUInteger line = (NSUInteger)start; line < (argc > 4 ? (NSUInteger)start + 1 : lines.count); line++) @autoreleasepool {
        NSString *name = functionName(lines[line]);
        if (!name) continue;
        printf("BEGIN %lu %s\n", (unsigned long)line, name.UTF8String);
        id<MTLFunction> function = [lib newFunctionWithName:name];
        id state = nil;
        if (function.functionType == MTLFunctionTypeKernel) state = [dev newComputePipelineStateWithFunction:function error:&err];
        else {
            const bool isVertex = function.functionType == MTLFunctionTypeVertex;
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = isVertex ? function : [lib newFunctionWithName:@"wholeTarget"];
            pd.fragmentFunction = isVertex ? nil : function;
            pd.rasterizationEnabled = !isVertex;
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            state = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        }
        const NSUInteger offset = (line - kFirstLine) * kSpan;
        if (state && out >= 0 && offset + kSpan <= in.length) {
            static uint8_t results[kSpan];
            memset(results, 0xa5, sizeof results);
            const bool ran = run(queue, state, function.functionType, (const uint8_t *)in.bytes + offset, results);
            if (ran && pwrite(out, results, sizeof results, (off_t)offset) == kSpan) printf("RAN %s\n", name.UTF8String);
        }
        if (state) printf("OK %s\n", name.UTF8String);
        else printf("BAD %s %s\n", name.UTF8String, [err.localizedDescription componentsSeparatedByString:@"\n"][0].UTF8String);
    }
    printf("END\n");
}}
