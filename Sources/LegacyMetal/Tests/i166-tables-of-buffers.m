// i166-tables-of-buffers.m: a shader on Haswell that picks from a table of buffers (`device Light *lights[] = {a, b, c, d}; lights[i]->color`) read the first one whatever
// it picked, and was refused if the buffers were constant ("Compilation failed"). MoltenVK writes such tables for Vulkan's arrays of buffers. In vertex and fragment
// functions all buffers have the address 0 for Intel's compiler, so their addresses in a table say nothing. OCLP 3.0.0 alone does it, too.
// The table can also be in a struct, or have structs or other tables in it. Fixed in IntelAdapter/intelatomics.cpp (choicesFromBufferTables;
// INTEL_BUFFER_TABLE_FIX=0 turns it off): a pick becomes a choice between the table's entries.
// How the shaders are run: lights.h.
#import "lights.h"

static uint32_t byReference(Picks n, int i, int k) { return color(n.p, i, k); }
static uint32_t scaled(Picks n, int i, int k) { return color(n.p & 1, i, k) * (n.p & 1 ? 7 : 3); }
static uint32_t twoAdded(Picks n, int i, int k) { return color(n.p, i, k) + color(n.q, i, k); }
static uint32_t twoDimensions(Picks n, int i, int k) { return color((n.p & 1) * 2 + (n.q & 1), i, k); }
static uint32_t first(Picks n, int i, int k) { return color(n.p, 0, k); }
static uint32_t further(Picks n, int i, int k) { return color(n.p, i, k) + place(n.p, n.q, k); }
static uint32_t twoPicks(Picks n, int i, int k) { return color(n.p, i, k) * 3 + color(n.q, i, k); }
static uint32_t refilled(Picks n, int i, int k) { return color(n.q == n.p ? 0 : n.q, i, k); }
static uint32_t filledInBranch(Picks n, int i, int k) { return color(n.p == 2 && n.q & 1 ? 1 : n.p, i, k); }
static uint32_t inLoop(Picks n, int i, int k) {
    uint32_t sum = 0;
    for (int j = 0; j < kBuffers; j++) sum = sum * 5 + color((n.p + j) % kBuffers, j, k);
    return sum;
}
static uint32_t members(Picks n, int i, int k) {
    const int picked = n.p % 3;
    return picked == 1 ? place(picked, picked, k) : color(picked, picked, k);
}
#define TABLE "SPACE Light *t[] = {a, b, c, d}; "
static const Way kWays[] = {
    {TABLE "return t[n.p]->color;", first}, {TABLE "return t[n.p][i].color + t[n.p][n.q].place;", further}, {TABLE "return t[n.p][i].color * 3 + t[n.q][i].color;", twoPicks},
    {TABLE "t[n.p] = a; return t[n.q][i].color;", refilled}, {TABLE "if (n.q & 1) t[2] = b; return t[n.p][i].color;", filledInBranch},
    {TABLE "uint4 sum = 0; for (uint j = 0; j < 4; j++) sum = sum * 5 + t[(n.p + j) % 4][j].color; return sum;", inLoop},
    {"SPACE uint4 *t[] = {&a->color, &b[1].place, &c[2].color}; return *t[n.p % 3];", members}, {TABLE "return in(t, n.p, i);", byReference},
    {"Scaled s[] = {{a, 3}, {b, 7}}; return s[n.p & 1].light[i].color * s[n.p & 1].scale;", scaled}, {"Set s = {{a, b, c, d}, 4}; return s.lights[n.p % s.count][i].color;", byReference},
    {"SPACE Light *t[2][2] = {{a, b}, {c, d}}; return t[n.p & 1][n.q & 1][i].color;", twoDimensions}, {"array<SPACE Light *, 4> t = {{a, b, c, d}}; return t[n.p][i].color;", byReference},
    {TABLE "return apart(t, n.p, i) + apart(t, n.q, i);", twoAdded},
};
static const char *const kHelpers =
        "struct Scaled { SPACE Light *light; uint scale; };\nstruct Set { SPACE Light *lights[4]; uint count; };\n"
        "__attribute__((noinline)) static uint4 apart(SPACE Light *thread (&t)[4], uint p, uint i) { return t[p][i].color; }\n"
        "static uint4 in(SPACE Light *thread (&t)[4], uint p, uint i) { return t[p][i].color; }\n";

int main(int argc, char **argv) { @autoreleasepool {
    return lightsMain("i166-tables-of-buffers", kWays, sizeof kWays / sizeof *kWays, kHelpers, "read the buffers that they picked from a table", argc, argv);
} }
