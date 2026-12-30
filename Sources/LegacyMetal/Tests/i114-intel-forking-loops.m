// i114-intel-forking-loops: in a loop with a fixed number of rounds that goes on from both sides of an if, and can end on them, every round
// doubled the code that Intel's compiler made: 8 rounds gave 762 calls, 12 took it more than 10 seconds, and with 16 it filled the memory
// until the Mac restarted. Fix: IntelTextureAtomics, INTEL_FORKING_LOOP_FIX.
// Checks: such loops against the CPU, first with 2 to 8 rounds, then with 11, which has to build in 2 seconds, and only if it does with 16 and 40.
// Argument: GPU name.
#import "loops.h"

LOOP(bothSides, uint v = x[0], r = 0;
    for (uint n = 0; n < rounds; n++) {
        if (v & 1) { r += x[v & 63]; v = v * 5 + 1; if (v > 60000) break; }
        else { r ^= x[n]; v >>= 1; if (v == 7) break; }
    }
    return r;)
LOOP(nestedIf, uint v = x[0], r = 0;
    for (uint n = 0; n < rounds; n++) {
        if (x[n] & 1) { r += v; if (r % 11 == 3) break; }
        v = v * 3 + n;
    }
    return r ^ v;)
LOOP(goesOn, uint v = x[0];
    for (uint n = 0; n < rounds; n++) {
        if (v & 2) { v += x[n]; if (v % 13 == 5) break; continue; }
        v ^= v >> 3;
        if (v < 9) break;
        v += 77;
    }
    return v;)

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "i114-intel-forking-loops";
        static const Loop *const loops[] = {&bothSidesLoop, &nestedIfLoop, &goesOnLoop};
        static const uint32_t rounds[] = {2, 3, 5, 8, 11, 16, 40};
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> values = loopValues(dev);
        int checks = 0;
        for (size_t r = 0; r < sizeof rounds / sizeof *rounds; r++)
            for (size_t k = 0; k < sizeof loops / sizeof *loops; k++)
                for (Stage stage = 0; stage < kStages; stage++) @autoreleasepool {
                    NSString *fault = loopFault(queue, loops[k], rounds[r], stage, values, 2);
                    if (fault) return FAIL(bug, "%s: %s with %u rounds in a %s: %s", dev.name.UTF8String, loops[k]->name, rounds[r], kStageNames[stage], fault.UTF8String);
                    checks++;
                }
        return PASS(bug, "%s: %d loops build quickly and end as on the CPU", dev.name.UTF8String, checks);
    }
}
