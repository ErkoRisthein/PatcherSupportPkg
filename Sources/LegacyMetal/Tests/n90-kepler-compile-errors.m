// n90-kepler-compile-errors: when NVIDIA's compiler refuses a shader it says why, through the last of its twelve arguments. Our hook
// around it (n71) passed eleven: the reason was lost ("Compilation failed") and written to whatever address was on the stack, which
// could end the compiler service. Fix: GeForceAIRCompat passes all twelve. Checks: a shader with a function table, which the
// compiler doesn't know, fails with its message, and the next shader compiles.
// Argument: GPU name (default: NVIDIA).
#import "repro.h"

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n90-kepler-compile-errors";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no NVIDIA GPU");
    const char *name = dev.name.UTF8String;
    enum { kRounds = 6 };
    for (int r = 0; r < kRounds; r++) {
        NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void refused(device uint *o [[buffer(0)]], visible_function_table<uint(uint)> t [[buffer(1)]], uint i [[thread_position_in_grid]]) { o[i] = t[i & 1](i + %du); }\n"
            "kernel void fine(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i * %du; }\n", r, r + 3];
        NSError *error = nil;
        id<MTLLibrary> library = [dev newLibraryWithSource:source options:nil error:&error];
        if (!library) return FAIL(bug, "%s: no library: %s", name, error.localizedDescription.UTF8String);
        error = nil;
        if ([dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"refused"] error:&error])
            return SKIP(bug, "%s compiles function tables", name);
        if (![error.localizedDescription containsString:@"visible_function_table"])
            return FAIL(bug, "%s: round %d: the compiler's reason is lost, Metal says \"%s\"", name, r, error.localizedDescription.UTF8String);
        error = nil;
        if (![dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"fine"] error:&error])
            return FAIL(bug, "%s: round %d: the shader after a refused one failed: %s", name, r, error.localizedDescription.UTF8String);
    }
    return PASS(bug, "%s: %d refused shaders came back with the compiler's reason, and the one after each compiled", name, kRounds);
}}
