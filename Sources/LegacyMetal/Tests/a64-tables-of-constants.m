// a64-tables-of-constants: AMD: a function with a table of constants of its own in a struct, such as `struct { float4 v[64]; } t = {...}`, didn't build when the
// table had more than 48 entries, or had 48 and got another constant: the compiler service crashed ("interrupted connection"). Shader translators write all
// tables that way. AMD's compiler collects the constants in a list of 48 places, and looks at the number of entries only for tables outside of a struct, so it
// wrote and read behind the list's end, in its own memory. OCLP 3.0.0 alone does it, too. Fix: patch 11 of libAMDIL902 (make_parser_fix.py).
// Checks: what threads read from tables of 2 to 100 entries of five types, plain, in a struct, in rows and in an array of structs, filled with constants,
// zeros, both or by a loop, before and after one of five changes. Arguments: GPU name; FULL=1 all sizes; BUILD=1 only builds them; SHOW=1 lists what is wrong.
#import "repro.h"

enum { kThreads = 64, kStep = 5, kOther = 200, kPart = 99 };
static const struct { const char *name; uint32_t parts; } kTypes[] = {{"float4", 4}, {"float", 1}, {"uint2", 2}, {"half4", 4}, {"int", 1}};
typedef enum { kPlain, kInStruct, kInRows, kArrayOfStructs, kPlainRows, kBesideNumber, kShapes } Shape;
typedef enum { kConstants, kZeros, kHalfZeros, kLoop, kFills } Fill;
typedef enum { kNothing, kConstantSomewhere, kConstantInThird, kNumberSomewhere, kPartOfThird, kChanges } Change;
static const char *const kShapeNames[kShapes] = {"plain", "in a struct", "in rows in a struct", "in an array of structs", "in rows", "in a struct with a number"};
static const char *const kFillNames[kFills] = {"constants", "zeros", "constants and zeros", "constants from a loop"};
static const char *const kChangeNames[kChanges] = {"no change", "a constant stored somewhere", "a constant stored in the third", "a number stored somewhere", "a part of the third changed"};
#define COUNT(list) (sizeof list / sizeof *list)

typedef struct { uint32_t type, entries; Shape shape; Fill fill; Change change; } Table;
static uint32_t constantOf(uint32_t entry, uint32_t part) { return entry * 7 + 3 + part; }

static NSString *value(Table t, uint32_t first, uint32_t step) {  // float4(3, 4, 5, 6)
    NSMutableArray *parts = [NSMutableArray array];
    for (uint32_t p = 0; p < kTypes[t.type].parts; p++) [parts addObject:@(first + p * step).stringValue];
    return [NSString stringWithFormat:@"%s(%@)", kTypes[t.type].name, [parts componentsJoinedByString:@", "]];
}
static NSString *entry(Table t, NSString *index) {
    switch (t.shape) {
        case kPlain: return [NSString stringWithFormat:@"t[%@]", index];
        case kPlainRows: return [NSString stringWithFormat:@"t[(%@) / 2][(%@) %% 2]", index, index];
        case kInStruct: case kBesideNumber: return [NSString stringWithFormat:@"t.v[%@]", index];
        case kInRows: return [NSString stringWithFormat:@"t.v[(%@) / 2][(%@) %% 2]", index, index];
        default: return [NSString stringWithFormat:@"t[(%@) / 2].v[(%@) %% 2]", index, index];
    }
}
static NSString *initialEntries(Table t) {
    const uint32_t given = t.fill == kConstants ? t.entries : t.fill == kHalfZeros ? t.entries / 2 / 2 * 2 : 0;
    const BOOL hasRows = t.shape == kInRows || t.shape == kPlainRows || t.shape == kArrayOfStructs;
    NSMutableString *text = [NSMutableString string];
    for (uint32_t k = 0; k < given; k++) {
        if (k) [text appendString:@", "];
        if (hasRows && k % 2 == 0) [text appendString:t.shape != kArrayOfStructs ? @"{" : @"{{"];
        [text appendString:value(t, constantOf(k, 0), 1)];
        if (hasRows && k % 2 == 1) [text appendString:t.shape != kArrayOfStructs ? @"}" : @"}}"];
    }
    return given && (t.shape == kInStruct || t.shape == kInRows || t.shape == kBesideNumber) ? [NSString stringWithFormat:@"{%@}", text] : text;
}
static NSString *declaration(Table t) {
    const char *type = kTypes[t.type].name;
    switch (t.shape) {
        case kPlain: return [NSString stringWithFormat:@"%s t[%u]", type, t.entries];
        case kInStruct: return [NSString stringWithFormat:@"struct { %s v[%u]; } t", type, t.entries];
        case kInRows: return [NSString stringWithFormat:@"struct { %s v[%u][2]; } t", type, t.entries / 2];
        case kPlainRows: return [NSString stringWithFormat:@"%s t[%u][2]", type, t.entries / 2];
        case kBesideNumber: return [NSString stringWithFormat:@"struct { %s v[%u]; uint number; } t", type, t.entries];
        default: return [NSString stringWithFormat:@"struct { %s v[2]; } t[%u]", type, t.entries / 2];
    }
}
static NSString *changeText(Table t) {
    NSString *somewhere = entry(t, [NSString stringWithFormat:@"(n + i) %% %u", t.entries]), *third = entry(t, t.entries > 2 ? @"2" : @"1");
    switch (t.change) {
        case kNothing: return @"";
        case kConstantSomewhere: return [NSString stringWithFormat:@"%@ = %@; ", somewhere, value(t, kOther, 1)];
        case kConstantInThird: return [NSString stringWithFormat:@"%@ = %@; ", third, value(t, kOther, 1)];
        case kNumberSomewhere: return [NSString stringWithFormat:@"%@ = %s(i); ", somewhere, kTypes[t.type].name];
        default: return [NSString stringWithFormat:@"%@%s = %d; ", third, kTypes[t.type].parts > 1 ? ".x" : "", kPart];
    }
}
static NSString *numberOf(Table t, NSString *read) { return [NSString stringWithFormat:kTypes[t.type].parts > 1 ? @"(uint((%@).x) * 4096 + uint((%@).y))" : @"uint(%@)", read, read]; }
static NSString *kernelText(Table t) {
    NSString *loop = t.fill != kLoop ? @"" : [NSString stringWithFormat:@"for (uint k = 0; k < %u; k++) %@ = %s(k * 7 + 3)%@; ", t.entries, entry(t, @"k"), kTypes[t.type].name,
        kTypes[t.type].parts > 1 ? [@" + " stringByAppendingString:value(t, 0, 1)] : @""];
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nkernel void k(uint i [[thread_position_in_grid]], constant uint &n [[buffer(0)]], device uint *o [[buffer(1)]]) { "
        "%@ = {%@}; %@uint before = %@; %@o[i] = before * 3 + %@; }\n", declaration(t), initialEntries(t), loop,
        numberOf(t, entry(t, [NSString stringWithFormat:@"i %% %u", t.entries])), changeText(t), numberOf(t, entry(t, [NSString stringWithFormat:@"(i * 3 + 1) %% %u", t.entries]))];
}

static uint32_t initialNumber(Table t, uint32_t k, uint32_t part) { return t.fill == kZeros || (t.fill == kHalfZeros && k >= t.entries / 2 / 2 * 2) ? 0 : constantOf(k, part); }
static uint32_t wanted(Table t, uint32_t i) {
    const uint32_t parts = kTypes[t.type].parts > 1 ? 2 : 1, third = t.entries > 2 ? 2 : 1, changed = t.change == kConstantInThird || t.change == kPartOfThird ? third : (kStep + i) % t.entries;
    uint32_t result = 0;
    for (uint32_t read = 0; read < 2; read++) {
        const uint32_t k = read ? (i * 3 + 1) % t.entries : i % t.entries;
        uint32_t number = 0;
        for (uint32_t p = 0; p < parts; p++) {
            uint32_t part = initialNumber(t, k, p);
            if (read && k == changed) switch (t.change) {
                case kNothing: break;
                case kConstantSomewhere: case kConstantInThird: part = kOther + p; break;
                case kNumberSomewhere: part = i; break;
                default: if (p == 0) part = kPart;
            }
            number = number * 4096 + part;
        }
        result = result * 3 + number;
    }
    return result;
}

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static NSString *fault(Table t, BOOL onlyBuilds) {
    NSString *problem = nil;
    id<MTLComputePipelineState> pipeline = reproComputePipeline(device, kernelText(t), nil, &problem);
    if (!pipeline) return problem;
    if (onlyBuilds) return nil;
    const uint32_t step = kStep;
    id<MTLBuffer> out = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
    [e setComputePipelineState:pipeline];
    [e setBytes:&step length:4 atIndex:0], [e setBuffer:out offset:0 atIndex:1];
    [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(kThreads, 1, 1)];
    [e endEncoding];
    reproRun(commands);
    const uint32_t *got = out.contents;
    for (uint32_t i = 0; i < kThreads; i++) if (got[i] != wanted(t, i)) return [NSString stringWithFormat:@"thread %u got %#x instead of %#x", i, got[i], wanted(t, i)];
    return nil;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "a64-tables-of-constants";
        device = reproDevice(argc, argv, "AMD");
        if (!device) return SKIP(bug, "no such GPU");
        queue = [device newCommandQueue];
        static const uint32_t kEntries[] = {2, 16, 48, 50, 64, 100, 4, 6, 10, 24, 32, 46, 52, 96};
        const size_t sizes = getenv("FULL") ? COUNT(kEntries) : 6, types = getenv("FULL") ? COUNT(kTypes) : 2;
        const BOOL onlyBuilds = getenv("BUILD") != NULL;
        unsigned tables = 0, unbuilt = 0, wrong = 0;
        NSString *first = nil;
        for (uint32_t type = 0; type < types; type++) for (size_t s = 0; s < sizes; s++) for (Shape shape = 0; shape < kShapes; shape++)
            for (Fill fill = 0; fill < kFills; fill++) for (Change change = 0; change < kChanges; change++) @autoreleasepool {
                const Table t = {type, kEntries[s], shape, fill, change};
                NSString *problem = fault(t, onlyBuilds);
                tables++;
                if (!problem) continue;
                [problem hasPrefix:@"thread"] ? wrong++ : unbuilt++;
                NSString *line = [NSString stringWithFormat:@"%u %s, %s, %s, %s: %@", t.entries, kTypes[type].name, kShapeNames[shape], kFillNames[fill], kChangeNames[change],
                    [problem substringToIndex:MIN(problem.length, 60)]];
                if (getenv("SHOW")) puts(line.UTF8String), fflush(stdout);
                if (!first) first = line;
            }
        if (first) return FAIL(bug, "%s: of %u tables %u don't build and %u read wrong: %s", device.name.UTF8String, tables, unbuilt, wrong, first.UTF8String);
        return PASS(bug, "%s: %u tables of constants %s", device.name.UTF8String, tables, onlyBuilds ? "build" : "read right");
    }
}
