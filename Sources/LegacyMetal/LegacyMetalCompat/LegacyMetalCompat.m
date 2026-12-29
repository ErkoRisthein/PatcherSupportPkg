// LegacyMetalCompat.dylib: fixes in the app's process for the GPUs OCLP 3.0.0 runs on its slimmed 3802 driver sets (Haswell,
// Ivy Bridge, Kepler) with macOS's own Metal. FIXES.md lists them, each with its test.
//
// Every GPU driver bundle holds a copy, weak-loaded by its MTLDriver binary (../build.sh). So it arrives with the driver, when
// a process makes its first Metal device, after the process has started: dyld applies no __interpose section then, and what
// an app does before that device is out of reach (Chrome's ANGLE gives up before it makes one).
//   LEGACY_METAL_LOG=1  log what it changes to stderr and the unified log
#import "LegacyMetalCompat.h"
#include <dlfcn.h>
#include <os/log.h>

void report(const char *change) {
    if (!getenv("LEGACY_METAL_LOG")) return;
    fprintf(stderr, "[LegacyMetalCompat] %s\n", change);
    os_log(OS_LOG_DEFAULT, "[LegacyMetalCompat] %{public}s", change);
}

BOOL switchedOff(const char *fix) {
    const char *value = getenv(fix);
    return value && !strcmp(value, "0");
}

const char *fileName(const char *path) {
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

const char *callerImage(const void *returnAddress) {
    Dl_info info;
    return dladdr(returnAddress, &info) && info.dli_fname ? fileName(info.dli_fname) : "";
}

__attribute__((constructor)) static void install(void) { installWebKitANGLE(); }
