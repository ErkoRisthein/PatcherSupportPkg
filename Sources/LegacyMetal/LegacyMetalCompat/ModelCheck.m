// ANGLE's check of the Mac's model, in browsers and the apps built like them.
// It comes after the driver has loaded in WebKit, and in Chromium on a Mac with two GPUs, where Chromium first asks macOS which one drives the
// main display. With one GPU it comes before, so ForceFeedback.framework's stand-in (../ForceFeedback) is built with this file too.
#import "ANGLE.h"
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>

static const char kModelANGLEAccepts[] = "MacBookPro13,3";

// Chromium is one image, "Google Chrome Framework", "Electron Framework" and the like, with ANGLE and Dawn (its WebGPU) inside.
BOOL isChromium(const char *image) {
    static const char kSuffix[] = " Framework";
    const size_t length = strlen(image), suffix = sizeof kSuffix - 1;
    return length > suffix && !strcmp(image + length - suffix, kSuffix);
}
// libGLESv2.dylib: ANGLE's own build, which apps bring along
BOOL holdsANGLE(const char *image) { return !strcmp(image, kWebKitANGLE) || !strcmp(image, "libGLESv2.dylib") || isChromium(image); }

static CFTypeRef registryProperty(io_registry_entry_t entry, CFStringRef key, CFAllocatorRef allocator, IOOptionBits options) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(entry, key, allocator, options);
    if (!value || !CFEqual(key, CFSTR("model")) || !IOObjectConformsTo(entry, "IOPlatformExpertDevice")) return value;
    const char *caller = callerImage(__builtin_return_address(0));
    if (!holdsANGLE(caller)) return value;
    CFRelease(value);
    report("ANGLE's model check passed in %s", caller);
    return CFDataCreate(allocator, (const UInt8 *)kModelANGLEAccepts, sizeof kModelANGLEAccepts);
}

static void passModelCheck(const struct mach_header *image, intptr_t slide) {
    Dl_info info;
    if (!dladdr(image, &info) || !info.dli_fname || !holdsANGLE(fileName(info.dli_fname))) return;
    if (!redirectImport(image, slide, (void *)IORegistryEntryCreateCFProperty, (void *)registryProperty))
        report("ANGLE's model check not found in %s, or answered already", fileName(info.dli_fname));
}

void installModelCheck(void) {
    if (!switchedOff("LEGACY_METAL_ANGLE")) _dyld_register_func_for_add_image(passModelCheck);
}
