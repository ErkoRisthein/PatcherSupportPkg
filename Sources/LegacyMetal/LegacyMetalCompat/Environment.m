// The environment variables that log the changes and switch them off.
#import "LegacyMetalCompat.h"
#include <os/log.h>

void report(const char *format, ...) {
    if (!getenv("LEGACY_METAL_LOG")) return;
    char change[1024];
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(change, sizeof change, format, arguments);
    va_end(arguments);
    fprintf(stderr, "[LegacyMetalCompat] %s\n", change);
    os_log(OS_LOG_DEFAULT, "[LegacyMetalCompat] %{public}s", change);
}

BOOL switchedOff(const char *fix) {
    const char *value = getenv(fix);
    return value && !strcmp(value, "0");
}
