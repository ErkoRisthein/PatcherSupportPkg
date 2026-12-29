// Redirects the calls one loaded image makes to an imported function, as __interpose does for libraries loaded at launch.
#import "LegacyMetalCompat.h"
#include <mach/mach.h>
#include <mach/mach_vm.h>

// The pointer an x86-64 import stub (jmp *offset(%rip)) jumps through. In the shared cache an image's own pointer table is
// empty and its stubs use a table all images share, so the stubs lead to the pointer in both cases.
static void **stubPointer(const uint8_t *stub) {
    enum { StubSize = 6 };
    if (stub[0] != 0xFF || stub[1] != 0x25) return NULL;
    int32_t offset;
    memcpy(&offset, stub + 2, sizeof offset);
    return (void **)(stub + StubSize + offset);
}

// The page gets back the protection it had: while an image loads, dyld and objc still write to it. WebKit's GPU process may not
// ask for it (its sandbox denies mach_vm_region) but may change it: there the page stays writable.
BOOL writePointer(void **pointer, void *value) {
    mach_vm_address_t region = (mach_vm_address_t)pointer;
    mach_vm_size_t size;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object;
    BOOL known = !mach_vm_region(mach_task_self(), &region, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object);
    vm_address_t page = (vm_address_t)pointer & ~(vm_address_t)(vm_page_size - 1);
    if (vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY)) return NO;
    __atomic_store_n(pointer, value, __ATOMIC_RELEASE);  // another thread jumping through it gets the old one or the new one
    if (known) vm_protect(mach_task_self(), page, vm_page_size, false, info.protection);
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
