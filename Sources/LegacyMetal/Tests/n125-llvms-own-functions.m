// n125-llvms-own-functions: Kepler's compiler plugin refuses every shader with one of LLVM's own functions of numbers ("Unhandled atom in intrinsic: llvm.sqrt.f32"), which
// macOS's front end leaves for the likes of __builtin_sqrtf and makes of x < 0 ? -x : x (i163 is about that one). MPSImage's ComputeOrientation has one too.
// Fix: GeForceAIRCompat, NVAIR_LLVM_MATH: Metal's own functions are called instead.
// Calls 18 of LLVM's functions by name, in six types, which must give exactly what Metal's own do, and builds ComputeOrientation. Runs on NVIDIA only: shaders don't write
// these names, and what other compilers do with them says nothing about programs. Argument: GPU name (default: NVIDIA).
#import "repro.h"

static const char *const bug = "n125-llvms-own-functions";

// nil if all is well
static NSString *compareByName(id<MTLDevice> dev, id<MTLCommandQueue> queue) {
    static const struct { const char *name, *metals; int arguments; } kFunctions[] = {
        {"fabs", "fabs", 1}, {"sqrt", "sqrt", 1}, {"floor", "floor", 1}, {"ceil", "ceil", 1}, {"trunc", "trunc", 1}, {"rint", "rint", 1}, {"nearbyint", "rint", 1}, {"roundeven", "rint", 1}, {"round", "round", 1},
        {"exp", "exp", 1}, {"exp2", "exp2", 1}, {"log", "log", 1}, {"log2", "log2", 1}, {"log10", "log10", 1}, {"sin", "sin", 1}, {"cos", "cos", 1}, {"pow", "pow", 2}, {"fma", "fma", 3}};
    static const char *const kTypesOf[][2] = {{"float", "f32"}, {"float3", "v3f32"}, {"float4", "v4f32"}, {"half", "f16"}, {"half2", "v2f16"}, {"half4", "v4f16"}};
    enum { kFunctionCount = sizeof kFunctions / sizeof *kFunctions, kTypeCount = sizeof kTypesOf / sizeof *kTypesOf };
    NSMutableString *declarations = [NSMutableString string], *body = [NSMutableString string];
    for (int f = 0; f < kFunctionCount; f++) for (int t = 0; t < kTypeCount; t++) {
        const char *type = kTypesOf[t][0];
        NSString *parameters = [@[@"", @"T", @"T, T", @"T, T, T"][kFunctions[f].arguments] stringByReplacingOccurrencesOfString:@"T" withString:@(type)], *arguments = @[@"", @"x", @"x, y", @"x, y, z"][kFunctions[f].arguments];
        [declarations appendFormat:@"extern %s by%d_%d(%@) __asm(\"llvm.%s.%s\");\n", type, f, t, parameters, kFunctions[f].name, kTypesOf[t][1]];
        const BOOL isPrecise = t < 3 && strcmp(kFunctions[f].name, "fabs") && strcmp(kFunctions[f].name, "fma");
        [body appendFormat:@"    { %s x = %s(%s), y = %s(1.5), z = %s(-2.25); bad[%d] = uint(any(by%d_%d(%@) != %s%s(%@))); }\n", type, type, strstr(type, "3") ? "v.xyz" : strstr(type, "2") ? "v.xy" : strstr(type, "4") ? "v" : "v.x",
                             type, type, f * kTypeCount + t, f, t, arguments, isPrecise ? "precise::" : "", kFunctions[f].metals, arguments];
    }
    NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n%@kernel void k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n    device uint *bad = o + i * %d; float4 v = float4(0.3, 1.7, 2.5, 4) * (float(i) + 1);\n%@}\n",
                        declarations, kFunctionCount * kTypeCount, body];
    NSString *why = nil;
    id<MTLComputePipelineState> pipeline = reproComputePipeline(dev, source, nil, &why);
    if (!pipeline) return [@"LLVM's functions by name: " stringByAppendingString:why];
    enum { kThreads = 8 };
    id<MTLBuffer> out = [dev newBufferWithLength:kThreads * kFunctionCount * kTypeCount * 4 options:0];
    memset(out.contents, 0xee, out.length);
    if (!reproDispatch(queue, pipeline, @[out], MTLSizeMake(1, 1, 1), MTLSizeMake(kThreads, 1, 1))) return @"LLVM's functions by name: GPU error";
    const uint32_t *bad = out.contents;
    for (int i = 0; i < kThreads * kFunctionCount * kTypeCount; i++) if (bad[i]) {
        const int which = i % (kFunctionCount * kTypeCount);
        return [NSString stringWithFormat:@"llvm.%s.%s isn't the same as Metal's %s", kFunctions[which / kTypeCount].name, kTypesOf[which % kTypeCount][1], kFunctions[which / kTypeCount].metals];
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *const name = dev.name.UTF8String;
    if (![dev.name containsString:@"NVIDIA"]) return SKIP(bug, "%s: only for NVIDIA", name);
    NSString *why = compareByName(dev, [dev newCommandQueue]);
    if (why) return FAIL(bug, "%s: %s", name, why.UTF8String);
    NSString *const path = @"/System/Library/Frameworks/MetalPerformanceShaders.framework/Versions/A/Frameworks/MPSImage.framework/Versions/A/Resources/default.metallib";
    id<MTLFunction> function = [[dev newLibraryWithURL:[NSURL fileURLWithPath:path] error:nil] newFunctionWithName:@"ComputeOrientation"];
    NSError *error = nil;
    if (function && ![dev newComputePipelineStateWithFunction:function error:&error]) return FAIL(bug, "%s: MPSImage's ComputeOrientation: %s", name, error.localizedDescription.UTF8String);
    return PASS(bug, "%s: 18 of LLVM's functions of numbers give what Metal's do in six types%s", name, function ? ", and MPSImage's ComputeOrientation builds" : "");
}}
