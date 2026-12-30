// large-shaders <GPU name> [size...]: how long large shaders of several shapes take to compile, as kernels and as pixel shaders (results are not looked at).
// To compare with plain OCLP. STOP_AFTER: seconds after which a shape isn't made any larger.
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
        for (int pixels = 0; pixels < 2; pixels++) for (NSString *shape in @[@"ifs that store", @"ifs", @"loads and stores", @"arithmetic", @"loops", @"private array", @"switch"]) {
            printf("  %-7s %-17s", pixels ? "pixels" : "kernel", shape.UTF8String);
            for (int k = 2; k < argc; k++) {
                NSString *start = pixels ? @"fragment float4 k(float4 position [[position]], device float *b [[buffer(0)]], device int *c [[buffer(1)]]) { uint t = uint(position.x);" : @"kernel void k(device float *b [[buffer(0)]], device int *c [[buffer(1)]], uint t [[thread_position_in_grid]]) {";
                NSString *end = pixels ? @"return float4(v, w, p[c[t] & 15], 1); }\n" : @"b[t] = v + w + p[c[t] & 15]; }\n";
                NSString *src = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\nvertex float4 whole(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n%@ float v = b[t], w = b[t + 1]; float p[16]; for (int i = 0; i < 16; i++) p[i] = b[i];\n%@%@", reproUniqueComment(), start, body(shape, atoi(argv[k])), end];
                NSError *e = nil; id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e]; if (!lib) { puts(e.description.UTF8String); return 1; } id<MTLFunction> f = [lib newFunctionWithName:@"k"];
                MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new]; d.vertexFunction = [lib newFunctionWithName:@"whole"]; d.fragmentFunction = pixels ? f : nil; d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
                NSDate *before = NSDate.date; id p = pixels ? (id)[dev newRenderPipelineStateWithDescriptor:d error:&e] : [dev newComputePipelineStateWithFunction:f error:&e]; double took = -before.timeIntervalSinceNow;
                printf(" %5s: %6.2f s%s", argv[k], took, p ? "" : " FAILED"); if (took > stop) break;
            }
            puts("");
        }
    }
    return 0;
}
