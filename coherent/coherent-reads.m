// coherent-reads [GPU name]: MSL 3.2 shaders with a coherent read, a normal read, and both: do they build?
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
int main(int argc, char **argv) { @autoreleasepool {
    setlinebuf(stdout);
    id<MTLDevice> d = nil;
    for (id<MTLDevice> x in MTLCopyAllDevices()) if (argc < 2 || [x.name localizedCaseInsensitiveContainsString:@(argv[1])]) { d = x; break; }
    if (!d) return puts("no such GPU"), 77;
    printf("%s\n", d.name.UTF8String);
    NSArray *types = @[@"float", @"half", @"uint", @"int"];
    NSDictionary *bodies = @{@"1 coherent": @"o[i] = float4(c.read(uint2(i, 0)));", @"2 normal": @"o[i] = float4(n.read(uint2(i, 1)));", @"3 sampled": @"o[i] = float4(s.read(uint2(i, 1)));",
        @"4 coherent + normal": @"o[i] = float4(c.read(uint2(i, 0))) + float4(n.read(uint2(i, 1)));", @"5 coherent + sampled": @"o[i] = float4(c.read(uint2(i, 0))) + float4(s.read(uint2(i, 1)));",
        @"6 normal, then coherent": @"o[i] = float4(n.read(uint2(i, 1))); o[i + 1] = float4(c.read(uint2(i, 0)));", @"7 both write": @"c.write(1, uint2(i, 0)); n.write(1, uint2(i, 1));"};
    for (NSString *t in types) for (NSString *k in [bodies.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nkernel void f(texture2d<%@, access::read_write, memory_coherence_device> c [[texture(0)]], texture2d<%@, access::read_write> n [[texture(1)]], texture2d<%@> s [[texture(2)]], device float4 *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { %@ }", t, t, t, bodies[k]];
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.languageVersion = (MTLLanguageVersion)196610;
        NSError *e = nil;
        id<MTLLibrary> l = [d newLibraryWithSource:source options:options error:&e];
        id p = l ? [d newComputePipelineStateWithFunction:[l newFunctionWithName:@"f"] error:&e] : nil;
        printf("%-6s %-24s %s\n", t.UTF8String, k.UTF8String, p ? "builds" : [[e.localizedDescription componentsSeparatedByString:@"\n"][0] UTF8String]);
    }
} }
