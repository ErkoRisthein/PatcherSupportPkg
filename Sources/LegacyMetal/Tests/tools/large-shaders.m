// large-shaders <GPU name> [size...]: how long large shaders of several shapes take to compile (results are not looked at). To compare with plain OCLP.
#import "repro.h"
static NSString *body(NSString *shape, int count) {
    NSMutableString *s = [NSMutableString string];
    for (int i = 0; i < count; i++) {
        if ([shape isEqual:@"ifs that store"]) [s appendFormat:@"if (c[t + %d] > %d) { b[t + %d] = v; v = sin(v + %d.0); }\n", i, i & 7, i + 1, i];
        if ([shape isEqual:@"ifs"]) [s appendFormat:@"if (c[t + %d] > %d) v = sin(v + %d.0) * v;\n", i, i & 7, i];
        if ([shape isEqual:@"loads and stores"]) [s appendFormat:@"b[c[t + %d]] = v; v += b[t + %d] * %d.5;\n", i, i, i];
        if ([shape isEqual:@"arithmetic"]) [s appendFormat:@"v = fma(v, w, %d.25); w = (w + v) * %d.5;\n", i, i + 1];
        if ([shape isEqual:@"loops"]) [s appendFormat:@"for (int j = 0; j < c[%d]; j++) { v = v * w + %d.5; if (v > w) break; }\n", i, i];
        if ([shape isEqual:@"private array"]) [s appendFormat:@"p[c[t + %d] & 15] = v; v += p[(c[%d] + %d) & 15];\n", i, i, i];
        if ([shape isEqual:@"switch"]) [s appendFormat:@"%@case %d: v = sin(v) * %d.5; w += b[%d]; break;\n%@", i ? @"" : @"switch (c[t]) {\n", i, i, i, i == count - 1 ? @"}\n" : @""];
    }
    return s;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel"); if (!dev) return 1; setvbuf(stdout, NULL, _IONBF, 0); const char *limit = getenv("STOP_AFTER"); double stop = limit ? atof(limit) : 6;
        printf("%s\n", dev.name.UTF8String);
        for (NSString *shape in @[@"ifs that store", @"ifs", @"loads and stores", @"arithmetic", @"loops", @"private array", @"switch"]) {
            printf("  %-17s", shape.UTF8String);
            for (int k = 2; k < argc; k++) {
                NSString *src = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nkernel void k(device float *b [[buffer(0)]], device int *c [[buffer(1)]], uint t [[thread_position_in_grid]]) { float v = b[t], w = b[t + 1]; float p[16]; for (int i = 0; i < 16; i++) p[i] = b[i];\n%@b[t] = v + w + p[c[t] & 15]; }\n", reproUniqueComment(), body(shape, atoi(argv[k]))];
                NSError *e = nil; id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e]; if (!lib) { puts(e.description.UTF8String); return 1; } id<MTLFunction> f = [lib newFunctionWithName:@"k"];
                NSDate *start = NSDate.date; id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:f error:&e]; double took = -start.timeIntervalSinceNow;
                printf(" %5s: %6.2f s%s", argv[k], took, p ? "" : " FAILED"); if (took > stop) break;
            }
            puts("");
        }
    }
    return 0;
}
