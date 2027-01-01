// a70-joined-stores: `d[0] = 1; d[j] = 7; d[1] = 2;` where j may be 0. GCN: d[0] was 1 after that. SC (AMD's own compiler) joins stores to neighbouring places
// into one, where the last of them was. A read in between kept it from doing so, a store to another place didn't, though that may be the same place.
// Fix: AMDTextureAtomics (keepStoresInOrder). Stores that can't hit the same place may still stand in between: the last patterns have such.
// Checks: each pattern below on eight numbers, in the three kinds of memory, in kernels, vertex and fragment functions, against the same code run here.
#define PATTERNS(DO) \
    DO(a_store_between, { d[0] = 1; d[u[0] & 7] = 77; d[1] = 2; }) \
    DO(the_other_way_round, { d[5] = 1; d[u[0] & 7] = 77; d[4] = 2; }) \
    DO(four_neighbours, { d[0] = 1; d[1] = 2; d[u[0] & 7] = 77; d[2] = 3; d[3] = 4; }) \
    DO(a_store_after_each, { d[4] = 1; d[u[0] & 7] = 77; d[5] = 2; d[u[1] & 7] = 78; d[6] = 3; d[u[2] & 7] = 79; d[7] = 4; }) \
    DO(neighbours_at_a_computed_place, { uint j = u[1] & 3; d[j] = 1; d[u[0] & 7] = 77; d[j + 1] = 2; d[j + 2] = 3; }) \
    DO(two_pairs, { uint i = u[0] & 3; uint j = u[1] & 3; d[i] = 1; d[j] = 2; d[i + 1] = 3; d[j + 1] = 4; }) \
    DO(through_pointers, { MEMORY uint *a = d + (u[0] & 3); MEMORY uint *b = d + (u[1] & 3) + 1; a[0] = 1; b[0] = 2; a[1] = 3; b[1] = 4; a[2] = 5; b[2] = 6; }) \
    DO(in_a_loop, { for (uint k = 0; k < 7; k++) { d[k] = k; d[u[k] & 7] = 77 + k; } }) \
    DO(in_a_branch, { if (u[2] & 1) { d[2] = 1; d[u[0] & 7] = 77; d[3] = 2; } else { d[3] = 3; d[u[1] & 7] = 78; d[2] = 4; } }) \
    DO(sums, { d[0] += 1; d[u[0] & 7] += 77; d[1] += 2; }) \
    DO(the_same_place_known, { uint j = u[0] & 3; d[j] = 1; d[j + 1] = 2; d[j] = 3; d[j + 2] = 4; d[j + 1] = 5; }) \
    DO(the_same_place_fixed, { d[0] = u[1]; d[1] = u[2]; d[0] = u[3]; d[2] = u[4]; d[1] = u[5]; }) \
    DO(two_rows_in_turns, { uint j = u[0] & 1; d[j] = 1; d[j + 4] = 2; d[j + 1] = 3; d[j + 5] = 4; d[j + 2] = 5; d[j + 6] = 6; }) \
    DO(fixed_rows_in_turns, { d[0] = u[7]; d[4] = u[6]; d[1] = u[5]; d[5] = u[4]; d[2] = u[3]; d[6] = u[2]; d[3] = u[1]; d[7] = u[0]; })
#import "storepatterns.h"

int main(int argc, char **argv) {
    return runStorePatterns(argc, argv, "a70-joined-stores", "AMD", "stored in the wrong order",
        "that store to neighbours and others in turns keep their order");
}
