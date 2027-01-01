// render.m <library> <plan> [first]: builds every vertex and fragment function of a shader library into a pipeline, never draws. A fragment function gets a vertex function made from what the
// plan says it takes, a vertex function none. Function constants are 0 or, if that fails, 1. A line for each: number, name, kind, "ok" or the errors.
#import "gpu.h"
static id<MTLDevice> dev; static id<MTLLibrary> lib; static NSMutableDictionary<NSString *, id> *vertices;
static NSString *oneLine(NSError *e) {
    NSString *s = e.localizedDescription ?: @"no error given";
    s = [[s componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "]; s = [s stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    return s.length > 300 ? [s substringToIndex:300] : s;
}
static id<MTLFunction> functionOf(NSString *name, int one, NSError **e) {
    id<MTLFunction> f = [lib newFunctionWithName:name]; NSArray *constants = f.functionConstantsDictionary.allValues; if (f && !constants.count) return f;
    if (!f) return nil;
    MTLFunctionConstantValues *v = [MTLFunctionConstantValues new];
    for (MTLFunctionConstant *c in constants) {
        uint8_t bytes[64] = {0};
        const BOOL isFloat = c.type >= MTLDataTypeFloat && c.type <= MTLDataTypeFloat4, isHalf = c.type >= MTLDataTypeHalf && c.type <= MTLDataTypeHalf4, is32 = c.type >= MTLDataTypeInt && c.type <= MTLDataTypeUInt4, is16 = c.type >= MTLDataTypeShort && c.type <= MTLDataTypeUShort4;
        for (int k = 0; one && k < 4; k++) { if (isFloat) ((float *)bytes)[k] = 1; else if (isHalf) ((uint16_t *)bytes)[k] = 0x3c00; else if (is32) ((uint32_t *)bytes)[k] = 1; else if (is16) ((uint16_t *)bytes)[k] = 1; else bytes[k] = 1; }
        [v setConstantValue:bytes type:c.type atIndex:c.index];
    }
    return [lib newFunctionWithName:name constantValues:v error:e];
}
static MTLVertexFormat formatOf(MTLDataType t) {
    switch (t) {
        case MTLDataTypeFloat: return MTLVertexFormatFloat; case MTLDataTypeFloat2: return MTLVertexFormatFloat2; case MTLDataTypeFloat3: return MTLVertexFormatFloat3; case MTLDataTypeHalf2: return MTLVertexFormatHalf2; case MTLDataTypeHalf4: return MTLVertexFormatHalf4; case MTLDataTypeHalf: return MTLVertexFormatHalf; case MTLDataTypeHalf3: return MTLVertexFormatHalf3;
        case MTLDataTypeInt: return MTLVertexFormatInt; case MTLDataTypeInt2: return MTLVertexFormatInt2; case MTLDataTypeInt3: return MTLVertexFormatInt3; case MTLDataTypeInt4: return MTLVertexFormatInt4; case MTLDataTypeUInt: return MTLVertexFormatUInt; case MTLDataTypeUInt2: return MTLVertexFormatUInt2; case MTLDataTypeUInt3: return MTLVertexFormatUInt3; case MTLDataTypeUInt4: return MTLVertexFormatUInt4;
        case MTLDataTypeUShort: return MTLVertexFormatUShort; case MTLDataTypeUShort2: return MTLVertexFormatUShort2; case MTLDataTypeUShort3: return MTLVertexFormatUShort3; case MTLDataTypeUShort4: return MTLVertexFormatUShort4; case MTLDataTypeShort: return MTLVertexFormatShort; case MTLDataTypeShort2: return MTLVertexFormatShort2; case MTLDataTypeShort3: return MTLVertexFormatShort3; case MTLDataTypeShort4: return MTLVertexFormatShort4;
        case MTLDataTypeUChar: return MTLVertexFormatUChar; case MTLDataTypeUChar2: return MTLVertexFormatUChar2; case MTLDataTypeUChar3: return MTLVertexFormatUChar3; case MTLDataTypeUChar4: return MTLVertexFormatUChar4; default: return MTLVertexFormatFloat4;
    }
}
static id<MTLFunction> vertexFor(NSString *inputs, NSError **e) {
    NSMutableString *members = [NSMutableString string]; int n = 0;
    for (NSString *item in [inputs componentsSeparatedByString:@";"]) {
        NSArray<NSString *> *w = [item componentsSeparatedByString:@"|"]; if (w.count < 6 || ![w[0] isEqual:@"I"]) continue;
        NSString *link = w[3], *name = [NSString stringWithFormat:@"member%d", n++], *user = @"";
        if ([link hasPrefix:@"generated("]) { NSString *rest = [link substringFromIndex:10]; const int length = rest.intValue; NSUInteger digits = [NSString stringWithFormat:@"%d", length].length; if (length > 0 && rest.length > digits + length) name = [rest substringWithRange:NSMakeRange(digits, length)]; }
        else if ([link hasPrefix:@"user("]) user = [NSString stringWithFormat:@" [[%@]]", link];
        [members appendFormat:@"    %@ %@%@;\n", w[1], name, user];
    }
    id known = vertices[members]; if (known) return known == NSNull.null ? nil : known;
    NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nstruct Made {\n    float4 madePosition [[position]];\n%@};\nvertex Made madeVertex(uint i [[vertex_id]]) { Made m = {}; m.madePosition = float4(i, 0, 0, 1); return m; }\n", members];
    id<MTLLibrary> made = [dev newLibraryWithSource:source options:nil error:e]; id<MTLFunction> f = [made newFunctionWithName:@"madeVertex"]; vertices[members] = f ?: (id)NSNull.null; return f;
}
static NSString *build(NSString *name, NSArray<NSString *> *plan, int one) {
    NSError *e = nil; id<MTLFunction> f = functionOf(name, one, &e); if (!f) return [@"NO FUNCTION " stringByAppendingString:oneLine(e)];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new]; d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    if (f.functionType == MTLFunctionTypeVertex) {
        d.vertexFunction = f; MTLVertexDescriptor *v = [MTLVertexDescriptor vertexDescriptor]; NSUInteger count = 0;
        for (MTLVertexAttribute *a in f.vertexAttributes ?: @[]) { if (!a.active || a.attributeIndex > 30) continue; v.attributes[a.attributeIndex].format = formatOf(a.attributeType); v.attributes[a.attributeIndex].offset = 16 * count++; v.attributes[a.attributeIndex].bufferIndex = 30; }
        if (count) { v.layouts[30].stride = 16 * count; d.vertexDescriptor = v; }
    } else {
        if (!plan) return @"NO PLAN";
        d.fragmentFunction = f; d.vertexFunction = vertexFor(plan[1], &e); if (!d.vertexFunction) return [@"NO VERTEX " stringByAppendingString:oneLine(e)];
        for (NSString *item in [plan[2] componentsSeparatedByString:@";"]) { NSArray<NSString *> *w = [item componentsSeparatedByString:@"|"]; if (w.count < 6 || w[4].intValue < 0 || w[4].intValue > 7) continue;
            const int last = [w[1] characterAtIndex:w[1].length - 1] - '0', n = last < 1 || last > 4 ? 1 : last, kind = [w[1] hasPrefix:@"u"] ? 1 : [w[1] hasPrefix:@"int"] || [w[1] hasPrefix:@"short"] ? 2 : 0;
            static const MTLPixelFormat formats[3][3] = {{MTLPixelFormatR16Float, MTLPixelFormatRG16Float, MTLPixelFormatRGBA16Float}, {MTLPixelFormatR16Uint, MTLPixelFormatRG16Uint, MTLPixelFormatRGBA16Uint}, {MTLPixelFormatR16Sint, MTLPixelFormatRG16Sint, MTLPixelFormatRGBA16Sint}};
            d.colorAttachments[w[4].intValue].pixelFormat = formats[kind][n > 2 ? 2 : n - 1]; }
    }
    e = nil; return [dev newRenderPipelineStateWithDescriptor:d error:&e] ? @"ok" : oneLine(e);
}
int main(int c, char **v) { @autoreleasepool {
    setlinebuf(stdout); dev = chosenGPU(); vertices = [NSMutableDictionary dictionary]; NSError *e = nil;
    lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(v[1])] error:&e]; if (!lib) return printf("-1\tNO LIBRARY\t%s\n", oneLine(e).UTF8String), 0;
    NSMutableDictionary<NSString *, NSArray *> *plans = [NSMutableDictionary dictionary];
    for (NSString *l in [[NSString stringWithContentsOfFile:@(v[2]) encoding:NSUTF8StringEncoding error:nil] componentsSeparatedByString:@"\n"]) { NSArray *w = [l componentsSeparatedByString:@"\t"]; if (w.count >= 3) plans[w[0]] = w; }
    NSArray *names = [lib.functionNames sortedArrayUsingSelector:@selector(compare:)];
    for (NSUInteger i = c > 3 ? atoi(v[3]) : 0; i < names.count; i++) @autoreleasepool {
        id<MTLFunction> f = [lib newFunctionWithName:names[i]]; if (!f || (f.functionType != MTLFunctionTypeVertex && f.functionType != MTLFunctionTypeFragment)) continue;
        startLimit(); printf("%lu\t%s\t%s\t", (unsigned long)i, [names[i] UTF8String], f.functionType == MTLFunctionTypeVertex ? "vertex" : "fragment"); fflush(stdout);
        NSString *r = build(names[i], plans[names[i]], 0);
        if (![r isEqual:@"ok"] && f.functionConstantsDictionary.count) { NSString *second = build(names[i], plans[names[i]], 1); r = [second isEqual:@"ok"] ? [@"ok with 1s; with 0s: " stringByAppendingString:r] : [NSString stringWithFormat:@"%@\t%@", r, second]; }
        printf("%s\n", r.UTF8String);
    }
    printf("-1\tEND\t%lu functions\n", (unsigned long)names.count);
    return 0;
}}
