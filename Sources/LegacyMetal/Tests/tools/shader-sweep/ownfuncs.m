// ownfuncs.m <library> [first]: builds every compute function of a shader library as it is, with function constants 0 or, if that fails, 1; never runs one.
// A line for each function: number, name, constants, "ok", or the error with 0s and the one with 1s. Argument: where to go on after a crash.
#import "gpu.h"
static NSString *oneLine(NSError *e) {
    NSString *s = e.localizedDescription ?: @"no error given";
    s = [[s componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "]; s = [s stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    return s.length > 260 ? [s substringToIndex:260] : s;
}
static NSString *build(id<MTLDevice> dev, id<MTLLibrary> lib, NSString *name, NSArray<MTLFunctionConstant *> *constants, int one) {
    NSError *e = nil; id<MTLFunction> f = nil;
    if (constants.count) {
        MTLFunctionConstantValues *v = [MTLFunctionConstantValues new];
        for (MTLFunctionConstant *c in constants) {
            uint8_t bytes[64] = {0};
            const BOOL isFloat = c.type >= MTLDataTypeFloat && c.type <= MTLDataTypeFloat4, isHalf = c.type >= MTLDataTypeHalf && c.type <= MTLDataTypeHalf4, is32 = c.type >= MTLDataTypeInt && c.type <= MTLDataTypeUInt4, is16 = c.type >= MTLDataTypeShort && c.type <= MTLDataTypeUShort4;
            for (int k = 0; one && k < 4; k++) { if (isFloat) ((float *)bytes)[k] = 1; else if (isHalf) ((uint16_t *)bytes)[k] = 0x3c00; else if (is32) ((uint32_t *)bytes)[k] = 1; else if (is16) ((uint16_t *)bytes)[k] = 1; else bytes[k] = 1; }
            [v setConstantValue:bytes type:c.type atIndex:c.index];
        }
        f = [lib newFunctionWithName:name constantValues:v error:&e];
    } else f = [lib newFunctionWithName:name];
    if (!f) return [@"NO FUNCTION " stringByAppendingString:oneLine(e)];
    if (f.functionType != MTLFunctionTypeKernel) return nil;
    e = nil;
    return [dev newComputePipelineStateWithFunction:f error:&e] ? @"ok" : oneLine(e);
}
int main(int c, char **v) { @autoreleasepool {
    setlinebuf(stdout);
    id<MTLDevice> dev = chosenGPU(); NSError *e = nil;
    id<MTLLibrary> lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(v[1])] error:&e]; if (!lib) return printf("-1\tNO LIBRARY\t%s\n", oneLine(e).UTF8String), 0;
    NSArray *names = [lib.functionNames sortedArrayUsingSelector:@selector(compare:)];
    for (NSUInteger i = c > 2 ? atoi(v[2]) : 0; i < names.count; i++) @autoreleasepool {
        id<MTLFunction> f = [lib newFunctionWithName:names[i]]; if (f && f.functionType != MTLFunctionTypeKernel) continue;
        NSArray *constants = f.functionConstantsDictionary.allValues;
        startLimit(); printf("%lu\t%s\t%lu\t", (unsigned long)i, [names[i] UTF8String], (unsigned long)constants.count); fflush(stdout);  // what comes next may end the process
        NSString *r = f ? build(dev, lib, names[i], constants, 0) : @"NO FUNCTION";
        if (!r) { printf("not a kernel\n"); continue; }
        if (![r isEqual:@"ok"] && constants.count) { NSString *second = build(dev, lib, names[i], constants, 1); r = [second isEqual:@"ok"] ? [@"ok with 1s; with 0s: " stringByAppendingString:r] : [NSString stringWithFormat:@"%@\t%@", r, second]; }
        printf("%s\n", r.UTF8String);
    }
    printf("-1\tEND\t%lu functions\n", (unsigned long)names.count);
    return 0;
}}
