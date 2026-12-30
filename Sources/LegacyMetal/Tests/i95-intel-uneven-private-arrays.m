// i95-intel-uneven-private-arrays: a private array in a kernel must keep its elements apart, whatever its size. Where it is cleared (`int n[17] = {}`)
// or copied as a whole, the back end takes it to start at a multiple of 16 bytes, but the copies of a SIMD group's threads lie one right after the
// other. So unless the size is a multiple of 16 too, other threads read n[0] as n[1]. SolidCraft's surfaces came out wrong at every second point.
// Fix: IntelTextureAtomics INTEL_UNEVEN_ARRAY_FIX.
// Checks: arrays of 5 to 40 elements, filled by a loop of a different length in each thread after being cleared or before being copied, of int, short
// and int2, alone and in a struct, vs the CPU. Argument: GPU name.
#import "repro.h"

static const char *const bug = "i95-intel-uneven-private-arrays";
enum { Threads = 256, GroupSize = 64, Checked = 8, FewestElements = 5, MostElements = 40 };

static NSString *const helpers = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "static int valueAt(uint id, int element) { return id * 100 + element; }\n"
    "#define KERNEL(name) kernel void name(device int *wrong [[buffer(0)]], constant int *counts [[buffer(1)]], uint id [[thread_position_in_grid]])\n"
    "#define FILL(array) for (int e = 0; e < count; e++) array[e] = valueAt(id, e)\n"
    "#define CHECK(element) for (int e = 0; e < 8; e++) wrong[id * 8 + e] = e < count ? int(element) - int(expected(valueAt(id, e))) : 0\n"
    "template <typename T, int N> struct Holder { T inner[N]; };\n";

static const char *const elementTypes[] = {"int", "short", "int2"}, *const readBacks[] = {"", "", ".y"};
static const char *const forms[] = {"cleared", "copied", "copiedElements"};

static NSString *kernelsOfSize(int elements) {
    NSMutableString *source = [helpers mutableCopy];
    for (int t = 0; t < 3; t++) {
        const char *type = elementTypes[t], *read = readBacks[t];
        [source appendFormat:@"#define expected(value) %s\n", t == 1 ? "short(value)" : "(value)"];
        [source appendFormat:@"KERNEL(cleared_%s) { int count = counts[id %% 7]; %s n[%d] = {}; FILL(n); CHECK(n[e]%s); }\n", type, type, elements, read];
        [source appendFormat:@"KERNEL(copied_%s) { int count = counts[id %% 7]; Holder<%s, %d> from, to; FILL(from.inner); to = from; "
                              "to.inner[counts[7]] = valueAt(id, 0); CHECK(to.inner[e]%s); }\n", type, type, elements, read];
        [source appendFormat:@"KERNEL(copiedElements_%s) { int count = counts[id %% 7]; Holder<%s, %d> from = {}, to = {}; FILL(from.inner); "
                              "for (int e = 0; e < count; e++) to.inner[e] = from.inner[e]; CHECK(to.inner[e]%s); }\n#undef expected\n", type, type, elements, read];
    }
    return source;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        static const int kCounts[8] = {1, 2, 3, 4, 5, 4, 3, 0};  // loop lengths of the threads; the last one: an index the compiler can't know
        id<MTLBuffer> counts = [device newBufferWithBytes:kCounts length:sizeof kCounts options:MTLResourceStorageModeShared];
        id<MTLBuffer> wrong = [device newBufferWithLength:Threads * Checked * sizeof(int) options:MTLResourceStorageModeShared];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        int kernels = 0, faulty = 0;
        NSMutableString *firstFaulty = [NSMutableString string];
        for (int elements = FewestElements; elements <= MostElements; elements++) {
            NSError *error = nil;
            id<MTLLibrary> library = [device newLibraryWithSource:kernelsOfSize(elements) options:nil error:&error];
            if (!library) return FAIL(bug, "%d elements: %s", elements, error.localizedDescription.UTF8String);
            for (int t = 0; t < 3; t++) for (int f = 0; f < 3; f++) {
                NSString *name = [NSString stringWithFormat:@"%s_%s", forms[f], elementTypes[t]];
                id<MTLComputePipelineState> pipeline = [device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:&error];
                if (!pipeline) return FAIL(bug, "%s, %d elements: %s", name.UTF8String, elements, error.localizedDescription.UTF8String);
                memset(wrong.contents, 0x55, wrong.length);
                id<MTLCommandBuffer> commands = [queue commandBuffer];
                id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
                [encoder setComputePipelineState:pipeline];
                [encoder setBuffer:wrong offset:0 atIndex:0];
                [encoder setBuffer:counts offset:0 atIndex:1];
                [encoder dispatchThreadgroups:MTLSizeMake(Threads / GroupSize, 1, 1) threadsPerThreadgroup:MTLSizeMake(GroupSize, 1, 1)];
                [encoder endEncoding];
                [commands commit];
                [commands waitUntilCompleted];
                if (commands.error) return FAIL(bug, "%s, %d elements: %s", name.UTF8String, elements, commands.error.localizedDescription.UTF8String);
                kernels++;
                const int *difference = wrong.contents;
                for (int i = 0; i < Threads * Checked; i++) {
                    if (!difference[i]) continue;
                    if (!faulty++) [firstFaulty appendFormat:@"%@ with %d elements, thread %d: n[%d] is off by %d", name, elements, i / Checked, i % Checked, difference[i]];
                    break;
                }
            }
        }
        if (faulty) return FAIL(bug, "%d of %d kernels read wrong elements, first %s", faulty, kernels, firstFaulty.UTF8String);
        return PASS(bug, "%d kernels kept every array's elements", kernels);
    }
}
