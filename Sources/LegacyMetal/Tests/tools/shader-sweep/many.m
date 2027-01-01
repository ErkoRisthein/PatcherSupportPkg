// many.m <list of libraries> [first]: builds every function of each library, never draws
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
static id<MTLFunction> vertexFor(NSString *inputs, BOOL writesLayer, NSError **e) {
    NSMutableString *members = [NSMutableString string]; int n = 0;
    for (NSString *item in [inputs componentsSeparatedByString:@";"]) {
        NSArray<NSString *> *w = [item componentsSeparatedByString:@"|"]; if (w.count < 6 || ![w[0] isEqual:@"I"]) continue;
        NSString *link = w[3], *name = [NSString stringWithFormat:@"member%d", n++], *user = @"";
        if ([link hasPrefix:@"generated("]) { NSString *rest = [link substringFromIndex:10]; const int length = rest.intValue; NSUInteger digits = [NSString stringWithFormat:@"%d", length].length; if (length > 0 && rest.length > digits + length) name = [rest substringWithRange:NSMakeRange(digits, length)]; }
        else if ([link hasPrefix:@"user("]) user = [NSString stringWithFormat:@" [[%@]]", link];
        [members appendFormat:@"    %@ %@%@;\n", w[1], name, user];
    }
    NSString *const key = [members stringByAppendingString:writesLayer ? @"layer" : @""];
    id known = vertices[key]; if (known) return known == NSNull.null ? nil : known;
    NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nstruct Made {\n    float4 madePosition [[position]];\n%@%@};\nvertex Made madeVertex(uint i [[vertex_id]]) { Made m = {}; m.madePosition = float4(i, 0, 0, 1); return m; }\n", writesLayer ? @"    uint madeLayer [[render_target_array_index]];\n" : @"", members];
    id<MTLLibrary> made = [dev newLibraryWithSource:source options:nil error:e]; id<MTLFunction> f = [made newFunctionWithName:@"madeVertex"]; vertices[key] = f ?: (id)NSNull.null; return f;
}
static void addAttributes(MTLVertexDescriptor *v, NSArray *attributes, int buffer, MTLVertexStepFunction step) {
    NSUInteger count = 0;
    for (id a in attributes) { if (![a isActive] || [a attributeIndex] > 30) continue; MTLVertexAttributeDescriptor *d = v.attributes[[a attributeIndex]]; d.format = formatOf([a attributeType]); d.offset = 16 * count++; d.bufferIndex = buffer; }
    if (count) { v.layouts[buffer].stride = 16 * count; v.layouts[buffer].stepFunction = step; if (step == MTLVertexStepFunctionPerPatch || step == MTLVertexStepFunctionPerPatchControlPoint) v.layouts[buffer].stepRate = 1; }
}
static NSString *build(NSString *name, NSArray<NSString *> *plan, int one) {
    NSError *e = nil; id<MTLFunction> f = functionOf(name, one, &e); if (!f) return [@"NO FUNCTION " stringByAppendingString:oneLine(e)];
    if (f.functionType == MTLFunctionTypeKernel) {
        MTLComputePipelineDescriptor *d = [MTLComputePipelineDescriptor new]; d.computeFunction = f; NSUInteger count = 0;
        MTLStageInputOutputDescriptor *in = [MTLStageInputOutputDescriptor stageInputOutputDescriptor];
        for (MTLAttribute *a in f.stageInputAttributes ?: @[]) { if (!a.active || a.attributeIndex > 30) continue; in.attributes[a.attributeIndex].format = (MTLAttributeFormat)formatOf(a.attributeType); in.attributes[a.attributeIndex].offset = 16 * count++; in.attributes[a.attributeIndex].bufferIndex = 30; }
        if (count) { in.layouts[30].stride = 16 * count; in.layouts[30].stepFunction = MTLStepFunctionThreadPositionInGridX; d.stageInputDescriptor = in; }
        return [dev newComputePipelineStateWithDescriptor:d options:0 reflection:nil error:&e] ? @"ok" : oneLine(e);
    }
    if (f.functionType != MTLFunctionTypeVertex && f.functionType != MTLFunctionTypeFragment) return @"another kind of function";
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new]; d.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float; d.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
    if (f.functionType == MTLFunctionTypeVertex) {
        d.vertexFunction = f; MTLVertexDescriptor *v = [MTLVertexDescriptor vertexDescriptor]; const BOOL patch = f.patchType != MTLPatchTypeNone;
        addAttributes(v, f.vertexAttributes ?: @[], 30, patch ? MTLVertexStepFunctionPerPatchControlPoint : MTLVertexStepFunctionPerVertex);
        if (patch) { NSMutableArray *points = [NSMutableArray array], *whole = [NSMutableArray array]; for (MTLAttribute *a in f.stageInputAttributes ?: @[]) [a.patchControlPointData ? points : whole addObject:a]; v = [MTLVertexDescriptor vertexDescriptor]; addAttributes(v, points, 30, MTLVertexStepFunctionPerPatchControlPoint); addAttributes(v, whole, 29, MTLVertexStepFunctionPerPatch); }
        d.vertexDescriptor = v;
        NSString *r = [dev newRenderPipelineStateWithDescriptor:d error:&e] ? @"ok" : oneLine(e); if ([r isEqual:@"ok"]) return r;
        if ([r containsString:@"writes point size"]) { d.inputPrimitiveTopology = MTLPrimitiveTopologyClassPoint; e = nil; r = [dev newRenderPipelineStateWithDescriptor:d error:&e] ? @"ok" : oneLine(e); if ([r isEqual:@"ok"]) return r; }
        d.rasterizationEnabled = NO; e = nil; if ([dev newRenderPipelineStateWithDescriptor:d error:&e]) return @"ok without rasterization"; return r;
    }
    if (!plan) return @"NO PLAN";
    d.fragmentFunction = f; d.vertexFunction = vertexFor(plan[1], NO, &e); if (!d.vertexFunction) return [@"NO VERTEX " stringByAppendingString:oneLine(e)];
    for (NSString *item in [plan[2] componentsSeparatedByString:@";"]) { NSArray<NSString *> *w = [item componentsSeparatedByString:@"|"]; if (w.count < 6 || w[4].intValue < 0 || w[4].intValue > 7) continue;
        const int last = [w[1] characterAtIndex:w[1].length - 1] - '0', n = last < 1 || last > 4 ? 1 : last, kind = [w[1] hasPrefix:@"u"] ? 1 : [w[1] hasPrefix:@"int"] || [w[1] hasPrefix:@"short"] ? 2 : 0;
        static const MTLPixelFormat formats[3][3] = {{MTLPixelFormatR16Float, MTLPixelFormatRG16Float, MTLPixelFormatRGBA16Float}, {MTLPixelFormatR16Uint, MTLPixelFormatRG16Uint, MTLPixelFormatRGBA16Uint}, {MTLPixelFormatR16Sint, MTLPixelFormatRG16Sint, MTLPixelFormatRGBA16Sint}};
        d.colorAttachments[w[4].intValue].pixelFormat = n == 3 && kind == 0 ? MTLPixelFormatRG11B10Float : formats[kind][n > 2 ? 2 : n - 1]; }
    NSString *r = [dev newRenderPipelineStateWithDescriptor:d error:&e] ? @"ok" : oneLine(e);
    if ([r containsString:@"render_target_array_index"] && (d.vertexFunction = vertexFor(plan[1], YES, &e))) { e = nil; r = [dev newRenderPipelineStateWithDescriptor:d error:&e] ? @"ok" : oneLine(e); }
    return r;
}
int main(int c, char **v) { @autoreleasepool {  // many <list of libraries> [first]: every function of each; <library without .metallib>.plan beside it
    setlinebuf(stdout); dev = chosenGPU(); NSArray<NSString *> *files = [[NSString stringWithContentsOfFile:@(v[1]) encoding:NSUTF8StringEncoding error:nil] componentsSeparatedByString:@"\n"];
    for (NSUInteger i = c > 2 ? atoi(v[2]) : 0; i < files.count; i++) @autoreleasepool {
        if (!files[i].length) continue; startLimit(); vertices = [NSMutableDictionary dictionary]; NSError *e = nil; NSString *const show = files[i].lastPathComponent.stringByDeletingPathExtension;
        printf("%lu\t%s\t", (unsigned long)i, show.UTF8String); fflush(stdout);
        lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:files[i]] error:&e]; if (!lib) { printf("NO LIBRARY %s\n", oneLine(e).UTF8String); continue; }
        NSMutableDictionary<NSString *, NSArray *> *plans = [NSMutableDictionary dictionary];
        for (NSString *l in [[NSString stringWithContentsOfFile:[files[i].stringByDeletingPathExtension stringByAppendingString:@".plan"] encoding:NSUTF8StringEncoding error:nil] componentsSeparatedByString:@"\n"]) { NSArray *w = [l componentsSeparatedByString:@"\t"]; if (w.count >= 3) plans[w[0]] = w; }
        NSMutableString *all = [NSMutableString string];
        for (NSString *name in lib.functionNames) { NSString *r = build(name, plans[name], 0); if (![r hasPrefix:@"ok"]) { NSString *second = build(name, plans[name], 1); if ([second hasPrefix:@"ok"]) r = @"ok with 1s"; } [all appendFormat:@"%@%@: %@", all.length ? @"; " : @"", name, r]; }
        printf("%s\n", all.UTF8String);
        if ([all containsString:@"internal error"]) return 3;  // the compiler service is gone, and this process may not get another: many.sh goes on in a new one
    }
    printf("-1\tEND\n"); return 0;
}}
