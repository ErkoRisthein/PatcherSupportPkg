// i109-intel-buffer-steps: an element read through a pointer that was moved in another type must come from where the pointer points.
// In vertex and fragment functions the plugin reads a buffer of only float4s or only half2s through a typed view, and it took only the last step to
// the element: `((device const float4 *)(bytes + offset))[i]` read element i of the buffer.
// In a loop that moves the pointer, every read got the first element.
// Checks: float4, half2 and other types after steps in bytes, in uint4s, in structs and in loops, in device and constant buffers, for a kernel, a vertex and a
// fragment function. The values are doubled: read only for their bits, they would come as integers, without the typed view. Argument: GPU name.
#import "stages.h"

enum { kWords = 8192 };
static const struct { const char *name; int words; uint32_t doubling; } kTypes[] = {  // doubling adds 1 to an exponent, or, if 0, is a shift
    {"float4", 4, 0x00800000}, {"half2", 1, 0x04000400}, {"uint", 1, 0}, {"float2", 2, 0x00800000}, {"half4", 2, 0x04000400}, {"uint4", 4, 0}};
static const struct { const char *name, *read; int bytes, elements, stride; } kSteps[] = {  // where element 0 is; stride 0: the element's size
    {"a fixed step in bytes", "v = ((SPACE const T *)(in + 4096))[i];", 4096, 0, 0},
    {"a computed step in bytes", "v = ((SPACE const T *)(in + 4096 + none))[i];", 4096, 0, 0},
    {"a step in uint4s", "v = ((SPACE const T *)((SPACE const uint4 *)in + 256))[i];", 4096, 0, 0},
    {"a step in structs", "v = ((SPACE const T *)((SPACE const Part *)in + 3)->words)[i];", 3 * 1040 + 16, 0, 0},
    {"an element per struct", "v = *(SPACE const T *)((SPACE const Small *)in)[i].words;", 16, 0, 32},
    {"no step below the element", "v = ((SPACE const T *)in)[i + 7];", 0, 7, 0},
    {"steps in a loop", "SPACE const T *p = (SPACE const T *)in; for (uint k = 0; k < 3 + none; k++) { v = p[i]; p += 64; }", 0, 128, 0},
    {"one step for each element", "SPACE const T *p = (SPACE const T *)in; for (uint k = 0; k <= i; k++) { v = *p; p++; }", 0, 0, 0},
    {"a chosen step in bytes", "v = ((SPACE const T *)(i & 1 ? in + 4096 : in + 4096 + none))[i];", 4096, 0, 0},
};

static NSString *source(const char *type, int words, const char *space, const char *read) {
    // no element has an index of 2^16 or more, but the compiler doesn't know
    return inEveryStage([NSString stringWithFormat:@"#define SPACE %s\ntypedef %s T;\ntypedef SPACE const char *IN;\n"
        "struct Part { uint4 head; uint words[256]; };\nstruct Small { uint4 head; uint words[4]; };\n"
        "static void work(uint i, IN in, device ulong *out) {\n    uint none = i >> 16;\n    T v = 0;\n    %s\n    v = v * T(2);\n"
        "    uint4 bits = 0;\n    bits%s = as_type<uint%s>(v);\n    out[i * 2] = bits.x | ulong(bits.y) << 32;\n    out[i * 2 + 1] = bits.z | ulong(bits.w) << 32;\n}\n",
        space, type, read, words == 1 ? ".x" : words == 2 ? ".xy" : "", words == 1 ? "" : words == 2 ? "2" : "4"]);
}
static uint32_t wordAt(int index) {  // two halves without NaNs, a float without one, different for each index
    return 0x3c003800u + ((uint32_t)index >> 8 << 16) + (uint32_t)(index & 0xff);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "i109-intel-buffer-steps";
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> in = [dev newBufferWithLength:kWords * sizeof(uint32_t) options:MTLResourceStorageModeShared];
        for (int k = 0; k < kWords; k++) ((uint32_t *)in.contents)[k] = wordAt(k);
        NSString *first = nil;
        int checks = 0, failures = 0;
        for (size_t type = 0; type < sizeof kTypes / sizeof *kTypes; type++)
            for (size_t step = 0; step < sizeof kSteps / sizeof *kSteps; step++)
                for (int isConstant = 0; isConstant < 2; isConstant++) @autoreleasepool {
                    const char *space = isConstant ? "constant" : "device";
                    const int words = kTypes[type].words, stride = kSteps[step].stride ? kSteps[step].stride / 4 : words;
                    const int start = kSteps[step].bytes / 4 + kSteps[step].elements * words;
                    NSError *error = nil;
                    id<MTLLibrary> library = [dev newLibraryWithSource:source(kTypes[type].name, words, space, kSteps[step].read) options:nil error:&error];
                    if (!library) return FAIL(bug, "%s: %s", dev.name.UTF8String, error.localizedDescription.UTF8String);
                    for (Stage stage = 0; stage < kStages; stage++) {
                        id<MTLBuffer> out = [dev newBufferWithLength:kItems * 16 options:MTLResourceStorageModeShared];
                        const BOOL ran = runInStage(queue, library, stage, in, out, &error);
                        NSString *problem = ran ? nil : error ? @"doesn't compile" : @"the GPU failed";
                        for (int k = 0; k < kItems * 4 && !problem; k++) {
                            const uint32_t got = ((uint32_t *)out.contents)[k], word = wordAt(start + k / 4 * stride + k % 4);
                            const uint32_t want = k % 4 >= words ? 0 : kTypes[type].doubling ? word + kTypes[type].doubling : word * 2;
                            if (got != want) problem = [NSString stringWithFormat:@"element %d read %#x, want %#x", k / 4, got, want];
                        }
                        checks++;
                        if (!problem) continue;
                        failures++;
                        NSString *what = [NSString stringWithFormat:@"%s in a %s buffer after %s in a %s: %@", kTypes[type].name, space, kSteps[step].name, kStageNames[stage], problem];
                        if (getenv("SHOW")) printf("%s\n", what.UTF8String);
                        if (!first) first = what;
                    }
                }
        if (failures) return FAIL(bug, "%s: %d of %d shaders wrong, first %s", dev.name.UTF8String, failures, checks, first.UTF8String);
        return PASS(bug, "%s: all %d shaders right", dev.name.UTF8String, checks);
    }
}
