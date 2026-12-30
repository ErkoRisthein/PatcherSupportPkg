// guard.dylib (DYLD_INSERT_LIBRARIES): gives every "for (;;)" in Metal source an upper limit, so that no shader compiled from source can run
// forever, whatever the compiler makes of its exits. GUARD: the limit (default 64). GUARD_LOG=1: one line per changed source.
//   clang -fobjc-arc -dynamiclib -framework Foundation -framework Metal guard.m -o guard.dylib
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
static id (*oSync)(id, SEL, NSString *, id, NSError **) NS_RETURNS_RETAINED; static void (*oAsync)(id, SEL, NSString *, id, id);
static NSString *guarded(NSString *s) {
    static NSRegularExpression *loop; static dispatch_once_t once;
    dispatch_once(&once, ^{ loop = [NSRegularExpression regularExpressionWithPattern:@"for \\(;;\\)|while \\(true\\)" options:0 error:nil]; });
    int limit = getenv("GUARD") ? atoi(getenv("GUARD")) : 64; NSMutableString *out = [NSMutableString string]; __block NSUInteger at = 0; __block int n = 0;
    [loop enumerateMatchesInString:s options:0 range:NSMakeRange(0, s.length) usingBlock:^(NSTextCheckingResult *r, NSMatchingFlags f, BOOL *stop) {
        [out appendString:[s substringWithRange:NSMakeRange(at, r.range.location - at)]];
        [out appendFormat:@"for (uint guard%d = 0u; guard%d < %uu; guard%d++)", n, n, limit, n]; at = NSMaxRange(r.range); n++; }];
    if (!n) return s;
    [out appendString:[s substringFromIndex:at]];
    if (getenv("GUARD_LOG")) fprintf(stderr, "[guard] %d loops limited to %d\n", n, limit);
    return out;
}
static id sync1(id self, SEL c, NSString *s, id o, NSError **e) NS_RETURNS_RETAINED;
static id sync1(id self, SEL c, NSString *s, id o, NSError **e) { return oSync(self, c, guarded(s), o, e); }
static void async1(id self, SEL c, NSString *s, id o, id h) { oAsync(self, c, guarded(s), o, h); }
__attribute__((constructor)) static void start(void) { @autoreleasepool {
    for (id<MTLDevice> d in MTLCopyAllDevices()) (void)d;  // loads the drivers
    Class k = objc_getClass("_MTLDevice"); Method a = class_getInstanceMethod(k, @selector(newLibraryWithSource:options:error:)), b = class_getInstanceMethod(k, @selector(newLibraryWithSource:options:completionHandler:));
    oSync = (void *)method_setImplementation(a, (IMP)sync1); oAsync = (void *)method_setImplementation(b, (IMP)async1); } }
