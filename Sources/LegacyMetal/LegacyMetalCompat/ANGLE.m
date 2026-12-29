// WebGL, WebGPU and GPU rendering in browsers: Safari and other WebKit apps, Chrome, Brave, Edge and Electron apps.
#import "ANGLE.h"

// Browsers draw with ANGLE, which turns its Metal renderer down three times on these Macs: the Mac's model is older than 2016,
// the GPU is of family 1 only, the GPU is NVIDIA's. The GPUs manage what ANGLE needs when it leaves out what their drivers
// lack: swizzled views, stencil MSAA resolves, compares with gradients. (s31, s63, s69)
// ModelCheck.m answers the first one.
// WebKit's WebGPU offers no adapter on a GPU of family 1 either. It may have one only with ZeroedTextures.m: it counts on new
// textures being zero, and web pages could read freed GPU memory otherwise.
// LEGACY_METAL_ANGLE=0 turns it off.

static const char kFeaturesOff[] = "hasTextureSwizzle:hasStencilAutoResolve:allowSamplerCompareGradient:disableMetalOnNvidia";
static const char kFeaturesOnInWebKit[] = "hasEvents";  // off on NVIDIA; Safari 18 loses every context without GL_ARB_sync

// WebCore asks for the GPU's family before it starts ANGLE.
static BOOL isWebKit(const char *image) { return !strcmp(image, kWebKitANGLE) || !strcmp(image, "WebCore"); }
static void addToEnvironment(const char *variable, const char *features) {
    const char *set = getenv(variable);
    NSString *all = set && *set ? [NSString stringWithFormat:@"%s:%s", set, features] : @(features);
    setenv(variable, all.UTF8String, 1);
}
static void chooseFeatures(const char *caller) {  // ANGLE reads them after it has asked for the GPU's family
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        addToEnvironment("ANGLE_FEATURE_OVERRIDES_DISABLED", kFeaturesOff);
        if (isWebKit(caller)) addToEnvironment("ANGLE_FEATURE_OVERRIDES_ENABLED", kFeaturesOnInWebKit);
    });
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
static BOOL supportsFamily(id self, SEL _cmd, MTLGPUFamily family) {
    const void *address = __builtin_return_address(0);
    const char *caller = callerImage(address);
    const BOOL forDawnsExtras = isChromium(caller) && isForSubgroupsOrSwizzles(family, address);
    const BOOL forANGLE = holdsANGLE(caller) || isWebKit(caller), forWebGPU = !strcmp(caller, "WebGPU");
    if (forANGLE) chooseFeatures(caller);
    if (originalSupportsFamily(self, _cmd, family)) return YES;
    if (family != MTLGPUFamilyMac2 || forDawnsExtras || (!forANGLE && !forWebGPU)) return NO;
    report("%s's GPU family check passed", caller);
    return YES;
}

void installANGLE(void) {
    if (originalSupportsFamily || switchedOff("LEGACY_METAL_ANGLE")) return;
    Method method = class_getInstanceMethod(objc_getClass("_MTLDevice"), @selector(supportsFamily:));
    if (!method) return;
    originalSupportsFamily = (BOOL (*)(id, SEL, MTLGPUFamily))method_setImplementation(method, (IMP)supportsFamily);
    installModelCheck();
}
