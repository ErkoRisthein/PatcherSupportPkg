// i122-intel-wide-integers-from-floats: a conversion from float or half to long or ulong didn't compile in vertex and fragment functions, since
// the plugin's library shifts a 64-bit number by a variable in it, which its back end can't do there. Fix: IntelTextureAtomics,
// INTEL_RENDER_INT64_FIX. Checks: numbers of every size that fits, 1 to 4 lanes, in a kernel, a vertex and a fragment function, against the CPU.
// Argument: GPU name.
#import "stages.h"

static const char *const bug = "i122-intel-wide-integers-from-floats";
enum { kMostLanes = 4 };
typedef struct { bool isHalf, isSigned; int lanes; } Shape;

static NSString *source(Shape shape) {
    const char *from = shape.isHalf ? "half" : "float", *to = shape.isSigned ? "long" : "ulong";
    NSString *number = shape.isHalf ? @"as_type<half>(ushort(in[k]))" : @"as_type<float>(in[k])";
    NSMutableString *numbers = [NSMutableString string];
    for (int lane = 0; lane < shape.lanes; lane++) [numbers appendFormat:@"%snumber(in, (i + %d) %% %d)", lane ? ", " : "", lane, kItems];
    NSString *lanes = shape.lanes > 1 ? [NSString stringWithFormat:@"%d", shape.lanes] : @"", *picked = shape.lanes > 1 ? [NSString stringWithFormat:@"[i %% %d]", shape.lanes] : @"";
    return inEveryStage([NSString stringWithFormat:@"typedef device const uint *IN;\nstatic %s number(IN in, uint k) { return %@; }\n"
        "static void work(uint i, IN in, device ulong *out) { %s%@ wide = %s%@(%s%@(%@)); out[i] = ulong(wide%@); }\n",
        from, number, to, lanes, to, lanes, from, lanes, numbers, picked]);
}

static double sample(uint32_t i, Shape shape) {  // 1.x * 2^e, from a fraction to the largest that fits
    const uint32_t random = i * 2654435761u;
    const int largest = shape.isHalf ? 15 : shape.isSigned ? 62 : 63, exponent = (int)(i % (uint32_t)(largest + 4)) - 3;
    const double size = ldexp(1 + (random >> 9) / 0x1p23, exponent), fitting = shape.isHalf ? (double)(__fp16)fmin(size, 65504) : size;
    return shape.isSigned && (random & 256) ? -fitting : fitting;
}
static uint32_t bitsOf(double number, bool isHalf) {
    const __fp16 half = (__fp16)number;
    const float whole = (float)number;
    uint32_t bits = 0;
    memcpy(&bits, isHalf ? (const void *)&half : &whole, isHalf ? 2 : 4);
    return bits;
}
static uint64_t wanted(uint32_t i, Shape shape) {
    const double number = sample((i + i % (uint32_t)shape.lanes) % kItems, shape);
    return shape.isSigned ? (uint64_t)(int64_t)number : (uint64_t)number;
}

static NSString *fault(id<MTLCommandQueue> queue, Shape shape, Stage stage) {
    NSError *error = nil;
    id<MTLLibrary> library = [queue.device newLibraryWithSource:source(shape) options:nil error:&error];
    if (!library) return error.localizedDescription;
    id<MTLBuffer> in = [queue.device newBufferWithLength:kItems * 4 options:0], out = [queue.device newBufferWithLength:kItems * 8 options:0];
    for (uint32_t i = 0; i < kItems; i++) ((uint32_t *)in.contents)[i] = bitsOf(sample(i, shape), shape.isHalf);
    if (!runInStage(queue, library, stage, in, out, &error)) return error.localizedDescription ?: @"the GPU failed";
    for (uint32_t i = 0; i < kItems; i++) {
        const uint64_t got = ((const uint64_t *)out.contents)[i];
        if (got != wanted(i, shape)) return [NSString stringWithFormat:@"item %u gives %#llx, want %#llx", i, got, wanted(i, shape)];
    }
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        int shaders = 0;
        for (int kind = 0; kind < 4; kind++)
            for (int lanes = 1; lanes <= kMostLanes; lanes++)
                for (Stage stage = 0; stage < kStages; stage++, shaders++) @autoreleasepool {
                    const Shape shape = {kind & 1, kind & 2, lanes};
                    NSString *what = fault(queue, shape, stage);
                    if (what) return FAIL(bug, "%s: %s to %s, %d lanes, %s: %s", dev.name.UTF8String, shape.isHalf ? "half" : "float", shape.isSigned ? "long" : "ulong",
                                          lanes, kStageNames[stage], what.UTF8String);
                }
        return PASS(bug, "%s: %d shaders make 64-bit integers of floats and halves", dev.name.UTF8String, shaders);
    }
}
