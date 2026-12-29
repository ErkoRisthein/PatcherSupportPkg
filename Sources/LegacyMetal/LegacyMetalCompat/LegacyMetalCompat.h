// What the parts of LegacyMetalCompat.dylib share. Each part is a source file of its own with one install function, which
// LegacyMetalCompat.m calls when the GPU driver loads.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <mach-o/loader.h>

void installWebKitANGLE(void);  // WebKitANGLE.m

// Logs a change with LEGACY_METAL_LOG=1.
void report(const char *change);
// A fix is on unless its environment variable is set to 0.
BOOL switchedOff(const char *fix);
const char *fileName(const char *path);
// The file name of the image a return address is in, "" if in none.
const char *callerImage(const void *returnAddress);

// ImportStubs.m: makes the image's calls of the imported function `original` go to `replacement`. In the shared cache other images'
// calls go there too: `replacement` has to check who calls it.
BOOL redirectImport(const struct mach_header *image, intptr_t slide, void *original, void *replacement);
