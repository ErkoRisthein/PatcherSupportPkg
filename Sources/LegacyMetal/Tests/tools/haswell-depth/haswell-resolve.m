// Test dylib for HASWELL (AppleIntelHD5000GraphicsMTLDriver, read in the 12.5 driver of PatcherSupportPkg): the two faults found in
// Ivy Bridge's driver, as far as Haswell's has them. Everything here is read from disassembly; NOTHING of it has run on a Haswell GPU.
// Build:  clang -fobjc-arc -Wall -Wextra -dynamiclib -framework Foundation -framework Metal haswell-resolve.m -o haswell-resolve.dylib
//         codesign -f -s - haswell-resolve.dylib
// Use:    DYLD_INSERT_LIBRARIES=.../haswell-resolve.dylib RESOLVE_LOG=1 RESOLVE_HEAP_VIEW=1 RESOLVE_SAMPLES=1 ./test Intel
// Switches (each off unless set to something other than 0):
//   RESOLVE_HEAP_VIEW  fault B: a view of a depth or stencil texture from a heap gets its parent's two ids
//   RESOLVE_SAMPLES    fault A: the pass's sample count goes into the stencil resolve options (depth has it already on Haswell)
//   RESOLVE_LOG        one line per change and per encoder
//   RESOLVE_HEAP       log only: ids, heap offset and options of depth and stencil attachments from a heap, and of views made of them
// Lines are of a disassembly of the driver and the kext (otool -tVj of the 12.5 binaries).
//
// A. Sample count
//   encoder->_pIGRenderEncoder = IGAccelRenderCommandEncoder *p                       driver.s:50263-50264 (setDepthStoreAction:)
//   p + 0xe8    IntelCommandBuffer                                                     driver.s:50267
//   p + 0xa30   IGRenderPass "pass" (Ivy Bridge: 0x990); its first qword is the pass descriptor     driver.s:50265-50266
//   pass + 0x4ac  u32 sample count of the pass, as 1, 4 or 8 (same as Ivy Bridge)      driver.s:77028-77036, 77516-77524
//   pass + 0x4cc  u32 state, bit 26 = "the pass has resolve options" (Ivy Bridge: 0x4bc); tested at endEncoding as byte p+0xeff
//                 bit 2                                                                driver.s:76349, 63130
//   pass + 0x838  u32 mode flags = token + 0x18 (Ivy Bridge: 0x7a8): bits 8-9 depth at the end (0x100 resolve to another texture,
//                 0x200 store, 0x300 both), 10-11 stencil the same (0x400, 0x800, 0xc00), 12-13 depth at the start (0x1000 load,
//                 0x2000 HiZ not yet prepared), 14-15 stencil at the start (0x4000 load)      driver.s:76349-76352, 76577-76589, 76735-76798
//   pass + 0xdc0  depth sResolveBufferOptions (0xb0 bytes) = token + 0x5a0             driver.s:76674-76680; kext.s:37139, 38940
//   pass + 0xe70  stencil sResolveBufferOptions = token + 0x650                        driver.s:76530-76575; kext.s:38872
//     options qword 0: bits 0-11 slice, 12-15 level, 16-27 ?, 28-32 SAMPLE COUNT (the count itself); qword 1 (+8): the id the kernel
//     keys heap textures by, 0 = none (Ivy Bridge: -1); u32 +0x14: offset in the heap (_res+0xe0)    driver.s:76242-76249
//   pass + 0xfa0  depth texture (MTLIGAccelTexture *), + 0xfb0 stencil texture         driver.s:76733, 76576
//   Depth: every path writes pass+0x4ac into the options (driver.s:76674-76680, 76871-76877), so depth does NOT have fault A.
//   Stencil with load action Load or store action Store: a constant 1 (0x10000000, driver.s:76574-76575): fault A. Stencil with a
//   resolve texture (store action 2 or 3) gets pass+0x4ac (driver.s:76638-76644).
//   The kernel reads (q0 >> 28) & 0x1f into depth_resolve_params_t+0x70, and into +0x74 if the resolve is one of stencil (else 1)
//   (kext.s:39723-39730). What submitDepthResolve does with +0x74 was not read: that the 1 hurts is inferred from Ivy Bridge.
//   At endEncoding: if (state bit 26) p[0x9a8] = p + 0x1268 (= pass + 0x838), p[0x9b0] = p + 0x1950 (driver.s:63130-63135); 0x9a8 is
//   command buffer + 0x8c0, as on Ivy Bridge. NULL until then.
//
// B. Views of heap textures
//   -[MTLIGAccelTexture initWithTexture:pixelFormat:textureType:levels:slices:] copies the parent's m_Info (0xf50 bytes,
//   driver.s:14796-14798) and writes one new getUniqueID:0xc to IGResourceId (+0x108) and topLevelResourceID (+0xf0)
//   (driver.s:14837-14841); nothing later in it puts the parent's back, and it keeps flag bit 20. A heap texture gets one
//   getUniqueID:0xc for both and bit 20 (driver.s:18081-18086, 18190).
//   m_Info: pRootTexture +0xe8, topLevelResourceID +0xf0, relativeLevel/-Range/Slice/-Range +0xf8..0xfe, cacheId +0x100,
//   IGResourceId +0x108, resourceOffset +0x110, flags +0x118 (bit 1 hasHiZ, 2 hasSS, 11 validDepth, 13 isTexView, 14 isStencilTexView,
//   18 needsHiZInit, 19 isSeparateStencil, 20 isSubresource, 21 needKMDTracking), fastClearMCS +0x120, textureHeader +0x140.
//   The key in the pass's options is -[MTLIGAccelTexture subresourceID]: IGResourceId if bit 20, else 0 (driver.s:18272-18281,
//   76242-76245). The key in a binding is topLevelResourceID: fragment/vertex driver.s:10656-10659 and 10727-10730, compute
//   driver.s:60416-60417.
//   Kernel: the heap's resource has 0x2000 in the flags at resource+0x1034 (the driver's args+0xeb4, driver.s:23070; Ivy Bridge:
//   0x1000). With that flag and a key other than 0 the kernel uses the entry with that key in the list at resource+0x1210 (next:
//   entry+0x1b8) and makes an empty one if there is none; otherwise the resource's one entry at +0x1038. It does so where a pass marks
//   depth (kext.s:38922-38995 at its end, 37123-37152 and 37969-38046 at its start) and stencil (kext.s:38856-38921, 38996-39058), where a render binding checks
//   (kext.s:36422-36503) and where a compute binding checks (kext.s:63545-63571). So a pass on the texture and a read through a view
//   use different entries: the same fault as on Ivy Bridge. Not read: the blit function's uses (kext.s:42729-43354).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <malloc/malloc.h>
#import <stdatomic.h>

static BOOL gLog, gSamples, gHeapView, gHeap;
#define say(format, ...) fprintf(stderr, "hsw-resolve: " format "\n", ##__VA_ARGS__)

enum { kPass = 0xa30, kCommandBuffer = 0xe8, kOptionsPointer = 0x8c0, kSampleCount = 0x4ac, kState = 0x4cc, kModes = 0x838,
       kDepthOptions = 0xdc0, kStencilOptions = 0xe70, kDepthTexture = 0xfa0, kStencilTexture = 0xfb0 };
enum { kHasResolveOptions = 1u << 26, kDepthModes = 0x3300, kStencilModes = 0xcc00, kSamplesShift = 28 };
static const uint64_t kSamplesMask = 0x1fULL << kSamplesShift;
enum { kTopLevelResourceID = 0xf0, kIGResourceId = 0x108, kResourceOffset = 0x110, kFlags = 0x118, kIsSubresource = 1u << 20 };  // in m_Info

static Class textureClass;
static ptrdiff_t encoderOffset = -1, infoOffset = -1;  // -1: not as read, nothing is touched

static BOOL fromDriver(Class class) {
    const char *image = class ? class_getImageName(class) : NULL;
    return image && strstr(image, "AppleIntelHD5000GraphicsMTLDriver");
}
static uint32_t driverCount(NSUInteger samples) { return samples <= 1 ? 1 : samples <= 4 ? 4 : 8; }  // as driver.s:77028-77036
// Whether a pointer found in the pass is a texture of the driver: a malloc block of that size whose first word is the class
static BOOL isDriverTexture(const void *pointer) {
    return pointer && textureClass && malloc_size(pointer) >= class_getInstanceSize(textureClass) && *(void *const *)pointer == (__bridge void *)textureClass;
}
static char *infoOf(const void *texture) { return (char *)texture + infoOffset; }
static BOOL holdsDepthOrStencil(MTLPixelFormat format) {
    return format == MTLPixelFormatDepth16Unorm || format == MTLPixelFormatDepth32Float || format == MTLPixelFormatStencil8 ||
           format == MTLPixelFormatDepth24Unorm_Stencil8 || format == MTLPixelFormatDepth32Float_Stencil8 ||
           format == MTLPixelFormatX32_Stencil8 || format == MTLPixelFormatX24_Stencil8;
}

// RESOLVE_HEAP (log only): what the pass's options say next to the texture's m_Info. If key or offset differ from the ids and
// resourceOffset, a binding can't find what the pass marked.
static void logHeap(const char *what, const void *texture, const uint64_t *options) {
    if (!gHeap || infoOffset < 0 || !isDriverTexture(texture)) return;
    const char *info = infoOf(texture);
    const uint32_t flags = *(const uint32_t *)(info + kFlags), *o = (const uint32_t *)options;
    if (!(flags & kIsSubresource)) return;
    say("heap %s %p: topLevelResourceID %#llx IGResourceId %#llx resourceOffset %#llx flags %#x sd %#x ss %#x hiz %#x | options q0 %#llx key %#llx "
        "offset(+0x14) %#x ss(+0x20) %#x %#x sd(+0x28) %#x %#x hiz(+0x30) %#x %#x pitch(+0x40) %#x format(+0x4c) %#x",
        what, texture, *(const uint64_t *)(info + kTopLevelResourceID), *(const uint64_t *)(info + kIGResourceId), *(const uint64_t *)(info + kResourceOffset),
        flags, *(const uint32_t *)(info + 0x78), *(const uint32_t *)(info + 0x80), *(const uint32_t *)(info + 0x9c), options[0], options[1],
        o[5], o[8], o[9], o[10], o[11], o[12], o[13], o[16], o[19] & 0xffff);
}

// Puts the pass's sample count where the driver wrote 1. Returns whether it did. NULL reason: nothing to do.
static BOOL setSamples(uint64_t *options, const void *texture, uint32_t count, const char **reason) {
    if (!options[0] || (options[0] & kSamplesMask) >> kSamplesShift != 1) return NO;  // empty, or the pass's count already
    if (!isDriverTexture(texture)) { *reason = "no driver texture where the pass keeps its attachment"; return NO; }
    if (driverCount(((__bridge id<MTLTexture>)texture).sampleCount) != count) { *reason = "pass+0x4ac is not the attachment's sample count"; return NO; }
    options[0] = (options[0] & ~kSamplesMask) | (uint64_t)count << kSamplesShift;
    return YES;
}
static void patch(id encoder, const char *when) {
    static _Atomic int complained;
    if (encoderOffset < 0) return;
    char *p = *(char **)((char *)(__bridge void *)encoder + encoderOffset);
    if (!p) return;  // already ended
    char *pass = p + kPass;
    void *pointer = *(void **)(p + kCommandBuffer + kOptionsPointer);
    const uint32_t count = *(uint32_t *)(pass + kSampleCount), state = *(uint32_t *)(pass + kState), modes = *(uint32_t *)(pass + kModes);
    uint64_t *depth = (uint64_t *)(pass + kDepthOptions), *stencil = (uint64_t *)(pass + kStencilOptions);
    const void *depthTexture = *(void **)(pass + kDepthTexture), *stencilTexture = *(void **)(pass + kStencilTexture);
    const uint64_t depthBefore = depth[0], stencilBefore = stencil[0];
    const char *reason = NULL;
    if (pointer && pointer != pass + kModes) reason = "options pointer is neither NULL nor pass+0x838";
    else if (count != 0 && count != 1 && count != 4 && count != 8) reason = "pass+0x4ac is not 0, 1, 4 or 8";
    else if ((modes & (kDepthModes | kStencilModes)) && !(state & kHasResolveOptions)) reason = "modes set without state bit 26";
    BOOL changedDepth = NO, changedStencil = NO;
    // Without state bit 26 the options aren't sent at all (driver.s:63130); without mode bits the kernel doesn't look at them
    if (!reason && gSamples && count > 1 && (state & kHasResolveOptions)) {
        if (modes & kStencilModes) changedStencil = setSamples(stencil, stencilTexture, count, &reason);
        // Not expected on Haswell: all depth paths write pass+0x4ac. Reported if it happens.
        if (!reason && (modes & kDepthModes)) changedDepth = setSamples(depth, depthTexture, count, &reason);
    }
    if (reason) {
        if (!complained++) say("GUARD FAILED (%s): pointer %p pass+0x838 %p samples %u state %#x modes %#x depth %p q0 %#llx stencil %p q0 %#llx", reason, pointer,
                               (void *)(pass + kModes), count, state, modes, depthTexture, depth[0], stencilTexture, stencil[0]);
        return;
    }
    if (changedDepth) say("UNEXPECTED: depth options had sample count 1 in a pass of %u samples (changed)", count);
    if (state & kHasResolveOptions) {
        if (modes & kDepthModes) logHeap("depth", depthTexture, depth);
        if (modes & kStencilModes) logHeap("stencil", stencilTexture, stencil);
    }
    if (gLog) say("%s enc %p samples %u state %#x modes %#x | depth %p q0 %#llx->%#llx key %#llx | stencil %p q0 %#llx->%#llx key %#llx%s", when,
                  (__bridge void *)encoder, count, state, modes, depthTexture, depthBefore, depth[0], depth[1], stencilTexture, stencilBefore, stencil[0], stencil[1],
                  changedStencil ? " (stencil sample count set)" : "");
}

// Replaces a method of exactly this class and returns what was there (the driver's or LegacyMetalCompat's, whichever came first)
static IMP hook(Class class, const char *name, IMP replacement) {
    SEL selector = sel_registerName(name);
    Method method = class_getInstanceMethod(class, selector);
    if (!method) { say("%s has no %s", class_getName(class), name); return NULL; }
    IMP original = method_getImplementation(method);
    if (!class_addMethod(class, selector, replacement, method_getTypeEncoding(method))) method_setImplementation(method, replacement);
    return original;
}

static void (*originalEnd)(id, SEL);
static void endEncoding(id self, SEL _cmd) {
    patch(self, "end");  // after any store action setter, before IGAccelRenderCommandEncoder::endEncoding hands the options over
    originalEnd(self, _cmd);
}
// The setters call generateResolveOptions again (driver.s:50291, 50330), which writes the options anew
static void (*originalDepthStore)(id, SEL, MTLStoreAction), (*originalStencilStore)(id, SEL, MTLStoreAction);
static void setDepthStoreAction(id self, SEL _cmd, MTLStoreAction action) {
    originalDepthStore(self, _cmd, action);
    patch(self, "depth store");
}
static void setStencilStoreAction(id self, SEL _cmd, MTLStoreAction action) {
    originalStencilStore(self, _cmd, action);
    patch(self, "stencil store");
}
static id (*originalMakeEncoder)(id, SEL, MTLRenderPassDescriptor *);
static id makeEncoder(id self, SEL _cmd, MTLRenderPassDescriptor *descriptor) {
    id encoder = originalMakeEncoder(self, _cmd, descriptor);
    Class class = objc_getClass("MTLIGAccelRenderCommandEncoder");
    if (encoder && class && [encoder isKindOfClass:class]) patch(encoder, "begin");  // for a pass the driver sends before its end
    return encoder;
}

// B. The view gets its parent's two ids (the parent's own, already corrected if it is a view itself). An init: no ARC on these.
static void shareIds(void *view, void *parent) {
    if (infoOffset < 0 || view == parent || !isDriverTexture(view) || !isDriverTexture(parent)) return;
    char *mine = infoOf(view), *theirs = infoOf(parent);
    const uint32_t flags = *(uint32_t *)(mine + kFlags), parentFlags = *(uint32_t *)(theirs + kFlags);
    if (!(parentFlags & kIsSubresource) || !holdsDepthOrStencil(((__bridge id<MTLTexture>)parent).pixelFormat)) return;
    uint64_t *top = (uint64_t *)(mine + kTopLevelResourceID), *own = (uint64_t *)(mine + kIGResourceId);
    const uint64_t parentTop = *(uint64_t *)(theirs + kTopLevelResourceID), parentOwn = *(uint64_t *)(theirs + kIGResourceId), topBefore = *top, ownBefore = *own;
    // as read: the view's two ids are equal and new, the parent's two are equal and not 0, and the view kept the heap flag
    const BOOL asRead = topBefore == ownBefore && topBefore != parentTop && parentTop == parentOwn && parentTop != 0 && (flags & kIsSubresource);
    if (gHeap || !asRead)
        say("%sheap view %p: ids %#llx/%#llx flags %#x offset %#llx, parent %p ids %#llx/%#llx flags %#x offset %#llx%s", asRead ? "" : "GUARD FAILED ", view,
            topBefore, ownBefore, flags, *(uint64_t *)(mine + kResourceOffset), parent, parentTop, parentOwn, parentFlags, *(uint64_t *)(theirs + kResourceOffset),
            asRead ? "" : "; left alone");
    if (!asRead || !gHeapView) return;
    *top = *own = parentOwn;
    if (gLog) say("heap view %p (flags %#x): both ids %#llx -> %#llx (parent %p)", view, flags, ownBefore, parentOwn, parent);
}
static void *(*originalInitView)(void *, SEL, void *, MTLPixelFormat, MTLTextureType, NSRange, NSRange);
static void *initView(void *self, SEL _cmd, void *parent, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices) {
    void *view = originalInitView(self, _cmd, parent, format, type, levels, slices);
    if (view && parent) shareIds(view, parent);
    return view;
}

static BOOL isOn(const char *name) {
    const char *value = getenv(name);
    return value && *value && strcmp(value, "0");
}
__attribute__((constructor)) static void install(void) {
    gLog = isOn("RESOLVE_LOG"), gSamples = isOn("RESOLVE_SAMPLES"), gHeapView = isOn("RESOLVE_HEAP_VIEW"), gHeap = isOn("RESOLVE_HEAP");
    NSArray *devices = MTLCopyAllDevices();  // loads the drivers
    (void)devices;
    Class encoder = objc_getClass("MTLIGAccelRenderCommandEncoder"), commandBuffer = objc_getClass("MTLIGAccelCommandBuffer"),
          texture = objc_getClass("MTLIGAccelTexture");
    if (!fromDriver(encoder) || !fromDriver(commandBuffer) || !fromDriver(texture)) {
        say("GUARD FAILED: the classes are not from AppleIntelHD5000GraphicsMTLDriver (%s); nothing hooked", encoder ? class_getImageName(encoder) : "no class");
        return;
    }
    textureClass = texture;
    Ivar pointer = class_getInstanceVariable(encoder, "_pIGRenderEncoder"), info = class_getInstanceVariable(texture, "m_Info");
    const char *encoding = info ? ivar_getTypeEncoding(info) : "";
    // m_Info as in the 12.5 driver: the fields around the ids, the flag bits up to validDepth and around isSubresource (bit 20)
    if (info && strstr(encoding, "\"pRootTexture\"@\"MTLIGAccelTexture\"\"topLevelResourceID\"Q\"relativeLevel\"S\"relativeLevelRange\"S\"relativeSlice\"S"
                                 "\"relativeSliceRange\"S\"cacheId\"Q\"IGResourceId\"Q\"resourceOffset\"Q\"\"{?=\"mcsValid\"b1\"hasHiZ\"b1") &&
        strstr(encoding, "\"canUseSWSwizzle\"b1\"validTarget\"b1\"validDepth\"b1") &&
        strstr(encoding, "\"needsHiZInit\"b1\"isSeparateStencil\"b1\"isSubresource\"b1\"needKMDTracking\"b1"))
        infoOffset = ivar_getOffset(info);
    else say("GUARD FAILED: m_Info is not laid out as read; RESOLVE_HEAP_VIEW and RESOLVE_HEAP do nothing");
    if (infoOffset >= 0 && (gHeapView || gHeap))
        originalInitView = (void *)hook(texture, "initWithTexture:pixelFormat:textureType:levels:slices:", (IMP)initView);
    if (!pointer) say("GUARD FAILED: no ivar _pIGRenderEncoder; RESOLVE_SAMPLES does nothing");
    else if (gSamples || gLog || gHeap) {
        encoderOffset = ivar_getOffset(pointer);
        originalMakeEncoder = (void *)hook(commandBuffer, "renderCommandEncoderWithDescriptor:", (IMP)makeEncoder);
        originalEnd = (void *)hook(encoder, "endEncoding", (IMP)endEncoding);
        originalDepthStore = (void *)hook(encoder, "setDepthStoreAction:", (IMP)setDepthStoreAction);
        originalStencilStore = (void *)hook(encoder, "setStencilStoreAction:", (IMP)setStencilStoreAction);
        if (!originalMakeEncoder || !originalEnd || !originalDepthStore || !originalStencilStore) {
            say("GUARD FAILED: a hook is missing, see above; RESOLVE_SAMPLES does nothing");
            encoderOffset = -1;
        }
    }
    say("installed: log %d samples %d heap view %d heap log %d", gLog, gSamples, gHeapView, gHeap);
}
