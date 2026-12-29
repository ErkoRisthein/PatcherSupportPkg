// WebGL and WebGPU in Safari and other WebKit apps.
#import "LegacyMetalCompat.h"
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>

// WebKit draws WebGL with ANGLE, which turns its Metal renderer down three times on these Macs: the Mac's model is older than
// 2016, the GPU is of family 1 only, the GPU is NVIDIA's. The GPUs manage what ANGLE needs when it leaves out what their
// drivers lack: swizzled views, stencil MSAA resolves, compares with gradients. (s31, s63, s69)
// WebKit's WebGPU offers no adapter on a GPU of family 1 either. It may have one only with ZeroedTextures.m: it counts on new
// textures being zero, and web pages could read freed GPU memory otherwise.
// LEGACY_METAL_WEBKIT_ANGLE=0 turns it off.
static const char kANGLE[] = "libANGLE-shared.dylib";
static const char kModelANGLEAccepts[] = "MacBookPro13,3";
static const char kFeaturesOff[] = "hasTextureSwizzle:hasStencilAutoResolve:allowSamplerCompareGradient:disableMetalOnNvidia";
static const char kFeaturesOn[] = "hasEvents";  // off on NVIDIA; Safari 18 loses every context without GL_ARB_sync

static BOOL calledByANGLE(const void *returnAddress) { return !strcmp(callerImage(returnAddress), kANGLE); }

static void addToEnvironment(const char *variable, const char *features) {
    const char *set = getenv(variable);
    NSString *all = set && *set ? [NSString stringWithFormat:@"%s:%s", set, features] : @(features);
    setenv(variable, all.UTF8String, 1);
}
static void chooseANGLEFeatures(void) {  // ANGLE reads them after its model and family checks
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        addToEnvironment("ANGLE_FEATURE_OVERRIDES_DISABLED", kFeaturesOff);
        addToEnvironment("ANGLE_FEATURE_OVERRIDES_ENABLED", kFeaturesOn);
    });
}

static CFTypeRef registryProperty(io_registry_entry_t entry, CFStringRef key, CFAllocatorRef allocator, IOOptionBits options) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(entry, key, allocator, options);
    if (!value || !CFEqual(key, CFSTR("model")) || !calledByANGLE(__builtin_return_address(0)) ||
        !IOObjectConformsTo(entry, "IOPlatformExpertDevice"))
        return value;
    CFRelease(value);
    chooseANGLEFeatures();
    report("ANGLE's model check passed");
    return CFDataCreate(allocator, (const UInt8 *)kModelANGLEAccepts, sizeof kModelANGLEAccepts);
}

static BOOL (*originalSupportsFamily)(id, SEL, MTLGPUFamily);
static BOOL hasFamilyTwoGPU(void) {
    static dispatch_once_t once;
    static BOOL has;
    dispatch_once(&once, ^{
        for (id<MTLDevice> device in MTLCopyAllDevices()) has |= originalSupportsFamily(device, @selector(supportsFamily:), MTLGPUFamilyMac2);
    });
    return has;
}
static BOOL supportsFamily(id self, SEL _cmd, MTLGPUFamily family) {
    if (originalSupportsFamily(self, _cmd, family)) return YES;
    if (family != MTLGPUFamilyMac2) return NO;
    const char *caller = callerImage(__builtin_return_address(0));
    // WebCore asks for the GPU's family before it starts ANGLE
    BOOL forANGLE = !strcmp(caller, kANGLE) || !strcmp(caller, "WebCore"), forWebGPU = !strcmp(caller, "WebGPU");
    if (!(forANGLE || forWebGPU) || hasFamilyTwoGPU()) return NO;
    if (forANGLE) chooseANGLEFeatures();
    report("%s's GPU family check passed", caller);
    return YES;
}

static void passModelCheck(const struct mach_header *image, intptr_t slide) {
    Dl_info info;
    if (!dladdr(image, &info) || !info.dli_fname || strcmp(fileName(info.dli_fname), kANGLE)) return;
    if (!redirectImport(image, slide, (void *)IORegistryEntryCreateCFProperty, (void *)registryProperty))
        report("ANGLE's model check not found");
}

void installWebKitANGLE(void) {
    if (originalSupportsFamily || switchedOff("LEGACY_METAL_WEBKIT_ANGLE")) return;
    Method method = class_getInstanceMethod(objc_getClass("_MTLDevice"), @selector(supportsFamily:));
    if (!method) return;
    originalSupportsFamily = (BOOL (*)(id, SEL, MTLGPUFamily))method_setImplementation(method, (IMP)supportsFamily);
    _dyld_register_func_for_add_image(passModelCheck);
}
