// a69-equal-stores: `d[0] = 5; d[j] = 7; d[0] = 5;` where j may be 0. GCN: d[0] was 7 after that. SC (AMD's own compiler) gives equal operations one number,
// and for a store it only counted the address and the value, not what memory was like before: the second store was the first one again. In a function's own
// arrays both stores stayed, but a read after the second one got what had been read after the first. a35 is the same fault, seen from the reads.
// Fix: AMDTextureAtomics (countMemoryAsInputOfStores, numberEachOwnArrayStore).
// Checks: each pattern below on eight numbers, in the three kinds of memory, in kernels, vertex and fragment functions, against the same code run here.
#define PATTERNS(DO) \
    DO(a_store_between, { d[0] = 5; d[u[0] & 7] = 77; d[0] = 5; }) \
    DO(the_same_variable, { uint x = u[3]; d[2] = x; d[u[0] & 7] = 77; d[2] = x; }) \
    DO(computed_places, { uint j = u[1] & 7; d[j] = 5; d[u[0] & 7] = 77; d[j] = 5; }) \
    DO(a_read_after_each, { uint j = u[0] & 7; d[1] = 5; uint t = d[j]; d[j] = 77; d[1] = 5; d[6] = d[j] * 3 + t; }) \
    DO(a_read_of_the_other_place, { d[0] = 5; uint t = d[u[0] & 7]; d[u[1] & 7] = 77; d[0] = 5; d[7] = d[u[0] & 7] * 3 + t; }) \
    DO(counting_through_pointers, { MEMORY uint *a = d + (u[0] & 3); MEMORY uint *b = d + (u[1] & 3); (*a)++; *b = 7; (*a)++; *b = 7; (*a)++; }) \
    DO(three_times, { d[3] = 5; d[u[0] & 7] = 77; d[3] = 5; d[u[1] & 7] = 78; d[3] = 5; }) \
    DO(a_store_in_a_branch, { d[0] = 5; if (u[2] & 1) d[u[0] & 7] = 77; d[0] = 5; }) \
    DO(the_second_in_a_branch, { d[0] = 5; d[u[0] & 7] = 77; if (u[2] & 1) d[0] = 5; }) \
    DO(both_sides_of_a_branch, { d[0] = 5; if (u[2] & 1) { d[u[0] & 7] = 77; d[0] = 5; } else { d[u[1] & 7] = 78; d[0] = 5; } }) \
    DO(in_a_loop, { for (uint k = 0; k < 4; k++) { d[0] = 5; d[u[k] & 7] += k + 1; } }) \
    DO(in_a_long_loop, { for (uint k = 0; k < (u[1] & 31); k++) { d[2] = 5; d[(u[0] + k) & 7] ^= k * 3; } }) \
    DO(a_swap_there_and_back, { uint a = u[0] & 7; uint b = u[1] & 7; uint t = d[a]; d[a] = d[b]; d[b] = t; t = d[a]; d[a] = d[b]; d[b] = t; }) \
    DO(cleared_twice, { for (uint k = 0; k < 4; k++) d[k] = 0; d[u[0] & 7] = 77; for (uint k = 0; k < 4; k++) d[k] = 0; }) \
    DO(read_cleared_read, { d[4] = 0; uint s = d[u[0] & 7]; d[u[1] & 7] += s + 1; d[4] = 0; s = s * 3 + d[u[1] & 7]; d[u[2] & 7] += s; d[4] = 0; d[5] ^= s; }) \
    DO(equal_stores_into_a_large_array, { uint v[64]; for (uint k = 0; k < 64; k++) v[k] = u[k & 7] * (k + 1); uint a = u[0] & 63; uint b = u[1] & 63; uint s = 0; for (uint k = 0; k < 9; k++) { v[a] += 1; v[b] = 7; v[a] += 1; v[b] = 7; s = s * 3 + v[a]; } d[0] = s; d[1] = v[b]; d[2] = v[u[2] & 63]; }) \
    DO(a_read_between_in_a_large_array, { uint v[64]; for (uint k = 0; k < 64; k++) v[k] = u[k & 7] * (k + 1); uint a = u[0] & 63; uint b = u[1] & 63; uint c = u[2] & 63; v[a] = 5; uint r = v[c]; v[b] = r * 3; v[a] = 5; d[0] = v[b]; d[1] = v[c]; v[b] = 9; v[a] = 5; d[2] = v[b] + v[c]; d[3] = r; }) \
    DO(swaps_in_a_large_array, { uint v[64]; for (uint k = 0; k < 64; k++) v[k] = u[k & 7] * (k + 1); for (uint k = 0; k < 20; k++) { uint a = (u[0] + k) & 63; uint b = (u[1] + k * 3) & 63; uint t = v[a]; v[a] = v[b]; v[b] = t; v[5] = 1; } d[0] = v[0]; d[1] = v[5]; d[2] = v[u[2] & 63]; d[3] = v[u[3] & 63]; }) \
    DO(equal_bytes_into_a_large_array, { uchar v[64]; for (uint k = 0; k < 64; k++) v[k] = (uchar)(u[k & 7] * (k + 1)); uint a = u[0] & 63; uint b = u[1] & 63; uint s = 0; for (uint k = 0; k < 9; k++) { v[a] += 1; v[b] = 7; v[a] += 1; v[b] = 7; s = s * 3 + v[a]; } d[0] = s; d[1] = v[b]; d[2] = v[u[2] & 63]; })
#import "storepatterns.h"

int main(int argc, char **argv) {
    return runStorePatterns(argc, argv, "a69-equal-stores", "AMD", "lost the second of two equal stores",
        "that store the same twice keep both stores");
}
