// n127-lists-and-trees: structs with pointers to their own kind (struct Node { int value; const device Node *next; }), directly, in an array (a tree) and by way of a
// second struct. Kepler's compiler plugin follows the description of a struct's pointers, and their types, in circles until its stack is full: any function with such a
// struct crashed the compiler ("Compiler encountered an internal error"). Fix: GeForceAIRCompat, NVAIR_ENDLESS_STRUCTS.
// The GPU links a list, a tree and a chain of two kinds of structs in an order of its own, then walks them. A wrong address could lose the GPU, so the links are
// checked as numbers before anything follows them, and every walk has a fixed number of steps. Argument: GPU name (default: NVIDIA).
#import "repro.h"

static const char *const bug = "n127-lists-and-trees";
enum { Nodes = 256, Turns = 24, Threads = 512 };
static NSString *const source = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Node { int value; device Node *next; float2 extra; };\n"
    "struct Tree { int value; device Tree *child[2]; };\n"
    "struct Second; struct First { int value; device Second *other; }; struct Second { float value; device First *other; };\n"
    "constant uint N = 256;\n"
    "kernel void link(device Node *n [[buffer(0)]], device Tree *t [[buffer(1)]], device First *a [[buffer(2)]], device Second *b [[buffer(3)]], device ulong *seen [[buffer(4)]], uint i [[thread_position_in_grid]]) {\n"
    "    n[i].value = int(i * 3 + 1); n[i].next = n + (i * 5 + 1) % N; n[i].extra = float2(i, -float(i));\n"
    "    t[i].value = int(i * 7 + 2); t[i].child[0] = t + (i * 2 + 1) % N; t[i].child[1] = t + (i * 2 + 2) % N;\n"
    "    a[i].value = int(i * 11 + 3); a[i].other = b + (i * 9 + 4) % N; b[i].value = float(i) * 0.5f; b[i].other = a + (i * 13 + 6) % N;\n"
    "    if (i == 0) { seen[0] = ulong(n); seen[1] = ulong(t); seen[2] = ulong(a); seen[3] = ulong(b); }\n}\n"
    "kernel void look(const device Node *n [[buffer(0)]], const device Tree *t [[buffer(1)]], const device First *a [[buffer(2)]], const device Second *b [[buffer(3)]], device ulong *seen [[buffer(4)]], uint i [[thread_position_in_grid]]) {\n"
    "    device ulong *o = seen + 4 + i * 5; o[0] = ulong(n[i].next); o[1] = ulong(t[i].child[0]); o[2] = ulong(t[i].child[i * 0 + 1]); o[3] = ulong(a[i].other); o[4] = ulong(b[i].other);\n}\n"
    "kernel void walk(const device Node *n [[buffer(0)]], const device Tree *t [[buffer(1)]], const device First *a [[buffer(2)]], const device Second *b [[buffer(3)]], device float4 *out [[buffer(4)]], uint i [[thread_position_in_grid]]) {\n"
    "    const device Node *p = n + i % N; const device Tree *q = t + i % N; const device First *r = a + i % N; float4 sum = 0;\n"
    "    for (int k = 0; k < 24; k++) { sum.x += p->value + p->extra.x; p = p->next; sum.y += q->value; q = q->child[(i >> (k % 9)) & 1]; sum.z += r->value + r->other->value; r = r->other->other; }\n"
    "    out[i] = sum;\n}\n"
    "vertex float4 v(uint i [[vertex_id]], const device Node *n [[buffer(0)]]) { return float4(n[i].next->extra, 0, 1); }\n"
    "fragment float4 f(constant Tree &t [[buffer(0)]]) { return t.child[0]->child[1]->value; }\n";

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    if ([dev.name containsString:@"Intel"] && dev.argumentBuffersSupport == MTLArgumentBuffersTier1) return SKIP(bug, "%s: following pointers from struct to struct needs argument buffers of tier 2", dev.name.UTF8String);
    const char *const name = dev.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:source] options:nil error:&error];
    if (!library) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
    NSMutableArray<id<MTLComputePipelineState>> *pipelines = [NSMutableArray array];
    for (NSString *function in @[@"link", @"look", @"walk"]) {
        id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:function] error:&error];
        if (!p) return FAIL(bug, "%s: the function %s: %s", name, function.UTF8String, error.localizedDescription.UTF8String);
        [pipelines addObject:p];
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"v"]; d.fragmentFunction = [library newFunctionWithName:@"f"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if (![dev newRenderPipelineStateWithDescriptor:d error:&error]) return FAIL(bug, "%s: the vertex and the fragment function: %s", name, error.localizedDescription.UTF8String);

    typedef struct { int value; uint64_t next; float extra[2]; } Node;
    typedef struct { int value; uint64_t child[2]; } Tree;
    typedef struct { int value; uint64_t other; } Pair;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> n = [dev newBufferWithLength:Nodes * sizeof(Node) options:0], t = [dev newBufferWithLength:Nodes * sizeof(Tree) options:0], a = [dev newBufferWithLength:Nodes * sizeof(Pair) options:0],
                  b = [dev newBufferWithLength:Nodes * sizeof(Pair) options:0], seen = [dev newBufferWithLength:(4 + Nodes * 5) * 8 options:0], out = [dev newBufferWithLength:Threads * 16 options:0];
    if (!reproDispatch(queue, pipelines[0], @[n, t, a, b, seen], MTLSizeMake(Nodes / 64, 1, 1), MTLSizeMake(64, 1, 1))) return FAIL(bug, "%s: GPU error while linking", name);
    if (!reproDispatch(queue, pipelines[1], @[n, t, a, b, seen], MTLSizeMake(Nodes / 64, 1, 1), MTLSizeMake(64, 1, 1))) return FAIL(bug, "%s: GPU error while the links were read", name);
    const Node *nodes = n.contents;
    const Tree *trees = t.contents;
    const Pair *first = a.contents, *second = b.contents;
    const uint64_t *base = seen.contents;
    for (uint64_t i = 0; i < Nodes; i++) {
        const uint64_t want[5] = {base[0] + (i * 5 + 1) % Nodes * sizeof(Node), base[1] + (i * 2 + 1) % Nodes * sizeof(Tree), base[1] + (i * 2 + 2) % Nodes * sizeof(Tree),
                                  base[3] + (i * 9 + 4) % Nodes * sizeof(Pair), base[2] + (i * 13 + 6) % Nodes * sizeof(Pair)};
        const uint64_t stored[5] = {nodes[i].next, trees[i].child[0], trees[i].child[1], first[i].other, second[i].other}, *read = base + 4 + i * 5;
        for (int k = 0; k < 5; k++)
            if (!base[0] || stored[k] != want[k] || read[k] != want[k])
                return FAIL(bug, "%s: link %d of struct %llu is %#llx in memory and %#llx when read, instead of %#llx; nothing followed it", name, k, i, stored[k], read[k], want[k]);
    }
    if (!reproDispatch(queue, pipelines[2], @[n, t, a, b, out], MTLSizeMake(Threads / 64, 1, 1), MTLSizeMake(64, 1, 1))) return FAIL(bug, "%s: GPU error while walking", name);
    int wrong = 0;
    for (uint32_t i = 0; i < Threads; i++) {
        uint32_t p = i % Nodes, q = p, r = p;
        float sum[3] = {0, 0, 0};
        for (int k = 0; k < Turns; k++) {
            sum[0] += p * 3 + 1 + p; p = (p * 5 + 1) % Nodes;
            sum[1] += q * 7 + 2; q = (q * 2 + 1 + (i >> (k % 9) & 1)) % Nodes;
            const uint32_t s = (r * 9 + 4) % Nodes;
            sum[2] += r * 11 + 3 + s * 0.5f; r = (s * 13 + 6) % Nodes;
        }
        wrong += memcmp(sum, (const float *)out.contents + i * 4, sizeof sum) != 0;
    }
    if (wrong) return FAIL(bug, "%s: %d of %d walks through the list, the tree and the chain of two structs gave a wrong sum", name, wrong, Threads);
    return PASS(bug, "%s: %d links right, %d walks of %d steps through a list, a tree and a chain of two structs right", name, Nodes * 5, Threads, Turns);
} }
