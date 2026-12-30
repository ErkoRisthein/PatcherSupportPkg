// i93-intel-merge-point-registers: a fragment function whose values live on through nested branches, while nearly all registers are
// in use, must build and draw right. Out of registers, Intel's allocator displaces values, and goes wrong with that: the shader
// computes wrong results, is refused ("Compilation failed"), or never finishes compiling (RetroArch's Mega Bezel presets).
// Ivy Bridge and Haswell. Fix: IntelTextureAtomics INTEL_DISPLACE_FIX (the allocator gives up, and iCBE's older one takes over).
// Checks shaders of random integer arithmetic, on a 16x16 target against the CPU. A pipeline that isn't built within 60 s is a FAIL.
// Arguments: GPU name, [first seed] [number of seeds] to try other shaders than the ones known to go wrong.
#import "repro.h"

static const char *const bug = "i93-intel-merge-point-registers";
enum { Side = 16, MostValues = 512, MostLines = 4096, Depth = 3, SecondsToBuild = 60 };
static const uint32_t kKnownSeeds[] = {4, 10, 1, 6, 18, 7};  // without the fix: two wrong, two refused, one crashes the compiler, one never ends

// A shader is a list of lines, written out as Metal source and carried out by the CPU. Its values are variables that the pixel's
// position gives, and after them the merged ones, which both arms of a branch set.
typedef enum { Compute, Copy, Add, If, Else, End } Kind;
typedef struct { Kind kind; int to, a, b, c; } Line;
typedef struct { uint32_t random; int variables, values, branches, most, count; Line lines[MostLines]; } Program;

// Its own random numbers, so that a seed is the same shader on every Mac.
static int randomBelow(Program *p, int limit) {
    p->random = p->random * 1664525u + 1013904223u;
    return (p->random >> 8) % limit;
}
static int variable(Program *p) { return randomBelow(p, p->variables); }
static void add(Program *p, Line line) { if (p->count < MostLines) p->lines[p->count++] = line; }

static void addBlock(Program *p, int depth);
static void addBranch(Program *p, int depth) {
    p->branches--;
    const int merged = randomBelow(p, 17), first = p->values;
    p->values += merged;
    add(p, (Line){If, .a = variable(p), .b = randomBelow(p, 4)});
    for (int arm = 0; arm < 2; arm++) {
        if (arm) add(p, (Line){Else});
        addBlock(p, depth - 1);
        for (int k = 0; k < merged; k++) add(p, (Line){Copy, .to = first + k, .a = variable(p)});
    }
    add(p, (Line){End});
    for (int k = 0; k < merged; k++) add(p, (Line){Add, .a = first + k});
}
static void addBlock(Program *p, int depth) {
    for (int n = 1 + randomBelow(p, 3); n > 0; n--) {
        if (depth && p->branches > 0 && randomBelow(p, 5) < 3) addBranch(p, depth);
        else if (randomBelow(p, 2)) for (int k = 1 + randomBelow(p, p->most); k > 0; k--) add(p, (Line){Compute, variable(p), variable(p), variable(p), variable(p)});
        else for (int k = 3 + randomBelow(p, p->variables / 2); k > 0; k--) add(p, (Line){Add, .a = variable(p)});
    }
}
static Program *program(uint32_t seed) {
    Program *p = calloc(1, sizeof *p);
    p->random = seed * 2654435761u;
    p->values = p->variables = 92 + randomBelow(p, 30);
    p->branches = 2 + randomBelow(p, 5);
    p->most = 1 + randomBelow(p, 30);
    addBranch(p, Depth);
    for (int i = 0; i < p->values; i++) add(p, (Line){Add, .a = i});
    return p;
}

static int start(const Program *p, int value, int x, int y) { return value < p->variables ? (x * (value + 1) + y * (value % 7 + 1)) & 1023 : 0; }
static int expected(const Program *p, int x, int y) {
    int v[MostValues], sum = 0, skipped = 0;  // skipped: how many branches deep the current line is in an arm that isn't taken
    for (int i = 0; i < p->values; i++) v[i] = start(p, i, x, y);
    for (const Line *l = p->lines; l < p->lines + p->count; l++) {
        if (l->kind == If) { if (skipped || !(((x >> l->b) + v[l->a]) & 1)) skipped++; }
        else if (l->kind == Else) { if (skipped < 2) skipped = !skipped; }
        else if (l->kind == End) { if (skipped) skipped--; }
        else if (skipped) continue;
        else if (l->kind == Compute) v[l->to] = (v[l->a] * v[l->b] + v[l->c]) & 1023;
        else if (l->kind == Copy) v[l->to] = v[l->a];
        else sum = (sum * 3 + v[l->a]) & 65535;
    }
    return sum;
}
static NSString *source(const Program *p) {
    NSMutableString *text = [NSMutableString string];
    for (int i = 0; i < p->variables; i++) [text appendFormat:@"int v%d = (x * %d + y * %d) & 1023;\n", i, i + 1, i % 7 + 1];
    for (int i = p->variables; i < p->values; i++) [text appendFormat:@"int v%d = 0;\n", i];
    for (const Line *l = p->lines; l < p->lines + p->count; l++)
        switch (l->kind) {
            case Compute: [text appendFormat:@"v%d = (v%d * v%d + v%d) & 1023;\n", l->to, l->a, l->b, l->c]; break;
            case Copy: [text appendFormat:@"v%d = v%d;\n", l->to, l->a]; break;
            case Add: [text appendFormat:@"sum = (sum * 3 + v%d) & 65535;\n", l->a]; break;
            case If: [text appendFormat:@"if (((x >> %d) + v%d) & 1) {\n", l->b, l->a]; break;
            case Else: [text appendString:@"} else {\n"]; break;
            case End: [text appendString:@"}\n"]; break;
        }
    // A new name for each run: a shader from Metal's cache would show nothing.
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 v(uint id [[vertex_id]]) { return float4(float2((id << 1) & 2, id & 2) * 2 - 1, 0, 1); }\n"
        "fragment int4 f%u(float4 position [[position]]) {\nint x = int(position.x), y = int(position.y), sum = 0;\n%@return int4(sum); }\n",
        arc4random(), text];
}

// The pipeline, or nil and why. A compile that never ends can't be stopped from here: the test leaves it behind.
static id<MTLRenderPipelineState> pipeline(id<MTLDevice> dev, const Program *p, NSString **why) {
    NSError *error = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:source(p) options:nil error:&error];
    if (!lib) { *why = error.localizedDescription; return nil; }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    for (NSString *name in lib.functionNames) {
        id<MTLFunction> function = [lib newFunctionWithName:name];
        if (function.functionType == MTLFunctionTypeVertex) pd.vertexFunction = function; else pd.fragmentFunction = function;
    }
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Sint;
    __block id<MTLRenderPipelineState> built = nil;
    __block NSString *reason = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [dev newRenderPipelineStateWithDescriptor:pd completionHandler:^(id<MTLRenderPipelineState> state, NSError *failure) {
        built = state;
        if (!state) reason = failure.localizedDescription;
        dispatch_semaphore_signal(done);
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, SecondsToBuild * NSEC_PER_SEC))) {
        *why = [NSString stringWithFormat:@"not built after %d s", SecondsToBuild];
        return nil;
    }
    *why = reason;
    return built;
}

static NSString *problem(id<MTLDevice> dev, id<MTLCommandQueue> queue, const Program *p) {
    NSString *why = nil;
    id<MTLRenderPipelineState> ps = pipeline(dev, p, &why);
    if (!ps) return [NSString stringWithFormat:@"no pipeline: %@", why];

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Sint width:Side height:Side mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModeManaged;
    id<MTLTexture> target = [dev newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(-9, 0, 0, 0);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:pass];
    [re setRenderPipelineState:ps];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be synchronizeResource:target];
    [be endEncoding];
    if (!reproRun(cb)) return [NSString stringWithFormat:@"the draw failed: %@", cb.error.localizedDescription];

    int pixels[Side * Side];
    [target getBytes:pixels bytesPerRow:Side * sizeof(int) fromRegion:MTLRegionMake2D(0, 0, Side, Side) mipmapLevel:0];
    for (int i = 0; i < Side * Side; i++)
        if (pixels[i] != expected(p, i % Side, i / Side))
            return [NSString stringWithFormat:@"(%d, %d) is %d, want %d", i % Side, i / Side, pixels[i], expected(p, i % Side, i / Side)];
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    const bool chosen = argc > 3;
    const int count = chosen ? atoi(argv[3]) : (int)(sizeof kKnownSeeds / sizeof *kKnownSeeds);
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    NSMutableArray<NSString *> *problems = [NSMutableArray array];
    for (int i = 0; i < count; i++) @autoreleasepool {
        const uint32_t seed = chosen ? atoi(argv[2]) + i : kKnownSeeds[i];
        Program *p = program(seed);
        NSString *found = problem(dev, queue, p);
        free(p);
        if (found) [problems addObject:[NSString stringWithFormat:@"shader %u: %@", seed, found]];
        if (found && chosen) fprintf(stderr, "%s\n", problems.lastObject.UTF8String);
    }
    if (problems.count) return FAIL(bug, "%s: %d of %d shaders go wrong; %s", name, (int)problems.count, count, problems[0].UTF8String);
    return PASS(bug, "%s: %d shaders with nested branches and nearly all registers in use build and draw what the CPU computes", name, count);
}}
