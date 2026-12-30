// hunt-c: integer rewrites. S: scalar expressions checked against the CPU; D: vector / builtin expressions, a hash per expression (diff plain against build 6)
#import "repro.h"
typedef unsigned char uchar; typedef unsigned short ushort; typedef unsigned int uint;
#define EXPRS(X) X((b == 0 || b == (T)-1) ? 7 : a / b) X((b == 0 || b == (T)-1) ? 7 : a % b) X(a % one) X(a / one) X((T)(a >> (b & 7))) X((T)(a << (b & 7))) X(a == b) X(a < b) X(a <= (T)100) X(a != (T)0x80) \
  X(a - ~b) X((uint)a / ((uint)b | 1u)) X((uint)a % ((uint)b | 1u)) X((T)(a * b)) X(a * b + a) X((a > b) ? a : b) X((T)(a + b) < a) X((T)(a & 0x0f)) X((T)(a >> 3)) X(a / (T)3) X(a % (T)7) X((uint)(int)a / 5u) \
  X((uint)(int)a - ~(uint)(int)b) X((T)(a - b) > a) X((T)~a >> 1) X(a >= b && a != one) X((b == 0 || b == (T)-1) ? 7 : (T)(a / b) * b + (T)(a % b))
#define XC(e) o[j++] = (uint)(e);
#define XM(e) "o[i * E + j++] = uint(" #e ");\n"
#define REF(T) static void ref_##T(uint ai, uint bi, uint onei, uint *o) { T a = (T)ai, b = (T)bi, one = (T)onei; int j = 0; EXPRS(XC) }
#define T char
static void ref_char(uint ai, uint bi, uint onei, uint *o) { signed char a = (signed char)ai, b = (signed char)bi, one = (signed char)onei; int j = 0;
#undef T
#define T signed char
EXPRS(XC) }
#undef T
typedef short short_; 
#define T uchar
static void ref_uchar(uint ai, uint bi, uint onei, uint *o) { T a = (T)ai, b = (T)bi, one = (T)onei; int j = 0; EXPRS(XC) }
#undef T
#define T short
static void ref_short(uint ai, uint bi, uint onei, uint *o) { T a = (T)ai, b = (T)bi, one = (T)onei; int j = 0; EXPRS(XC) }
#undef T
#define T ushort
static void ref_ushort(uint ai, uint bi, uint onei, uint *o) { T a = (T)ai, b = (T)bi, one = (T)onei; int j = 0; EXPRS(XC) }
#undef T
#define T int
static void ref_int(uint ai, uint bi, uint onei, uint *o) { T a = (T)ai, b = (T)bi, one = (T)onei; int j = 0; EXPRS(XC) }
#undef T
#define T uint
static void ref_uint(uint ai, uint bi, uint onei, uint *o) { T a = (T)ai, b = (T)bi, one = (T)onei; int j = 0; EXPRS(XC) }
#undef T
static const char *exprNames[] = {
#define XN(e) #e,
EXPRS(XN) };
enum { NE = sizeof(exprNames) / sizeof(*exprNames), G = 256, MAXE = 64 };
static const uint edge[16] = {0, 1, 2, 3, 7, 8, 0x7f, 0x80, 0xff, 0x100, 0x7fff, 0x8000, 0xffff, 0x7fffffff, 0x80000000, 0xffffffff};
static id<MTLDevice> dev; static id<MTLCommandQueue> q; static id<MTLBuffer> inb, outb;
static bool run(NSString *src) {
    NSError *e = nil; id<MTLLibrary> l = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:nil error:&e]; if (!l) { printf("   compile: %s\n", e.localizedDescription.UTF8String); return false; }
    id<MTLComputePipelineState> p = [dev newComputePipelineStateWithFunction:[l newFunctionWithName:@"k"] error:&e]; if (!p) { printf("   pipeline: %s\n", e.localizedDescription.UTF8String); return false; }
    memset(outb.contents, 0xee, outb.length); id<MTLCommandBuffer> c = [q commandBuffer]; id<MTLComputeCommandEncoder> en = [c computeCommandEncoder]; [en setComputePipelineState:p]; [en setBuffer:inb offset:0 atIndex:0]; [en setBuffer:outb offset:0 atIndex:1];
    [en dispatchThreadgroups:MTLSizeMake(16, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)]; [en endEncoding]; [c commit]; [c waitUntilCompleted]; if (c.error) { printf("   %s\n", c.error.localizedDescription.UTF8String); return false; } return true; }
static void hashes(const char *tag, const char **names, int n) { uint *o = outb.contents; for (int j = 0; j < n; j++) { uint h = 2166136261u; for (int i = 0; i < G; i++) h = (h ^ o[i * MAXE + j]) * 16777619u; printf("D %-10s %-44s %08x  [%x %x %x %x]\n", tag, names[j], h, o[17 * MAXE + j], o[100 * MAXE + j], o[200 * MAXE + j], o[255 * MAXE + j]); } }
int main(int argc, char **argv) { @autoreleasepool {
    setvbuf(stdout, NULL, _IONBF, 0); const char *sel = getenv("HC") ?: "S"; dev = reproDevice(argc, argv, "NVIDIA"); q = [dev newCommandQueue]; inb = [dev newBufferWithLength:4096 options:0]; outb = [dev newBufferWithLength:G * MAXE * 4 options:0]; uint *in = inb.contents; for (int i = 0; i < 16; i++) in[i] = in[16 + i] = edge[i]; in[32] = 1;
    NSString *pre = @"#include <metal_stdlib>\nusing namespace metal;\nenum { E = 64 };\n";
    // S: scalars against the CPU
    const char *types[] = {"char", "uchar", "short", "ushort", "int", "uint"}; void (*refs[])(uint, uint, uint, uint *) = {ref_char, ref_uchar, ref_short, ref_ushort, ref_int, ref_uint};
    for (int t = 0; t < 6 && sel[0] == 'S'; t++) { NSString *s = [NSString stringWithFormat:@"%@typedef %s T;\nkernel void k(device const uint *in [[buffer(0)]], device uint *o [[buffer(1)]], uint3 tp [[thread_position_in_grid]]) { uint i = tp.x; T a = T(in[i & 15]), b = T(in[16 + (i >> 4)]), one = T(in[32]); int j = 0;\n%s}", pre, types[t], EXPRS(XM)];
        if (!run(s)) { printf("S %s FAILED\n", types[t]); continue; } uint *o = outb.contents; int wrong = 0;
        for (int j = 0; j < NE; j++) { int w = 0, at = -1; uint want[MAXE], wantAt = 0; for (int i = 0; i < G; i++) { refs[t](edge[i & 15], edge[i >> 4], 1, want); if (o[i * MAXE + j] != want[j] && !w++) at = i, wantAt = want[j]; }
            if (w) printf("S %-6s %-60s %d of 256 wrong, first a=%#x b=%#x got %#x want %#x\n", types[t], exprNames[j], w, edge[at & 15], edge[at >> 4], o[at * MAXE + j], wantAt); wrong += w; }
        printf("S %-6s %d expressions: %d values wrong\n", types[t], NE, wrong); }
    // D: vectors of 8/16-bit (and 32-bit as a control), hashes
    const char *vt[] = {"char", "uchar", "short", "ushort", "int"};
    const char *vx[] = {"a & V(T(0x0f))", "a >> K1", "a << K1", "a >> (b & V(T(7)))", "a + b * a", "a - ~b", "a / ((b & V(T(0x3f))) | V(T(1)))", "a % ((b & V(T(0x3f))) | V(T(1)))", "select(a, b, a < b)", "V(a == b)", "min(a, b)", "max(a, b)",
        "madsat(a, b, a)", "addsat(a, V(a * b))", "subsat(a, V(a * b))", "mulhi(a, b)", "V(a > V(T(3))) & b", "a * V(T(3)) + b", "clamp(a, V(T(2)), V(T(100)))", "(a ^ b) | (a >> V(T(1)))", "popcount(a)", "clz(a)", "select(b, a, (a < b) & (a != V(T(7))) | (b == V(T(1))))", "V(any(a < b) && !all(a == b))",
        "a / V(T(3))", "a % K1", "V(a >= b) + V(b != a)", "(a & b) == V(T(0)) ? a : b", "V(uint(a.x) / (uint(b.y) | 1u))"};
    enum { NV = sizeof(vx) / sizeof(*vx) };
    for (int t = 0; t < 5; t++) for (int n = 2; n <= 4; n++) { if (sel[0] != 'D' || sel[1] - '0' != t || (sel[2] && sel[2] - '0' != n)) continue; NSMutableString *body = [NSMutableString string]; for (int j = 0; j < NV; j++) if (sel[3] == 'b' && (j == 12 || j == 13 || j == 14 || j == 15 || j == 20 || j == 21 || j == 23 || j == 27)) continue; else [body appendFormat:@"o[i * E + %d] = H(V(%s));\n", j, vx[j]];
        const char *mk = n == 2 ? "V(T(F(0)), T(F(1)))" : n == 3 ? "V(T(F(0)), T(F(1)), T(F(2)))" : "V(T(F(0)), T(F(1)), T(F(2)), T(F(3)))", *k1 = n == 2 ? "V(T(1), T(2))" : n == 3 ? "V(T(1), T(2), T(3))" : "V(T(1), T(2), T(3), T(5))";
        const char *h = n == 2 ? "uint(r.x) * 31 + uint(r.y)" : n == 3 ? "(uint(r.x) * 31 + uint(r.y)) * 31 + uint(r.z)" : "((uint(r.x) * 31 + uint(r.y)) * 31 + uint(r.z)) * 31 + uint(r.w)";
        NSString *s = [NSString stringWithFormat:@"%@typedef %s T; typedef %s%d V;\n#define K1 %s\nstatic uint H(V r) { return %s; }\nkernel void k(device const uint *in [[buffer(0)]], device uint *o [[buffer(1)]], uint3 tp [[thread_position_in_grid]]) { uint i = tp.x;\n#define F(k) in[(i + k * 5) & 15]\nV a = %s;\n#undef F\n#define F(k) in[16 + (((i >> 4) + k * 3) & 15)]\nV b = %s;\n%@}", pre, vt[t], vt[t], n, k1, h, mk, mk, body];
        char tag[32]; snprintf(tag, sizeof tag, "%s%d", vt[t], n); if (!run(s)) { printf("D %s FAILED\n", tag); continue; } hashes(tag, vx, NV); }
    // B: bool vectors of wide types, overflow builtins, saturating scalars, private arrays
    const char *bx[] = {"uint(any((ia < ib) & (ia != ic)))", "uint(all((fa > fb) | (ia == ib)))", "H(select(ia, ib, (ia < ib) & (fa >= fb)))", "H(int4((ia < ib) ^ (fa != fb)))", "H(int4(select(fa, fb, (ia > ic) | !(fa < fb))))", "H(int4(bool4(ia) == bool4(ib)))",
        "uint(__builtin_add_overflow(x, y, &r)) * 3 + uint(r)", "uint(__builtin_sub_overflow(x, y, &r)) * 3 + uint(r)", "uint(__builtin_mul_overflow(x, y, &r)) * 3 + uint(r)", "uint(__builtin_add_overflow(ux, uy, &ur)) * 3 + ur", "uint(__builtin_sub_overflow(ux, uy, &ur)) * 3 + ur", "uint(__builtin_mul_overflow(ux, uy, &ur)) * 3 + ur",
        "uint(__builtin_add_overflow(sx, sy, &sr)) * 3 + uint(sr)", "uint(__builtin_mul_overflow(sx, sy, &sr)) * 3 + uint(sr)", "uint(__builtin_mul_overflow(cx, cy, &cr)) * 3 + uint(cr)", "uint(__builtin_mul_overflow(lx, ly, &lr)) * 3 + uint(lr) + uint(lr >> 32)",
        "uint(madsat(x, y, x))", "madsat(ux, uy, ux)", "uint(madsat(sx, sy, sx))", "uint(madsat(cx, cy, cx))", "uint(addsat(x, x * y))", "addsat(ux, ux * uy)", "uint(subsat(x, x * y))", "subsat(ux, uy * ux)", "ux + uy < ux ? 5u : ux + uy", "uint(x) % uy1 + ux % uint(in[32])", "uint(x % int(in[32])) + uint(y % (x | 1))",
        "pa", "pb", "pc"};
    enum { NB = sizeof(bx) / sizeof(*bx) }; NSMutableString *body = [NSMutableString string]; for (int j = 0; j < NB; j++) if (sel[1] == 'v' && strstr(bx[j], "__builtin")) [body appendFormat:@"o[i * E + %d] = 0;\n", j]; else [body appendFormat:@"o[i * E + %d] = %s;\n", j, bx[j]];
    if (sel[0] == 'B' && run([NSString stringWithFormat:@"%@static uint H(int4 r) { return ((uint(r.x) * 31 + uint(r.y)) * 31 + uint(r.z)) * 31 + uint(r.w); }\nkernel void k(device const uint *in [[buffer(0)]], device uint *o [[buffer(1)]], uint3 tp [[thread_position_in_grid]]) { uint i = tp.x;\n"
        "#define A(k) in[(i + k * 5) & 15]\n#define B(k) in[16 + (((i >> 4) + k * 3) & 15)]\nint4 ia = int4(A(0), A(1), A(2), A(3)), ib = int4(B(0), B(1), B(2), B(3)), ic = int4(A(1), B(1), A(0), B(2)); float4 fa = float4(ia), fb = float4(ib);\n"
        "int x = A(0), y = B(0), r = 0; uint ux = A(0), uy = B(0), ur = 0, uy1 = uy | 1; short sx = short(A(0)), sy = short(B(0)), sr = 0; char cx = char(A(0)), cy = char(B(0)), cr = 0; long lx = long(x) << 20, ly = long(y) * 3, lr = 0;\n"
        "uint arr[8]; for (int n = 0; n < 8; n++) arr[n] = n * 10 + in[n]; uint pa = arr[2]; arr[ux & 7] = 77; uint pb = arr[2] * 3 + arr[5]; arr[uy & 7] = 55; uint pc = arr[2] + arr[5] * 7 + arr[0];\n%@}", pre, body])) hashes("misc", bx, NB); else printf("B FAILED\n");
} }
