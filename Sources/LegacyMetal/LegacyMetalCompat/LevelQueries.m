// Shaders that ask for the level of a texture that a sample would take (calculate_clamped_lod, calculate_unclamped_lod): the compiler adapters work
// it out in the shader, so the device says that it can. (i165, n126) LEGACY_METAL_LEVEL_QUERIES=0 turns it off.
#import "LegacyMetalCompat.h"

static BOOL canQueryLevels(id self, SEL _cmd) { return YES; }

void installLevelQueries(void) {
    if (switchedOff("LEGACY_METAL_LEVEL_QUERIES")) return;
    // a driver that isn't loaded yet has no class, and one that has the method already keeps it
    for (const char *const *name = (const char *const[]){"MTLIGAccelDevice", "NVMTLDevice", NULL}; *name; name++)
        class_addMethod(objc_getClass(*name), @selector(supportsQueryTextureLOD), (IMP)canQueryLevels, "B@:");
}
