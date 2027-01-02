// Stands in for macOS's ForceFeedback.framework, a small library for game controllers that Chromium's framework names (Chrome, Brave, Electron
// apps) and no library of macOS does. That way ANGLE's check of the Mac's model gets its answer (../LegacyMetalCompat/ModelCheck.m) in
// Chromium's GPU process on a Mac with one GPU, where nothing else of this folder is loaded by then.
// All its functions go to Apple's own library, whose code every process has mapped in the shared cache. The one initializer that never runs
// there registers a clean-up at exit.
#import "../LegacyMetalCompat/ANGLE.h"
#include <crt_externs.h>
#include <mach-o/loader.h>

static const char kApplesPath[] = "/System/Library/Frameworks/ForceFeedback.framework/Versions/A/ForceFeedback";
extern const void *_dyld_get_shared_cache_range(size_t *length);
typedef struct { uint64_t address, modified, inode; uint32_t path, padding; } CachedImage;
typedef struct { uint64_t address, size, fileOffset; uint32_t mostProtection, protection; } CachedMapping;
// Of the cache's header: the offset of its mappings, which start where the header ends, and its images' offset and count (macOS 12 and newer)
enum { kMappingsField = 0x10, kImagesField = 0x1C0, kHeaderWithImages = kImagesField + 2 * sizeof(uint32_t) };

static const struct mach_header_64 *appleLibrary(intptr_t *slide) {
    size_t length;
    const char *cache = _dyld_get_shared_cache_range(&length);
    if (!cache || strncmp(cache, "dyld_v1", 7)) return NULL;
    const uint32_t mappings = *(const uint32_t *)(cache + kMappingsField);
    if (mappings < kHeaderWithImages) return NULL;
    *slide = (intptr_t)cache - (intptr_t)((const CachedMapping *)(cache + mappings))->address;
    const uint32_t *images = (const uint32_t *)(cache + kImagesField);
    const CachedImage *image = (const CachedImage *)(cache + images[0]);
    for (uint32_t i = 0; i < images[1]; i++)
        if (!strcmp(cache + image[i].path, kApplesPath)) return (const struct mach_header_64 *)(image[i].address + *slide);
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
        if (command->cmd == LC_DYLD_INFO_ONLY) offset = ((const struct dyld_info_command *)command)->export_off;
    }
    return linkEdit && offset ? linkEdit + offset : NULL;
}

__attribute__((naked)) static void noForceFeedback(void) { __asm__("movl $0x80004002, %eax\n retq\n"); }  // FFERR_NOINTERFACE
#define EACH_FUNCTION(X) X(0, FFIsForceFeedback) X(1, FFCreateDevice) X(2, FFReleaseDevice) X(3, FFDeviceCreateEffect) X(4, FFDeviceReleaseEffect) \
    X(5, FFDeviceEscape) X(6, FFDeviceGetForceFeedbackCapabilities) X(7, FFDeviceGetForceFeedbackProperty) X(8, FFDeviceGetForceFeedbackState) \
    X(9, FFDeviceSendForceFeedbackCommand) X(10, FFDeviceSetCooperativeLevel) X(11, FFDeviceSetForceFeedbackProperty) X(12, FFEffectDownload) \
    X(13, FFEffectEscape) X(14, FFEffectGetEffectStatus) X(15, FFEffectGetParameters) X(16, FFEffectSetParameters) X(17, FFEffectStart) \
    X(18, FFEffectStop) X(19, FFEffectUnload)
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
        appleFunctions[i] = offset ? (const char *)library + offset : (const void *)noForceFeedback;
    }
}

static BOOL isChromiumsGPUProcess(void) {
    for (char **argument = *_NSGetArgv(); *argument; argument++)
        if (!strcmp(*argument, "--type=gpu-process")) return YES;
    return NO;
}

__attribute__((constructor)) static void loaded(void) {
    findAppleFunctions();
    if (isChromiumsGPUProcess()) installModelCheck();
}
