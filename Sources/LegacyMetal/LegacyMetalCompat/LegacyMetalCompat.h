// What the parts of LegacyMetalCompat.dylib share. Each part is a source file of its own with one install function, which
// LegacyMetalCompat.m calls each time a GPU driver loads: it returns at once if its driver isn't there or its work is done.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <mach-o/loader.h>

// Every driver's copy of the library is built with its driver's name, which goes into the names of its Objective-C classes: a Mac with two
// of these GPUs loads two copies, and the runtime complains in every Metal app about a class that is there twice.
#ifndef LEGACY_METAL_DRIVER
#error "build.sh defines LEGACY_METAL_DRIVER, the name of the driver this copy is for"
#endif
#define NAMED_FOR_DRIVER(name) __attribute__((objc_runtime_name(name "_" LEGACY_METAL_DRIVER)))

void installANGLE(void);                      // ANGLE.m
void installWebGPUDivideByZero(void);        // WebGPUDivideByZero.m
void installIntelRenderPasses(void);         // IntelRenderPasses.m
void installIntelResolves(void);             // IntelResolves.m
void installIntelTextures(void);             // IntelTextures.m
void installHaswellCubeViews(void);          // HaswellCubeViews.m
void installHaswellPatchArguments(void);     // HaswellPatchArguments.m
void installIntelPatchBindings(void);      // IntelPatchBindings.m
void installHaswellVertexInputs(void);     // HaswellVertexInputs.m
void installIntelSampleCopies(void);         // IntelSampleCopies.m
void installIntelSamplers(void);             // IntelSamplers.m
void installIntelReadWriteTextures(void);    // IntelReadWriteTextures.m
void installIntelCopies(void);               // IntelCopies.m
void installIntelSwizzledViews(void);        // IntelSwizzledViews.m
void installIntelCommandBuffers(void);       // IntelCommandBuffers.m
void installIntelFrameworks(void);           // IntelFrameworks.m
void installLevelQueries(void);              // LevelQueries.m
void installIvyBridgeDraws(void);            // IvyBridgeDraws.m
void installIvyBridgeWaits(void);            // IvyBridgeWaits.m
void installIntelViewports(void);            // IntelViewports.m
void installDescriptorChanges(void);         // Descriptors.m
void installIvyBridgeArgumentBuffers(void);  // IvyBridgeArgumentBindings.m
void installHaswellNilArguments(void);       // HaswellNilArguments.m
void installPlacementHeaps(void);            // PlacementHeaps.m
void installNewerEncoderCalls(void);         // NewerEncoderCalls.m
void installZeroedTextures(void);            // ZeroedTextures.m
void installShaderCacheKey(void);            // ShaderCacheKey.m
void installKeplerFixes(void);                // Kepler.m
void installCoherentTextures(void);          // CoherentTextures.m

// Logs a change with LEGACY_METAL_LOG=1.
void report(const char *format, ...) __attribute__((format(printf, 1, 2)));
// A fix is on unless its environment variable is set to 0.
BOOL switchedOff(const char *fix);
const char *fileName(const char *path);
// The file name of the image a return address is in, "" if in none.
const char *callerImage(const void *returnAddress);

// The texture behind a view (whose format can be another), with the view's levels and slices added
id<MTLTexture> viewedTexture(id<MTLTexture> texture, NSUInteger *level, NSUInteger *slice);

BOOL definesMethod(const char *className, const char *selector);  // itself, not a class it inherits from
// Returns the implementation it replaces, NULL if there is no such method.
IMP replaceMethod(const char *className, const char *selector, IMP replacement);
// Whether the class comes from the GPU driver bundle of that name: Haswell's and Ivy Bridge's drivers share class names.
BOOL comesFromDriver(const char *className, const char *bundle);
// Broadwell's and Skylake's drivers have these two's class names too, but other layouts and bugs.
BOOL isHaswellDriver(void);
BOOL isIvyBridgeDriver(void);

// ImportStubs.m: makes the image's calls of the imported function `original` go to `replacement`. In the shared cache other images'
// calls go there too: `replacement` has to check who calls it.
BOOL redirectImport(const struct mach_header *image, intptr_t slide, void *original, void *replacement);
// Writes a pointer in a page that is read-only (import tables, vtables), in sandboxed processes too.
BOOL writePointer(void **pointer, void *value);
