// What ANGLE.m, ModelCheck.m and ForceFeedback.framework's stand-in share.
#import "LegacyMetalCompat.h"

static const char kWebKitANGLE[] = "libANGLE-shared.dylib";
BOOL isChromium(const char *image);
BOOL holdsANGLE(const char *image);
// Answers the model check of every image with ANGLE that is loaded or will be.
void installModelCheck(void);
