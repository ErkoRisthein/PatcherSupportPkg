// WebGL, WebGPU and GPU rendering in browsers: Safari and other WebKit apps, Chrome, Brave, Edge and Electron apps.
#import "LegacyMetalCompat.h"
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>

// Browsers draw with ANGLE, which turns its Metal renderer down three times on these Macs: the Mac's model is older than 2016,
// the GPU is of family 1 only, the GPU is NVIDIA's. The GPUs manage what ANGLE needs when it leaves out what their drivers
// lack: swizzled views, stencil MSAA resolves, compares with gradients. (s31, s63, s69)
// Chromium asks macOS which GPU drives the main display before ANGLE checks the model, and that loads the driver and this library.
// WebKit's WebGPU offers no adapter on a GPU of family 1 either. It may have one only with ZeroedTextures.m: it counts on new
// textures being zero, and web pages could read freed GPU memory otherwise.
// LEGACY_METAL_ANGLE=0 turns it off.
static const char kWebKitANGLE[] = "libANGLE-shared.dylib";
static const char kModelANGLEAccepts[] = "MacBookPro13,3";
static const char kFeaturesOff[] = "hasTextureSwizzle:hasStencilAutoResolve:allowSamplerCompareGradient:disableMetalOnNvidia";
static const char kFeaturesOnInWebKit[] = "hasEvents";  // off on NVIDIA; Safari 18 loses every context without GL_ARB_sync

// Chromium is one image, "Google Chrome Framework", "Electron Framework" and the like, with ANGLE and Dawn (its WebGPU) inside.
static BOOL isChromium(const char *image) {
    static const char kSuffix[] = " Framework";
    const size_t length = strlen(image), suffix = sizeof kSuffix - 1;
    return length > suffix && !strcmp(image + length - suffix, kSuffix);
}
// libGLESv2.dylib: ANGLE's own build, which apps bring along
static BOOL holdsANGLE(const char *image) { return !strcmp(image, kWebKitANGLE) || !strcmp(image, "libGLESv2.dylib") || isChromium(image); }

static void addToEnvironment(const char *variable, const char *features) {
    const char *set = getenv(variable);
    NSString *all = set && *set ? [NSString stringWithFormat:@"%s:%s", set, features] : @(features);
    setenv(variable, all.UTF8String, 1);
}
static void chooseANGLEFeatures(BOOL forWebKit) {  // ANGLE reads them after its model and family checks
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        addToEnvironment("ANGLE_FEATURE_OVERRIDES_DISABLED", kFeaturesOff);
        if (forWebKit) addToEnvironment("ANGLE_FEATURE_OVERRIDES_ENABLED", kFeaturesOnInWebKit);
    });
}

static CFTypeRef registryProperty(io_registry_entry_t entry, CFStringRef key, CFAllocatorRef allocator, IOOptionBits options) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(entry, key, allocator, options);
    const char *caller = callerImage(__builtin_return_address(0));
    if (!value || !CFEqual(key, CFSTR("model")) || !holdsANGLE(caller) || !IOObjectConformsTo(entry, "IOPlatformExpertDevice")) return value;
    CFRelease(value);
    chooseANGLEFeatures(!strcmp(caller, kWebKitANGLE));
    report("ANGLE's model check passed in %s", caller);
    return CFDataCreate(allocator, (const UInt8 *)kModelANGLEAccepts, sizeof kModelANGLEAccepts);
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
    if (originalSupportsFamily(self, _cmd, family)) return YES;
    if (family != MTLGPUFamilyMac2 || forDawnsExtras) return NO;
    // WebCore asks for the GPU's family before it starts ANGLE
    const BOOL forANGLE = holdsANGLE(caller) || !strcmp(caller, "WebCore"), forWebGPU = !strcmp(caller, "WebGPU");
    if (!forANGLE && !forWebGPU) return NO;
    if (forANGLE) chooseANGLEFeatures(!strcmp(caller, kWebKitANGLE) || !strcmp(caller, "WebCore"));
    report("%s's GPU family check passed", caller);
    return YES;
}

static void passModelCheck(const struct mach_header *image, intptr_t slide) {
    Dl_info info;
    if (!dladdr(image, &info) || !info.dli_fname || !holdsANGLE(fileName(info.dli_fname))) return;
    if (!redirectImport(image, slide, (void *)IORegistryEntryCreateCFProperty, (void *)registryProperty))
        report("ANGLE's model check not found in %s", fileName(info.dli_fname));
}

void installANGLE(void) {
    if (originalSupportsFamily || switchedOff("LEGACY_METAL_ANGLE")) return;
    Method method = class_getInstanceMethod(objc_getClass("_MTLDevice"), @selector(supportsFamily:));
    if (!method) return;
    originalSupportsFamily = (BOOL (*)(id, SEL, MTLGPUFamily))method_setImplementation(method, (IMP)supportsFamily);
    _dyld_register_func_for_add_image(passModelCheck);
}
