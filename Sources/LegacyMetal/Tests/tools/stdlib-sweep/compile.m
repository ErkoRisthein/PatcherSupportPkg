// compile.m <GPU name> <file.metal> <first line> [only]: makes a pipeline state of every shader function in a file by gen.py from that line
// on, or of the one there. "BEGIN <line>
// <function>" comes before each one, so run.sh can go on after one that ends the process; then "OK <function>" or "BAD <function> <error>".
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *functionName(NSString *line) {  // "kernel void f12(...": f12; nil for another line
    NSArray<NSString *> *words = [[line componentsSeparatedByString:@"("][0] componentsSeparatedByString:@" "];
    return words.count == 3 && [words[1] isEqualToString:@"void"] ? words[2] : nil;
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
    id<MTLLibrary> lib = nil;
    // a function the front end refuses is taken out, and the rest compiled again
    NSRegularExpression *place = [NSRegularExpression regularExpressionWithPattern:@"program_source:(\\d+):\\d+: error: ([^\n]*)" options:0 error:nil];
    while (!(lib = [dev newLibraryWithSource:[lines componentsJoinedByString:@"\n"] options:nil error:&err])) {
        NSString *errors = err.localizedDescription;
        int removed = 0;
        for (NSTextCheckingResult *m in [place matchesInString:errors options:0 range:NSMakeRange(0, errors.length)]) {
            NSUInteger line = (NSUInteger)[errors substringWithRange:[m rangeAtIndex:1]].integerValue - 1;
            NSString *name = line < lines.count ? functionName(lines[line]) : nil;
            if (!name) continue;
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
        if (state) printf("OK %s\n", name.UTF8String);
        else printf("BAD %s %s\n", name.UTF8String, [err.localizedDescription componentsSeparatedByString:@"\n"][0].UTF8String);
    }
    printf("END\n");
}}
