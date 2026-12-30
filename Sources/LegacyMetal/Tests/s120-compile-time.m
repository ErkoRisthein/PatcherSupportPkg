// s120-compile-time: a shader four times as long may not take many times as long to compile. Looking for loads that need care, the Intel
// adapter compared every access with every other one on every path: 250 ifs in a row took 17 seconds on an Iris Pro, 500 didn't finish.
// Checks: kernels of 60 and of 240 ifs, ifs that store, loops, loads and stores, and switch cases. Argument: GPU name.
#import "repro.h"

typedef enum { kIfs, kIfsThatStore, kLoops, kLoadsAndStores, kSwitchCases, kShapes } Shape;
static const char *const kShapeNames[] = {"ifs", "ifs that store", "loops", "loads and stores", "switch cases"};
enum { kFewParts = 60, kManyParts = 4 * kFewParts, kMostTimesAsLong = 12 };
static const double kNeverTooLong = 2, kFromTheCache = 0.003;  // seconds

static NSString *part(Shape shape, int i) {
    switch (shape) {
        case kIfs: return [NSString stringWithFormat:@"if (c[t + %d] > %d) v = sin(v + %d.0) * v;\n", i, i & 7, i];
        case kIfsThatStore: return [NSString stringWithFormat:@"if (c[t + %d] > %d) { b[t + %d] = v; v = sin(v + %d.0); }\n", i, i & 7, i + 1, i];
        case kLoops: return [NSString stringWithFormat:@"for (int j = 0; j < c[%d]; j++) { v = v * w + %d.5; if (v > w) break; }\n", i, i];
        case kLoadsAndStores: return [NSString stringWithFormat:@"b[c[t + %d]] = v; v += b[t + %d] * %d.5;\n", i, i, i];
        default: return [NSString stringWithFormat:@"case %d: v = sin(v) * %d.5; w += b[%d]; break;\n", i, i, i];
    }
}
static NSString *kernelOf(Shape shape, int parts) {
    NSMutableString *body = [NSMutableString string];
    for (int i = 0; i < parts; i++) [body appendString:part(shape, i)];
    if (shape == kSwitchCases) body = [NSMutableString stringWithFormat:@"switch (c[t]) {\n%@}\n", body];
    const uint32_t newInEveryTry = arc4random();  // or the pipeline comes from Metal's cache, which goes by the compiled code
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
                                      "kernel void k(device float *b [[buffer(0)]], device int *c [[buffer(1)]], uint t [[thread_position_in_grid]]) {\n"
                                      "float v = b[t] + as_type<float>(%uu), w = b[t + 1];\n%@b[t] = v + w; }\n", newInEveryTry, body];
}
static double secondsToCompile(id<MTLDevice> dev, Shape shape, int parts) {  // -1: it doesn't
    id<MTLLibrary> library = [dev newLibraryWithSource:kernelOf(shape, parts) options:nil error:NULL];
    id<MTLFunction> kernel = [library newFunctionWithName:@"k"];
    NSDate *start = NSDate.date;
    id<MTLComputePipelineState> pipeline = kernel ? [dev newComputePipelineStateWithFunction:kernel error:NULL] : nil;
    return pipeline ? -start.timeIntervalSinceNow : -1;
}
static double fewestSeconds(id<MTLDevice> dev, Shape shape, int parts) {  // of two tries: other programs can slow one down
    double first = secondsToCompile(dev, shape, parts);
    return first < 0 || first > 2 * kNeverTooLong ? first : MIN(first, secondsToCompile(dev, shape, parts));
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "s120-compile-time";
        id<MTLDevice> dev = reproDevice(argc, argv, NULL);
        if (!dev) return SKIP(bug, "no GPU of that name");
        NSMutableArray *slow = [NSMutableArray array], *all = [NSMutableArray array];
        secondsToCompile(dev, kIfs, 1);  // starts the compiler
        for (Shape shape = 0; shape < kShapes; shape++) @autoreleasepool {
            double few = fewestSeconds(dev, shape, kFewParts), many = fewestSeconds(dev, shape, kManyParts);
            if (few < 0 || many < 0) return FAIL(bug, "%s: %s don't compile", dev.name.UTF8String, kShapeNames[shape]);
            if (few < kFromTheCache) return FAIL(bug, "%s: %s came from the cache, nothing measured", dev.name.UTF8String, kShapeNames[shape]);
            NSString *times = [NSString stringWithFormat:@"%s %.2f and %.2f s", kShapeNames[shape], few, many];
            [all addObject:times];
            if (many > kNeverTooLong && many > kMostTimesAsLong * few) [slow addObject:times];
        }
        if (slow.count) return FAIL(bug, "%s: %d and %d parts take too long: %s", dev.name.UTF8String, kFewParts, kManyParts, [slow componentsJoinedByString:@", "].UTF8String);
        return PASS(bug, "%s: %d and %d parts: %s", dev.name.UTF8String, kFewParts, kManyParts, [all componentsJoinedByString:@", "].UTF8String);
    }
}
