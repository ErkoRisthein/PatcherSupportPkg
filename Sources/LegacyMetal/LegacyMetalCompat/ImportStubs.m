// Redirects the calls one loaded image makes to an imported function, as __interpose does for libraries loaded at launch, and tells
// which image a call comes from.
#import "LegacyMetalCompat.h"
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>

const char *fileName(const char *path) {
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

const char *callerImage(const void *returnAddress) {
    Dl_info info;
    return dladdr(returnAddress, &info) && info.dli_fname ? fileName(info.dli_fname) : "";
}

// The pointer an x86-64 import stub (jmp *offset(%rip)) jumps through. In the shared cache an image's own pointer table is
// empty and its stubs use a table all images share, so the stubs lead to the pointer in both cases.
static void **stubPointer(const uint8_t *stub) {
    enum { StubSize = 6 };
    if (stub[0] != 0xFF || stub[1] != 0x25) return NULL;
    int32_t offset;
    memcpy(&offset, stub + 2, sizeof offset);
    return (void **)(stub + StubSize + offset);
}

// The page gets back the protection it had: while an image loads, dyld and objc still write to it. A second mapping of the page tells
// which one that is: WebKit's GPU process may do that, but its sandbox denies mach_vm_region.
static BOOL readProtection(mach_vm_address_t page, vm_prot_t *protection) {
    mach_vm_address_t mapping = 0;
    vm_prot_t most;
    if (mach_vm_remap(mach_task_self(), &mapping, vm_page_size, 0, VM_FLAGS_ANYWHERE, mach_task_self(), page, false, protection, &most, VM_INHERIT_NONE))
        return NO;
    mach_vm_deallocate(mach_task_self(), mapping, vm_page_size);
    return YES;
}
BOOL writePointer(void **pointer, void *value) {
    mach_vm_address_t page = trunc_page((mach_vm_address_t)pointer);
    vm_prot_t protection;
    if (!readProtection(page, &protection)) return NO;
    if (mach_vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY)) return NO;
    __atomic_store_n(pointer, value, __ATOMIC_RELEASE);  // a thread jumping through it right now gets the old one or the new one
    mach_vm_protect(mach_task_self(), page, vm_page_size, false, protection);
    return YES;
}

static BOOL redirectStubs(const struct section_64 *stubs, intptr_t slide, void *original, void *replacement) {
    const uint8_t *code = (const uint8_t *)(stubs->addr + slide);
    for (uint64_t at = 0; at + stubs->reserved2 <= stubs->size; at += stubs->reserved2) {
        void **pointer = stubPointer(code + at);
        if (pointer && *pointer == original) return writePointer(pointer, replacement);
    }
    return NO;
}

BOOL redirectImport(const struct mach_header *image, intptr_t slide, void *original, void *replacement) {
    const struct load_command *command = (const struct load_command *)((const struct mach_header_64 *)image + 1);
    for (uint32_t i = 0; i < image->ncmds; i++, command = (const struct load_command *)((const char *)command + command->cmdsize)) {
        if (command->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
        const struct section_64 *section = (const struct section_64 *)(segment + 1);
        for (uint32_t j = 0; j < segment->nsects; j++)
            if ((section[j].flags & SECTION_TYPE) == S_SYMBOL_STUBS && section[j].reserved2)
                return redirectStubs(&section[j], slide, original, replacement);
    }
    return NO;
}
