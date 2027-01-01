// a66 (AMD), i170 (Intel): structs of bytes or half-words, copied and cleared where they don't begin at a multiple of four, as in
// `struct Normal { packed_half3 n; }; out[i] = in[i];`. AMD's compiler joined the small numbers into words that it took for aligned, and so did Intel's
// when clearing. Checks every byte of the buffer, also those around. Runs on any GPU.
#import "repro.h"
static const char *const bug = "a66-unaligned-copies";
typedef struct { const char *name, *body; bool whole; } Way;  // {n}: how many numbers; whole: the numbers around are copied too
static const Way kWays[] = {
    {"copied", "w[i].p = from[i].p;", false},
    {"copied in a loop", "for (uint k = i; k < slots; k += 8) w[k].p = from[k].p;", false},
    {"copied at a fixed place", "if (i == 0) { w[1].p = from[1].p; w[3].p = from[3].p; }", false},
    {"copied from constant memory", "w[i].p = fixed[i].p;", false},
    {"copied one by one", "{each:w[i].p.v[#] = from[i].p.v[#];}", false},
    {"copied from the back", "{back:w[i].p.v[#] = from[i].p.v[#];}", false},
    {"copied flat", "device N *a = (device N *)w + i * (sizeof(S) / sizeof(N)) + Lead; const device N *b = (const device N *)from + i * (sizeof(S) / sizeof(N)) + Lead; {each:a[#] = b[#];}", false},
    {"cleared", "w[i].p = T{};", false},
    {"cleared in a loop", "for (uint k = i; k < slots; k += 8) w[k].p = T{};", false},
    {"set one by one", "{each:w[i].p.v[#] = N(7 + #);}", false},
    {"by way of threadgroup memory", "m[i] = from[i]; threadgroup_barrier(mem_flags::mem_threadgroup); w[i] = m[i];", true},
    {"cleared in threadgroup memory", "m[i] = from[i]; threadgroup_barrier(mem_flags::mem_threadgroup); m[i].p = T{}; threadgroup_barrier(mem_flags::mem_threadgroup); w[i] = m[i];", true},
    {"by way of a variable", "S s = from[i]; if (slots > 3) s.p.v[0] = 9; w[i] = s;", true},
    {"cleared in a variable", "S s = from[i]; if (slots > 3) s.p = T{}; w[i] = s;", true},
};
enum { Ways = sizeof kWays / sizeof *kWays, Slots = 16, Threads = 8 };
static const int kCounts[] = {1, 2, 3, 4, 5, 6, 7, 8, 12, 15, 16, 31, 61, 100};
static const int kAround[][2] = {{0, 0}, {1, 0}, {0, 1}, {1, 2}, {2, 1}, {3, 3}};  // numbers before and after
enum { Counts = sizeof kCounts / sizeof *kCounts, Arounds = sizeof kAround / sizeof *kAround };

static NSString *repeated(NSString *text, int n) {  // {each:…#…} and {back:…#…} for every number
    for (NSString *order in @[@"{each:", @"{back:"]) {
        const NSRange start = [text rangeOfString:order];
        if (start.location == NSNotFound) continue;
        const NSRange end = [text rangeOfString:@";}" options:0 range:NSMakeRange(start.location, text.length - start.location)];
        NSString *one = [text substringWithRange:NSMakeRange(NSMaxRange(start), end.location + 1 - NSMaxRange(start))];
        NSMutableString *all = [NSMutableString string];
        for (int k = 0; k < n; k++) [all appendString:[one stringByReplacingOccurrencesOfString:@"#" withString:@([order isEqual:@"{each:"] ? k : n - 1 - k).stringValue]];
        text = [text stringByReplacingCharactersInRange:NSMakeRange(start.location, NSMaxRange(end) - start.location) withString:all];
    }
    return text;
}
static uint32_t source(int k, int wide) { return wide ? 1000 + k * 7 : 1 + k % 97; }
static uint32_t before(int k, int wide) { return wide ? 40000 + k : 128 + k % 89; }
static uint32_t expected(int way, int k, int n, int lead, int size, int wide) {
    const int slot = k / size, place = k % size - lead;
    const bool inside = place >= 0 && place < n;
    if (kWays[way].whole ? slot >= Threads : !inside || (way == 2 ? slot != 1 && slot != 3 : slot >= Threads && way != 1 && way != 8)) return before(k, wide);
    if (inside && (way == 7 || way == 8 || way == 11 || way == 13)) return 0;
    if (inside && way == 9) return 7 + place;
    if (way == 12 && place == 0) return 9;
    return source(k, wide);
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> device = reproDevice(argc, argv, "AMD");
    if (!device) return SKIP(bug, "no such GPU");
    const char *const name = device.name.UTF8String;
    id<MTLCommandQueue> queue = [device newCommandQueue];
    const char *const onlyWay = getenv("WAY"), *const onlyCount = getenv("COUNT");
    int cases = 0, wrong = 0, unbuilt = 0;
    NSMutableString *first = [NSMutableString string];
    for (int wide = 0; wide < 2; wide++) for (int c = 0; c < Counts; c++) {
        const int n = kCounts[c];
        if (onlyCount && atoi(onlyCount) != n) continue;
        NSMutableString *text = [NSMutableString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\ntypedef %s N;\n", wide ? "ushort" : "uchar"];
        for (int a = 0; a < Arounds; a++) {
            const int lead = kAround[a][0], trail = kAround[a][1];
            [text appendFormat:@"namespace around%d { enum { Lead = %d }; struct T { N v[%d]; }; struct S { %@ T p; %@ };\n", a, lead, n,
                lead ? [NSString stringWithFormat:@"N lead[%d];", lead] : @"", trail ? [NSString stringWithFormat:@"N trail[%d];", trail] : @""];
            for (int way = 0; way < Ways; way++)
                [text appendFormat:@"kernel void k%d_%d(uint i [[thread_index_in_threadgroup]], device S *w [[buffer(0)]], const device S *from [[buffer(1)]], constant S *fixed [[buffer(2)]], constant uint &slots [[buffer(3)]]%s) { %@ }\n",
                    a, way, strstr(kWays[way].body, "m[i]") ? ", threadgroup S *m [[threadgroup(0)]]" : "", repeated(@(kWays[way].body), n)];
            [text appendString:@"}\n"];
        }
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[reproUniqueComment() stringByAppendingString:text] options:nil error:&error];
        if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        for (int a = 0; a < Arounds; a++) for (int way = 0; way < Ways; way++) {
            if (onlyWay && atoi(onlyWay) != way) continue;
            cases++;
            const int lead = kAround[a][0], size = lead + n + kAround[a][1], numbers = size * Slots, bytes = numbers * (wide + 1);
            NSString *const what = [NSString stringWithFormat:@"%d %s after %d and before %d, %s", n, wide ? "ushorts" : "uchars", lead, kAround[a][1], kWays[way].name];
            id<MTLFunction> function = [library newFunctionWithName:[NSString stringWithFormat:@"around%d::k%d_%d", a, a, way]];
            id<MTLComputePipelineState> pipeline = function ? [device newComputePipelineStateWithFunction:function error:&error] : nil;
            if (!pipeline) {
                if (getenv("SHOW")) printf("%s: not built\n", what.UTF8String);
                if (!unbuilt++) [first appendFormat:@"%@: %@; ", what, error.localizedDescription];
                continue;
            }
            id<MTLBuffer> to = [device newBufferWithLength:bytes options:0], from = [device newBufferWithLength:bytes options:0];
            for (int k = 0; k < numbers; k++) {
                if (wide) ((uint16_t *)to.contents)[k] = before(k, 1), ((uint16_t *)from.contents)[k] = source(k, 1);
                else ((uint8_t *)to.contents)[k] = before(k, 0), ((uint8_t *)from.contents)[k] = source(k, 0);
            }
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
            [e setComputePipelineState:pipeline];
            [e setBuffer:to offset:0 atIndex:0]; [e setBuffer:from offset:0 atIndex:1]; [e setBuffer:from offset:0 atIndex:2]; [e setBytes:&(uint32_t){Slots} length:4 atIndex:3];
            if (strstr(kWays[way].body, "m[i]")) [e setThreadgroupMemoryLength:(size * Threads * (wide + 1) + 15) / 16 * 16 atIndex:0];
            [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(Threads, 1, 1)];
            [e endEncoding]; [commands commit]; [commands waitUntilCompleted];
            if (commands.error) return FAIL(bug, "%s: %s: %s", name, what.UTF8String, commands.error.localizedDescription.UTF8String);
            for (int k = 0; k < numbers; k++) {
                const uint32_t got = wide ? ((uint16_t *)to.contents)[k] : ((uint8_t *)to.contents)[k], want = expected(way, k, n, lead, size, wide);
                if (got == want) continue;
                if (getenv("SHOW")) printf("%s: number %d\n", what.UTF8String, k);
                if (!wrong++) [first appendFormat:@"%@: number %d is %u instead of %u", what, k, got, want];
                break;
            }
        }
    }
    if (wrong || unbuilt) return FAIL(bug, "%s: of %d copies %d are wrong and %d don't build: %s", name, cases, wrong, unbuilt, first.UTF8String);
    return PASS(bug, "%s: %d copies of small numbers at any place are right, and nothing around them changes", name, cases);
} }
