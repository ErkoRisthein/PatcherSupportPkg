// a42-amd-loop-exits: in a loop with an if that can end it on both sides and more code after the if, AMD's compiler SC gave threads the other
// side's result once some had left the loop: a15's bug, whose fix wanted the loop to end with the if. Fix: AMDTextureAtomics, AMD_LOOP_EXIT_FIX.
// Checks: fourteen shapes of such loops against the CPU, in a kernel, a vertex and a fragment function. Argument: GPU name.
#import "loops.h"

LOOP(bothThenExit, uint v = x[0], n = 0, r = 0;
    while (true) {
        n++;
        if ((v + n) & 2) { v ^= v << 3; if (v % 7 == n % 7) { r = n; break; } }
        else { v += x[n & 15]; if (n > 50) { r = v; break; } }
        if (n > 60) { r = 1; break; }
    }
    return r;)
LOOP(bothThenCode, uint v = x[0], n = 0, r = 0;
    while (true) {
        n++;
        if ((v + n) & 2) { v ^= v << 3; if (v % 7 == n % 7) { r = n; break; } }
        else { v += x[n & 15]; if (n > 50) { r = v; break; } }
        v = v * 3 + 1;
    }
    return r;)
LOOP(sameResult, uint v = x[0], n = 0;
    while (true) {
        n++;
        if ((v + n) & 2) { v ^= v << 3; if (v % 7 == n % 7) break; }
        else { v += x[n & 15]; if (n > 50) break; }
        v = v * 3 + 1;
        if (n > 60) break;
    }
    return v ^ n << 24;)
LOOP(firstSide, uint v = x[0], n = 0, r = 0;
    while (true) {
        n++;
        if ((v + n) & 2) { v ^= v << 3; if (v % 7 == n % 7) { r = n; break; } }
        else v += x[n & 15];
        if (n > 60) { r = v; break; }
    }
    return r;)
LOOP(secondSide, uint v = x[0], n = 0, r = 0;
    while (true) {
        n++;
        if ((v + n) & 2) v ^= v << 3;
        else { v += x[n & 15]; if (v % 7 == n % 7) { r = v; break; } }
        if (n > 60) { r = n; break; }
    }
    return r;)
LOOP(noElse, uint v = x[0], n = 0, r = 0;
    while (true) {
        n++;
        if ((v + n) & 2) { v ^= v << 3; if (v % 7 == n % 7) { r = v; break; } }
        v += n;
        if (n > 60) { r = n; break; }
    }
    return r;)
LOOP(threeSides, uint v = x[0], n = 0, r = 0;
    while (true) {
        n++;
        if (v % 3 == 0) { v = v / 3 + n; if (v % 7 == 3) { r = v; break; } }
        else if (v % 3 == 1) { v += 5; if (v % 11 == 3) { r = n; break; } }
        else { v = v * 2 + 1; if (n > 40) { r = 7; break; } }
        v ^= n;
        if (n > 60) { r = 1; break; }
    }
    return r;)
LOOP(codeAfterTheTests, uint v = x[0], n = 0, r = 0;
    while (true) {
        n++;
        if ((v + n) & 2) { v ^= v << 3; if (v % 7 == n % 7) { r = n; break; } v += 9; }
        else { v += x[n & 15]; if (v % 5 == 1) { r = v; break; } v ^= 5; }
        if (n > 60) { r = 1; break; }
    }
    return r;)
LOOP(inAnotherLoop, uint sum = 0;
    for (uint k = 0; k < (x[1] & 7) + 2; k++) {
        uint v = x[k];
        uint n = 0;
        uint r = 0;
        while (true) {
            n++;
            if ((v + n) & 2) { v ^= v << 3; if (v % 7 == n % 7) { r = n; break; } }
            else { v += x[n & 15]; if (n > 20) { r = v; break; } }
            if (n > 30) { r = 1; break; }
        }
        sum = sum * 31 + r;
    }
    return sum;)
LOOP(inAnotherIf, uint v = x[0], n = 0, r = 0;
    while (true) {
        n++;
        if (v & 1) {
            if ((v + n) & 2) { v ^= v << 3; if (v % 7 == n % 7) { r = n; break; } }
            else { v += x[n & 15]; if (n > 50) { r = v; break; } }
            v += 3;
        }
        else v = v * 3 + 1;
        if (n > 60) { r = 1; break; }
    }
    return r;)
LOOP(testedFirst, uint v = x[0], n = 0, r = 0;
    while (n < 60) {
        n++;
        if ((v + n) & 2) { v ^= v << 3; if (v % 7 == n % 7) { r = n; break; } }
        else { v += x[n & 15]; if (n > 50) { r = v; break; } }
    }
    return r + n;)
LOOP(oppositeTests, uint v = x[0], n = 0, r = 0;
    while (true) {
        n++;
        if ((v + n) & 2) { v ^= v << 3; if (v % 7 != 2) { r = n; break; } }
        else { v += x[n & 15]; if (n > 50) { r = v; break; } }
        if (n > 60) { r = 1; break; }
    }
    return r;)
LOOP(floatResults, uint v = x[0]; float r = 0; uint n = 0;
    while (true) {
        n++;
        if ((v + n) & 2) { v ^= v << 3; if (v % 7 == n % 7) { r = n * 0.5f; break; } }
        else { v += x[n & 15]; if (n > 50) { r = (float)(v & 1023); break; } }
        if (n > 60) { r = 1; break; }
    }
    return (uint)(r * 2);)
LOOP(readsOnBothSides, uint v = x[0], n = 0, r = 0;
    while (true) {
        n++;
        if (x[n] & 1) { r += v; if (r % 11 == 3) break; }
        else { r ^= x[n + 1]; if (r % 13 == 5) break; }
        v = v * 3 + n;
        if (n > 40) break;
    }
    return r ^ v;)

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "a42-amd-loop-exits";
        static const Loop *const loops[] = {&bothThenExitLoop, &bothThenCodeLoop, &sameResultLoop, &firstSideLoop, &secondSideLoop, &noElseLoop, &threeSidesLoop,
            &codeAfterTheTestsLoop, &inAnotherLoopLoop, &inAnotherIfLoop, &testedFirstLoop, &oppositeTestsLoop, &floatResultsLoop, &readsOnBothSidesLoop};
        id<MTLDevice> dev = reproDevice(argc, argv, "AMD");
        if (!dev) return SKIP(bug, "no such GPU");
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLBuffer> values = loopValues(dev);
        NSString *first = nil;
        int checks = 0, failures = 0;
        for (size_t k = 0; k < sizeof loops / sizeof *loops; k++)
            for (Stage stage = 0; stage < kStages; stage++) @autoreleasepool {
                NSString *fault = loopFault(queue, loops[k], 0, stage, values, 30);
                checks++;
                if (getenv("EACH")) printf("%-18s %-18s %s\n", loops[k]->name, kStageNames[stage], fault ? fault.UTF8String : "right");
                if (fault && !failures++) first = [NSString stringWithFormat:@"%s in a %s: %@", loops[k]->name, kStageNames[stage], fault];
            }
        if (failures) return FAIL(bug, "%s: %d of %d shaders wrong, first %s", dev.name.UTF8String, failures, checks, first.UTF8String);
        return PASS(bug, "%s: %d shaders leave their loops as on the CPU", dev.name.UTF8String, checks);
    }
}
