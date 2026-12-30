// a41-amd-half-tanh: libAMDIL902 computes the tanh of a half in a way that overflows from |x| = 44 on, so it returns NaN instead of 1.
// Fix: AMDTextureAtomics AMD_HALF_TANH_FIX.
// Checks: tanh of every half there is, alone and in vectors, against the CPU. (fast::tanh works on floats and is NaN there on every GPU,
// Apple's own included.) Argument: GPU name.
#import "repro.h"

enum { kHalves = 65536, kWays = 3 };
static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void everyHalf(device half *out [[buffer(0)]], uint t [[thread_position_in_grid]]) {\n"
    "  half x = as_type<half>(ushort(t));\n"
    "  out[3 * t] = tanh(x);\n"
    "  half4 lanes = tanh(half4(1.0h, x, 2.0h, -x));\n"
    "  out[3 * t + 1] = lanes.y;\n"
    "  out[3 * t + 2] = -lanes.w;\n"
    "}\n";
static const char *const kWayNames[kWays] = {"tanh", "tanh of a half4", "tanh of a half4 (last lane, -x)"};

static bool isRight(_Float16 result, _Float16 x) { return fabs((double)result - tanh((double)x)) <= 0.002; }

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "a41-amd-half-tanh";
        id<MTLDevice> device = reproDevice(argc, argv, "AMD");
        if (!device) return SKIP(bug, "no such GPU");
        const char *name = device.name.UTF8String;
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: compile: %s", name, error.localizedDescription.UTF8String);
        id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"everyHalf"] error:&error];
        if (!pipeline) return FAIL(bug, "%s: pipeline: %s", name, error.localizedDescription.UTF8String);
        id<MTLBuffer> out = [device newBufferWithLength:kHalves * kWays * sizeof(_Float16) options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        [encoder setBuffer:out offset:0 atIndex:0];
        [encoder dispatchThreads:MTLSizeMake(kHalves, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [encoder endEncoding];
        if (!reproRun(commands)) return FAIL(bug, "%s: the command buffer failed", name);
        const _Float16 *results = out.contents;
        for (int way = 0; way < kWays; way++) {
            int wrong = 0;
            _Float16 smallestWrong = INFINITY;
            for (unsigned bits = 0; bits < kHalves; bits++) {
                unsigned short pattern = bits;
                _Float16 x;
                memcpy(&x, &pattern, sizeof x);
                if (isnan((float)x) || isRight(results[kWays * bits + way], x)) continue;
                wrong++;
                smallestWrong = fminf(smallestWrong, fabsf((float)x));
            }
            if (wrong) return FAIL(bug, "%s: %s: %d of %d halves wrong, from |x| = %g on", name, kWayNames[way], wrong, kHalves, (float)smallestWrong);
        }
        return PASS(bug, "%s: tanh is right for every half", name);
    }
}
