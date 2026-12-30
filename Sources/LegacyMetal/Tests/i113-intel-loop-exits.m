// i113-intel-loop-exits: a loop with an if whose two sides both end with "if (done) break;" crashed Intel's compiler: a pass that joins the ways
// back to the loop's start took a side's first branch target for the start, and cut off the way out where the start was the second.
// Fix: IntelTextureAtomics, INTEL_LOOP_EXIT_FIX.
// Checks: loops that end on either side, on one side, with different results, in other loops and with floats, against the CPU. Argument: GPU name.
#import "loops.h"

LOOP(bothSides, uint v = x[0], n = 0;
    for (;;) {
        if (v & 1) { v = v * 3 + 1; n += 1; if (n > 90) break; }
        else { v >>= 1; n += 2; if (v < 5) break; }
    }
    return n ^ v << 8;)
LOOP(oneSide, uint v = x[0], n = 0;
    for (;;) {
        if (v & 4) { v = v * 5 + 3; n += 1; if (n > 40) break; }
        else { v = (v >> 1) + 7; n += 3; }
    }
    return n ^ v;)
LOOP(otherResults, uint v = x[0], n = 0, r = 0;
    while (true) {
        n++;
        if ((v + n) & 2) { v ^= v << 3; if (v % 7 == n % 7) { r = n; break; } }
        else { v += x[n & 15]; if (n > 50) { r = v; break; } }
        if (n > 60) { r = 1; break; }
    }
    return r;)
LOOP(threeSides, uint v = x[0], n = 0;
    for (;;) {
        n++;
        if (v % 3 == 0) { v = v / 3 + n; if (n > 30) break; }
        else if (v % 3 == 1) { v += 5; if (n > 35) break; }
        else { v = v * 2 + 1; if (n > 40) break; }
    }
    return v ^ n << 24;)
LOOP(inAnotherLoop, uint sum = 0;
    for (uint k = 0; k < (x[1] & 7) + 2; k++) {
        uint v = x[k];
        uint n = 0;
        for (;;) {
            if (v & 1) { v = v * 3 + 1; n += 1; if (n > 20) break; }
            else { v >>= 1; n += 2; if (v < 5) break; }
        }
        sum = sum * 31 + n;
    }
    return sum;)
LOOP(untilNot, uint v = x[0], n = 0;
    while (true) {
        if (v & 8) { v += x[n & 31] | 1; if (++n < 30) continue; v ^= 1; break; }
        v = v * 3 + 7;
        if ((n += 2) < 41) continue;
        v ^= 2;
        break;
    }
    return v;)
LOOP(floats, float a = (float)(x[0] & 1023), b = 0;
    for (;;) {
        if (a > 100) { a *= 0.5f; b += 1; if (b > 20) break; }
        else { a += 32; b += 2; if (a > 120) break; }
    }
    return (uint)a + (uint)b * 4096;)

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "i113-intel-loop-exits";
        static const Loop *const loops[] = {&bothSidesLoop, &oneSideLoop, &otherResultsLoop, &threeSidesLoop, &inAnotherLoopLoop, &untilNotLoop, &floatsLoop};
        id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> values = loopValues(dev);
        NSString *first = nil;
        int checks = 0, failures = 0;
        for (size_t k = 0; k < sizeof loops / sizeof *loops; k++)
            for (Stage stage = 0; stage < kStages; stage++) @autoreleasepool {
                NSString *fault = loopFault(queue, loops[k], 0, stage, values, 30);
                checks++;
                if (fault && !failures++) first = [NSString stringWithFormat:@"%s in a %s: %@", loops[k]->name, kStageNames[stage], fault];
            }
        if (failures) return FAIL(bug, "%s: %d of %d shaders wrong, first %s", dev.name.UTF8String, failures, checks, first.UTF8String);
        return PASS(bug, "%s: %d shaders leave their loops as on the CPU", dev.name.UTF8String, checks);
    }
}
