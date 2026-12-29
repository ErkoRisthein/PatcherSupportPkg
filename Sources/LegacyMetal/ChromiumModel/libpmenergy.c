// Stands in for macOS's libpmenergy.dylib, a small library that Chromium's framework names (Chrome, Brave, Electron apps), to be in
// their GPU process before ANGLE reads the Mac's model and turns down those from before 2016. On Macs with one GPU nothing else of
// ours is loaded by then. All its functions go to Apple's own library, whose code every process has mapped in the shared cache.
// LEGACY_METAL_ANGLE=0 turns off the answer.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <crt_externs.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

// ---- Apple's functions ------------------------------------------------------------------------------------------------
extern const void *_dyld_get_shared_cache_range(size_t *length);
typedef struct { uint64_t address, modified, inode; uint32_t path, padding; } CachedImage;
enum { kRegionStartField = 0xE0, kImagesField = 0x1C0 };  // of the cache's header: where it was built for, its images' offset and count

static const struct mach_header_64 *appleLibrary(intptr_t *slide) {
    size_t length;
    const char *cache = _dyld_get_shared_cache_range(&length);
    if (!cache || strncmp(cache, "dyld_v1", 7)) return NULL;
    *slide = (intptr_t)cache - *(const intptr_t *)(cache + kRegionStartField);
    const uint32_t *images = (const uint32_t *)(cache + kImagesField);
    const CachedImage *image = (const CachedImage *)(cache + images[0]);
    for (uint32_t i = 0; i < images[1]; i++)
        if (!strcmp(cache + image[i].path, "/usr/lib/libpmenergy.dylib")) return (const struct mach_header_64 *)(image[i].address + *slide);
    return NULL;
}

static uint64_t readNumber(const uint8_t **at) {
    uint64_t value = 0;
    for (int shift = 0;; shift += 7) {
        const uint8_t byte = *(*at)++;
        value |= (uint64_t)(byte & 0x7F) << shift;
        if (!(byte & 0x80)) return value;
    }
}
// The offset of an exported function in its library, 0 if there is none.
static uint64_t exportedOffset(const uint8_t *trie, const char *name) {
    const uint8_t *node = trie;
    for (;;) {
        const uint64_t size = readNumber(&node);
        if (!*name) {
            if (!size) return 0;
            const uint64_t flags = readNumber(&node);
            return flags ? 0 : readNumber(&node);  // flags: re-exported, absolute, ...
        }
        node += size;
        uint8_t branches = *node++;
        const uint8_t *next = NULL;
        for (; branches && !next; branches--) {
            const char *label = (const char *)node;
            const size_t length = strlen(label);
            node += length + 1;
            const uint64_t child = readNumber(&node);
            if (!strncmp(name, label, length)) next = trie + child, name += length;
        }
        if (!next) return 0;
        node = next;
    }
}
static const uint8_t *exportsOf(const struct mach_header_64 *library, intptr_t slide) {
    const struct load_command *command = (const struct load_command *)(library + 1);
    const uint8_t *linkEdit = NULL;
    uint32_t offset = 0;
    for (uint32_t i = 0; i < library->ncmds; i++, command = (const struct load_command *)((const char *)command + command->cmdsize)) {
        const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
        if (command->cmd == LC_SEGMENT_64 && !strcmp(segment->segname, SEG_LINKEDIT)) linkEdit = (const uint8_t *)(segment->vmaddr + slide - segment->fileoff);
        if (command->cmd == LC_DYLD_EXPORTS_TRIE) offset = ((const struct linkedit_data_command *)command)->dataoff;
    }
    return linkEdit && offset ? linkEdit + offset : NULL;
}

__attribute__((naked)) static void returnZero(void) { __asm__("xorl %eax, %eax\n xorps %xmm0, %xmm0\n retq\n"); }
#define EACH_FUNCTION(X) X(0, pm_energy_impact) X(1, pm_energy_impact_internal) X(2, pm_mach_time_to_ns) X(3, pm_task_add) \
    X(4, pm_task_add_version) X(5, pm_task_subtract) X(6, pm_task_subtract_version)
#define NAME(number, name) "_" #name,
static const char *const kNames[] = {EACH_FUNCTION(NAME)};
enum { FunctionCount = sizeof kNames / sizeof *kNames };
__attribute__((used)) static const void *appleFunctions[FunctionCount] __asm__("_appleFunctions");
#define PASS_ON(number, name) __attribute__((naked, visibility("default"))) void name(void) { __asm__("jmpq *_appleFunctions+8*" #number "(%rip)\n"); }
EACH_FUNCTION(PASS_ON)

static void findAppleFunctions(void) {
    intptr_t slide = 0;
    const struct mach_header_64 *library = appleLibrary(&slide);
    const uint8_t *exports = library ? exportsOf(library, slide) : NULL;
    for (int i = 0; i < FunctionCount; i++) {
        const uint64_t offset = exports ? exportedOffset(exports, kNames[i]) : 0;
        appleFunctions[i] = offset ? (const char *)library + offset : (const void *)returnZero;
    }
}

// ---- ANGLE's question for the Mac's model -----------------------------------------------------------------------------
static const char kModelANGLEAccepts[] = "MacBookPro13,3";
static CFTypeRef registryProperty(io_registry_entry_t entry, CFStringRef key, CFAllocatorRef allocator, IOOptionBits options) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(entry, key, allocator, options);
    if (!value || !CFEqual(key, CFSTR("model")) || !IOObjectConformsTo(entry, "IOPlatformExpertDevice")) return value;
    CFRelease(value);
    return CFDataCreate(allocator, (const UInt8 *)kModelANGLEAccepts, sizeof kModelANGLEAccepts);
}

static bool writePointer(void **pointer, void *value) {
    const mach_vm_address_t page = trunc_page((mach_vm_address_t)pointer);
    if (mach_vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY)) return false;
    *pointer = value;
    mach_vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ);
    return true;
}
// Makes the image's calls of `original` go to `replacement`: its import stubs are jmp *offset(%rip).
static bool redirectImport(const struct mach_header_64 *image, intptr_t slide, void *original, void *replacement) {
    const struct load_command *command = (const struct load_command *)(image + 1);
    for (uint32_t i = 0; i < image->ncmds; i++, command = (const struct load_command *)((const char *)command + command->cmdsize)) {
        const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
        const struct section_64 *section = (const struct section_64 *)(segment + 1);
        for (uint32_t j = 0; command->cmd == LC_SEGMENT_64 && j < segment->nsects; j++) {
            if ((section[j].flags & SECTION_TYPE) != S_SYMBOL_STUBS || !section[j].reserved2) continue;
            const uint8_t *stub = (const uint8_t *)(section[j].addr + slide), *end = stub + section[j].size;
            for (; stub < end; stub += section[j].reserved2) {
                int32_t offset;
                memcpy(&offset, stub + 2, sizeof offset);
                void **pointer = (void **)(stub + 6 + offset);
                if (stub[0] == 0xFF && stub[1] == 0x25 && *pointer == original) return writePointer(pointer, replacement);
            }
        }
    }
    return false;
}

static bool isChromiumsGPUProcess(void) {
    for (char **argument = *_NSGetArgv(); argument && *argument; argument++)
        if (!strcmp(*argument, "--type=gpu-process")) return true;
    return false;
}
static bool endsWith(const char *text, const char *end) {
    const size_t length = strlen(text), endLength = strlen(end);
    return length >= endLength && !strcmp(text + length - endLength, end);
}
static void answerANGLE(void) {
    const char *setting = getenv("LEGACY_METAL_ANGLE");
    if ((setting && !strcmp(setting, "0")) || !isChromiumsGPUProcess()) return;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {  // "Google Chrome Framework", "Electron Framework" and the like
        const char *path = _dyld_get_image_name(i);
        if (path && endsWith(path, " Framework"))
            redirectImport((const struct mach_header_64 *)_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i),
                           (void *)IORegistryEntryCreateCFProperty, (void *)registryProperty);
    }
}

__attribute__((constructor)) static void start(void) {
    findAppleFunctions();
    answerANGLE();
}
