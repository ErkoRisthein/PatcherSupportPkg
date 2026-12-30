// MSL 3.2's textures with device coherence, on the Kepler, Ivy Bridge and Haswell drivers.
//
// OCLP 3.0.0's translation to the old compiler's AIR gives a coherent texture's float and half reads the plain read's name. A shader that
// has both, the coherent one first, ends the compiler service there, before any of our adapters runs: "Compiler encountered an internal
// error", for example in Godot 4.8's FSR 2. The compiler adapters make coherent texture operations plain ones anyway
// (Common/CoherentAccesses.h), so in source compiled for these drivers the textures get the default coherence at once. If that doesn't
// compile, for example since a function is overloaded on the coherence, the source is compiled as it was. (s123)
// Libraries compiled in advance are out of reach. LEGACY_METAL_COHERENT_TEXTURES=0 turns it off.
#import "LegacyMetalCompat.h"

typedef void (^LibraryHandler)(id<MTLLibrary>, NSError *);
typedef id (*NewLibrary)(id, SEL, NSString *, MTLCompileOptions *, NSError **) NS_RETURNS_RETAINED;
typedef void (*NewLibraryAsync)(id, SEL, NSString *, MTLCompileOptions *, LibraryHandler);

static NewLibrary originalNewLibrary;  // Metal's, which the drivers' devices inherit
static NewLibraryAsync originalNewLibraryAsync;

// nil if the source has no such texture
static NSString *withDefaultCoherence(NSString *source) {
    if (!source || [source rangeOfString:@"memory_coherence_device"].location == NSNotFound) return nil;
    static NSRegularExpression *device;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ device = [NSRegularExpression regularExpressionWithPattern:@"\\b(__)?memory_coherence_device\\b" options:0 error:nil]; });
    NSString *changed = [device stringByReplacingMatchesInString:source options:0 range:NSMakeRange(0, source.length) withTemplate:@"$1memory_coherence_threadgroup"];
    if ([changed isEqualToString:source]) return nil;
    report("shader source: textures with device coherence get the default one");
    return changed;
}

static id newLibrary(id self, SEL _cmd, NSString *source, MTLCompileOptions *options, NSError **error) NS_RETURNS_RETAINED {
    NSString *changed = withDefaultCoherence(source);
    id library = changed ? originalNewLibrary(self, _cmd, changed, options, error) : nil;
    return library ?: originalNewLibrary(self, _cmd, source, options, error);
}

static void newLibraryAsync(id self, SEL _cmd, NSString *source, MTLCompileOptions *options, LibraryHandler handler) {
    NSString *changed = handler ? withDefaultCoherence(source) : nil;
    if (!changed) return originalNewLibraryAsync(self, _cmd, source, options, handler);
    NSString *asItWas = [source copy];  // both can change before the handler runs
    MTLCompileOptions *sameOptions = [options copy];
    originalNewLibraryAsync(self, _cmd, changed, options, ^(id<MTLLibrary> library, NSError *error) {
        if (library) handler(library, error);
        else originalNewLibraryAsync(self, _cmd, asItWas, sameOptions, handler);
    });
}

void installCoherentTextures(void) {
    static BOOL done[2];
    const char *devices[2] = {"NVMTLDevice", isIvyBridgeDriver() || isHaswellDriver() ? "MTLIGAccelDevice" : NULL};
    const SEL sync = @selector(newLibraryWithSource:options:error:), async = @selector(newLibraryWithSource:options:completionHandler:);
    for (int i = 0; i < 2; i++) {
        Class device = devices[i] && !done[i] ? objc_getClass(devices[i]) : Nil;
        Method newOne = class_getInstanceMethod(device, sync), newOneAsync = class_getInstanceMethod(device, async);
        if (!newOne || !newOneAsync || switchedOff("LEGACY_METAL_COHERENT_TEXTURES")) continue;
        done[i] = YES;
        if (!originalNewLibrary) {
            originalNewLibrary = (NewLibrary)method_getImplementation(newOne);
            originalNewLibraryAsync = (NewLibraryAsync)method_getImplementation(newOneAsync);
        }
        // The driver's device gets methods of its own: Metal's class is every GPU's
        if (!class_addMethod(device, sync, (IMP)newLibrary, method_getTypeEncoding(newOne)) ||
            !class_addMethod(device, async, (IMP)newLibraryAsync, method_getTypeEncoding(newOneAsync)))
            report("%s has compile methods of its own: coherent textures stay as they are", devices[i]);
    }
}
