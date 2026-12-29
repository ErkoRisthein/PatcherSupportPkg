// i92-intel-exclusive-private-arrays: a fragment function with many private arrays, each used in a branch of its own, must
// build and draw right. The plugin gives every array its own scratch memory, and the driver refuses a pipeline whose fragment
// shader needs more than 64 KB per thread ("Compilation failed"): RetroArch's crt-geom, whose phosphor mask function keeps the
// tables of 24 masks. Fix: IntelTextureAtomics INTEL_PRIVATE_SHARING_FIX (arrays that no path uses together share their memory).
// Checks, on a 16x16 target against the CPU: a function with 16 tables of 4x10 float3, one per column of the target, called
// twice at the same place (20 KB per pixel); and arrays of the same type that must not share: two in one branch, one filled
// before the calls and read after them, and two that a loop uses in turn, so that only its next rounds join them. One table
// is written and read at one variable index, which other rewrites treat in a way of their own. Argument: GPU name.
#import "repro.h"

static const char *const bug = "i92-intel-exclusive-private-arrays";
enum { Side = 16, Tables = Side, Rows = 4, Columns = 10, Rounds = 6, PairOfTables = 2, WrittenTable = 7 };
static const float kInputs[4] = {3, 5, Rounds, 7};

// Small whole numbers, so both sides are exact. The shader's elements depend on its inputs: constants would leave the stack.
static float element(int table, int row, int column, int lane) {
    const float parts[3] = {kInputs[0] * (row + 1) + table, kInputs[1] * column + table * 2, kInputs[0] + row * 10 + column};
    return parts[lane];
}
static float tableValue(int table, int row, int column) {
    return element(table, row, column, 0) + element(table, row, column, 1) * 2 + element(table, row, column, 2) * 3;
}
static NSString *elements(int table) {
    NSMutableString *text = [NSMutableString stringWithString:@"{"];
    for (int row = 0; row < Rows; row++) {
        [text appendString:@"{"];
        for (int column = 0; column < Columns; column++)
            [text appendFormat:@"float3(k.x * %d + %d, k.y * %d + %d, k.x + %d), ", row + 1, table, column, table * 2, row * 10 + column];
        [text appendString:@"}, "];
    }
    [text appendString:@"}"];
    return text;
}

static float lookUp(int table, int row, int column) {
    if (table == PairOfTables) return tableValue(table, row, column) + tableValue(Tables + 3, (row + 1) % Rows, column);
    if (table == WrittenTable && row == 0) return kInputs[0] + kInputs[1] * 2 + 3;  // the element it writes
    return tableValue(table, table == WrittenTable ? 1 : row, table == WrittenTable ? (column + row) % Columns : column);
}
static float expected(int px, int py) {
    const int row = py % Rows, column = (px + py) % Columns;
    float sum = lookUp(px, row, column) + lookUp((px + 5) % Tables, row, column) + tableValue(Tables, row, column);
    for (int n = 0; n < Rounds; n++) sum += tableValue(Tables + 1 + n % 2, (row + n) % Rows, column);
    return sum;
}

static NSString *source(void) {
    NSMutableString *branches = [NSMutableString string];
    for (int table = 0; table < Tables; table++) {
        [branches appendFormat:@"  if (table == %d) { float3 t[%d][%d] = %@;", table, Rows, Columns, elements(table)];
        if (table == PairOfTables)
            [branches appendFormat:@" float3 u[%d][%d] = %@; return t[row][column] + u[(row + 1) %% %d][column]; }\n", Rows, Columns, elements(Tables + 3), Rows];
        else if (table == WrittenTable)
            [branches appendFormat:@" t[1][column] = float3(k.x, k.y, 1); return t[1][(column + row) %% %d]; }\n", Columns];
        else
            [branches appendString:@" return t[row][column]; }\n"];
    }
    // The rows of `first` and `second` are filled in the first two rounds, in branches of their own.
    NSString *(^inTurn)(const char *, int, int) = ^(const char *array, int table, int round) {
        return [NSString stringWithFormat:@"{ if (n == %d) for (int i = 0; i < %d; i++) %s[i][column] = "
            "float3(k.x * (i + 1) + %d, k.y * column + %d, k.x + i * 10 + column);\n      r += sum(%s[(row + n) %% %d][column]); }\n",
            round, Rows, array, table, table * 2, array, Rows];
    };
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct VOut { float4 position [[position]]; };\n"
        "vertex VOut v(uint id [[vertex_id]]) { VOut o; o.position = float4(float2((id << 1) & 2, id & 2) * 2 - 1, 0, 1); return o; }\n"
        "static float sum(float3 e) { return e.x + e.y * 2 + e.z * 3; }\n"
        "static inline __attribute__((always_inline)) float3 lookUp(int table, int row, int column, constant float4 &k) {\n%@  return float3(-1); }\n"
        "fragment float4 f(VOut in [[stage_in]], constant float4 &k [[buffer(0)]]) {\n"
        "  int px = int(in.position.x), py = int(in.position.y), row = py %% %d, column = (px + py) %% %d;\n"
        "  float3 kept[%d][%d] = %@;\n"
        "  float r = sum(lookUp(px, row, column, k)) + sum(lookUp((px + 5) %% %d, row, column, k));\n"
        "  r += sum(kept[row][column]);\n"
        "  float3 first[%d][%d], second[%d][%d];\n"
        "  for (int n = 0; n < int(k.z); n++)\n    if (n %% 2 == 0) %@    else %@"
        "  return float4(r, %u, 0, 1); }\n",
        branches, Rows, Columns, Rows, Columns, elements(Tables), Tables, Rows, Columns, Rows, Columns,
        inTurn("first", Tables + 1, 0), inTurn("second", Tables + 2, 1), arc4random() >> 8];  // a new shader for each run, not a cached one
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:source() options:nil error:&error];
    if (!lib) return FAIL(bug, "%s: no library: %s", name, error.localizedDescription.UTF8String);
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"v"];
    pd.fragmentFunction = [lib newFunctionWithName:@"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&error];
    if (!ps) return FAIL(bug, "%s: no pipeline: %s", name, error.localizedDescription.UTF8String);

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:Side height:Side mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModeManaged;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(-9, 0, 0, 0);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:pass];
    [re setRenderPipelineState:ps];
    [re setFragmentBytes:kInputs length:sizeof kInputs atIndex:0];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be synchronizeResource:target];
    [be endEncoding];
    if (!reproRun(cb)) return FAIL(bug, "%s: the draw failed: %s", name, cb.error.localizedDescription.UTF8String ?: "?");

    float pixels[Side * Side * 4];
    [target getBytes:pixels bytesPerRow:Side * 16 fromRegion:MTLRegionMake2D(0, 0, Side, Side) mipmapLevel:0];
    int wrong = 0, firstX = 0, firstY = 0;
    for (int py = 0; py < Side; py++)
        for (int px = 0; px < Side; px++)
            if (pixels[(py * Side + px) * 4] != expected(px, py) && !wrong++) firstX = px, firstY = py;
    if (wrong)
        return FAIL(bug, "%s: %d of %d pixels wrong; (%d, %d) is %g, want %g", name, wrong, Side * Side, firstX, firstY,
                    pixels[(firstY * Side + firstX) * 4], expected(firstX, firstY));
    return PASS(bug, "%s: %d tables in branches of their own, looked up twice, and the arrays that must not share draw what the CPU computes",
                name, Tables);
}}
