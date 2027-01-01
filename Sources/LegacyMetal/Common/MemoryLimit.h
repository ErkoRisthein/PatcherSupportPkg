// Crosses the compiler service's memory limit at a harmless moment.
//
// Metal compiles shaders in a process that has a soft memory limit: 100 MB on macOS 15, 500 MB on macOS 26. The first time it's crossed the
// kernel takes a snapshot of the process, and the thread that crossed it comes back from the page fault with all its vector registers zero (a
// kernel bug: any process with such a limit has it, on Macs of every age). If it was copying memory, zeros are copied from there on: the
// compiler crashes later, mostly with "double free". Shaders with a few thousand buffer reads did that in half of their builds.
// The old compilers need the most memory for large shaders: Godot's material shaders take 400 MB.
//
// It happens once in a process' life. So shortly before the limit is reached it's crossed on purpose here, in a function: no vector register
// has to survive a call. libmalloc calls malloc_logger, a variable that debugging tools set, at each allocation; nothing happens there but
// adding up, and at each MB a look at the footprint. A process that stays small pays nothing more. (s124) LEGACY_METAL_MEMORY_LIMIT=0 turns it off.
#pragma once
#include <dlfcn.h>
#include <libproc.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <unistd.h>

typedef void (*MallocLogger)(uint32_t type, uintptr_t zone, uintptr_t second, uintptr_t third, uintptr_t result, uint32_t framesToSkip);
enum { kLoggedAllocation = 2, kLoggedDeallocation = 4 };  // libmalloc's stack_logging.h; realloc is both, its new size the third argument
static MallocLogger *mallocLogger;
static const uint64_t kMegabyte = 1 << 20, kLimitMargin = 16 << 20;
static uint64_t nextLimit, allocatedSinceLook;  // several threads add without care: it's only about when to look
static int crossingLimit;

static uint64_t memoryFootprint(void) {
    struct rusage_info_v4 usage;
    return proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&usage) ? 0 : usage.ri_phys_footprint;
}

// Writes to the page; whether a vector register was lost over it. The control registers for rounding are lost with them: a function has to
// leave those as they were.
static int losesRegisters(char *page) {
    uint64_t before[2] = {0x5a5a5a5a5a5a5a5aull, 0x5a5a5a5a5a5a5a5aull}, after[2];
    uint32_t vectorControl;
    uint16_t x87Control;
    __asm__ volatile("stmxcsr %0\n\tfnstcw %1" : "=m"(vectorControl), "=m"(x87Control));
    __asm__ volatile("movdqu (%1), %%xmm0\n\tmovb $1, (%0)\n\tmovdqu %%xmm0, (%2)" : : "r"(page), "r"(before), "r"(after) : "xmm0", "memory");
    __asm__ volatile("ldmxcsr %0\n\tfldcw %1" : : "m"(vectorControl), "m"(x87Control));
    return before[0] != after[0] || before[1] != after[1];
}

static void limitIsBehind(uint64_t footprint) {
    nextLimit = footprint < 500 * kMegabyte && nextLimit < 500 * kMegabyte ? 500 * kMegabyte : 0;
    if (!nextLimit) *mallocLogger = NULL;
}

static void crossMemoryLimit(uint64_t footprint) {
    const size_t size = (size_t)(nextLimit + kLimitMargin - footprint), page = 4096;
    char *memory = (char *)mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    int crossed = memory == (char *)MAP_FAILED;
    for (size_t at = 0; at < size && !crossed; at += page) crossed = losesRegisters(memory + at);
    if (memory != (char *)MAP_FAILED) munmap(memory, size);
    if (crossed) limitIsBehind(UINT64_MAX);
    else limitIsBehind(nextLimit);  // not there: a macOS with the higher limit, or one without the bug
}

static void countAllocation(uint32_t type, uintptr_t zone, uintptr_t second, uintptr_t third, uintptr_t result, uint32_t framesToSkip) {
    (void)zone, (void)result, (void)framesToSkip;
    if (!(type & kLoggedAllocation)) return;
    const uint64_t size = type & kLoggedDeallocation ? third : second;
    if ((allocatedSinceLook += size) < kMegabyte) return;
    allocatedSinceLook = 0;
    const uint64_t footprint = memoryFootprint();
    if (!nextLimit || footprint + size + kLimitMargin < nextLimit || __sync_lock_test_and_set(&crossingLimit, 1)) return;
    if (footprint < nextLimit) crossMemoryLimit(footprint);
    else limitIsBehind(footprint);
    __sync_lock_release(&crossingLimit);
}

static void watchMemoryLimit(void) {
    const char *setting = getenv("LEGACY_METAL_MEMORY_LIMIT");
    if ((setting && !strcmp(setting, "0")) || strcmp(getprogname(), "MTLCompilerService")) return;
    mallocLogger = (MallocLogger *)dlsym(RTLD_DEFAULT, "malloc_logger");
    if (!mallocLogger || *mallocLogger) return;  // a debugging tool's, or the other GPU's adapter was first
    nextLimit = 100 * kMegabyte;
    *mallocLogger = countAllocation;
}
