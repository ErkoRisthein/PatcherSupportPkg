// regs <limit MB>: build: clang -O1 -mavx regs.c -o regs; run: sudo ./regs 100 (root is only for the limit). Fills the vector registers with a pattern and touches new memory until the kernel's soft memory limit is crossed;
// says whether the registers still hold the pattern after each page fault
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t size);
int main(int n, char **a) {
    int mb = n > 1 ? atoi(a[1]) : 100; struct { int32_t active; uint32_t activeFlags; int32_t inactive; uint32_t inactiveFlags; } limits = {mb, 0, mb, 0}; int r = memorystatus_control(7, getpid(), 0, &limits, sizeof limits);  // 7: set both limits, 0: not fatal
    printf("soft limit %d MB: %s\n", mb, r ? strerror(errno) : "set");
    size_t size = (size_t)(mb + 60) << 20; char *p = mmap(0, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    uint8_t pattern[32], x[16][16], y[32]; memset(pattern, 0xC9, 32); int lost = 0; uint32_t csr0 = 0x9f80, csr = 0;   // 0x9f80: flush to zero on, to see whether MXCSR survives
    for (size_t at = 0; at < size; at += 4096) {
        __asm__ volatile("ldmxcsr %[c0]\n vmovdqu (%[pat]), %%ymm0\n movdqa %%xmm0, %%xmm1\n movdqa %%xmm0, %%xmm7\n movdqa %%xmm0, %%xmm15\n"
                         "movb $1, (%[page])\n"                                  // the page fault
                         "vmovdqu %%ymm0, (%[y])\n movdqu %%xmm1, 16(%[x])\n movdqu %%xmm7, 112(%[x])\n movdqu %%xmm15, 240(%[x])\n stmxcsr %[c]\n vzeroupper\n"
                         : [c] "=m"(csr) : [pat] "r"(pattern), [page] "r"(p + at), [y] "r"(y), [x] "r"(x), [c0] "m"(csr0) : "memory", "xmm0", "xmm1", "xmm7", "xmm15");
        int low = memcmp(y, pattern, 16), high = memcmp(y + 16, pattern, 16), x1 = memcmp(x[1], pattern, 16), x7 = memcmp(x[7], pattern, 16), x15 = memcmp(x[15], pattern, 16);
        if ((low || high || x1 || x7 || x15 || csr != csr0) && lost++ < 5)
            printf("REGISTERS CHANGED at the page fault %.1f MB in: xmm0 %s (%02x), ymm0's upper half %s, xmm1 %s, xmm7 %s, xmm15 %s, mxcsr %x\n", at / 1048576.0, low ? "lost" : "kept", y[0], high ? "lost" : "kept", x1 ? "lost" : "kept", x7 ? "lost" : "kept", x15 ? "lost" : "kept", csr);
    }
    printf("%zu page faults, registers changed at %d\n", size / 4096, lost); return 0;
}
