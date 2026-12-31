// n90-kepler-compile-errors: a shader the GPU's compiler can't build has to fail at once and say why.
// 1. When the compiler refuses a shader, its reason comes through the last of its twelve arguments. Our hook around it (n71) passed
//    eleven: the reason was lost ("Compilation failed") and written to whatever address was on the stack.
// 2. A texture function its library has no code for (atomics on texture buffers; before n105 also on 3D, 1D and array textures)
//    crashes it, and with it the compiler service, which macOS starts again only after 10 seconds: each such shader kept the app
//    waiting for 20.
// 3. A call through a function table crashes Intel's and AMD's in the same way.
// Fix: GeForceAIRCompat passes all twelve, and NVAIR_REFUSE_MISSING; IntelTextureAtomics, INTEL_REFUSE_TABLES_FIX; AMDTextureAtomics, AMD_REFUSE_TABLES_FIX. Checks: both kinds
// fail within seconds with the function's or argument's name, or build; the same call in code that is never reached is fine, and the
// shader after each compiles.
// Argument: GPU name (default: NVIDIA).
#import "repro.h"

static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\nconstant bool reached [[function_constant(0)]];\n"
    "kernel void refused(device uint *o [[buffer(0)]], visible_function_table<uint(uint)> t [[buffer(1)]], uint i [[thread_position_in_grid]]) { o[i] = t[i & 1](i + ROUND); }\n"
    "kernel void fine(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i * (ROUND + 3); }\n";
static NSString *const kAtomics = @"#include <metal_stdlib>\nusing namespace metal;\nconstant bool reached [[function_constant(0)]];\n"
    "kernel void refused(device uint *o [[buffer(0)]], TYPE<uint, access::read_write> t [[texture(0)]], uint i [[thread_position_in_grid]]) { o[i] = reached ? t.atomic_fetch_add(AT, i + ROUND).x : i; }\n"
    "kernel void fine(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i * (ROUND + 7); }\n";

static NSString *build(id<MTLDevice> dev, id<MTLLibrary> library, NSString *function, bool reached) {  // nil: there is a pipeline
    MTLFunctionConstantValues *values = [MTLFunctionConstantValues new];
    [values setConstantValue:&reached type:MTLDataTypeBool atIndex:0];
    NSError *error = nil;
    id<MTLFunction> f = [library newFunctionWithName:function constantValues:values error:&error];
    if (f && [dev newComputePipelineStateWithFunction:f error:&error]) return nil;
    return error.localizedDescription ?: @"(no error)";
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n90-kepler-compile-errors";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no NVIDIA GPU");
    const char *name = dev.name.UTF8String;
    MTLCompileOptions *options = [MTLCompileOptions new];
    if (@available(macOS 14.0, *)) options.languageVersion = MTLLanguageVersion3_1;
    else return SKIP(bug, "texture atomics need macOS 14");
    static const struct { const char *type, *at, *reason; } kKinds[] = {
        {NULL, NULL, "visible_function_table"}, {"texture3d", "uint3(i & 7)", "texture_3d"}, {NULL, NULL, "visible_function_table"},
        {"texture2d_array", "uint2(i & 7), i & 1", "texture_2d_array"}, {"texture1d", "i & 7", "texture_1d"}, {"texture_buffer", "i & 7", "texture_buffer_1d"}, {NULL, NULL, "visible_function_table"},
    };
    enum { kCount = sizeof kKinds / sizeof *kKinds, kMostSeconds = 8 };
    int refused = 0;
    for (int r = 0; r < kCount; r++) {
        NSString *source = [kKinds[r].type ? kAtomics : kSource stringByReplacingOccurrencesOfString:@"ROUND" withString:@(r).stringValue];
        if (kKinds[r].type) {
            source = [source stringByReplacingOccurrencesOfString:@"TYPE" withString:@(kKinds[r].type)];
            source = [source stringByReplacingOccurrencesOfString:@"AT," withString:[@(kKinds[r].at) stringByAppendingString:@","]];
        }
        NSError *error = nil;
        id<MTLLibrary> library = [dev newLibraryWithSource:source options:options error:&error];
        if (!library) return FAIL(bug, "%s: no library: %s", name, error.localizedDescription.UTF8String);
        NSDate *start = [NSDate date];
        NSString *reason = build(dev, library, @"refused", true);
        double seconds = -start.timeIntervalSinceNow;
        if (!reason) continue;
        refused++;
        if (![reason containsString:@(kKinds[r].reason)])
            return FAIL(bug, "%s: %s: the reason is lost, Metal says \"%s\" (after %.0f s)", name, kKinds[r].reason, reason.UTF8String, seconds);
        if (seconds > kMostSeconds) return FAIL(bug, "%s: %s: refused only after %.0f s", name, kKinds[r].reason, seconds);
        if (kKinds[r].type && (reason = build(dev, library, @"refused", false)))
            return FAIL(bug, "%s: %s in code that is never reached: %s", name, kKinds[r].reason, reason.UTF8String);
        if ((reason = build(dev, library, @"fine", true))) return FAIL(bug, "%s: the shader after a refused one failed: %s", name, reason.UTF8String);
    }
    if (!refused) return SKIP(bug, "%s compiles all of them", name);
    return PASS(bug, "%s: %d of %d shaders were refused at once with the reason, and the ones after them compiled", name, refused, (int)kCount);
}}
