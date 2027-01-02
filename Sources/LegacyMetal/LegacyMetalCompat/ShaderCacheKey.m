// Metal keeps each app's compiled shaders and knows them by the driver's cache UUID, which our compiler adapters don't change: an app that
// had run without them, or with older ones, kept its wrongly compiled shaders. The UUID a driver gives Metal's compiler gets the
// adapters' fingerprint mixed in (build.sh: a hash of their sources), so shaders are compiled again when that changes. This library is
// loaded with the driver, before the driver makes its compiler. (s101) LEGACY_METAL_CACHE_KEY=0 turns it off.
#import "LegacyMetalCompat.h"

#ifndef LEGACY_METAL_ADAPTERS
#error "build.sh defines LEGACY_METAL_ADAPTERS, the fingerprint of the compiler adapters' sources: 32 hexadecimal digits"
#endif
typedef struct { uint8_t bytes[32]; } CacheUUID;
static const char kFingerprint[] = LEGACY_METAL_ADAPTERS;
_Static_assert(sizeof kFingerprint == sizeof(CacheUUID) + 1, "one digit for each byte");

static id (*originalInit)(id __attribute__((ns_consumed)), SEL, id, const CacheUUID *, NSString *, id, NSUInteger) NS_RETURNS_RETAINED;

static BOOL hasAdapter(NSString *plugin) {
    for (NSString *bundle in @[@"/GeForceAIRPlugin.bundle", @"/AppleIntelHD4000GraphicsMTLDriver.bundle", @"/AppleIntelHD5000GraphicsMTLDriver.bundle",
                              @"/AMDShared.bundle"])
        if ([plugin containsString:bundle]) return YES;
    return NO;
}

static id initCompiler(id __attribute__((ns_consumed)) self, SEL _cmd, id targetData, const CacheUUID *cacheUUID, NSString *plugin, id device,
                       NSUInteger flags) NS_RETURNS_RETAINED {
    CacheUUID mixed = {{0}};
    if (hasAdapter(plugin)) {
        if (cacheUUID) mixed = *cacheUUID;
        for (size_t i = 0; i < sizeof mixed.bytes; i++) mixed.bytes[i] ^= (uint8_t)kFingerprint[i];
        cacheUUID = &mixed;
        report("shader cache of %s: keyed on adapters %s", plugin.lastPathComponent.UTF8String, kFingerprint);
    }
    return originalInit(self, _cmd, targetData, cacheUUID, plugin, device, flags);
}

void installShaderCacheKey(void) {
    static const char kInit[] = "initWithTargetData:cacheUUID:pluginPath:device:compilerFlags:", kTypes[] = "@56@0:8@16^{?=[32C]}24@32@40Q48";
    if (originalInit || switchedOff("LEGACY_METAL_CACHE_KEY")) return;
    Method method = class_getInstanceMethod(objc_getClass("MTLCompiler"), sel_registerName(kInit));
    if (!method || strcmp(method_getTypeEncoding(method), kTypes)) {
        report("shader cache: Metal's compiler isn't set up the way this knows");
        return;
    }
    originalInit = (void *)method_setImplementation(method, (IMP)initCompiler);
}
