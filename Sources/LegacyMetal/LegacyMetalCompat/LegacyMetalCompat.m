// LegacyMetalCompat.dylib: fixes in the app's process for the old GPU drivers that OCLP 3.0.0 runs with macOS's own Metal. FIXES.md lists
// them, each with its test. Broadwell, Skylake, Vega and Navi get only those that don't depend on the GPU.
//
// Every GPU driver bundle holds a copy, weak-loaded by its MTLDriver binary (../build.sh). So it arrives with the driver, when
// a process makes its first Metal device, after the process has started: dyld applies no __interpose section then, and what
// an app does before that device is out of reach.
//   LEGACY_METAL_LOG=1  log what it changes to stderr and the unified log (Environment.m)
#import "LegacyMetalCompat.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>

id<MTLTexture> viewedTexture(id<MTLTexture> texture, NSUInteger *level, NSUInteger *slice) {
    for (; texture.parentTexture; texture = texture.parentTexture) {
        *level += texture.parentRelativeLevel;
        *slice += texture.parentRelativeSlice;
    }
    return texture;
}

BOOL definesMethod(const char *className, const char *selector) {
    unsigned count = 0;
    Method *methods = class_copyMethodList(objc_getClass(className), &count);
    BOOL found = NO;
    for (unsigned i = 0; i < count && !found; i++) found = method_getName(methods[i]) == sel_registerName(selector);
    free(methods);
    return found;
}

IMP replaceMethod(const char *className, const char *selector, IMP replacement) {
    Method method = class_getInstanceMethod(objc_getClass(className), sel_registerName(selector));
    if (!method) report("-[%s %s] not found", className, selector);
    return method ? method_setImplementation(method, replacement) : NULL;
}

BOOL comesFromDriver(const char *className, const char *bundle) {
    const char *image = class_getImageName(objc_getClass(className));
    return image && !strcmp(fileName(image), bundle);
}

static void installIntelFixes(void) {
    installIntelRenderPasses();
    installIntelResolves();
    installIntelTextures();
    installIntelSamplers();
    installIntelReadWriteTextures();
    installIntelCopies();
    installIntelSampleCopies();
    installHaswellCubeViews();
    installHaswellPatchArguments();
    installIntelPatchBindings();
    installHaswellVertexInputs();
    installIntelSwizzledViews();
    installIntelCommandBuffers();
    installIntelFrameworks();
    installIvyBridgeDraws();
    installIvyBridgeWaits();
    installIntelViewports();
}

__attribute__((visibility("default"))) void installLegacyMetalFixes(void) {
    installANGLE();
    installWebGPUDivideByZero();
    if (isHaswellDriver() || isIvyBridgeDriver()) installIntelFixes();
    installDescriptorChanges();  // over the Intel passes, which get the changed descriptors
    installIvyBridgeArgumentBuffers();  // over the changed pipelines
    installHaswellNilArguments();
    installKeplerFixes();               // over the changed pipelines too
    installPlacementHeaps();
    installNewerEncoderCalls();
    installLevelQueries();
    installShaderCacheKey();
    installCoherentTextures();
    installZeroedTextures();  // over every other change of new textures
}

// A Mac with two of these GPUs loads a copy with each driver. The first copy makes all the changes, again as each driver arrives, so
// nothing is changed twice.
static const char *firstCopy(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *path = _dyld_get_image_name(i);
        if (path && !strcmp(fileName(path), "LegacyMetalCompat.dylib")) return path;
    }
    return NULL;
}
__attribute__((constructor)) static void driverLoaded(void) {
    const char *path = firstCopy();
    void *copy = path ? dlopen(path, RTLD_LAZY | RTLD_NOLOAD) : NULL;
    void (*install)(void) = copy ? (void (*)(void))dlsym(copy, "installLegacyMetalFixes") : NULL;
    (install ?: installLegacyMetalFixes)();
}
