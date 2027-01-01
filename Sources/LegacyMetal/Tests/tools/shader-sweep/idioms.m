// idioms.m [nofast]: builds each function of idioms.metal (idioms.py or llvmnames.py write it) alone, and prints the ones that fail. Never runs one.
#import "gpu.h"
int main(int c, char **v) { @autoreleasepool {
    setlinebuf(stdout); id<MTLDevice> dev = chosenGPU(); NSError *e = nil; MTLCompileOptions *o = [MTLCompileOptions new]; o.fastMathEnabled = c < 2;
    id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithContentsOfFile:@"idioms.metal" encoding:NSUTF8StringEncoding error:nil] options:o error:&e]; if (!lib) return printf("%s\n", e.localizedDescription.UTF8String), 1;
    const int first = getenv("FIRST") ? atoi(getenv("FIRST")) : 0; int number = 0;
    for (NSString *l in [[NSString stringWithContentsOfFile:@"idioms.txt" encoding:NSUTF8StringEncoding error:nil] componentsSeparatedByString:@"\n"]) {
        NSArray *w = [l componentsSeparatedByString:@"\t"]; if (w.count < 3) continue; if (number++ < first) continue; e = nil; startLimit(); if (getenv("SHOW")) printf("%d %s\n", number - 1, [w[2] UTF8String]);
        if (![dev newComputePipelineStateWithFunction:[lib newFunctionWithName:w[0]] error:&e]) printf("%-8s %-60s %s\n", [w[1] UTF8String], [w[2] UTF8String], [[e.localizedDescription componentsSeparatedByString:@"\n"][0] UTF8String]);
    }
    printf("done\n"); return 0;
}}
