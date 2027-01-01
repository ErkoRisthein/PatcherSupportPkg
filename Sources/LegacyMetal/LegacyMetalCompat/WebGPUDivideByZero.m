// WebGPU in Safari and other WebKit apps, on every Intel processor.
#import "LegacyMetalCompat.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <os/lock.h>
#include <stdatomic.h>

// A view of a destroyed texture (a canvas's is destroyed when the page resizes the canvas) has no pixel format, and WebGPU rounds up
// to a multiple of its format's alignment, 0, when a render pass starts on it. On Apple silicon a division by zero gives 0, and the
// page gets a validation error; Intel's traps, Safari's GPU process dies, and every page loses its WebGL and WebGPU. So WebCore's
// calls into WebGPU go through here: such views are remembered, and a pass that starts on one gets more color attachments than
// WebGPU allows, which it checks before it divides: the page gets its validation error. (s28)
// A signal handler won't do: WebKit's sandbox, closed before the Metal driver loads, denies sigaction.
// Until a page has made such a view nothing else is looked at. LEGACY_METAL_WEBGPU_DIVIDE=0 turns it off.

typedef struct {  // the start of WebGPU.h's WGPURenderPassDescriptor
    const void *nextInChain, *label;
    size_t colorAttachmentCount;
    const void *colorAttachments;
} PassDescriptor;
typedef struct { const void *target[2], *rest[8]; } ColorAttachment;  // target: the view and the texture, one of them NULL
enum { kMostColorAttachments = 8, kViews = 64 };

static const void *formatlessViews[kViews];  // the last ones; a view made later at the same address takes its place out
static unsigned nextView;
static os_unfair_lock viewsLock = OS_UNFAIR_LOCK_INIT;
static _Atomic BOOL anyFormatless;
static uint8_t destroyedFlag;  // where a texture says that it is destroyed

static void rememberView(const void *view, BOOL formatless) {
    os_unfair_lock_lock(&viewsLock);
    for (unsigned i = 0; i < kViews; i++)
        if (formatlessViews[i] == view) formatlessViews[i] = NULL;
    if (formatless) formatlessViews[nextView++ % kViews] = view;
    os_unfair_lock_unlock(&viewsLock);
}
static BOOL isFormatless(const void *view) {
    if (!view) return NO;
    BOOL found = NO;
    os_unfair_lock_lock(&viewsLock);
    for (unsigned i = 0; i < kViews && !found; i++) found = formatlessViews[i] == view;
    os_unfair_lock_unlock(&viewsLock);
    return found;
}
static BOOL startsOnFormatlessView(const PassDescriptor *pass) {
    if (pass->colorAttachmentCount > kMostColorAttachments || !pass->colorAttachments) return NO;
    const ColorAttachment *attachments = pass->colorAttachments;
    for (size_t i = 0; i < pass->colorAttachmentCount; i++)
        if (isFormatless(attachments[i].target[0]) || isFormatless(attachments[i].target[1])) return YES;
    return NO;
}

static const void *(*originalCreateView)(const uint8_t *, const void *);
static const void *createView(const uint8_t *texture, const void *descriptor) {
    const BOOL destroyed = texture[destroyedFlag];
    const void *view = originalCreateView(texture, descriptor);
    if (destroyed) anyFormatless = YES;
    if (view && anyFormatless) rememberView(view, destroyed);
    return view;
}
static void *(*originalBeginRenderPass)(void *, PassDescriptor *);
static void *beginRenderPass(void *encoder, PassDescriptor *pass) {
    if (!anyFormatless || !startsOnFormatlessView(pass)) return originalBeginRenderPass(encoder, pass);
    report("WebGPU: a render pass on a destroyed texture's view is refused");
    const size_t count = pass->colorAttachmentCount;
    pass->colorAttachmentCount = kMostColorAttachments + 1;
    void *made = originalBeginRenderPass(encoder, pass);
    pass->colorAttachmentCount = count;
    return made;
}

// The flag's offset in a texture, from wgpuTextureIsValid, which answers "destroyed, or has a Metal texture". 0 if its code looks different.
static uint8_t findDestroyedFlag(const uint8_t *isValid) {
    enum { Any = -1, OffsetAt = 2, SearchedBytes = 48 };
    static const short kCheck[] = {0x80, 0x7f, Any, 0,        // cmpb $0, <offset>(%rdi)
                                   0x75, Any,                 // jne
                                   0x31, Any,                 // xorl
                                   0x48, 0x83, 0x7f, Any, 0,  // cmpq $0, <the Metal texture>(%rdi)
                                   0x0f, 0x95};               // setne
    enum { Length = sizeof kCheck / sizeof *kCheck };
    for (int start = 0; isValid && start < SearchedBytes; start++) {
        int same = 0;
        while (same < Length && (kCheck[same] == Any || kCheck[same] == isValid[start + same])) same++;
        if (same == Length) return isValid[start + OffsetAt];
    }
    return 0;
}

static void watchWebCore(const struct mach_header *image, intptr_t slide) {
    static const struct mach_header *webCore;
    static intptr_t webCoreSlide;
    Dl_info info;
    if (originalBeginRenderPass || !dladdr(image, &info) || !info.dli_fname) return;
    if (!strcmp(fileName(info.dli_fname), "WebCore")) webCore = image, webCoreSlide = slide;
    else if (strcmp(fileName(info.dli_fname), "WebGPU")) return;
    void *view = dlsym(RTLD_DEFAULT, "_Z21wgpuTextureCreateViewP15WGPUTextureImplPK25WGPUTextureViewDescriptor");
    void *pass = dlsym(RTLD_DEFAULT, "_Z33wgpuCommandEncoderBeginRenderPassP22WGPUCommandEncoderImplPK24WGPURenderPassDescriptor");
    if (!webCore || !view || !pass) return;  // the other one isn't there yet
    destroyedFlag = findDestroyedFlag(dlsym(RTLD_DEFAULT, "_Z18wgpuTextureIsValidP15WGPUTextureImpl"));
    if (!destroyedFlag) return report("WebGPU: another version, its division by zero stays");
    originalCreateView = view;
    originalBeginRenderPass = pass;
    const BOOL redirected = redirectImport(webCore, webCoreSlide, view, (void *)createView) &&
                            redirectImport(webCore, webCoreSlide, pass, (void *)beginRenderPass);
    report("WebGPU: render passes on destroyed textures' views %s", redirected ? "are refused" : "not found in WebCore");
}

void installWebGPUDivideByZero(void) {
    static BOOL installed;
    if (installed || switchedOff("LEGACY_METAL_WEBGPU_DIVIDE")) return;
    installed = YES;
    _dyld_register_func_for_add_image(watchWebCore);
}
