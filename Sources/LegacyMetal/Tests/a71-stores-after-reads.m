// a71-stores-after-reads: `v[p] = 7; v[1] = 4; s = v[q]; v[2] = 8; r = v[w];` in a function's own array. GCN: s was 8 where q is 2. SC (AMD's own compiler) kept
// the state of each fixed place on its own, so that a read at a computed place no longer held back the next store to a fixed one, which then came first.
// Fix: AMDTextureAtomics (keepOwnArraysInOneState).
// Checks: each pattern below on eight numbers, in the three kinds of memory, in kernels, vertex and fragment functions, against the same code run here.
#define PATTERNS(DO) \
    DO(a_store_after_the_read, { d[u[0] & 7] = 77; d[1] = 4; uint s = d[u[1] & 7]; d[2] = 8; uint r = d[u[2] & 7]; d[3] = s * 3 + r; }) \
    DO(only_fixed_stores, { d[1] = 4; uint s = d[u[1] & 7]; d[2] = 8; uint r = d[u[2] & 7]; d[1] = 5; s = s * 3 + d[u[3] & 7]; d[3] = s * 3 + r; }) \
    DO(one_place_again_and_again, { uint s = 0; d[2] = 1; s += d[u[0] & 7]; d[2] = 2; s = s * 3 + d[u[1] & 7]; d[2] = 3; s = s * 3 + d[u[2] & 7]; d[2] = s; }) \
    DO(the_same_read_twice, { uint j = u[0] & 7; uint s = d[j]; d[2] = 8; s = s * 3 + d[j]; d[3] = 9; s = s * 3 + d[j]; d[4] = s; }) \
    DO(all_places, { uint s = 0; for (uint k = 0; k < 8; k++) { s = s * 3 + d[u[k] & 7]; d[k] = k * 5; } d[0] = s; }) \
    DO(before_a_branch, { uint s = d[u[0] & 7]; if (u[2] & 1) d[2] = 8; s = s * 3 + d[u[1] & 7]; d[2] = 9; s = s * 3 + d[u[3] & 7]; d[5] = s; }) \
    DO(in_a_loop, { uint s = 0; for (uint k = 0; k < (u[3] & 15); k++) { s = s * 3 + d[(u[0] + k) & 7]; d[2] = s; s ^= d[(u[1] + k) & 7]; d[5] = k; } d[6] = s; }) \
    DO(stores_around_two_reads, { d[0] = 1; d[u[0] & 7] = 77; uint s = d[u[1] & 7]; uint r = d[u[2] & 7]; d[0] = 2; d[1] = 3; s = s * 3 + d[u[3] & 7]; d[7] = s * 5 + r; }) \
    DO(a_stack, { uint n = 0; uint s = 0; d[n++] = u[1]; d[n++] = u[2]; for (uint k = 0; k < 5; k++) { s = s * 3 + d[--n]; d[0] = s; if (u[k] & 1) d[n++] = k; d[n++] = s ^ k; } d[7] = s; }) \
    DO(fixed_stores_into_a_large_array, { uint v[20][3]; for (uint q = 0; q < 20; q++) for (uint z = 0; z < 3; z++) v[q][z] = u[(q + z) & 7] * (q * 2 + z); uint s = d[3] * 3 + v[u[1] % 20][u[7] % 3]; v[6][1] = v[u[6] % 20][u[2] % 3]; v[6][1] = 7; s = s * 3 + v[u[3] % 20][u[2] % 3]; v[0][2] = d[5] + 255; v[1][2] = 0; d[0] = s; d[1] = s * 3 + v[u[7] % 20][u[6] % 3]; d[3] = v[1][1]; d[4] = v[u[6] % 20][u[2] % 3]; d[5] = v[u[5] % 20][1]; d[6] = v[6][1]; d[7] = v[3][2]; }) \
    DO(a_large_array_of_bytes, { uchar v[20][5]; for (uint q = 0; q < 20; q++) for (uint z = 0; z < 5; z++) v[q][z] = (uchar)(u[(q + z) & 7] * (q * 2 + z)); uint s = u[3]; v[4][3] = (uchar)(v[u[4] % 20][u[0] % 5] - 1); v[1][4] = 1; uint r = s * 3 + v[u[7] % 20][u[7] % 5]; v[7][3] = v[u[0] % 20][4]; for (uint k = 0; k < 3; k++) { v[3][3] = 255; s = s * 3 + v[u[6] % 20][u[4] % 5]; v[0][3] = v[u[0] % 20][u[5] % 5]; } v[5][0] = v[u[2] % 20][u[3] % 5]; v[1][2] = v[u[6] % 20][u[0] % 5]; s = s * 3 + v[5][2]; d[0] = s; d[1] = r; d[2] = v[4][1]; d[3] = v[u[1] % 20][4]; d[4] = v[4][2]; d[5] = v[3][u[2] % 5]; d[6] = v[5][0]; d[7] = v[u[1] % 20][u[2] % 5]; }) \
    DO(pairs_in_a_large_array, { uint x[20][3]; uint y[20][3]; for (uint q = 0; q < 20; q++) for (uint z = 0; z < 3; z++) { x[q][z] = u[(q + z) & 7] * (q * 2 + z); y[q][z] = x[q][z]; } uint s = u[3]; uint r = 1; x[6][1] = 0; r = s * 3 + y[u[7] % 20][u[4] % 3]; s = s * 3 + y[u[3] % 20][u[3] % 3]; r = s * 3 + x[7][u[2] % 3]; s = s * 3 + y[u[6] % 20][u[2] % 3]; x[3][2] = s; x[6][1] = y[u[7] % 20][u[3] % 3] ^ s; x[7][2] = s; y[7][2] = s; x[6][2] = r; y[6][2] = r; x[4][2] = s; y[4][2] = s; d[0] = s; d[1] = r; d[2] = y[2][1]; d[3] = y[u[0] % 20][u[2] % 3]; d[4] = x[3][2]; d[5] = x[u[2] % 20][u[7] % 3]; d[6] = y[7][2]; d[7] = y[u[3] % 20][u[5] % 3]; })
#import "storepatterns.h"

int main(int argc, char **argv) {
    return runStorePatterns(argc, argv, "a71-stores-after-reads", "AMD", "read what was stored later",
        "that read before they store read what was there");
}
