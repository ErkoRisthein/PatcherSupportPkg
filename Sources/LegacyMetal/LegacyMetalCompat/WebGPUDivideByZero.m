// WebGPU in Safari and other WebKit apps, on every Intel processor.
#import "LegacyMetalCompat.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <signal.h>
#include <sys/ucontext.h>

// WebKit rounds sizes up to a multiple of an alignment that is 0 for a canvas texture whose canvas has been resized since. On Apple
// silicon a division by zero gives 0, and the page gets a validation error; Intel's `div` traps, Safari's GPU process dies, and
// every page loses its WebGL and WebGPU. So a division by zero in WebGPU's own code gives 0 here too, if it is by a register.
// Those by a value in memory are in writeTexture and in clearing a texture, which such a canvas texture doesn't reach. (s28)
// LEGACY_METAL_WEBGPU_DIVIDE=0 turns it off.
static uintptr_t webGPUStart, webGPUEnd;  // the framework's code

// Back to the interrupted code. Returning from the handler doesn't work there: sigreturn fails in WebKit's GPU process, and
// _sigtramp then ends in ud2. Leaves the red zone alone. The handler uses no floating-point registers, so they still hold.
__attribute__((naked, noreturn)) static void resumeThread(const _STRUCT_X86_THREAD_STATE64 *state) {
    __asm__("movq 0x38(%rdi), %rax\n"  // rsp
            "subq $144, %rax\n"
            "movq 0x88(%rdi), %rcx\n"  // rflags
            "movq %rcx, (%rax)\n"
            "movq 0x80(%rdi), %rcx\n"  // rip
            "movq %rcx, 8(%rax)\n"
            "movq %rax, %rsp\n"
            "movq 0x00(%rdi), %rax\n"
            "movq 0x08(%rdi), %rbx\n"
            "movq 0x10(%rdi), %rcx\n"
            "movq 0x18(%rdi), %rdx\n"
            "movq 0x28(%rdi), %rsi\n"
            "movq 0x30(%rdi), %rbp\n"
            "movq 0x40(%rdi), %r8\n"
            "movq 0x48(%rdi), %r9\n"
            "movq 0x50(%rdi), %r10\n"
            "movq 0x58(%rdi), %r11\n"
            "movq 0x60(%rdi), %r12\n"
            "movq 0x68(%rdi), %r13\n"
            "movq 0x70(%rdi), %r14\n"
            "movq 0x78(%rdi), %r15\n"
            "movq 0x20(%rdi), %rdi\n"
            "popfq\n"
            "retq $128\n");
}

// The length of the `div` or `idiv` by a register that holds 0 at the thread's position, 0 if something else is there.
static unsigned lengthOfDivisionByZero(const _STRUCT_X86_THREAD_STATE64 *state) {
    // the thread state's order, by x86 register number: rax rcx rdx rbx rsp rbp rsi rdi r8-r15
    static const uint8_t kPlace[16] = {0, 2, 3, 1, 7, 6, 5, 4, 8, 9, 10, 11, 12, 13, 14, 15};
    const uint8_t *code = (const uint8_t *)state->__rip;
    const uint8_t rex = (code[0] & 0xf0) == 0x40 ? *code++ : 0, opcode = code[0], operand = code[1];
    if (opcode != 0xf7 || operand < 0xf0) return 0;
    const uint64_t divisor = (&state->__rax)[kPlace[(operand & 7) | (rex & 1) << 3]];
    const BOOL is64Bit = rex & 8;
    if (is64Bit ? divisor : (uint32_t)divisor) return 0;
    return rex ? 3 : 2;
}

static void divisionTrapped(int number, siginfo_t *info, void *context) {
    _STRUCT_X86_THREAD_STATE64 *state = &((ucontext_t *)context)->uc_mcontext->__ss;
    const unsigned length = state->__rip >= webGPUStart && state->__rip < webGPUEnd ? lengthOfDivisionByZero(state) : 0;
    if (length) {
        state->__rax = state->__rdx = 0;
        state->__rip += length;
        resumeThread(state);
    }
    signal(SIGFPE, SIG_DFL);  // the instruction traps again, and the process crashes as it would have
}

static void watchWebGPU(const struct mach_header *image, intptr_t slide) {
    Dl_info info;
    if (webGPUStart || !dladdr(image, &info) || !info.dli_fname || strcmp(fileName(info.dli_fname), "WebGPU")) return;
    unsigned long size = 0;
    const uint8_t *code = getsegmentdata((const struct mach_header_64 *)image, SEG_TEXT, &size);
    if (!code) return;
    webGPUStart = (uintptr_t)code;
    webGPUEnd = webGPUStart + size;
    struct sigaction action = {.sa_flags = SA_SIGINFO | SA_NODEFER};  // SA_NODEFER: resumeThread doesn't unblock SIGFPE
    action.sa_sigaction = divisionTrapped;
    sigaction(SIGFPE, &action, NULL);
    report("a division by zero in WebGPU gives 0");
}

void installWebGPUDivideByZero(void) {
    static BOOL installed;
    if (installed || switchedOff("LEGACY_METAL_WEBGPU_DIVIDE")) return;
    installed = YES;
    _dyld_register_func_for_add_image(watchWebGPU);
}
