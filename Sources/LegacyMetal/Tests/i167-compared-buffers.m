// i167-compared-buffers.m: a vertex or fragment function that asks if a buffer's pointer is null (`if (lights)`) crashed Haswell's compiler, and any two buffers were the
// same one for it: all of them have the address 0 there for Intel's compiler. OCLP 3.0.0 alone does it, too.
// Fixed in IntelAdapter/intelatomics.cpp (compareBufferNumbers; INTEL_BUFFER_COMPARE_FIX=0 turns it off): the numbers of the buffers are compared, and the
// places in them. How the shaders are run: lights.h.
#import "lights.h"

static uint32_t orSeven(Picks n, int i, int k) { return n.p ? color(0, i, k) : 7; }
static uint32_t isSet(Picks n, int i, int k) { return color(1, i, k); }
static uint32_t whichOne(Picks n, int i, int k) {
    const int isA = n.p & 1, answers[] = {!isA, isA, isA, 0};
    return answers[k];
}
static uint32_t orFive(Picks n, int i, int k) { return n.p & 1 ? 5 : color(n.p, i, k); }
static uint32_t samePlace(Picks n, int i, int k) {
    const int isSame = n.p & 1 && n.p == n.q, answers[] = {isSame, !isSame, n.p == n.q, n.p != n.q};
    return answers[k];
}
static uint32_t foundInLoop(Picks n, int i, int k) { return n.p == 2 ? 6 : color(1, n.p, k); }
static const Way kWays[] = {
    {"SPACE Light *l = n.p ? a : nullptr; return l ? l[i].color : 7;", orSeven}, {"return a ? b[i].color : 9;", isSet},
    {"SPACE Light *l = n.p & 1 ? a : b; return uint4(l == b, l == a, l != b, l == c);", whichOne},
    {"SPACE Light *t[] = {a, nullptr, c, nullptr}; SPACE Light *l = t[n.p]; return l != nullptr ? l[i].color : 5;", orFive},
    {"SPACE Light *l = (n.p & 1 ? a : b) + n.q, *m = a + n.p; return uint4(l == m, l != m, a + n.q == m, a + n.q != m);", samePlace},
    {"SPACE Light *l = nullptr; for (uint k = 0; k < 4; k++) if (k == n.p && k != 2) l = b + k; return l ? l->color : 6;", foundInLoop},
};

int main(int argc, char **argv) { @autoreleasepool {
    return lightsMain("i167-compared-buffers", kWays, sizeof kWays / sizeof *kWays, "", "compare buffers right", argc, argv);
} }
