// i172-reads-before-stores: `a = p[4]; p[j] = b; c = p[5];` where j may be 5. Haswell, Ivy Bridge: c was what p[5] held before the store, in buffers, in
// threadgroup memory and in a function's own arrays. Apple's compiler reads numbers within 16 bytes of each other at once, where the first of them was read; it
// asks whether a store in between may change one, but asked about the instructions instead of their addresses, and always heard no. Plain OCLP 3.0.0 has it, too.
// Fix: IntelTextureAtomics (aliasOfAccesses; what is read at once then goes the short way, readWordsAtOnce).
// Checks: each pattern below on eight numbers, in the three kinds of memory, in kernels, vertex and fragment functions, against the same code run here.
#define PATTERNS(DO) \
    DO(the_same_number, { uint t = d[5]; d[u[0] & 7] = 77; d[0] += d[5] * 3 + t; }) \
    DO(the_next_number, { uint t = d[4]; d[u[0] & 7] = 77; d[0] += d[5] * 3 + t; }) \
    DO(the_number_before, { uint t = d[5]; d[u[0] & 7] = 77; d[0] += d[4] * 3 + t; }) \
    DO(the_third_number_after, { uint t = d[2]; d[u[0] & 7] = 77; d[0] += d[5] * 3 + t; }) \
    DO(all_numbers_around, { uint t = d[4]; d[u[0] & 7] ^= 77; d[0] += (d[3] ^ d[5] * 3) + d[6] * 5 + t; }) \
    DO(a_computed_place, { uint j = u[1] & 3; uint t = d[j]; d[u[0] & 7] = 77; d[7] ^= d[j + 1] * 3 + t; }) \
    DO(two_stores, { uint t = d[4]; d[u[0] & 7] = 77; t ^= d[5]; d[u[1] & 7] = 78; d[0] += d[6] * 3 + t; }) \
    DO(stores_through_pointers, { MEMORY uint *p = d + (u[0] & 3); MEMORY uint *q = d + 1 + (u[1] & 3); uint t = *p; *q = t + 1; d[7] ^= p[1] * 3 + *p; }) \
    DO(a_swap, { uint a = u[0] & 7; uint b = u[1] & 7; uint t = d[a]; d[a] = d[b]; d[b] = t; d[2] += d[3] * 3; }) \
    DO(a_store_in_a_branch, { uint t = d[4]; if (u[2] & 1) d[u[0] & 7] = 77; d[0] += d[5] * 3 + t; }) \
    DO(a_loop_over_neighbours, { for (uint k = 0; k < 7; k++) d[k] = d[k + 1] ^ d[u[k] & 7]; }) \
    DO(places_read_in_a_loop, { for (uint k = 0; k < 8; k++) d[d[k] & 7] ^= 77 + k; }) \
    DO(a_sort, { for (uint n = 0; n < 7; n++) for (uint k = 0; k < 7 - n; k++) if (d[k] > d[k + 1]) { uint t = d[k]; d[k] = d[k + 1]; d[k + 1] = t; } }) \
    DO(swaps_in_a_loop, { for (uint k = 0; k < 7; k++) { uint j = (k * 5 + u[k]) & 7; uint t = d[k]; d[k] = d[j]; d[j] = t; } }) \
    DO(five_from_any_place, { uint j = u[2] & 3; d[u[0] & 7] = 9; uint s = 0; for (uint k = 0; k < 5; k++) s = (s * 33) ^ d[j + k]; d[7] = s; }) \
    DO(a_sum_while_storing, { uint s = 0; for (uint k = 0; k < 6; k++) { s += d[k] * 3 + d[k + 1]; d[(k + u[1]) & 7] = s; } d[7] ^= s; })
#import "storepatterns.h"

int main(int argc, char **argv) {
    return runStorePatterns(argc, argv, "i172-reads-before-stores", "Intel", "read what was there before a store",
        "that read and store in turns read what was stored");
}
