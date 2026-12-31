// memory-limit-stress: what a soft memory limit does to a process, and whether Common/MemoryLimit.h prevents it (s124), without a GPU. For root only.
//   mkdir -p build/stress && clang -O2 -I ../Common tools/memory-limit-stress.c -o build/stress/MTLCompilerService   (the name the fix looks for)
//   for s in $(seq 25); do sudo build/stress/MTLCompilerService 100 $s 0; done     prints "<damaged blocks> <blocks>"; LEGACY_METAL_MEMORY_LIMIT=0: without the fix
// <limit MB> <seed> <mode>: a process with a soft memory limit allocates blocks of every size, fills them by memcpy, reallocs, and checks every
// byte. mode 0: allocate + copy at once; 1: also realloc growth; 2: allocates first and fills later (the footprint lags behind the allocations)
#include "MemoryLimit.h"
#include <stdio.h>
#include <errno.h>
extern int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t size);
int main(int c, char **v) {
    const int limit = atoi(v[1]), mode = atoi(v[3]); srandom(atoi(v[2]));
    struct { int32_t a; uint32_t f; int32_t i; uint32_t g; } m = {limit, 0, limit, 0};
    if (memorystatus_control(7, getpid(), 0, &m, sizeof m)) return printf("limit not set: %d\n", errno), 2;
    watchMemoryLimit(); if (nextLimit) nextLimit = (uint64_t)limit * kMegabyte;
    static unsigned char pattern[24 << 20]; for (size_t i = 0; i < sizeof pattern; i++) pattern[i] = (unsigned char)(1 + i % 251);
    enum { N = 20000 }; static unsigned char *p[N]; static size_t n[N]; size_t total = 0; int count = 0; const size_t most = (size_t)(limit * 2) << 20;
    while (total < most && count < N) { int k = random() % 100; size_t s = k < 70 ? 16 + random() % 4000 : k < 97 ? 4096 + random() % 300000 : 1 + (random() % (24 << 20));
        p[count] = malloc(s); n[count] = s; total += s;
        if (mode != 2) { memcpy(p[count], pattern, s); if (mode == 1 && random() % 4 == 0 && s < 12 << 20) { p[count] = realloc(p[count], 2 * s); memcpy(p[count] + s, pattern + s, s); n[count] = 2 * s; total += s; } }
        else if (count >= 40) { int o = count - 40; memcpy(p[o], pattern, n[o]); }
        count++; }
    if (mode == 2) for (int o = count - 40 < 0 ? 0 : count - 40; o < count; o++) memcpy(p[o], pattern, n[o]);
    int bad = 0; for (int i = 0; i < count; i++) if (memcmp(p[i], pattern, n[i])) bad++;
    printf("%d %d\n", bad, count); return bad != 0; }
