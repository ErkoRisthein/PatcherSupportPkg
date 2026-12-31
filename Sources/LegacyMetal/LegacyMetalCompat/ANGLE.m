// WebGL, WebGPU and GPU rendering in browsers: Safari and other WebKit apps, Chrome, Brave, Edge and Electron apps.
#import "ANGLE.h"
#include <stdatomic.h>

// Browsers draw with ANGLE, which turns its Metal renderer down three times on these Macs: the Mac's model is older than 2016,
// the GPU is of family 1 only, the GPU is NVIDIA's. The GPUs of family 1 manage what ANGLE needs when it leaves out what their
// drivers lack: swizzled views, stencil MSAA resolves, compares with gradients. AMD's are of family 2 and lack none. (s31, s63, s69)
// ModelCheck.m answers the first one.
// WebKit's WebGPU offers no adapter on a GPU of family 1 either. It may have one only with ZeroedTextures.m: it counts on new
// textures being zero, and web pages could read freed GPU memory otherwise.
// LEGACY_METAL_ANGLE=0 turns it off.

static const char kFeaturesOff[] = "hasTextureSwizzle:hasStencilAutoResolve:allowSamplerCompareGradient:disableMetalOnNvidia";
static const char kFeaturesOnInWebKit[] = "hasEvents";  // off on NVIDIA; Safari 18 loses every context without GL_ARB_sync

// Who asks for the GPU's family. Metal itself does so many times for every texture, in every app, and to find the image of an address
// dyld searches that image's whole symbol table: a new texture took 1.2 ms instead of 0.03. So the answer is kept for each address.
typedef enum { AskedByChromium = 1, AskedByWebKit = 2, AskedByANGLE = 4, AskedByWebGPU = 8 } Asker;
static uint64_t askerInImage(const char *image) {
    const BOOL webKit = !strcmp(image, kWebKitANGLE) || !strcmp(image, "WebCore");  // WebCore asks before it starts ANGLE
    return (isChromium(image) ? AskedByChromium : 0) | (webKit ? AskedByWebKit : 0) | (holdsANGLE(image) || webKit ? AskedByANGLE : 0) |
           (!strcmp(image, "WebGPU") ? AskedByWebGPU : 0);
}
static Asker askerAt(const void *address) {
    enum { kPlaces = 1024, kAddressBits = 56 };
    static _Atomic(uint64_t) places[kPlaces];  // a calling address, and its asker in the bits above
    const uint64_t caller = (uintptr_t)address;
    // Two places to choose from: with one, two callers that share it would take it from each other at every call
    _Atomic(uint64_t) *const choices[] = {&places[(caller ^ caller >> 10) % kPlaces], &places[(caller >> 4 ^ caller >> 17) % kPlaces]};
    for (int i = 0; i < 2; i++) {
        const uint64_t known = atomic_load_explicit(choices[i], memory_order_relaxed);
        if ((known & ((1ull << kAddressBits) - 1)) == caller) return (Asker)(known >> kAddressBits);
    }
    const uint64_t asker = askerInImage(callerImage(address));
    const BOOL firstIsTaken = atomic_load_explicit(choices[0], memory_order_relaxed) != 0;
    atomic_store_explicit(choices[firstIsTaken], asker << kAddressBits | caller, memory_order_relaxed);
    return (Asker)asker;
}

typedef struct { const char *variable, *features; NSString *setBefore; } FeatureList;
static void changeEnvironment(const FeatureList *list, BOOL addOurs) {
    NSString *before = list->setBefore, *ours = @(list->features);
    NSString *value = !addOurs ? before : before.length ? [NSString stringWithFormat:@"%@:%@", before, ours] : ours;
    if (value) setenv(list->variable, value.UTF8String, 1);
    else unsetenv(list->variable);
}
// ANGLE reads them when it starts on a GPU. A browser can start it on both GPUs of a MacBook Pro.
static void chooseFeatures(Asker asker, BOOL driverLacksFamily2) {
    static FeatureList off = {"ANGLE_FEATURE_OVERRIDES_DISABLED", kFeaturesOff, nil}, on = {"ANGLE_FEATURE_OVERRIDES_ENABLED", kFeaturesOnInWebKit, nil};
    static BOOL oursAreSet;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *offBefore = getenv(off.variable), *onBefore = getenv(on.variable);
        off.setBefore = offBefore ? @(offBefore) : nil;
        on.setBefore = onBefore ? @(onBefore) : nil;
    });
    @synchronized(objc_getClass("_MTLDevice")) {
        if (oursAreSet == driverLacksFamily2) return;
        oursAreSet = driverLacksFamily2;
        changeEnvironment(&off, driverLacksFamily2);
        if (asker & AskedByWebKit) changeEnvironment(&on, driverLacksFamily2);
    }
}

// Dawn asks for Apple6 or Mac2 before it offers subgroups, then for Apple7 or Mac2 before texture swizzles, neither of which these
// GPUs can do. Those two questions about Mac2 come right after the one before the "or", from code a few bytes away.
typedef struct { MTLGPUFamily family; uintptr_t caller; } Question;
static BOOL near(Question a, Question b) { return (a.caller > b.caller ? a.caller - b.caller : b.caller - a.caller) < 256; }
static BOOL isForSubgroupsOrSwizzles(MTLGPUFamily family, const void *caller) {
    static __thread Question asked[4];  // on this thread, the newest first
    memmove(asked + 1, asked, 3 * sizeof *asked);
    asked[0] = (Question){family, (uintptr_t)caller};
    if (family != MTLGPUFamilyMac2) return NO;
    const BOOL afterApple6 = asked[1].family == MTLGPUFamilyApple6 && near(asked[0], asked[1]);
    const BOOL afterSubgroups = asked[1].family == MTLGPUFamilyApple7 && asked[2].family == MTLGPUFamilyMac2 && near(asked[1], asked[2]) &&
                                asked[3].family == MTLGPUFamilyApple6 && near(asked[2], asked[3]);
    return afterApple6 || afterSubgroups;
}

static BOOL (*originalSupportsFamily)(id, SEL, MTLGPUFamily);
// Whatever other GPUs the Mac has: the browser has chosen this one already. In Safari on a MacBook Pro with two it is the integrated one.
static BOOL supportsFamily(__unsafe_unretained id self, SEL _cmd, MTLGPUFamily family) {
    const void *address = __builtin_return_address(0);
    const Asker asker = askerAt(address);
    if (!asker) return originalSupportsFamily(self, _cmd, family);
    const BOOL forDawnsExtras = asker & AskedByChromium && isForSubgroupsOrSwizzles(family, address);
    if (asker & AskedByANGLE) chooseFeatures(asker, !originalSupportsFamily(self, _cmd, MTLGPUFamilyMac2));
    if (originalSupportsFamily(self, _cmd, family)) return YES;
    if (family != MTLGPUFamilyMac2 || forDawnsExtras || !(asker & (AskedByANGLE | AskedByWebGPU))) return NO;
    report("%s's GPU family check passed", asker & AskedByWebGPU ? "WebGPU" : "ANGLE");
    return YES;
}

// The last thing ANGLE asks a GPU before it reads the features; for the family it asks only afterwards. Without this it starts on the second
// GPU with the first one's features.
static uint64_t (*originalRegistryID)(id, SEL);
static uint64_t registryID(id self, SEL _cmd) {
    const Asker asker = askerAt(__builtin_return_address(0));
    if (asker & AskedByANGLE) chooseFeatures(asker, !originalSupportsFamily(self, @selector(supportsFamily:), MTLGPUFamilyMac2));
    return originalRegistryID(self, _cmd);
}

void installANGLE(void) {
    if (originalSupportsFamily || switchedOff("LEGACY_METAL_ANGLE")) return;
    Method method = class_getInstanceMethod(objc_getClass("_MTLDevice"), @selector(supportsFamily:));
    if (!method) return;
    originalSupportsFamily = (BOOL (*)(id, SEL, MTLGPUFamily))method_setImplementation(method, (IMP)supportsFamily);
    originalRegistryID = (uint64_t (*)(id, SEL))replaceMethod("MTLIOAccelDevice", "registryID", (IMP)registryID);
    installModelCheck();
}
