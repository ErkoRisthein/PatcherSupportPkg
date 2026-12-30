// s101-shader-cache-key: Metal's shader cache is keyed on the driver's cache UUID, not on our compiler adapters, so apps kept shaders
// compiled without them (a10 and n38 went on failing with their fix installed until the cache was deleted).
// Fix: LegacyMetalCompat's ShaderCacheKey.m mixes the adapters' fingerprint in. Checks, in two child processes, that the UUID Metal's
// compiler is set up with differs from the one with LEGACY_METAL_CACHE_KEY=0, and stays the same from run to run. Argument: GPU name.
#import "repro.h"
#import <mach-o/dyld.h>
#import <objc/runtime.h>

typedef struct { uint8_t bytes[32]; } UUID32;
static id (*original)(id __attribute__((ns_consumed)), SEL, id, const UUID32 *, NSString *, id, NSUInteger) NS_RETURNS_RETAINED;
static id seen(id __attribute__((ns_consumed)) self, SEL _cmd, id target, const UUID32 *uuid, NSString *plugin, id device, NSUInteger flags) NS_RETURNS_RETAINED {
    static const UUID32 none;
    const uint8_t *b = (uuid ?: &none)->bytes;
    printf("%s ", plugin.lastPathComponent.UTF8String);
    for (int i = 0; i < 32; i++) printf("%02x", b[i]);
    printf("\n"), fflush(stdout);
    return original(self, _cmd, target, uuid, plugin, device, flags);
}

static NSString *uuids(const char *self, NSString *setting) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@(self)], task.arguments = @[@"child"];
    NSMutableDictionary *env = NSProcessInfo.processInfo.environment.mutableCopy;
    env[@"LEGACY_METAL_CACHE_KEY"] = setting;
    task.environment = env;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    if (![task launchAndReturnError:nil]) return nil;
    NSData *said = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    return [[NSString alloc] initWithData:said encoding:NSUTF8StringEncoding];
}

static BOOL libraryIsLoaded(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) if (strstr(_dyld_get_image_name(i), "/LegacyMetalCompa")) return YES;
    return NO;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s101-shader-cache-key";
    Method init = class_getInstanceMethod(objc_getClass("MTLCompiler"), sel_registerName("initWithTargetData:cacheUUID:pluginPath:device:compilerFlags:"));
    if (argc > 1 && !strcmp(argv[1], "child")) {  // every GPU's compiler, as its driver sets it up; the library's hook goes over this one
        original = (void *)method_setImplementation(init, (IMP)seen);
        for (id<MTLDevice> d in MTLCopyAllDevices()) {  // set up at the first pipeline
            id<MTLLibrary> lib = [d newLibraryWithSource:@"kernel void k(device uint *o [[buffer(0)]]) { o[0] = 1; }" options:nil error:nil];
            (void)[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:nil];
        }
        return 0;
    }
    id<MTLDevice> dev = argc > 1 ? reproDevice(argc, argv, "") : MTLCreateSystemDefaultDevice();
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    if (!libraryIsLoaded()) return SKIP(bug, "no compiler adapters without LegacyMetalCompat, so nothing to tell apart");
    if (!init || strcmp(method_getTypeEncoding(init), "@56@0:8@16^{?=[32C]}24@32@40Q48"))
        return FAIL(bug, "%s: this macOS sets Metal's compiler up another way (%s)", name, init ? method_getTypeEncoding(init) : "no such method");
    NSString *plain = uuids(argv[0], @"0"), *keyed = uuids(argv[0], @"1"), *again = uuids(argv[0], @"1");
    if (!plain.length || !keyed.length) return FAIL(bug, "%s: no compiler was set up", name);
    if ([plain isEqual:keyed]) return FAIL(bug, "%s: the cache UUID doesn't tell shaders compiled with the adapters from others", name);
    if (![keyed isEqual:again]) return FAIL(bug, "%s: the cache UUID changes from run to run: nothing would be reused", name);
    return PASS(bug, "%s: the shader cache is keyed on the compiler adapters, the same in every process", name);
}}
