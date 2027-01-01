// i175-reads-in-order: `r = d[0]; t = *p; *q = s;` read *p after the store in some large kernels (Haswell, Ivy Bridge), and `d[2] = s; r = d[j];` in a vertex function
// read d[j] before it. Intel's compiler reorders instructions along a graph of what has to stay in order. Of the reads before the first store only one was held
// back from it there, and those of vertex functions weren't in it at all. Plain OCLP 3.0.0 has it, too.
// Fix: IntelTextureAtomics (dependencies::addMissingEdges).
// Checks: each pattern below on eight numbers, in the three kinds of memory, in kernels, vertex and fragment functions, against the same code run here.
#define PATTERNS(DO) \
    DO(a_loop_that_stores_and_reads, { uint s = 0; for (uint k = 0; k < (u[3] & 15); k++) { s = s * 3 + d[(u[0] + k) & 7]; d[2] = s; s ^= d[(u[1] + k) & 7]; d[5] = k; } d[6] = s; }) \
    DO(a_read_between_stores, { uint s = d[u[0] & 7]; d[2] = s * 3; s ^= d[u[1] & 7]; d[5] = s + 1; s += d[u[2] & 7]; d[6] = s; }) \
    DO(a_store_through_a_sum, { uint j = u[0] & 7; uint s = d[j] + 1; d[(s * 7 + u[1]) & 7] = s; d[j] ^= d[u[2] & 7] * 3; }) \
    DO(three_reads_then_a_store, { uint a = d[u[0] & 7]; uint b = d[u[1] & 7]; uint c = d[u[2] & 7]; d[u[3] & 7] = u[4] * 5; d[u[4] & 7] = (a ^ b * 3) + c * 5; }) \
    DO(reads_used_late, { uint r = d[0]; uint t = d[u[0] & 3]; uint w = d[u[1] & 7]; d[u[1] & 7] = r * 3; for (uint k = 0; k < 8; k++) d[k] = d[(k + u[2]) & 7] * 3 + k; d[6] ^= t * 5 + w; }) \
    DO(a_row_turned_in_place, { uint a = d[0]; uint b = d[1]; uint c = d[2]; uint e = d[3]; d[1] = a; d[2] = b; d[3] = c; d[0] = e; for (uint k = 0; k < 6; k++) d[k] += d[(k + u[k]) & 7] * 3; }) \
    DO(sorted_by_neighbours, { for (uint n = 0; n < 4; n++) for (uint k = n & 1; k + 1 < 8; k += 2) { uint a = d[k]; uint b = d[k + 1]; d[k] = a < b ? a : b; d[k + 1] = a < b ? b : a; } }) \
    DO(long_blocks, { const uint a = u[0] & 7, b = u[1] & 7, c = (u[2] >> 3) & 7; uint s = 0, r = 0; MEMORY uint *p = d + (u[3] & 3), *q = d + 1 + (u[4] & 3); r = d[0]; s = s * 3 + r; { const uint t = *p; q[-1] = *p; d[6] = t; } for (uint k = 0; k < 3; k++) { d[b] = d[4]; if (a < b) { d[b] = s; } d[k] = d[(k + a) & 7]; } d[(a ^ 1)] += q[-1]; if (a < b) { *p = s; } for (uint k = 0; k < 7; k++) { if (b < c) { *q = s; r = d[a]; s = s * 3 + r; } else { q[-1] = s; } for (uint k = 0; k < 7; k++) { d[(r & 7)] = r + 1; d[k] = d[k + 1]; } { const uint t = d[0]; *q = d[7]; d[5] = t; } d[k] = s; } if (s & 2) { d[(u[7] & 7)] = s; } { const uint t = d[4]; d[a] = d[5]; d[4] = t; } r = *p; s = s * 3 + r; for (uint k = 0; k < 7; k++) { d[7] = r; d[k] += s; } if (a < b) { d[c] = s; } for (uint k = 0; k < 4; k++) { r = d[3]; s = s * 3 + r; for (uint k = 0; k < 7; k++) { r = d[(r & 7)]; s = s * 3 + r; { const uint t = d[c]; q[-1] = d[5]; *p = t; } d[k] += r; } { const uint t = *q; d[1] = *p; *p = t; } d[k] += d[k + 1]; } d[7] ^= s; }) \
    DO(a_hash_in_place, { uint a = d[0]; uint b = d[1]; uint c = d[2]; uint e = d[3]; for (uint k = 0; k < 8; k++) { a = a * 33 + d[(a ^ k) & 7]; d[b & 7] = a; b ^= d[(c + k) & 7]; d[e & 7] = b; c += a; e ^= c >> 3; } d[4] = a; d[5] = b; d[6] = c; d[7] = e; })
#import "storepatterns.h"

int main(int argc, char **argv) {
    return runStorePatterns(argc, argv, "i175-reads-in-order", "Intel", "read before or after the wrong store",
        "that read and store in turns do so in order");
}
