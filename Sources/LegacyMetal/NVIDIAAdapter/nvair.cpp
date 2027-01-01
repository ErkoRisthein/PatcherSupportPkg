// GeForceAIRCompat.dylib: AIR compatibility for OCLP's Kepler Metal compiler (GeForceAIRPlugin, GTX 600/700 on macOS
// 14+). It redirects the plugin's import of llvm::legacy::PassManager::run, so that before each run the module, already
// linked with the plugin's built-in library, goes through kModuleFixes: bodies for AIR intrinsics the plugin lacks and
// rewrites of IR its back end compiles wrong. Each fix has an NVAIR_* switch (=0: off), which the tests' "without the
// fix" column uses; FIXES.md lists them.
// Installed next to GeForceAIRPlugin as its weak dependency GeForceAIRCompat.dylib; in tests:
// DYLD_INSERT_LIBRARIES=Tests/tools/localcc.dylib:build/GeForceAIRCompat-test.dylib.
//   NVAIR_LOG=1             log what is rewritten (NVAIR_LOG=/path: append to that file)
//   NVAIR_DUMP_INPUT=<dir>  write every module as it reaches the pass manager
#include <dlfcn.h>
#include <unistd.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <algorithm>
#include <climits>
#include <cmath>
#include <functional>
#include <map>
#include <memory>
#include <numeric>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "LLVMC.h"
#include "LLVM38.h"
#include "PluginFile.h"
#include "CoherentAccesses.h"
#include "MemoryLimit.h"

enum { LLVMIntEQ = 32, LLVMIntNE, LLVMIntUGT, LLVMIntUGE, LLVMIntULT, LLVMIntULE, LLVMIntSGT, LLVMIntSGE, LLVMIntSLT, LLVMIntSLE };
enum { LLVMExternalLinkage = 0, LLVMInternalLinkage = 8 };
enum { LLVMIntegerTypeKind = 8 };
static const unsigned LLVMAttributeFunctionIndex = ~0u;
enum { LLVMUDiv = 14, LLVMSDiv = 15, LLVMURem = 17, LLVMSRem = 18, LLVMShl = 20, LLVMLShr = 21, LLVMAShr = 22, LLVMTrunc = 30, LLVMZExt = 31, LLVMSExt = 32 };
enum { LLVMHalfTypeKind = 1, LLVMFloatTypeKind = 2, LLVMStructTypeKind = 10, LLVMArrayTypeKind = 11, LLVMPointerTypeKind = 12, LLVMVectorTypeKind = 13 };
enum { kOrderedGreater = 2, kOrderedLess = 4 };  // LLVMRealPredicate
extern "C" int passManagerRun(void *self, LLVMModuleRef module) asm("__ZN4llvm6legacy11PassManager3runERNS_6ModuleE");
// std::unique_ptr<llvm::Module> llvm::CloneModule(const Module *): the result goes to the address in the first argument
extern "C" void *cloneModule(void *result, LLVMModuleRef module) asm("__ZN4llvm11CloneModuleEPKNS_6ModuleE");

// OCLP 3.0.0's "slimmed 3802" set renames the plugin to _real and puts a wrapper under the old name.
static bool isPlugin(const char *path) { return hasFileName(path, {"GeForceAIRPlugin_real.dylib", "GeForceAIRPlugin"}); }
static bool logging() { return getenv("NVAIR_LOG") != nullptr; }
static bool disabled(const char *name) { const char *v = getenv(name); return v && !strcmp(v, "0"); }
static bool startsWith(const char *s, const char *prefix) { return !strncmp(s, prefix, strlen(prefix)); }
// The calls whose callee is f (with exactly argCount arguments, unless -1), in use-list order.
static std::vector<LLVMValueRef> callsTo(LLVMValueRef f, int argCount = -1) {
    std::vector<LLVMValueRef> calls;
    for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u))
        if (LLVMValueRef call = LLVMIsACallInst(LLVMGetUser(u)))
            if (LLVMGetCalledValue(call) == f && (argCount < 0 || LLVMGetNumOperands(call) == argCount + 1)) calls.push_back(call);
    return calls;
}

struct EntryPoint { LLVMValueRef function; void *node; std::vector<LLVMValueRef> args; };
// The defined functions an entry-point list (air.kernel, air.fragment, air.vertex) names, with their argument metadata.
static std::vector<EntryPoint> entryPoints(LLVMModuleRef module, const char *list) {
    std::vector<EntryPoint> out;
    std::vector<LLVMValueRef> entries(LLVMGetNamedMetadataNumOperands(module, list));
    if (entries.empty()) return out;
    LLVMGetNamedMetadataOperands(module, list, entries.data());
    for (LLVMValueRef entry : entries) {
        std::vector<LLVMValueRef> parts = metadataOperands(entry);
        void *node = metadataOf(entry);
        if (parts.size() < 3 || !parts[0] || !node || LLVMIsDeclaration(parts[0])) continue;
        out.push_back({parts[0], node, metadataOperands(parts[2])});
    }
    return out;
}
// Whether an argument's metadata gives it a name that starts like this
static bool argumentNamed(const std::vector<LLVMValueRef> &f, const char *start) {
    for (size_t k = 0; k + 1 < f.size(); k++) {
        unsigned length = 0;
        const char *name = isString(f[k], "air.arg_name") && LLVMIsAMDString(f[k + 1]) ? LLVMGetMDString(f[k + 1], &length) : nullptr;
        if (name && length >= strlen(start) && !strncmp(name, start, strlen(start))) return true;
    }
    return false;
}

// ---- bodies for AIR intrinsics the plugin lacks ---------------------------------------------------------------------
// AIR intrinsics newer than the plugin stay bare declarations that instruction selection rejects ("Unhandled
// constant"): the 64-bit integer ones and their conversions, min3, max3 and median3 of half and float, and quad_shuffle_xor get
// exact bodies, inlined afterwards; the SIMD-group and quad-group functions that need a vote have theirs further down
// (buildGroupFunctions). NVAIR_INTRINSICS. (a21, a22, a34, i27, i49, n84, n85)
struct Gen {
    LLVMModuleRef module;
    LLVMContextRef context;
    LLVMBuilderRef b;
    LLVMTypeRef i1, i16, i32, i64;
    LLVMValueRef c32(unsigned long long v) { return LLVMConstInt(i32, v, 0); }
    LLVMValueRef c64(unsigned long long v) { return LLVMConstInt(i64, v, 0); }
    LLVMValueRef intrinsic(const char *name, LLVMTypeRef ret, LLVMTypeRef *params, unsigned count) {
        LLVMValueRef f = LLVMGetNamedFunction(module, name);
        return f ? f : LLVMAddFunction(module, name, LLVMFunctionType(ret, params, count, 0));
    }
    LLVMValueRef call(LLVMValueRef f, LLVMValueRef *args, unsigned count) { return LLVMBuildCall(b, f, args, count, ""); }
    // llvm.nvvm.min.u.i32(v, bound), the plugin's own min, which neither optimizer sees through: with bound ~0 the value
    // is unchanged but its range and origin are hidden, so a rewrite can't be folded back
    LLVMValueRef opaqueMin(LLVMBuilderRef at, LLVMValueRef v, LLVMValueRef bound) {
        LLVMTypeRef params[2] = {i32, i32};
        LLVMValueRef args[2] = {v, bound};
        return LLVMBuildCall(at, intrinsic("llvm.nvvm.min.u.i32", i32, params, 2), args, 2, "");
    }
    LLVMValueRef lo(LLVMValueRef v) { return LLVMBuildTrunc(b, v, i32, ""); }
    LLVMValueRef hi(LLVMValueRef v) { return LLVMBuildTrunc(b, LLVMBuildLShr(b, v, c64(32), ""), i32, ""); }
    LLVMValueRef wide(LLVMValueRef v) { return LLVMBuildZExt(b, v, i64, ""); }
    // c (i1) as 0 or 1 in 64 bits, through llvm.nvvm.min.u.i32 (the plugin's own min, opaque to InstCombine): select c,
    // 1, 0 and zext (zext c) are folded back into zext i1 -> i64 by the plugin's optimizer, and that is what it gets wrong
    LLVMValueRef bool64(LLVMBuilderRef at, LLVMValueRef c) {
        return LLVMBuildZExt(at, opaqueMin(at, LLVMBuildZExt(at, c, i32, ""), c32(1)), i64, "");
    }
    // llvm.ctpop/ctlz/cttz.i32; the count intrinsics are asked for with zero defined (32)
    LLVMValueRef count32(const char *op, LLVMValueRef v) {
        char name[32];
        snprintf(name, sizeof name, "llvm.%s.i32", op);
        bool flag = strcmp(op, "ctpop");
        LLVMTypeRef params[2] = {i32, i1};
        LLVMValueRef args[2] = {v, LLVMConstInt(i1, 0, 0)};
        return call(intrinsic(name, i32, params, flag ? 2 : 1), args, flag ? 2 : 1);
    }
    // high 64 bits of the 128-bit product of a and b, unsigned
    LLVMValueRef mulHiU(LLVMValueRef a, LLVMValueRef b64) {
        LLVMValueRef mask = c64(0xffffffffull), k32 = c64(32);
        LLVMValueRef aL = LLVMBuildAnd(b, a, mask, ""), aH = LLVMBuildLShr(b, a, k32, "");
        LLVMValueRef bL = LLVMBuildAnd(b, b64, mask, ""), bH = LLVMBuildLShr(b, b64, k32, "");
        LLVMValueRef p0 = LLVMBuildMul(b, aL, bL, ""), p1 = LLVMBuildMul(b, aL, bH, "");
        LLVMValueRef p2 = LLVMBuildMul(b, aH, bL, ""), p3 = LLVMBuildMul(b, aH, bH, "");
        LLVMValueRef mid = LLVMBuildAdd(b, LLVMBuildAdd(b, LLVMBuildLShr(b, p0, k32, ""), LLVMBuildAnd(b, p1, mask, ""), ""),
                                        LLVMBuildAnd(b, p2, mask, ""), "");
        LLVMValueRef h = LLVMBuildAdd(b, p3, LLVMBuildLShr(b, p1, k32, ""), "");
        h = LLVMBuildAdd(b, h, LLVMBuildLShr(b, p2, k32, ""), "");
        return LLVMBuildAdd(b, h, LLVMBuildLShr(b, mid, k32, ""), "");
    }
    // signed: hi(a * b) = hiU(a, b) - (a < 0 ? b : 0) - (b < 0 ? a : 0)  (mod 2^64)
    LLVMValueRef mulHi(LLVMValueRef a, LLVMValueRef b64, bool isSigned) {
        LLVMValueRef h = mulHiU(a, b64);
        if (!isSigned) return h;
        LLVMValueRef zero = c64(0);
        h = LLVMBuildSub(b, h, LLVMBuildSelect(b, LLVMBuildICmp(b, LLVMIntSLT, a, zero, ""), b64, zero, ""), "");
        return LLVMBuildSub(b, h, LLVMBuildSelect(b, LLVMBuildICmp(b, LLVMIntSLT, b64, zero, ""), a, zero, ""), "");
    }
};

static bool isInt(LLVMTypeRef t, unsigned width) { return LLVMGetTypeKind(t) == LLVMIntegerTypeKind && LLVMGetIntTypeWidth(t) == width; }

// The functions the library lacks, by name without "air."; hasSign: "s" or "u" follows it. A parameter is v (of the result's
// type), i (i32) or b (i1). Vectors are done lane by lane. The library's own versions (of 32 bits, say) are never declarations.
enum IntrinsicKind {
    kMin, kMax, kMin3, kMax3, kMedian3, kClamp, kAbs, kAbsDiff, kAddSat, kSubSat, kMadSat, kHadd, kRhadd, kMulHi, kMadHi, kRotate,
    kPopcount, kClz, kCtz, kReverse, kExtractBits, kInsertBits, kFloatMin3, kFloatMax3, kFloatMedian3, kConvert, kQuadXor
};
struct Intrinsic { const char *name; IntrinsicKind kind; bool hasSign; const char *params; };
static const Intrinsic kWideIntrinsics[] = {  // for i64
    {"min", kMin, true, "vv"}, {"max", kMax, true, "vv"}, {"min3", kMin3, true, "vvv"}, {"max3", kMax3, true, "vvv"},
    {"median3", kMedian3, true, "vvv"}, {"clamp", kClamp, true, "vvv"}, {"abs", kAbs, true, "v"}, {"abs_diff", kAbsDiff, true, "vv"},
    {"add_sat", kAddSat, true, "vv"}, {"sub_sat", kSubSat, true, "vv"}, {"mad_sat", kMadSat, true, "vvv"}, {"hadd", kHadd, true, "vv"},
    {"rhadd", kRhadd, true, "vv"}, {"mul_hi", kMulHi, true, "vv"}, {"mad_hi", kMadHi, true, "vvv"}, {"rotate", kRotate, false, "vv"},
    {"popcount", kPopcount, false, "v"}, {"clz", kClz, false, "vb"}, {"ctz", kCtz, false, "vb"}, {"reverse_bits", kReverse, false, "v"},
    {"extract_bits", kExtractBits, true, "vii"}, {"insert_bits", kInsertBits, true, "vvii"},
}, kFloatIntrinsics[] = {  // for half and float
    {"fmin3", kFloatMin3, false, "vvv"}, {"fmax3", kFloatMax3, false, "vvv"}, {"fmedian3", kFloatMedian3, false, "vvv"},
    {"fast_fmin3", kFloatMin3, false, "vvv"}, {"fast_fmax3", kFloatMax3, false, "vvv"}, {"fast_fmedian3", kFloatMedian3, false, "vvv"},
};
struct MissingIntrinsic { IntrinsicKind kind; bool isSigned, fromSigned; LLVMTypeRef lane, fromLane; unsigned lanes; };  // lanes: 0 for a scalar

static LLVMTypeRef laneType(LLVMTypeRef type, unsigned &lanes) {
    bool vector = LLVMGetTypeKind(type) == LLVMVectorTypeKind;
    lanes = vector ? LLVMGetVectorSize(type) : 0;
    return vector ? LLVMGetElementType(type) : type;
}
// air.convert.<kind>.<type>.<kind>.<type>, the result's first; a kind is f, s or u. The library has none between vectors of
// 64-bit and other integers, nor between half and 64-bit integers.
static bool isWideConversion(const char *name, LLVMTypeRef *params, unsigned count, MissingIntrinsic &m) {
    const char *to = name + strlen("air.convert."), *from = to[0] && to[1] == '.' ? strchr(to + 2, '.') : nullptr;
    if (count != 1 || !from || !from[1] || from[2] != '.' || strchr(from + 3, '.')) return false;
    unsigned lanes;
    m.kind = kConvert, m.isSigned = to[0] == 's', m.fromSigned = from[1] == 's', m.fromLane = laneType(params[0], lanes);
    LLVMTypeRef other = isInt(m.lane, 64) ? m.fromLane : isInt(m.fromLane, 64) ? m.lane : nullptr;
    return lanes == m.lanes && other && (LLVMGetTypeKind(other) == LLVMIntegerTypeKind || LLVMGetTypeKind(other) == LLVMHalfTypeKind);
}
static bool isMissing(Gen &g, LLVMValueRef f, const char *name, MissingIntrinsic &m) {
    LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(f)), result = LLVMGetReturnType(type), params[4];
    unsigned count = LLVMCountParamTypes(type);
    if (!count || count > 4) return false;
    LLVMGetParamTypes(type, params);
    m.lane = laneType(result, m.lanes), m.isSigned = m.fromSigned = false, m.fromLane = nullptr;
    if (startsWith(name, "air.convert.")) return isWideConversion(name, params, count, m);
    if (startsWith(name, "air.quad_shuffle_xor.")) return m.kind = kQuadXor, count == 2 && params[0] == result && params[1] == g.i16;
    const bool isWide = isInt(m.lane, 64), isHalf = LLVMGetTypeKind(m.lane) == LLVMHalfTypeKind;
    if (!isWide && !isHalf && LLVMGetTypeKind(m.lane) != LLVMFloatTypeKind) return false;
    char typeName[16] = "";
    if (m.lanes) snprintf(typeName, sizeof typeName, "v%u", m.lanes);
    strlcat(typeName, isWide ? "i64" : isHalf ? "f16" : "f32", sizeof typeName);
    const Intrinsic *table = isWide ? kWideIntrinsics : kFloatIntrinsics;
    for (size_t i = 0; i < (isWide ? sizeof kWideIntrinsics : sizeof kFloatIntrinsics) / sizeof *table; i++) {
        const size_t length = strlen(table[i].name);
        const char *rest = name + strlen("air.") + length;
        if (strncmp(name + strlen("air."), table[i].name, length) || *rest++ != '.') continue;  // another name
        if (table[i].hasSign) {
            if ((*rest != 's' && *rest != 'u') || rest[1] != '.') return false;
            m.isSigned = *rest == 's', rest += 2;
        }
        bool same = !strcmp(rest, typeName) && strlen(table[i].params) == count;
        for (unsigned k = 0; same && k < count; k++) same = params[k] == (table[i].params[k] == 'v' ? result : table[i].params[k] == 'i' ? g.i32 : g.i1);
        m.kind = table[i].kind;
        return same;
    }
    return false;
}

static LLVMValueRef shiftLane(Gen &g, LLVMBuilderRef b, int op, LLVMValueRef x, LLVMValueRef amount);  // further down

// What the bodies of one lane are made of. A 64-bit choice that involves a constant is made in two halves: the optimizer makes
// a sum or an "or" with a widened i1 of it, which the plugin gets wrong.
struct LaneBuilder {
    Gen &g;
    LLVMBuilderRef b;
    bool isSigned;
    LLVMValueRef select(LLVMValueRef c, LLVMValueRef x, LLVMValueRef y) { return LLVMBuildSelect(b, c, x, y, ""); }
    LLVMValueRef halves(LLVMValueRef low, LLVMValueRef high) { return LLVMBuildOr(b, LLVMBuildShl(b, g.wide(high), g.c64(32), ""), g.wide(low), ""); }
    LLVMValueRef pick(LLVMValueRef c, LLVMValueRef x, LLVMValueRef y) { return halves(select(c, g.lo(x), g.lo(y)), select(c, g.hi(x), g.hi(y))); }
    LLVMValueRef isLess(LLVMValueRef x, LLVMValueRef y) { return LLVMBuildICmp(b, isSigned ? LLVMIntSLT : LLVMIntULT, x, y, ""); }
    LLVMValueRef isBelow(LLVMValueRef x, LLVMValueRef y) { return LLVMBuildICmp(b, LLVMIntULT, x, y, ""); }
    LLVMValueRef isNegative(LLVMValueRef x) { return LLVMBuildICmp(b, LLVMIntSLT, x, g.c64(0), ""); }
    LLVMValueRef min(LLVMValueRef x, LLVMValueRef y) { return select(isLess(x, y), x, y); }
    LLVMValueRef max(LLVMValueRef x, LLVMValueRef y) { return select(isLess(y, x), x, y); }
    // the largest value of x's sign, or for negative x the smallest
    LLVMValueRef limit(LLVMValueRef x) { return halves(select(isNegative(x), g.c32(0), g.c32(~0u)), select(isNegative(x), g.c32(0x80000000u), g.c32(0x7fffffffu))); }
    LLVMValueRef shiftRight(LLVMValueRef x, LLVMValueRef amount) { return shiftLane(g, b, isSigned ? LLVMAShr : LLVMLShr, x, g.wide(amount)); }
    LLVMValueRef halfOf(LLVMValueRef x) { return isSigned ? LLVMBuildAShr(b, x, g.c64(1), "") : LLVMBuildLShr(b, x, g.c64(1), ""); }
    LLVMValueRef addSaturated(LLVMValueRef x, LLVMValueRef y) {
        LLVMValueRef sum = LLVMBuildAdd(b, x, y, "");
        if (!isSigned) return pick(isBelow(sum, x), g.c64(~0ull), sum);
        LLVMValueRef changed = LLVMBuildAnd(b, LLVMBuildXor(b, x, sum, ""), LLVMBuildXor(b, y, sum, ""), "");  // both signs differ from the sum's
        return pick(isNegative(changed), limit(x), sum);
    }
    LLVMValueRef subtractSaturated(LLVMValueRef x, LLVMValueRef y) {
        LLVMValueRef difference = LLVMBuildSub(b, x, y, "");
        if (!isSigned) return pick(isBelow(x, y), g.c64(0), difference);
        LLVMValueRef changed = LLVMBuildAnd(b, LLVMBuildXor(b, x, y, ""), LLVMBuildXor(b, x, difference, ""), "");
        return pick(isNegative(changed), limit(x), difference);
    }
    LLVMValueRef multiplyAddSaturated(LLVMValueRef x, LLVMValueRef y, LLVMValueRef z) {  // from the 128-bit x * y + z
        LLVMValueRef low = LLVMBuildAdd(b, LLVMBuildMul(b, x, y, ""), z, ""), carry = g.bool64(b, isBelow(low, z));
        LLVMValueRef high = LLVMBuildAdd(b, g.mulHi(x, y, isSigned), carry, "");
        if (!isSigned) return pick(LLVMBuildICmp(b, LLVMIntNE, high, g.c64(0), ""), g.c64(~0ull), low);
        high = LLVMBuildSub(b, high, g.bool64(b, isNegative(z)), "");
        LLVMValueRef fits = LLVMBuildICmp(b, LLVMIntEQ, high, LLVMBuildAShr(b, low, g.c64(63), ""), "");
        return pick(fits, low, limit(high));
    }
    LLVMValueRef rotate(LLVMValueRef x, LLVMValueRef amount) {
        LLVMValueRef left = LLVMBuildAnd(b, g.lo(amount), g.c32(63), ""), right = LLVMBuildAnd(b, LLVMBuildSub(b, g.c32(0), left, ""), g.c32(63), "");
        return LLVMBuildOr(b, shiftLane(g, b, LLVMShl, x, g.wide(left)), shiftLane(g, b, LLVMLShr, x, g.wide(right)), "");
    }
    LLVMValueRef isZero(LLVMValueRef count) { return LLVMBuildICmp(b, LLVMIntEQ, count, g.c32(0), ""); }
    LLVMValueRef extractBits(LLVMValueRef x, LLVMValueRef offset, LLVMValueRef count) {  // the bits moved to the top, then down
        LLVMValueRef unused = LLVMBuildSub(b, g.c32(64), count, "");
        LLVMValueRef top = shiftLane(g, b, LLVMShl, x, g.wide(LLVMBuildSub(b, unused, offset, "")));
        return pick(isZero(count), g.c64(0), shiftRight(top, unused));
    }
    LLVMValueRef insertBits(LLVMValueRef base, LLVMValueRef bits, LLVMValueRef offset, LLVMValueRef count) {
        LLVMValueRef ones = shiftLane(g, b, LLVMLShr, g.c64(~0ull), g.wide(LLVMBuildSub(b, g.c32(64), count, "")));
        LLVMValueRef mask = shiftLane(g, b, LLVMShl, ones, g.wide(offset)), moved = shiftLane(g, b, LLVMShl, bits, g.wide(offset));
        LLVMValueRef merged = LLVMBuildOr(b, LLVMBuildAnd(b, base, LLVMBuildNot(b, mask, ""), ""), LLVMBuildAnd(b, moved, mask, ""), "");
        return select(isZero(count), base, merged);
    }
    // NVIDIA's own minimum and maximum, as in the library's min and max: the other value for a NaN; half through float
    LLVMValueRef floatPick(bool larger, LLVMValueRef x, LLVMValueRef y) {
        LLVMTypeRef f32 = LLVMFloatTypeInContext(g.context), params[2] = {f32, f32};
        LLVMValueRef args[2] = {x, y};
        return g.call(g.intrinsic(larger ? "llvm.nvvm.fmax.f" : "llvm.nvvm.fmin.f", f32, params, 2), args, 2);
    }
    LLVMValueRef floatPick3(IntrinsicKind kind, LLVMTypeRef type, LLVMValueRef *a) {
        const bool isHalf = LLVMGetTypeKind(type) == LLVMHalfTypeKind;
        LLVMValueRef x[3], result;
        for (int i = 0; i < 3; i++) x[i] = isHalf ? LLVMBuildFPExt(b, a[i], LLVMFloatTypeInContext(g.context), "") : a[i];
        if (kind == kFloatMedian3) result = floatPick(true, floatPick(false, x[0], x[1]), floatPick(false, floatPick(true, x[0], x[1]), x[2]));
        else result = floatPick(kind == kFloatMax3, x[0], floatPick(kind == kFloatMax3, x[1], x[2]));
        return isHalf ? LLVMBuildFPTrunc(b, result, type, "") : result;
    }
    // half goes through float, which holds every integer half has; NaN becomes 0
    LLVMValueRef convert(const MissingIntrinsic &m, LLVMValueRef v) {
        LLVMTypeRef f32 = LLVMFloatTypeInContext(g.context);
        if (LLVMGetTypeKind(m.lane) == LLVMHalfTypeKind) {
            LLVMValueRef convert = g.intrinsic(m.fromSigned ? "llvm.nvvm.cvt.f.f32.s.i64.rte" : "llvm.nvvm.cvt.f.f32.u.i64.rte", f32, &g.i64, 1);
            return LLVMBuildFPTrunc(b, g.call(convert, &v, 1), m.lane, "");
        }
        if (LLVMGetTypeKind(m.fromLane) == LLVMHalfTypeKind) {
            LLVMValueRef convert = g.intrinsic(m.isSigned ? "llvm.nvvm.cvt.s.i64.f.f32.rtz" : "llvm.nvvm.cvt.u.i64.f.f32.rtz", g.i64, &f32, 1);
            LLVMValueRef magnitude = LLVMBuildAnd(b, LLVMBuildBitCast(b, v, g.i16, ""), LLVMConstInt(g.i16, 0x7fff, 0), "");
            LLVMValueRef isNaN = LLVMBuildICmp(b, LLVMIntUGT, magnitude, LLVMConstInt(g.i16, 0x7c00, 0), ""), x = LLVMBuildFPExt(b, v, f32, "");
            return select(isNaN, g.c64(0), g.call(convert, &x, 1));
        }
        if (isInt(m.lane, 1)) return LLVMBuildICmp(b, LLVMIntNE, v, g.c64(0), "");
        if (isInt(m.fromLane, 1)) return g.bool64(b, v);
        if (m.lane == m.fromLane) return v;
        if (isInt(m.fromLane, 64)) return LLVMBuildTrunc(b, v, m.lane, "");
        return m.fromSigned ? LLVMBuildSExt(b, v, m.lane, "") : LLVMBuildZExt(b, v, m.lane, "");
    }
    LLVMValueRef build(const MissingIntrinsic &m, LLVMValueRef *a) {
        switch (m.kind) {
            case kMin: return min(a[0], a[1]);
            case kMax: return max(a[0], a[1]);
            case kMin3: return min(a[0], min(a[1], a[2]));
            case kMax3: return max(a[0], max(a[1], a[2]));
            case kMedian3: return max(min(a[0], a[1]), min(max(a[0], a[1]), a[2]));
            case kClamp: return min(max(a[0], a[1]), a[2]);
            case kAbs: return isSigned ? select(isNegative(a[0]), LLVMBuildSub(b, g.c64(0), a[0], ""), a[0]) : a[0];
            case kAbsDiff: return select(isLess(a[0], a[1]), LLVMBuildSub(b, a[1], a[0], ""), LLVMBuildSub(b, a[0], a[1], ""));
            case kAddSat: return addSaturated(a[0], a[1]);
            case kSubSat: return subtractSaturated(a[0], a[1]);
            case kMadSat: return multiplyAddSaturated(a[0], a[1], a[2]);
            case kHadd: return LLVMBuildAdd(b, LLVMBuildAnd(b, a[0], a[1], ""), halfOf(LLVMBuildXor(b, a[0], a[1], "")), "");
            case kRhadd: return LLVMBuildSub(b, LLVMBuildOr(b, a[0], a[1], ""), halfOf(LLVMBuildXor(b, a[0], a[1], "")), "");
            case kMulHi: return g.mulHi(a[0], a[1], isSigned);
            case kMadHi: return LLVMBuildAdd(b, g.mulHi(a[0], a[1], isSigned), a[2], "");
            case kRotate: return rotate(a[0], a[1]);
            case kPopcount: return g.wide(LLVMBuildAdd(b, g.count32("ctpop", g.lo(a[0])), g.count32("ctpop", g.hi(a[0])), ""));
            case kClz: {  // the high half's count, or 32 + the low half's when the high half is 0
                LLVMValueRef high = g.hi(a[0]), low = LLVMBuildAdd(b, g.count32("ctlz", g.lo(a[0])), g.c32(32), "");
                return g.wide(select(isZero(high), low, g.count32("ctlz", high)));
            }
            case kCtz: {  // the low half's count, or 32 + the high half's when the low half is 0
                LLVMValueRef low = g.lo(a[0]), high = LLVMBuildAdd(b, g.count32("cttz", g.hi(a[0])), g.c32(32), "");
                return g.wide(select(isZero(low), high, g.count32("cttz", low)));
            }
            case kReverse: {  // each half reversed by the plugin's own llvm.nvvm.reverse_bits, and the halves swapped
                LLVMValueRef reverse = g.intrinsic("llvm.nvvm.reverse_bits", g.i32, &g.i32, 1), low = g.lo(a[0]), high = g.hi(a[0]);
                return halves(g.call(reverse, &high, 1), g.call(reverse, &low, 1));
            }
            case kExtractBits: return extractBits(a[0], a[1], a[2]);
            case kInsertBits: return insertBits(a[0], a[1], a[2], a[3]);
            case kFloatMin3: case kFloatMax3: case kFloatMedian3: return floatPick3(m.kind, m.lane, a);
            case kConvert: return convert(m, a[0]);
            case kQuadXor: break;
        }
        return nullptr;
    }
};

// quad_shuffle_xor: the SIMD-group shuffle within the quad, with lane mask & 3
static LLVMValueRef quadShuffleXor(Gen &g, LLVMValueRef f, const char *name) {
    char simd[128];
    snprintf(simd, sizeof simd, "air.simd_shuffle_xor.%s", name + strlen("air.quad_shuffle_xor."));
    LLVMValueRef shuffle = LLVMGetNamedFunction(g.module, simd);
    if (!shuffle) shuffle = LLVMAddFunction(g.module, simd, LLVMGetElementType(LLVMTypeOf(f)));
    LLVMValueRef args[2] = {LLVMGetParam(f, 0), LLVMBuildAnd(g.b, LLVMGetParam(f, 1), LLVMConstInt(g.i16, 3, 0), "")};
    return g.call(shuffle, args, 2);
}

// Builds a body for the bare declaration f if its name and type are one this file provides; true if it did. The body
// goes into an internal always-inline helper (nvair.impl.<name>) and the calls are pointed at it: the plugin keeps its
// declaration (it deletes the declarations it collected after the run), and the always-inliner deletes the helper.
static bool define(Gen &g, LLVMValueRef f, const char *name) {
    MissingIntrinsic m;
    if (!isMissing(g, f, name, m)) return false;
    char helperName[160];
    snprintf(helperName, sizeof helperName, "nvair.impl.%s", name);
    LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(f));
    LLVMValueRef helper = LLVMAddFunction(g.module, helperName, type), result;
    LLVMPositionBuilderAtEnd(g.b, LLVMAppendBasicBlockInContext(g.context, helper, "entry"));
    if (m.kind == kQuadXor) result = quadShuffleXor(g, helper, name);
    else {
        LaneBuilder builder = {g, g.b, m.isSigned};
        result = LLVMGetUndef(LLVMGetReturnType(type));
        for (unsigned lane = 0; lane < (m.lanes ? m.lanes : 1); lane++) {
            LLVMValueRef a[4];
            for (unsigned i = 0; i < LLVMCountParams(helper); i++) {
                a[i] = LLVMGetParam(helper, i);
                if (LLVMGetTypeKind(LLVMTypeOf(a[i])) == LLVMVectorTypeKind) a[i] = LLVMBuildExtractElement(g.b, a[i], g.c32(lane), "");
            }
            LLVMValueRef value = builder.build(m, a);
            result = m.lanes ? LLVMBuildInsertElement(g.b, result, value, g.c32(lane), "") : value;
        }
    }
    LLVMBuildRet(g.b, result);
    LLVMSetLinkage(helper, LLVMInternalLinkage);
    static const unsigned alwaysInline = LLVMGetEnumAttributeKindForName("alwaysinline", 12),
                          noInline = LLVMGetEnumAttributeKindForName("noinline", 8);
    LLVMRemoveEnumAttributeAtIndex(helper, LLVMAttributeFunctionIndex, noInline);
    LLVMAddAttributeAtIndex(helper, LLVMAttributeFunctionIndex, LLVMCreateEnumAttribute(g.context, alwaysInline, 0));
    LLVMReplaceAllUsesWith(f, helper);  // the declaration stays, unused
    return true;
}

static Gen makeGen(LLVMModuleRef module) {
    Gen g;
    g.module = module;
    g.context = LLVMGetModuleContext(module);
    g.i1 = LLVMInt1TypeInContext(g.context), g.i16 = LLVMInt16TypeInContext(g.context);
    g.i32 = LLVMInt32TypeInContext(g.context), g.i64 = LLVMInt64TypeInContext(g.context);
    g.b = nullptr;
    return g;
}

static unsigned defineMissingIntrinsics(Gen &g) {
    unsigned defined = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(g.module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (strncmp(name, "air.", 4) || !LLVMIsDeclaration(f) || !LLVMGetFirstUse(f)) continue;
        if (!g.b) g.b = LLVMCreateBuilderInContext(g.context);
        if (define(g, f, name)) {
            defined++;
            if (logging()) fprintf(stderr, "[nvair] defined %s\n", name);
        }
    }
    if (g.b) LLVMDisposeBuilder(g.b), g.b = nullptr;
    return defined;
}

// ---- MSL 3.2's coherent accesses and fences --------------------------------------------------------------------------
// Common/CoherentAccesses.h, with Kepler's memory barriers as the fences. Left bare, a kernel with one ran and wrote nothing,
// and an integer texture read without its sign crashed the plugin. The plugin starts by cloning the module, then links the
// library functions it finds a use of, or none at all: so this runs just before the clone. NVAIR_COHERENT_FIX. (n56, s09, s80)
static void emitMemoryBarrier(LLVMModuleRef module, LLVMBuilderRef builder, LLVMValueRef, LLVMValueRef scope) {
    bool withinThreadgroup = LLVMIsAConstantInt(scope) && !coherent::isConstant(scope, coherent::ThreadScopeDevice);
    const char *name = withinThreadgroup ? "llvm.nvvm.membar.cta" : "llvm.nvvm.membar.gl";
    LLVMValueRef barrier = LLVMGetNamedFunction(module, name);
    if (!barrier) barrier = LLVMAddFunction(module, name, LLVMFunctionType(LLVMVoidTypeInContext(LLVMGetModuleContext(module)), nullptr, 0, 0));
    LLVMBuildCall(builder, barrier, nullptr, 0, "");
}

// ---- LLVM's own functions of numbers ---------------------------------------------------------------------------------
// macOS's front end turns x < 0 ? -x : x and x > 0 ? x : -x into llvm.fabs with fast math, the default, and leaves the likes of
// __builtin_sqrtf as they are. The plugin knows none of these and refused the whole shader ("Unhandled atom in intrinsic:
// llvm.fabs.f32"). Metal's own functions take their place, before the clone for the same reason as above. fabs gets the fast
// one, which float has: it is only made with fast math. NVAIR_LLVM_MATH. (i163, n125)
static unsigned callMetalsMath(LLVMModuleRef module) {
    static const struct { const char *name, *metals; } kFunctions[] = {
        {"fabs", "fabs"}, {"sqrt", "sqrt"}, {"fma", "fma"}, {"floor", "floor"}, {"ceil", "ceil"}, {"trunc", "trunc"}, {"rint", "rint"},
        {"nearbyint", "rint"}, {"roundeven", "rint"}, {"round", "round"}, {"pow", "pow"}, {"exp", "exp"}, {"exp2", "exp2"}, {"log", "log"},
        {"log2", "log2"}, {"log10", "log10"}, {"sin", "sin"}, {"cos", "cos"},
    };
    unsigned replaced = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const std::string name = LLVMGetValueName(f);  // llvm.fabs.v4f32
        const size_t end = name.rfind('.');
        if (!startsWith(name.c_str(), "llvm.") || end < 6 || !LLVMGetFirstUse(f)) continue;
        const std::string function = name.substr(5, end - 5), type = name.substr(end);
        for (const auto &known : kFunctions) {
            if (function != known.name) continue;
            const bool isFast = function == "fabs" && type.find("f32") != std::string::npos;
            const std::string metals = std::string(isFast ? "air.fast_" : "air.") + known.metals + type;
            LLVMTypeRef functionType = LLVMGetElementType(LLVMTypeOf(f));
            LLVMValueRef replacement = LLVMGetNamedFunction(module, metals.c_str());
            if (!replacement) replacement = LLVMAddFunction(module, metals.c_str(), functionType);
            if (LLVMGetElementType(LLVMTypeOf(replacement)) != functionType) break;
            LLVMReplaceAllUsesWith(f, replacement);
            replaced++;
            break;
        }
    }
    return replaced;
}

// ---- 16-bit texture coordinates -------------------------------------------------------------------------------------
// read(ushort...) and write(..., ushort...) are functions of their own in AIR (.i16.). The plugin turns them into the 32-bit
// ones for every kind of texture but texture buffers and multisampled integer textures: with such a read the pipeline didn't
// build, and such a write did nothing. Done here for these two, before the clone, as the plugin links only library functions
// it finds a use of. NVAIR_SHORT_COORDINATES. (n87)
static unsigned widenShortCoordinates(LLVMModuleRef module) {
    static const struct { const char *name; size_t coordinates; } kFunctions[] = {  // how many arguments after the texture are coordinates
        {"air.read_texture_buffer_1d.", 1}, {"air.write_texture_buffer_1d.", 1}, {"air.read_texture_2d_ms.", 2},
    };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i16 = LLVMInt16TypeInContext(context), i32 = LLVMInt32TypeInContext(context);
    LLVMBuilderRef b = nullptr;
    unsigned widened = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const std::string name = LLVMGetValueName(f);
        if (!LLVMIsDeclaration(f) || !LLVMGetFirstUse(f)) continue;
        for (const auto &function : kFunctions) {
            const size_t length = strlen(function.name);
            if (name.compare(0, length, function.name) || name.compare(length, 4, "i16.")) continue;
            LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(f));
            std::vector<LLVMTypeRef> params(LLVMCountParamTypes(type));
            LLVMGetParamTypes(type, params.data());
            std::vector<bool> isShort(params.size());
            for (size_t i = 1; i < params.size() && i <= function.coordinates; i++) {
                const bool vector = LLVMGetTypeKind(params[i]) == LLVMVectorTypeKind;
                if (!(isShort[i] = (vector ? LLVMGetElementType(params[i]) : params[i]) == i16)) continue;
                params[i] = vector ? LLVMVectorType(i32, LLVMGetVectorSize(params[i])) : i32;
            }
            const std::string wideName = function.name + name.substr(length + 4);
            LLVMTypeRef wideType = LLVMFunctionType(LLVMGetReturnType(type), params.data(), (unsigned)params.size(), 0);
            LLVMValueRef wide = LLVMGetNamedFunction(module, wideName.c_str());
            if (!wide) wide = LLVMAddFunction(module, wideName.c_str(), wideType);
            if (LLVMGetElementType(LLVMTypeOf(wide)) != wideType) continue;
            if (!b) b = LLVMCreateBuilderInContext(context);
            for (LLVMValueRef call : callsTo(f, (int)params.size())) {
                LLVMPositionBuilderBefore(b, call);
                std::vector<LLVMValueRef> args(params.size());
                for (size_t i = 0; i < args.size(); i++) {
                    args[i] = LLVMGetOperand(call, (unsigned)i);
                    if (isShort[i]) args[i] = LLVMBuildZExt(b, args[i], params[i], "");
                }
                LLVMValueRef replacement = LLVMBuildCall(b, wide, args.data(), (unsigned)args.size(), "");
                if (LLVMGetFirstUse(call)) LLVMReplaceAllUsesWith(call, replacement);
                LLVMInstructionEraseFromParent(call);
                widened++;
            }
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return widened;
}

// Inlines the always_inline helpers made here (nvair.*), which the inliner then deletes. Nothing the plugin made is
// deleted: it collected its AIR declarations before this run and deletes them after it (LLVMDeleteFunction), so
// deleting one here left it a dangling pointer (a crash in the compiler service); the declarations stay, unused.
static void inlineBodies(LLVMModuleRef module) {
    LLVMPassManagerRef pm = LLVMCreatePassManager();
    LLVMAddAlwaysInlinerPass(pm);
    LLVMRunPassManager(pm, module);
    LLVMDisposePassManager(pm);
}

// ---- 64-bit instructions the plugin gets wrong ----------------------------------------------------------------------
// A 64-bit value is a register pair, and the plugin's zext/sext from i1, 64-bit division and remainder, and variable
// 64-bit shifts left the high half wrong: rebuilt from 32-bit operations (division as 64 straight-line steps; the 1-bit
// extensions through the opaque min, as a select folds back). NVAIR_I64_FIX, NVAIR_SHIFT_FIX (shifts). (i67, n06)
static void markInline(LLVMContextRef context, LLVMValueRef f) {
    static const unsigned alwaysInline = LLVMGetEnumAttributeKindForName("alwaysinline", 12);
    LLVMSetLinkage(f, LLVMInternalLinkage);
    LLVMAddAttributeAtIndex(f, LLVMAttributeFunctionIndex, LLVMCreateEnumAttribute(context, alwaysInline, 0));
}

// nvair.udiv64 / nvair.urem64: restoring division unrolled into 64 straight-line steps, the quotient collected in two
// 32-bit halves. A looped form miscompiled private-array accesses around it and the plugin widens bools to 64 bits
// wrong (n06). Division by 0 gives all ones (remainder: a).
static LLVMValueRef divisionHelper(Gen &g, bool remainder) {
    const char *name = remainder ? "nvair.urem64" : "nvair.udiv64";
    if (LLVMValueRef f = LLVMGetNamedFunction(g.module, name)) return f;
    LLVMTypeRef params[2] = {g.i64, g.i64};
    LLVMValueRef f = LLVMAddFunction(g.module, name, LLVMFunctionType(g.i64, params, 2, 0));
    LLVMValueRef a = LLVMGetParam(f, 0), d = LLVMGetParam(f, 1);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    LLVMPositionBuilderAtEnd(b, LLVMAppendBasicBlockInContext(g.context, f, "entry"));
    LLVMValueRef r = g.c64(0), halves[2] = {g.c32(0), g.c32(0)};  // the quotient's high and low 32 bits
    for (int i = 63; i >= 0; i--) {
        LLVMValueRef bit = i ? LLVMBuildAnd(b, LLVMBuildLShr(b, a, g.c64((unsigned)i), ""), g.c64(1), "") : LLVMBuildAnd(b, a, g.c64(1), "");
        LLVMValueRef r1 = LLVMBuildOr(b, LLVMBuildShl(b, r, g.c64(1), ""), bit, "");
        LLVMValueRef ge = LLVMBuildICmp(b, LLVMIntUGE, r1, d, "");
        r = LLVMBuildSelect(b, ge, LLVMBuildSub(b, r1, d, ""), r1, "");
        LLVMValueRef &half = halves[i >= 32 ? 0 : 1];
        half = LLVMBuildOr(b, LLVMBuildShl(b, half, g.c32(1), ""), LLVMBuildZExt(b, ge, g.i32, ""), "");
    }
    LLVMValueRef q = LLVMBuildOr(b, LLVMBuildShl(b, LLVMBuildZExt(b, halves[0], g.i64, ""), g.c64(32), ""), LLVMBuildZExt(b, halves[1], g.i64, ""), "");
    LLVMBuildRet(b, remainder ? r : q);
    LLVMDisposeBuilder(b);
    markInline(g.context, f);
    return f;
}

// Lanes of an integer type (1 for a scalar) if its elements are `width` bits, else 0.
static unsigned intLanes(LLVMTypeRef t, unsigned width) {
    if (LLVMGetTypeKind(t) == LLVMVectorTypeKind) return isInt(LLVMGetElementType(t), width) ? LLVMGetVectorSize(t) : 0;
    return isInt(t, width) ? 1 : 0;
}

// One lane of an i64 division or remainder (x, y: i64), through nvair.udiv64 / nvair.urem64.
static LLVMValueRef divideLane(Gen &g, LLVMBuilderRef b, int op, LLVMValueRef x, LLVMValueRef y) {
    bool isSigned = op == LLVMSDiv || op == LLVMSRem, remainder = op == LLVMURem || op == LLVMSRem;
    LLVMValueRef zero = g.c64(0), xNeg = nullptr, yNeg = nullptr;
    if (isSigned) {  // on the magnitudes; the quotient is negative if the signs differ, the remainder if x is
        xNeg = LLVMBuildICmp(b, LLVMIntSLT, x, zero, ""), yNeg = LLVMBuildICmp(b, LLVMIntSLT, y, zero, "");
        x = LLVMBuildSelect(b, xNeg, LLVMBuildNeg(b, x, ""), x, "");
        y = LLVMBuildSelect(b, yNeg, LLVMBuildNeg(b, y, ""), y, "");
    }
    LLVMValueRef args[2] = {x, y};
    LLVMValueRef result = LLVMBuildCall(b, divisionHelper(g, remainder), args, 2, "");
    if (isSigned) {
        LLVMValueRef negate = remainder ? xNeg : LLVMBuildICmp(b, LLVMIntNE, xNeg, yNeg, "");
        result = LLVMBuildSelect(b, negate, LLVMBuildNeg(b, result, ""), result, "");
    }
    return result;
}

// One lane of an i64 shift by a variable amount from 32-bit shifts of the halves, combined through masks, not selects
// (the optimizer turns selects into a widened i1, which Kepler gets wrong), the amount behind the opaque min. Every
// 32-bit amount is masked into 0-31, so nothing is poison. (n06)
static LLVMValueRef shiftLane(Gen &g, LLVMBuilderRef b, int op, LLVMValueRef x, LLVMValueRef amount) {
    LLVMValueRef s = g.opaqueMin(b, LLVMBuildAnd(b, LLVMBuildTrunc(b, amount, g.i32, ""), g.c32(63), ""), g.c32(63));
    LLVMValueRef s5 = LLVMBuildAnd(b, s, g.c32(31), ""), rest = LLVMBuildSub(b, g.c32(31), s5, "");
    LLVMValueRef m = LLVMBuildSub(b, g.c32(0), LLVMBuildXor(b, LLVMBuildLShr(b, s, g.c32(5), ""), g.c32(1), ""), ""), nm = LLVMBuildNot(b, m, "");
    LLVMValueRef lo = LLVMBuildTrunc(b, x, g.i32, ""), hi = LLVMBuildTrunc(b, LLVMBuildLShr(b, x, g.c64(32), ""), g.i32, ""), newLo, newHi;
    if (op == LLVMShl) {
        LLVMValueRef carry = LLVMBuildLShr(b, LLVMBuildLShr(b, lo, g.c32(1), ""), rest, "");  // lo >> (32 - s); 0 for s = 0
        LLVMValueRef loShifted = LLVMBuildShl(b, lo, s5, "");
        newLo = LLVMBuildAnd(b, loShifted, m, "");
        newHi = LLVMBuildOr(b, LLVMBuildAnd(b, LLVMBuildOr(b, LLVMBuildShl(b, hi, s5, ""), carry, ""), m, ""), LLVMBuildAnd(b, loShifted, nm, ""), "");
    } else {
        bool arithmetic = op == LLVMAShr;
        LLVMValueRef carry = LLVMBuildShl(b, LLVMBuildShl(b, hi, g.c32(1), ""), rest, "");  // hi << (32 - s); 0 for s = 0
        LLVMValueRef hiShifted = arithmetic ? LLVMBuildAShr(b, hi, s5, "") : LLVMBuildLShr(b, hi, s5, "");
        LLVMValueRef fill = arithmetic ? LLVMBuildAShr(b, hi, g.c32(31), "") : g.c32(0);
        newLo = LLVMBuildOr(b, LLVMBuildAnd(b, LLVMBuildOr(b, LLVMBuildLShr(b, lo, s5, ""), carry, ""), m, ""), LLVMBuildAnd(b, hiShifted, nm, ""), "");
        newHi = LLVMBuildOr(b, LLVMBuildAnd(b, hiShifted, m, ""), LLVMBuildAnd(b, fill, nm, ""), "");
    }
    return LLVMBuildOr(b, LLVMBuildShl(b, LLVMBuildZExt(b, newHi, g.i64, ""), g.c64(32), ""), LLVMBuildZExt(b, newLo, g.i64, ""), "");
}

static unsigned fixWideInstructions(LLVMModuleRef module, Gen &g) {
    unsigned fixed = 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (LLVMIsDeclaration(f) || !strncmp(LLVMGetValueName(f), "nvair.", 6)) continue;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb)) {
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb), next; inst; inst = next) {
                next = LLVMGetNextInstruction(inst);
                int op = LLVMGetInstructionOpcode(inst);
                LLVMTypeRef type = LLVMTypeOf(inst);
                unsigned lanes = intLanes(type, 64);
                bool widen = (op == LLVMZExt || op == LLVMSExt) && lanes && intLanes(LLVMTypeOf(LLVMGetOperand(inst, 0)), 1) == lanes;
                bool divide = (op == LLVMUDiv || op == LLVMURem || op == LLVMSDiv || op == LLVMSRem) && lanes;
                static const bool shiftFix = !disabled("NVAIR_SHIFT_FIX");
                bool shift = shiftFix && (op == LLVMShl || op == LLVMLShr || op == LLVMAShr) && lanes && !LLVMIsAConstantInt(LLVMGetOperand(inst, 1)) &&
                             !(LLVMGetTypeKind(type) == LLVMVectorTypeKind && LLVMIsAConstant(LLVMGetOperand(inst, 1)));
                if (!widen && !divide && !shift) continue;
                LLVMPositionBuilderBefore(b, inst);
                bool vector = LLVMGetTypeKind(type) == LLVMVectorTypeKind;
                LLVMValueRef replacement = vector ? LLVMGetUndef(type) : nullptr;
                for (unsigned lane = 0; lane < lanes; lane++) {  // vectors one lane at a time
                    LLVMValueRef index = g.c32(lane);
                    auto operand = [&](unsigned i) {
                        LLVMValueRef v = LLVMGetOperand(inst, i);
                        return vector ? LLVMBuildExtractElement(b, v, index, "") : v;
                    };
                    LLVMValueRef value;
                    if (widen) {
                        value = g.bool64(b, operand(0));
                        if (op == LLVMSExt) value = LLVMBuildSub(b, g.c64(0), value, "");
                    } else if (shift) {
                        value = shiftLane(g, b, op, operand(0), operand(1));
                    } else {
                        value = divideLane(g, b, op, operand(0), operand(1));
                    }
                    replacement = vector ? LLVMBuildInsertElement(b, replacement, value, index, "") : value;
                }
                LLVMReplaceAllUsesWith(inst, replacement);
                LLVMInstructionEraseFromParent(inst);
                fixed++;
            }
        }
    }
    LLVMDisposeBuilder(b);
    return fixed;
}

// ---- constexpr samplers from newer front ends (IntelAdapter's fixSamplerStateWords) ---------------------------------
// Xcode 16.3+ libraries (AIR 2.7) store a constexpr sampler as [2 x i64] where the plugin reads one i64 and traps:
// rewritten to the one-word form (bit 63 set), as the Intel adapter does. NVAIR_SAMPLER_STATE_FIX. (i05)
extern "C" void mdNodeReplaceOperand(void *node, unsigned index, void *replacement) asm("__ZN4llvm6MDNode18replaceOperandWithEjPNS_8MetadataE");
extern "C" void *valueAsMetadata(LLVMValueRef value) asm("__ZN4llvm15ValueAsMetadata3getEPNS_5ValueE");


static unsigned fixSamplerStateWords(LLVMModuleRef module, Gen &g) {
    enum { kArrayKind = 11 };  // LLVMTypeKind
    std::vector<LLVMValueRef> states(LLVMGetNamedMetadataNumOperands(module, "air.sampler_states"));
    if (states.empty()) return 0;
    LLVMGetNamedMetadataOperands(module, "air.sampler_states", states.data());
    unsigned fixed = 0;
    for (LLVMValueRef state : states) {  // !{!"air.sampler_state", [2 x i64] addrspace(2)* @__air_sampler_state}
        std::vector<LLVMValueRef> parts = metadataOperands(state);
        void *node = metadataOf(state);
        if (parts.size() != 2 || !isString(parts[0], "air.sampler_state") || !node) continue;
        LLVMValueRef global = parts[1] ? LLVMIsAGlobalVariable(parts[1]) : nullptr;
        LLVMValueRef words = global ? LLVMGetInitializer(global) : nullptr;
        LLVMTypeRef type = words ? LLVMTypeOf(words) : nullptr;
        bool zero = words && LLVMIsAConstantAggregateZero(words);  // a state with every field 0 is a zeroinitializer
        if (!type || LLVMGetTypeKind(type) != kArrayKind || LLVMGetArrayLength(type) != 2 || LLVMGetElementType(type) != g.i64 ||
            !(zero || LLVMIsAConstantDataArray(words)))
            continue;
        unsigned long long first = zero ? 0 : LLVMConstIntGetZExtValue(LLVMGetElementAsConstant(words, 0));
        unsigned long long second = zero ? 0 : LLVMConstIntGetZExtValue(LLVMGetElementAsConstant(words, 1));
        if (second && logging()) fprintf(stderr, "[nvair] sampler state: second word 0x%llx not representable, dropped\n", second);
        std::string name = LLVMGetValueName(global);
        LLVMValueRef word = LLVMAddGlobalInAddressSpace(module, g.i64, (name + ".word").c_str(), LLVMGetPointerAddressSpace(LLVMTypeOf(global)));
        LLVMSetInitializer(word, LLVMConstInt(g.i64, first | 1ull << 63, 0));
        LLVMSetGlobalConstant(word, 1);
        LLVMSetLinkage(word, LLVMGetLinkage(global));
        LLVMSetAlignment(word, 8);
        mdNodeReplaceOperand(node, 1, valueAsMetadata(word));
        LLVMReplaceAllUsesWith(global, LLVMConstBitCast(word, LLVMTypeOf(global)));
        LLVMSetValueName(global, "nvair.unused_sampler_state");  // kept, unused, as everything the plugin made
        LLVMSetValueName(word, name.c_str());
        fixed++;
    }
    return fixed;
}

// ---- 64-bit lane numbers --------------------------------------------------------------------------------------------
// The back end takes the wrong lane when a vector's lane is picked or set by a long or ulong only known at run time: such
// numbers become 32-bit ones. NVAIR_LANE_NUMBER_FIX. (n93, a43)
static unsigned narrowLaneNumbers(LLVMModuleRef module, Gen &g) {
    std::vector<std::pair<LLVMValueRef, unsigned>> found;  // the instruction and which operand the number is
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                const unsigned place = LLVMIsAExtractElementInst(inst) ? 1 : LLVMIsAInsertElementInst(inst) ? 2 : 0;
                LLVMValueRef number = place ? LLVMGetOperand(inst, place) : nullptr;
                if (number && LLVMTypeOf(number) == g.i64 && !LLVMIsAConstantInt(number)) found.push_back({inst, place});
            }
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (auto &use : found) {
        LLVMPositionBuilderBefore(b, use.first);
        LLVMSetOperand(use.first, use.second, LLVMBuildTrunc(b, LLVMGetOperand(use.first, use.second), g.i32, ""));
    }
    LLVMDisposeBuilder(b);
    return (unsigned)found.size();
}

// ---- threadgroup bools (IntelAdapter's widenThreadgroupBools) -------------------------------------------------------
// A value stored to an i1 threadgroup global and read back never arrived on Kepler: such globals become volatile i8
// (the i1 one stays, unused and renamed: the plugin keeps pointers into the module). NVAIR_THREADGROUP_BOOL_FIX. (a10)
static unsigned widenThreadgroupBools(LLVMModuleRef module, Gen &g) {
    LLVMTypeRef i8 = LLVMInt8TypeInContext(g.context);
    std::vector<LLVMValueRef> globals;
    for (LLVMValueRef v = LLVMGetFirstGlobal(module); v; v = LLVMGetNextGlobal(v))
        if (LLVMGetPointerAddressSpace(LLVMTypeOf(v)) == 3 && LLVMGetElementType(LLVMTypeOf(v)) == g.i1 && LLVMGetFirstUse(v)) globals.push_back(v);
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef v : globals) {
        std::vector<LLVMValueRef> users;
        bool plain = true;  // only loads from it and stores to it
        for (LLVMUseRef u = LLVMGetFirstUse(v); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            if (LLVMIsALoadInst(user) || (LLVMIsAStoreInst(user) && LLVMGetOperand(user, 1) == v && LLVMGetOperand(user, 0) != v)) users.push_back(user);
            else plain = false;
        }
        if (!plain) continue;
        std::string name = LLVMGetValueName(v);
        LLVMValueRef wide = LLVMAddGlobalInAddressSpace(module, i8, (name + ".i8").c_str(), 3);
        LLVMValueRef init = LLVMGetInitializer(v);
        LLVMSetInitializer(wide, init && LLVMIsAConstantInt(init) ? LLVMConstInt(i8, LLVMConstIntGetZExtValue(init), 0) : LLVMGetUndef(i8));
        LLVMSetLinkage(wide, LLVMGetLinkage(v));
        LLVMSetAlignment(wide, 1);
        if (!b) b = LLVMCreateBuilderInContext(g.context);
        for (LLVMValueRef user : users) {
            LLVMPositionBuilderBefore(b, user);
            if (LLVMIsALoadInst(user)) {
                LLVMValueRef load = LLVMBuildLoad(b, wide, "");
                LLVMSetVolatile(load, 1);
                LLVMReplaceAllUsesWith(user, LLVMBuildICmp(b, LLVMIntNE, load, LLVMConstInt(i8, 0, 0), ""));
            } else {
                LLVMSetVolatile(LLVMBuildStore(b, LLVMBuildZExt(b, LLVMGetOperand(user, 0), i8, ""), wide), 1);
            }
            LLVMInstructionEraseFromParent(user);
        }
        LLVMSetValueName(v, (name + ".unused").c_str());
        LLVMSetValueName(wide, name.c_str());
        fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- texture-array layers below 0 -----------------------------------------------------------------------------------
// Kepler takes an array sample's or gather's i32 layer as unsigned, so a negative layer read the last layer or cube,
// where WebGPU clamps to 0 (Safari passes WGSL's layer unclamped): the layer argument of
// llvm.nvvm.{sample,gather}*.array* becomes select(layer < 0, 0, layer). Only in Safari's WebGPU shaders, known by their
// argument buffers' names: Metal's own layers are unsigned, and one of 2^31 or more is the last. NVAIR_ARRAY_LAYER_CLAMP. (n52, a09)
static unsigned clampArrayLayers(LLVMModuleRef module, Gen &g) {
    bool webGPU = false;
    for (const char *list : {"air.kernel", "air.fragment", "air.vertex"})
        for (EntryPoint &entry : entryPoints(module, list))
            for (LLVMValueRef arg : entry.args) webGPU = webGPU || argumentNamed(metadataOperands(arg), "__ArgumentBuffer_");
    if (!webGPU) return 0;
    enum { kLayerArg = 3 };  // (texture, sampler, coordinate, layer, ...)
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (!(startsWith(name, "llvm.nvvm.sample.") || startsWith(name, "llvm.nvvm.gather.")) || !strstr(name, ".array")) continue;
        for (LLVMValueRef call : callsTo(f)) {
            if (LLVMGetNumArgOperands(call) <= kLayerArg) continue;
            LLVMValueRef layer = LLVMGetOperand(call, kLayerArg);
            if (!isInt(LLVMTypeOf(layer), 32)) continue;
            if (LLVMIsAConstantInt(layer)) {
                if ((int)LLVMConstIntGetZExtValue(layer) < 0) { LLVMSetOperand(call, kLayerArg, g.c32(0)); fixed++; }
                continue;
            }
            if (LLVMIsAInstruction(layer) && startsWith(LLVMGetValueName(layer), "nvair.layer")) continue;  // an earlier run's
            if (!b) b = LLVMCreateBuilderInContext(g.context);
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef negative = LLVMBuildICmp(b, LLVMIntSLT, layer, g.c32(0), "");
            LLVMSetOperand(call, kLayerArg, LLVMBuildSelect(b, negative, g.c32(0), layer, "nvair.layer"));
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- sample bias outside [-16, 15.99] -------------------------------------------------------------------------------
// Kepler's sampler applies a bias above 15.99 in full, where WGSL and Metal clamp it to [-16, 15.99], and Safari passes
// WGSL's bias unclamped: the bias, the last argument of each llvm.nvvm.sample*.bias* call, is clamped first.
// NVAIR_BIAS_CLAMP. (n53)
static unsigned clampSampleBias(LLVMModuleRef module, Gen &g) {
    const double kMinBias = -16.0, kMaxBias = 15.99;
    LLVMTypeRef f32 = LLVMFloatTypeInContext(g.context);
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (!startsWith(name, "llvm.nvvm.sample.") || !strstr(name, ".bias")) continue;
        for (LLVMValueRef call : callsTo(f)) {
            int args = LLVMGetNumArgOperands(call);
            LLVMValueRef bias = args > 0 ? LLVMGetOperand(call, args - 1) : nullptr;
            if (!bias || LLVMTypeOf(bias) != f32) continue;
            if (LLVMIsAConstantFP(bias)) {
                int lossy = 0;
                double value = LLVMConstRealGetDouble(bias, &lossy);
                if (value >= kMinBias && value <= (double)(float)kMaxBias) continue;
                LLVMSetOperand(call, args - 1, LLVMConstReal(f32, value < kMinBias ? kMinBias : kMaxBias));
                fixed++;
                continue;
            }
            if (LLVMIsAInstruction(bias) && startsWith(LLVMGetValueName(bias), "nvair.bias")) continue;  // an earlier run's
            if (!b) b = LLVMCreateBuilderInContext(g.context);
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef lo = LLVMConstReal(f32, kMinBias), hi = LLVMConstReal(f32, kMaxBias);
            LLVMValueRef raised = LLVMBuildSelect(b, LLVMBuildFCmp(b, kOrderedLess, bias, lo, ""), lo, bias, "");
            LLVMSetOperand(call, args - 1, LLVMBuildSelect(b, LLVMBuildFCmp(b, kOrderedGreater, raised, hi, ""), hi, raised, "nvair.bias"));
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- fast pow of a negative base ------------------------------------------------------------------------------------
// The plugin's fast pow and powr (air.fast_pow / air.fast_powr: Metal's pow / powr under fast math, the default, which
// MoltenVK and most apps use; SPIRV-Cross writes GLSL's pow as powr) are exp2(y * log2(x)), NaN for every x < 0, where
// other Macs' GPUs give |x|^y (Intel's: never NaN, for any exponent): RetroArch's bicubic shaders, whose weights are
// pow(x, 2.0) of negative distances, drew black, as did yee64, and gamma curves (pow(c, 2.2)) of values a filter took
// slightly below 0 gave NaN pixels. Each fast pow / powr call takes |x|, as Intel's does (MSL leaves x < 0 undefined
// there); precise pow and powr keep their own handling.
// NVAIR_POW_SIGN_FIX. (n55)
static unsigned fixNegativePowBases(LLVMModuleRef module, Gen &g) {
    LLVMTypeRef f32 = LLVMFloatTypeInContext(g.context);
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if ((!startsWith(name, "air.fast_pow.") && !startsWith(name, "air.fast_powr.")) || !strstr(name, "f32")) continue;  // .f32, .v2f32, ...
        for (LLVMValueRef call : callsTo(f)) {
            if (LLVMGetNumArgOperands(call) != 2) continue;
            LLVMValueRef x = LLVMGetOperand(call, 0);
            if (LLVMIsAInstruction(x) && startsWith(LLVMGetValueName(x), "nvair.pow")) continue;  // an earlier run's
            LLVMTypeRef type = LLVMTypeOf(x);
            bool vector = LLVMGetTypeKind(type) == LLVMVectorTypeKind;
            unsigned lanes = vector ? LLVMGetVectorSize(type) : 1;
            if ((vector ? LLVMGetElementType(type) : type) != f32 || lanes > 16) continue;
            LLVMValueRef magnitude[16];
            for (unsigned k = 0; k < lanes; k++) magnitude[k] = g.c32(0x7fffffff);
            LLVMTypeRef bits = vector ? LLVMVectorType(g.i32, lanes) : g.i32;
            if (!b) b = LLVMCreateBuilderInContext(g.context);
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef cleared = LLVMBuildAnd(b, LLVMBuildBitCast(b, x, bits, ""), vector ? LLVMConstVector(magnitude, lanes) : magnitude[0], "");
            LLVMSetOperand(call, 0, LLVMBuildBitCast(b, cleared, type, "nvair.pow.abs"));  // the sign bit cleared: |x|
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- cube reads at a level ------------------------------------------------------------------------------------------
// read() of a cube (array) at a level above 0 read level 0: the plugin's body samples along the texel's direction from
// level 0's size with a built-in sampler without mip filter and with LOD clamp 0. Each such body gets the level's size
// and a nearest-mip sampler with the largest LOD clamp (bodies fixed in an earlier run are skipped).
// NVAIR_CUBE_READ_LEVEL. (n14)
enum { kOpIntToPtr = 40 };  // LLVM-C's LLVMIntToPtr
static unsigned fixCubeReadLevels(LLVMModuleRef module, Gen &g) {
    static const struct { const char *prefix; unsigned level; } kForms[] = {  // the level's parameter
        {"air.read_texture_cube.", 3}, {"air.read_texture_cube_array.", 4}, {"air.read_depth_cube.", 4}, {"air.read_depth_cube_array.", 5},
    };
    const unsigned long long kPluginSampler = 0x8000000000002049ull, kLevelSampler = 0x807bff0000082049ull;
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        int form = -1;
        for (unsigned i = 0; i < sizeof kForms / sizeof *kForms && form < 0; i++)
            if (!strncmp(name, kForms[i].prefix, strlen(kForms[i].prefix))) form = (int)i;
        if (form < 0 || LLVMIsDeclaration(f) || LLVMCountParams(f) <= kForms[form].level) continue;
        LLVMValueRef level = LLVMGetParam(f, kForms[form].level);
        if (!isInt(LLVMTypeOf(level), 32)) continue;
        std::vector<LLVMValueRef> sizes, samples;
        bool other = false, done = false;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (!LLVMIsACallInst(inst)) continue;
                LLVMValueRef callee = LLVMGetCalledValue(inst);
                const char *c = callee ? LLVMGetValueName(callee) : "";
                if (startsWith(c, "llvm.nvvm.txq.width.cube") || startsWith(c, "llvm.nvvm.txq.height.cube")) {
                    LLVMValueRef at = LLVMGetNumArgOperands(inst) == 2 ? LLVMGetOperand(inst, 1) : nullptr;
                    if (at == level) done = true;  // given the level in an earlier run
                    else if (at && LLVMIsAConstantInt(at) && !LLVMConstIntGetZExtValue(at)) sizes.push_back(inst);
                    else other = true;
                } else if (startsWith(c, "llvm.nvvm.sample.tex.cube") && strstr(c, ".lod.")) {
                    LLVMValueRef s = LLVMGetNumArgOperands(inst) >= 2 ? LLVMGetOperand(inst, 1) : nullptr;
                    bool plugin = s && LLVMIsAConstantExpr(s) && LLVMGetConstOpcode(s) == kOpIntToPtr &&
                                  LLVMIsAConstantInt(LLVMGetOperand(s, 0)) && LLVMConstIntGetZExtValue(LLVMGetOperand(s, 0)) == kPluginSampler;
                    if (plugin) samples.push_back(inst);
                    else if (!(s && LLVMIsAConstantExpr(s) && LLVMGetConstOpcode(s) == kOpIntToPtr && LLVMIsAConstantInt(LLVMGetOperand(s, 0)) &&
                               LLVMConstIntGetZExtValue(LLVMGetOperand(s, 0)) == kLevelSampler)) other = true;
                }
            }
        if (done) continue;
        if (other || sizes.size() != 2 || samples.size() != 1) {
            if (logging()) fprintf(stderr, "[nvair] %s: not the expected cube read, left alone\n", name);
            continue;
        }
        for (LLVMValueRef q : sizes) LLVMSetOperand(q, 1, level);
        LLVMValueRef old = LLVMGetOperand(samples[0], 1);
        LLVMSetOperand(samples[0], 1, LLVMConstIntToPtr(g.c64(kLevelSampler), LLVMTypeOf(old)));
        fixed++;
    }
    return fixed;
}

// ---- faces of cubes that are read and written -----------------------------------------------------------------------
// read() of a read_write cube gave face 0's texel for every face: the plugin's body loads (x, y, face, layer 0) from the
// 2D array the cube is to the GPU, which ignores the third coordinate. The face becomes the layer, as in the body for cube
// arrays. NVAIR_CUBE_READ_FACE. (n88)
static unsigned fixCubeReadFaces(LLVMModuleRef module, Gen &g) {
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!startsWith(LLVMGetValueName(f), "air.read_texture_cube.") || LLVMIsDeclaration(f) || LLVMCountParams(f) < 3) continue;
        LLVMValueRef load = LLVMGetNamedFunction(module, "llvm.nvvm.surface.load.i32"), face = LLVMGetParam(f, 2);
        if (!load) break;
        for (LLVMValueRef call : callsTo(load, 6)) {
            LLVMValueRef layer = LLVMGetOperand(call, 5);
            if (LLVMGetOperand(call, 4) != face || !LLVMIsAConstantInt(layer) || LLVMConstIntGetZExtValue(layer)) continue;
            LLVMSetOperand(call, 4, g.c32(0));
            LLVMSetOperand(call, 5, face);
            fixed++;
        }
    }
    return fixed;
}

// ---- compare-exchange on threadgroup memory -------------------------------------------------------------------------
// A failed threadgroup compare-exchange left *expected unchanged: the plugin's local cmpxchg body lacks the store of
// the found value that its global one makes (and marks the pointer readonly). The store is added. NVAIR_LOCAL_CMPXCHG.
// (n18)
enum { kOpBr = 2, kOpStore = 28 };  // LLVM-C's LLVMBr, LLVMStore

static unsigned fixLocalCompareExchange(LLVMModuleRef module, Gen &g) {
    static const unsigned readOnly = LLVMGetEnumAttributeKindForName("readonly", 8);
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!startsWith(LLVMGetValueName(f), "air.atomic.local.cmpxchg.") || LLVMIsDeclaration(f) || LLVMCountParams(f) < 3) continue;
        LLVMValueRef expected = LLVMGetParam(f, 1);
        LLVMValueRef cas = nullptr, loaded = nullptr;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb && !cas; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst && !cas; inst = LLVMGetNextInstruction(inst)) {
                if (!LLVMIsACallInst(inst)) continue;
                LLVMValueRef callee = LLVMGetCalledValue(inst);
                if (!callee || !startsWith(LLVMGetValueName(callee), "llvm.nvvm.atomic.cas.") || LLVMGetNumArgOperands(inst) < 3) continue;
                LLVMValueRef cmp = LLVMGetOperand(inst, 1);
                if (LLVMIsALoadInst(cmp) && LLVMGetOperand(cmp, 0) == expected) cas = inst, loaded = cmp;
            }
        if (!cas) continue;
        // the conditional branch on (cas == loaded); its false successor is where the exchange failed
        LLVMBasicBlockRef failure = nullptr;
        for (LLVMUseRef u = LLVMGetFirstUse(cas); u && !failure; u = LLVMGetNextUse(u)) {
            LLVMValueRef icmp = LLVMIsAICmpInst(LLVMGetUser(u));
            if (!icmp || (LLVMGetOperand(icmp, 0) != loaded && LLVMGetOperand(icmp, 1) != loaded)) continue;
            for (LLVMUseRef v = LLVMGetFirstUse(icmp); v && !failure; v = LLVMGetNextUse(v)) {
                LLVMValueRef br = LLVMGetUser(v);
                if (LLVMGetInstructionOpcode(br) == kOpBr && LLVMGetNumOperands(br) == 3) failure = LLVMGetSuccessor(br, 1);
            }
        }
        if (!failure) continue;
        LLVMValueRef first = LLVMGetFirstInstruction(failure);
        if (first && LLVMGetInstructionOpcode(first) == kOpStore && LLVMGetOperand(first, 0) == cas && LLVMGetOperand(first, 1) == expected)
            continue;  // given the store in an earlier run
        if (!b) b = LLVMCreateBuilderInContext(g.context);
        LLVMPositionBuilderBefore(b, first);
        LLVMBuildStore(b, cas, expected);
        LLVMRemoveEnumAttributeAtIndex(f, 2, readOnly);  // parameter 1
        fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- atomics whose operand comes out of a divergent branch ----------------------------------------------------------
// The back end merges an atomic whose operand it takes for warp-uniform into one atomic for the warp, and takes a phi
// of uniform values for uniform even at the join of a per-lane branch: such operands go through a volatile private
// slot. NVAIR_ATOMIC_JOIN_FIX. (n25)
static bool reachesPhi(LLVMValueRef v, int depth) {
    if (!v || !LLVMIsAInstruction(v)) return false;
    if (LLVMIsAPHINode(v)) return true;
    if (depth == 0 || !(LLVMIsABinaryOperator(v) || LLVMIsACastInst(v) || LLVMIsASelectInst(v))) return false;
    for (unsigned i = 0, n = (unsigned)LLVMGetNumOperands(v); i < n; i++)
        if (reachesPhi(LLVMGetOperand(v, i), depth - 1)) return true;
    return false;
}
static unsigned fixAtomicJoinOperands(LLVMModuleRef module, Gen &g) {
    static const char *const kOps[] = {"add.", "sub.", "min.", "max.", "and.", "or.", "xor.", "xchg."};
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (LLVMIsDeclaration(f) || startsWith(LLVMGetValueName(f), "air.")) continue;  // call sites, not the library's bodies
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (!LLVMIsACallInst(inst) || LLVMGetNumArgOperands(inst) < 2) continue;
                LLVMValueRef callee = LLVMGetCalledValue(inst);
                const char *name = callee ? LLVMGetValueName(callee) : "";
                const char *op = startsWith(name, "air.atomic.local.") ? name + 17 : startsWith(name, "air.atomic.global.") ? name + 18 : nullptr;
                bool rmw = false;
                for (const char *k : kOps) rmw |= op && startsWith(op, k);
                if (!rmw) continue;
                LLVMValueRef v = LLVMGetOperand(inst, 1);
                if ((LLVMIsALoadInst(v) && LLVMGetVolatile(v)) || !reachesPhi(v, 6)) continue;  // already through a slot, or no join
                if (!b) b = LLVMCreateBuilderInContext(g.context);
                LLVMPositionBuilderBefore(b, LLVMGetFirstInstruction(LLVMGetEntryBasicBlock(f)));
                LLVMValueRef slot = LLVMBuildAlloca(b, LLVMTypeOf(v), "nvair.atomic.operand");
                LLVMPositionBuilderBefore(b, inst);
                LLVMSetVolatile(LLVMBuildStore(b, v, slot), 1);
                LLVMValueRef reloaded = LLVMBuildLoad(b, slot, "");
                LLVMSetVolatile(reloaded, 1);
                LLVMSetOperand(inst, 1, reloaded);
                fixed++;
            }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- signed integers to bool ----------------------------------------------------------------------------------------
// The plugin's body for bool vectors of signed integers tests (x & INT_MAX) != 0, the float test, so INT_MIN gave
// false: the mask is dropped (x != 0). NVAIR_SIGNED_BOOL_FIX. (n19)
static unsigned fixSignedBoolConversions(LLVMModuleRef module, Gen &g) {
    (void)g;
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (!startsWith(name, "air.convert.u.") || !strstr(name, "i1.s.") || LLVMIsDeclaration(f)) continue;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMGetInstructionOpcode(inst) != 23 /* LLVMAnd */ || !LLVMGetFirstUse(inst)) continue;
                LLVMValueRef x = LLVMGetOperand(inst, 0), mask = LLVMGetOperand(inst, 1);
                LLVMTypeRef t = LLVMTypeOf(inst);
                if (LLVMGetTypeKind(t) != LLVMIntegerTypeKind || !LLVMIsAConstantInt(mask)) continue;
                unsigned width = LLVMGetIntTypeWidth(t);
                if (width < 2 || width > 64 || LLVMConstIntGetZExtValue(mask) != (width == 64 ? 0x7fffffffffffffffull : (1ull << (width - 1)) - 1)) continue;
                LLVMReplaceAllUsesWith(inst, x);
                fixed++;
            }
    }
    return fixed;
}

// ---- gradient samples of 3D textures and cubes ----------------------------------------------------------------------
// Gradient samples of 3D textures and cubes broke compute kernels, cube gradients along the major axis got the wrong
// level elsewhere, and so did 3D ones in ANGLE's vertex shaders: each is done at the level Vulkan's formula picks (no
// anisotropy). NVAIR_GRADIENT_FIX (compute), NVAIR_CUBE_GRADIENT_FIX, NVAIR_VERTEX_3D_GRADIENT_FIX. (a09, i08, n27)
enum { LLVMRealOGE = 3, LLVMRealOLT = 4 };

struct FloatGen {
    Gen &g;
    LLVMBuilderRef b;
    LLVMTypeRef f32;
    LLVMValueRef c(double v) { return LLVMConstReal(f32, v); }
    LLVMValueRef call1(const char *name, LLVMValueRef x) {
        LLVMTypeRef p[1] = {f32};
        LLVMValueRef args[1] = {x};
        return LLVMBuildCall(b, g.intrinsic(name, f32, p, 1), args, 1, "");
    }
    LLVMValueRef max(LLVMValueRef x, LLVMValueRef y) {
        LLVMTypeRef p[2] = {f32, f32};
        LLVMValueRef args[2] = {x, y};
        return LLVMBuildCall(b, g.intrinsic("llvm.nvvm.fmax.f", f32, p, 2), args, 2, "");
    }
    LLVMValueRef abs(LLVMValueRef x) { return call1("llvm.nvvm.fabs.f", x); }
    LLVMValueRef mul(LLVMValueRef x, LLVMValueRef y) { return LLVMBuildFMul(b, x, y, ""); }
    LLVMValueRef add(LLVMValueRef x, LLVMValueRef y) { return LLVMBuildFAdd(b, x, y, ""); }
    LLVMValueRef sub(LLVMValueRef x, LLVMValueRef y) { return LLVMBuildFSub(b, x, y, ""); }
    LLVMValueRef sq(LLVMValueRef x) { return mul(x, x); }
    LLVMValueRef lane(LLVMValueRef v, unsigned i) { return LLVMBuildExtractElement(b, v, g.c32(i), ""); }
    LLVMValueRef sel(LLVMValueRef c, LLVMValueRef x, LLVMValueRef y) { return LLVMBuildSelect(b, c, x, y, ""); }
    LLVMValueRef number(LLVMValueRef v) {  // of an unsigned integer
        LLVMTypeRef p[1] = {g.i32};
        return LLVMBuildCall(b, g.intrinsic("llvm.nvvm.cvt.f.f32.u.i32.rte", f32, p, 1), &v, 1, "");
    }
    // log2 of the length whose square is m (m kept above 0, so zero gradients give a very negative level: level 0)
    LLVMValueRef lodOfSquare(LLVMValueRef m) { return mul(c(0.5), call1("llvm.nvvm.lg2.approx.f32", max(m, c(1e-30)))); }
};

// llvm.nvvm.txq.width/height/depth.<kind>.lod.p1i8(texture, 0) as a float
static LLVMValueRef textureSize(FloatGen &fg, const char *what, const char *kind, LLVMValueRef texture) {
    char name[96];
    snprintf(name, sizeof name, "llvm.nvvm.txq.%s.%s.lod.p1i8", what, kind);
    LLVMValueRef f = LLVMGetNamedFunction(fg.g.module, name);
    if (!f) {
        LLVMTypeRef p[2] = {LLVMTypeOf(texture), fg.g.i32};
        f = LLVMAddFunction(fg.g.module, name, LLVMFunctionType(fg.g.i32, p, 2, 0));
    }
    LLVMTypeRef params[2];
    LLVMGetParamTypes(LLVMGetElementType(LLVMTypeOf(f)), params);
    LLVMValueRef args[2] = {LLVMBuildPointerCast(fg.b, texture, params[0], ""), fg.g.c32(0)};
    return fg.number(LLVMBuildCall(fg.b, f, args, 2, ""));
}

// The level that Kepler takes for the steps x and y (2 or 3 axes, in texels), measured with n126: it looks for the long axis of the
// pixel's ellipse in four directions, x, y and 11/16 of x + y and x - y, and a length is the longest part + 11/32 of the middle one + 1/4
// of the shortest. So a turned step gets up to 0.3 more than Vulkan's formula says.
static LLVMValueRef sampledLevel(FloatGen &fg, const LLVMValueRef *x, const LLVMValueRef *y, unsigned axes) {
    auto length = [&](auto part) {
        LLVMValueRef sum = nullptr, most = nullptr, least = nullptr;  // least: negative
        for (unsigned axis = 0; axis < axes; axis++) {
            LLVMValueRef size = fg.abs(part(axis)), negative = LLVMBuildFNeg(fg.b, size, "");
            sum = sum ? fg.add(sum, size) : size, most = most ? fg.max(most, size) : size, least = least ? fg.max(least, negative) : negative;
        }
        LLVMValueRef all = fg.add(fg.mul(sum, fg.c(11 / 32.0)), fg.mul(most, fg.c(21 / 32.0)));
        return axes == 3 ? fg.add(all, fg.mul(least, fg.c(3 / 32.0))) : all;
    };
    LLVMValueRef straight = fg.max(length([&](unsigned axis) { return x[axis]; }), length([&](unsigned axis) { return y[axis]; }));
    LLVMValueRef turned = fg.max(length([&](unsigned axis) { return fg.add(x[axis], y[axis]); }), length([&](unsigned axis) { return fg.sub(x[axis], y[axis]); }));
    return fg.call1("llvm.nvvm.lg2.approx.f32", fg.max(fg.max(straight, fg.mul(turned, fg.c(11 / 16.0))), fg.c(1e-30)));
}

// The level for gradients dx, dy at coordinate p of a cube face size w: on the major axis' face coordinates. asSampled: as sampledLevel, not by Vulkan's formula
static LLVMValueRef cubeLod(FloatGen &fg, LLVMValueRef p, LLVMValueRef dx, LLVMValueRef dy, LLVMValueRef w, bool asSampled = false) {
    LLVMValueRef x = fg.lane(p, 0), y = fg.lane(p, 1), z = fg.lane(p, 2);
    LLVMValueRef ax = fg.abs(x), ay = fg.abs(y), az = fg.abs(z);
    LLVMBuilderRef b = fg.b;
    LLVMValueRef isX = LLVMBuildAnd(b, LLVMBuildFCmp(b, LLVMRealOGE, ax, ay, ""), LLVMBuildFCmp(b, LLVMRealOGE, ax, az, ""), "");
    LLVMValueRef isY = LLVMBuildAnd(b, LLVMBuildNot(b, isX, ""), LLVMBuildFCmp(b, LLVMRealOGE, ay, az, ""), "");
    // major axis a, others u and v: X -> (y, z), Y -> (x, z), Z -> (x, y)
    auto pick = [&](LLVMValueRef vx, LLVMValueRef vy, LLVMValueRef vz) { return fg.sel(isX, vx, fg.sel(isY, vy, vz)); };
    LLVMValueRef pa = pick(x, y, z), pu = pick(y, x, x), pv = pick(z, z, y), ma = fg.abs(pa);
    LLVMValueRef negative = LLVMBuildFCmp(b, LLVMRealOLT, pa, fg.c(0), "");
    auto onFace = [&](LLVMValueRef d, LLVMValueRef *step) {  // du * ma - u * dma, dv * ma - v * dma
        LLVMValueRef dx_ = fg.lane(d, 0), dy_ = fg.lane(d, 1), dz_ = fg.lane(d, 2);
        LLVMValueRef da = pick(dx_, dy_, dz_), du = pick(dy_, dx_, dx_), dv = pick(dz_, dz_, dy_);
        LLVMValueRef dma = fg.sel(negative, LLVMBuildFNeg(b, da, ""), da);
        step[0] = fg.sub(fg.mul(du, ma), fg.mul(pu, dma)), step[1] = fg.sub(fg.mul(dv, ma), fg.mul(pv, dma));
    };
    LLVMValueRef ma2 = fg.sq(ma);
    if (asSampled) {
        LLVMValueRef x2[2], y2[2], scale = LLVMBuildFDiv(b, fg.mul(fg.c(0.5), w), fg.max(ma2, fg.c(1e-30)), "");
        onFace(dx, x2), onFace(dy, y2);
        for (LLVMValueRef *step : {x2, y2}) for (unsigned i = 0; i < 2; i++) step[i] = fg.mul(step[i], scale);
        return sampledLevel(fg, x2, y2, 2);
    }
    auto spread = [&](LLVMValueRef d) { LLVMValueRef step[2]; onFace(d, step); return fg.add(fg.sq(step[0]), fg.sq(step[1])); };
    LLVMValueRef scale = fg.mul(fg.c(0.25), fg.sq(w));
    LLVMValueRef m = LLVMBuildFDiv(b, fg.mul(scale, fg.max(spread(dx), spread(dy))), fg.max(fg.sq(ma2), fg.c(1e-30)), "");
    return fg.lodOfSquare(m);
}

static unsigned fixGradientSamples(LLVMModuleRef module, Gen &g) {
    static const struct { const char *kind; const char *size; bool cube; } kKinds[] = {
        {"3d.grad.", "3d", false}, {"3d.offset.grad.", "3d", false}, {"cube.grad.", "cube", true}, {"cube.array.grad.", "cube.array", true},
    };
    static const char kPrefix[] = "llvm.nvvm.sample.tex.";
    bool compute = LLVMGetNamedMetadataNumOperands(module, "air.kernel") != 0;
    bool vertex3d = !compute && LLVMGetNamedMetadataNumOperands(module, "air.vertex") && !disabled("NVAIR_VERTEX_3D_GRADIENT_FIX");
    if (compute ? disabled("NVAIR_GRADIENT_FIX") : disabled("NVAIR_CUBE_GRADIENT_FIX") && !vertex3d) return 0;
    bool cubes = compute || !disabled("NVAIR_CUBE_GRADIENT_FIX");
    std::vector<LLVMValueRef> functions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        if (!strncmp(LLVMGetValueName(f), kPrefix, sizeof kPrefix - 1) && strstr(LLVMGetValueName(f), ".grad.") && LLVMGetFirstUse(f))
            functions.push_back(f);
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (LLVMValueRef f : functions) {
        const char *rest = LLVMGetValueName(f) + sizeof kPrefix - 1;
        int k = -1;
        for (unsigned i = 0; i < sizeof kKinds / sizeof *kKinds && k < 0; i++)
            if (!strncmp(rest, kKinds[i].kind, strlen(kKinds[i].kind))) k = (int)i;
        if (k < 0 || (kKinds[k].cube ? !cubes : !compute && !vertex3d)) continue;  // fragment functions: cubes only
        // the .lod form: the same parameters with the two gradients replaced by one float level
        std::string name = LLVMGetValueName(f);
        name.replace(name.find(".grad."), 6, ".lod.");
        LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(f));
        unsigned count = LLVMCountParamTypes(type);
        if (count < 5 || count > 8) continue;
        LLVMTypeRef params[8];
        LLVMGetParamTypes(type, params);
        LLVMTypeRef f32 = LLVMFloatTypeInContext(g.context);
        auto floatVector = [&](LLVMTypeRef t) {  // the coordinate and the gradients: float vectors of 3 or more lanes
            return LLVMGetTypeKind(t) == LLVMVectorTypeKind && LLVMGetElementType(t) == f32 && LLVMGetVectorSize(t) >= 3;
        };
        if (!floatVector(params[2]) || !floatVector(params[count - 2]) || !floatVector(params[count - 1])) continue;
        params[count - 2] = f32;
        LLVMValueRef lodForm = LLVMGetNamedFunction(module, name.c_str());
        LLVMTypeRef lodType = LLVMFunctionType(LLVMGetReturnType(type), params, count - 1, 0);
        if (!lodForm) lodForm = LLVMAddFunction(module, name.c_str(), lodType);
        else if (LLVMGetElementType(LLVMTypeOf(lodForm)) != lodType) continue;
        std::vector<LLVMValueRef> calls = callsTo(f, (int)count);
        if (!b) b = LLVMCreateBuilderInContext(g.context);
        for (LLVMValueRef call : calls) {
            LLVMPositionBuilderBefore(b, call);
            FloatGen fg{g, b, f32};
            LLVMValueRef texture = LLVMGetOperand(call, 0), p = LLVMGetOperand(call, 2);
            LLVMValueRef dx = LLVMGetOperand(call, count - 2), dy = LLVMGetOperand(call, count - 1), lod;
            LLVMValueRef w = textureSize(fg, "width", kKinds[k].size, texture);
            if (kKinds[k].cube) {
                lod = cubeLod(fg, p, dx, dy, w);
            } else {
                LLVMValueRef h = textureSize(fg, "height", "3d", texture), d = textureSize(fg, "depth", "3d", texture);
                auto spread = [&](LLVMValueRef v) {
                    return fg.add(fg.add(fg.sq(fg.mul(fg.lane(v, 0), w)), fg.sq(fg.mul(fg.lane(v, 1), h))), fg.sq(fg.mul(fg.lane(v, 2), d)));
                };
                lod = fg.lodOfSquare(fg.max(spread(dx), spread(dy)));
            }
            LLVMValueRef args[8];
            for (unsigned i = 0; i < count - 2; i++) args[i] = LLVMGetOperand(call, i);
            args[count - 2] = lod;
            LLVMValueRef sample = LLVMBuildCall(b, lodForm, args, count - 1, "");
            LLVMReplaceAllUsesWith(call, sample);
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- depth comparisons at a level other than a constant 0 -----------------------------------------------------------
// A depth comparison at a level or bias other than a constant 0 returned the depth: a .lod one is done at level 0
// (exact for one-level shadow maps), a .bias one in fragment functions at the implicit level. NVAIR_COMPARE_LEVEL_FIX.
// (i03)
static LLVMValueRef samplerOf(LLVMValueRef v);
static bool isComparingSampler(LLVMValueRef sampler);  // item 117: one that compares at any level
static unsigned fixDepthCompareLevels(LLVMModuleRef module, Gen &g) {
    static const char kPrefix[] = "llvm.nvvm.sample.compare.tex.";
    bool compute = LLVMGetNamedMetadataNumOperands(module, "air.kernel") != 0;
    std::vector<LLVMValueRef> functions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (!strncmp(name, kPrefix, sizeof kPrefix - 1) && (strstr(name, ".lod.") || (!compute && strstr(name, ".bias."))) && LLVMGetFirstUse(f))
            functions.push_back(f);
    }
    LLVMTypeRef f32 = LLVMFloatTypeInContext(g.context);
    LLVMValueRef zero = LLVMConstReal(f32, 0.0);
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (LLVMValueRef f : functions) {
        LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(f));
        unsigned count = LLVMCountParamTypes(type);
        if (count < 5 || count > 8) continue;
        LLVMTypeRef params[8];
        LLVMGetParamTypes(type, params);
        if (params[count - 1] != f32) continue;
        bool bias = strstr(LLVMGetValueName(f), ".bias.") != nullptr;
        LLVMValueRef implicit = nullptr;
        if (bias) {  // the same name without .bias, and without its last parameter
            std::string name = LLVMGetValueName(f);
            name.replace(name.find(".bias."), 6, ".");
            LLVMTypeRef implicitType = LLVMFunctionType(LLVMGetReturnType(type), params, count - 1, 0);
            implicit = LLVMGetNamedFunction(module, name.c_str());
            if (!implicit) implicit = LLVMAddFunction(module, name.c_str(), implicitType);
            else if (LLVMGetElementType(LLVMTypeOf(implicit)) != implicitType) continue;
        }
        std::vector<LLVMValueRef> calls = callsTo(f, (int)count);
        for (LLVMValueRef call : calls) {
            LLVMValueRef level = LLVMGetOperand(call, count - 1);
            // Compares already, or was looked at before: in the later passes there's no sampler, or its handle.
            LLVMValueRef sampler = samplerOf(LLVMGetOperand(call, 1));
            if (level == zero || !(LLVMIsAArgument(sampler) || LLVMIsAGlobalVariable(sampler)) || isComparingSampler(sampler)) continue;
            if (!bias) {
                LLVMSetOperand(call, count - 1, zero);
            } else {
                if (!b) b = LLVMCreateBuilderInContext(g.context);
                LLVMPositionBuilderBefore(b, call);
                LLVMValueRef args[8];
                for (unsigned i = 0; i < count - 1; i++) args[i] = LLVMGetOperand(call, i);
                LLVMValueRef sample = LLVMBuildCall(b, implicit, args, count - 1, "");
                LLVMReplaceAllUsesWith(call, sample);
                LLVMInstructionEraseFromParent(call);
            }
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- structs that lead back to themselves ----------------------------------------------------------------------------
// A list or a tree, struct Node { ...; const device Node *next; }: an argument's metadata describes what its pointers lead to, here the
// struct itself again, and the plugin follows that until its stack is full. The description that leads back is made an empty one, which
// it doesn't follow. It follows the types of pointers, too (to turn the constant address space into the device one), so the pointer that
// leads back becomes one to bytes in the struct's type, and what is read through it gets its own type again. Before the clone; the nodes
// and the types are the module's own. NVAIR_ENDLESS_STRUCTS. (n127)
static LLVMValueRef structDescription(const std::vector<LLVMValueRef> &argument, unsigned &index) {
    for (index = 1; index < argument.size(); index++)
        if (argument[index] && isString(argument[index - 1], "air.struct_type_info")) return argument[index];
    return nullptr;
}
static unsigned endStructDescription(LLVMValueRef description, LLVMValueRef empty, std::set<LLVMValueRef> &open, std::set<LLVMValueRef> &done) {
    unsigned ended = 0;
    open.insert(description);
    const std::vector<LLVMValueRef> fields = metadataOperands(description);
    for (size_t i = 1; i < fields.size(); i++) {
        if (!fields[i] || !isString(fields[i - 1], "air.indirect_argument")) continue;
        unsigned index;
        LLVMValueRef inner = structDescription(metadataOperands(fields[i]), index);
        if (!inner || done.count(inner)) continue;
        if (!open.count(inner)) ended += endStructDescription(inner, empty, open, done);
        else mdNodeReplaceOperand(metadataOf(fields[i]), index, metadataOf(empty)), ended++;
    }
    open.erase(description);
    done.insert(description);
    return ended;
}
static unsigned endStructDescriptions(LLVMModuleRef module) {
    LLVMValueRef empty = LLVMMDNodeInContext(LLVMGetModuleContext(module), nullptr, 0);
    std::set<LLVMValueRef> open, done;
    unsigned ended = 0, index;
    for (const char *list : {"air.kernel", "air.fragment", "air.vertex"})
        for (const EntryPoint &entry : entryPoints(module, list))
            for (LLVMValueRef argument : entry.args)
                if (LLVMValueRef description = structDescription(metadataOperands(argument), index); description && !done.count(description))
                    ended += endStructDescription(description, empty, open, done);
    return ended;
}

extern "C" void LLVMStructSetBody(LLVMTypeRef, LLVMTypeRef *, unsigned, int);
extern "C" int LLVMIsOpaqueStruct(LLVMTypeRef);
extern "C" int LLVMIsInBounds(LLVMValueRef);
struct EndlessField { LLVMTypeRef type; unsigned index; };
// What the pointers and arrays of a type lead to in the end, and whether there is a pointer on the way
static LLVMTypeRef innermostType(LLVMTypeRef type, bool &byPointer) {
    for (byPointer = false;; type = LLVMGetElementType(type)) {
        const auto kind = LLVMGetTypeKind(type);
        if (kind == LLVMPointerTypeKind) byPointer = true;
        else if (kind != LLVMArrayTypeKind) return type;
    }
}
static void findEndlessFields(LLVMTypeRef type, std::vector<EndlessField> &fields, std::set<LLVMTypeRef> &open, std::set<LLVMTypeRef> &done) {
    bool byPointer;
    type = innermostType(type, byPointer);
    if (LLVMGetTypeKind(type) != LLVMStructTypeKind || LLVMIsOpaqueStruct(type) || done.count(type)) return;
    open.insert(type);
    for (unsigned i = 0; i < LLVMCountStructElementTypes(type); i++) {
        LLVMTypeRef field = LLVMStructGetTypeAtIndex(type, i);
        if (open.count(innermostType(field, byPointer))) fields.push_back({type, i});
        else findEndlessFields(field, fields, open, done);
    }
    open.erase(type);
    done.insert(type);
}
static LLVMTypeRef bytePointers(LLVMTypeRef type) {
    if (LLVMGetTypeKind(type) == LLVMArrayTypeKind) return LLVMArrayType(bytePointers(LLVMGetElementType(type)), LLVMGetArrayLength(type));
    return LLVMPointerType(LLVMInt8TypeInContext(LLVMGetTypeContext(type)), LLVMGetPointerAddressSpace(type));
}
static bool holdsEndlessField(LLVMTypeRef type, const std::vector<EndlessField> &fields) {
    while (LLVMGetTypeKind(type) == LLVMArrayTypeKind) type = LLVMGetElementType(type);
    if (LLVMGetTypeKind(type) != LLVMStructTypeKind) return false;
    for (const EndlessField &field : fields) if (field.type == type) return true;
    for (unsigned i = 0; i < LLVMCountStructElementTypes(type); i++) if (holdsEndlessField(LLVMStructGetTypeAtIndex(type, i), fields)) return true;
    return false;
}
static unsigned endStructTypes(LLVMModuleRef module) {
    std::vector<EndlessField> fields;
    std::vector<LLVMValueRef> places;  // the instructions that work out a field's address
    std::set<LLVMTypeRef> open, done, wholes;  // wholes: what is taken apart or put together as a value
    for (LLVMValueRef v = LLVMGetFirstGlobal(module); v; v = LLVMGetNextGlobal(v)) {
        findEndlessFields(LLVMTypeOf(v), fields, open, done);
        wholes.insert(LLVMGetElementType(LLVMTypeOf(v)));
    }
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(f));
        std::vector<LLVMTypeRef> params(LLVMCountParamTypes(type));
        LLVMGetParamTypes(type, params.data());
        for (LLVMTypeRef param : params) findEndlessFields(param, fields, open, done);
        for (LLVMBasicBlockRef block = LLVMGetFirstBasicBlock(f); block; block = LLVMGetNextBasicBlock(block))
            for (LLVMValueRef i = LLVMGetFirstInstruction(block); i; i = LLVMGetNextInstruction(i)) {
                findEndlessFields(LLVMTypeOf(i), fields, open, done);
                if (LLVMIsAGetElementPtrInst(i)) places.push_back(i);
                else if (LLVMIsAExtractValueInst(i) || LLVMIsAInsertValueInst(i)) wholes.insert(LLVMTypeOf(LLVMGetOperand(i, 0)));
            }
    }
    // a value would need its field converted, a constant table its contents: clang makes neither of a shader's own structs, so they're left as they are
    for (LLVMTypeRef whole : wholes) if (holdsEndlessField(whole, fields)) return 0;
    if (fields.empty()) return 0;
    for (const EndlessField &field : fields) {
        std::vector<LLVMTypeRef> types(LLVMCountStructElementTypes(field.type));
        LLVMGetStructElementTypes(field.type, types.data());
        types[field.index] = bytePointers(types[field.index]);
        LLVMStructSetBody(field.type, types.data(), (unsigned)types.size(), LLVMIsPackedStruct(field.type));
    }
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    for (LLVMValueRef place : places) {
        std::vector<LLVMValueRef> at;
        for (int i = 1; i < LLVMGetNumOperands(place); i++) at.push_back(LLVMGetOperand(place, i));
        LLVMPositionBuilderBefore(b, place);
        LLVMValueRef base = LLVMGetOperand(place, 0), now = LLVMIsInBounds(place) ? LLVMBuildInBoundsGEP(b, base, at.data(), (unsigned)at.size(), "")
                                                                                  : LLVMBuildGEP(b, base, at.data(), (unsigned)at.size(), "");
        if (LLVMTypeOf(now) != LLVMTypeOf(place)) LLVMReplaceAllUsesWith(place, LLVMBuildBitCast(b, now, LLVMTypeOf(place), "")), LLVMInstructionEraseFromParent(place);
        else if (LLVMIsAInstruction(now)) LLVMInstructionEraseFromParent(now);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)fields.size();
}

// ---- the level that a sample would take ------------------------------------------------------------------------------
// calculate_clamped_lod and calculate_unclamped_lod: the plugin doesn't know them and refuses the function. The GPU has an
// instruction for it (TMML), but nothing in LLVM leads there, so the level comes from the coordinates' derivatives (no anisotropy).
// The clamped one stays within the texture's levels and the limits of a sampler written in the shader; those of a sampler that the
// app sets aren't known here. Before the clone, because it uses functions of Metal's. NVAIR_LEVEL_QUERIES. (n126)
static double halfValue(unsigned bits) {
    const int exponent = bits >> 10 & 31, fraction = bits & 1023;
    return (bits & 0x8000 ? -1 : 1) * (exponent ? ldexp(1024 + fraction, exponent - 25) : ldexp(fraction, -24));
}
// The level limits in the state of a sampler written in the shader: two half floats from bit 24 on
static bool limitsOfSampler(LLVMValueRef sampler, double &least, double &most) {
    while (LLVMIsAConstantExpr(sampler)) sampler = LLVMGetOperand(sampler, 0);
    LLVMValueRef global = LLVMIsAGlobalVariable(sampler), state = global ? LLVMGetInitializer(global) : nullptr;
    if (state && LLVMIsAConstantDataArray(state)) state = LLVMGetElementAsConstant(state, 0);
    if (!state || !LLVMIsAConstantInt(state)) return false;
    const unsigned long long bits = LLVMConstIntGetZExtValue(state);
    least = halfValue(bits >> 24 & 0xffff), most = halfValue(bits >> 40 & 0xffff);
    return true;
}
static unsigned answerLevelQueries(LLVMModuleRef module, Gen &g) {
    static const struct { const char *name, *shape; unsigned axes; } kKinds[] = {
        {"texture_2d", "2d", 2}, {"texture_2d_array", "2d.array", 2}, {"depth_2d", "2d", 2}, {"depth_2d_array", "2d.array", 2}, {"texture_3d", "3d", 3},
        {"texture_cube", "cube", 0}, {"texture_cube_array", "cube.array", 0}, {"depth_cube", "cube", 0}, {"depth_cube_array", "cube.array", 0},
    };
    static const char *const kAxes[] = {"width", "height", "depth"};
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    FloatGen fg{g, b, LLVMFloatTypeInContext(g.context)};
    unsigned answered = 0;
    for (const auto &kind : kKinds) for (const bool isClamped : {true, false}) {
        LLVMValueRef f = LLVMGetNamedFunction(module, (std::string("air.calculate_") + (isClamped ? "" : "un") + "clamped_lod_" + kind.name).c_str());
        if (!f || !LLVMIsDeclaration(f)) continue;
        for (LLVMValueRef call : callsTo(f, 4)) {  // texture, sampler, coordinates, access
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef texture = LLVMGetOperand(call, 0), at = LLVMGetOperand(call, 2);
            LLVMTypeRef type = LLVMTypeOf(at), query[] = {LLVMTypeOf(texture)};
            const std::string suffix = ".v" + std::to_string(LLVMGetVectorSize(type)) + "f32";
            LLVMValueRef dx = LLVMBuildCall(b, g.intrinsic(("air.dfdx" + suffix).c_str(), type, &type, 1), &at, 1, "");
            LLVMValueRef dy = LLVMBuildCall(b, g.intrinsic(("air.dfdy" + suffix).c_str(), type, &type, 1), &at, 1, ""), level;
            if (!kind.axes) {
                level = cubeLod(fg, at, dx, dy, textureSize(fg, "width", kind.shape, texture), true);
            } else {
                LLVMValueRef x[3], y[3];
                for (unsigned axis = 0; axis < kind.axes; axis++) {
                    LLVMValueRef size = textureSize(fg, kAxes[axis], kind.shape, texture);
                    x[axis] = fg.mul(fg.lane(dx, axis), size), y[axis] = fg.mul(fg.lane(dy, axis), size);
                }
                level = sampledLevel(fg, x, y, kind.axes);
            }
            if (isClamped) {
                LLVMValueRef levels = LLVMBuildCall(b, g.intrinsic((std::string("air.get_num_mip_levels_") + kind.name).c_str(), g.i32, query, 1), &texture, 1, "");
                LLVMValueRef last = fg.number(LLVMBuildSub(b, levels, g.c32(1), ""));
                auto atMost = [&](LLVMValueRef limit) { return fg.sel(LLVMBuildFCmp(b, LLVMRealOLT, level, limit, ""), level, limit); };
                double least, most;
                if (limitsOfSampler(LLVMGetOperand(call, 1), least, most)) level = fg.max(fg.c(least), level), level = atMost(fg.c(most));
                level = fg.max(fg.c(0), atMost(last));
            }
            LLVMReplaceAllUsesWith(call, level);
            LLVMInstructionEraseFromParent(call);
            answered++;
        }
    }
    LLVMDisposeBuilder(b);
    return answered;
}

// ---- depth comparisons with gradients (no body in the plugin) -------------------------------------------------------
// Depth comparisons with gradients have no body in the plugin (instruction selection fails): done at level 0 through
// the library's own level intrinsic, keeping the texel offset (a computed one too: NVAIR_COMPARE_COMPUTED_OFFSET_FIX,
// n76). NVAIR_COMPARE_GRADIENT_FIX. (i78, n05)
// Parameters: (texture, sampler, i32, coord, [i32 layer,] float reference, dPdx, dPdy, [float min LOD clamp,]
// [i1 offset?, int2 offset,] i32); the 3802 runtime compiler's forms have no clamp, the newer front ends' have.
struct CompareForm { const char *air, *shape; bool cube, array; };
static const CompareForm kGradientCompareForms[] = {
    {"air.sample_compare_depth_2d_grad.f32", "2d", false, false},
    {"air.sample_compare_depth_2d_array_grad.f32", "2d.array", false, true},
    {"air.sample_compare_depth_cube_grad.f32", "cube", true, false},
    {"air.sample_compare_depth_cube_array_grad.f32", "cube.array", true, true},
};
struct CompareLayout {
    unsigned reference;  // the parameter index of the depth reference
    int offsetFlag;      // of the i1 has-offset parameter, -1 for cubes
    int levelFlag;       // of the i1 that says whether a level or a bias follows, -1 with gradients (after the reference; then a level clamp or none)
    bool pair;           // the newer front ends' { float, i8 } result
    LLVMTypeRef result;
    unsigned samplerSpace;
};
enum { kCompareCoordParam = 3, kCompareLayerParam = 4 };
// Whether the declaration's type is one of the forms above, and where its parameters are.
static bool gradientCompareLayout(Gen &g, LLVMTypeRef type, const CompareForm &form, CompareLayout &out) {
    enum { kStructKind = 10, kPointerKind = 12 };
    LLVMTypeRef f32 = LLVMFloatTypeInContext(g.context), v2i = LLVMVectorType(g.i32, 2);
    LLVMTypeRef coordType = LLVMVectorType(f32, form.cube ? 3 : 2);
    unsigned count = LLVMCountParamTypes(type), r = form.array ? 5 : 4, dx = r + 1, after = r + 3;
    LLVMTypeRef params[12];
    if (count > 12 || count < after + 1) return false;
    LLVMGetParamTypes(type, params);
    if (LLVMGetTypeKind(params[0]) != kPointerKind || LLVMGetTypeKind(params[1]) != kPointerKind ||
        params[kCompareCoordParam] != coordType || params[r] != f32 || params[dx] != coordType || params[dx + 1] != coordType ||
        (form.array && !isInt(params[kCompareLayerParam], 32)))
        return false;
    unsigned next = after + (params[after] == f32 ? 1 : 0);  // past the clamp, if any
    out.offsetFlag = out.levelFlag = -1;
    if (!form.cube) {  // i1 has-offset, int2 offset, i32
        if (count != next + 3 || !isInt(params[next], 1) || params[next + 1] != v2i || !isInt(params[next + 2], 32)) return false;
        out.offsetFlag = (int)next;
    } else if (count != next + 1 || !isInt(params[next], 32)) {
        return false;
    }
    out.result = LLVMGetReturnType(type);
    out.pair = LLVMGetTypeKind(out.result) == kStructKind;
    if (!out.pair && out.result != f32) return false;
    if (out.pair && (LLVMCountStructElementTypes(out.result) < 1 || LLVMStructGetTypeAtIndex(out.result, 0) != f32)) return false;
    out.reference = r;
    out.samplerSpace = LLVMGetPointerAddressSpace(params[1]);
    return true;
}
// Whether the call has a constant texel offset (in *offset); false for a computed one.
static bool constantTexelOffset(LLVMValueRef call, int offsetFlag, bool *offset) {
    *offset = false;
    if (offsetFlag < 0) return true;
    LLVMValueRef flag = LLVMGetOperand(call, offsetFlag), value = LLVMGetOperand(call, offsetFlag + 1);
    if (!LLVMIsAConstantInt(flag)) return false;
    *offset = LLVMConstIntGetZExtValue(flag) && !LLVMIsAConstantAggregateZero(value);
    return !*offset || LLVMIsAConstantDataVector(value) || LLVMIsAConstantVector(value);
}
// The call as the library's level form (llvm.nvvm.sample.compare.tex.<shape>[.offset].lod, or .bias), its result in the call's type.
static LLVMValueRef compareWithLevel(Gen &g, LLVMBuilderRef b, LLVMValueRef call, const CompareForm &form, const CompareLayout &layout, bool offset,
                                     LLVMValueRef sampler, LLVMValueRef level, const char *kind = "lod") {
    LLVMTypeRef f32 = LLVMFloatTypeInContext(g.context), v4 = LLVMVectorType(f32, 4), v2i = LLVMVectorType(g.i32, 2);
    auto bytePointer = [&](unsigned space) { return LLVMPointerType(LLVMInt8TypeInContext(g.context), space); };
    char name[112];
    snprintf(name, sizeof name, "llvm.nvvm.sample.compare.tex.%s%s.%s.v4f32.p1i8.p%ui8", form.shape, offset ? ".offset" : "", kind, layout.samplerSpace);
    LLVMValueRef coord = LLVMGetOperand(call, kCompareCoordParam);
    if (form.cube) {  // float3 -> float4
        LLVMValueRef packed = LLVMConstNull(v4);
        for (unsigned k = 0; k < 3; k++)
            packed = LLVMBuildInsertElement(b, packed, LLVMBuildExtractElement(b, coord, g.c32(k), ""), g.c32(k), "");
        coord = packed;
    }
    LLVMValueRef args[7];
    LLVMTypeRef types[7];
    unsigned n = 0;
    args[n++] = LLVMBuildBitCast(b, LLVMGetOperand(call, 0), bytePointer(1), "");
    args[n++] = LLVMBuildBitCast(b, sampler, bytePointer(layout.samplerSpace), "");
    args[n++] = coord;
    if (form.array) args[n++] = LLVMGetOperand(call, kCompareLayerParam);
    args[n++] = LLVMGetOperand(call, layout.reference);
    if (offset)  // none where the flag, which may be computed too, is off
        args[n++] = LLVMBuildSelect(b, LLVMGetOperand(call, layout.offsetFlag), LLVMGetOperand(call, layout.offsetFlag + 1), LLVMConstNull(v2i), "");
    args[n++] = level;
    for (unsigned k = 0; k < n; k++) types[k] = LLVMTypeOf(args[k]);
    LLVMValueRef value = LLVMBuildExtractElement(b, LLVMBuildCall(b, g.intrinsic(name, v4, types, n), args, n, ""), g.c32(0), "");
    if (!layout.pair) return value;
    LLVMValueRef whole = LLVMBuildInsertValue(b, LLVMGetUndef(layout.result), value, 0, "");
    if (LLVMCountStructElementTypes(layout.result) > 1 && isInt(LLVMStructGetTypeAtIndex(layout.result, 1), 8))
        whole = LLVMBuildInsertValue(b, whole, LLVMConstInt(LLVMStructGetTypeAtIndex(layout.result, 1), 1, 0), 1, "");  // resident
    return whole;
}
static unsigned fixGradientCompares(LLVMModuleRef module, Gen &g) {
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (const auto &form : kGradientCompareForms) {
        LLVMValueRef f = LLVMGetNamedFunction(module, form.air);
        if (!f || !LLVMIsDeclaration(f) || !LLVMGetFirstUse(f)) continue;
        CompareLayout layout;
        if (!gradientCompareLayout(g, LLVMGetElementType(LLVMTypeOf(f)), form, layout)) continue;
        for (LLVMValueRef call : callsTo(f)) {
            bool offset;
            if (!constantTexelOffset(call, layout.offsetFlag, &offset)) {  // the level form's instruction takes a computed offset too
                if (disabled("NVAIR_COMPARE_COMPUTED_OFFSET_FIX")) continue;
                offset = true;
            }
            if (!b) b = LLVMCreateBuilderInContext(g.context);
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef value = compareWithLevel(g, b, call, form, layout, offset, LLVMGetOperand(call, 1), LLVMConstReal(LLVMFloatTypeInContext(g.context), 0.0));
            LLVMReplaceAllUsesWith(call, value);
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- depth comparisons at a level through a sampler that compares ----------------------------------------------------
// The driver's sampler records name the comparison but don't have the hardware's switch for it, without which a lookup at an
// explicit level or with a bias returns the depth (implicit levels, level 0 and gathers compare anyway); with it, plain
// samples compare too. So a comparison at a level gets a copy of its constexpr sampler, whose highest level is one that says
// so to LegacyMetalCompat (item 117), which sets the switch: 14.992, above every texture's last. For a sampler of the app at
// index n (below 8), the entry point gets a hidden one at n + 8, where LegacyMetalCompat binds the same sampler with the switch.
// NVAIR_COMPARE_AT_LEVEL. (i115, n109)
static long metadataFieldAfter(const std::vector<LLVMValueRef> &f, const char *key, unsigned skip);
static LLVMValueRef rebuildWithTypes(LLVMModuleRef module, LLVMValueRef function, std::vector<LLVMTypeRef> &types, const char *suffix);
static bool updateEntryPoint(Gen &g, void *node, LLVMValueRef rebuilt, std::vector<LLVMValueRef> &args);
static const CompareForm kLevelCompareForms[] = {
    {"air.sample_compare_depth_2d.f32", "2d", false, false},
    {"air.sample_compare_depth_2d_array.f32", "2d.array", false, true},
    {"air.sample_compare_depth_cube.f32", "cube", true, false},
    {"air.sample_compare_depth_cube_array.f32", "cube.array", true, true},
};
enum { kSwitchedHighest = 0x4B7F, kHighestLevelShift = 40 };  // half floats
enum { kSamplerCount = 16, kHiddenSampler = 8 };
static const char kComparingCopy[] = ".nvcompare", kComparingArgument[] = "__nvcs";
static LLVMValueRef samplerOf(LLVMValueRef v) {  // the parameter or the constexpr sampler's global
    enum { kOpBitCast = 41 };
    while (LLVMIsACastInst(v) || (LLVMIsAConstantExpr(v) && LLVMGetConstOpcode(v) == kOpBitCast)) v = LLVMGetOperand(v, 0);
    return v;
}
static bool isComparingSampler(LLVMValueRef sampler) {
    LLVMValueRef v = samplerOf(sampler);
    const char *name = LLVMGetValueName(v), *end = strstr(name, kComparingCopy);
    return (LLVMIsAGlobalVariable(v) && end && !end[sizeof kComparingCopy - 1]) || (LLVMIsAArgument(v) && startsWith(name, kComparingArgument));
}
static float fromHalf(unsigned half) { return half >> 10 & 31 ? ldexpf(1024 + (half & 1023), (int)(half >> 10 & 31) - 25) : ldexpf(half & 1023, -24); }
// The copy of a sampler state; null for one the shader gets from the app
static LLVMValueRef comparingSampler(LLVMModuleRef module, Gen &g, LLVMValueRef sampler, float *highest) {
    LLVMValueRef global = LLVMIsAGlobalVariable(samplerOf(sampler)), state = global ? LLVMGetInitializer(global) : nullptr;
    if (!state || !LLVMIsAConstantInt(state) || LLVMTypeOf(state) != g.i64) return nullptr;
    const unsigned long long bits = LLVMConstIntGetZExtValue(state), mask = 0xffffull << kHighestLevelShift;
    *highest = fromHalf((unsigned)(bits >> kHighestLevelShift) & 0x7fff);
    const std::string name = std::string(LLVMGetValueName(global)) + kComparingCopy;
    if (LLVMValueRef made = LLVMGetNamedGlobal(module, name.c_str())) return made;
    LLVMValueRef copy = LLVMAddGlobalInAddressSpace(module, g.i64, name.c_str(), LLVMGetPointerAddressSpace(LLVMTypeOf(global)));
    LLVMSetInitializer(copy, LLVMConstInt(g.i64, (bits & ~mask) | (unsigned long long)kSwitchedHighest << kHighestLevelShift, 0));
    LLVMSetGlobalConstant(copy, 1);
    LLVMSetLinkage(copy, LLVMGetLinkage(global));
    LLVMSetAlignment(copy, 8);
    LLVMValueRef entry[2] = {LLVMMDStringInContext(g.context, "air.sampler_state", 17), copy};
    LLVMAddNamedMetadataOperand(module, "air.sampler_states", LLVMMDNodeInContext(g.context, entry, 2));
    return copy;
}
// Parameters: (texture, sampler, i32, coord, [i32 layer,] float reference, [i1 offset?, int2 offset,] i1 level?, float level or bias, ...)
static bool levelCompareLayout(Gen &g, LLVMTypeRef type, const CompareForm &form, CompareLayout &out) {
    LLVMTypeRef f32 = LLVMFloatTypeInContext(g.context), params[16];
    const unsigned count = LLVMCountParamTypes(type);
    out.reference = form.array ? 5 : 4, out.offsetFlag = form.cube ? -1 : (int)out.reference + 1, out.levelFlag = (int)out.reference + (form.cube ? 1 : 3);
    if (count > 16 || (int)count < out.levelFlag + 2) return false;
    LLVMGetParamTypes(type, params);
    if (params[out.reference] != f32 || params[out.levelFlag] != g.i1 || params[out.levelFlag + 1] != f32) return false;
    if (!form.cube && (params[out.offsetFlag] != g.i1 || params[out.offsetFlag + 1] != LLVMVectorType(g.i32, 2))) return false;
    out.result = LLVMGetReturnType(type);
    out.pair = LLVMGetTypeKind(out.result) == 10;  // struct: the newer front ends' { float, i8 }
    out.samplerSpace = LLVMGetPointerAddressSpace(params[1]);
    return out.pair || out.result == f32;
}
// The comparisons that need the switch: with gradients, at a level or, in fragment functions, with a bias, other than a constant 0
struct LevelCompare { LLVMValueRef call; const CompareForm *form; CompareLayout layout; bool isBias; };
static std::vector<LevelCompare> levelCompares(LLVMModuleRef module, Gen &g) {
    const bool isKernel = LLVMGetNamedMetadataNumOperands(module, "air.kernel") != 0;
    std::vector<LevelCompare> out;
    auto collect = [&](const CompareForm &form, bool (*layoutOf)(Gen &, LLVMTypeRef, const CompareForm &, CompareLayout &)) {
        LLVMValueRef f = LLVMGetNamedFunction(module, form.air);
        LevelCompare c = {nullptr, &form, {}, false};
        if (!f || !LLVMGetFirstUse(f) || !layoutOf(g, LLVMGetElementType(LLVMTypeOf(f)), form, c.layout)) return;
        for (LLVMValueRef call : callsTo(f)) {
            if (c.layout.levelFlag >= 0) {
                LLVMValueRef isLevel = LLVMGetOperand(call, c.layout.levelFlag), level = LLVMGetOperand(call, c.layout.levelFlag + 1);
                if (!LLVMIsAConstantInt(isLevel) || level == LLVMConstReal(LLVMTypeOf(level), 0.0)) continue;
                c.isBias = !LLVMConstIntGetZExtValue(isLevel);
                if (c.isBias && isKernel) continue;
            }
            c.call = call;
            out.push_back(c);
        }
    };
    for (const CompareForm &form : kLevelCompareForms) collect(form, levelCompareLayout);
    for (const CompareForm &form : kGradientCompareForms) collect(form, gradientCompareLayout);
    return out;
}
// The level that a comparison's gradients select (no anisotropy)
static LLVMValueRef gradientLevel(Gen &g, LLVMBuilderRef b, const LevelCompare &c) {
    LLVMTypeRef f32 = LLVMFloatTypeInContext(g.context);
    FloatGen fg{g, b, f32};
    LLVMValueRef texture = LLVMGetOperand(c.call, 0), dx = LLVMGetOperand(c.call, c.layout.reference + 1), dy = LLVMGetOperand(c.call, c.layout.reference + 2);
    LLVMValueRef clamp = LLVMGetOperand(c.call, c.layout.reference + 3), w = textureSize(fg, "width", c.form->shape, texture), level;
    if (c.form->cube) {
        level = cubeLod(fg, LLVMGetOperand(c.call, kCompareCoordParam), dx, dy, w);
    } else {
        LLVMValueRef h = textureSize(fg, "height", c.form->shape, texture);
        auto spread = [&](LLVMValueRef v) { return fg.add(fg.sq(fg.mul(fg.lane(v, 0), w)), fg.sq(fg.mul(fg.lane(v, 1), h))); };
        level = fg.lodOfSquare(fg.max(spread(dx), spread(dy)));
    }
    return LLVMTypeOf(clamp) == f32 ? fg.max(level, clamp) : level;
}
// Folds the functions that compare through a sampler they are given into their callers, up to the entry points, which have
// the samplers' indices. (The plugin inlines every call, but only after the pass that knows the samplers.) They stay, unused:
// the plugin may have pointers to them.
static void foldCompares(LLVMModuleRef module, Gen &g) {
    static const unsigned alwaysInline = LLVMGetEnumAttributeKindForName("alwaysinline", 12), noInline = LLVMGetEnumAttributeKindForName("noinline", 8);
    std::set<LLVMValueRef> done;
    for (const char *list : {"air.kernel", "air.fragment", "air.vertex"})
        for (EntryPoint &entry : entryPoints(module, list)) done.insert(entry.function);
    for (;;) {
        std::map<LLVMValueRef, decltype(LLVMGetLinkage(nullptr))> folded;
        for (const LevelCompare &c : levelCompares(module, g)) {
            LLVMValueRef f = LLVMGetBasicBlockParent(LLVMGetInstructionParent(c.call));
            if (LLVMIsAArgument(samplerOf(LLVMGetOperand(c.call, 1))) && !done.count(f)) folded[f] = LLVMGetLinkage(f);
        }
        if (folded.empty()) return;
        std::vector<LLVMValueRef> others;  // the library's bodies of AIR functions, which stay calls
        for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
            if (LLVMGetEnumAttributeAtIndex(f, LLVMAttributeFunctionIndex, alwaysInline)) others.push_back(f);
        for (LLVMValueRef f : others) LLVMRemoveEnumAttributeAtIndex(f, LLVMAttributeFunctionIndex, alwaysInline);
        for (auto &f : folded) {
            done.insert(f.first);
            LLVMSetLinkage(f.first, LLVMExternalLinkage);  // the inliner deletes only what it knows all uses of
            LLVMRemoveEnumAttributeAtIndex(f.first, LLVMAttributeFunctionIndex, noInline);
            LLVMAddAttributeAtIndex(f.first, LLVMAttributeFunctionIndex, LLVMCreateEnumAttribute(g.context, alwaysInline, 0));
        }
        inlineBodies(module);
        for (auto &f : folded) {
            LLVMRemoveEnumAttributeAtIndex(f.first, LLVMAttributeFunctionIndex, alwaysInline);
            LLVMSetLinkage(f.first, f.second);
        }
        for (LLVMValueRef f : others) LLVMAddAttributeAtIndex(f, LLVMAttributeFunctionIndex, LLVMCreateEnumAttribute(g.context, alwaysInline, 0));
    }
}
// The entry points' hidden samplers for the app's that such comparisons use: by parameter
static std::map<LLVMValueRef, LLVMValueRef> hiddenSamplers(LLVMModuleRef module, Gen &g, const std::vector<LevelCompare> &compares) {
    std::map<LLVMValueRef, LLVMValueRef> out;
    for (const char *list : {"air.kernel", "air.fragment", "air.vertex"})
        for (EntryPoint &entry : entryPoints(module, list)) {
            struct Sampler { LLVMValueRef argument; long index; };
            std::map<LLVMValueRef, Sampler> samplers;  // the app's, by parameter
            std::map<long, LLVMValueRef> hidden;       // those of an earlier pass, by index
            bool used[kSamplerCount] = {false};
            for (LLVMValueRef arg : entry.args) {
                std::vector<LLVMValueRef> f = metadataOperands(arg);
                if (f.size() < 2 || !isString(f[1], "air.sampler") || !LLVMIsAConstantInt(f[0])) continue;
                const long index = metadataFieldAfter(f, "air.location_index", 1), count = metadataFieldAfter(f, "air.location_index", 2);
                const unsigned long long p = LLVMConstIntGetZExtValue(f[0]);
                if (index < 0 || p >= LLVMCountParams(entry.function)) continue;
                LLVMValueRef param = LLVMGetParam(entry.function, (unsigned)p);
                if (argumentNamed(f, kComparingArgument)) hidden[index] = param;
                else if (count <= 1) samplers[param] = {arg, index};
                for (long k = index; k < index + (count > 0 ? count : 1) && k < kSamplerCount; k++) used[k] = true;
            }
            std::map<LLVMValueRef, long> needed;
            for (const LevelCompare &c : compares) {
                if (LLVMGetBasicBlockParent(LLVMGetInstructionParent(c.call)) != entry.function) continue;
                LLVMValueRef param = samplerOf(LLVMGetOperand(c.call, 1));
                auto at = samplers.find(param);
                if (at == samplers.end() || at->second.index >= kHiddenSampler) continue;
                const long place = at->second.index + kHiddenSampler;
                if (hidden.count(place)) out[param] = hidden[place];
                else if (!used[place]) needed[param] = place;
            }
            if (needed.empty()) continue;
            const unsigned params = LLVMCountParams(entry.function);
            std::vector<unsigned> own;  // the parameters' numbers: the new function's have the same
            std::vector<LLVMValueRef> args = entry.args;
            std::vector<LLVMTypeRef> types(params);
            LLVMGetParamTypes(LLVMGetElementType(LLVMTypeOf(entry.function)), types.data());
            for (auto &n : needed) {
                std::vector<LLVMValueRef> f = metadataOperands(samplers[n.first].argument);
                own.push_back((unsigned)LLVMConstIntGetZExtValue(f[0]));
                f[0] = g.c32((unsigned)types.size());
                for (size_t k = 1; k + 1 < f.size(); k++) {
                    if (isString(f[k], "air.location_index")) f[k + 1] = g.c32((unsigned)n.second);
                    if (isString(f[k], "air.arg_name")) f[k + 1] = LLVMMDStringInContext(g.context, kComparingArgument, sizeof kComparingArgument - 1);
                }
                args.push_back(LLVMMDNodeInContext(g.context, f.data(), (unsigned)f.size()));
                types.push_back(LLVMTypeOf(n.first));
            }
            LLVMValueRef rebuilt = rebuildWithTypes(module, entry.function, types, ".nvcs");
            if (!updateEntryPoint(g, entry.node, rebuilt, args)) continue;
            for (size_t k = 0; k < own.size(); k++) {
                LLVMValueRef made = LLVMGetParam(rebuilt, params + (unsigned)k);
                LLVMSetValueName(made, kComparingArgument);
                out[LLVMGetParam(rebuilt, own[k])] = made;
            }
        }
    return out;
}
static unsigned compareAtLevels(LLVMModuleRef module, Gen &g) {
    if (levelCompares(module, g).empty()) return 0;
    foldCompares(module, g);
    const std::vector<LevelCompare> compares = levelCompares(module, g);
    const std::map<LLVMValueRef, LLVMValueRef> hidden = hiddenSamplers(module, g, compares);
    LLVMTypeRef f32 = LLVMFloatTypeInContext(g.context);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    unsigned fixed = 0;
    for (const LevelCompare &c : compares) {
        float highest = INFINITY;  // the app's sampler keeps its own
        LLVMValueRef given = LLVMGetOperand(c.call, 1);
        auto at = hidden.find(samplerOf(given));
        LLVMValueRef sampler = at != hidden.end() ? at->second : comparingSampler(module, g, given, &highest);
        const bool isClamped = highest < fromHalf(kSwitchedHighest);
        if (!sampler || (c.isBias && isClamped)) continue;
        bool offset = false;
        if (!constantTexelOffset(c.call, c.layout.offsetFlag, &offset)) offset = true;
        LLVMPositionBuilderBefore(b, c.call);
        LLVMValueRef level = c.layout.levelFlag >= 0 ? LLVMGetOperand(c.call, c.layout.levelFlag + 1) : gradientLevel(g, b, c);
        if (isClamped) {
            LLVMValueRef most = LLVMConstReal(f32, highest);
            level = LLVMBuildSelect(b, LLVMBuildFCmp(b, LLVMRealOLT, level, most, ""), level, most, "");
        }
        LLVMValueRef value = compareWithLevel(g, b, c.call, *c.form, c.layout, offset, sampler, level, c.isBias ? "bias" : "lod");
        LLVMReplaceAllUsesWith(c.call, value);
        LLVMInstructionEraseFromParent(c.call);
        fixed++;
    }
    LLVMDisposeBuilder(b);
    return fixed;
}

// ---- clz and ctz of a constant 0 ------------------------------------------------------------------------------------
// The library's clz/ctz are undefined at 0, which the optimizer folds to garbage for a constant 0 (Metal's is the
// width): every llvm.ctlz/cttz asks for the defined result, which the hardware gives anyway. NVAIR_COUNT_ZERO_FIX.
// (n01)
static unsigned defineCountOfZero(LLVMModuleRef module, Gen &g) {
    unsigned fixed = 0;
    LLVMValueRef yes = LLVMConstInt(g.i1, 1, 0), no = LLVMConstInt(g.i1, 0, 0);
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (strncmp(name, "llvm.ctlz.", 10) && strncmp(name, "llvm.cttz.", 10)) continue;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef call = LLVMIsACallInst(LLVMGetUser(u));
            if (!call || LLVMGetNumOperands(call) != 3 || LLVMGetOperand(call, 2) != f || LLVMGetOperand(call, 1) != yes) continue;
            LLVMSetOperand(call, 1, no);
            fixed++;
        }
    }
    return fixed;
}

// ---- private arrays of bytes and halfwords done on 32-bit words (IntelAdapter's widenNarrowPrivateArrays) -----------
// The back end forwarded a stored word to a narrow load from a private uchar/ushort array without masking it: each such
// load's value is masked to its width through the opaque min. NVAIR_NARROW_PRIVATE_ARRAY_FIX (i47, n02);
// NVAIR_PRIVATE_ARRAY_WORDS=1 brings back the older i32-array form, which was layout-sensitive.
// ANGLE writes GLSL arrays as metal::array, a struct around the array that the private-array fixes don't match: such an
// alloca becomes the array itself, before them. NVAIR_ARRAY_STRUCT_FIX. (n44, n45, n46)
static unsigned unwrapArrayStructs(LLVMModuleRef module, Gen &g) {
    enum { kStructKind = 10, kArrayKind = 11 };
    std::vector<LLVMValueRef> allocas;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                if (LLVMIsAAllocaInst(inst)) allocas.push_back(inst);
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef alloca : allocas) {
        LLVMTypeRef wrapper = LLVMGetAllocatedType(alloca);
        if (LLVMGetTypeKind(wrapper) != kStructKind || LLVMCountStructElementTypes(wrapper) != 1) continue;
        LLVMTypeRef array;
        LLVMGetStructElementTypes(wrapper, &array);
        if (LLVMGetTypeKind(array) != kArrayKind) continue;
        // the GEPs that step into the array: (s, 0, 0, ...) with constant zeros
        std::vector<LLVMValueRef> geps;
        for (LLVMUseRef u = LLVMGetFirstUse(alloca); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef gep = LLVMGetUser(u);
            if (LLVMIsAGetElementPtrInst(gep) && LLVMGetOperand(gep, 0) == alloca && LLVMGetNumOperands(gep) >= 3 &&
                LLVMIsAConstantInt(LLVMGetOperand(gep, 1)) && !LLVMConstIntGetZExtValue(LLVMGetOperand(gep, 1)) &&
                LLVMIsAConstantInt(LLVMGetOperand(gep, 2)) && !LLVMConstIntGetZExtValue(LLVMGetOperand(gep, 2)))
                geps.push_back(gep);
        }
        if (geps.empty()) continue;
        if (!b) b = LLVMCreateBuilderInContext(g.context);
        LLVMPositionBuilderBefore(b, alloca);
        LLVMValueRef plain = LLVMBuildAlloca(b, array, "");
        LLVMSetAlignment(plain, LLVMGetAlignment(alloca));
        for (LLVMValueRef gep : geps) {
            unsigned n = LLVMGetNumOperands(gep);
            LLVMValueRef replacement = plain;  // (s, 0, 0): the array
            if (n > 3) {
                std::vector<LLVMValueRef> indices;
                indices.push_back(LLVMGetOperand(gep, 1));
                for (unsigned i = 3; i < n; i++) indices.push_back(LLVMGetOperand(gep, i));
                LLVMPositionBuilderBefore(b, gep);
                replacement = LLVMBuildGEP(b, plain, indices.data(), (unsigned)indices.size(), "");
            }
            LLVMReplaceAllUsesWith(gep, replacement);
            LLVMInstructionEraseFromParent(gep);
        }
        if (LLVMGetFirstUse(alloca)) {  // the rest see the same memory through the struct's pointer type
            LLVMPositionBuilderBefore(b, alloca);
            LLVMReplaceAllUsesWith(alloca, LLVMBuildBitCast(b, plain, LLVMTypeOf(alloca), ""));
        }
        LLVMInstructionEraseFromParent(alloca);
        fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

static unsigned widenNarrowPrivateArrays(LLVMModuleRef module, Gen &g) {
    enum { kArrayKind = 11 };
    std::vector<LLVMValueRef> allocas;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                if (LLVMIsAAllocaInst(inst)) allocas.push_back(inst);
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef alloca : allocas) {
        LLVMTypeRef array = LLVMGetAllocatedType(alloca);
        if (LLVMGetTypeKind(array) != kArrayKind) continue;
        LLVMTypeRef element = LLVMGetElementType(array);
        if (LLVMGetTypeKind(element) != LLVMIntegerTypeKind) continue;
        unsigned width = LLVMGetIntTypeWidth(element), length = LLVMGetArrayLength(array);
        if ((width != 8 && width != 16) || length < 1 || length > 64) continue;
        // every use: GEP alloca, 0, i (two indices, the first 0) whose users are loads / stores of the element type
        std::vector<LLVMValueRef> geps;
        bool plain = true;
        for (LLVMUseRef u = LLVMGetFirstUse(alloca); u && plain; u = LLVMGetNextUse(u)) {
            LLVMValueRef gep = LLVMGetUser(u);
            if (!LLVMIsAGetElementPtrInst(gep) || LLVMGetOperand(gep, 0) != alloca || LLVMGetNumOperands(gep) != 3 ||
                !LLVMIsAConstantInt(LLVMGetOperand(gep, 1)) || LLVMConstIntGetZExtValue(LLVMGetOperand(gep, 1)) != 0) { plain = false; break; }
            for (LLVMUseRef v = LLVMGetFirstUse(gep); v && plain; v = LLVMGetNextUse(v)) {
                LLVMValueRef user = LLVMGetUser(v);
                if (LLVMIsALoadInst(user)) plain = LLVMTypeOf(user) == element;
                else if (LLVMIsAStoreInst(user)) plain = LLVMGetOperand(user, 1) == gep && LLVMTypeOf(LLVMGetOperand(user, 0)) == element;
                else plain = false;
            }
            geps.push_back(gep);
        }
        if (!plain || geps.empty()) continue;
        if (!getenv("NVAIR_PRIVATE_ARRAY_WORDS")) {  // keep the byte array, each load's value masked (see above)
            if (!b) b = LLVMCreateBuilderInContext(g.context);
            for (LLVMValueRef gep : geps) {
                std::vector<LLVMValueRef> loads;
                for (LLVMUseRef v = LLVMGetFirstUse(gep); v; v = LLVMGetNextUse(v))
                    if (LLVMIsALoadInst(LLVMGetUser(v))) loads.push_back(LLVMGetUser(v));
                for (LLVMValueRef load : loads) {
                    LLVMUseRef first = LLVMGetFirstUse(load);  // already masked by an earlier run: zext feeding the min
                    LLVMValueRef u0 = first ? LLVMGetUser(first) : nullptr;
                    if (u0 && LLVMIsAInstruction(u0) && LLVMGetInstructionOpcode(u0) == LLVMZExt && LLVMGetFirstUse(u0) &&
                        LLVMIsACallInst(LLVMGetUser(LLVMGetFirstUse(u0))))
                        continue;
                    LLVMValueRef next = LLVMGetNextInstruction(load);
                    if (!next) continue;
                    LLVMPositionBuilderBefore(b, next);
                    LLVMValueRef z = LLVMBuildZExt(b, load, g.i32, "");
                    LLVMValueRef m = g.opaqueMin(b, z, g.c32(~0u));
                    LLVMValueRef t = LLVMBuildTrunc(b, LLVMBuildAnd(b, m, g.c32(width == 8 ? 0xffu : 0xffffu), ""), element, "");
                    LLVMReplaceAllUsesWith(load, t);
                    LLVMSetOperand(z, 0, load);
                }
            }
            fixed++;
            continue;
        }
        if (!b) b = LLVMCreateBuilderInContext(g.context);
        LLVMPositionBuilderBefore(b, alloca);
        LLVMValueRef wide = LLVMBuildAlloca(b, LLVMArrayType(g.i32, length), "");
        LLVMSetAlignment(wide, 4);
        for (LLVMValueRef gep : geps) {
            LLVMPositionBuilderBefore(b, gep);
            LLVMValueRef indices[2] = {LLVMGetOperand(gep, 1), LLVMGetOperand(gep, 2)};
            LLVMValueRef slot = LLVMBuildGEP(b, wide, indices, 2, "");
            std::vector<LLVMValueRef> users;
            for (LLVMUseRef v = LLVMGetFirstUse(gep); v; v = LLVMGetNextUse(v)) users.push_back(LLVMGetUser(v));
            for (LLVMValueRef user : users) {
                LLVMPositionBuilderBefore(b, user);
                if (LLVMIsALoadInst(user)) {
                    LLVMValueRef word = LLVMBuildLoad(b, slot, "");
                    LLVMReplaceAllUsesWith(user, LLVMBuildTrunc(b, word, element, ""));
                } else {
                    LLVMBuildStore(b, LLVMBuildZExt(b, LLVMGetOperand(user, 0), g.i32, ""), slot);
                }
                LLVMInstructionEraseFromParent(user);
            }
            LLVMInstructionEraseFromParent(gep);
        }
        LLVMInstructionEraseFromParent(alloca);
        fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- device loads in fragment functions at a negative 32-bit index --------------------------------------------------
// Kepler faults on a load outside every buffer (a later command buffer fails), and helper lanes of ANGLE's PBO-upload
// shaders compute wrapped indices: in fragment modules a 32-bit index with its top bit set, beyond any buffer on a 2 GB
// card, reads element 0 instead. A signed one only from the start of a buffer argument: from a pointer into a buffer
// (row[x - 1]) a negative index is right. NVAIR_FRAGMENT_LOAD_GUARD. (n07, n77)
enum { kGuardAnd = 23, kGuardXor = 25, kPointerKind = 12 };  // LLVM-C's LLVMAnd, LLVMXor, LLVMPointerTypeKind
static bool guardedIndex(LLVMValueRef x) {  // x & ~(x >> 31), as this pass writes it
    if (!LLVMIsAInstruction(x) || LLVMGetInstructionOpcode(x) != kGuardAnd) return false;
    LLVMValueRef m = LLVMGetOperand(x, 1);
    return LLVMIsAInstruction(m) && LLVMGetInstructionOpcode(m) == kGuardXor;
}
static unsigned guardFragmentLoads(LLVMModuleRef module, Gen &g) {
    if (!LLVMGetNamedMetadataNumOperands(module, "air.fragment")) return 0;
    std::set<LLVMValueRef> arguments;  // the entry points' own: a function's that isn't inlined can point anywhere
    for (EntryPoint &entry : entryPoints(module, "air.fragment"))
        for (unsigned i = 0; i < LLVMCountParams(entry.function); i++) arguments.insert(LLVMGetParam(entry.function, i));
    std::vector<LLVMValueRef> loads;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                if (LLVMIsALoadInst(inst)) loads.push_back(inst);
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef load : loads) {
        LLVMValueRef gep = LLVMGetOperand(load, 0);
        if (!LLVMIsAGetElementPtrInst(gep)) continue;
        LLVMTypeRef pt = LLVMTypeOf(gep);
        if (LLVMGetTypeKind(pt) != kPointerKind || LLVMGetPointerAddressSpace(pt) != 1) continue;  // device memory
        unsigned n = LLVMGetNumOperands(gep);
        LLVMValueRef index = LLVMGetOperand(gep, n - 1);
        if (!LLVMIsAInstruction(index)) continue;
        unsigned op = LLVMGetInstructionOpcode(index);
        if (op != LLVMZExt && (op != LLVMSExt || !arguments.count(LLVMGetOperand(gep, 0)))) continue;
        LLVMValueRef x = LLVMGetOperand(index, 0);
        if (!isInt(LLVMTypeOf(x), 32) || LLVMIsAConstantInt(x) || guardedIndex(x)) continue;
        if (!b) b = LLVMCreateBuilderInContext(g.context);
        LLVMPositionBuilderBefore(b, gep);  // a cast of its own: the shader can use the other one for more than this address (n77)
        LLVMValueRef keep = LLVMBuildXor(b, LLVMBuildAShr(b, x, g.c32(31), ""), g.c32(~0u), ""), kept = LLVMBuildAnd(b, x, keep, "");
        LLVMSetOperand(gep, n - 1, op == LLVMZExt ? LLVMBuildZExt(b, kept, LLVMTypeOf(index), "") : LLVMBuildSExt(b, kept, LLVMTypeOf(index), ""));
        fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- discard_fragment as demote-to-helper ---------------------------------------------------------------------------
// The plugin ends a discarded lane, so its quad's later derivatives are 0, where Metal 2.3 and WGSL keep it as a
// helper: a discard sets a flag, the lane runs on with its stores skipped, and is discarded on return.
// NVAIR_DEMOTE_DISCARD. (n10)
static LLVMValueRef calledFunction(LLVMValueRef call) {
    LLVMValueRef callee = LLVMGetCalledValue(call);
    return callee && LLVMIsAConstant(callee) && LLVMGetValueName(callee) ? callee : nullptr;
}
static bool needsHelpers(const char *name) {
    return startsWith(name, "air.dfdx") || startsWith(name, "air.dfdy") || startsWith(name, "air.fwidth") ||
           startsWith(name, "air.sample_texture") || startsWith(name, "air.quad_") || startsWith(name, "air.simd_");
}
static bool pointsTo(LLVMTypeRef type, unsigned addressSpace) {
    return LLVMGetTypeKind(type) == kPointerKind && LLVMGetPointerAddressSpace(type) == addressSpace;
}
static bool sideEffect(LLVMValueRef inst) {
    if (LLVMIsAStoreInst(inst)) return pointsTo(LLVMTypeOf(LLVMGetOperand(inst, 1)), 1);
    if (!LLVMIsACallInst(inst)) return false;
    LLVMValueRef f = calledFunction(inst);
    const char *name = f ? LLVMGetValueName(f) : "";
    if (startsWith(name, "llvm.mem")) return pointsTo(LLVMTypeOf(LLVMGetOperand(inst, 0)), 1);  // a struct written whole (n78)
    return (startsWith(name, "air.atomic.") && !strstr(name, "fence")) || startsWith(name, "air.write_texture") ||
           startsWith(name, "llvm.nvvm.atomic.") || (startsWith(name, "nvair.air.atomic_") && !strstr(name, "atomic_load"));  // on a texture, by now
}
// The shader's own functions that write, themselves or through another one
static std::set<LLVMValueRef> writingFunctions(LLVMModuleRef module) {
    std::set<LLVMValueRef> found;
    for (size_t before = ~(size_t)0; before != found.size();) {  // callees come first in Metal's modules: mostly two rounds
        before = found.size();
        for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
            if (LLVMIsDeclaration(f) || startsWith(LLVMGetValueName(f), "air.") || startsWith(LLVMGetValueName(f), "nvair.") || found.count(f)) continue;
            bool writes = false;
            for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb && !writes; bb = LLVMGetNextBasicBlock(bb))
                for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst && !writes; inst = LLVMGetNextInstruction(inst))
                    writes = sideEffect(inst) || (LLVMIsACallInst(inst) && found.count(calledFunction(inst)));
            if (writes) found.insert(f);
        }
    }
    return found;
}
// Whether a call of it can be left out: it gives nothing back, by value or through a private pointer
static bool onlyWrites(LLVMValueRef call) {
    bool only = LLVMGetTypeKind(LLVMTypeOf(call)) == 0;  // LLVMVoidTypeKind
    for (unsigned i = 0; i < LLVMGetNumArgOperands(call); i++) only &= !pointsTo(LLVMTypeOf(LLVMGetOperand(call, i)), 0);
    return only;
}
// The blocks that `next` leads to from a block, over the allowed ones
static std::vector<bool> reached(const std::vector<std::vector<unsigned>> &next, unsigned from, const std::vector<bool> &allowed) {
    std::vector<bool> found(next.size());
    for (std::vector<unsigned> work(1, from); !work.empty();) {
        const unsigned block = work.back();
        work.pop_back();
        for (unsigned to : next[block])
            if (allowed[to] && !found[to]) found[to] = true, work.push_back(to);
    }
    return found;
}
// A function's blocks by number, for the question which ones can run after an instruction's
struct Flow {
    std::map<LLVMBasicBlockRef, unsigned> number;
    std::vector<std::vector<unsigned>> next;
    explicit Flow(LLVMValueRef f) {
        unsigned count = 0;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb)) number[bb] = count++;
        next.resize(count);
        for (auto &entry : number)
            if (LLVMValueRef term = LLVMGetBasicBlockTerminator(entry.first))
                for (unsigned i = 0, n = LLVMGetNumSuccessors(term); i < n; i++) next[entry.second].push_back(number[LLVMGetSuccessor(term, i)]);
    }
    unsigned of(LLVMValueRef inst) const { return number.at(LLVMGetInstructionParent(inst)); }
    std::vector<bool> after(LLVMValueRef inst) const { return reached(next, of(inst), std::vector<bool>(next.size(), true)); }  // its own block too when that one is in a loop
};
// Whether demoting these discards helps and can't hurt: something after one of them needs the quad's other lanes, and no
// discarded lane can be kept in a loop, by a discard that was its way out or by the result of a write that it skips (n78).
static bool worthDemoting(LLVMValueRef f, const std::vector<LLVMValueRef> &discards, const std::vector<LLVMValueRef> &effects) {
    auto needs = [](LLVMValueRef inst) {
        LLVMValueRef callee = LLVMIsACallInst(inst) ? calledFunction(inst) : nullptr;
        return callee && needsHelpers(LLVMGetValueName(callee));
    };
    const Flow flow(f);
    std::vector<bool> needing(flow.next.size()), later(flow.next.size());
    for (auto &entry : flow.number)
        for (LLVMValueRef inst = LLVMGetFirstInstruction(entry.first); inst && !needing[entry.second]; inst = LLVMGetNextInstruction(inst))
            needing[entry.second] = needs(inst);
    bool helpers = false;
    for (LLVMValueRef d : discards) {
        const std::vector<bool> after = flow.after(d);
        if (after[flow.of(d)]) return false;
        for (LLVMValueRef inst = LLVMGetNextInstruction(d); inst && !helpers; inst = LLVMGetNextInstruction(inst)) helpers = needs(inst);
        for (size_t i = 0; i < after.size(); i++) helpers = helpers || (after[i] && needing[i]), later[i] = later[i] || after[i];
    }
    for (LLVMValueRef e : effects)
        if (helpers && later[flow.of(e)] && LLVMGetFirstUse(e) && flow.after(e)[flow.of(e)]) return false;
    return helpers;
}
// nvair.guard(i1 demoted, operands...): the store or call when demoted is false (undef / nothing otherwise)
static void guardInstruction(Gen &g, LLVMBuilderRef b, LLVMValueRef inst, LLVMValueRef flag, bool hidden) {
    bool store = LLVMIsAStoreInst(inst);
    unsigned n = store ? 2 : LLVMGetNumArgOperands(inst);
    std::vector<LLVMTypeRef> types(1, g.i1);
    std::vector<LLVMValueRef> args;
    LLVMPositionBuilderBefore(b, inst);
    LLVMValueRef demoted = LLVMBuildLoad(b, flag, "");
    if (hidden) demoted = LLVMBuildICmp(b, LLVMIntNE, g.opaqueMin(b, LLVMBuildZExt(b, demoted, g.i32, ""), g.c32(~0u)), g.c32(0), "");
    args.push_back(demoted);
    for (unsigned i = 0; i < n; i++) types.push_back(LLVMTypeOf(LLVMGetOperand(inst, i))), args.push_back(LLVMGetOperand(inst, i));
    LLVMTypeRef ret = store ? LLVMVoidTypeInContext(g.context) : LLVMTypeOf(inst);
    LLVMValueRef f = LLVMAddFunction(g.module, "nvair.guard", LLVMFunctionType(ret, types.data(), (unsigned)types.size(), 0));
    markInline(g.context, f);
    LLVMBuilderRef fb = LLVMCreateBuilderInContext(g.context);
    LLVMBasicBlockRef entry = LLVMAppendBasicBlockInContext(g.context, f, ""), run = LLVMAppendBasicBlockInContext(g.context, f, ""),
                      skip = LLVMAppendBasicBlockInContext(g.context, f, "");
    LLVMPositionBuilderAtEnd(fb, entry);
    LLVMBuildCondBr(fb, LLVMGetParam(f, 0), skip, run);
    LLVMPositionBuilderAtEnd(fb, run);
    bool isVoid = LLVMGetTypeKind(ret) == 0;  // LLVMVoidTypeKind
    if (store) {
        LLVMValueRef st = LLVMBuildStore(fb, LLVMGetParam(f, 1), LLVMGetParam(f, 2));
        if (unsigned align = LLVMGetAlignment(inst)) LLVMSetAlignment(st, align);
        LLVMSetVolatile(st, LLVMGetVolatile(inst));
        LLVMBuildRetVoid(fb);
    } else {
        std::vector<LLVMValueRef> params;
        for (unsigned i = 0; i < n; i++)  // constants as they are: memcpy's alignment must be one
            params.push_back(LLVMIsAConstantInt(LLVMGetOperand(inst, i)) ? LLVMGetOperand(inst, i) : LLVMGetParam(f, i + 1));
        LLVMValueRef r = LLVMBuildCall(fb, LLVMGetCalledValue(inst), params.data(), n, "");
        if (isVoid) LLVMBuildRetVoid(fb); else LLVMBuildRet(fb, r);
    }
    LLVMPositionBuilderAtEnd(fb, skip);
    if (isVoid) LLVMBuildRetVoid(fb); else LLVMBuildRet(fb, LLVMGetUndef(ret));
    LLVMDisposeBuilder(fb);
    LLVMValueRef call = LLVMBuildCall(b, f, args.data(), (unsigned)args.size(), "");
    if (!isVoid) LLVMReplaceAllUsesWith(inst, call);
    LLVMInstructionEraseFromParent(inst);
}
static unsigned demoteDiscards(LLVMModuleRef module, Gen &g) {
    LLVMValueRef discard = LLVMGetNamedFunction(module, "air.discard_fragment");
    if (!discard || !LLVMGetNamedMetadataNumOperands(module, "air.fragment")) return 0;
    unsigned demoted = 0;
    LLVMValueRef exitHelper = nullptr;
    const std::set<LLVMValueRef> writing = writingFunctions(module);
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *fname = LLVMGetValueName(f);
        if (LLVMIsDeclaration(f) || startsWith(fname, "air.") || startsWith(fname, "nvair.")) continue;
        std::vector<LLVMValueRef> discards, effects, returns;
        bool unsure = false;  // calls a function that writes and gives something back: left as it is
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMIsAReturnInst(inst)) returns.push_back(inst);
                else if (sideEffect(inst)) effects.push_back(inst);
                else if (LLVMIsACallInst(inst)) {
                    LLVMValueRef callee = calledFunction(inst);
                    if (callee == discard) discards.push_back(inst);
                    else if (writing.count(callee)) onlyWrites(inst) ? effects.push_back(inst) : (void)(unsure = true);
                }
            }
        if (discards.empty() || returns.empty() || unsure) continue;
        bool killing = false;  // a front end that ends the lane itself (unreachable after the call)
        for (LLVMValueRef d : discards) {
            LLVMValueRef next = LLVMGetNextInstruction(d);
            killing |= next && LLVMIsAUnreachableInst(next);
        }
        if (killing || !worthDemoting(f, discards, effects)) continue;
        if (!exitHelper) {  // nvair.demote_exit(i1 demoted): discard_fragment (the lane ends) when demoted
            LLVMTypeRef params[1] = {g.i1};
            exitHelper = LLVMAddFunction(module, "nvair.demote_exit", LLVMFunctionType(LLVMVoidTypeInContext(g.context), params, 1, 0));
            markInline(g.context, exitHelper);
            LLVMBuilderRef fb = LLVMCreateBuilderInContext(g.context);
            LLVMBasicBlockRef entry = LLVMAppendBasicBlockInContext(g.context, exitHelper, ""),
                              kill = LLVMAppendBasicBlockInContext(g.context, exitHelper, ""),
                              done = LLVMAppendBasicBlockInContext(g.context, exitHelper, "");
            LLVMPositionBuilderAtEnd(fb, entry);
            LLVMBuildCondBr(fb, LLVMGetParam(exitHelper, 0), kill, done);
            LLVMPositionBuilderAtEnd(fb, kill);
            LLVMBuildCall(fb, discard, nullptr, 0, "");
            LLVMBuildUnreachable(fb);
            LLVMPositionBuilderAtEnd(fb, done);
            LLVMBuildRetVoid(fb);
            LLVMDisposeBuilder(fb);
        }
        LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
        LLVMPositionBuilderBefore(b, LLVMGetFirstInstruction(LLVMGetEntryBasicBlock(f)));
        LLVMValueRef flag = LLVMBuildAlloca(b, g.i1, "nvair.demoted");
        LLVMBuildStore(b, LLVMConstInt(g.i1, 0, 0), flag);
        for (LLVMValueRef d : discards) {
            LLVMPositionBuilderBefore(b, d);
            LLVMBuildStore(b, LLVMConstInt(g.i1, 1, 0), flag);
            LLVMInstructionEraseFromParent(d);
        }
        // The flag is an or of all discards so far, which GVN takes apart at each guard: with many of them its time grows with their cube
        for (LLVMValueRef e : effects) guardInstruction(g, b, e, flag, effects.size() > 32);
        for (LLVMValueRef r : returns) {
            LLVMPositionBuilderBefore(b, r);
            LLVMValueRef args[1] = {LLVMBuildLoad(b, flag, "")};
            LLVMBuildCall(b, exitHelper, args, 1, "");
        }
        LLVMDisposeBuilder(b);
        demoted += (unsigned)discards.size();
        if (logging()) fprintf(stderr, "[nvair] %s: %zu discard(s) demoted to helpers, %zu side effect(s) guarded\n", fname, discards.size(), effects.size());
    }
    return demoted;
}

// ---- 32-bit products of 16-bit factors ------------------------------------------------------------------------------
// With both factors known to fit in 16 bits the back end took the product's top bit for clear (and an or with a product
// for an add): one factor, and a product an or uses, go through the opaque min. NVAIR_NARROW_MULTIPLY_FIX (n03);
// products of a narrow value and a wide constant reach their users the same way, NVAIR_WIDE_CONSTANT_PRODUCT_FIX (n42).
enum { LLVMMul = 12, LLVMAnd = 23, LLVMOr = 24, LLVMXor = 25, LLVMSelect = 46 };
// Known to fit in 16 bits: a constant up to 0xffff, a zero-extended byte or halfword, an and with such a value, an or /
// xor / select of two such values, a shift right by 16 or more (what LLVM leaves of ushort casts, masks and | 0x8000).
static bool narrowFactor(LLVMValueRef v, int depth = 0) {
    if (LLVMIsAConstantInt(v)) return LLVMConstIntGetZExtValue(v) <= 0xffffu;
    if (depth > 4 || !LLVMIsAInstruction(v)) return false;
    switch (LLVMGetInstructionOpcode(v)) {
        case LLVMZExt: {
            LLVMTypeRef from = LLVMTypeOf(LLVMGetOperand(v, 0));
            return LLVMGetTypeKind(from) == LLVMIntegerTypeKind && LLVMGetIntTypeWidth(from) <= 16;
        }
        case LLVMAnd: return narrowFactor(LLVMGetOperand(v, 0), depth + 1) || narrowFactor(LLVMGetOperand(v, 1), depth + 1);
        case LLVMOr: case LLVMXor: return narrowFactor(LLVMGetOperand(v, 0), depth + 1) && narrowFactor(LLVMGetOperand(v, 1), depth + 1);
        case LLVMSelect: return narrowFactor(LLVMGetOperand(v, 1), depth + 1) && narrowFactor(LLVMGetOperand(v, 2), depth + 1);
        case LLVMLShr: {
            LLVMValueRef amount = LLVMGetOperand(v, 1);
            return isInt(LLVMTypeOf(v), 32) && LLVMIsAConstantInt(amount) && LLVMConstIntGetZExtValue(amount) >= 16;
        }
        default: return false;
    }
}
static unsigned hideNarrowProducts(LLVMModuleRef module, Gen &g) {
    bool wideConstants = !disabled("NVAIR_WIDE_CONSTANT_PRODUCT_FIX");
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (LLVMIsDeclaration(f) || !strncmp(LLVMGetValueName(f), "nvair.", 6)) continue;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMGetInstructionOpcode(inst) != LLVMMul || !isInt(LLVMTypeOf(inst), 32)) continue;
                // a product an or uses: the or gets it through the opaque min (its bits can't be taken for disjoint)
                std::vector<LLVMValueRef> ors;
                for (LLVMUseRef u = LLVMGetFirstUse(inst); u; u = LLVMGetNextUse(u)) {
                    LLVMValueRef user = LLVMGetUser(u);
                    if (LLVMIsAInstruction(user) && LLVMGetInstructionOpcode(user) == LLVMOr) ors.push_back(user);
                }
                if (!ors.empty()) {
                    if (!b) b = LLVMCreateBuilderInContext(g.context);
                    LLVMValueRef next = LLVMGetNextInstruction(inst);
                    if (next) LLVMPositionBuilderBefore(b, next);
                    LLVMValueRef hidden = g.opaqueMin(b, inst, g.c32(~0u));
                    for (LLVMValueRef user : ors)
                        for (unsigned i = 0; i < 2; i++)
                            if (LLVMGetOperand(user, i) == inst) LLVMSetOperand(user, i, hidden);
                    fixed++;
                    inst = hidden;  // continue after it
                    continue;
                }
                LLVMValueRef x = LLVMGetOperand(inst, 0), y = LLVMGetOperand(inst, 1);
                // a narrow factor times a constant wider than 16 bits: the product reaches its users through the opaque min
                if (wideConstants && LLVMIsAConstantInt(y) && LLVMConstIntGetZExtValue(y) > 0xffffu && !LLVMIsAConstantInt(x) &&
                    narrowFactor(x)) {
                    LLVMValueRef next = LLVMGetNextInstruction(inst);
                    if (!next) continue;
                    if (!b) b = LLVMCreateBuilderInContext(g.context);
                    LLVMPositionBuilderBefore(b, next);
                    LLVMValueRef hidden = g.opaqueMin(b, inst, g.c32(~0u));
                    LLVMReplaceAllUsesWith(inst, hidden);
                    LLVMSetOperand(hidden, 0, inst);
                    fixed++;
                    inst = hidden;  // continue after it
                    continue;
                }
                if (!narrowFactor(x) || !narrowFactor(y) || LLVMIsAConstantInt(x)) continue;
                if (!b) b = LLVMCreateBuilderInContext(g.context);
                LLVMPositionBuilderBefore(b, inst);
                LLVMValueRef hidden = g.opaqueMin(b, x, g.c32(~0u));
                LLVMSetOperand(inst, 0, hidden);
                fixed++;
            }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- entry points and hidden buffer arguments (texture atomics, depth channels) -------------------------------------
extern "C" void functionCopyAttributesFrom(void *function, const void *source) asm("__ZN4llvm8Function18copyAttributesFromEPKNS_11GlobalValueE");
extern "C" void basicBlockInsertInto(void *block, void *function, void *before) asm("__ZN4llvm10BasicBlock10insertIntoEPNS_8FunctionEPS0_");
extern "C" LLVMBasicBlockRef LLVMInsertBasicBlockInContext(LLVMContextRef, LLVMBasicBlockRef, const char *);
extern "C" int LLVMValueIsBasicBlock(LLVMValueRef);
extern "C" LLVMValueRef LLVMBasicBlockAsValue(LLVMBasicBlockRef);
extern "C" LLVMBasicBlockRef LLVMValueAsBasicBlock(LLVMValueRef);

// Hidden buffer indices are taken from 30 down over the indices an entry point leaves free; vertex functions keep 0-16
// for vertex buffers. LegacyMetalCompat/Kepler.m counts them the same way from the pipeline's reflection.
enum { kBufferIndexCount = 31, kHighestHiddenBuffer = 30, kLowestVertexHiddenBuffer = 17 };
static int lowestHiddenBuffer(const char *list) { return !strcmp(list, "air.vertex") ? kLowestVertexHiddenBuffer : 0; }

static long metadataFieldAfter(const std::vector<LLVMValueRef> &f, const char *key, unsigned skip = 1) {
    for (size_t k = 0; k + skip < f.size(); k++)
        if (isString(f[k], key) && LLVMIsAConstantInt(f[k + skip])) return (long)LLVMConstIntGetZExtValue(f[k + skip]);
    return -1;
}
static bool isBufferArgument(const std::vector<LLVMValueRef> &f) {
    return isString(f[1], "air.buffer") || isString(f[1], "air.indirect_buffer");
}
static void markBufferIndices(const std::vector<LLVMValueRef> &f, bool used[kBufferIndexCount]) {
    long index = metadataFieldAfter(f, "air.location_index"), count = metadataFieldAfter(f, "air.location_index", 2);
    for (long k = 0; index >= 0 && k < (count > 0 ? count : 1); k++)
        if (index + k < kBufferIndexCount) used[index + k] = true;
}
// The highest free buffer index at or below `start`, or -1 if there is none down to `lowest`.
static int freeBufferIndex(const bool used[kBufferIndexCount], int start, int lowest) {
    while (start >= lowest && used[start]) start--;
    return start >= lowest ? start : -1;
}

// The entry point again with parameters of the given types (its own first, perhaps in another address space, then new
// ones); the body and the uses of the parameters whose type stays move over. The old function stays, empty, renamed
// with `suffix`: the plugin keeps pointers to it.
static LLVMValueRef rebuildWithTypes(LLVMModuleRef module, LLVMValueRef function, std::vector<LLVMTypeRef> &types, const char *suffix) {
    LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(function));
    std::string name = LLVMGetValueName(function);
    LLVMSetValueName(function, (name + suffix).c_str());
    LLVMValueRef rebuilt = LLVMAddFunction(module, name.c_str(),
        LLVMFunctionType(LLVMGetReturnType(type), types.data(), (unsigned)types.size(), LLVMIsFunctionVarArg(type)));
    LLVMSetLinkage(rebuilt, LLVMGetLinkage(function));
    functionCopyAttributesFrom(rebuilt, function);
    for (unsigned p = 0; p < LLVMCountParams(function); p++) {
        LLVMValueRef from = LLVMGetParam(function, p), to = LLVMGetParam(rebuilt, p);
        LLVMSetValueName(to, LLVMGetValueName(from));
        if (LLVMTypeOf(from) == LLVMTypeOf(to)) LLVMReplaceAllUsesWith(from, to);
    }
    while (LLVMBasicBlockRef block = LLVMGetFirstBasicBlock(function)) {
        LLVMRemoveBasicBlockFromParent(block);
        basicBlockInsertInto(block, rebuilt, nullptr);
    }
    return rebuilt;
}
static LLVMValueRef rebuildWithParameters(LLVMModuleRef module, LLVMValueRef function, LLVMTypeRef extra, size_t extraCount,
                                          const char *suffix) {
    LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(function));
    std::vector<LLVMTypeRef> types(LLVMCountParamTypes(type));
    LLVMGetParamTypes(type, types.data());
    types.insert(types.end(), extraCount, extra);
    return rebuildWithTypes(module, function, types, suffix);
}
// The argument metadata of a hidden uint buffer parameter; access is "air.read" or "air.read_write".
static LLVMValueRef hiddenBufferArgument(Gen &g, unsigned param, int bufferIndex, const char *access, const char *argName) {
    auto str = [&](const char *t) { return LLVMMDStringInContext(g.context, t, (unsigned)strlen(t)); };
    LLVMValueRef f[] = {g.c32(param), str("air.buffer"), str("air.location_index"), g.c32(bufferIndex), g.c32(1), str(access),
                        str("air.arg_type_size"), g.c32(4), str("air.arg_type_align_size"), g.c32(4),
                        str("air.arg_type_name"), str("uint"), str("air.arg_name"), str(argName)};
    return LLVMMDNodeInContext(g.context, f, sizeof f / sizeof *f);
}
// Points the entry point's metadata at `rebuilt` and the argument list `args`; false if the list can't be made.
static bool updateEntryPoint(Gen &g, void *node, LLVMValueRef rebuilt, std::vector<LLVMValueRef> &args) {
    void *argList = metadataOf(LLVMMDNodeInContext(g.context, args.data(), (unsigned)args.size()));
    if (!argList) return false;
    mdNodeReplaceOperand(node, 0, valueAsMetadata(rebuilt));
    mdNodeReplaceOperand(node, 2, argList);
    return true;
}

// ---- constant buffers of unknown size --------------------------------------------------------------------------------
// Kepler reads zeros past the first 64 KB of a buffer in the constant address space. A `constant T *` argument has no
// size in its metadata (a `constant T &` has air.buffer_size), so it may be larger: it becomes a device pointer, which
// has no such limit. An argument whose addresses go anywhere but into address arithmetic, joins of its own addresses,
// comparisons and loads is left alone, and so are the driver's own shaders (Internal<n>, from its internal.metallib) and
// the adapter's hidden arguments (__nv...): the driver and LegacyMetalCompat bind those as constants. So is one whose loads
// all have a constant place in the first 64 KB, as in Core Animation's largest shader. The plugin runs several pass managers
// over a shader and inlines helpers after the first. Each entry point is looked at in the first only: with an argument that
// went to a helper, it was replaced a second time, and the compiler service crashed. NVAIR_LARGE_CONSTANT_FIX. (n57)
static bool isDriversOwn(LLVMValueRef function) {
    std::string name = LLVMGetValueName(function);
    return startsWith(name.c_str(), "Internal") && name.size() > 8 && name.find_first_not_of("0123456789", 8) == std::string::npos;
}
static bool isHiddenArgument(const std::vector<LLVMValueRef> &f) {
    for (size_t k = 0; k + 1 < f.size(); k++)
        if (isString(f[k], "air.arg_name")) {
            unsigned length = 0;
            const char *name = LLVMIsAMDString(f[k + 1]) ? LLVMGetMDString(f[k + 1], &length) : nullptr;
            return name && length >= 4 && !strncmp(name, "__nv", 4);
        }
    return false;
}
enum { kConstantReach = 65536 };
static bool isJoin(LLVMValueRef v) { return LLVMIsAPHINode(v) || LLVMIsASelectInst(v); }
// The addresses computed from `pointer` (itself first, each after one it is made from) and the loads and comparisons
// that use them; false if anything else uses one.
static bool addressesFrom(LLVMValueRef pointer, std::vector<LLVMValueRef> &addresses, std::vector<LLVMValueRef> &users) {
    std::set<LLVMValueRef> known = {pointer}, seen;
    addresses = {pointer};
    for (size_t k = 0; k < addresses.size(); k++)
        for (LLVMUseRef u = LLVMGetFirstUse(addresses[k]); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            if (LLVMIsALoadInst(user) || LLVMIsAICmpInst(user)) {
                if (seen.insert(user).second) users.push_back(user);
            } else if (LLVMIsAGetElementPtrInst(user) || LLVMIsABitCastInst(user) || isJoin(user)) {
                if (LLVMGetTypeKind(LLVMTypeOf(user)) != kPointerKind) return false;
                if (known.insert(user).second) addresses.push_back(user);
            } else {
                return false;
            }
        }
    auto own = [&](LLVMValueRef v) { return known.count(v) || LLVMIsUndef(v) || LLVMIsNull(v); };
    for (LLVMValueRef v : addresses) {
        if (LLVMIsAPHINode(v))
            for (unsigned k = 0; k < LLVMCountIncoming(v); k++) if (!own(LLVMGetIncomingValue(v, k))) return false;
        if (LLVMIsASelectInst(v) && (!own(LLVMGetOperand(v, 1)) || !own(LLVMGetOperand(v, 2)))) return false;
    }
    for (LLVMValueRef v : users)
        if (LLVMIsAICmpInst(v) && (!own(LLVMGetOperand(v, 0)) || !own(LLVMGetOperand(v, 1)))) return false;
    return true;
}
// The constant distance a getelementptr adds, or -1 if an index isn't constant or goes back.
static long long constantDistance(LLVMTargetDataRef layout, LLVMValueRef address) {
    enum { kStructKind = 10 };
    LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(LLVMGetOperand(address, 0)));
    long long distance = 0;
    for (int i = 1; i < LLVMGetNumOperands(address); i++) {
        LLVMValueRef index = LLVMGetOperand(address, (unsigned)i);
        if (!LLVMIsAConstantInt(index)) return -1;
        long long n = LLVMConstIntGetSExtValue(index);
        if (n < 0 || n > kConstantReach) return -1;
        if (i > 1 && LLVMGetTypeKind(type) == kStructKind) {
            distance += (long long)LLVMOffsetOfElement(layout, type, (unsigned)n);
            type = LLVMStructGetTypeAtIndex(type, (unsigned)n);
            continue;
        }
        if (i > 1) type = LLVMGetElementType(type);
        distance += n * (long long)LLVMABISizeOfType(layout, type);
    }
    return distance;
}
// Whether every load is known to stay in the first 64 KB: addresses at constant distances, without joins.
static bool staysInReach(LLVMTargetDataRef layout, const std::vector<LLVMValueRef> &addresses, const std::vector<LLVMValueRef> &users) {
    std::map<LLVMValueRef, long long> place = {{addresses[0], 0}};
    for (size_t k = 1; k < addresses.size(); k++) {
        if (isJoin(addresses[k])) return false;
        long long distance = LLVMIsAGetElementPtrInst(addresses[k]) ? constantDistance(layout, addresses[k]) : 0;
        if (distance < 0) return false;
        place[addresses[k]] = place[LLVMGetOperand(addresses[k], 0)] + distance;
    }
    for (LLVMValueRef user : users)
        if (LLVMIsALoadInst(user) && place[LLVMGetOperand(user, 0)] + (long long)LLVMABISizeOfType(layout, LLVMTypeOf(user)) > kConstantReach) return false;
    return true;
}
// Computes the same addresses from `to`, a pointer to device memory, and gives them to the loads and comparisons.
static void useAddressesFrom(LLVMBuilderRef b, LLVMValueRef to, const std::vector<LLVMValueRef> &addresses, const std::vector<LLVMValueRef> &users) {
    std::map<LLVMValueRef, LLVMValueRef> moved = {{addresses[0], to}};
    auto device = [](LLVMValueRef v) { return LLVMPointerType(LLVMGetElementType(LLVMTypeOf(v)), 1); };
    auto now = [&](LLVMValueRef v) { auto m = moved.find(v); return m != moved.end() ? m->second : LLVMIsUndef(v) ? LLVMGetUndef(device(v)) : LLVMConstNull(device(v)); };
    for (size_t k = 1; k < addresses.size(); k++) {
        LLVMValueRef v = addresses[k];
        LLVMPositionBuilderBefore(b, v);
        if (LLVMIsAGetElementPtrInst(v)) {
            std::vector<LLVMValueRef> index;
            for (int i = 1; i < LLVMGetNumOperands(v); i++) index.push_back(LLVMGetOperand(v, (unsigned)i));
            moved[v] = LLVMBuildGEP(b, now(LLVMGetOperand(v, 0)), index.data(), (unsigned)index.size(), "nvlc");
        } else if (LLVMIsABitCastInst(v)) {
            moved[v] = LLVMBuildBitCast(b, now(LLVMGetOperand(v, 0)), device(v), "nvlc");
        } else if (LLVMIsAPHINode(v)) {
            moved[v] = LLVMBuildPhi(b, device(v), "nvlc");
        } else {  // its operands may come later: filled in below
            LLVMValueRef undef = LLVMGetUndef(device(v));
            moved[v] = LLVMBuildSelect(b, LLVMGetOperand(v, 0), undef, LLVMConstNull(device(v)), "nvlc");
        }
    }
    for (LLVMValueRef v : addresses) {
        if (LLVMIsAPHINode(v))
            for (unsigned k = 0; k < LLVMCountIncoming(v); k++) {
                LLVMValueRef value = now(LLVMGetIncomingValue(v, k));
                LLVMBasicBlockRef block = LLVMGetIncomingBlock(v, k);
                LLVMAddIncoming(moved[v], &value, &block, 1);
            }
        if (LLVMIsASelectInst(v))
            for (unsigned k = 1; k <= 2; k++) LLVMSetOperand(moved[v], k, now(LLVMGetOperand(v, k)));
    }
    for (LLVMValueRef v : users)
        for (unsigned k = 0; k < (LLVMIsAICmpInst(v) ? 2u : 1u); k++) LLVMSetOperand(v, k, now(LLVMGetOperand(v, k)));
    for (size_t k = addresses.size(); k-- > 1;) {
        LLVMReplaceAllUsesWith(addresses[k], LLVMGetUndef(LLVMTypeOf(addresses[k])));
        LLVMInstructionEraseFromParent(addresses[k]);
    }
}
static unsigned moveLargeConstants(LLVMModuleRef module, Gen &g) {
    static const char kSeen[] = "nvair-constants-seen";
    unsigned moved = 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    LLVMTargetDataRef layout = LLVMCreateTargetData(LLVMGetDataLayoutStr(module));
    for (const char *list : {"air.kernel", "air.fragment", "air.vertex"})
        for (EntryPoint &entry : entryPoints(module, list)) {
            LLVMValueRef function = entry.function;
            if (isDriversOwn(function) || LLVMGetStringAttributeAtIndex(function, LLVMAttributeFunctionIndex, kSeen, sizeof kSeen - 1)) continue;
            LLVMAddTargetDependentFunctionAttr(function, kSeen, "");
            struct Large { unsigned param; std::vector<LLVMValueRef> addresses, users; };
            std::vector<Large> large;
            for (LLVMValueRef arg : entry.args) {
                std::vector<LLVMValueRef> f = metadataOperands(arg);
                if (f.size() < 2 || !isString(f[1], "air.buffer") || !LLVMIsAConstantInt(f[0]) || metadataFieldAfter(f, "air.buffer_size") >= 0 || isHiddenArgument(f)) continue;
                unsigned p = (unsigned)LLVMConstIntGetZExtValue(f[0]);
                if (p >= LLVMCountParams(function)) continue;
                LLVMTypeRef type = LLVMTypeOf(LLVMGetParam(function, p));
                if (LLVMGetTypeKind(type) != kPointerKind || LLVMGetPointerAddressSpace(type) != 2) continue;
                Large found = {p, {}, {}};
                if (addressesFrom(LLVMGetParam(function, p), found.addresses, found.users) && !staysInReach(layout, found.addresses, found.users))
                    large.push_back(found);
            }
            if (large.empty()) continue;
            LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(function));
            std::vector<LLVMTypeRef> types(LLVMCountParamTypes(type));
            LLVMGetParamTypes(type, types.data());
            for (const Large &l : large) types[l.param] = LLVMPointerType(LLVMGetElementType(types[l.param]), 1);
            LLVMValueRef rebuilt = rebuildWithTypes(module, function, types, ".nvlc");
            for (const Large &l : large) useAddressesFrom(b, LLVMGetParam(rebuilt, l.param), l.addresses, l.users);
            updateEntryPoint(g, entry.node, rebuilt, entry.args);
            moved += (unsigned)large.size();
        }
    LLVMDisposeTargetData(layout);
    LLVMDisposeBuilder(b);
    return moved;
}

// ---- texture atomics (LegacyMetalCompat/Kepler.m) ------------------------------------------------------------------------
// The plugin can't compile texture atomics (the compiler crashed). Each becomes a global one on the texel's place in memory, which
// a description of the texture gives: a hidden buffer per read_write texture<uint/int> argument, or for a texture in an argument
// buffer the upper 28 bits of its handle (address / 4096). It starts with one of two words. Item 58's textures: {magic, row pitch in
// words, width, height}, the texels in rows 64 words after it. Item 111's, tiled ones: the words of TiledWord. An array of textures has
// kTexAtomicWords for each, and the texels in rows are then at TiledWord's address too (item 112). Without a description,
// or outside the texture, nothing is done; compare-and-exchange says it worked, or loops around it would never end.
// NVAIR_TEXTURE_ATOMICS. (a01, n04, n104, n105, i130)
static const unsigned kTexAtomicMagic = 0x4154564E, kTexAtomicTiledMagic = 0x4254564E, kTexAtomicRowsMagic = 0x4354564E;  // "NVTA", "NVTB", "NVTC"
enum { kTexAtomicHeaderWords = 64, kTexAtomicWords = 12 };
enum TiledWord { kTiledAcross = 1, kTiledWidth, kTiledHeight, kTiledDepth, kTiledHigh, kTiledHighLog, kTiledDeepLog, kTiledLayerBytes, kTiledAddress, kTiledAddressHigh };
enum { kTAFetch, kTALoad, kTAStore, kTACompareExchange };
struct TexAtomicShape { const char *air, *msl; unsigned coordinates; bool hasLayers; };
static const TexAtomicShape kTexAtomicShapes[] = {{"texture_2d", "texture2d", 2, false}, {"texture_3d", "texture3d", 3, false}, {"texture_2d_array", "texture2d_array", 2, true},
                                                  {"texture_1d", "texture1d", 1, false}, {"texture_1d_array", "texture1d_array", 1, true}};
static const struct { const char *air, *u, *s; int kind; } kTexAtomicOps[] = {  // the plugin's llvm.nvvm.atomic.<op>.i32.p1i32
    {"fetch_add", "add.u", "add.s", kTAFetch}, {"fetch_sub", "sub.u", "sub.u", kTAFetch},
    {"fetch_min", "min.u", "min.s", kTAFetch}, {"fetch_max", "max.u", "max.s", kTAFetch},
    {"fetch_and", "and.u", "and.u", kTAFetch}, {"fetch_or", "or.u", "or.u", kTAFetch},
    {"fetch_xor", "xor.u", "xor.u", kTAFetch}, {"exchange", "exch", "exch", kTAFetch},
    {"load", "or.u", "or.u", kTALoad},  // or 0: read at L2, where the other atomics are
    {"store", "exch", "exch", kTAStore}, {"compare_exchange_weak", "cas", "cas", kTACompareExchange},
};
static bool atomicTextureArgument(const std::vector<LLVMValueRef> &f) {  // a read_write texture of uint or int, or an array of them
    if (f.size() < 5 || !isString(f[1], "air.texture") || metadataFieldAfter(f, "air.location_index", 2) < 1) return false;
    bool readWrite = false, type = false;
    for (size_t k = 0; k < f.size(); k++) {
        readWrite |= isString(f[k], "air.read_write");
        if (k + 1 < f.size() && isString(f[k], "air.arg_type_name")) {
            unsigned length = 0;
            const char *t = LLVMIsAMDString(f[k + 1]) ? LLVMGetMDString(f[k + 1], &length) : nullptr;
            std::string name = t ? std::string(t, length) : std::string();
            if (startsWith(name.c_str(), "array<")) name.erase(0, 6);
            for (const TexAtomicShape &shape : kTexAtomicShapes)
                type |= !name.compare(0, strlen(shape.msl) + 6, std::string(shape.msl) + "<uint,") || !name.compare(0, strlen(shape.msl) + 5, std::string(shape.msl) + "<int,");
        }
    }
    return readWrite && type;
}

struct TexAtomicCall { LLVMValueRef call; int op; bool isSigned; const TexAtomicShape *shape; };
static std::vector<TexAtomicCall> textureAtomicCalls(LLVMModuleRef module) {
    std::vector<TexAtomicCall> calls;
    for (const TexAtomicShape &shape : kTexAtomicShapes)
        for (int op = 0; op < (int)(sizeof kTexAtomicOps / sizeof *kTexAtomicOps); op++)
            for (int s = 0; s < 4; s++) {  // s & 1: signed; s & 2: ushort coordinates
                char name[128];
                snprintf(name, sizeof name, "air.atomic_%s_explicit_%s%s.%c.v4i32", kTexAtomicOps[op].air, shape.air, s & 2 ? ".i16" : "", s & 1 ? 's' : 'u');
                LLVMValueRef f = LLVMGetNamedFunction(module, name);
                if (!f) continue;
                for (LLVMValueRef c : callsTo(f)) calls.push_back({c, op, (s & 1) != 0, &shape});
            }
    return calls;
}
// The entry point's atomic textures as (binding, parameter) in binding order, each with its hidden buffer index;
// false if the free indices run out.
static bool atomicTextureBuffers(const std::vector<LLVMValueRef> &args, int lowest, std::vector<std::pair<long, long>> &textures,
                                 std::vector<int> &hidden) {
    bool used[kBufferIndexCount] = {false};
    for (LLVMValueRef arg : args) {
        std::vector<LLVMValueRef> f = metadataOperands(arg);
        if (f.size() < 2 || !LLVMIsAConstantInt(f[0])) continue;
        if (isBufferArgument(f)) markBufferIndices(f, used);
        else if (atomicTextureArgument(f)) textures.push_back({metadataFieldAfter(f, "air.location_index"), (long)LLVMConstIntGetZExtValue(f[0])});
    }
    std::sort(textures.begin(), textures.end());
    hidden.assign(textures.size(), -1);
    int next = kHighestHiddenBuffer;
    for (size_t t = 0; t < textures.size(); t++) {
        int index = freeBufferIndex(used, next, lowest);
        if (index < 0) return false;
        hidden[t] = index;
        next = index - 1;
    }
    return true;
}
// The array parameter that a handle is loaded from, or null. The arrays are in thread memory; `pointer` is where the load is from.
static LLVMValueRef arrayOfElement(LLVMValueRef texture, LLVMValueRef *pointer) {
    if (!LLVMIsALoadInst(texture)) return nullptr;
    LLVMValueRef p = *pointer = LLVMGetOperand(texture, 0);
    while (LLVMIsAGetElementPtrInst(p) || LLVMIsACastInst(p)) p = LLVMGetOperand(p, 0);
    return LLVMGetPointerAddressSpace(LLVMTypeOf(*pointer)) == 0 && LLVMIsAArgument(p) ? p : nullptr;
}
static unsigned bytesOfHandles(LLVMTypeRef type) {  // of a handle, or an array or structure of them
    switch (LLVMGetTypeKind(type)) {
        case LLVMPointerTypeKind: return 8;
        case LLVMIntegerTypeKind: return LLVMGetIntTypeWidth(type) / 8;
        case LLVMArrayTypeKind: return LLVMGetArrayLength(type) * bytesOfHandles(LLVMGetElementType(type));
        case LLVMStructTypeKind: {
            unsigned bytes = 0;
            for (unsigned i = 0; i < LLVMCountStructElementTypes(type); i++) bytes += bytesOfHandles(LLVMStructGetTypeAtIndex(type, i));
            return bytes;
        }
        default: return 0;
    }
}
static LLVMValueRef bytesBefore(Gen &g, LLVMBuilderRef b, LLVMValueRef pointer) {  // before the element at `pointer`, in its array
    LLVMValueRef bytes = g.c64(0);
    for (LLVMValueRef p = pointer; LLVMIsAGetElementPtrInst(p) || LLVMIsACastInst(p); p = LLVMGetOperand(p, 0)) {
        if (!LLVMIsAGetElementPtrInst(p)) continue;
        LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(LLVMGetOperand(p, 0)));
        for (int i = 1; i < LLVMGetNumOperands(p); i++) {
            LLVMValueRef index = LLVMGetOperand(p, (unsigned)i);
            if (i > 1 && LLVMGetTypeKind(type) == LLVMStructTypeKind) {
                const unsigned member = (unsigned)LLVMConstIntGetZExtValue(index);
                for (unsigned k = 0; k < member; k++) bytes = LLVMBuildAdd(b, bytes, g.c64(bytesOfHandles(LLVMStructGetTypeAtIndex(type, k))), "");
                type = LLVMStructGetTypeAtIndex(type, member);
                continue;
            }
            if (i > 1) type = LLVMGetElementType(type);
            if (LLVMTypeOf(index) != g.i64) index = LLVMBuildSExt(b, index, g.i64, "");
            bytes = LLVMBuildAdd(b, bytes, LLVMBuildMul(b, index, g.c64(bytesOfHandles(type)), ""), "");
        }
    }
    return bytes;
}
// ---- copies of arrays of textures ----------------------------------------------------------------------------------------
// A function that takes an array of textures by value (or `array<...> t = u;`) copies its handles into a variable, and an element at a
// computed place is read from there. The fixes below look for the argument: levels and formats of such textures stayed wrong, and
// atomics on them didn't compile. The argument never changes and each store puts back what it has at the same place, so the
// variable is the argument. Only for writable textures. NVAIR_TEXTURE_ARRAY_COPIES. (n108, n113)
static bool onlyHandles(LLVMTypeRef type) {
    if (LLVMGetTypeKind(type) == LLVMPointerTypeKind) return LLVMGetPointerAddressSpace(type) == 1;
    if (LLVMGetTypeKind(type) == LLVMArrayTypeKind) return onlyHandles(LLVMGetElementType(type));
    if (LLVMGetTypeKind(type) != LLVMStructTypeKind || !LLVMCountStructElementTypes(type)) return false;
    for (unsigned i = 0; i < LLVMCountStructElementTypes(type); i++)
        if (!onlyHandles(LLVMStructGetTypeAtIndex(type, i))) return false;
    return true;
}
static LLVMValueRef variableAt(LLVMValueRef pointer, long long *bytes) {  // what it points into and how far, -1: not a constant
    *bytes = 0;
    for (; LLVMIsAGetElementPtrInst(pointer) || LLVMIsACastInst(pointer); pointer = LLVMGetOperand(pointer, 0)) {
        if (!LLVMIsAGetElementPtrInst(pointer)) continue;
        LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(LLVMGetOperand(pointer, 0)));
        for (int i = 1; i < LLVMGetNumOperands(pointer); i++) {
            LLVMValueRef index = LLVMGetOperand(pointer, (unsigned)i);
            const bool isConstant = LLVMIsAConstantInt(index) && LLVMConstIntGetZExtValue(index) < 4096;
            const unsigned at = isConstant ? (unsigned)LLVMConstIntGetZExtValue(index) : 0;
            if (!isConstant) *bytes = -1;
            if (i > 1 && LLVMGetTypeKind(type) == LLVMStructTypeKind) {
                for (unsigned k = 0; k < at && *bytes >= 0; k++) *bytes += bytesOfHandles(LLVMStructGetTypeAtIndex(type, k));
                type = LLVMStructGetTypeAtIndex(type, at);
                continue;
            }
            if (i > 1) type = LLVMGetElementType(type);
            if (*bytes >= 0) *bytes += at * (long long)bytesOfHandles(type);
        }
    }
    return pointer;
}
// The array that a variable is a copy of, or null; for one of `arrays` itself (copies: null) that array, if it's only read. copies: the
// instructions that fill the variable
static LLVMValueRef onlyCopyOf(LLVMValueRef variable, const std::set<LLVMValueRef> &arrays, std::vector<LLVMValueRef> *copies) {
    LLVMValueRef original = copies ? nullptr : variable;
    std::vector<LLVMValueRef> pointers = {variable};
    std::set<LLVMValueRef> seen = {variable};
    const auto isSame = [&](LLVMValueRef to, LLVMValueRef from) {
        long long toBytes, fromBytes;
        LLVMValueRef source = variableAt(from, &fromBytes);
        if (!copies || variableAt(to, &toBytes) != variable || toBytes < 0 || toBytes != fromBytes || !arrays.count(source) || (original && original != source)) return false;
        original = source;
        return true;
    };
    for (size_t i = 0; i < pointers.size(); i++)
        for (LLVMUseRef u = LLVMGetFirstUse(pointers[i]); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u), callee = LLVMIsACallInst(user) ? calledFunction(user) : nullptr;
            const char *name = callee ? LLVMGetValueName(callee) : "";
            if (LLVMIsALoadInst(user)) continue;
            if (LLVMIsAGetElementPtrInst(user) || LLVMIsACastInst(user) || LLVMIsAPHINode(user) || LLVMIsASelectInst(user)) {
                if (LLVMGetTypeKind(LLVMTypeOf(user)) != LLVMPointerTypeKind) return nullptr;
                if (seen.insert(user).second) pointers.push_back(user);
            } else if (LLVMIsAStoreInst(user)) {
                LLVMValueRef value = LLVMGetOperand(user, 0);
                while (LLVMIsACastInst(value)) value = LLVMGetOperand(value, 0);
                if (value == pointers[i] || !LLVMIsALoadInst(value) || !onlyHandles(LLVMTypeOf(value)) || !isSame(LLVMGetOperand(user, 1), LLVMGetOperand(value, 0))) return nullptr;
                copies->push_back(user);
            } else if (startsWith(name, "llvm.memcpy.") || startsWith(name, "llvm.memmove.")) {
                if (LLVMGetOperand(user, 0) != pointers[i]) continue;  // copied from here
                if (!isSame(LLVMGetOperand(user, 0), LLVMGetOperand(user, 1))) return nullptr;
                copies->push_back(user);
            } else if (startsWith(name, "llvm.lifetime.")) {
                if (copies) copies->push_back(user);
            } else return nullptr;
        }
    return original;
}
static unsigned readArraysNotCopies(LLVMModuleRef module, Gen &g) {
    unsigned fixed = 0;
    for (const char *list : {"air.kernel", "air.fragment", "air.vertex"})
        for (EntryPoint &entry : entryPoints(module, list)) {
            if (isDriversOwn(entry.function)) continue;
            std::set<LLVMValueRef> arrays;
            for (LLVMValueRef arg : entry.args) {
                std::vector<LLVMValueRef> f = metadataOperands(arg);
                if (f.size() < 2 || !LLVMIsAConstantInt(f[0]) || !isString(f[1], "air.texture") || metadataFieldAfter(f, "air.location_index", 2) < 2) continue;
                if (std::none_of(f.begin(), f.end(), [](LLVMValueRef v) { return isString(v, "air.write") || isString(v, "air.read_write"); })) continue;
                LLVMValueRef array = LLVMGetParam(entry.function, (unsigned)LLVMConstIntGetZExtValue(f[0]));
                LLVMTypeRef type = LLVMTypeOf(array);
                if (LLVMGetTypeKind(type) == LLVMPointerTypeKind && !LLVMGetPointerAddressSpace(type) && onlyHandles(LLVMGetElementType(type)) && onlyCopyOf(array, arrays, nullptr)) arrays.insert(array);
            }
            for (bool again = !arrays.empty(); again;) {  // a copy of a copy is one of the array after that
                again = false;
                std::vector<LLVMValueRef> variables;
                for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(entry.function); bb; bb = LLVMGetNextBasicBlock(bb))
                    for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                        if (LLVMIsAAllocaInst(inst) && onlyHandles(LLVMGetAllocatedType(inst))) variables.push_back(inst);
                for (LLVMValueRef variable : variables) {
                    std::vector<LLVMValueRef> copies;
                    LLVMValueRef array = onlyCopyOf(variable, arrays, &copies);
                    if (!array || bytesOfHandles(LLVMGetAllocatedType(variable)) != bytesOfHandles(LLVMGetElementType(LLVMTypeOf(array)))) continue;
                    for (LLVMValueRef copy : copies) LLVMInstructionEraseFromParent(copy);
                    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
                    LLVMPositionBuilderBefore(b, variable);
                    LLVMReplaceAllUsesWith(variable, LLVMBuildBitCast(b, array, LLVMTypeOf(variable), ""));
                    LLVMDisposeBuilder(b);
                    LLVMInstructionEraseFromParent(variable);
                    fixed++, again = true;
                }
            }
        }
    return fixed;
}
// An array's hidden buffer has a description for each element. This is the one of the element at `pointer`.
static LLVMValueRef elementDescription(Gen &g, LLVMBuilderRef b, LLVMValueRef descriptions, LLVMValueRef pointer) {
    LLVMValueRef word = LLVMBuildMul(b, LLVMBuildLShr(b, bytesBefore(g, b, pointer), g.c64(3), ""), g.c64(kTexAtomicWords), "");
    return LLVMBuildGEP(b, descriptions, &word, 1, "");
}
// For each atomic, the position of its texture in `textures` (-1: not a texture argument, left as is), and the
// positions used, sorted.
static std::vector<size_t> texturesUsed(LLVMValueRef function, const std::vector<TexAtomicCall *> &atomics,
                                        const std::vector<std::pair<long, long>> &textures, std::vector<int> &callTexture) {
    std::vector<size_t> needed;
    callTexture.assign(atomics.size(), -1);
    for (size_t i = 0; i < atomics.size(); i++) {
        LLVMValueRef texture = LLVMGetOperand(atomics[i]->call, 0), pointer;
        if (LLVMValueRef array = arrayOfElement(texture, &pointer)) texture = array;
        for (size_t t = 0; t < textures.size(); t++)
            if (texture == LLVMGetParam(function, (unsigned)textures[t].second)) callTexture[i] = (int)t;
        if (callTexture[i] < 0) {
            if (logging()) fprintf(stderr, "[nvair] %s: a texture atomic not on a texture argument, left as is\n", LLVMGetValueName(function));
            continue;
        }
        if (std::find(needed.begin(), needed.end(), (size_t)callTexture[i]) == needed.end()) needed.push_back(callTexture[i]);
    }
    std::sort(needed.begin(), needed.end());
    return needed;
}
// The function that does `atomic` as the plugin's global atomic: its first parameter is the texture's description or null, the others are the call's.
static LLVMValueRef atomicFunction(Gen &g, const TexAtomicCall &atomic) {
    LLVMValueRef callee = calledFunction(atomic.call);
    const std::string name = std::string("nvair.") + LLVMGetValueName(callee);
    if (LLVMValueRef f = LLVMGetNamedFunction(g.module, name.c_str())) return f;
    const auto &op = kTexAtomicOps[atomic.op];
    const TexAtomicShape &shape = *atomic.shape;
    LLVMTypeRef global = LLVMPointerType(g.i32, 1), original = LLVMGetElementType(LLVMTypeOf(callee)), result = LLVMGetReturnType(original);
    std::vector<LLVMTypeRef> types(1 + LLVMCountParamTypes(original), global);
    LLVMGetParamTypes(original, types.data() + 1);
    LLVMValueRef f = LLVMAddFunction(g.module, name.c_str(), LLVMFunctionType(result, types.data(), (unsigned)types.size(), 0));
    markInline(g.context, f);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    auto block = [&](const char *label) { return LLVMAppendBasicBlockInContext(g.context, f, label); };
    LLVMBasicBlockRef entry = block("entry"), look = block("look"), rows = shape.air == kTexAtomicShapes[0].air ? block("rows") : nullptr, other = rows ? block("other") : look,
                      tiled = block("tiled"), act = block("act"), nothing = block("nothing"), done = block("done");
    LLVMValueRef base = LLVMGetParam(f, 0), zero = g.c32(0);
    auto parameter = [&](unsigned i) { return LLVMGetParam(f, 1 + i); };  // the call's i-th
    auto word = [&](unsigned k) { LLVMValueRef index = g.c32(k); return LLVMBuildLoad(b, LLVMBuildGEP(b, base, &index, 1, ""), ""); };
    auto add = [&](LLVMValueRef x, LLVMValueRef y) { return LLVMBuildAdd(b, x, y, ""); };
    auto times = [&](LLVMValueRef x, LLVMValueRef y) { return LLVMBuildMul(b, x, y, ""); };
    auto bits = [&](LLVMValueRef x, unsigned mask) { return LLVMBuildAnd(b, x, g.c32(mask), ""); };
    auto left = [&](LLVMValueRef x, LLVMValueRef by) { return LLVMBuildShl(b, x, by, ""); };
    auto right = [&](LLVMValueRef x, LLVMValueRef by) { return LLVMBuildLShr(b, x, by, ""); };
    auto address = [&] { return LLVMBuildOr(b, LLVMBuildZExt(b, word(kTiledAddress), g.i64, ""), LLVMBuildShl(b, LLVMBuildZExt(b, word(kTiledAddressHigh), g.i64, ""), g.c64(32), ""), ""); };
    auto below = [&](LLVMValueRef mask, LLVMValueRef x, unsigned k) { return LLVMBuildAnd(b, mask, LLVMBuildICmp(b, LLVMIntULT, x, word(k), ""), ""); };

    LLVMPositionBuilderAtEnd(b, entry);
    const unsigned coordinateAt = op.kind == kTAStore ? 2 : 1;
    LLVMValueRef place[3] = {zero, zero, zero}, coordinate = parameter(coordinateAt), layer = shape.hasLayers ? parameter(coordinateAt + 1) : zero;
    for (unsigned i = 0; i < shape.coordinates; i++) place[i] = shape.coordinates == 1 ? coordinate : LLVMBuildExtractElement(b, coordinate, g.c32(i), "");
    for (LLVMValueRef *v : {&place[0], &place[1], &place[2], &layer})
        if (LLVMTypeOf(*v) != g.i32) *v = LLVMBuildZExt(b, *v, g.i32, "");
    LLVMValueRef x = place[0], y = place[1], z = place[2];
    LLVMBuildCondBr(b, LLVMBuildICmp(b, LLVMIntEQ, LLVMBuildPtrToInt(b, base, g.i64, ""), g.c64(0), ""), nothing, look);
    LLVMPositionBuilderAtEnd(b, look);
    LLVMValueRef magic = word(0), yes = LLVMConstInt(g.i1, 1, 0), inRows = nullptr;
    if (rows) {
        LLVMValueRef after = LLVMBuildICmp(b, LLVMIntEQ, magic, g.c32(kTexAtomicMagic), ""), elsewhere = LLVMBuildICmp(b, LLVMIntEQ, magic, g.c32(kTexAtomicRowsMagic), "");
        LLVMBuildCondBr(b, LLVMBuildOr(b, after, elsewhere, ""), rows, other);
        LLVMPositionBuilderAtEnd(b, rows);
        LLVMValueRef ok = below(below(yes, x, 2), y, 3), index = add(times(y, word(1)), x), header = g.c32(kTexAtomicHeaderWords);
        LLVMValueRef start = LLVMBuildSelect(b, after, LLVMBuildPtrToInt(b, LLVMBuildGEP(b, base, &header, 1, ""), g.i64, ""), address(), "");
        LLVMValueRef first = LLVMBuildIntToPtr(b, start, global, "");
        inRows = LLVMBuildGEP(b, first, &index, 1, "");
        LLVMBuildCondBr(b, ok, act, nothing);
        LLVMPositionBuilderAtEnd(b, other);
    }
    LLVMBuildCondBr(b, LLVMBuildICmp(b, LLVMIntEQ, magic, g.c32(kTexAtomicTiledMagic), ""), tiled, nothing);

    // A tile is 64 bytes by 8 rows. 1 << high log of them on top of each other and 1 << deep log behind each other are a block.
    LLVMPositionBuilderAtEnd(b, tiled);
    LLVMValueRef ok = below(below(below(yes, x, kTiledWidth), y, kTiledHeight), shape.hasLayers ? layer : z, kTiledDepth);
    LLVMValueRef one = g.c32(1), three = g.c32(3), highLog = word(kTiledHighLog), deepLog = word(kTiledDeepLog), row = right(y, three);
    LLVMValueRef inBlock = add(left(LLVMBuildAnd(b, z, LLVMBuildSub(b, left(one, deepLog), one, ""), ""), highLog), LLVMBuildAnd(b, row, LLVMBuildSub(b, left(one, highLog), one, ""), ""));
    LLVMValueRef blocks = add(times(add(times(right(z, deepLog), word(kTiledHigh)), right(row, highLog)), word(kTiledAcross)), right(x, g.c32(4)));
    LLVMValueRef tile = add(left(blocks, add(highLog, deepLog)), inBlock);
    LLVMValueRef inTile = add(add(left(bits(x, 3), g.c32(2)), left(bits(y, 3), g.c32(4))), add(add(left(bits(x, 4), g.c32(4)), left(bits(y, 4), g.c32(5))), left(bits(x, 8), g.c32(5))));
    LLVMValueRef offset = LLVMBuildZExt(b, add(left(tile, g.c32(9)), inTile), g.i64, "");
    if (shape.hasLayers)
        offset = LLVMBuildAdd(b, offset, LLVMBuildMul(b, LLVMBuildZExt(b, layer, g.i64, ""), LLVMBuildZExt(b, word(kTiledLayerBytes), g.i64, ""), ""), "");
    LLVMValueRef inTiles = LLVMBuildIntToPtr(b, LLVMBuildAdd(b, address(), offset, ""), global, "");
    LLVMBuildCondBr(b, ok, act, nothing);

    LLVMPositionBuilderAtEnd(b, act);
    LLVMValueRef pointer = inTiles, value = nullptr, none = nullptr;
    if (rows) {
        pointer = LLVMBuildPhi(b, global, "");
        LLVMValueRef values[2] = {inRows, inTiles};
        LLVMBasicBlockRef from[2] = {rows, tiled};
        LLVMAddIncoming(pointer, values, from, 2);
    }
    const unsigned valueAt = op.kind == kTAStore ? 1 : shape.hasLayers ? 3 : 2;
    if (op.kind == kTACompareExchange) {
        LLVMTypeRef arguments[3] = {global, g.i32, g.i32};
        LLVMValueRef expectedPointer = LLVMBuildBitCast(b, parameter(valueAt), LLVMPointerType(g.i32, 0), ""), expected = LLVMBuildLoad(b, expectedPointer, "");
        LLVMValueRef a[3] = {pointer, expected, LLVMBuildExtractElement(b, parameter(valueAt + 1), zero, "")};
        LLVMValueRef old = LLVMBuildCall(b, g.intrinsic("llvm.nvvm.atomic.cas.i32.p1i32.p0i8", g.i32, arguments, 3), a, 3, "");
        LLVMBuildStore(b, old, expectedPointer);
        value = LLVMBuildICmp(b, LLVMIntEQ, old, expected, "");
        if (result != g.i1) value = LLVMBuildZExt(b, value, result, "");
        none = LLVMConstInt(result, 1, 0);
    } else {
        char nvvm[64];
        snprintf(nvvm, sizeof nvvm, "llvm.nvvm.atomic.%s.i32.p1i32", atomic.isSigned ? op.s : op.u);
        LLVMTypeRef arguments[2] = {global, g.i32};
        LLVMValueRef a[2] = {pointer, op.kind == kTALoad ? zero : LLVMBuildExtractElement(b, parameter(valueAt), zero, "")};
        LLVMValueRef old = LLVMBuildCall(b, g.intrinsic(nvvm, g.i32, arguments, 2), a, 2, "");
        if (op.kind != kTAStore) none = LLVMConstNull(result), value = LLVMBuildInsertElement(b, none, old, zero, "");
    }
    LLVMBuildBr(b, done);
    LLVMPositionBuilderAtEnd(b, nothing);
    LLVMBuildBr(b, done);
    LLVMPositionBuilderAtEnd(b, done);
    if (value) {
        LLVMValueRef phi = LLVMBuildPhi(b, result, ""), values[2] = {value, none};
        LLVMBasicBlockRef from[2] = {act, nothing};
        LLVMAddIncoming(phi, values, from, 2);
        LLVMBuildRet(b, phi);
    } else LLVMBuildRetVoid(b);
    LLVMDisposeBuilder(b);
    return f;
}
static void lowerTextureAtomic(Gen &g, LLVMBuilderRef b, const TexAtomicCall &atomic, LLVMValueRef description) {
    std::vector<LLVMValueRef> args(1, description);
    for (unsigned i = 0; i < (unsigned)LLVMGetNumArgOperands(atomic.call); i++) args.push_back(LLVMGetOperand(atomic.call, i));
    LLVMValueRef own = LLVMBuildCall(b, atomicFunction(g, atomic), args.data(), (unsigned)args.size(), "");
    if (LLVMTypeOf(own) != LLVMVoidTypeInContext(g.context)) LLVMReplaceAllUsesWith(atomic.call, own);
    LLVMInstructionEraseFromParent(atomic.call);
}
// Whether a texture's handle is read from an argument buffer (constant or device memory), on all ways to `v`
static bool isFromArgumentBuffer(LLVMValueRef v, int depth = 0) {
    if (LLVMIsALoadInst(v)) {
        const unsigned space = LLVMGetPointerAddressSpace(LLVMTypeOf(LLVMGetOperand(v, 0)));
        return space == 1 || space == 2;
    }
    if (depth > 8) return false;
    if (LLVMIsAExtractValueInst(v) || LLVMIsAExtractElementInst(v) || LLVMIsACastInst(v))
        return isFromArgumentBuffer(LLVMGetOperand(v, 0), depth + 1);
    if (LLVMIsASelectInst(v)) return isFromArgumentBuffer(LLVMGetOperand(v, 1), depth + 1) && isFromArgumentBuffer(LLVMGetOperand(v, 2), depth + 1);
    if (!LLVMIsAPHINode(v)) return false;
    for (unsigned i = 0; i < LLVMCountIncoming(v); i++)
        if (!isFromArgumentBuffer(LLVMGetIncomingValue(v, i), depth + 1)) return false;
    return true;
}
static unsigned lowerTextureAtomics(LLVMModuleRef module, Gen &g) {
    std::vector<TexAtomicCall> all = textureAtomicCalls(module), calls;
    LLVMTypeRef global = LLVMPointerType(g.i32, 1);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    unsigned byHandle = 0;
    for (TexAtomicCall &c : all) {
        LLVMValueRef texture = LLVMGetOperand(c.call, 0);
        if (!isFromArgumentBuffer(texture)) { calls.push_back(c); continue; }
        LLVMPositionBuilderBefore(b, c.call);  // the handle's upper 28 bits are the description's address / 4096
        LLVMValueRef address = LLVMBuildShl(b, LLVMBuildLShr(b, LLVMBuildPtrToInt(b, texture, g.i64, ""), g.c64(36), ""), g.c64(12), "");
        lowerTextureAtomic(g, b, c, LLVMBuildIntToPtr(b, address, global, ""));
        byHandle++;
    }
    if (byHandle && logging()) fprintf(stderr, "[nvair] %u texture atomic(s) on textures of argument buffers\n", byHandle);
    unsigned lowered = byHandle;
    for (const char *list : {"air.kernel", "air.fragment", "air.vertex"})
        for (EntryPoint &entry : entryPoints(module, list)) {
            LLVMValueRef function = entry.function;
            std::vector<TexAtomicCall *> atomics;
            for (TexAtomicCall &c : calls)
                if (LLVMGetBasicBlockParent(LLVMGetInstructionParent(c.call)) == function) atomics.push_back(&c);
            if (atomics.empty()) continue;
            std::vector<std::pair<long, long>> textures;  // (binding, parameter)
            std::vector<int> hidden;
            if (!atomicTextureBuffers(entry.args, lowestHiddenBuffer(list), textures, hidden)) {
                if (logging()) fprintf(stderr, "[nvair] %s: texture atomics, but no free buffer indices for them\n", LLVMGetValueName(function));
                continue;
            }
            std::vector<int> callTexture;
            std::vector<size_t> needed = texturesUsed(function, atomics, textures, callTexture);
            if (needed.empty()) continue;
            unsigned params = LLVMCountParams(function);
            LLVMValueRef rebuilt = rebuildWithParameters(module, function, global, needed.size(), ".nvta");
            std::vector<LLVMValueRef> args = entry.args;
            for (size_t k = 0; k < needed.size(); k++) {
                char argName[32];
                snprintf(argName, sizeof argName, "__nvta_%ld", textures[needed[k]].first);
                LLVMSetValueName(LLVMGetParam(rebuilt, params + (unsigned)k), argName);
                args.push_back(hiddenBufferArgument(g, params + (unsigned)k, hidden[needed[k]], "air.read_write", argName));
            }
            if (!updateEntryPoint(g, entry.node, rebuilt, args)) continue;  // (can't happen for a fresh node)
            for (size_t i = 0; i < atomics.size(); i++) {
                if (callTexture[i] < 0) continue;
                size_t position = std::find(needed.begin(), needed.end(), (size_t)callTexture[i]) - needed.begin();
                LLVMPositionBuilderBefore(b, atomics[i]->call);
                LLVMValueRef description = LLVMGetParam(rebuilt, params + (unsigned)position), pointer;
                if (arrayOfElement(LLVMGetOperand(atomics[i]->call, 0), &pointer)) description = elementDescription(g, b, description, pointer);
                lowerTextureAtomic(g, b, *atomics[i], description);
                lowered++;
            }
            if (logging()) {
                fprintf(stderr, "[nvair] %s: %zu texture atomic(s) through hidden buffers", LLVMGetValueName(rebuilt), atomics.size());
                for (size_t k = 0; k < needed.size(); k++) fprintf(stderr, " texture(%ld)->buffer(%d)", textures[needed[k]].first, hidden[needed[k]]);
                fprintf(stderr, "\n");
            }
        }
    LLVMDisposeBuilder(b);
    return lowered;
}

// ---- depth / stencil textures' channels in ANGLE's shaders (LegacyMetalCompat/Kepler.m) ---------------------------------
// Kepler's sampler returns (d, d, d, d) for depth and (s, s, s, s) for stencil where OpenGL ES wants (x, 0, 0, 1): in
// ANGLE's shaders a sample or read of texture argument n gives (x, 0, 0, 1) when bit n of a mask is set, at the next
// hidden index after item 58's (item 62 fills it per draw). NVAIR_DEPTH_CHANNELS. (n11)
static bool depthTextureArgument(const std::vector<LLVMValueRef> &f) {
    for (size_t k = 0; k + 1 < f.size(); k++)
        if (isString(f[k], "air.arg_type_name")) {
            unsigned length = 0;
            const char *t = LLVMIsAMDString(f[k + 1]) ? LLVMGetMDString(f[k + 1], &length) : nullptr;
            return t && length >= 5 && !strncmp(t, "depth", 5);
        }
    return false;
}
// The 4-channel samples and reads of the given texture arguments (binding, parameter), each with its binding.
static std::vector<std::pair<LLVMValueRef, long>> textureSamplesAndReads(LLVMValueRef function, const std::vector<std::pair<long, long>> &textures) {
    std::vector<std::pair<LLVMValueRef, long>> calls;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(function); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
            if (!LLVMIsACallInst(inst)) continue;
            LLVMValueRef callee = calledFunction(inst);
            const char *name = callee ? LLVMGetValueName(callee) : "";
            if (!startsWith(name, "air.sample_texture_") && !startsWith(name, "air.read_texture_")) continue;
            LLVMTypeRef rt = LLVMTypeOf(inst);
            if (LLVMGetTypeKind(rt) != LLVMVectorTypeKind || LLVMGetVectorSize(rt) != 4) continue;
            LLVMValueRef texture = LLVMGetOperand(inst, 0);
            for (auto &t : textures)
                if (t.first >= 0 && t.first < 128 && texture == LLVMGetParam(function, (unsigned)t.second)) calls.push_back({inst, t.first});
        }
    return calls;
}
// The call's (x, y, z, w) becomes (x, 0, 0, 1) where bit `binding` of the mask is set.
static void applyDepthChannelMask(Gen &g, LLVMBuilderRef b, LLVMValueRef call, LLVMValueRef mask, long binding) {
    LLVMPositionBuilderBefore(b, LLVMGetNextInstruction(call));
    LLVMValueRef index = g.c32((unsigned)(binding / 32));
    LLVMValueRef word = LLVMBuildLoad(b, LLVMBuildGEP(b, mask, &index, 1, ""), "");
    LLVMValueRef bit = LLVMBuildAnd(b, LLVMBuildLShr(b, word, g.c32((unsigned)(binding % 32)), ""), g.c32(1), "");
    LLVMValueRef isDepth = LLVMBuildICmp(b, LLVMIntNE, bit, g.c32(0), "");
    LLVMTypeRef element = LLVMGetElementType(LLVMTypeOf(call));
    bool integer = LLVMGetTypeKind(element) == LLVMIntegerTypeKind;
    LLVMValueRef zero = LLVMConstNull(element), one = integer ? LLVMConstInt(element, 1, 0) : LLVMConstReal(element, 1.0);
    LLVMValueRef v1 = LLVMBuildInsertElement(b, call, zero, g.c32(1), "");
    LLVMValueRef v2 = LLVMBuildInsertElement(b, v1, zero, g.c32(2), "");
    LLVMValueRef v3 = LLVMBuildInsertElement(b, v2, one, g.c32(3), "");
    LLVMValueRef result = LLVMBuildSelect(b, isDepth, v3, call, "");
    LLVMReplaceAllUsesWith(call, result);
    LLVMSetOperand(v1, 0, call);
    LLVMSetOperand(result, 2, call);
}
static unsigned fixDepthChannels(LLVMModuleRef module, Gen &g) {
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (const char *list : {"air.fragment", "air.vertex"})
        for (EntryPoint &entry : entryPoints(module, list)) {
            bool used[kBufferIndexCount] = {false}, angle = false;
            std::vector<std::pair<long, long>> textures, atomicTextures;  // (binding, parameter)
            std::vector<LLVMValueRef> own;  // without the atomic textures' hidden buffers: those are counted for unused textures too
            std::vector<int> taken;
            for (LLVMValueRef arg : entry.args) {
                std::vector<LLVMValueRef> f = metadataOperands(arg);
                if (f.size() < 2 || !LLVMIsAConstantInt(f[0])) continue;
                if (!argumentNamed(f, "__nvta_")) own.push_back(arg);
                if (isBufferArgument(f)) {
                    markBufferIndices(f, used);
                    angle |= argumentNamed(f, "ANGLE_angleUniforms");
                } else if (isString(f[1], "air.texture") && !depthTextureArgument(f)) {
                    textures.push_back({metadataFieldAfter(f, "air.location_index"), (long)LLVMConstIntGetZExtValue(f[0])});
                }
            }
            if (!angle || textures.empty() || !atomicTextureBuffers(own, lowestHiddenBuffer(list), atomicTextures, taken)) continue;
            int hidden = freeBufferIndex(used, taken.empty() ? kHighestHiddenBuffer : taken.back() - 1, lowestHiddenBuffer(list));
            if (hidden < 0) continue;
            std::vector<std::pair<LLVMValueRef, long>> calls = textureSamplesAndReads(entry.function, textures);
            if (calls.empty()) continue;
            unsigned params = LLVMCountParams(entry.function);
            LLVMValueRef rebuilt = rebuildWithParameters(module, entry.function, LLVMPointerType(g.i32, 2), 1, ".nvds");
            LLVMValueRef mask = LLVMGetParam(rebuilt, params);
            LLVMSetValueName(mask, "__nvds");
            std::vector<LLVMValueRef> args = entry.args;
            args.push_back(hiddenBufferArgument(g, params, hidden, "air.read", "__nvds"));
            if (!updateEntryPoint(g, entry.node, rebuilt, args)) continue;
            if (!b) b = LLVMCreateBuilderInContext(g.context);
            for (auto &c : calls) {
                applyDepthChannelMask(g, b, c.first, mask, c.second);
                fixed++;
            }
            if (logging())
                fprintf(stderr, "[nvair] %s: %zu texture sample(s) / read(s) given depth channels, mask at buffer %d\n", LLVMGetValueName(rebuilt), calls.size(), hidden);
        }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- texture levels in writes, and in reads of read_write textures (LegacyMetalCompat/Kepler.m) ---------------------------
// The plugin stores through a surface of one level, the texture's first, and drops the level a shader names. A texture is a
// handle to it (its index, and the access above bit 32), and a view of one level has a handle of its own: a call with a level
// other than a constant 0 goes through that level's, from a table at the next hidden buffer index (item 101 fills it per draw):
// 16 words per texture index, {levels, handle index of level 1, 2, ...}. An element of an array of textures, or a texture that a
// condition picks, has its place in the table worked out where its handle comes from (i129, n108). A level the texture doesn't have is outside of it:
// not written, read as 0. The code has a store to the table that never runs: with it the driver lists the buffer as written,
// which tells item 101 that this pipeline needs the table. NVAIR_TEXTURE_LEVELS. (n89)
// A read of a read_write texture loads the texel's first 32 bits as they are, right for R32Float, R32Uint and R32Sint only. The
// library's read functions go through the texture unit, which knows the format, when bit 33 of the handle is clear, so it's
// cleared for textures of other formats: item 101 sets the last word of their records. Those reads don't see what the same
// dispatch wrote before them, as the raw ones do. NVAIR_READ_WRITE_FORMATS. (n91)
enum { kLevelTextures = 128, kLevelWords = 16, kTextureUnitWord = kLevelWords - 1, kLargestCopied = 4000 };  // the last: instructions
enum { kLevelCountBits = 4 };  // of a record's first word; above them: a bit of the last word of this record, the next one, ... (Metal takes 8 read_write textures)
// i64 (record, handle, level): the handle of the level, or a negative number when there is no such level
static LLVMValueRef levelHandleHelper(Gen &g, LLVMTypeRef record) {
    if (LLVMValueRef f = LLVMGetNamedFunction(g.module, "nvair.level.handle")) return f;
    LLVMTypeRef types[3] = {record, g.i64, g.i32};
    LLVMValueRef f = LLVMAddFunction(g.module, "nvair.level.handle", LLVMFunctionType(g.i64, types, 3, 0));
    markInline(g.context, f);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    auto block = [&](const char *name) { return LLVMAppendBasicBlockInContext(g.context, f, name); };
    LLVMBasicBlockRef entry = block("entry"), own = block("own"), other = block("other"), found = block("found"), missing = block("missing"),
                      never = block("never"), outside = block("outside");
    LLVMValueRef handle = LLVMGetParam(f, 1), level = LLVMGetParam(f, 2);
    auto word = [&](LLVMValueRef index) { return LLVMBuildGEP(b, LLVMGetParam(f, 0), &index, 1, ""); };
    LLVMPositionBuilderAtEnd(b, entry);
    LLVMBuildCondBr(b, LLVMBuildICmp(b, LLVMIntEQ, level, g.c32(0), ""), own, other);
    LLVMPositionBuilderAtEnd(b, own);
    LLVMBuildRet(b, handle);
    LLVMPositionBuilderAtEnd(b, other);
    LLVMValueRef levels = LLVMBuildAnd(b, LLVMBuildLoad(b, word(g.c32(0)), ""), g.c32((1 << kLevelCountBits) - 1), "");
    LLVMBuildCondBr(b, LLVMBuildICmp(b, LLVMIntULT, level, levels, ""), found, missing);
    LLVMPositionBuilderAtEnd(b, found);
    LLVMValueRef index = LLVMBuildZExt(b, LLVMBuildLoad(b, word(level), ""), g.i64, "");
    LLVMBuildRet(b, LLVMBuildOr(b, LLVMBuildAnd(b, handle, g.c64(0xffffffff00000000ull), ""), index, ""));
    LLVMPositionBuilderAtEnd(b, missing);
    LLVMValueRef last = LLVMBuildLoad(b, word(g.c32(kLevelWords - 1)), "");  // not `levels`: for a constant level the passes know it's no more than that
    LLVMBuildCondBr(b, LLVMBuildICmp(b, LLVMIntEQ, last, g.c32(0xffffffffu), ""), never, outside);
    LLVMPositionBuilderAtEnd(b, never);
    LLVMBuildStore(b, level, word(g.c32(kLevelWords - 1)));
    LLVMBuildBr(b, outside);
    LLVMPositionBuilderAtEnd(b, outside);
    LLVMBuildRet(b, g.c64(0x8000000000000000ull));
    LLVMDisposeBuilder(b);
    return f;
}
// i32 (pointer to a word of the table): the word. The store, which never runs, tells Kepler.m that the code uses the table
static LLVMValueRef tableWordHelper(Gen &g, LLVMTypeRef pointer) {
    if (LLVMValueRef f = LLVMGetNamedFunction(g.module, "nvair.table.word")) return f;
    LLVMValueRef f = LLVMAddFunction(g.module, "nvair.table.word", LLVMFunctionType(g.i32, &pointer, 1, 0));
    markInline(g.context, f);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    LLVMBasicBlockRef entry = LLVMAppendBasicBlockInContext(g.context, f, "entry"), never = LLVMAppendBasicBlockInContext(g.context, f, "never"),
                      done = LLVMAppendBasicBlockInContext(g.context, f, "done");
    LLVMPositionBuilderAtEnd(b, entry);
    LLVMValueRef word = LLVMBuildLoad(b, LLVMGetParam(f, 0), "");
    LLVMBuildCondBr(b, LLVMBuildICmp(b, LLVMIntEQ, word, g.c32(0xffffffffu), ""), never, done);
    LLVMPositionBuilderAtEnd(b, never);
    LLVMBuildStore(b, g.c32(0), LLVMGetParam(f, 0));
    LLVMBuildBr(b, done);
    LLVMPositionBuilderAtEnd(b, done);
    LLVMBuildRet(b, word);
    LLVMDisposeBuilder(b);
    return f;
}
static LLVMValueRef withoutRawBit(Gen &g, LLVMBuilderRef b, LLVMValueRef handle) { return LLVMBuildAnd(b, handle, g.c64(~(1ull << 33)), ""); }
// `read` with a leading i1: through the texture unit or not
static LLVMValueRef readEitherWay(Gen &g, LLVMValueRef read) {
    const std::string name = std::string("nvair.either.") + LLVMGetValueName(read);
    if (LLVMValueRef f = LLVMGetNamedFunction(g.module, name.c_str())) return f;
    const unsigned count = LLVMCountParams(read);
    std::vector<LLVMTypeRef> types(count + 1);
    LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(read));
    types[0] = LLVMInt1TypeInContext(g.context);
    LLVMGetParamTypes(type, types.data() + 1);
    LLVMValueRef f = LLVMAddFunction(g.module, name.c_str(), LLVMFunctionType(LLVMGetReturnType(type), types.data(), count + 1, 0));
    markInline(g.context, f);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    LLVMBasicBlockRef entry = LLVMAppendBasicBlockInContext(g.context, f, "entry"), ways[2] = {LLVMAppendBasicBlockInContext(g.context, f, "unit"), LLVMAppendBasicBlockInContext(g.context, f, "raw")},
                      done = LLVMAppendBasicBlockInContext(g.context, f, "done");
    LLVMPositionBuilderAtEnd(b, entry);
    LLVMBuildCondBr(b, LLVMGetParam(f, 0), ways[0], ways[1]);
    LLVMValueRef results[2];
    for (int way = 0; way < 2; way++) {
        std::vector<LLVMValueRef> args(count);
        for (unsigned i = 0; i < count; i++) args[i] = LLVMGetParam(f, i + 1);
        LLVMPositionBuilderAtEnd(b, ways[way]);
        if (!way) args[0] = LLVMBuildIntToPtr(b, withoutRawBit(g, b, LLVMBuildPtrToInt(b, args[0], g.i64, "")), types[1], "");
        results[way] = LLVMBuildCall(b, read, args.data(), count, "");
        LLVMBuildBr(b, done);
    }
    LLVMPositionBuilderAtEnd(b, done);
    LLVMValueRef result = LLVMBuildPhi(b, LLVMGetReturnType(type), "");
    LLVMAddIncoming(result, results, ways, 2);
    LLVMBuildRet(b, result);
    LLVMDisposeBuilder(b);
    return f;
}
// Copies `blocks` of a function to its end; `copies` gets every instruction's copy. Allocas must be in other blocks.
static LLVMBasicBlockRef copyBlocks(Gen &g, LLVMBuilderRef b, LLVMValueRef function, const std::vector<LLVMBasicBlockRef> &blocks, std::map<LLVMValueRef, LLVMValueRef> &copies) {
    std::map<LLVMBasicBlockRef, LLVMBasicBlockRef> to;
    for (LLVMBasicBlockRef bb : blocks) to[bb] = LLVMAppendBasicBlockInContext(g.context, function, "copy");
    std::vector<std::pair<LLVMValueRef, LLVMValueRef>> made;
    for (LLVMBasicBlockRef bb : blocks) {
        LLVMPositionBuilderAtEnd(b, to[bb]);
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
            LLVMValueRef callee = LLVMIsACallInst(inst) ? calledFunction(inst) : nullptr, copy;
            if (callee && startsWith(LLVMGetValueName(callee), "llvm.dbg.")) continue;
            if (LLVMIsAPHINode(inst)) copy = LLVMBuildPhi(b, LLVMTypeOf(inst), "");
            else LLVMInsertIntoBuilder(b, copy = LLVMInstructionClone(inst));
            copies[inst] = copy;
            made.push_back({inst, copy});
        }
    }
    auto copyOf = [&](LLVMValueRef v) {
        if (LLVMValueIsBasicBlock(v)) {
            auto block = to.find(LLVMValueAsBasicBlock(v));
            return block == to.end() ? v : LLVMBasicBlockAsValue(block->second);
        }
        auto value = copies.find(v);
        return value == copies.end() ? v : value->second;
    };
    for (auto &m : made) {
        if (LLVMIsAPHINode(m.first)) {
            for (unsigned i = 0; i < LLVMCountIncoming(m.first); i++) {
                LLVMValueRef value = copyOf(LLVMGetIncomingValue(m.first, i));
                LLVMBasicBlockRef from = to[LLVMGetIncomingBlock(m.first, i)];
                LLVMAddIncoming(m.second, &value, &from, 1);
            }
            continue;
        }
        for (int i = 0; i < LLVMGetNumOperands(m.first); i++) {
            LLVMValueRef operand = LLVMGetOperand(m.first, (unsigned)i), copy = operand ? copyOf(operand) : nullptr;
            if (copy != operand) LLVMSetOperand(m.second, (unsigned)i, copy);
        }
    }
    return to[blocks[0]];
}
struct TextureArgument { long binding, parameter, count; };  // count: of the elements, for an array
static LLVMValueRef withoutCasts(LLVMValueRef v) {
    while (LLVMIsACastInst(v)) v = LLVMGetOperand(v, 0);
    return v;
}
// What the only write to a variable stores, if it's a parameter; null otherwise
static LLVMValueRef onlyStored(LLVMValueRef variable) {
    LLVMValueRef stored = nullptr;
    std::vector<LLVMValueRef> pointers = {variable};
    std::set<LLVMValueRef> seen = {variable};
    for (size_t i = 0; i < pointers.size(); i++)
        for (LLVMUseRef u = LLVMGetFirstUse(pointers[i]); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u), callee = LLVMIsACallInst(user) ? calledFunction(user) : nullptr;
            if (LLVMIsALoadInst(user) || (callee && startsWith(LLVMGetValueName(callee), "llvm.lifetime."))) continue;
            if (LLVMIsAStoreInst(user) && LLVMGetOperand(user, 1) == pointers[i] && !stored) stored = withoutCasts(LLVMGetOperand(user, 0));
            else if (LLVMIsACastInst(user) || LLVMIsAPHINode(user) || LLVMIsASelectInst(user)) {
                if (seen.insert(user).second) pointers.push_back(user);
            } else return nullptr;
        }
    return stored && LLVMIsAArgument(stored) ? stored : nullptr;
}
// Where a texture's handle comes from. `from` is the handle, or a pointer to it: a load leads to that. An argument, an element of an array
// argument (*place: a pointer to it) or a variable that holds an argument; -1: elsewhere
static int textureOrigin(LLVMValueRef function, const std::vector<TextureArgument> &textures, LLVMValueRef from, LLVMValueRef *place) {
    LLVMValueRef base = from;
    while (LLVMIsACastInst(base) || LLVMIsAGetElementPtrInst(base)) base = LLVMGetOperand(base, 0);
    *place = LLVMGetTypeKind(LLVMTypeOf(base)) == LLVMPointerTypeKind && !LLVMGetPointerAddressSpace(LLVMTypeOf(base)) && LLVMIsAArgument(base) ? from : nullptr;
    if (LLVMIsAAllocaInst(base) && base == from) base = onlyStored(base);
    else if (base != from && !*place) return -1;
    for (size_t t = 0; base && t < textures.size(); t++)
        if (base == LLVMGetParam(function, (unsigned)textures[t].parameter)) return (int)t;
    return -1;
}
static LLVMValueRef handleOrPlace(LLVMValueRef v) {  // the value itself without casts, or what it's loaded from
    v = withoutCasts(v);
    return LLVMIsALoadInst(v) ? withoutCasts(LLVMGetOperand(v, 0)) : v;
}
// All of them, through conditions and joins of branches; false if one is elsewhere
static bool textureOrigins(LLVMValueRef function, const std::vector<TextureArgument> &textures, LLVMValueRef texture, std::set<LLVMValueRef> &seen, std::set<int> &origins) {
    texture = handleOrPlace(texture);
    if (!seen.insert(texture).second) return true;
    if (LLVMIsASelectInst(texture))
        return textureOrigins(function, textures, LLVMGetOperand(texture, 1), seen, origins) && textureOrigins(function, textures, LLVMGetOperand(texture, 2), seen, origins);
    if (LLVMIsAPHINode(texture)) {
        for (unsigned i = 0; i < LLVMCountIncoming(texture); i++)
            if (!textureOrigins(function, textures, LLVMGetIncomingValue(texture, i), seen, origins)) return false;
        return true;
    }
    LLVMValueRef place;
    const int origin = textureOrigin(function, textures, texture, &place);
    if (origin >= 0) origins.insert(origin);
    return origin >= 0;
}
// The first word, in the table, of the record of a texture that has only such origins; made: those done
static LLVMValueRef recordAt(Gen &g, LLVMBuilderRef b, LLVMValueRef function, const std::vector<TextureArgument> &textures, LLVMValueRef texture, std::map<LLVMValueRef, LLVMValueRef> &made) {
    texture = handleOrPlace(texture);
    auto known = made.find(texture);
    if (known != made.end()) return known->second;
    LLVMValueRef at, place;
    if (LLVMIsAPHINode(texture)) {
        LLVMPositionBuilderBefore(b, texture);
        made[texture] = at = LLVMBuildPhi(b, g.i32, "");
        for (unsigned i = 0; i < LLVMCountIncoming(texture); i++) {
            LLVMValueRef value = recordAt(g, b, function, textures, LLVMGetIncomingValue(texture, i), made);
            LLVMBasicBlockRef from = LLVMGetIncomingBlock(texture, i);
            LLVMAddIncoming(at, &value, &from, 1);
        }
        return at;
    }
    if (LLVMIsASelectInst(texture)) {
        LLVMValueRef ways[2] = {recordAt(g, b, function, textures, LLVMGetOperand(texture, 1), made), recordAt(g, b, function, textures, LLVMGetOperand(texture, 2), made)};
        LLVMPositionBuilderBefore(b, texture);
        return made[texture] = LLVMBuildSelect(b, LLVMGetOperand(texture, 0), ways[0], ways[1], "");
    }
    const int origin = textureOrigin(function, textures, texture, &place);
    at = g.c32((unsigned)textures[(size_t)origin].binding * kLevelWords);
    if (place && LLVMIsAInstruction(place)) {
        LLVMPositionBuilderBefore(b, place);
        LLVMValueRef element = LLVMBuildTrunc(b, LLVMBuildLShr(b, bytesBefore(g, b, place), g.c64(3), ""), g.i32, "");
        at = LLVMBuildAdd(b, LLVMBuildMul(b, element, g.c32(kLevelWords), ""), at, "");
    }
    return made[texture] = at;
}
// The calls of a function on writable textures with a level that isn't a constant 0, and, with `reads`, every read of a
// read_write one
struct TextureCall {
    LLVMValueRef call;
    bool atLevel, isRead;
    std::set<int> origins;  // in `textures`
};
static std::vector<TextureCall> callsWithLevels(LLVMValueRef function, const std::vector<TextureArgument> &textures, bool levels, bool reads) {
    static const char *const kKinds[] = {"2d.", "2d_array.", "3d.", "cube.", "cube_array."};
    std::vector<TextureCall> calls;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(function); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
            if (!LLVMIsACallInst(inst)) continue;
            LLVMValueRef callee = calledFunction(inst);
            const char *name = callee ? LLVMGetValueName(callee) : "";
            const bool isWrite = startsWith(name, "air.write_texture_");
            if (!isWrite && !startsWith(name, "air.read_texture_")) continue;
            const char *kind = name + strlen(isWrite ? "air.write_texture_" : "air.read_texture_");
            const unsigned count = LLVMGetNumArgOperands(inst);
            if (count < 3) continue;
            LLVMValueRef level = LLVMGetOperand(inst, count - 2), access = LLVMGetOperand(inst, count - 1);
            if (!isWrite && !(LLVMIsAConstantInt(access) && LLVMConstIntGetZExtValue(access) == 3)) continue;  // 3: read_write
            const bool hasLevel = count >= 4 && std::any_of(std::begin(kKinds), std::end(kKinds), [&](const char *k) { return startsWith(kind, k); }) &&
                                  (isInt(LLVMTypeOf(level), 32) || isInt(LLVMTypeOf(level), 16));
            const bool atLevel = levels && hasLevel && !(LLVMIsAConstantInt(level) && !LLVMConstIntGetZExtValue(level)), isRead = reads && !isWrite;
            if (!atLevel && !isRead) continue;
            TextureCall call = {inst, atLevel, isRead, {}};
            std::set<LLVMValueRef> seen;
            if (textureOrigins(function, textures, LLVMGetOperand(inst, 0), seen, call.origins)) calls.push_back(call);
        }
    return calls;
}
// `base`: the texture's handle as an i64, for a read perhaps without the raw bit. `first`: the first word of its record in the table
static void useLevelHandle(Gen &g, LLVMBuilderRef b, LLVMValueRef call, LLVMValueRef table, LLVMValueRef first, LLVMValueRef base) {
    LLVMPositionBuilderBefore(b, call);
    const unsigned at = LLVMGetNumArgOperands(call) - 2;
    LLVMValueRef texture = LLVMGetOperand(call, 0), level = LLVMGetOperand(call, at);
    LLVMValueRef args[3] = {LLVMBuildGEP(b, table, &first, 1, ""), base, isInt(LLVMTypeOf(level), 32) ? level : LLVMBuildZExt(b, level, g.i32, "")};
    LLVMValueRef handle = LLVMBuildCall(b, levelHandleHelper(g, LLVMTypeOf(table)), args, 3, "");
    LLVMValueRef isOutside = LLVMBuildICmp(b, LLVMIntSLT, handle, g.c64(0), "");
    LLVMValueRef coordinates = LLVMGetOperand(call, 1), x = LLVMBuildExtractElement(b, coordinates, g.c32(0), "");
    x = LLVMBuildSelect(b, isOutside, LLVMConstInt(LLVMTypeOf(x), ~0ull, 0), x, "");
    LLVMValueRef own = LLVMBuildSelect(b, isOutside, args[1], handle, "");
    LLVMSetOperand(call, 1, LLVMBuildInsertElement(b, coordinates, x, g.c32(0), ""));
    LLVMSetOperand(call, 0, LLVMBuildIntToPtr(b, own, LLVMTypeOf(texture), ""));
    LLVMSetOperand(call, at, LLVMConstNull(LLVMTypeOf(level)));
}
static unsigned fixTextureLevels(LLVMModuleRef module, Gen &g) {
    const bool levels = !disabled("NVAIR_TEXTURE_LEVELS"), reads = !disabled("NVAIR_READ_WRITE_FORMATS");
    if (!levels && !reads) return 0;
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (const char *list : {"air.kernel", "air.fragment", "air.vertex"})
        for (EntryPoint &entry : entryPoints(module, list)) {
            if (isDriversOwn(entry.function)) continue;  // Kepler.m doesn't see its pipelines
            bool used[kBufferIndexCount] = {false}, angle = false, hasColorTexture = false, done = false;
            std::vector<TextureArgument> textures;
            std::vector<std::pair<long, long>> atomicTextures;  // (binding, parameter)
            std::vector<LLVMValueRef> own;                      // without the other hidden buffers
            std::vector<int> taken;
            for (LLVMValueRef arg : entry.args) {
                std::vector<LLVMValueRef> f = metadataOperands(arg);
                if (f.size() < 2 || !LLVMIsAConstantInt(f[0])) continue;
                done |= argumentNamed(f, "__nvlv");
                if (argumentNamed(f, "__nvta_") || argumentNamed(f, "__nvds")) continue;
                own.push_back(arg);
                if (isBufferArgument(f)) {
                    markBufferIndices(f, used);
                    angle |= argumentNamed(f, "ANGLE_angleUniforms");
                } else if (isString(f[1], "air.texture")) {
                    hasColorTexture |= !depthTextureArgument(f);
                    const long binding = metadataFieldAfter(f, "air.location_index"), count = metadataFieldAfter(f, "air.location_index", 2);
                    const bool isWritable = std::any_of(f.begin(), f.end(), [](LLVMValueRef v) { return isString(v, "air.write") || isString(v, "air.read_write"); });
                    if (isWritable && binding >= 0 && count > 0 && binding + count <= kLevelTextures)
                        textures.push_back({binding, (long)LLVMConstIntGetZExtValue(f[0]), count});
                }
            }
            if (done || textures.empty()) continue;
            std::vector<TextureCall> calls = callsWithLevels(entry.function, textures, levels, reads);
            if (calls.empty() || !atomicTextureBuffers(own, lowestHiddenBuffer(list), atomicTextures, taken)) continue;
            int hidden = freeBufferIndex(used, taken.empty() ? kHighestHiddenBuffer : taken.back() - 1, lowestHiddenBuffer(list));
            if (hidden >= 0 && angle && hasColorTexture && strcmp(list, "air.kernel")) hidden = freeBufferIndex(used, hidden - 1, lowestHiddenBuffer(list));  // item 62's
            if (hidden < 0) {
                if (logging()) fprintf(stderr, "[nvair] %s: texture levels, but no free buffer index for them\n", LLVMGetValueName(entry.function));
                continue;
            }
            const unsigned params = LLVMCountParams(entry.function);
            LLVMValueRef rebuilt = rebuildWithParameters(module, entry.function, LLVMPointerType(g.i32, 1), 1, ".nvlv");
            LLVMValueRef table = LLVMGetParam(rebuilt, params);
            LLVMSetValueName(table, "__nvlv");
            std::vector<LLVMValueRef> args = entry.args;
            args.push_back(hiddenBufferArgument(g, params, hidden, "air.read_write", "__nvlv"));
            if (!updateEntryPoint(g, entry.node, rebuilt, args)) continue;
            if (!b) b = LLVMCreateBuilderInContext(g.context);
            // A new first block looks up, once, which of the textures read go through the texture unit. When none does, the code
            // goes on as it was. Otherwise it goes to a copy whose reads do: a branch at each read keeps the compiler from
            // unrolling loops (R32Float took 2.4 times as long). Very large functions get those branches.
            std::map<int, LLVMValueRef> throughUnit;  // by place in `textures`; for an array, whether any element goes there
            std::map<int, LLVMValueRef> arrayUnits;   // and the word that has a bit for each element
            std::vector<TextureCall> copied;
            unsigned atLevels = 0;
            for (TextureCall &c : calls)
                if (c.isRead) for (int origin : c.origins) throughUnit[origin] = nullptr;
            const auto wordAt = [&](LLVMValueRef index) {
                LLVMValueRef at = LLVMBuildGEP(b, table, &index, 1, "");
                return LLVMBuildCall(b, tableWordHelper(g, LLVMTypeOf(table)), &at, 1, "");
            };
            const auto unitOf = [&](LLVMValueRef first) {  // "!= 0" swaps the two ways, and then only the copy's loops are unrolled
                return LLVMBuildICmp(b, LLVMIntEQ, wordAt(LLVMBuildAdd(b, first, g.c32(kTextureUnitWord), "")), g.c32(1), "");
            };
            if (!throughUnit.empty()) {
                std::vector<LLVMBasicBlockRef> blocks;
                size_t size = 0;
                for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(rebuilt); bb; bb = LLVMGetNextBasicBlock(bb)) {
                    blocks.push_back(bb);
                    for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) size++;
                }
                LLVMBasicBlockRef start = LLVMInsertBasicBlockInContext(g.context, blocks[0], "start");
                LLVMPositionBuilderAtEnd(b, start);
                for (LLVMValueRef inst = LLVMGetFirstInstruction(blocks[0]), next; inst; inst = next) {
                    next = LLVMGetNextInstruction(inst);
                    if (!LLVMIsAAllocaInst(inst)) continue;
                    LLVMInstructionRemoveFromParent(inst);
                    LLVMInsertIntoBuilder(b, inst);
                }
                LLVMValueRef any = nullptr;
                for (auto &t : throughUnit) {
                    const TextureArgument &texture = textures[(size_t)t.first];
                    if (texture.count == 1) t.second = unitOf(g.c32((unsigned)texture.binding * kLevelWords));
                    else {
                        LLVMValueRef word = arrayUnits[t.first] = wordAt(g.c32((unsigned)texture.binding * kLevelWords));
                        LLVMValueRef bits = LLVMBuildAnd(b, word, g.c32(((1u << std::min<long>(texture.count, 32 - kLevelCountBits - 1)) - 1) << kLevelCountBits), "");
                        t.second = LLVMBuildICmp(b, LLVMIntNE, bits, g.c32(0), "");
                    }
                    any = any ? LLVMBuildOr(b, any, t.second, "") : t.second;
                }
                if (size <= kLargestCopied) {
                    std::map<LLVMValueRef, LLVMValueRef> copies;
                    LLVMBasicBlockRef copy = copyBlocks(g, b, rebuilt, blocks, copies);
                    LLVMPositionBuilderAtEnd(b, start);
                    LLVMBuildCondBr(b, any, copy, blocks[0]);
                    for (TextureCall &c : calls) copied.push_back({copies[c.call], c.atLevel, c.isRead, c.origins});
                    for (TextureCall &c : calls) c.isRead = false;
                } else LLVMBuildBr(b, blocks[0]);
            }
            const bool one = !copied.empty() && throughUnit.size() == 1 && textures[(size_t)throughUnit.begin()->first].count == 1;  // then the copy is only for textures that do
            calls.insert(calls.end(), copied.begin(), copied.end());
            std::map<LLVMValueRef, LLVMValueRef> records;
            for (TextureCall &c : calls) {
                if (!c.atLevel && !c.isRead) continue;
                LLVMValueRef texture = LLVMGetOperand(c.call, 0), first = recordAt(g, b, rebuilt, textures, texture, records);
                LLVMPositionBuilderBefore(b, c.call);
                LLVMValueRef handle = LLVMBuildPtrToInt(b, texture, g.i64, ""), unit = nullptr;
                if (c.isRead && !one) {
                    const int origin = *c.origins.begin();
                    const unsigned element = LLVMIsAConstantInt(first) ? (unsigned)LLVMConstIntGetZExtValue(first) / kLevelWords - (unsigned)textures[(size_t)origin].binding : 0;
                    if (!LLVMIsAConstantInt(first)) unit = unitOf(first);
                    else if (textures[(size_t)origin].count == 1 || element >= std::min<unsigned long>((unsigned long)textures[(size_t)origin].count, 32 - kLevelCountBits)) unit = throughUnit[origin];
                    else {
                        LLVMValueRef bit = LLVMBuildAnd(b, arrayUnits[origin], g.c32(1u << (element + kLevelCountBits)), "");
                        unit = LLVMBuildICmp(b, LLVMIntNE, bit, g.c32(0), "");
                    }
                }
                if (c.isRead && one) handle = withoutRawBit(g, b, handle);
                else if (c.isRead && c.atLevel) handle = LLVMBuildSelect(b, unit, withoutRawBit(g, b, handle), handle, "");
                if (c.atLevel) {
                    useLevelHandle(g, b, c.call, table, first, handle);
                    atLevels++;
                } else if (one) {
                    LLVMSetOperand(c.call, 0, LLVMBuildIntToPtr(b, handle, LLVMTypeOf(texture), ""));
                } else {
                    std::vector<LLVMValueRef> args = {unit};
                    for (unsigned i = 0; i < LLVMGetNumArgOperands(c.call); i++) args.push_back(LLVMGetOperand(c.call, i));
                    LLVMReplaceAllUsesWith(c.call, LLVMBuildCall(b, readEitherWay(g, calledFunction(c.call)), args.data(), (unsigned)args.size(), ""));
                    LLVMInstructionEraseFromParent(c.call);
                }
                fixed++;
            }
            if (logging())
                fprintf(stderr, "[nvair] %s: %u texture access(es) at a level, %zu read_write texture(s) read by format%s, table at buffer %d\n", LLVMGetValueName(rebuilt), atLevels,
                        throughUnit.size(), copied.empty() ? "" : " in a copy", hidden);
        }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- large copies as loops ------------------------------------------------------------------------------------------
// The back end's time is about cubic in a constant-length memcpy's size (a WebGPU CTS kernel took 13 minutes): copies
// of 64 bytes or more, whole words, become word loops with a number of turns that the back end can't know. NVAIR_LARGE_COPY_LOOP.
// (n12) Only those to or from a thread's own memory: fillAndCopyByWords does the others, whose loads and stores it can put one after the other.
// A number of turns that the back end can't know: + bit 8 of the lane's number, which is 0. It sees through opaqueMin, and unrolls loops of up to about 150
// instructions in all, at the same cost as without the loop. Not lane >> 8: that becomes a multiplication by a constant that the code loads from memory
static LLVMValueRef hiddenCount(Gen &g, LLVMBuilderRef b, LLVMValueRef count) {
    LLVMValueRef lane = LLVMBuildCall(b, g.intrinsic("llvm.nvvm.read.sreg.lane.id", g.i32, nullptr, 0), nullptr, 0, "");
    return LLVMBuildAdd(b, count, LLVMBuildAnd(b, lane, g.c32(256), ""), "");
}
static LLVMValueRef copyHelper(Gen &g, unsigned dstSpace, unsigned srcSpace) {
    char name[64];
    snprintf(name, sizeof name, "nvair.copy.%u.%u", dstSpace, srcSpace);
    if (LLVMValueRef f = LLVMGetNamedFunction(g.module, name)) return f;
    LLVMTypeRef i8 = LLVMInt8TypeInContext(g.context);
    LLVMTypeRef params[3] = {LLVMPointerType(i8, dstSpace), LLVMPointerType(i8, srcSpace), g.i32};
    LLVMValueRef f = LLVMAddFunction(g.module, name, LLVMFunctionType(LLVMVoidTypeInContext(g.context), params, 3, 0));
    markInline(g.context, f);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    LLVMBasicBlockRef entry = LLVMAppendBasicBlockInContext(g.context, f, ""), loop = LLVMAppendBasicBlockInContext(g.context, f, ""),
                      done = LLVMAppendBasicBlockInContext(g.context, f, "");
    LLVMPositionBuilderAtEnd(b, entry);
    LLVMValueRef dst = LLVMBuildBitCast(b, LLVMGetParam(f, 0), LLVMPointerType(g.i32, dstSpace), "");
    LLVMValueRef src = LLVMBuildBitCast(b, LLVMGetParam(f, 1), LLVMPointerType(g.i32, srcSpace), "");
    LLVMValueRef count = hiddenCount(g, b, LLVMGetParam(f, 2));
    LLVMBuildBr(b, loop);
    LLVMPositionBuilderAtEnd(b, loop);
    LLVMValueRef i = LLVMBuildPhi(b, g.i32, "");
    LLVMValueRef from = LLVMBuildGEP(b, src, &i, 1, ""), to = LLVMBuildGEP(b, dst, &i, 1, "");
    LLVMValueRef word = LLVMBuildLoad(b, from, "");
    LLVMSetAlignment(word, 4);
    LLVMSetAlignment(LLVMBuildStore(b, word, to), 4);
    LLVMValueRef next = LLVMBuildAdd(b, i, g.c32(1), "");
    LLVMValueRef zero = g.c32(0);
    LLVMBasicBlockRef from0 = entry, fromLoop = loop;
    LLVMAddIncoming(i, &zero, &from0, 1);
    LLVMAddIncoming(i, &next, &fromLoop, 1);
    LLVMBuildCondBr(b, LLVMBuildICmp(b, LLVMIntULT, next, count, ""), loop, done);
    LLVMPositionBuilderAtEnd(b, done);
    LLVMBuildRetVoid(b);
    LLVMDisposeBuilder(b);
    return f;
}
// A fill (llvm.memset) is worse: the plugin makes it a loop that stores a byte a turn, which is slow to run, and inside another loop the
// back end takes time that grows with the cube of its size: `for (k...) w[k] = T{}` with 128 bytes a T took 14 seconds, and WGSL's zeroed
// workgroup memory is just that. So fills are done in words, short ones one after the other, longer ones in turns of eight, whose number the
// back end can't know. Copies that loopLargeCopies leaves go the same way: 48 bytes in a loop took 3.5 seconds,
// 64 single bytes more than 8. A thread's own variables mostly go into registers, so theirs wait for the last stages. Fills appear again when the plugin merges
// stores of zeros, so this runs before each of its pass managers. NVAIR_FILL_WORDS. (n128)
// How many values go one after the other: more take longer to build, and turns take a little longer to run. Bytes and half-words, and a thread's own memory, take longest to build
enum { kWordsAtOnce = 64, kOwnWordsAtOnce = 32, kNarrowAtOnce = 32, kFillTurn = 8 };
static void moveUnit(Gen &g, LLVMBuilderRef b, LLVMValueRef to, LLVMValueRef from, LLVMValueRef at, unsigned unit) {  // to[at] = from[at], or = from if it's a value
    LLVMValueRef value = from;
    if (LLVMGetTypeKind(LLVMTypeOf(from)) == LLVMPointerTypeKind) LLVMSetAlignment(value = LLVMBuildLoad(b, LLVMBuildGEP(b, from, &at, 1, ""), ""), unit);
    LLVMSetAlignment(LLVMBuildStore(b, value, LLVMBuildGEP(b, to, &at, 1, "")), unit);
}
static LLVMValueRef turnsHelper(Gen &g, unsigned space, unsigned unit, int from) {  // from: the address space copied from, or -1 to fill with a value
    char name[64];
    snprintf(name, sizeof name, from < 0 ? "nvair.fill.%u.%u" : "nvair.copies.%u.%u.%d", space, unit, from);
    if (LLVMValueRef f = LLVMGetNamedFunction(g.module, name)) return f;
    LLVMTypeRef type = LLVMIntTypeInContext(g.context, unit * 8), params[3] = {LLVMPointerType(type, space), from < 0 ? type : LLVMPointerType(type, from), g.i32};  // the last: turns, 1 or more
    LLVMValueRef f = LLVMAddFunction(g.module, name, LLVMFunctionType(LLVMVoidTypeInContext(g.context), params, 3, 0));
    markInline(g.context, f);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    LLVMBasicBlockRef entry = LLVMAppendBasicBlockInContext(g.context, f, ""), loop = LLVMAppendBasicBlockInContext(g.context, f, ""), done = LLVMAppendBasicBlockInContext(g.context, f, "");
    LLVMPositionBuilderAtEnd(b, entry);
    LLVMValueRef turns = hiddenCount(g, b, LLVMGetParam(f, 2)), zero = g.c32(0);
    LLVMBuildBr(b, loop);
    LLVMPositionBuilderAtEnd(b, loop);
    LLVMValueRef turn = LLVMBuildPhi(b, g.i32, ""), first = LLVMBuildMul(b, turn, g.c32(kFillTurn), "");
    // the pointers move once a turn: what is added to them is then part of the load or store
    LLVMValueRef to = LLVMBuildGEP(b, LLVMGetParam(f, 0), &first, 1, ""), values = LLVMGetParam(f, 1);
    if (from >= 0) values = LLVMBuildGEP(b, values, &first, 1, "");
    for (unsigned i = 0; i < kFillTurn; i++) moveUnit(g, b, to, values, g.c32(i), unit);
    LLVMValueRef next = LLVMBuildAdd(b, turn, g.c32(1), "");
    LLVMAddIncoming(turn, &zero, &entry, 1);
    LLVMAddIncoming(turn, &next, &loop, 1);
    LLVMBuildCondBr(b, LLVMBuildICmp(b, LLVMIntULT, next, turns, ""), loop, done);
    LLVMPositionBuilderAtEnd(b, done);
    LLVMBuildRetVoid(b);
    LLVMDisposeBuilder(b);
    return f;
}
static bool isPrivate(LLVMValueRef call, unsigned i) { return !LLVMGetPointerAddressSpace(LLVMTypeOf(LLVMGetOperand(call, i))); }  // whether that argument points to a thread's own memory
static bool holdsPointers(LLVMTypeRef type) {
    const int kind = LLVMGetTypeKind(type);
    if (kind == LLVMArrayTypeKind || kind == LLVMVectorTypeKind) return holdsPointers(LLVMGetElementType(type));
    if (kind != LLVMStructTypeKind) return kind == LLVMPointerTypeKind;
    std::vector<LLVMTypeRef> members(LLVMCountStructElementTypes(type));
    if (!members.empty()) LLVMGetStructElementTypes(type, members.data());
    for (LLVMTypeRef member : members)
        if (holdsPointers(member)) return true;
    return false;
}
// A thread's own variable with textures, samplers or pointers in it must stay in one piece: the plugin gives its copies an
// alignment of 1, and with the textures of i148 copied as bytes the GPU was lost once, with a write to an address without memory. Every reference measured afterwards
// was right, so why isn't known. A variable that isn't seen to be free of them counts as well
static bool mayHoldPointers(LLVMValueRef p) {
    while (!LLVMIsAAllocaInst(p)) {
        const bool isStep = LLVMIsABitCastInst(p) || LLVMIsAGetElementPtrInst(p);
        if (!isStep) return true;
        p = LLVMGetOperand(p, 0);
    }
    return holdsPointers(LLVMGetAllocatedType(p));
}
static unsigned fillAndCopyByWords(LLVMModuleRef module, Gen &g) {
    unsigned hidden = 0;
    std::vector<LLVMValueRef> calls;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const bool isFill = startsWith(LLVMGetValueName(f), "llvm.memset.");
        if (!LLVMIsDeclaration(f) || (!isFill && !startsWith(LLVMGetValueName(f), "llvm.memcpy."))) continue;
        for (LLVMValueRef call : callsTo(f, 5)) {  // to, value or from, length, alignment, whether it's volatile
            LLVMValueRef length = LLVMGetOperand(call, 2), align = LLVMGetOperand(call, 3), isVolatile = LLVMGetOperand(call, 4);
            if (!LLVMIsAConstantInt(length) || !LLVMIsAConstantInt(align) || !LLVMIsAConstantInt(isVolatile) || LLVMConstIntGetZExtValue(isVolatile)) continue;
            const unsigned long long bytes = LLVMConstIntGetZExtValue(length);
            if (!bytes || bytes >= 1u << 30 || (!isFill && bytes < 16)) continue;
            if (isPrivate(call, 0) || (!isFill && isPrivate(call, 1))) {
                if (!isFill && !disabled("NVAIR_LARGE_COPY_LOOP") && bytes >= 64 && !(bytes % 4) && LLVMConstIntGetZExtValue(align) >= 4) continue;  // loopLargeCopies
                // a thread's own variable may still go into registers, until the entry point has given up its arguments
                if (LLVMCountParams(LLVMGetBasicBlockParent(LLVMGetInstructionParent(call)))) continue;
                if ((isPrivate(call, 0) && mayHoldPointers(LLVMGetOperand(call, 0))) || (!isFill && isPrivate(call, 1) && mayHoldPointers(LLVMGetOperand(call, 1)))) continue;
            }
            calls.push_back(call);
        }
    }
    if (calls.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef call : calls) {
        LLVMPositionBuilderBefore(b, call);
        LLVMValueRef to = LLVMGetOperand(call, 0), from = LLVMGetOperand(call, 1);
        const bool isFill = LLVMGetTypeKind(LLVMTypeOf(from)) != LLVMPointerTypeKind;
        const unsigned bytes = (unsigned)LLVMConstIntGetZExtValue(LLVMGetOperand(call, 2)), align = (unsigned)LLVMConstIntGetZExtValue(LLVMGetOperand(call, 3));
        const unsigned unit = align >= 4 && !(align % 4) ? 4 : align == 2 ? 2 : 1, units = bytes / unit;
        auto pointer = [&](LLVMValueRef p, unsigned size) { return LLVMBuildBitCast(b, p, LLVMPointerType(LLVMIntTypeInContext(g.context, size * 8), LLVMGetPointerAddressSpace(LLVMTypeOf(p))), ""); };
        auto source = [&](unsigned size) {
            if (!isFill) return pointer(from, size);
            if (size == 1) return from;
            LLVMTypeRef type = LLVMIntTypeInContext(g.context, size * 8);
            return LLVMBuildMul(b, LLVMBuildZExt(b, from, type, ""), LLVMConstInt(type, 0x01010101u >> (32 - size * 8), 0), "");
        };
        // The back end can take two loads of a thread's variable at the same constant place for one value although it was written in between (n26): so the
        // places get an index that is always 0, from the lane's number, another one for every copy
        LLVMValueRef zero = nullptr;
        if (!isFill && isPrivate(call, 1)) {
            LLVMValueRef lane = LLVMBuildCall(b, g.intrinsic("llvm.nvvm.read.sreg.lane.id", g.i32, nullptr, 0), nullptr, 0, "");
            zero = LLVMBuildAnd(b, LLVMBuildAdd(b, lane, g.c32(hidden++ * 32 % 0x3fffff00), ""), g.c32(1u << 30), "");
        }
        auto move = [&](unsigned size, unsigned first, unsigned end) {  // the values number first..<end of that size
            LLVMValueRef t = pointer(to, size), f = source(size);
            for (unsigned i = first; i < end; i++) moveUnit(g, b, t, f, zero ? LLVMBuildAdd(b, zero, g.c32(i), "") : g.c32(i), size);
        };
        unsigned done = 0;
        const bool isOwn = isPrivate(call, 0) || (!isFill && isPrivate(call, 1));
        if (units > (isOwn ? unit == 4 ? kOwnWordsAtOnce : kFillTurn : unit == 4 ? kWordsAtOnce : kNarrowAtOnce)) {
            LLVMValueRef args[3] = {pointer(to, unit), source(unit), g.c32(units / kFillTurn)};
            LLVMBuildCall(b, turnsHelper(g, LLVMGetPointerAddressSpace(LLVMTypeOf(to)), unit, isFill ? -1 : (int)LLVMGetPointerAddressSpace(LLVMTypeOf(from))), args, 3, "");
            done = units / kFillTurn * kFillTurn;
        }
        move(unit, done, units);
        if (bytes % unit) move(1, units * unit, bytes);
        LLVMInstructionEraseFromParent(call);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)calls.size();
}
static unsigned loopLargeCopies(LLVMModuleRef module, Gen &g) {
    std::vector<LLVMValueRef> copies;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *fname = LLVMGetValueName(f);
        if (LLVMIsDeclaration(f) || startsWith(fname, "nvair.")) continue;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (!LLVMIsACallInst(inst)) continue;
                LLVMValueRef callee = calledFunction(inst);
                if (!callee || !startsWith(LLVMGetValueName(callee), "llvm.memcpy.") || LLVMGetNumArgOperands(inst) != 5) continue;
                LLVMValueRef length = LLVMGetOperand(inst, 2), align = LLVMGetOperand(inst, 3), isVolatile = LLVMGetOperand(inst, 4);
                if (!LLVMIsAConstantInt(length) || !LLVMIsAConstantInt(align) || !LLVMIsAConstantInt(isVolatile)) continue;
                unsigned long long bytes = LLVMConstIntGetZExtValue(length);
                if (bytes < 64 || bytes % 4 || bytes / 4 > 0x7fffffffull || LLVMConstIntGetZExtValue(align) < 4 || LLVMConstIntGetZExtValue(isVolatile))
                    continue;
                if (!isPrivate(inst, 0) && !isPrivate(inst, 1) && !disabled("NVAIR_FILL_WORDS")) continue;  // fillAndCopyByWords
                if ((isPrivate(inst, 0) && mayHoldPointers(LLVMGetOperand(inst, 0))) || (isPrivate(inst, 1) && mayHoldPointers(LLVMGetOperand(inst, 1)))) continue;  // in one piece, see there
                copies.push_back(inst);
            }
    }
    if (copies.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef copy : copies) {
        LLVMValueRef dst = LLVMGetOperand(copy, 0), src = LLVMGetOperand(copy, 1);
        LLVMTypeRef dt = LLVMTypeOf(dst), st = LLVMTypeOf(src);
        LLVMValueRef helper = copyHelper(g, LLVMGetPointerAddressSpace(dt), LLVMGetPointerAddressSpace(st));
        LLVMPositionBuilderBefore(b, copy);
        LLVMValueRef args[3] = {dst, src, g.c32((unsigned)(LLVMConstIntGetZExtValue(LLVMGetOperand(copy, 2)) / 4))};
        LLVMBuildCall(b, helper, args, 3, "");
        LLVMInstructionEraseFromParent(copy);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)copies.size();
}

// ---- chains of calls to one large function ---------------------------------------------------------------------------
// The plugin inlines every call, noinline or not. QuartzCore's shader for all cases (fixed_frag_* with fc_generic, "Xgc"), which it
// builds at the start of every renderer, calls a function of about 1,100 blocks (with what that calls) twelve times, each time on the
// last call's result: the compiler service took 3 minutes and 12.6 GB after the first login. Such a chain becomes one call of a helper
// (nvair.chain.*) with the large function in a loop, so that it's inlined once. The trip count is behind the opaque min, or
// the loop would be unrolled. NVAIR_CALL_CHAIN_LOOP. (n67)
enum { kShortestChain = 4, kLargeFunctionBlocks = 64 };
enum { kVoidKind = 0, kStructKind = 10, kOpGetElementPtr = 29 };  // LLVMTypeKind, LLVMOpcode

static size_t blocksWithCallees(LLVMValueRef f, int depth = 0) {
    if (!f || LLVMIsDeclaration(f) || depth > 8) return 0;
    size_t blocks = 0;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb)) {
        blocks++;
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst && blocks < kLargeFunctionBlocks; inst = LLVMGetNextInstruction(inst))
            if (LLVMIsACallInst(inst) && calledFunction(inst) != f) blocks += blocksWithCallees(calledFunction(inst), depth + 1);
        if (blocks >= kLargeFunctionBlocks) break;
    }
    return blocks;
}

// What lies between two calls of a chain ends up before all of them: only instructions no call can change the result of
enum { kConstantSpace = 2 };
static bool sameBeforeCalls(LLVMValueRef inst) {
    if (LLVMIsALoadInst(inst)) return !LLVMGetVolatile(inst) && LLVMGetPointerAddressSpace(LLVMTypeOf(LLVMGetOperand(inst, 0))) == kConstantSpace;
    return LLVMIsAExtractElementInst(inst) || LLVMIsAInsertElementInst(inst) || LLVMIsAShuffleVectorInst(inst) || LLVMIsAGetElementPtrInst(inst) || LLVMIsACastInst(inst) ||
           LLVMIsABinaryOperator(inst) || LLVMIsACmpInst(inst) || LLVMIsASelectInst(inst) || LLVMIsAExtractValueInst(inst);
}
static bool isOnlyUse(LLVMValueRef value, LLVMValueRef user) {
    LLVMUseRef use = LLVMGetFirstUse(value);
    return use && LLVMGetUser(use) == user && !LLVMGetNextUse(use);
}
// The distance in bytes of an address from the pointer its constant indices start at
static LLVMValueRef baseAndDistance(LLVMTargetDataRef layout, LLVMValueRef address, long long &distance) {
    distance = 0;
    while (LLVMIsAGetElementPtrInst(address) || (LLVMIsAConstantExpr(address) && LLVMGetConstOpcode(address) == kOpGetElementPtr)) {
        LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(LLVMGetOperand(address, 0)));
        for (int i = 1, n = LLVMGetNumOperands(address); i < n; i++) {
            LLVMValueRef index = LLVMGetOperand(address, i);
            if (!LLVMIsAConstantInt(index)) return address;  // from here on a base of its own
            const long long at = LLVMConstIntGetSExtValue(index);
            if (i > 1 && LLVMGetTypeKind(type) == kStructKind) distance += (long long)LLVMOffsetOfElement(layout, type, (unsigned)at), type = LLVMStructGetTypeAtIndex(type, (unsigned)at);
            else {
                if (i > 1) type = LLVMGetElementType(type);
                distance += at * (long long)LLVMABISizeOfType(layout, type);
            }
        }
        address = LLVMGetOperand(address, 0);
    }
    return address;
}

struct CallChain {
    std::vector<LLVMValueRef> calls;
    unsigned carried;           // the argument that is the last call's result
    std::vector<int> changing;  // integer arguments that differ from call to call
    std::vector<std::pair<int, long long>> stepping;  // pointers that move on by the same distance (in elements) each time
};

// The calls after `first` in its block that form a chain with it; empty if there are too few, or an argument changes in another way
static CallChain chainFrom(LLVMTargetDataRef layout, LLVMValueRef first) {
    CallChain chain;
    LLVMValueRef callee = calledFunction(first);
    chain.calls.push_back(first);
    chain.carried = ~0u;
    const unsigned arguments = LLVMGetNumArgOperands(first);
    for (LLVMValueRef inst = LLVMGetNextInstruction(first); inst; inst = LLVMGetNextInstruction(inst)) {
        if (LLVMIsACallInst(inst) && calledFunction(inst) == callee) {
            LLVMValueRef last = chain.calls.back();
            unsigned carried = ~0u;
            for (unsigned a = 0; a < arguments; a++) if (LLVMGetOperand(inst, a) == last) carried = a;
            if (carried == ~0u || !isOnlyUse(last, inst) || (chain.carried != ~0u && carried != chain.carried)) break;
            chain.carried = carried;
            chain.calls.push_back(inst);
        } else if (!sameBeforeCalls(inst)) break;
    }
    if (chain.calls.size() < kShortestChain) return CallChain();
    for (unsigned a = 0; a < arguments; a++) {
        if (a == chain.carried) continue;
        bool same = true;
        for (LLVMValueRef call : chain.calls) same &= LLVMGetOperand(call, a) == LLVMGetOperand(first, a);
        if (same) continue;
        LLVMTypeRef type = LLVMTypeOf(LLVMGetOperand(first, a));
        if (LLVMGetTypeKind(type) == LLVMIntegerTypeKind && LLVMGetIntTypeWidth(type) <= 32) { chain.changing.push_back(a); continue; }
        if (LLVMGetTypeKind(type) != kPointerKind) return CallChain();
        long long start, step = 0;
        LLVMValueRef base = baseAndDistance(layout, LLVMGetOperand(first, a), start);
        for (size_t i = 1; i < chain.calls.size(); i++) {
            long long distance;
            if (baseAndDistance(layout, LLVMGetOperand(chain.calls[i], a), distance) != base) return CallChain();
            if (i == 1) step = distance - start;
            if (distance != start + (long long)i * step) return CallChain();
        }
        const long long size = (long long)LLVMABISizeOfType(layout, LLVMGetElementType(type));
        if (!size || step % size) return CallChain();
        chain.stepping.push_back({(int)a, step / size});
    }
    return chain;
}

static void rollChain(Gen &g, LLVMBuilderRef b, const CallChain &chain, unsigned serial) {
    LLVMValueRef first = chain.calls.front(), last = chain.calls.back(), callee = calledFunction(first);
    const unsigned arguments = LLVMGetNumArgOperands(first), count = (unsigned)chain.calls.size();
    // the helper's parameters: the first call's arguments, then the changing ones of the calls after it
    std::vector<LLVMValueRef> values;
    for (unsigned a = 0; a < arguments; a++) values.push_back(LLVMGetOperand(first, a));
    for (int a : chain.changing) for (unsigned i = 1; i < count; i++) values.push_back(LLVMGetOperand(chain.calls[i], a));
    std::vector<LLVMTypeRef> types;
    for (LLVMValueRef v : values) types.push_back(LLVMTypeOf(v));
    char name[64];
    snprintf(name, sizeof name, "nvair.chain.%u", serial);
    LLVMValueRef helper = LLVMAddFunction(g.module, name, LLVMFunctionType(LLVMTypeOf(first), types.data(), (unsigned)types.size(), 0));
    markInline(g.context, helper);
    LLVMBasicBlockRef entry = LLVMAppendBasicBlockInContext(g.context, helper, ""), loop = LLVMAppendBasicBlockInContext(g.context, helper, ""),
                      done = LLVMAppendBasicBlockInContext(g.context, helper, "");
    LLVMPositionBuilderAtEnd(b, entry);
    LLVMValueRef rounds = g.opaqueMin(b, g.c32(count), g.c32(~0u));
    LLVMBuildBr(b, loop);
    LLVMPositionBuilderAtEnd(b, loop);
    LLVMValueRef round = LLVMBuildPhi(b, g.i32, ""), carried = LLVMBuildPhi(b, LLVMTypeOf(first), "");
    std::vector<LLVMValueRef> args;
    for (unsigned a = 0; a < arguments; a++) args.push_back(a == chain.carried ? carried : LLVMGetParam(helper, a));
    unsigned next = arguments;
    for (int a : chain.changing) {
        LLVMValueRef value = LLVMBuildZExt(b, args[a], g.i32, "");
        for (unsigned i = 1; i < count; i++)
            value = LLVMBuildSelect(b, LLVMBuildICmp(b, LLVMIntEQ, round, g.c32(i), ""), LLVMBuildZExt(b, LLVMGetParam(helper, next++), g.i32, ""), value, "");
        args[a] = LLVMBuildTrunc(b, value, LLVMTypeOf(args[a]), "");
    }
    for (auto [a, step] : chain.stepping) {
        LLVMValueRef elements = LLVMBuildMul(b, round, g.c32((unsigned)step), "");
        args[a] = LLVMBuildGEP(b, args[a], &elements, 1, "");
    }
    LLVMValueRef call = LLVMBuildCall(b, callee, args.data(), arguments, "");
    LLVMSetInstructionCallConv(call, LLVMGetInstructionCallConv(first));
    LLVMValueRef following = LLVMBuildAdd(b, round, g.c32(1), ""), zero = g.c32(0), start = LLVMGetParam(helper, chain.carried);
    LLVMAddIncoming(round, &zero, &entry, 1);
    LLVMAddIncoming(round, &following, &loop, 1);
    LLVMAddIncoming(carried, &start, &entry, 1);
    LLVMAddIncoming(carried, &call, &loop, 1);
    LLVMBuildCondBr(b, LLVMBuildICmp(b, LLVMIntULT, following, rounds, ""), loop, done);
    LLVMPositionBuilderAtEnd(b, done);
    LLVMBuildRet(b, call);

    LLVMPositionBuilderBefore(b, last);  // what the calls are given is computed by then
    LLVMReplaceAllUsesWith(last, LLVMBuildCall(b, helper, values.data(), (unsigned)values.size(), ""));
    for (size_t i = count; i-- > 0;) LLVMInstructionEraseFromParent(chain.calls[i]);
}

static unsigned rollCallChains(LLVMModuleRef module, Gen &g) {
    LLVMTargetDataRef layout = LLVMCreateTargetData(LLVMGetDataLayoutStr(module));
    std::vector<CallChain> chains;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (LLVMIsDeclaration(f) || startsWith(LLVMGetValueName(f), "nvair.")) continue;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (!LLVMIsACallInst(inst)) continue;
                LLVMValueRef callee = calledFunction(inst);
                if (!callee || callee == f || LLVMIsDeclaration(callee) || LLVMGetLinkage(callee) != LLVMInternalLinkage ||
                    LLVMGetTypeKind(LLVMTypeOf(inst)) == kVoidKind || blocksWithCallees(callee) < kLargeFunctionBlocks) continue;
                CallChain chain = chainFrom(layout, inst);
                if (chain.calls.empty()) continue;
                inst = chain.calls.back();
                chains.push_back(chain);
            }
    }
    LLVMDisposeTargetData(layout);
    if (chains.empty()) return 0;
    static unsigned serial;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (const CallChain &chain : chains) rollChain(g, b, chain, serial++);
    LLVMDisposeBuilder(b);
    return (unsigned)chains.size();
}

// ---- half vectors spelled as bitcasts in constants ------------------------------------------------------------------
// A constant half2x2 array arrives with each column as a bitcast constant expression, which crashes the plugin's
// constant lowering: such bitcasts in global initializers become plain half vectors. NVAIR_HALF_CONSTANT_FIX. (n13)
enum { kOpBitCast = 41 };  // LLVM-C's LLVMBitCast
static double halfBitsToDouble(unsigned h) {
    int sign = (h >> 15) & 1, exponent = (h >> 10) & 31;
    unsigned mantissa = h & 1023;
    double v;
    if (exponent == 0) v = std::ldexp((double)mantissa, -24);
    else if (exponent == 31) v = mantissa ? NAN : INFINITY;
    else v = std::ldexp((double)(mantissa | 1024), exponent - 25);
    return sign ? -v : v;
}
// The bits of a constant integer or vector of integers, low element first; false if it isn't one.
static bool constantBits(LLVMValueRef c, std::vector<uint8_t> &bytes) {
    LLVMTypeRef t = LLVMTypeOf(c);
    auto addInt = [&](LLVMValueRef v) {
        if (!LLVMIsAConstantInt(v)) return false;
        unsigned width = LLVMGetIntTypeWidth(LLVMTypeOf(v));
        if (width % 8 || width > 64) return false;
        unsigned long long x = LLVMConstIntGetZExtValue(v);
        for (unsigned k = 0; k < width / 8; k++) bytes.push_back((uint8_t)(x >> (8 * k)));
        return true;
    };
    if (LLVMGetTypeKind(t) == LLVMIntegerTypeKind) return addInt(c);
    if (LLVMGetTypeKind(t) != LLVMVectorTypeKind) return false;
    unsigned n = LLVMGetVectorSize(t);
    for (unsigned i = 0; i < n; i++) {
        LLVMValueRef e = LLVMIsAConstantDataVector(c) ? LLVMGetElementAsConstant(c, i) : LLVMIsAConstantVector(c) ? LLVMGetOperand(c, i) : nullptr;
        if (!e || !addInt(e)) return false;
    }
    return true;
}
static LLVMValueRef foldHalfBitcasts(Gen &g, LLVMValueRef c, bool &changed, int depth = 0) {
    if (!c || depth > 16) return c;
    LLVMTypeRef t = LLVMTypeOf(c);
    if (LLVMIsAConstantExpr(c) && LLVMGetConstOpcode(c) == kOpBitCast && LLVMGetTypeKind(t) == LLVMVectorTypeKind &&
        LLVMGetElementType(t) == LLVMHalfTypeInContext(g.context)) {
        std::vector<uint8_t> bytes;
        unsigned n = LLVMGetVectorSize(t);
        if (!constantBits(LLVMGetOperand(c, 0), bytes) || bytes.size() != 2 * n) return c;
        std::vector<LLVMValueRef> halves;
        for (unsigned i = 0; i < n; i++)
            halves.push_back(LLVMConstReal(LLVMHalfTypeInContext(g.context), halfBitsToDouble(bytes[2 * i] | bytes[2 * i + 1] << 8)));
        changed = true;
        return LLVMConstVector(halves.data(), n);
    }
    bool isStruct = LLVMIsAConstantStruct(c), isArray = LLVMIsAConstantArray(c), isVector = LLVMIsAConstantVector(c);
    if (!isStruct && !isArray && !isVector) return c;
    unsigned n = (unsigned)LLVMGetNumOperands(c);
    std::vector<LLVMValueRef> elements(n);
    bool inner = false;
    for (unsigned i = 0; i < n; i++) elements[i] = foldHalfBitcasts(g, LLVMGetOperand(c, i), inner, depth + 1);
    if (!inner) return c;
    changed = true;
    if (isArray) return LLVMConstArray(LLVMGetElementType(t), elements.data(), n);
    if (isVector) return LLVMConstVector(elements.data(), n);
    return LLVMGetStructName(t) ? LLVMConstNamedStruct(t, elements.data(), n)
                                : LLVMConstStructInContext(g.context, elements.data(), n, LLVMIsPackedStruct(t));
}
static unsigned foldHalfVectorBitcasts(LLVMModuleRef module, Gen &g) {
    unsigned fixed = 0;
    for (LLVMValueRef v = LLVMGetFirstGlobal(module); v; v = LLVMGetNextGlobal(v)) {
        LLVMValueRef init = LLVMIsDeclaration(v) ? nullptr : LLVMGetInitializer(v);
        if (!init) continue;
        bool changed = false;
        LLVMValueRef folded = foldHalfBitcasts(g, init, changed);
        if (changed) LLVMSetInitializer(v, folded), fixed++;
    }
    return fixed;
}

static void logBareIntrinsics(LLVMModuleRef module) {
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (strncmp(name, "air.", 4) || !LLVMIsDeclaration(f) || !LLVMGetFirstUse(f)) continue;
        if (!strncmp(name, "air.simd_shuffle", 16) || !strncmp(name, "air.simd_broadcast", 18)) continue;  // selected by name
        fprintf(stderr, "[nvair] no body for %s\n", name);
    }
}

// ---- functions there is no code for -----------------------------------------------------------------------------------
// A texture function that is still called after the last passes crashes the plugin, and with it the compiler service, which
// macOS then starts again only after 10 seconds: each such shader kept an app waiting for 20 (atomics on 3D, 1D and array
// textures and texture buffers, which Godot's global illumination uses; reads of a multisampled array). The calls are taken
// out there, and hookedBuildRequest gives the function's name as the reason instead of the result. Not earlier: in code that
// is never reached the passes remove them, and the shader is fine. Only texture functions: 64-bit atomics without code don't
// crash the plugin, they do nothing, and a shader may never get to them. NVAIR_REFUSE_MISSING. (n90)
static bool canRefuse;  // hookedBuildRequest is in place
static thread_local std::string missingFunction;
static thread_local unsigned lateRuns;  // of the pass managers that run on the plugin's own form of the shader: two for each
static void takeOutMissingFunctions(LLVMModuleRef module) {
    if (!canRefuse || !LLVMGetNamedMetadataNumOperands(module, "nvvm.entry") || ++lateRuns < 2 || disabled("NVAIR_REFUSE_MISSING")) return;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (!startsWith(name, "air.") || !strstr(name, "_texture_") || !LLVMIsDeclaration(f)) continue;
        for (LLVMValueRef call : callsTo(f)) {
            if (missingFunction.empty()) missingFunction = name;
            if (LLVMGetTypeKind(LLVMTypeOf(call)) != 0 /* LLVMVoidTypeKind */) LLVMReplaceAllUsesWith(call, LLVMGetUndef(LLVMTypeOf(call)));
            LLVMInstructionEraseFromParent(call);
        }
    }
}

// ---- small private arrays in fragment functions ----------------------------------------------------------------------
// The back end keeps a private array with a variable index in scratch memory, where a helper thread can find another thread's
// old value instead of what it stored (values the back end saves there itself, at fixed places, were right): at a
// triangle's edge a derivative, a texture sample's mip level or a shuffle of such a value came out wrong. Where a
// fragment function has one of these, a small array (of vectors or structs, in a struct, a matrix, of arrays) becomes
// one variable for each value in it: a load picks among those its index can mean, a store changes the one it is for.
// Measured to kMostPicks, a shader with a small array then takes 0.07 to 0.72 of its time; 64 float4 are more than the registers
// hold, and slower than the array from about 600 picks. NVAIR_HELPER_ARRAYS_FIX. (n73)
enum { kMostValues = 64, kMostPerAccess = 16, kSmallArray = 256 /* bytes */, kMostPicks = 2048, kMostPicksLarge = 512 };
static bool readsNeighbors(LLVMValueRef function) {
    const char *name = LLVMGetValueName(function);
    for (const char *kind : {"air.dfdx", "air.dfdy", "air.fwidth", "air.sample_", "air.calculate_", "air.quad_", "air.simd_"})
        if (startsWith(name, kind)) return true;
    return false;
}
// An access is at a place in the array: start + each variable index times its stride. An index can go past its own row or member, when a shader walks the
// array as one flat list (&m[0][0])[i], which the compiler makes m[0][i]: unless its range is known, the access can mean any value at such a place. (n129)
struct ArrayValue { unsigned at; LLVMTypeRef type; LLVMValueRef variable; };  // a scalar or vector somewhere in the array
struct ArrayIndex { LLVMValueRef gep; unsigned operand, stride, length; };  // looked up when it's needed: it can be a load of the same array, replaced by then
struct ArrayAccess { LLVMValueRef inst; long long start; std::vector<ArrayIndex> path; };
struct ArrayUses { std::vector<ArrayAccess> accesses; std::vector<LLVMValueRef> clears, dead; bool variable = false; };
struct ArrayPart { int value, lane; };  // lane: -1 for the whole value; value: -1 if nothing is there
struct ArrayPick { long long at; std::vector<ArrayPart> parts; };  // one for all of it, or one for each lane of a vector

struct IndexRange { long long low, high; };
enum { kOpAdd = 8, kOpSub = 10, kOpMul = 12, kOpAnd = 23, kOpXor = 25, kOpSelect = 46 };  // LLVM-C's
// The values an integer can have, signed
static IndexRange rangeOf(LLVMValueRef v, int depth = 0) {
    const unsigned width = LLVMGetIntTypeWidth(LLVMTypeOf(v));
    if (width > 64) return {LLONG_MIN, LLONG_MAX};
    const IndexRange any = {LLONG_MIN >> (64 - width), LLONG_MAX >> (64 - width)};
    if (LLVMIsAConstantInt(v)) return {LLVMConstIntGetSExtValue(v), LLVMConstIntGetSExtValue(v)};
    if (!LLVMIsAInstruction(v) || depth > 4) return any;
    auto fits = [&](__int128 low, __int128 high) { return low >= any.low && high <= any.high ? IndexRange{(long long)low, (long long)high} : any; };
    auto of = [&](unsigned n) { return rangeOf(LLVMGetOperand(v, n), depth + 1); };
    if (LLVMIsACallInst(v)) {
        const char *name = LLVMGetValueName(LLVMGetCalledValue(v));
        const bool least = startsWith(name, "air.min."), most = startsWith(name, "air.max."), clamp = startsWith(name, "air.clamp.");
        if (!least && !most && !clamp) return any;
        IndexRange x = of(0), y = of(1);
        if (strstr(name, ".u.")) {  // the same as signed if none is negative; the lower one of two is at most the one that isn't
            if (clamp) { const IndexRange z = of(2); return z.low >= 0 ? IndexRange{0, z.high} : any; }
            if (least && (x.low >= 0 || y.low >= 0)) return {0, x.low < 0 ? y.high : y.low < 0 ? x.high : std::min(x.high, y.high)};
            if (x.low < 0 || y.low < 0) return any;
        }
        if (most || clamp) x = {std::max(x.low, y.low), std::max(x.high, y.high)};
        if (clamp) y = of(2);
        return most ? x : IndexRange{std::min(x.low, y.low), std::min(x.high, y.high)};
    }
    if (LLVMIsAPHINode(v)) {
        const unsigned count = LLVMCountIncoming(v);
        for (unsigned n = 0; count == 2 && width >= 32 && n < 2; n++) {  // a loop's counter: it goes on from the last block with next = v + step, if next (or v) passes a test against a constant
            LLVMValueRef next = LLVMGetIncomingValue(v, n), end = LLVMGetBasicBlockTerminator(LLVMGetIncomingBlock(v, n));
            if (!LLVMIsAInstruction(next) || LLVMGetInstructionOpcode(next) != kOpAdd || LLVMGetOperand(next, 0) != v || !LLVMIsAConstantInt(LLVMGetOperand(next, 1))) continue;
            if (!end || LLVMGetInstructionOpcode(end) != kOpBr || !LLVMIsConditional(end) || LLVMGetSuccessor(end, 0) == LLVMGetSuccessor(end, 1)) return any;
            LLVMValueRef test = LLVMGetCondition(end);
            if (!LLVMIsAICmpInst(test) || !LLVMIsAConstantInt(LLVMGetOperand(test, 1)) || (LLVMGetOperand(test, 0) != next && LLVMGetOperand(test, 0) != v)) return any;
            const bool onTrue = LLVMGetSuccessor(end, 0) == LLVMGetInstructionParent(v);
            const long long step = LLVMConstIntGetSExtValue(LLVMGetOperand(next, 1)), limit = LLVMConstIntGetSExtValue(LLVMGetOperand(test, 1));
            const long long late = LLVMGetOperand(test, 0) == v ? step : 0;  // v passed the test, next is a step further
            const IndexRange start = rangeOf(LLVMGetIncomingValue(v, 1 - n), depth + 1);
            if (llabs(step) > 1 << 20 || llabs(limit) > 1 << 20 || llabs(start.low) > 1 << 20 || llabs(start.high) > 1 << 20) return any;
            int p = LLVMGetICmpPredicate(test);
            if (!onTrue) p = p == LLVMIntEQ ? LLVMIntNE : p == LLVMIntNE ? LLVMIntEQ : p == LLVMIntUGT ? LLVMIntULE : p == LLVMIntUGE ? LLVMIntULT : p == LLVMIntULT ? LLVMIntUGE :
                             p == LLVMIntULE ? LLVMIntUGT : p == LLVMIntSGT ? LLVMIntSLE : p == LLVMIntSGE ? LLVMIntSLT : p == LLVMIntSLT ? LLVMIntSGE : LLVMIntSGT;
            if (step > 0) {
                if (p == LLVMIntNE && step == 1 && start.high + (late ? 0 : 1) <= limit) return fits(start.low, late ? limit : limit - 1);
                const bool isUnsigned = p == LLVMIntULT || p == LLVMIntULE;
                if ((p == LLVMIntSLT || p == LLVMIntSLE || isUnsigned) && !(isUnsigned && (limit < 0 || start.low < 0)))
                    return fits(start.low, std::max(start.high, limit - (p == LLVMIntSLT || p == LLVMIntULT) + late));
            } else if (step < 0) {
                if (p == LLVMIntNE && step == -1 && start.low - (late ? 0 : 1) >= limit) return fits(late ? limit : limit + 1, start.high);
                if (p == LLVMIntSGT || p == LLVMIntSGE) return fits(std::min(start.low, limit + (p == LLVMIntSGT) + late), start.high);
            }
            return any;
        }
        IndexRange all = {LLONG_MAX, LLONG_MIN};
        for (unsigned n = 0; n < count && n < 4; n++) {
            const IndexRange one = rangeOf(LLVMGetIncomingValue(v, n), depth + 1);
            all = {std::min(all.low, one.low), std::max(all.high, one.high)};
        }
        return count <= 4 ? all : any;
    }
    const int op = LLVMGetInstructionOpcode(v);
    if (op == kOpSelect) {
        IndexRange x = of(1);
        const IndexRange y = of(2);
        LLVMValueRef test = LLVMGetOperand(v, 0);
        if (LLVMIsAICmpInst(test) && LLVMGetOperand(test, 0) == LLVMGetOperand(v, 1) && LLVMGetICmpPredicate(test) == LLVMIntULT) {  // x < limit ? x : y
            const IndexRange limit = rangeOf(LLVMGetOperand(test, 1), depth + 1);
            if (limit.low > 0) x = {std::max(x.low, 0LL), std::min(x.high, limit.high - 1)};
        }
        return {std::min(x.low, y.low), std::max(x.high, y.high)};
    }
    if (op != LLVMTrunc && op != LLVMZExt && op != LLVMSExt && !(op >= kOpAdd && op <= kOpXor)) return any;
    const IndexRange x = of(0), y = op >= LLVMTrunc ? x : of(1);
    const long long by = y.low == y.high ? y.low : 0;  // a constant, or 0
    switch (op) {
        case LLVMTrunc: return fits(x.low, x.high);
        case LLVMSExt: return x;
        case LLVMZExt: return x.low >= 0 ? x : fits(0, ((__int128)1 << LLVMGetIntTypeWidth(LLVMTypeOf(LLVMGetOperand(v, 0)))) - 1);
        case kOpAdd: return fits((__int128)x.low + y.low, (__int128)x.high + y.high);
        case kOpSub: return fits((__int128)x.low - y.high, (__int128)x.high - y.low);
        case kOpMul: return by > 0 ? fits((__int128)x.low * by, (__int128)x.high * by) : any;
        case LLVMShl: return by > 0 && by < 32 ? fits((__int128)x.low * (1LL << by), (__int128)x.high * (1LL << by)) : any;
        case LLVMUDiv: case LLVMSDiv: return by > 0 && x.low >= 0 ? IndexRange{x.low / by, x.high / by} : any;
        case LLVMURem: return by > 0 ? IndexRange{0, x.low >= 0 ? std::min(x.high, by - 1) : by - 1} : any;
        case LLVMSRem: return by > 0 ? IndexRange{x.low >= 0 ? 0 : 1 - by, std::min(std::max(x.high, 0LL), by - 1)} : any;
        case LLVMLShr: return by > 0 && by < width ? x.low >= 0 ? IndexRange{x.low >> by, x.high >> by} : IndexRange{0, (long long)(~0ull >> (64 - width) >> by)} : any;
        case LLVMAShr: return by > 0 && by < width ? IndexRange{x.low >> by, x.high >> by} : any;
        case kOpAnd: return x.low >= 0 || y.low >= 0 ? IndexRange{0, x.low < 0 ? y.high : y.low < 0 ? x.high : std::min(x.high, y.high)} : any;
        default: return any;
    }
}

// A type's size and alignment in bytes; 0 if it holds something else than numbers
static unsigned bytesOfType(LLVMTypeRef type, unsigned &align) {
    int kind = LLVMGetTypeKind(type);
    align = 1;
    if (kind == LLVMArrayTypeKind) return LLVMGetArrayLength(type) * bytesOfType(LLVMGetElementType(type), align);
    if (kind == LLVMStructTypeKind) {
        unsigned size = 0, own;
        if (LLVMIsPackedStruct(type)) return 0;
        for (unsigned n = 0; n < LLVMCountStructElementTypes(type); n++) {
            const unsigned bytes = bytesOfType(LLVMStructGetTypeAtIndex(type, n), own);
            if (!bytes) return 0;
            size = (size + own - 1) / own * own + bytes, align = std::max(align, own);
        }
        return (size + align - 1) / align * align;
    }
    const unsigned lanes = kind == LLVMVectorTypeKind ? LLVMGetVectorSize(type) : 1;
    LLVMTypeRef scalar = kind == LLVMVectorTypeKind ? LLVMGetElementType(type) : type;
    kind = LLVMGetTypeKind(scalar);
    const unsigned size = kind == LLVMFloatTypeKind || isInt(scalar, 32) ? 4 : kind == LLVMHalfTypeKind || isInt(scalar, 16) ? 2 : isInt(scalar, 8) ? 1 : isInt(scalar, 64) ? 8 : 0;
    if (!size || lanes > 4) return 0;
    return align = size * (lanes == 3 ? 4 : lanes);
}
// Where a struct's member n is
static unsigned memberAt(LLVMTypeRef type, unsigned n) {
    unsigned at = 0, align;
    for (unsigned k = 0;; k++) {
        const unsigned bytes = bytesOfType(LLVMStructGetTypeAtIndex(type, k), align);
        at = (at + align - 1) / align * align;
        if (k == n) return at;
        at += bytes;
    }
}
// Adds the type's values; false if there are too many. bytesOfType is known not to be 0
static bool arrayValues(LLVMTypeRef type, unsigned at, std::vector<ArrayValue> &values) {
    const int kind = LLVMGetTypeKind(type);
    if (kind != LLVMStructTypeKind && kind != LLVMArrayTypeKind) {
        values.push_back({at, type, nullptr});
        return values.size() <= kMostValues;
    }
    const unsigned count = kind == LLVMArrayTypeKind ? LLVMGetArrayLength(type) : LLVMCountStructElementTypes(type);
    unsigned align;
    for (unsigned n = 0; n < count; n++)
        if (kind == LLVMArrayTypeKind ? !arrayValues(LLVMGetElementType(type), at + n * bytesOfType(LLVMGetElementType(type), align), values)
                                      : !arrayValues(LLVMStructGetTypeAtIndex(type, n), at + memberAt(type, n), values)) return false;
    return true;
}
// Every use of a pointer into the array; false if one is something else than an access to one value, its lifetime or clearing it all
static bool arrayUses(LLVMValueRef pointer, long long start, const std::vector<ArrayIndex> &path, unsigned bytes, ArrayUses &uses) {
    for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (LLVMIsAGetElementPtrInst(user)) {
            LLVMValueRef first = LLVMGetOperand(user, 1);
            if (LLVMGetOperand(user, 0) != pointer || !LLVMIsAConstantInt(first) || LLVMConstIntGetZExtValue(first)) return false;
            std::vector<ArrayIndex> longer = path;
            long long at = start;
            LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(pointer));
            for (int n = 2; n < LLVMGetNumOperands(user); n++) {
                LLVMValueRef index = LLVMGetOperand(user, n);
                const bool isConstant = LLVMIsAConstantInt(index);
                const int kind = LLVMGetTypeKind(type);
                if (LLVMGetTypeKind(LLVMTypeOf(index)) != LLVMIntegerTypeKind || (!isConstant && kind != LLVMArrayTypeKind)) return false;
                if (kind == LLVMStructTypeKind) {
                    const unsigned member = (unsigned)LLVMConstIntGetZExtValue(index);
                    at += memberAt(type, member), type = LLVMStructGetTypeAtIndex(type, member);
                    continue;
                }
                const unsigned length = kind == LLVMArrayTypeKind ? LLVMGetArrayLength(type) : 0;
                unsigned align;
                type = LLVMGetElementType(type);
                const unsigned stride = bytesOfType(type, align);
                if (isConstant) at += LLVMConstIntGetSExtValue(index) * stride;
                else longer.push_back({user, (unsigned)n, stride, length}), uses.variable = true;
            }
            if (!arrayUses(user, at, longer, bytes, uses)) return false;
            uses.dead.push_back(user);
        } else if (LLVMIsALoadInst(user) || (LLVMIsAStoreInst(user) && LLVMGetOperand(user, 1) == pointer && LLVMGetOperand(user, 0) != pointer)) {
            if (LLVMGetVolatile(user)) return false;
            uses.accesses.push_back({user, start, path});
        } else if (LLVMIsABitCastInst(user)) {
            for (LLVMUseRef v = LLVMGetFirstUse(user); v; v = LLVMGetNextUse(v)) {
                LLVMValueRef call = LLVMIsACallInst(LLVMGetUser(v));
                const char *name = call ? LLVMGetValueName(LLVMGetCalledValue(call)) : "";
                if (startsWith(name, "llvm.memset.")) {
                    LLVMValueRef value = LLVMGetOperand(call, 1), size = LLVMGetOperand(call, 2);
                    if (start || !path.empty() || !LLVMIsAConstantInt(value) || LLVMConstIntGetZExtValue(value) || !LLVMIsAConstantInt(size) || LLVMConstIntGetZExtValue(size) != bytes) return false;
                    uses.clears.push_back(call);
                } else if (!startsWith(name, "llvm.lifetime.")) {
                    return false;
                }
                uses.dead.push_back(call);
            }
            uses.dead.push_back(user);
        } else {
            return false;
        }
    }
    return true;
}
// The values an access can mean; false if its own rows have too many, or if bytes can be at part of a larger number. Other types may not look at numbers of
// another size, so a walk doesn't mean those
static bool meantValues(const ArrayAccess &a, const std::vector<ArrayValue> &values, unsigned bytes, std::vector<ArrayPick> &meant) {
    LLVMTypeRef type = LLVMTypeOf(LLVMIsALoadInst(a.inst) ? a.inst : LLVMGetOperand(a.inst, 0));
    const int kind = LLVMGetTypeKind(type);
    if (kind == LLVMStructTypeKind || kind == LLVMArrayTypeKind) return false;
    unsigned align, step = 0;  // step: of the indices whose range isn't known
    const unsigned size = bytesOfType(type, align), lanes = kind == LLVMVectorTypeKind ? LLVMGetVectorSize(type) : 1;
    std::set<long long> starts = {a.start};
    size_t own = 1;
    if (!size) return false;
    for (const ArrayIndex &index : a.path) {
        own *= index.length;
        const IndexRange range = rangeOf(LLVMGetOperand(index.gep, index.operand));
        if (range.low < -kMostValues || range.high > kMostValues || starts.size() * (range.high - range.low + 1) > 4 * kMostValues) { step = std::gcd(step, index.stride); continue; }
        std::set<long long> all;
        for (long long at : starts) for (long long n = range.low; n <= range.high; n++) all.insert(at + n * index.stride);
        starts.swap(all);
    }
    std::set<long long> places;
    for (long long at : starts) {
        if (!step) places.insert(at);
        else for (long long place = (at % step + step) % step; place < bytes; place += step) places.insert(place);
    }
    bool partOfOne = false;
    auto partAt = [&](long long at, unsigned bytes, unsigned theLanes) {  // a value, or a lane of one
        for (unsigned n = 0; n < values.size(); n++) {
            const ArrayValue &v = values[n];
            const unsigned all = bytesOfType(v.type, align), theirs = LLVMGetTypeKind(v.type) == LLVMVectorTypeKind ? LLVMGetVectorSize(v.type) : 1;
            const unsigned lane = all / (theirs == 3 ? 4 : theirs), inside = (unsigned)(at - v.at);
            if (at < v.at || at >= v.at + all) continue;
            if (!inside && bytes == all && theLanes == theirs) return ArrayPart{(int)n, -1};
            if (bytes == lane && theLanes == 1 && !(inside % lane) && inside / lane < theirs) return ArrayPart{(int)n, (int)(inside / lane)};
            partOfOne |= bytes < lane;
        }
        return ArrayPart{-1, -1};
    };
    for (long long at : places) {
        ArrayPick pick = {at, {partAt(at, size, lanes)}};
        if (pick.parts[0].value < 0 && lanes > 1) {
            const unsigned lane = size / (lanes == 3 ? 4 : lanes);
            pick.parts.clear();
            for (unsigned n = 0; n < lanes; n++) pick.parts.push_back(partAt(at + n * lane, lane, 1));
        }
        for (const ArrayPart &part : pick.parts)
            if (part.value >= 0) { meant.push_back(pick); break; }
    }
    if (partOfOne && size / (lanes == 3 ? 4 : lanes) == 1) return false;
    return !meant.empty() && own <= kMostPerAccess;
}
static void replaceAccess(LLVMBuilderRef b, Gen &g, const ArrayAccess &a, const std::vector<ArrayValue> &values, const std::vector<ArrayPick> &meant) {
    LLVMPositionBuilderBefore(b, a.inst);
    unsigned unit = 0;
    for (const ArrayIndex &index : a.path) unit = std::gcd(unit, index.stride);
    LLVMValueRef place = nullptr;  // from start on, in units
    for (const ArrayIndex &index : a.path) {
        LLVMValueRef i = LLVMGetOperand(index.gep, index.operand);
        const unsigned width = LLVMGetIntTypeWidth(LLVMTypeOf(i));
        i = width > 32 ? LLVMBuildTrunc(b, i, g.i32, "") : width < 32 ? LLVMBuildSExt(b, i, g.i32, "") : i;
        if (index.stride != unit) i = LLVMBuildMul(b, i, g.c32(index.stride / unit), "");
        place = place ? LLVMBuildAdd(b, place, i, "") : i;
    }
    auto isIt = [&](const ArrayPick &pick) { return LLVMBuildICmp(b, LLVMIntEQ, place, g.c32((unsigned)((pick.at - a.start) / (long long)unit)), ""); };
    auto as = [&](LLVMValueRef value, LLVMTypeRef type) { return LLVMTypeOf(value) == type ? value : LLVMBuildBitCast(b, value, type, ""); };
    LLVMTypeRef type = LLVMTypeOf(LLVMIsALoadInst(a.inst) ? a.inst : LLVMGetOperand(a.inst, 0));
    if (LLVMIsALoadInst(a.inst)) {
        LLVMValueRef value = nullptr;
        for (const ArrayPick &pick : meant) {
            LLVMValueRef other = LLVMGetUndef(type);
            for (unsigned n = 0; n < pick.parts.size(); n++) {
                const ArrayPart &part = pick.parts[n];
                if (part.value < 0) continue;
                LLVMValueRef one = LLVMBuildLoad(b, values[part.value].variable, "");
                if (part.lane >= 0) one = LLVMBuildExtractElement(b, one, g.c32((unsigned)part.lane), "");
                other = pick.parts.size() == 1 ? as(one, type) : LLVMBuildInsertElement(b, other, as(one, LLVMGetElementType(type)), g.c32(n), "");
            }
            value = value ? LLVMBuildSelect(b, isIt(pick), other, value, "") : other;
        }
        LLVMReplaceAllUsesWith(a.inst, value);
    } else {
        for (const ArrayPick &pick : meant) {
            LLVMValueRef it = place ? isIt(pick) : nullptr;
            for (unsigned n = 0; n < pick.parts.size(); n++) {
                const ArrayPart &part = pick.parts[n];
                if (part.value < 0) continue;
                const ArrayValue &v = values[part.value];
                LLVMValueRef old = LLVMBuildLoad(b, v.variable, ""), value = LLVMGetOperand(a.inst, 0);
                if (pick.parts.size() > 1) value = LLVMBuildExtractElement(b, value, g.c32(n), "");
                value = part.lane < 0 ? as(value, v.type) : LLVMBuildInsertElement(b, old, as(value, LLVMGetElementType(v.type)), g.c32((unsigned)part.lane), "");
                LLVMBuildStore(b, it ? LLVMBuildSelect(b, it, value, old, "") : value, v.variable);
            }
        }
    }
    LLVMInstructionEraseFromParent(a.inst);
}
// Whether something read from the array gets to where neighbors are read. Else it stays in memory, which can be faster. In doubt it does.
static bool reachesNeighbors(LLVMValueRef f, const ArrayUses &uses) {
    std::vector<LLVMValueRef> work;
    std::set<LLVMValueRef> seen;
    auto add = [&](LLVMValueRef v) { if (seen.insert(v).second) work.push_back(v); };
    std::function<bool(LLVMValueRef)> addLoads = [&](LLVMValueRef pointer) {  // of a private variable
        for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            if (LLVMIsALoadInst(user)) add(user);
            else if (LLVMIsAGetElementPtrInst(user) || LLVMIsABitCastInst(user)) { if (!addLoads(user)) return false; }
            else if (LLVMIsACallInst(user)) { if (startsWith(LLVMGetValueName(LLVMGetCalledValue(user)), "llvm.memcpy.")) return false; }
            else if (!LLVMIsAStoreInst(user)) return false;
        }
        return true;
    };
    bool branched = false;
    for (const ArrayAccess &a : uses.accesses) if (LLVMIsALoadInst(a.inst)) add(a.inst);
    while (!work.empty()) {
        LLVMValueRef v = work.back();
        work.pop_back();
        for (LLVMUseRef u = LLVMGetFirstUse(v); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            if (LLVMValueRef call = LLVMIsACallInst(user)) {
                LLVMValueRef callee = LLVMGetCalledValue(call);
                bool known = LLVMIsAFunction(callee) && (LLVMIsDeclaration(callee) || startsWith(LLVMGetValueName(callee), "air."));
                if (!known || readsNeighbors(callee)) return true;
            } else if (LLVMIsAStoreInst(user)) {
                LLVMValueRef to = LLVMGetOperand(user, 1);
                while (LLVMIsAGetElementPtrInst(to) || LLVMIsABitCastInst(to)) to = LLVMGetOperand(to, 0);
                if (LLVMIsAAllocaInst(to) ? !addLoads(to) : !LLVMGetPointerAddressSpace(LLVMTypeOf(to))) return true;
            } else if ((LLVMGetInstructionOpcode(user) == 2 || LLVMGetInstructionOpcode(user) == 3) && !branched) {  // br, switch: which way a thread goes decides about any phi or variable
                branched = true;
                for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
                    for (LLVMValueRef i = LLVMGetFirstInstruction(bb); i; i = LLVMGetNextInstruction(i))
                        if (LLVMIsAPHINode(i)) add(i);
                        else if (LLVMIsAAllocaInst(i) && !addLoads(i)) return true;
            }
            add(user);
        }
    }
    return false;
}
static unsigned keepArraysInRegisters(LLVMModuleRef module, Gen &g) {
    if (!LLVMGetNamedMetadataNumOperands(module, "air.fragment")) return 0;
    unsigned kept = 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (LLVMIsDeclaration(f)) continue;
        std::vector<LLVMValueRef> arrays;
        for (LLVMValueRef a = LLVMGetFirstInstruction(LLVMGetEntryBasicBlock(f)); a; a = LLVMGetNextInstruction(a))
            if (LLVMIsAAllocaInst(a)) arrays.push_back(a);
        for (LLVMValueRef array : arrays) {
            LLVMTypeRef type = LLVMGetAllocatedType(array);
            int kind = LLVMGetTypeKind(type);
            std::vector<ArrayValue> values;
            ArrayUses uses;
            unsigned align, bytes = kind == LLVMArrayTypeKind || kind == LLVMStructTypeKind ? bytesOfType(type, align) : 0;
            if (!bytes || !arrayValues(type, 0, values) || !arrayUses(array, 0, {}, bytes, uses) || !uses.variable) continue;
            std::vector<std::vector<ArrayPick>> meant(uses.accesses.size());
            size_t picks = 0;
            bool fits = true;
            for (size_t n = 0; fits && n < meant.size(); n++) fits = meantValues(uses.accesses[n], values, bytes, meant[n]), picks += meant[n].size();
            if (!fits || picks > (bytes <= kSmallArray ? kMostPicks : kMostPicksLarge) || !reachesNeighbors(f, uses)) continue;
            LLVMPositionBuilderBefore(b, array);
            for (ArrayValue &v : values) v.variable = LLVMBuildAlloca(b, v.type, "");
            for (LLVMValueRef clear : uses.clears) {
                LLVMPositionBuilderBefore(b, clear);
                for (const ArrayValue &v : values) LLVMBuildStore(b, LLVMConstNull(v.type), v.variable);
            }
            for (size_t n = 0; n < meant.size(); n++) replaceAccess(b, g, uses.accesses[n], values, meant[n]);
            for (LLVMValueRef d : uses.dead) LLVMInstructionEraseFromParent(d);
            LLVMInstructionEraseFromParent(array);
            kept++;
        }
    }
    LLVMDisposeBuilder(b);
    if (!kept) return 0;
    LLVMPassManagerRef pm = LLVMCreatePassManager();
    LLVMAddPromoteMemoryToRegisterPass(pm);
    LLVMRunPassManager(pm, module);
    LLVMDisposePassManager(pm);
    return kept;
}

// ---- private arrays: loads at a constant index ----------------------------------------------------------------------
// The back end took two loads of one private-array element at a constant index for one value across a store at a
// variable index: such loads get an always-zero index from the thread position, a different one each.
// NVAIR_PRIVATE_CONSTANT_LOAD_FIX (n26), NVAIR_PRIVATE_CONSTANT_GRAPHICS_FIX (n31); loads after the last store stay,
// NVAIR_PRIVATE_FINAL_LOADS_FIX=0 too (n40).
static bool loadAfterLastStore(LLVMValueRef load, LLVMValueRef array) {
    LLVMValueRef term = LLVMGetBasicBlockTerminator(LLVMGetInstructionParent(load));
    if (!term || LLVMGetInstructionOpcode(term) != 1) return false;  // ret
    for (LLVMValueRef i = LLVMGetNextInstruction(load); i; i = LLVMGetNextInstruction(i)) {
        if (!LLVMIsAStoreInst(i)) continue;
        LLVMValueRef ptr = LLVMGetOperand(i, 1);
        if (ptr == array || (LLVMIsAGetElementPtrInst(ptr) && LLVMGetOperand(ptr, 0) == array)) return false;
    }
    return true;
}
static unsigned fixPrivateConstantLoads(LLVMModuleRef module, Gen &g) {
    bool graphics = !disabled("NVAIR_PRIVATE_CONSTANT_GRAPHICS_FIX"), finalLoads = !disabled("NVAIR_PRIVATE_FINAL_LOADS_FIX");
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (const char *list : {"air.kernel", "air.fragment", "air.vertex"}) {
    bool kernel = !strcmp(list, "air.kernel");
    if (!kernel && !graphics) continue;
    std::vector<LLVMValueRef> entries(LLVMGetNamedMetadataNumOperands(module, list));
    if (entries.empty()) continue;
    LLVMGetNamedMetadataOperands(module, list, entries.data());
    for (LLVMValueRef entry : entries) {
        std::vector<LLVMValueRef> parts = metadataOperands(entry);
        LLVMValueRef f = parts.empty() ? nullptr : parts[0];
        if (!f || LLVMIsDeclaration(f) || !LLVMGetFirstBasicBlock(f)) continue;
        // the value to make the opaque 0 from, (x + k) >> 31 being 0 for any k the pass uses: a kernel's thread position
        // in the threadgroup (below 1024) if it has it, else in the grid; a fragment function's position (x, a float of
        // at least 0, whose bits are below 2^31); a vertex function's vertex_id. None: left alone
        LLVMValueRef position = nullptr;
        bool inGroup = false, vertexId = false;
        for (LLVMValueRef arg : parts.size() > 2 ? metadataOperands(parts[2]) : std::vector<LLVMValueRef>()) {
            std::vector<LLVMValueRef> fields = metadataOperands(arg);
            if (fields.size() < 2 || !LLVMIsAConstantInt(fields[0]) || LLVMConstIntGetZExtValue(fields[0]) >= LLVMCountParams(f)) continue;
            LLVMValueRef param = LLVMGetParam(f, (unsigned)LLVMConstIntGetZExtValue(fields[0]));
            if (kernel) {
                bool group = isString(fields[1], "air.thread_position_in_threadgroup") || isString(fields[1], "air.thread_index_in_threadgroup");
                if ((group && !inGroup) || (!position && isString(fields[1], "air.thread_position_in_grid"))) position = param, inGroup = group;
            } else if (!position && (isString(fields[1], "air.position") || isString(fields[1], "air.vertex_id"))) {
                position = param, vertexId = isString(fields[1], "air.vertex_id");
            }
        }
        if (!position) continue;
        LLVMBasicBlockRef first = LLVMGetEntryBasicBlock(f);
        LLVMValueRef zero = nullptr;  // position.x as i32, read at the first array that needs it
        for (LLVMValueRef a = LLVMGetFirstInstruction(first); a; a = LLVMGetNextInstruction(a)) {
            if (!LLVMIsAAllocaInst(a) || LLVMGetTypeKind(LLVMGetElementType(LLVMTypeOf(a))) != LLVMArrayTypeKind) continue;
            // the array's element GEPs [0, i]: one with a variable i makes the constant ones candidates
            std::vector<LLVMValueRef> constant;
            bool variable = false;
            for (LLVMUseRef u = LLVMGetFirstUse(a); u; u = LLVMGetNextUse(u)) {
                LLVMValueRef gep = LLVMIsAGetElementPtrInst(LLVMGetUser(u));
                if (!gep || LLVMGetNumOperands(gep) != 3 || LLVMGetOperand(gep, 0) != a) continue;
                LLVMValueRef i0 = LLVMGetOperand(gep, 1), i1 = LLVMGetOperand(gep, 2);
                if (!LLVMIsAConstantInt(i0) || LLVMConstIntGetZExtValue(i0) != 0) continue;
                if (LLVMIsAConstantInt(i1)) constant.push_back(gep);
                else variable = true;
            }
            if (!variable || constant.empty()) continue;
            for (LLVMValueRef gep : constant) {
                std::vector<LLVMValueRef> loads;
                for (LLVMUseRef u = LLVMGetFirstUse(gep); u; u = LLVMGetNextUse(u)) {
                    LLVMValueRef load = LLVMIsALoadInst(LLVMGetUser(u));
                    if (load && LLVMGetOperand(load, 0) == gep) loads.push_back(load);
                }
                for (LLVMValueRef load : loads) {
                    if (finalLoads && loadAfterLastStore(load, a)) continue;
                    if (!b) b = LLVMCreateBuilderInContext(g.context);
                    if (!zero) {  // position.x, once
                        LLVMValueRef at = LLVMGetFirstInstruction(first);
                        while (at && LLVMIsAAllocaInst(at)) at = LLVMGetNextInstruction(at);
                        LLVMPositionBuilderBefore(b, at);
                        LLVMValueRef x = position;
                        if (LLVMGetTypeKind(LLVMTypeOf(x)) == LLVMVectorTypeKind) x = LLVMBuildExtractElement(b, x, LLVMConstInt(g.i32, 0, 0), "");
                        if (LLVMTypeOf(x) == LLVMFloatTypeInContext(g.context)) x = LLVMBuildBitCast(b, x, g.i32, "");  // position.x
                        if (!isInt(LLVMTypeOf(x), 32)) break;
                        zero = vertexId ? g.opaqueMin(b, x, g.c32(0x3fffffff)) : x;  // an id can be 2^31 or more (n80)
                    }
                    // each load its own 0, (position.x + k) >> 31: one shared 0 would leave the addresses equal to the back end
                    LLVMValueRef k = LLVMGetOperand(gep, 2);  // the index, in its own type (i64 from Metal's front end)
                    LLVMTypeRef kt = LLVMTypeOf(k);
                    if (LLVMGetTypeKind(kt) != LLVMIntegerTypeKind || LLVMGetIntTypeWidth(kt) < 32) continue;
                    LLVMPositionBuilderBefore(b, load);
                    LLVMValueRef own = LLVMBuildLShr(b, LLVMBuildAdd(b, zero, LLVMConstInt(g.i32, (fixed & 0xffff) + 1, 0), ""), LLVMConstInt(g.i32, 31, 0), "");
                    if (LLVMGetIntTypeWidth(kt) > 32) own = LLVMBuildZExt(b, own, kt, "");
                    LLVMValueRef index[2] = {LLVMGetOperand(gep, 1), LLVMBuildAdd(b, k, own, "")};
                    LLVMSetOperand(load, 0, LLVMBuildGEP(b, a, index, 2, ""));
                    fixed++;
                }
            }
        }
    }
    }  // the entry lists
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- overflow intrinsics --------------------------------------------------------------------------------------------
// The back end can't select LLVM's *.with.overflow intrinsics, which the front end and the plugin's optimizer make of
// overflow checks: each becomes plain arithmetic plus a compare or the product's high half. NVAIR_OVERFLOW_FIX. (n28)
static unsigned fixOverflowIntrinsics(LLVMModuleRef module, Gen &g) {
    std::vector<LLVMValueRef> functions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *n = LLVMGetValueName(f);
        if (!strncmp(n, "llvm.", 5) && strstr(n, ".with.overflow.i") && LLVMGetFirstUse(f)) functions.push_back(f);
    }
    unsigned fixed = 0;
    if (functions.empty()) return 0;
    // a builder of its own (makeGen leaves g.b null), lent to g for mulHi
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context), saved = g.b;
    g.b = b;
    for (LLVMValueRef f : functions) {
        const char *n = LLVMGetValueName(f) + 5;  // {u,s}{add,sub,mul}.with.overflow.i<w>
        bool isSigned = n[0] == 's';
        int op = !strncmp(n + 1, "add.", 4) ? 0 : !strncmp(n + 1, "sub.", 4) ? 1 : !strncmp(n + 1, "mul.", 4) ? 2 : -1;
        unsigned w = (unsigned)atoi(strstr(n, ".with.overflow.i") + 16);
        if ((n[0] != 'u' && n[0] != 's') || op < 0 || (w != 8 && w != 16 && w != 32 && w != 64)) continue;
        std::vector<LLVMValueRef> calls = callsTo(f, 2);
        for (LLVMValueRef call : calls) {
            LLVMValueRef x = LLVMGetOperand(call, 0), y = LLVMGetOperand(call, 1), r, ov;
            LLVMTypeRef t = LLVMTypeOf(x);
            if (!isInt(t, w)) continue;
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef zero = LLVMConstInt(t, 0, 0);
            // the overflow bits compare against values the optimizer can't see through, behind the plugin's own
            // llvm.nvvm.min.u.i32: against constants, InstCombine folds them straight back into the intrinsics (the plugin
            // optimizes between the runs of this pass)
            LLVMTypeRef i32 = g.i32, i64 = LLVMInt64TypeInContext(g.context);
            auto minU = [&](LLVMValueRef v, unsigned long long k) { return g.opaqueMin(b, v, g.c32(k)); };
            auto to32 = [&](LLVMValueRef v) { return w == 32 ? v : LLVMBuildZExt(b, v, i32, ""); };
            if (op == 0) {  // signed: x and y of one sign, the sum of the other; unsigned: the sum below x
                r = LLVMBuildAdd(b, x, y, "");
                if (isSigned)
                    ov = LLVMBuildICmp(b, LLVMIntSLT, LLVMBuildAnd(b, LLVMBuildXor(b, x, r, ""), LLVMBuildXor(b, y, r, ""), ""), zero, "");
                else
                    ov = w == 64 ? LLVMBuildICmp(b, LLVMIntULT, r, x, "") : LLVMBuildICmp(b, LLVMIntULT, to32(r), minU(to32(x), 0xffffffff), "");
            } else if (op == 1) {  // signed: x and y of different signs, the difference of y's; unsigned: x below y
                r = LLVMBuildSub(b, x, y, "");
                ov = isSigned ? LLVMBuildICmp(b, LLVMIntSLT, LLVMBuildAnd(b, LLVMBuildXor(b, x, y, ""), LLVMBuildXor(b, x, r, ""), ""), zero, "")
                              : LLVMBuildICmp(b, LLVMIntULT, x, y, "");
            } else if (w == 64) {
                r = LLVMBuildMul(b, x, y, "");
                LLVMValueRef hi = g.mulHi(x, y, isSigned);
                ov = LLVMBuildICmp(b, LLVMIntNE, hi, isSigned ? LLVMBuildAShr(b, r, LLVMConstInt(t, 63, 0), "") : zero, "");
            } else {  // the exact product in i64 (sign extension as a shift left and an arithmetic shift right)
                LLVMValueRef s = LLVMConstInt(i64, 64 - w, 0), k = LLVMConstInt(i64, w, 0);
                auto wide = [&](LLVMValueRef v) {
                    LLVMValueRef z = LLVMBuildZExt(b, v, i64, "");
                    return isSigned ? LLVMBuildAShr(b, LLVMBuildShl(b, z, s, ""), s, "") : z;
                };
                LLVMValueRef product = LLVMBuildMul(b, wide(x), wide(y), "");
                r = LLVMBuildTrunc(b, product, t, "");
                // d: the high half (unsigned), or the high half xor the sign of the low half (signed); 0 unless it overflowed
                LLVMValueRef d;
                if (!isSigned) {
                    d = LLVMBuildTrunc(b, LLVMBuildLShr(b, product, k, ""), i32, "");
                } else {
                    LLVMValueRef sign = LLVMBuildAShr(b, LLVMBuildShl(b, product, s, ""), LLVMConstInt(i64, 63, 0), "");
                    d = LLVMBuildTrunc(b, LLVMBuildXor(b, LLVMBuildAShr(b, product, k, ""), sign, ""), i32, "");
                }
                ov = LLVMBuildICmp(b, LLVMIntNE, d, minU(d, 0), "");
            }
            LLVMValueRef v = LLVMBuildInsertValue(b, LLVMBuildInsertValue(b, LLVMGetUndef(LLVMTypeOf(call)), r, 0, ""), ov, 1, "");
            LLVMReplaceAllUsesWith(call, v);
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    g.b = saved;
    LLVMDisposeBuilder(b);
    return fixed;
}

// ---- saturating multiply-add ----------------------------------------------------------------------------------------
// madsat came out saturated for a zero product in a big kernel (a carry into the 64-bit high word): each call gets the
// adapter's body, with the carry from a compare instead of a 64-bit add. NVAIR_MAD_SAT_FIX. (n30)
static unsigned lowerMadSat(LLVMModuleRef module, Gen &g) {
    std::vector<LLVMValueRef> functions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        if (!strncmp(LLVMGetValueName(f), "air.mad_sat.", 12) && LLVMGetFirstUse(f)) functions.push_back(f);
    if (functions.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    LLVMTypeRef i32 = g.i32, i64 = LLVMInt64TypeInContext(g.context);
    auto c32 = [&](unsigned long long v) { return LLVMConstInt(i32, v, 0); };
    auto minU = [&](LLVMValueRef v, unsigned long long k) { return g.opaqueMin(b, v, g.c32(k)); };
    auto nonzero = [&](LLVMValueRef v) { return LLVMBuildICmp(b, LLVMIntNE, v, minU(v, 0), ""); };  // v != 0, opaquely
    unsigned fixed = 0;
    for (LLVMValueRef f : functions) {
        const char *n = LLVMGetValueName(f) + 12;  // u.i32, s.i16, ...
        bool isSigned = n[0] == 's';
        if ((n[0] != 'u' && n[0] != 's') || strncmp(n + 1, ".i", 2)) continue;  // scalar forms
        unsigned w = (unsigned)atoi(n + 3);
        if (w != 8 && w != 16 && w != 32) continue;
        std::vector<LLVMValueRef> calls = callsTo(f, 3);
        for (LLVMValueRef call : calls) {
            LLVMValueRef x = LLVMGetOperand(call, 0), y = LLVMGetOperand(call, 1), z = LLVMGetOperand(call, 2);
            LLVMTypeRef t = LLVMTypeOf(x);
            if (!isInt(t, w) || LLVMTypeOf(call) != t) continue;
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef maxT = LLVMConstInt(t, isSigned ? (1ull << (w - 1)) - 1 : (w == 32 ? 0xffffffffull : (1ull << w) - 1), 0);
            LLVMValueRef minT = LLVMConstInt(t, isSigned ? 1ull << (w - 1) : 0, 0);
            LLVMValueRef r;
            if (w < 32) {  // exact in 32 bits
                LLVMValueRef s = c32(32 - w);
                auto wide = [&](LLVMValueRef v) {
                    LLVMValueRef zx = LLVMBuildZExt(b, v, i32, "");
                    return isSigned ? LLVMBuildAShr(b, LLVMBuildShl(b, zx, s, ""), s, "") : zx;
                };
                LLVMValueRef p = LLVMBuildAdd(b, LLVMBuildMul(b, wide(x), wide(y), ""), wide(z), "");
                LLVMValueRef lo = LLVMBuildTrunc(b, p, t, "");
                if (!isSigned) {
                    r = LLVMBuildSelect(b, nonzero(LLVMBuildLShr(b, p, c32(w), "")), maxT, lo, "");
                } else {  // in range when p >> (w - 1) is 0 or -1, that is when (it + 1) >> 1 (unsigned) is 0
                    LLVMValueRef e = LLVMBuildLShr(b, LLVMBuildAdd(b, LLVMBuildAShr(b, p, c32(w - 1), ""), c32(1), ""), c32(1), "");
                    LLVMValueRef limit = LLVMBuildSelect(b, LLVMBuildICmp(b, LLVMIntSLT, p, c32(0), ""), minT, maxT, "");
                    r = LLVMBuildSelect(b, nonzero(e), limit, lo, "");
                }
            } else {  // the 64-bit product's two words, plus c with the carry from a compare
                LLVMValueRef s = LLVMConstInt(i64, 32, 0);
                auto wide = [&](LLVMValueRef v) {
                    LLVMValueRef zx = LLVMBuildZExt(b, v, i64, "");
                    return isSigned ? LLVMBuildAShr(b, LLVMBuildShl(b, zx, s, ""), s, "") : zx;
                };
                LLVMValueRef prod = LLVMBuildMul(b, wide(x), wide(y), "");
                LLVMValueRef plo = LLVMBuildTrunc(b, prod, i32, ""), phi = LLVMBuildTrunc(b, LLVMBuildLShr(b, prod, s, ""), i32, "");
                LLVMValueRef sum = LLVMBuildAdd(b, plo, z, "");
                LLVMValueRef carry = LLVMBuildZExt(b, LLVMBuildICmp(b, LLVMIntULT, sum, minU(plo, 0xffffffff), ""), i32, "");
                if (!isSigned) {
                    r = LLVMBuildSelect(b, nonzero(LLVMBuildAdd(b, phi, carry, "")), maxT, sum, "");
                } else {  // high word: phi + (c's sign word) + carry; in range when it is the sign word of the low word
                    LLVMValueRef shi = LLVMBuildAdd(b, LLVMBuildAdd(b, phi, LLVMBuildAShr(b, z, c32(31), ""), ""), carry, "");
                    LLVMValueRef d = LLVMBuildXor(b, shi, LLVMBuildAShr(b, sum, c32(31), ""), "");
                    LLVMValueRef limit = LLVMBuildSelect(b, LLVMBuildICmp(b, LLVMIntSLT, shi, c32(0), ""), minT, maxT, "");
                    r = LLVMBuildSelect(b, nonzero(d), limit, sum, "");
                }
            }
            LLVMReplaceAllUsesWith(call, r);
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    LLVMDisposeBuilder(b);
    return fixed;
}

// ---- remainder by a divisor that turns out to be 1 ------------------------------------------------------------------
// A 32-bit remainder by a variable divisor of 1 went wrong in some register contexts (the division's final correction
// always runs for 1): x % b becomes select(b == 1, 0, x % b), the arm through the opaque min. NVAIR_DIVISOR_ONE_FIX.
// (n32)
static unsigned guardDivisorOne(LLVMModuleRef module, Gen &g) {
    std::vector<LLVMValueRef> divs;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int op = LLVMGetInstructionOpcode(inst);
                if ((op != LLVMURem && op != LLVMSRem) || !isInt(LLVMTypeOf(inst), 32)) continue;  // remainders only (below)
                if (LLVMIsAConstant(LLVMGetOperand(inst, 1))) continue;  // a constant divisor isn't 1 (or is folded)
                // guarded on an earlier run: its only use is our select
                LLVMUseRef u = LLVMGetFirstUse(inst);
                if (u && !LLVMGetNextUse(u)) {
                    LLVMValueRef user = LLVMGetUser(u);
                    if (LLVMIsASelectInst(user) && LLVMGetOperand(user, 2) == inst) {
                        LLVMValueRef c = LLVMGetOperand(user, 0);
                        if (LLVMIsAICmpInst(c) && LLVMGetOperand(c, 0) == LLVMGetOperand(inst, 1) && LLVMIsAConstantInt(LLVMGetOperand(c, 1)) &&
                            LLVMConstIntGetZExtValue(LLVMGetOperand(c, 1)) == 1)
                            continue;
                    }
                }
                divs.push_back(inst);
            }
    if (divs.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    unsigned n = 0;
    for (LLVMValueRef inst : divs) {
        LLVMValueRef next = LLVMGetNextInstruction(inst);
        if (!next) continue;
        LLVMValueRef d = LLVMGetOperand(inst, 1);
        LLVMPositionBuilderBefore(b, next);
        LLVMValueRef special = g.opaqueMin(b, LLVMBuildAnd(b, d, g.c32(0), ""), g.c32(0xffffffff));  // 0
        LLVMValueRef r = LLVMBuildSelect(b, LLVMBuildICmp(b, LLVMIntEQ, d, g.c32(1), ""), special, inst, "");
        LLVMReplaceAllUsesWith(inst, r);
        LLVMSetOperand(r, 2, inst);
        n++;
    }
    LLVMDisposeBuilder(b);
    return n;
}

// ---- a 2- or 4-lane vector of 8- or 16-bit integers masked or shifted with a constant -------------------------------
// An and with a constant, or shifts by per-lane constant amounts, of a 2- or 4-lane 8/16-bit vector lost bits: done
// lane by lane (Kepler takes such vectors apart anyway). NVAIR_VECTOR_CONSTANT_FIX. (n35)
static bool perLaneAmounts(LLVMValueRef c) {  // a constant vector whose lanes aren't all the same constant
    if (!LLVMIsAConstant(c)) return false;
    bool dv = LLVMIsAConstantDataVector(c), cv = LLVMIsAConstantVector(c);
    if (!dv && !cv) return false;  // zeroinitializer and the like
    unsigned long long first = 0;
    for (unsigned i = 0, n = LLVMGetVectorSize(LLVMTypeOf(c)); i < n; i++) {
        LLVMValueRef e = dv ? LLVMGetElementAsConstant(c, i) : LLVMGetOperand(c, i);
        if (!e || !LLVMIsAConstantInt(e)) continue;  // an undef lane: any amount
        unsigned long long v = LLVMConstIntGetZExtValue(e);
        if (i && v != first) return true;
        first = v;
    }
    return false;
}
static unsigned scalarizeConstantLaneOps(LLVMModuleRef module, Gen &g) {
    enum { kShl = 20, kLShr = 21, kAShr = 22, kAnd = 23 };
    std::vector<LLVMValueRef> ops;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int op = LLVMGetInstructionOpcode(inst);
                if (op != kAnd && op != kShl && op != kLShr && op != kAShr) continue;
                LLVMTypeRef t = LLVMTypeOf(inst);
                if (LLVMGetTypeKind(t) != LLVMVectorTypeKind || (LLVMGetVectorSize(t) != 2 && LLVMGetVectorSize(t) != 4)) continue;
                LLVMTypeRef e = LLVMGetElementType(t);
                if (LLVMGetTypeKind(e) != LLVMIntegerTypeKind || LLVMGetIntTypeWidth(e) > 16) continue;
                if (op == kAnd ? !LLVMIsAConstant(LLVMGetOperand(inst, 0)) && !LLVMIsAConstant(LLVMGetOperand(inst, 1))
                               : !perLaneAmounts(LLVMGetOperand(inst, 1)))
                    continue;
                ops.push_back(inst);
            }
    if (ops.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef inst : ops) {
        int op = LLVMGetInstructionOpcode(inst);
        LLVMPositionBuilderBefore(b, inst);
        LLVMValueRef x = LLVMGetOperand(inst, 0), y = LLVMGetOperand(inst, 1), r = LLVMGetUndef(LLVMTypeOf(inst));
        for (unsigned i = 0, n = LLVMGetVectorSize(LLVMTypeOf(inst)); i < n; i++) {
            LLVMValueRef xi = LLVMBuildExtractElement(b, x, g.c32(i), ""), yi = LLVMBuildExtractElement(b, y, g.c32(i), "");
            LLVMValueRef v = op == kAnd ? LLVMBuildAnd(b, xi, yi, "") : op == kShl ? LLVMBuildShl(b, xi, yi, "")
                           : op == kLShr ? LLVMBuildLShr(b, xi, yi, "") : LLVMBuildAShr(b, xi, yi, "");
            r = LLVMBuildInsertElement(b, r, v, g.c32(i), "");
        }
        LLVMReplaceAllUsesWith(inst, r);
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)ops.size();
}

// ---- divisions and remainders of 8- and 16-bit values ---------------------------------------------------------------
// Divisions and remainders of i8/i16 scalars came out wrong: done in 32 bits on the extended operands, through the
// opaque min so the optimizer can't narrow them back. NVAIR_NARROW_DIVISION_FIX. (n34, n43)
static unsigned widenNarrowDivisions(LLVMModuleRef module, Gen &g) {
    std::vector<LLVMValueRef> ops;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int op = LLVMGetInstructionOpcode(inst);
                if (op != LLVMUDiv && op != LLVMSDiv && op != LLVMURem && op != LLVMSRem) continue;
                LLVMTypeRef t = LLVMTypeOf(inst);
                if (LLVMGetTypeKind(t) == LLVMIntegerTypeKind && (LLVMGetIntTypeWidth(t) == 8 || LLVMGetIntTypeWidth(t) == 16))
                    ops.push_back(inst);
            }
    if (ops.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef inst : ops) {
        int op = LLVMGetInstructionOpcode(inst);
        bool sgn = op == LLVMSDiv || op == LLVMSRem;
        unsigned w = LLVMGetIntTypeWidth(LLVMTypeOf(inst));
        LLVMPositionBuilderBefore(b, inst);
        LLVMValueRef v[2];
        for (int i = 0; i < 2; i++) {
            LLVMValueRef x = LLVMGetOperand(inst, i);
            if (LLVMIsAConstantInt(x)) {
                unsigned long long c = LLVMConstIntGetZExtValue(x);
                if (sgn && (c >> (w - 1)) & 1) c |= ~((1ull << w) - 1);
                v[i] = g.c32((unsigned)c);
                continue;
            }
            v[i] = g.opaqueMin(b, sgn ? LLVMBuildSExt(b, x, g.i32, "") : LLVMBuildZExt(b, x, g.i32, ""), g.c32(~0u));
        }
        LLVMValueRef r = op == LLVMUDiv ? LLVMBuildUDiv(b, v[0], v[1], "") : op == LLVMSDiv ? LLVMBuildSDiv(b, v[0], v[1], "")
                       : op == LLVMURem ? LLVMBuildURem(b, v[0], v[1], "") : LLVMBuildSRem(b, v[0], v[1], "");
        LLVMReplaceAllUsesWith(inst, LLVMBuildTrunc(b, r, LLVMTypeOf(inst), ""));
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)ops.size();
}

// ---- right shifts of 8- and 16-bit values ---------------------------------------------------------------------------
// For an i8/i16 right shift by a masked amount the back end dropped the mask and shifted by the whole register: done in
// 32 bits, the amount (and a variable value) through the opaque min. NVAIR_NARROW_SHIFT_FIX. (n47)
static unsigned widenNarrowShifts(LLVMModuleRef module, Gen &g) {
    std::vector<LLVMValueRef> ops;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int op = LLVMGetInstructionOpcode(inst);
                if (op != LLVMLShr && op != LLVMAShr) continue;
                LLVMTypeRef t = LLVMTypeOf(inst);
                if (LLVMGetTypeKind(t) == LLVMIntegerTypeKind && (LLVMGetIntTypeWidth(t) == 8 || LLVMGetIntTypeWidth(t) == 16))
                    ops.push_back(inst);
            }
    if (ops.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef inst : ops) {
        bool sgn = LLVMGetInstructionOpcode(inst) == LLVMAShr;
        unsigned w = LLVMGetIntTypeWidth(LLVMTypeOf(inst));
        LLVMPositionBuilderBefore(b, inst);
        LLVMValueRef v[2];
        for (int i = 0; i < 2; i++) {  // the value sign- (ashr) or zero-extended (lshr), the amount zero-extended
            LLVMValueRef x = LLVMGetOperand(inst, i);
            bool extendSign = sgn && i == 0;
            if (LLVMIsAConstantInt(x)) {
                unsigned long long c = LLVMConstIntGetZExtValue(x);
                if (extendSign && (c >> (w - 1)) & 1) c |= ~((1ull << w) - 1);
                v[i] = g.c32((unsigned)c);
                continue;
            }
            v[i] = g.opaqueMin(b, extendSign ? LLVMBuildSExt(b, x, g.i32, "") : LLVMBuildZExt(b, x, g.i32, ""), g.c32(~0u));
        }
        if (LLVMIsAConstantInt(LLVMGetOperand(inst, 1))) {  // a constant amount: through the opaque min too, so the optimizer can't narrow it back
            v[1] = g.opaqueMin(b, v[1], g.c32(~0u));
        }
        LLVMValueRef r = sgn ? LLVMBuildAShr(b, v[0], v[1], "") : LLVMBuildLShr(b, v[0], v[1], "");
        LLVMReplaceAllUsesWith(inst, LLVMBuildTrunc(b, r, LLVMTypeOf(inst), ""));
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)ops.size();
}

// ---- compares of 8- and 16-bit values -------------------------------------------------------------------------------
// Equality and unsigned compares of i8/i16 scalars came out wrong: done on operands zero-extended to 32 bits through
// the opaque min (signed ones stay: widening them broke other kernels). NVAIR_NARROW_COMPARE_FIX. (n39, n41)
static unsigned widenNarrowCompares(LLVMModuleRef module, Gen &g) {
    std::vector<LLVMValueRef> cmps;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMGetInstructionOpcode(inst) != 42 || LLVMGetICmpPredicate(inst) >= LLVMIntSGT) continue;  // icmp eq/ne/u*
                LLVMTypeRef t = LLVMTypeOf(LLVMGetOperand(inst, 0));
                if (LLVMGetTypeKind(t) == LLVMIntegerTypeKind && (LLVMGetIntTypeWidth(t) == 8 || LLVMGetIntTypeWidth(t) == 16))
                    cmps.push_back(inst);
            }
    if (cmps.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef c : cmps) {
        LLVMPositionBuilderBefore(b, c);
        LLVMValueRef ops[2];
        for (int i = 0; i < 2; i++) {
            LLVMValueRef x = LLVMGetOperand(c, i);
            if (LLVMIsAConstantInt(x)) { ops[i] = g.c32((unsigned)LLVMConstIntGetZExtValue(x)); continue; }
            ops[i] = g.opaqueMin(b, LLVMBuildZExt(b, x, g.i32, ""), g.c32(~0u));
        }
        LLVMReplaceAllUsesWith(c, LLVMBuildICmp(b, LLVMGetICmpPredicate(c), ops[0], ops[1], ""));
        LLVMInstructionEraseFromParent(c);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)cmps.size();
}

// ---- operations on 2- to 4-lane vectors of 8- or 16-bit integers ----------------------------------------------------
// The back end's packed handling of 2- to 4-lane 8/16-bit vectors went wrong in loops: integer arithmetic, logic,
// shifts, compares, their extensions and selects on such vectors are done lane by lane. NVAIR_NARROW_VECTOR_FIX. (n37,
// n39)
static bool narrowVectorType(LLVMTypeRef t) {
    if (LLVMGetTypeKind(t) != LLVMVectorTypeKind || LLVMGetVectorSize(t) < 2 || LLVMGetVectorSize(t) > 4) return false;
    LLVMTypeRef e = LLVMGetElementType(t);
    return LLVMGetTypeKind(e) == LLVMIntegerTypeKind && LLVMGetIntTypeWidth(e) <= 16;
}
static unsigned scalarizeNarrowVectors(LLVMModuleRef module, Gen &g) {
    enum { kAdd = 8, kSub = 10, kMul = 12, kShl = 20, kLShr = 21, kAShr = 22, kAnd = 23, kOr = 24, kXor = 25, kICmp = 42, kSelect = 46 };
    bool oddOff = disabled("NVAIR_ODD_VECTOR_FIX"), constOff = disabled("NVAIR_VECTOR_CONSTANT_FIX");
    std::vector<LLVMValueRef> ops;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int op = LLVMGetInstructionOpcode(inst);
                bool bin = op == kAdd || op == kSub || op == kMul || op == LLVMUDiv || op == LLVMSDiv || op == LLVMURem || op == LLVMSRem ||
                           op == kShl || op == kLShr || op == kAShr || op == kAnd || op == kOr || op == kXor;
                if (bin) {
                    LLVMTypeRef t = LLVMTypeOf(inst);
                    if (!narrowVectorType(t)) continue;
                    if (oddOff && LLVMGetVectorSize(t) == 3) continue;  // the 3-lane arithmetic's switch
                    if (constOff && LLVMGetVectorSize(t) != 3 &&        // the constant masks and shifts' switch
                        (op == kAnd ? LLVMIsAConstant(LLVMGetOperand(inst, 0)) || LLVMIsAConstant(LLVMGetOperand(inst, 1))
                                    : (op == kShl || op == kLShr || op == kAShr) && perLaneAmounts(LLVMGetOperand(inst, 1))))
                        continue;
                    ops.push_back(inst);
                } else if (op == kSelect) {
                    if (narrowVectorType(LLVMTypeOf(inst))) ops.push_back(inst);
                } else if (op == kICmp) {
                    if (narrowVectorType(LLVMTypeOf(LLVMGetOperand(inst, 0)))) ops.push_back(inst);
                } else if (op == LLVMZExt || op == LLVMSExt) {
                    LLVMTypeRef from = LLVMTypeOf(LLVMGetOperand(inst, 0));
                    if (narrowVectorType(LLVMTypeOf(inst)) && LLVMGetTypeKind(from) == LLVMVectorTypeKind && LLVMGetIntTypeWidth(LLVMGetElementType(from)) == 1)
                        ops.push_back(inst);
                }
            }
    if (ops.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef inst : ops) {
        int op = LLVMGetInstructionOpcode(inst);
        LLVMPositionBuilderBefore(b, inst);
        LLVMValueRef x = LLVMGetOperand(inst, 0), r = LLVMGetUndef(LLVMTypeOf(inst));
        bool scalarCond = op == kSelect && LLVMGetTypeKind(LLVMTypeOf(x)) != LLVMVectorTypeKind;  // a select's condition may be one i1
        unsigned n = LLVMGetVectorSize(LLVMTypeOf(op == kSelect ? inst : x));
        for (unsigned i = 0; i < n; i++) {
            LLVMValueRef xi = scalarCond ? x : LLVMBuildExtractElement(b, x, g.c32(i), ""), v;
            if (op == kSelect) {
                v = LLVMBuildSelect(b, xi, LLVMBuildExtractElement(b, LLVMGetOperand(inst, 1), g.c32(i), ""),
                                    LLVMBuildExtractElement(b, LLVMGetOperand(inst, 2), g.c32(i), ""), "");
            } else if (op == LLVMZExt || op == LLVMSExt) {
                LLVMTypeRef et = LLVMGetElementType(LLVMTypeOf(inst));
                v = op == LLVMZExt ? LLVMBuildZExt(b, xi, et, "") : LLVMBuildSExt(b, xi, et, "");
            } else {
                LLVMValueRef yi = LLVMBuildExtractElement(b, LLVMGetOperand(inst, 1), g.c32(i), "");
                switch (op) {
                case kICmp: v = LLVMBuildICmp(b, LLVMGetICmpPredicate(inst), xi, yi, ""); break;
                case kAdd: v = LLVMBuildAdd(b, xi, yi, ""); break;
                case kSub: v = LLVMBuildSub(b, xi, yi, ""); break;
                case kMul: v = LLVMBuildMul(b, xi, yi, ""); break;
                case LLVMUDiv: v = LLVMBuildUDiv(b, xi, yi, ""); break;
                case LLVMSDiv: v = LLVMBuildSDiv(b, xi, yi, ""); break;
                case LLVMURem: v = LLVMBuildURem(b, xi, yi, ""); break;
                case LLVMSRem: v = LLVMBuildSRem(b, xi, yi, ""); break;
                case kShl: v = LLVMBuildShl(b, xi, yi, ""); break;
                case kLShr: v = LLVMBuildLShr(b, xi, yi, ""); break;
                case kAShr: v = LLVMBuildAShr(b, xi, yi, ""); break;
                case kAnd: v = LLVMBuildAnd(b, xi, yi, ""); break;
                case kOr: v = LLVMBuildOr(b, xi, yi, ""); break;
                default: v = LLVMBuildXor(b, xi, yi, ""); break;
                }
            }
            r = LLVMBuildInsertElement(b, r, v, g.c32(i), "");
        }
        LLVMReplaceAllUsesWith(inst, r);
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)ops.size();
}

// ---- a saturating add or subtract of a product ----------------------------------------------------------------------
// The back end folds a multiply into a following saturating add or subtract and gets the saturation wrong: the product
// goes through the opaque min. NVAIR_SATURATED_PRODUCT_FIX. (n36)
static unsigned hideSaturatedProducts(LLVMModuleRef module, Gen &g) {
    static const char *const names[] = {"air.add_sat.s.i32", "air.add_sat.u.i32", "air.sub_sat.s.i32", "air.sub_sat.u.i32",
                                        "llvm.nvvm.add.sat.s.i32", "llvm.nvvm.add.sat.u.i32", "llvm.nvvm.sub.sat.s.i32", "llvm.nvvm.sub.sat.u.i32"};
    std::vector<std::pair<LLVMValueRef, unsigned>> todo;
    for (const char *name : names) {
        LLVMValueRef f = LLVMGetNamedFunction(module, name);
        if (!f) continue;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef call = LLVMGetUser(u);
            if (!LLVMIsACallInst(call) || LLVMGetNumOperands(call) != 3 || LLVMGetOperand(call, 2) != f) continue;
            for (unsigned k = 0; k < 2; k++) {
                LLVMValueRef x = LLVMGetOperand(call, k);
                if (LLVMIsAInstruction(x) && LLVMGetInstructionOpcode(x) == 12 /* mul */) todo.push_back({call, k});
            }
        }
    }
    if (todo.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (auto &[call, k] : todo) {
        LLVMPositionBuilderBefore(b, call);
        LLVMSetOperand(call, k, g.opaqueMin(b, LLVMGetOperand(call, k), g.c32(~0u)));
    }
    LLVMDisposeBuilder(b);
    return (unsigned)todo.size();
}

// ---- a subtraction of a bitwise not ---------------------------------------------------------------------------------
// The back end folded x - ~y into x + y - 1 (it is x + y + 1): written as x + (y + 1). NVAIR_SUB_NOT_FIX. (n38)
static unsigned rewriteSubtractedNots(LLVMModuleRef module, Gen &g) {
    enum { kSub = 10, kXor = 25 };
    auto allOnes = [](LLVMValueRef c) { return LLVMIsAConstantInt(c) && LLVMConstIntGetZExtValue(c) == 0xffffffffull; };
    std::vector<LLVMValueRef> subs;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMGetInstructionOpcode(inst) != kSub || !isInt(LLVMTypeOf(inst), 32)) continue;
                LLVMValueRef y = LLVMGetOperand(inst, 1);
                if (!LLVMIsAInstruction(y) || LLVMGetInstructionOpcode(y) != kXor) continue;
                if (allOnes(LLVMGetOperand(y, 0)) || allOnes(LLVMGetOperand(y, 1))) subs.push_back(inst);
            }
    if (subs.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef inst : subs) {
        LLVMValueRef y = LLVMGetOperand(inst, 1);
        LLVMValueRef v = allOnes(LLVMGetOperand(y, 1)) ? LLVMGetOperand(y, 0) : LLVMGetOperand(y, 1);
        LLVMPositionBuilderBefore(b, inst);
        LLVMValueRef r = LLVMBuildAdd(b, LLVMGetOperand(inst, 0), LLVMBuildAdd(b, v, g.c32(1), ""), "");
        LLVMReplaceAllUsesWith(inst, r);
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)subs.size();
}

// ---- a constant minus a shifted 64-bit value ------------------------------------------------------------------------
// For C - (x << n), and C + x * k where k's low half is -(1 << n), the back end negates the shifted value's low half while it
// adds it, which carries for 0 where C + 0 doesn't: the high half comes out 1 too large, an address 4 GB off, whenever the low
// half is 0. x * k < C and the like go wrong the same way, and it's enough that C's low half is a constant. The product's goes
// through the opaque min, so that the product stays an instruction of its own. NVAIR_SHIFTED_BORROW_FIX. (n95)
static unsigned hideShiftedSubtrahends(LLVMModuleRef module, Gen &g) {
    enum { kAdd = 8, kSub = 10, kMul = 12, kShl = 20, kAnd = 23, kOr = 24, kXor = 25, kTrunc = 30, kZExt = 31, kSExt = 32, kICmp = 42, kSelect = 46, kUnequal = 33 };
    // a lane of a constant, if it is one
    auto constantLane = [](LLVMValueRef c, unsigned lane, unsigned long long &k) {
        c = LLVMIsAConstantDataVector(c) ? LLVMGetElementAsConstant(c, lane) : LLVMIsAConstantVector(c) ? LLVMGetOperand(c, lane) : c;
        if (LLVMIsAConstantInt(c)) k = LLVMConstIntGetZExtValue(c);
        return LLVMIsAConstantInt(c) != nullptr;
    };
    auto constantOf = [&](LLVMValueRef v, unsigned lane) {  // the one in v's second operand, 0 if there is none
        unsigned long long k = 0;
        constantLane(LLVMGetOperand(v, 1), lane, k);
        return k;
    };
    // whether the low half of a lane of v is a constant, as that of (y << 48) + 1
    std::function<bool(LLVMValueRef, unsigned, int)> lowIsConstant = [&](LLVMValueRef v, unsigned lane, int depth) {
        if (LLVMIsAConstant(v)) return true;
        if (!LLVMIsAInstruction(v) || depth > 8) return false;
        const int op = LLVMGetInstructionOpcode(v);
        if (op != kAdd && op != kSub && op != kMul && op != kShl && op != kAnd && op != kOr && op != kXor) return false;
        unsigned long long k;
        if (constantLane(LLVMGetOperand(v, 1), lane, k)) {
            if (op == kShl ? k >= 32 : (op == kMul || op == kAnd) && !(unsigned)k) return true;
            if (op == kOr && (unsigned)k == ~0u) return true;
        }
        return lowIsConstant(LLVMGetOperand(v, 0), lane, depth + 1) && lowIsConstant(LLVMGetOperand(v, 1), lane, depth + 1);
    };
    // whether a lane of v is x times such a k, or for a negative one takes its low half from there
    std::function<bool(LLVMValueRef, unsigned, bool, int)> isProduct = [&](LLVMValueRef v, unsigned lane, bool negative, int depth) {
        if (!LLVMIsAInstruction(v) || depth > 8) return false;
        const int op = LLVMGetInstructionOpcode(v);
        if (op == kMul || op == kShl) {
            unsigned long long k = constantOf(v, lane);
            if (op == kShl) k = k && k < 32 ? 1ull << k : 0;
            const unsigned low = negative ? -(unsigned)k : (unsigned)k;
            return low > 1 && !(low & (low - 1));
        }
        if (!negative) return false;
        auto from = [&](unsigned operand) { return isProduct(LLVMGetOperand(v, operand), lane, true, depth + 1); };
        if (op == kTrunc || op == kZExt || op == kSExt) return (intLanes(LLVMTypeOf(LLVMGetOperand(v, 0)), 32) || intLanes(LLVMTypeOf(LLVMGetOperand(v, 0)), 64)) && from(0);
        if (op == kAnd) return (unsigned)constantOf(v, lane) == ~0u && from(0);
        return op == kOr ? from(0) || from(1) : op == kSelect && (from(1) || from(2));
    };
    std::vector<std::pair<LLVMValueRef, unsigned>> todo;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                const int op = LLVMGetInstructionOpcode(inst);
                if (op != kAdd && op != kSub && (op != kICmp || LLVMGetICmpPredicate(inst) <= kUnequal)) continue;
                const unsigned lanes = intLanes(LLVMTypeOf(LLVMGetOperand(inst, 0)), 64);
                for (unsigned at = 0; at < 2; at++) {  // the product's place
                    LLVMValueRef v = LLVMGetOperand(inst, at), other = LLVMGetOperand(inst, !at);
                    bool any = false;
                    for (unsigned i = 0; i < lanes && !any; i++)
                        any = lowIsConstant(other, i, 0) && (isProduct(v, i, true, 0) || (op == kSub && at && isProduct(v, i, false, 0)));
                    if (any) { todo.push_back({inst, at}); break; }
                }
            }
    if (todo.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (auto [inst, at] : todo) {
        LLVMPositionBuilderBefore(b, inst);
        LLVMValueRef v = LLVMGetOperand(inst, at);
        // a comparison may need the high half only, and would drop a hidden low one: both are hidden there
        const bool both = LLVMGetInstructionOpcode(inst) == kICmp;
        auto hidden = [&](LLVMValueRef x) {
            auto half = [&](LLVMValueRef h) { return LLVMBuildZExt(b, g.opaqueMin(b, LLVMBuildTrunc(b, h, g.i32, ""), g.c32(~0u)), g.i64, ""); };
            LLVMValueRef high = both ? LLVMBuildShl(b, half(LLVMBuildLShr(b, x, g.c64(32), "")), g.c64(32), "") : LLVMBuildAnd(b, x, g.c64(~0ull << 32), "");
            return LLVMBuildOr(b, high, half(x), "");
        };
        if (LLVMGetTypeKind(LLVMTypeOf(v)) != LLVMVectorTypeKind) { LLVMSetOperand(inst, at, hidden(v)); continue; }
        LLVMValueRef lanes = LLVMGetUndef(LLVMTypeOf(v));
        for (unsigned i = 0, n = LLVMGetVectorSize(LLVMTypeOf(v)); i < n; i++)
            lanes = LLVMBuildInsertElement(b, lanes, hidden(LLVMBuildExtractElement(b, v, g.c32(i), "")), g.c32(i), "");
        LLVMSetOperand(inst, at, lanes);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)todo.size();
}

// ---- one 32-bit value extended to 64 bits both ways -----------------------------------------------------------------
// The high half of zext(x) << n and that of sext(x) are both x shifted right by 32 - n or 31, and the back end took the signed
// one for both: 2 * ulong(x) >= y - int(x) compared a negative number. The zero-extended x goes through the opaque min, so
// that they're two values. NVAIR_BOTH_EXTENSIONS_FIX. (n96)
static unsigned hideSecondExtensions(LLVMModuleRef module, Gen &g) {
    enum { kZExt = 31, kSExt = 32 };
    std::vector<LLVMValueRef> todo;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMGetInstructionOpcode(inst) != kZExt || !isInt(LLVMTypeOf(inst), 64)) continue;
                LLVMValueRef x = LLVMGetOperand(inst, 0);
                if (!isInt(LLVMTypeOf(x), 32) || LLVMIsAConstant(x)) continue;
                for (LLVMUseRef u = LLVMGetFirstUse(x); u; u = LLVMGetNextUse(u)) {
                    LLVMValueRef user = LLVMGetUser(u);
                    if (!LLVMIsAInstruction(user) || LLVMGetInstructionOpcode(user) != kSExt) continue;
                    todo.push_back(inst);
                    break;
                }
            }
    if (todo.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef inst : todo) {
        LLVMPositionBuilderBefore(b, inst);
        LLVMSetOperand(inst, 0, g.opaqueMin(b, LLVMGetOperand(inst, 0), g.c32(~0u)));
    }
    LLVMDisposeBuilder(b);
    return (unsigned)todo.size();
}

// ---- an unsigned division of a sign-extended 8- or 16-bit value -----------------------------------------------------
// The back end divides an unsigned division of a sign-extended i8/i16 in floating point as if it had 16 significant
// bits, wrong for negative values: the dividend goes through the opaque min, hiding the sext. NVAIR_SEXT_DIVIDEND_FIX.
// (n34)
static unsigned hideSignExtendedDividends(LLVMModuleRef module, Gen &g) {
    std::vector<LLVMValueRef> divs;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (LLVMIsDeclaration(f) || !strncmp(LLVMGetValueName(f), "nvair.", 6)) continue;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int op = LLVMGetInstructionOpcode(inst);
                if ((op != LLVMUDiv && op != LLVMURem) || !isInt(LLVMTypeOf(inst), 32)) continue;
                LLVMValueRef x = LLVMGetOperand(inst, 0);
                if (LLVMIsAInstruction(x) && LLVMGetInstructionOpcode(x) == LLVMSExt) divs.push_back(inst);
            }
    }
    if (divs.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef inst : divs) {
        LLVMPositionBuilderBefore(b, inst);
        LLVMSetOperand(inst, 0, g.opaqueMin(b, LLVMGetOperand(inst, 0), g.c32(~0u)));
    }
    LLVMDisposeBuilder(b);
    return (unsigned)divs.size();
}

// ---- 8- and 16-bit values that meet others where branches join ------------------------------------------------------
// The plugin's optimizer makes a join (phi) of extended 8/16-bit values and constants a 16-bit one. Its copies there write
// half a register and leave the other half as it was, but the back end takes that half for 0 and drops the masks after it:
// a division by such a value read whatever the register had held, even another shader's leftovers. The extended values go
// through the opaque min, so that the join stays a 32-bit one. NVAIR_NARROW_JOIN_FIX. (n83)
static unsigned hideNarrowJoins(LLVMModuleRef module, Gen &g) {
    std::vector<std::pair<LLVMValueRef, unsigned>> uses;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef phi = LLVMGetFirstInstruction(bb); phi && LLVMIsAPHINode(phi); phi = LLVMGetNextInstruction(phi)) {
                if (!isInt(LLVMTypeOf(phi), 32)) continue;
                for (unsigned i = 0, n = LLVMCountIncoming(phi); i < n; i++) {
                    LLVMValueRef v = LLVMGetIncomingValue(phi, i);
                    if (!LLVMIsAInstruction(v) || (LLVMGetInstructionOpcode(v) != LLVMZExt && LLVMGetInstructionOpcode(v) != LLVMSExt)) continue;
                    LLVMTypeRef from = LLVMTypeOf(LLVMGetOperand(v, 0));
                    if (isInt(from, 8) || isInt(from, 16)) uses.push_back({phi, i});
                }
            }
    if (uses.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    std::map<std::pair<LLVMValueRef, LLVMBasicBlockRef>, LLVMValueRef> hidden;  // a switch's cases that jump to the same join must bring the same value
    for (auto &u : uses) {
        LLVMBasicBlockRef from = LLVMGetIncomingBlock(u.first, u.second);
        LLVMValueRef &value = hidden[{u.first, from}];
        if (!value) {
            LLVMPositionBuilderBefore(b, LLVMGetBasicBlockTerminator(from));
            value = g.opaqueMin(b, LLVMGetIncomingValue(u.first, u.second), g.c32(~0u));
        }
        LLVMSetOperand(u.first, u.second, value);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)uses.size();
}

// ---- arithmetic on 3-lane vectors of 8- and 16-bit integers ---------------------------------------------------------
// Lane z of a 3-lane 8/16-bit vector, beside the back end's undefined padding lane, came out wrong: integer arithmetic
// on such vectors is done lane by lane. NVAIR_ODD_VECTOR_FIX. (n33)
static unsigned scalarizeOddVectors(LLVMModuleRef module, Gen &g) {
    enum { kAdd = 8, kSub = 10, kMul = 12, kShl = 20, kLShr = 21, kAShr = 22, kAnd = 23, kOr = 24, kXor = 25 };
    std::vector<LLVMValueRef> ops;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int op = LLVMGetInstructionOpcode(inst);
                if (op != kAdd && op != kSub && op != kMul && op != kShl && op != kLShr && op != kAShr && op != kAnd && op != kOr && op != kXor &&
                    op != LLVMUDiv && op != LLVMSDiv && op != LLVMURem && op != LLVMSRem)
                    continue;
                LLVMTypeRef t = LLVMTypeOf(inst);
                if (LLVMGetTypeKind(t) != LLVMVectorTypeKind || LLVMGetVectorSize(t) != 3) continue;
                LLVMTypeRef e = LLVMGetElementType(t);
                if (LLVMGetTypeKind(e) != LLVMIntegerTypeKind || LLVMGetIntTypeWidth(e) > 16) continue;
                ops.push_back(inst);
            }
    if (ops.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (LLVMValueRef inst : ops) {
        int op = LLVMGetInstructionOpcode(inst);
        LLVMPositionBuilderBefore(b, inst);
        LLVMValueRef x = LLVMGetOperand(inst, 0), y = LLVMGetOperand(inst, 1), r = LLVMGetUndef(LLVMTypeOf(inst));
        for (unsigned i = 0; i < 3; i++) {
            LLVMValueRef xi = LLVMBuildExtractElement(b, x, g.c32(i), ""), yi = LLVMBuildExtractElement(b, y, g.c32(i), ""), v;
            switch (op) {
            case kAdd: v = LLVMBuildAdd(b, xi, yi, ""); break;
            case kSub: v = LLVMBuildSub(b, xi, yi, ""); break;
            case kMul: v = LLVMBuildMul(b, xi, yi, ""); break;
            case kShl: v = LLVMBuildShl(b, xi, yi, ""); break;
            case kLShr: v = LLVMBuildLShr(b, xi, yi, ""); break;
            case kAShr: v = LLVMBuildAShr(b, xi, yi, ""); break;
            case kAnd: v = LLVMBuildAnd(b, xi, yi, ""); break;
            case kOr: v = LLVMBuildOr(b, xi, yi, ""); break;
            case kXor: v = LLVMBuildXor(b, xi, yi, ""); break;
            case LLVMUDiv: v = LLVMBuildUDiv(b, xi, yi, ""); break;
            case LLVMSDiv: v = LLVMBuildSDiv(b, xi, yi, ""); break;
            case LLVMURem: v = LLVMBuildURem(b, xi, yi, ""); break;
            default: v = LLVMBuildSRem(b, xi, yi, ""); break;
            }
            r = LLVMBuildInsertElement(b, r, v, g.c32(i), "");
        }
        LLVMReplaceAllUsesWith(inst, r);
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)ops.size();
}

// ---- simd_shuffle_rotate_up/_down and simd_shuffle_and_fill_up/_down ---------------------------------------------------
// The plugin makes all four the shuffle's butterfly mode, which is simd_shuffle_xor (with the filling value as the mask): a
// rotation by 1 gave lanes 1 0 3 2, a fill any lane. Here they are made of simd_shuffle: with a lane's place in its row of
// `modulo` lanes (a rotation's row is the whole group), the value is from the place `distance` lower (up) or higher (down)
// in the row, going round; past the row's end a fill takes it from the filling data. NVAIR_ROTATE_FIX. (n72)
enum { kGroupLanes = 32 };  // the plugin's threads_per_simdgroup
// The quad-group ones, of which the plugin has only quad_shuffle_xor, are the same in a row of the lane's quad (lanes 4k to
// 4k + 3, in a kernel and in a fragment function: n81): quad_shuffle_up/_down are fills with the thread's own data,
// quad_shuffle and quad_broadcast the lane of that number in the quad. NVAIR_ROTATE_FIX too. (n81)
enum LaneMove { kLaneRotate, kLaneFill, kLaneShift, kLanePick };
static const struct { const char *name; bool up; LaneMove move; bool quad; } kLaneMoves[] = {
    {"air.simd_shuffle_rotate_up.", true, kLaneRotate, false}, {"air.simd_shuffle_rotate_down.", false, kLaneRotate, false},
    {"air.simd_shuffle_and_fill_up.", true, kLaneFill, false}, {"air.simd_shuffle_and_fill_down.", false, kLaneFill, false},
    {"air.quad_shuffle_rotate_up.", true, kLaneRotate, true}, {"air.quad_shuffle_rotate_down.", false, kLaneRotate, true},
    {"air.quad_shuffle_and_fill_up.", true, kLaneFill, true}, {"air.quad_shuffle_and_fill_down.", false, kLaneFill, true},
    {"air.quad_shuffle_up.", true, kLaneShift, true}, {"air.quad_shuffle_down.", false, kLaneShift, true},
    {"air.quad_shuffle.", false, kLanePick, true}, {"air.quad_broadcast.", false, kLanePick, true},
};
static unsigned moveLanes(LLVMModuleRef module, Gen &g) {
    if (LLVMValueRef size = LLVMGetNamedFunction(module, "air.get_simdgroup_size.i16"))  // the modulo of a fill without one
        if (isInt(LLVMGetReturnType(LLVMGetElementType(LLVMTypeOf(size))), 16))
            for (LLVMValueRef call : callsTo(size, 0)) LLVMReplaceAllUsesWith(call, LLVMConstInt(g.i16, kGroupLanes, 0)), LLVMInstructionEraseFromParent(call);
    unsigned moved = 0;
    LLVMBuilderRef b = nullptr;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        for (const auto &move : kLaneMoves) {
            if (!startsWith(name, move.name) || !LLVMIsDeclaration(f)) continue;
            LLVMTypeRef type = LLVMGetReturnType(LLVMGetElementType(LLVMTypeOf(f))), params[2] = {type, g.i16};
            char shuffleName[128];
            snprintf(shuffleName, sizeof shuffleName, "air.simd_shuffle.%s", name + strlen(move.name));
            bool fills = move.move == kLaneFill;
            for (LLVMValueRef call : callsTo(f, fills ? 4 : 2)) {
                LLVMValueRef data = LLVMGetOperand(call, 0), distance = LLVMGetOperand(call, fills ? 2 : 1);
                if (LLVMTypeOf(data) != type || !isInt(LLVMTypeOf(distance), 16)) break;
                if (!b) b = LLVMCreateBuilderInContext(g.context);
                LLVMPositionBuilderBefore(b, call);
                LLVMValueRef shuffle = g.intrinsic(shuffleName, type, params, 2);
                LLVMValueRef lane = LLVMBuildCall(b, g.intrinsic("llvm.nvvm.read.sreg.lane.id", g.i32, nullptr, 0), nullptr, 0, "");
                if (move.move == kLanePick) {  // the quad's first lane + the number
                    LLVMValueRef number = LLVMBuildAnd(b, LLVMBuildZExt(b, distance, g.i32, ""), g.c32(3), "");
                    LLVMValueRef args[2] = {data, LLVMBuildTrunc(b, LLVMBuildOr(b, LLVMBuildAnd(b, lane, g.c32(~3u), ""), number, ""), g.i16, "")};
                    LLVMReplaceAllUsesWith(call, LLVMBuildCall(b, shuffle, args, 2, ""));
                    LLVMInstructionEraseFromParent(call);
                    moved++;
                    continue;
                }
                LLVMValueRef row = fills ? LLVMBuildZExt(b, LLVMGetOperand(call, 3), g.i32, "") : g.c32(move.quad ? 4 : kGroupLanes);
                LLVMValueRef place = LLVMBuildURem(b, move.quad ? LLVMBuildAnd(b, lane, g.c32(3), "") : lane, row, ""), way = LLVMBuildURem(b, LLVMBuildZExt(b, distance, g.i32, ""), row, "");
                LLVMValueRef from = LLVMBuildAdd(b, place, move.up ? LLVMBuildSub(b, row, way, "") : way, "");  // 0 to 2 * row - 1
                LLVMValueRef roundOnce = LLVMBuildICmp(b, LLVMIntUGE, from, row, "");
                LLVMValueRef wrapped = LLVMBuildSelect(b, roundOnce, LLVMBuildSub(b, from, row, ""), from, "");
                LLVMValueRef source = LLVMBuildTrunc(b, LLVMBuildAdd(b, LLVMBuildSub(b, lane, place, ""), wrapped, ""), g.i16, "");
                LLVMValueRef args[2] = {data, source}, result = LLVMBuildCall(b, shuffle, args, 2, "");
                if (move.move != kLaneRotate) {  // up: not gone round = from the filling; down: gone round. A shift: its own data
                    args[0] = LLVMGetOperand(call, 1);
                    LLVMValueRef filling = fills ? LLVMBuildCall(b, shuffle, args, 2, "") : data;
                    result = LLVMBuildSelect(b, roundOnce, move.up ? result : filling, move.up ? filling : result, "");
                }
                LLVMReplaceAllUsesWith(call, result);
                LLVMInstructionEraseFromParent(call);
                moved++;
            }
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return moved;
}

// ---- Quad-group attributes --------------------------------------------------------------------------------------------
// The plugin doesn't know them: it crashed or refused the function. The function works the values out itself: the lane & 3, 8
// quads for each SIMD group before + the lane / 4, and the threads of the threadgroup / 4, rounded up. It reads the group's size
// where the plugin reads it for threads_per_threadgroup and, for the size of a group that isn't at the grid's edge,
// dispatch_threads_per_threadgroup: in the driver's constants. The plugin skips an argument that is marked as unused. Only a
// quad's number needs one, for the number of the SIMD group, unless the function has that already. NVAIR_QUAD_ARGUMENTS. (n81)
static unsigned answerQuadArguments(LLVMModuleRef module, Gen &g) {
    enum Value { kPlace, kNumber, kCount, kFullCount };
    enum { kDriverConstants = 1, kGroupSize = 0x6f0, kFullGroupSize = 0x730 };  // the bank, and where x, y and z are in it
    static const struct { const char *name; Value value; } kAttributes[] = {
        {"air.thread_index_in_quadgroup", kPlace}, {"air.quadgroup_index_in_threadgroup", kNumber},
        {"air.quadgroups_per_threadgroup", kCount}, {"air.dispatch_quadgroups_per_threadgroup", kFullCount}};
    static const char kGroupNumber[] = "air.simdgroup_index_in_threadgroup";
    auto string = [&](const char *t) { return LLVMMDStringInContext(g.context, t, (unsigned)strlen(t)); };
    auto isNumber = [](LLVMValueRef param) { return isInt(LLVMTypeOf(param), 32) || isInt(LLVMTypeOf(param), 16); };
    unsigned answered = 0;
    for (const char *list : {"air.kernel", "air.fragment"}) {
        std::vector<LLVMValueRef> entries(LLVMGetNamedMetadataNumOperands(module, list));
        if (entries.empty()) continue;
        LLVMGetNamedMetadataOperands(module, list, entries.data());
        for (LLVMValueRef entry : entries) {
            std::vector<LLVMValueRef> parts = metadataOperands(entry);
            LLVMValueRef f = parts.empty() ? nullptr : parts[0], group = nullptr;  // the parameter with the SIMD group's number
            if (!f || LLVMIsDeclaration(f) || !LLVMGetFirstBasicBlock(f) || parts.size() < 3 || !metadataOf(parts[2])) continue;
            struct Quad { unsigned index; LLVMValueRef param; Value value; std::vector<LLVMValueRef> fields; };
            std::vector<Quad> quads;
            std::vector<LLVMValueRef> args = metadataOperands(parts[2]);
            for (unsigned a = 0; a < args.size(); a++) {
                std::vector<LLVMValueRef> fields = metadataOperands(args[a]);
                if (fields.size() < 2 || !LLVMIsAConstantInt(fields[0]) || LLVMConstIntGetZExtValue(fields[0]) >= LLVMCountParams(f)) continue;
                LLVMValueRef param = LLVMGetParam(f, (unsigned)LLVMConstIntGetZExtValue(fields[0]));
                if (!isNumber(param)) continue;
                if (isString(fields[1], kGroupNumber)) group = param;
                for (const auto &known : kAttributes) if (isString(fields[1], known.name)) quads.push_back({a, param, known.value, fields});
            }
            if (quads.empty()) continue;
            LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
            LLVMPositionBuilderBefore(b, LLVMGetFirstInstruction(LLVMGetEntryBasicBlock(f)));
            for (Quad &q : quads) {
                const bool is32 = isInt(LLVMTypeOf(q.param), 32);
                LLVMValueRef value, first = nullptr;  // first: where this argument goes in as the SIMD group's number
                if (q.value == kCount || q.value == kFullCount) {
                    LLVMTypeRef types[] = {g.i32, g.i32};
                    LLVMValueRef load = g.intrinsic("llvm.nvvm.load.cbank.i32", g.i32, types, 2), threads = nullptr;
                    for (unsigned axis = 0; axis < 3; axis++) {
                        LLVMValueRef place[] = {g.c32(kDriverConstants), g.c32((q.value == kCount ? kGroupSize : kFullGroupSize) + 4 * axis)};
                        LLVMValueRef size = LLVMBuildCall(b, load, place, 2, "");
                        threads = threads ? LLVMBuildMul(b, threads, size, "") : size;
                    }
                    value = LLVMBuildLShr(b, LLVMBuildAdd(b, threads, g.c32(3), ""), g.c32(2), "");
                } else {
                    LLVMValueRef lane = LLVMBuildCall(b, g.intrinsic("llvm.nvvm.read.sreg.lane.id", g.i32, nullptr, 0), nullptr, 0, "");
                    value = q.value == kPlace ? LLVMBuildAnd(b, lane, g.c32(3), "") : LLVMBuildLShr(b, lane, g.c32(2), "");
                }
                if (q.value == kNumber && !strcmp(list, "air.kernel")) {
                    LLVMValueRef from = group ? group : q.param, wide = isInt(LLVMTypeOf(from), 32) ? from : LLVMBuildZExt(b, from, g.i32, "");
                    LLVMValueRef before = LLVMBuildMul(b, wide, g.c32(kGroupLanes / 4), "");
                    value = LLVMBuildAdd(b, before, value, "");
                    if (!group) first = wide == from ? before : wide;
                }
                LLVMReplaceAllUsesWith(q.param, is32 ? value : LLVMBuildTrunc(b, value, LLVMTypeOf(q.param), ""));
                if (first) {
                    LLVMSetOperand(first, 0, q.param);  // which the line above replaced too
                    group = q.param;
                    q.fields[1] = string(kGroupNumber);
                } else {
                    q.fields.push_back(string("air.arg_unused"));
                }
                LLVMValueRef argument = LLVMMDNodeInContext(g.context, q.fields.data(), (unsigned)q.fields.size());
                mdNodeReplaceOperand(metadataOf(parts[2]), q.index, metadataOf(argument));
                answered++;
            }
            LLVMDisposeBuilder(b);
        }
    }
    return answered;
}

// ---- SIMD-group functions from the hardware's vote --------------------------------------------------------------------
// The plugin has no SIMD-group reduction, ballot, vote or broadcast_first, though Kepler has VOTE: which lanes are here.
// Its back end can't be asked for one, so a vote is written as a shuffle no shader gets from the plugin (lane kVoteLane,
// lane mask kVoteMask) and made VOTE.ANY in the finished code (swapVotes). Each has a number of its own: two equal ones
// in both branches of an if would be merged before it. The rest is built from the mask and shuffles. Without the way
// into the finished code the functions stay unanswered. simd_is_helper_thread is the register SR_THREAD_KILL, which the
// plugin can't read either: a fragment function reads ctaid.z in its place, a kernel's register. The quad-group ones are
// the same with the four lanes of the lane's quad (4k to 4k + 3) and a 16-bit vote. NVAIR_SIMD_GROUPS. (n71, n81)
enum : unsigned { kVoteLane = 21, kVoteMask = 0x0a1f, kVoteNumber = 0x51070000 };
static bool votesCanBeSwapped;
static thread_local unsigned votesMade, helperReads;

struct SimdGroup {
    Gen &g;
    LLVMValueRef f;  // the body being built, at g.b
    bool quad;       // a quad-group function: the same in the lane's quad, lanes 4k to 4k + 3, with places and masks of 4
    LLVMValueRef groupLane() { return g.call(g.intrinsic("llvm.nvvm.read.sreg.lane.id", g.i32, nullptr, 0), nullptr, 0); }
    LLVMValueRef shuffle(LLVMValueRef value, LLVMValueRef from, unsigned mask = 31) {
        LLVMTypeRef params[4] = {g.i32, g.i32, g.i32, g.i32};
        LLVMValueRef args[4] = {g.c32(0), value, from, g.c32(mask)};
        return g.call(g.intrinsic("llvm.nvvm.shfl.i32", g.i32, params, 4), args, 4);
    }
    LLVMValueRef first() { return LLVMBuildAnd(g.b, groupLane(), g.c32(~3u), ""); }  // of the quad
    LLVMValueRef lane() { return quad ? LLVMBuildAnd(g.b, groupLane(), g.c32(3), "") : groupLane(); }
    LLVMValueRef from(LLVMValueRef value, LLVMValueRef place) { return shuffle(value, quad ? LLVMBuildAdd(g.b, first(), place, "") : place); }
    LLVMValueRef vote() {
        LLVMValueRef all = shuffle(LLVMBuildXor(g.b, groupLane(), g.c32(kVoteNumber + votesMade++), ""), g.c32(kVoteLane), kVoteMask);
        return quad ? LLVMBuildAnd(g.b, LLVMBuildLShr(g.b, all, first(), ""), g.c32(15), "") : all;
    }
    LLVMBasicBlockRef block() { return LLVMAppendBasicBlockInContext(g.context, f, ""); }
    LLVMValueRef phi(LLVMTypeRef type, LLVMValueRef a, LLVMBasicBlockRef fromA, LLVMValueRef b, LLVMBasicBlockRef fromB) {
        LLVMValueRef p = LLVMBuildPhi(g.b, type, ""), values[2] = {a, b};
        LLVMBasicBlockRef blocks[2] = {fromA, fromB};
        LLVMAddIncoming(p, values, blocks, b ? 2 : 1);
        return p;
    }
    // the lanes of `active` where c is true: those that take the branch, or all but those that don't
    LLVMValueRef ballot(LLVMValueRef c, LLVMValueRef active) {
        LLVMBasicBlockRef yes = block(), no = block(), end = block();
        LLVMBuildCondBr(g.b, c, yes, no);
        LLVMPositionBuilderAtEnd(g.b, yes);
        LLVMValueRef with = vote();
        LLVMBuildBr(g.b, end);
        LLVMPositionBuilderAtEnd(g.b, no);
        LLVMValueRef without = LLVMBuildXor(g.b, active, vote(), "");
        LLVMBuildBr(g.b, end);
        LLVMPositionBuilderAtEnd(g.b, end);
        return phi(g.i32, with, yes, without, no);
    }
};

enum GroupOp { kGroupSum, kGroupProduct, kGroupMin, kGroupMax, kGroupAnd, kGroupOr, kGroupXor };
enum GroupLanes { kAllLanes, kLanesUpToThis, kLanesBeforeThis };
static const struct { const char *name; GroupOp op; GroupLanes lanes; } kReductions[] = {
    {"air.simd_sum.", kGroupSum, kAllLanes}, {"air.simd_product.", kGroupProduct, kAllLanes}, {"air.simd_min.", kGroupMin, kAllLanes},
    {"air.simd_max.", kGroupMax, kAllLanes}, {"air.simd_and.", kGroupAnd, kAllLanes}, {"air.simd_or.", kGroupOr, kAllLanes},
    {"air.simd_xor.", kGroupXor, kAllLanes}, {"air.simd_prefix_inclusive_sum.", kGroupSum, kLanesUpToThis},
    {"air.simd_prefix_inclusive_product.", kGroupProduct, kLanesUpToThis}, {"air.simd_prefix_exclusive_sum.", kGroupSum, kLanesBeforeThis},
    {"air.simd_prefix_exclusive_product.", kGroupProduct, kLanesBeforeThis},
};

// One 8-, 16- or 32-bit value of every lane in `active`, combined in 32 bits: a loop over the mask, the same turns for all lanes
static LLVMValueRef reduceLanes(SimdGroup &s, LLVMValueRef x, LLVMValueRef active, GroupOp op, GroupLanes lanes, bool isSigned) {
    Gen &g = s.g;
    LLVMBuilderRef b = g.b;
    LLVMTypeRef type = LLVMTypeOf(x), f32 = LLVMFloatTypeInContext(g.context);
    int kind = LLVMGetTypeKind(type);
    bool isFloat = kind == LLVMHalfTypeKind || kind == LLVMFloatTypeKind;
    LLVMTypeRef wide = isFloat ? f32 : g.i32;
    LLVMValueRef v = type == wide ? x : isFloat ? LLVMBuildFPExt(b, x, f32, "") : isSigned ? LLVMBuildSExt(b, x, g.i32, "") : LLVMBuildZExt(b, x, g.i32, "");
    LLVMValueRef bits = isFloat ? LLVMBuildBitCast(b, v, g.i32, "") : v, self = s.lane(), start;
    switch (op) {
        case kGroupProduct: start = isFloat ? LLVMConstReal(f32, 1) : g.c32(1); break;
        case kGroupMin: start = isFloat ? LLVMConstReal(f32, INFINITY) : g.c32(isSigned ? 0x7fffffff : ~0u); break;
        case kGroupMax: start = isFloat ? LLVMConstReal(f32, -INFINITY) : g.c32(isSigned ? 0x80000000 : 0); break;
        case kGroupAnd: start = g.c32(~0u); break;
        default: start = LLVMConstNull(wide); break;
    }
    LLVMBasicBlockRef before = LLVMGetInsertBlock(b), loop = s.block(), end = s.block();
    LLVMBuildBr(b, loop);
    LLVMPositionBuilderAtEnd(b, loop);
    LLVMValueRef left = s.phi(g.i32, active, before, nullptr, nullptr), sum = s.phi(wide, start, before, nullptr, nullptr);
    LLVMValueRef k = g.count32("cttz", left), y = s.from(bits, k), next = nullptr;
    if (isFloat) y = LLVMBuildBitCast(b, y, f32, "");
    int below = isFloat ? (int)kOrderedLess : isSigned ? LLVMIntSLT : LLVMIntULT, above = isFloat ? (int)kOrderedGreater : isSigned ? LLVMIntSGT : LLVMIntUGT;
    auto pick = [&](int predicate) {
        return LLVMBuildSelect(b, isFloat ? LLVMBuildFCmp(b, predicate, y, sum, "") : LLVMBuildICmp(b, predicate, y, sum, ""), y, sum, "");
    };
    switch (op) {
        case kGroupSum: next = isFloat ? LLVMBuildFAdd(b, sum, y, "") : LLVMBuildAdd(b, sum, y, ""); break;
        case kGroupProduct: next = isFloat ? LLVMBuildFMul(b, sum, y, "") : LLVMBuildMul(b, sum, y, ""); break;
        case kGroupMin: next = pick(below); break;
        case kGroupMax: next = pick(above); break;
        case kGroupAnd: next = LLVMBuildAnd(b, sum, y, ""); break;
        case kGroupOr: next = LLVMBuildOr(b, sum, y, ""); break;
        case kGroupXor: next = LLVMBuildXor(b, sum, y, ""); break;
    }
    if (lanes != kAllLanes) next = LLVMBuildSelect(b, LLVMBuildICmp(b, lanes == kLanesUpToThis ? LLVMIntULE : LLVMIntULT, k, self, ""), next, sum, "");
    LLVMValueRef rest = LLVMBuildAnd(b, left, LLVMBuildSub(b, left, g.c32(1), ""), "");
    LLVMAddIncoming(left, &rest, &loop, 1);
    LLVMAddIncoming(sum, &next, &loop, 1);
    LLVMBuildCondBr(b, LLVMBuildICmp(b, LLVMIntNE, rest, g.c32(0), ""), loop, end);
    LLVMPositionBuilderAtEnd(b, end);
    return type == wide ? next : isFloat ? LLVMBuildFPTrunc(b, next, type, "") : LLVMBuildTrunc(b, next, type, "");
}

// The value of the first active lane, in 32 bits
static LLVMValueRef firstLanes(SimdGroup &s, LLVMValueRef x, LLVMValueRef active) {
    Gen &g = s.g;
    LLVMTypeRef type = LLVMTypeOf(x), f32 = LLVMFloatTypeInContext(g.context);
    int kind = LLVMGetTypeKind(type);
    LLVMValueRef first = g.count32("cttz", active);
    if (kind == LLVMFloatTypeKind) return LLVMBuildBitCast(g.b, s.from(LLVMBuildBitCast(g.b, x, g.i32, ""), first), type, "");
    if (kind == LLVMHalfTypeKind) {
        LLVMValueRef y = s.from(LLVMBuildBitCast(g.b, LLVMBuildFPExt(g.b, x, f32, ""), g.i32, ""), first);
        return LLVMBuildFPTrunc(g.b, LLVMBuildBitCast(g.b, y, f32, ""), type, "");
    }
    if (type == g.i32) return s.from(x, first);
    return LLVMBuildTrunc(g.b, s.from(LLVMBuildZExt(g.b, x, g.i32, ""), first), type, "");
}

static bool groupValue(LLVMTypeRef type) {
    if (LLVMGetTypeKind(type) == LLVMVectorTypeKind) type = LLVMGetElementType(type);
    int kind = LLVMGetTypeKind(type);
    return kind == LLVMFloatTypeKind || kind == LLVMHalfTypeKind || isInt(type, 8) || isInt(type, 16) || isInt(type, 32);
}

// The result of the call, or null: not one of these. Nothing is built then.
static LLVMValueRef buildGroupFunction(SimdGroup &s, const char *name, LLVMTypeRef result) {
    Gen &g = s.g;
    LLVMBuilderRef b = g.b;
    unsigned count = LLVMCountParams(s.f);
    LLVMValueRef x = count == 1 ? LLVMGetParam(s.f, 0) : nullptr;
    unsigned voteBits = s.quad ? 16 : 64;  // simd_vote's and quad_vote's type; their names: air.simd_ballot.i64, air.quad_ballot
    bool truth = x && isInt(LLVMTypeOf(x), 1), mask = x && isInt(LLVMTypeOf(x), voteBits), votes = isInt(result, voteBits);
    auto is = [&](const char *function, bool vote = false) {
        size_t length = strlen(function);
        return !strncmp(name + 9, function, length) && !strcmp(name + 9 + length, vote && !s.quad ? ".i64" : "");
    };
    auto wide = [&](LLVMValueRef v) { return s.quad ? LLVMBuildTrunc(b, v, g.i16, "") : g.wide(v); };
    LLVMValueRef all = g.c32(s.quad ? 15 : ~0u);
    if (is("active_threads_mask", true) && !count && votes) return wide(s.vote());
    if (is("is_first") && !count && isInt(result, 1)) return LLVMBuildICmp(b, LLVMIntEQ, s.lane(), g.count32("cttz", s.vote()), "");
    if (is("is_helper_thread") && !count && isInt(result, 1) && !LLVMGetNamedMetadataNumOperands(g.module, "air.kernel")) {
        helperReads++;
        return LLVMBuildICmp(b, LLVMIntNE, g.call(g.intrinsic("llvm.nvvm.read.sreg.ctaid.z", g.i32, nullptr, 0), nullptr, 0), g.c32(0), "");
    }
    if (is("ballot", true) && truth && votes) return wide(s.ballot(x, s.vote()));
    if (is("any") && truth && isInt(result, 1)) return LLVMBuildICmp(b, LLVMIntNE, s.ballot(x, s.vote()), g.c32(0), "");
    if (is("all") && truth && isInt(result, 1)) {
        LLVMValueRef active = s.vote();
        return LLVMBuildICmp(b, LLVMIntEQ, s.ballot(x, active), active, "");
    }
    // simd_vote's any() and all() look at the group's 32 bits, not at which threads are active; the higher bits are undefined
    // (quad_vote: the four low bits)
    LLVMValueRef low = !mask ? nullptr : s.quad ? LLVMBuildAnd(b, LLVMBuildZExt(b, x, g.i32, ""), all, "") : g.lo(x);
    if (is("vote_any", true) && mask && isInt(result, 1)) return LLVMBuildICmp(b, LLVMIntNE, low, g.c32(0), "");
    if (is("vote_all", true) && mask && isInt(result, 1)) return LLVMBuildICmp(b, LLVMIntEQ, low, all, "");
    if (!x || LLVMTypeOf(x) != result || !groupValue(result)) return nullptr;
    const char *type = nullptr;
    int reduction = -1;
    for (int i = 0; i < (int)(sizeof kReductions / sizeof *kReductions); i++)
        if (startsWith(name + 9, kReductions[i].name + 9)) reduction = i, type = name + strlen(kReductions[i].name);
    if (reduction < 0 && !startsWith(name + 9, "broadcast_first.")) return nullptr;
    bool isSigned = type && type[0] == 's';
    LLVMValueRef active = s.vote();
    auto one = [&](LLVMValueRef v) {
        return reduction < 0 ? firstLanes(s, v, active) : reduceLanes(s, v, active, kReductions[reduction].op, kReductions[reduction].lanes, isSigned);
    };
    if (LLVMGetTypeKind(result) != LLVMVectorTypeKind) return one(x);
    LLVMValueRef r = LLVMGetUndef(result);
    for (unsigned i = 0; i < LLVMGetVectorSize(result); i++) r = LLVMBuildInsertElement(b, r, one(LLVMBuildExtractElement(b, x, g.c32(i), "")), g.c32(i), "");
    return r;
}

static unsigned buildGroupFunctions(LLVMModuleRef module, Gen &g) {
    if (!votesCanBeSwapped) return 0;
    std::vector<LLVMValueRef> functions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        if ((startsWith(LLVMGetValueName(f), "air.simd_") || startsWith(LLVMGetValueName(f), "air.quad_")) && LLVMIsDeclaration(f) && LLVMGetFirstUse(f))
            functions.push_back(f);  // both prefixes have 9 characters
    unsigned built = 0;
    for (LLVMValueRef f : functions)
        for (LLVMValueRef call : callsTo(f)) {  // a body for each call: its votes have their own numbers
            LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(f));
            LLVMValueRef body = LLVMAddFunction(module, "nvair.simd", type);
            g.b = LLVMCreateBuilderInContext(g.context);
            SimdGroup s = {g, body, startsWith(LLVMGetValueName(f), "air.quad_")};
            LLVMPositionBuilderAtEnd(g.b, s.block());
            LLVMValueRef r = buildGroupFunction(s, LLVMGetValueName(f), LLVMGetReturnType(type));
            if (r) LLVMBuildRet(g.b, r);
            LLVMDisposeBuilder(g.b), g.b = nullptr;
            if (!r) { LLVMDeleteFunction(body); break; }
            markInline(g.context, body);
            LLVMSetOperand(call, LLVMGetNumOperands(call) - 1, body);  // the callee is the last operand
            built++;
        }
    return built;
}

// NVIDIA's back end takes a vote for an ordinary instruction and unrolls a loop around it when it can work out the number of
// turns, odd turns first: lanes with different numbers of turns then vote in each other's. So the way out of such a loop
// depends on a vote too, which is never 0. Not for loops that all lanes leave in the same turn. NVAIR_VOTE_LOOPS. (n92, i112)
static LLVMValueRef countedPhi(LLVMValueRef v) {  // the join behind a counter, before or after its step
    while (LLVMIsAInstruction(v) && !LLVMIsAPHINode(v) && LLVMGetNumOperands(v) && !LLVMIsACallInst(v) && !LLVMIsALoadInst(v))
        v = LLVMGetOperand(v, LLVMIsAConstantInt(LLVMGetOperand(v, 0)) && LLVMGetNumOperands(v) > 1);
    return LLVMIsAPHINode(v);
}
static bool sameTurnsForAll(LLVMValueRef condition) {  // a counter from a constant to a constant
    if (!LLVMIsAICmpInst(condition)) return true;  // no number of turns to work out
    LLVMValueRef a = LLVMGetOperand(condition, 0), b = LLVMGetOperand(condition, 1);
    LLVMValueRef counter = countedPhi(a) ? countedPhi(a) : countedPhi(b);
    if (!counter || (!LLVMIsAConstantInt(a) && !LLVMIsAConstantInt(b))) return false;
    for (unsigned i = 0; i < LLVMCountIncoming(counter); i++) {
        LLVMValueRef from = LLVMGetIncomingValue(counter, i);
        if (!LLVMIsAConstantInt(from) && countedPhi(from) != counter) return false;
    }
    return true;
}
static unsigned keepTurnsTogether(Gen &g) {
    LLVMValueRef shuffle = LLVMGetNamedFunction(g.module, "llvm.nvvm.shfl.i32");
    std::map<LLVMValueRef, std::vector<LLVMValueRef>> votes;  // by function
    if (shuffle)
        for (LLVMValueRef call : callsTo(shuffle, 4))
            if (LLVMGetOperand(call, 3) == g.c32(kVoteMask)) votes[LLVMGetBasicBlockParent(LLVMGetInstructionParent(call))].push_back(call);
    std::map<LLVMValueRef, bool> waysOut;  // the branches, and whether they leave when their condition is true
    for (auto &entry : votes) {
        const Flow flow(entry.first);
        const size_t count = flow.next.size();
        std::vector<std::vector<unsigned>> previous(count);
        for (unsigned i = 0; i < count; i++)
            for (unsigned to : flow.next[i]) previous[to].push_back(i);
        for (LLVMValueRef vote : entry.second) {
            const unsigned block = flow.of(vote);
            for (std::vector<bool> inside(count, true); inside[block];) {  // from the outermost loop around it to the innermost
                const std::vector<bool> after = reached(flow.next, block, inside), before = reached(previous, block, inside);
                if (!after[block]) break;
                std::vector<bool> loop(count), inner(count);
                for (unsigned i = 0; i < count; i++) inner[i] = loop[i] = after[i] && before[i];
                for (auto &b : flow.number) {
                    if (!loop[b.second]) continue;
                    for (unsigned from : previous[b.second]) inner[b.second] = inner[b.second] && loop[from];  // without the block it starts with
                    LLVMValueRef end = LLVMGetBasicBlockTerminator(b.first);
                    if (LLVMGetInstructionOpcode(end) != kOpBr || !LLVMIsConditional(end) || sameTurnsForAll(LLVMGetCondition(end))) continue;
                    const bool first = loop[flow.next[b.second][0]], second = loop[flow.next[b.second][1]];
                    if (first != second) waysOut[end] = second;
                }
                if (inner == loop) break;
                inside = inner;
            }
        }
    }
    for (auto &way : waysOut) {
        LLVMBuilderRef b = g.b = LLVMCreateBuilderInContext(g.context);
        LLVMPositionBuilderBefore(b, way.first);
        SimdGroup s = {g, nullptr, false};
        LLVMValueRef nobody = LLVMBuildICmp(b, LLVMIntEQ, s.vote(), g.c32(0), ""), condition = LLVMGetCondition(way.first);
        LLVMSetCondition(way.first, way.second ? LLVMBuildOr(b, condition, nobody, "") : LLVMBuildAnd(b, condition, LLVMBuildNot(b, nobody, ""), ""));
        LLVMDisposeBuilder(b), g.b = nullptr;
    }
    return (unsigned)waysOut.size();
}

// SHFL.IDX $d, $s, kVoteLane, kVoteMask -> VOTE.ANY $d (of the predicate that is always true), and S2R $d, SR_CTAid.Z ->
// S2R $d, SR_THREAD_KILL: the join flag, the condition and the destination stay where they are, and each writes one 32-bit
// register. The driver tells the plugin which code to make (target data, second word): 0x300 for GK104, GK106 and GK107,
// 0x350 for GK110 and GK208, whose encodings are nouveau's (nv50_ir_emit_gk110.cpp); a piece of code has only one of them.
struct Swap { uint64_t kept, source, from, to; };
static const uint64_t kKept30 = 1ull << 4 | 15ull << 10 | 63ull << 14, kKept35 = 255ull << 2 | 15ull << 18 | 1ull << 22;
static const Swap kVoteSwaps[] = {{kKept30, 63ull << 20, 0x8c287c0054000365, 0x49c0000000700024}, {kKept35, 255ull << 10, 0x78b943e18a800002, 0x86cf1c0000000002}},
                  kHelperSwaps[] = {{kKept30, 0, 0x2c0000009c000004, 0x2c0000004c000004}, {kKept35, 0, 0x8640000013800002, 0x8640000009800002}};
static unsigned swapInstructions(uint8_t *code, size_t size, const Swap (&swaps)[2]) {
    unsigned swapped = 0;
    for (size_t at = 0; at + 8 <= size; at += 8)
        for (const Swap &swap : swaps) {
            uint64_t word;
            memcpy(&word, code + at, 8);
            if ((word & ~(swap.kept | swap.source)) != swap.from) continue;
            word = swap.to | (word & swap.kept);
            memcpy(code + at, &word, 8);
            swapped++;
            break;
        }
    return swapped;
}

typedef int (*BuildRequest)(void *, void *, void *, unsigned, void *, uint8_t **, size_t *, void *, void *, void *, void *, char **);
static BuildRequest buildRequest;
static int hookedBuildRequest(void *compiler, void *request, void *module, unsigned options, void *p, uint8_t **reply, size_t *size, void *o2, void *o3, void *o4, void *o5,
                              char **message) {
    votesMade = helperReads = lateRuns = 0;
    missingFunction.clear();
    int error = buildRequest(compiler, request, module, options, p, reply, size, o2, o3, o4, o5, message);
    if (!error && !missingFunction.empty()) {
        if (logging()) fprintf(stderr, "[nvair] refused: no code for %s\n", missingFunction.c_str());
        if (message) asprintf(message, "The Kepler backend does not support %s", missingFunction.c_str());  // as OCLP's wrapper says it
        return 1;
    }
    if (!error && reply && *reply && size) {
        unsigned votes = votesMade ? swapInstructions(*reply, *size, kVoteSwaps) : 0, reads = helperReads ? swapInstructions(*reply, *size, kHelperSwaps) : 0;
        if (logging() && (votesMade || helperReads)) fprintf(stderr, "[nvair] %u of %u vote(s) and %u of %u helper register read(s) put into the finished code\n", votes, votesMade, reads, helperReads);
    }
    return error;
}
// ---- textures that a branch chooses -----------------------------------------------------------------------------------
// The GPU looks up one texture for a quad. Where threads may have different ones, the back end makes a loop that takes them one
// after the other, but it takes a phi of values that all threads share (a handle is a load from the constant bank) for shared
// itself, also where each thread came through a branch of its own, as it does for atomics (n25). Without the loop the whole
// quad reads zeros. Such a texture or sampler is mixed with the thread's lane number and back, which shows that it isn't
// shared; no private slot, since helper threads can't rely on one (n73). Done in the last passes, whose functions have no
// parameters left; not if all threads go the same way at each branch before the phi. NVAIR_TEXTURE_JOIN_FIX. (n110)
static bool isConstantBankLoad(LLVMValueRef v) {
    LLVMValueRef callee = LLVMIsACallInst(v) ? calledFunction(v) : nullptr;
    return callee && startsWith(LLVMGetValueName(callee), "llvm.nvvm.load.cbank.");
}
static bool isPlainStep(LLVMValueRef v) {  // its result depends on its operands only
    return LLVMIsABinaryOperator(v) || LLVMIsACastInst(v) || LLVMIsACmpInst(v) || LLVMIsASelectInst(v) || LLVMIsAGetElementPtrInst(v) ||
           LLVMIsAExtractElementInst(v) || LLVMIsAInsertElementInst(v) || LLVMIsAExtractValueInst(v) || isConstantBankLoad(v);
}
static bool isSharedByAll(LLVMValueRef v, int depth = 12) {
    enum { kConstantSpace = 2 };
    if (LLVMIsAConstant(v)) return true;
    if (!depth || !LLVMIsAInstruction(v)) return false;
    if (LLVMIsALoadInst(v)) return LLVMGetPointerAddressSpace(LLVMTypeOf(LLVMGetOperand(v, 0))) == kConstantSpace && isSharedByAll(LLVMGetOperand(v, 0), depth - 1);
    if (!isPlainStep(v)) return false;
    for (unsigned i = 0, n = (unsigned)LLVMGetNumOperands(v); i < n; i++)
        if (!isSharedByAll(LLVMGetOperand(v, i), depth - 1)) return false;
    return true;
}
// The phis a value comes from; false if it comes from a lane number too, or from private memory, which the back end knows to differ
static const char kLaneNumber[] = "llvm.nvvm.read.sreg.lane.id";
static bool findJoins(LLVMValueRef v, std::set<LLVMValueRef> &joins, std::set<LLVMValueRef> &seen) {
    if (!LLVMIsAInstruction(v) || !seen.insert(v).second) return true;
    if (LLVMIsALoadInst(v) && !LLVMGetPointerAddressSpace(LLVMTypeOf(LLVMGetOperand(v, 0)))) return false;
    if (LLVMIsACallInst(v)) {
        LLVMValueRef callee = calledFunction(v);
        if (callee && !strcmp(LLVMGetValueName(callee), kLaneNumber)) return false;
    }
    if (LLVMIsAPHINode(v)) joins.insert(v);
    for (unsigned i = 0, n = (unsigned)LLVMGetNumOperands(v); i < n; i++)
        if (!findJoins(LLVMGetOperand(v, i), joins, seen)) return false;
    return true;
}
static unsigned fixTextureJoins(LLVMModuleRef module, Gen &g) {
    std::map<LLVMValueRef, std::vector<std::pair<LLVMValueRef, unsigned>>> chosen;  // by function: the calls, and which operand
    for (LLVMValueRef callee = LLVMGetFirstFunction(module); callee; callee = LLVMGetNextFunction(callee)) {
        const char *name = LLVMGetValueName(callee);
        if (!startsWith(name, "llvm.nvvm.sample.") && !startsWith(name, "llvm.nvvm.gather.") && !startsWith(name, "llvm.nvvm.txq.")) continue;
        for (LLVMValueRef call : callsTo(callee)) {
            LLVMValueRef f = LLVMGetBasicBlockParent(LLVMGetInstructionParent(call));
            if (LLVMCountParams(f)) continue;  // an earlier pass, or the library's body
            for (unsigned i = 0; i < 2 && i < LLVMGetNumArgOperands(call); i++)
                if (LLVMGetTypeKind(LLVMTypeOf(LLVMGetOperand(call, i))) == LLVMPointerTypeKind) chosen[f].push_back({call, i});
        }
    }
    unsigned fixed = 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    for (auto &entry : chosen) {
        const Flow flow(entry.first);
        std::vector<std::vector<unsigned>> previous(flow.next.size());
        std::vector<bool> parts(flow.next.size());  // the blocks that end in a branch which threads may take different ways
        for (unsigned i = 0; i < flow.next.size(); i++)
            for (unsigned to : flow.next[i]) previous[to].push_back(i);
        for (auto &block : flow.number) {
            LLVMValueRef end = LLVMGetBasicBlockTerminator(block.first);
            parts[block.second] = end && LLVMGetNumSuccessors(end) > 1 && !isSharedByAll(LLVMGetOperand(end, 0));
        }
        std::map<LLVMValueRef, bool> differs;
        for (auto &use : entry.second) {
            LLVMValueRef handle = LLVMGetOperand(use.first, use.second);
            std::set<LLVMValueRef> joins, seen;
            if (!findJoins(handle, joins, seen)) continue;
            bool differ = false;
            for (LLVMValueRef join : joins) {
                if (!differs.count(join)) {
                    const std::vector<bool> before = reached(previous, flow.of(join), std::vector<bool>(previous.size(), true));
                    bool &d = differs[join];
                    for (unsigned i = 0; i < before.size(); i++) d = d || (before[i] && parts[i]);
                }
                differ = differ || differs[join];
            }
            if (!differ) continue;
            LLVMPositionBuilderBefore(b, use.first);
            LLVMValueRef lane = LLVMBuildCall(b, g.intrinsic(kLaneNumber, g.i32, nullptr, 0), nullptr, 0, "");
            LLVMValueRef whole = LLVMBuildPtrToInt(b, handle, g.i64, "");
            LLVMValueRef mixed = g.opaqueMin(b, LLVMBuildXor(b, LLVMBuildTrunc(b, whole, g.i32, ""), lane, ""), g.c32(~0u));
            LLVMValueRef low = LLVMBuildZExt(b, LLVMBuildXor(b, mixed, lane, ""), g.i64, "");
            LLVMValueRef high = LLVMBuildAnd(b, whole, g.c64(~0ull << 32), "");
            LLVMSetOperand(use.first, use.second, LLVMBuildIntToPtr(b, LLVMBuildOr(b, high, low, ""), LLVMTypeOf(handle), ""));
            fixed++;
        }
    }
    LLVMDisposeBuilder(b);
    return fixed;
}

// A struct of eight single bytes is copied as one 64-bit number, read and written at places that can be any. Kepler has to do that in smaller pieces, and the
// plugin's own way of splitting it is broken. A read whose value is also kept in a thread's own variable crashes it. And a write of a number that comes from constant
// memory, a table of the program for one, stores only the first byte: the others come from registers that nobody has filled, or from the wrong places. 32-bit reads
// and writes at any place are right, so this makes two of each. NVAIR_UNALIGNED_WORDS. (n130)
static unsigned splitUnalignedWords(LLVMModuleRef module, Gen &g) {
    unsigned split = 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(g.context), i64 = LLVMInt64TypeInContext(g.context);
    LLVMValueRef one = g.c32(1), high = LLVMConstInt(i64, 32, 0);
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb), next; inst; inst = next) {
                next = LLVMGetNextInstruction(inst);
                const bool isLoad = LLVMIsALoadInst(inst);
                if ((!isLoad && !LLVMIsAStoreInst(inst)) || LLVMGetAlignment(inst) != 1) continue;
                LLVMValueRef value = isLoad ? inst : LLVMGetOperand(inst, 0), place = LLVMGetOperand(inst, isLoad ? 0 : 1);
                if (LLVMTypeOf(value) != i64) continue;
                LLVMPositionBuilderBefore(b, inst);
                LLVMValueRef low = LLVMBuildBitCast(b, place, LLVMPointerType(i32, LLVMGetPointerAddressSpace(LLVMTypeOf(place))), "");
                LLVMValueRef places[2] = {low, LLVMBuildGEP(b, low, &one, 1, "")}, halves[2];
                for (unsigned k = 0; k < 2; k++) {
                    LLVMValueRef access = isLoad ? LLVMBuildLoad(b, places[k], "") : LLVMBuildStore(b, LLVMBuildTrunc(b, k ? LLVMBuildLShr(b, value, high, "") : value, i32, ""), places[k]);
                    LLVMSetAlignment(access, 1);
                    LLVMSetVolatile(access, LLVMGetVolatile(inst));
                    if (isLoad) halves[k] = LLVMBuildZExt(b, access, i64, "");
                }
                if (isLoad) LLVMReplaceAllUsesWith(inst, LLVMBuildOr(b, halves[0], LLVMBuildShl(b, halves[1], high, ""), ""));
                LLVMInstructionEraseFromParent(inst);
                split++;
            }
    LLVMDisposeBuilder(b);
    return split;
}

// The back end keeps the value of a read and a later read of the same place, in a loop that also writes, in one register, although the write can be to that place:
// the earlier value then changes with the later read. Mostly where the loop can end early; in a buffer, in threadgroup memory and in a thread's own arrays. A
// volatile read gets a register of its own and is the same instruction, so the earlier read, which the loop doesn't repeat, is made volatile. In an own array only if
// the loop writes that array at a computed place: a volatile read keeps an array out of registers, and so does such a write. (fixPrivateConstantLoads has done the
// one-dimensional arrays of functions that know their position.) NVAIR_EARLIER_READ_FIX. (n131, n132)
namespace {
struct Blocks {  // a function's blocks by number, and where each can go
    std::map<LLVMBasicBlockRef, unsigned> number;
    std::vector<std::vector<unsigned>> next;
    explicit Blocks(LLVMValueRef f) {
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb)) number.emplace(bb, (unsigned)number.size());
        next.resize(number.size());
        for (auto &one : number) {
            LLVMValueRef end = LLVMGetBasicBlockTerminator(one.first);
            for (unsigned i = 0, n = end ? LLVMGetNumSuccessors(end) : 0; i < n; i++) next[one.second].push_back(number[LLVMGetSuccessor(end, i)]);
        }
    }
    // what can be reached from a block in one step or more without going through another one
    std::vector<bool> after(unsigned from, unsigned without) const {
        std::vector<bool> seen(next.size());
        std::vector<unsigned> open{from};
        while (!open.empty()) {
            const unsigned at = open.back();
            open.pop_back();
            for (unsigned to : next[at])
                if (to != without && !seen[to]) seen[to] = true, open.push_back(to);
        }
        return seen;
    }
};
}  // namespace
static LLVMValueRef ownArray(LLVMValueRef p, bool *computed = nullptr) {  // the variable of the thread's own that a pointer points into
    for (; LLVMIsAGetElementPtrInst(p) || LLVMIsABitCastInst(p); p = LLVMGetOperand(p, 0))
        for (int i = 1, n = LLVMGetNumOperands(p); computed && i < n; i++)
            if (!LLVMIsAConstantInt(LLVMGetOperand(p, i))) *computed = true;
    return LLVMIsAAllocaInst(p) ? p : nullptr;
}
static bool canWrite(LLVMValueRef inst, unsigned space) {
    if (LLVMIsAStoreInst(inst)) return LLVMGetPointerAddressSpace(LLVMTypeOf(LLVMGetOperand(inst, 1))) == space;
    if (!LLVMIsACallInst(inst)) return false;
    const char *name = LLVMGetValueName(LLVMGetCalledValue(inst));
    if (!strstr(name, "atomic") && strncmp(name, "llvm.mem", 8) && (!strncmp(name, "air.", 4) || !strncmp(name, "llvm.", 5))) return false;
    for (int i = 0, n = LLVMGetNumOperands(inst) - 1; i < n; i++) {
        LLVMTypeRef t = LLVMTypeOf(LLVMGetOperand(inst, i));
        if (LLVMGetTypeKind(t) == LLVMPointerTypeKind && LLVMGetPointerAddressSpace(t) == space) return true;
    }
    return false;
}
// A read of a texture can't be volatile: its value goes through one of the plugin's own operations that leave it as it is, another one for each read, since two that
// do the same with the same place would be one value again.
static bool opaqueCopyOf(LLVMValueRef user) {
    if (!LLVMIsACallInst(user) || LLVMGetNumOperands(user) != 3 || !LLVMIsAConstantInt(LLVMGetOperand(user, 1))) return false;
    const char *name = LLVMGetValueName(LLVMGetCalledValue(user));
    return !strncmp(name, "llvm.nvvm.min.", 14) || !strncmp(name, "llvm.nvvm.max.", 14);
}
static bool valueKept(LLVMValueRef read) {
    for (LLVMUseRef u = LLVMGetFirstUse(read); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (opaqueCopyOf(user)) continue;
        if (!LLVMIsAExtractElementInst(user)) return false;
        for (LLVMUseRef v = LLVMGetFirstUse(user); v; v = LLVMGetNextUse(v)) {
            LLVMValueRef copy = LLVMGetUser(v);
            if (LLVMIsABitCastInst(copy)) copy = LLVMGetFirstUse(copy) ? LLVMGetUser(LLVMGetFirstUse(copy)) : copy;
            if (!opaqueCopyOf(copy)) return false;
        }
    }
    return true;
}
static void keepValue(LLVMValueRef read, unsigned number, Gen &g) {
    static const struct { const char *name; unsigned bound; } copies[] = {
        {"llvm.nvvm.min.u.i32", ~0u}, {"llvm.nvvm.max.u.i32", 0}, {"llvm.nvvm.min.s.i32", 0x7fffffff}, {"llvm.nvvm.max.s.i32", 0x80000000}};
    const auto &copy = copies[number % 4];
    std::vector<std::pair<LLVMValueRef, unsigned>> users;
    for (LLVMUseRef u = LLVMGetFirstUse(read); u; u = LLVMGetNextUse(u))
        for (unsigned i = 0, n = LLVMGetNumOperands(LLVMGetUser(u)); i < n; i++)
            if (LLVMGetOperand(LLVMGetUser(u), i) == read) users.emplace_back(LLVMGetUser(u), i);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(g.context);
    LLVMPositionBuilderBefore(b, LLVMGetNextInstruction(read));
    LLVMTypeRef t = LLVMTypeOf(read), params[2] = {g.i32, g.i32};
    LLVMValueRef function = g.intrinsic(copy.name, g.i32, params, 2);
    auto one = [&](LLVMValueRef v) {
        LLVMTypeRef own = LLVMTypeOf(v);
        LLVMValueRef args[2] = {own == g.i32 ? v : LLVMBuildBitCast(b, v, g.i32, ""), g.c32(copy.bound)};
        LLVMValueRef c = LLVMBuildCall(b, function, args, 2, "");
        return own == g.i32 ? c : LLVMBuildBitCast(b, c, own, "");
    };
    LLVMValueRef value = read;
    if (LLVMGetTypeKind(t) != LLVMVectorTypeKind) value = one(read);
    else for (unsigned i = 0; i < LLVMGetVectorSize(t); i++) value = LLVMBuildInsertElement(b, value, one(LLVMBuildExtractElement(b, read, g.c32(i), "")), g.c32(i), "");
    for (auto &user : users) LLVMSetOperand(user.first, user.second, value);
    LLVMDisposeBuilder(b);
}
// a texture read at a place, as the plugin's library does it: of a read_write texture as it lies in memory, or through the texture unit (the null sampler is a buffer's)
static bool readsTexel(LLVMValueRef inst) {
    if (!LLVMIsACallInst(inst)) return false;
    const char *name = LLVMGetValueName(LLVMGetCalledValue(inst));
    LLVMTypeRef t = LLVMTypeOf(inst);
    if (LLVMGetTypeKind(t) == LLVMVectorTypeKind) t = LLVMGetElementType(t);
    if (!isInt(t, 32) && LLVMGetTypeKind(t) != LLVMFloatTypeKind) return false;
    return !strncmp(name, "llvm.nvvm.surface.load.", 23) || (!strncmp(name, "llvm.nvvm.sample.tex.", 21) && strstr(name, ".intcoord.") && !LLVMIsNull(LLVMGetOperand(inst, 1)));
}
static bool writesTexel(LLVMValueRef inst) { return LLVMIsACallInst(inst) && !strncmp(LLVMGetValueName(LLVMGetCalledValue(inst)), "llvm.nvvm.store.surface.", 24); }
static unsigned keepEarlierReads(LLVMModuleRef module, Gen &g) {
    unsigned kept = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        LLVMBasicBlockRef first = LLVMGetFirstBasicBlock(f);
        if (!first || !LLVMGetNextBasicBlock(first)) continue;
        std::unique_ptr<Blocks> blocks;
        // of reads of one place, those that one in a later loop repeats, where the loop leaves the earlier one out and has one of the writes
        auto earlier = [&](const std::vector<LLVMValueRef> &same, const std::set<LLVMBasicBlockRef> &writes) {
            std::vector<LLVMValueRef> result;
            if (same.size() < 2) return result;
            if (!blocks) blocks.reset(new Blocks(f));
            std::map<std::pair<unsigned, unsigned>, bool> known;
            for (LLVMValueRef early : same) {
                const unsigned from = blocks->number[LLVMGetInstructionParent(early)];
                for (LLVMValueRef late : same) {
                    const unsigned in = blocks->number[LLVMGetInstructionParent(late)];
                    if (in == from) continue;
                    auto found = known.emplace(std::make_pair(from, in), false);
                    if (found.second && blocks->after(from, ~0u)[in]) {
                        const std::vector<bool> turn = blocks->after(in, from);  // the loop around the later read that leaves the earlier one out
                        if (turn[in])
                            for (LLVMBasicBlockRef bb : writes) {
                                const unsigned w = blocks->number[bb];
                                if (turn[w] && blocks->after(w, from)[in]) { found.first->second = true; break; }
                            }
                    }
                    if (found.first->second) { result.push_back(early); break; }
                }
            }
            return result;
        };
        for (unsigned space : {0u, 1u, 3u}) {  // own, device, threadgroup
            // the reads by place: a place is a pointer, or the same step from the same place
            std::map<std::vector<const void *>, unsigned> places;
            std::function<unsigned(LLVMValueRef, int)> place = [&](LLVMValueRef p, int depth) {
                std::vector<const void *> key{p};
                if (depth && (LLVMIsAGetElementPtrInst(p) || LLVMIsABitCastInst(p))) {
                    key = {LLVMTypeOf(p), (const void *)(uintptr_t)place(LLVMGetOperand(p, 0), depth - 1)};
                    for (int i = 1, n = LLVMGetNumOperands(p); i < n; i++) key.push_back(LLVMGetOperand(p, i));
                }
                return places.emplace(key, (unsigned)places.size()).first->second;
            };
            std::map<unsigned, std::vector<LLVMValueRef>> reads;
            std::map<LLVMValueRef, std::set<LLVMBasicBlockRef>> writing;  // by the own array, or null for the other two
            for (LLVMBasicBlockRef bb = first; bb; bb = LLVMGetNextBasicBlock(bb))
                for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                    if (LLVMIsALoadInst(inst) && LLVMGetPointerAddressSpace(LLVMTypeOf(LLVMGetOperand(inst, 0))) == space) {
                        if (space || ownArray(LLVMGetOperand(inst, 0))) reads[place(LLVMGetOperand(inst, 0), 8)].push_back(inst);
                    } else if (space) {
                        if (canWrite(inst, space)) writing[nullptr].insert(bb);
                    } else if (LLVMIsAStoreInst(inst)) {
                        bool computed = false;
                        LLVMValueRef array = ownArray(LLVMGetOperand(inst, 1), &computed);
                        if (array && computed) writing[array].insert(bb);
                    }
                }
            if (writing.empty()) continue;
            for (auto &group : reads) {
                auto writes = writing.find(space ? nullptr : ownArray(LLVMGetOperand(group.second[0], 0)));
                if (writes == writing.end()) continue;
                for (LLVMValueRef early : earlier(group.second, writes->second)) if (!LLVMGetVolatile(early)) LLVMSetVolatile(early, 1), kept++;
            }
        }
        // textures: reads at the same place, of one texture or of two, since a handle that is loaded twice doesn't tell
        std::map<std::vector<const void *>, std::vector<LLVMValueRef>> texels;
        std::set<LLVMBasicBlockRef> writing;
        for (LLVMBasicBlockRef bb = first; bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (writesTexel(inst)) writing.insert(bb);
                if (!readsTexel(inst)) continue;
                std::vector<const void *> key{LLVMGetCalledValue(inst)};
                for (int i = 0, n = LLVMGetNumOperands(inst) - 1; i < n; i++)
                    if (LLVMGetTypeKind(LLVMTypeOf(LLVMGetOperand(inst, i))) != LLVMPointerTypeKind) key.push_back(LLVMGetOperand(inst, i));
                texels[key].push_back(inst);
            }
        unsigned number = 0;
        if (!writing.empty())
            for (auto &group : texels)
                for (LLVMValueRef early : earlier(group.second, writing)) if (!valueKept(early)) keepValue(early, number++, g), kept++;
    }
    return kept;
}

// OCLP's wrapper looks the plugin's entry points up by name
static void *hookedSymbol(void *handle, const char *name) {
    void *symbol = dlsym(handle, name);
    if (!symbol || strcmp(name, "MTLCompilerBuildRequestWithOptions")) return symbol;
    buildRequest = (BuildRequest)symbol;
    votesCanBeSwapped = canRefuse = true;
    return (void *)hookedBuildRequest;
}

// The module fixes, in the order they run (each counts what it rewrote; 0 = nothing to do). A null switch name: the
// fix reads its own switches. needsInlining: the fix calls bodies made internal and always_inline, inlined afterwards.
struct ModuleFix {
    const char *switchName;
    unsigned (*apply)(LLVMModuleRef, Gen &);
    const char *logFormat;
    bool needsInlining;
};
static const ModuleFix kModuleFixes[] = {
    {"NVAIR_QUAD_ARGUMENTS", answerQuadArguments, "[nvair] %u quad-group argument(s) worked out\n", false},
    {"NVAIR_ROTATE_FIX", moveLanes, "[nvair] %u SIMD-group rotation(s) and fill(s) made of shuffles\n", false},
    {"NVAIR_SIMD_GROUPS", buildGroupFunctions, "[nvair] %u SIMD-group function(s) built from votes\n", true},
    {"NVAIR_CALL_CHAIN_LOOP", rollCallChains, "[nvair] %u chain(s) of calls to a large function made loops\n", true},
    {"NVAIR_INLINE_ASM_FIX", [](LLVMModuleRef m, Gen &) { return dropUnusedInlineAsmCalls(m); }, "[nvair] %u inline asm call(s) dropped\n", false},
    {"NVAIR_TEXTURE_ARRAY_COPIES", readArraysNotCopies, "[nvair] %u copied array(s) of textures read from the argument\n", false},  // before the next two
    {"NVAIR_HELPER_ARRAYS_FIX", keepArraysInRegisters, "[nvair] %u small private array(s) kept in registers\n", false},  // before the next, which leaves casts
    {"NVAIR_ARRAY_STRUCT_FIX", unwrapArrayStructs, "[nvair] %u private array(s) in a struct (metal::array) made plain arrays\n", false},  // before the private-array fixes
    {"NVAIR_LARGE_CONSTANT_FIX", moveLargeConstants, "[nvair] %u constant pointer(s) made device pointers\n", false},  // before the hidden arguments
    {"NVAIR_TEXTURE_ATOMICS", lowerTextureAtomics, "[nvair] %u texture atomic(s) made global atomics\n", true},
    {"NVAIR_DEPTH_CHANNELS", fixDepthChannels, nullptr, false},
    {nullptr, fixTextureLevels, nullptr, false},  // NVAIR_TEXTURE_LEVELS, NVAIR_READ_WRITE_FORMATS
    {"NVAIR_CUBE_READ_LEVEL", fixCubeReadLevels, "[nvair] %u cube read body(ies) given the level's size and a mip-filtered sampler\n", false},
    {"NVAIR_CUBE_READ_FACE", fixCubeReadFaces, "[nvair] %u read(s) of a read_write cube given the face as the layer\n", false},
    {"NVAIR_ARRAY_LAYER_CLAMP", clampArrayLayers, "[nvair] %u texture-array layer(s) clamped at 0\n", false},
    {"NVAIR_BIAS_CLAMP", clampSampleBias, "[nvair] %u sample bias(es) clamped to [-16, 15.99]\n", false},
    {"NVAIR_POW_SIGN_FIX", fixNegativePowBases, "[nvair] %u fast pow / powr call(s) given |x|\n", false},
    {"NVAIR_LOCAL_CMPXCHG", fixLocalCompareExchange, "[nvair] %u threadgroup compare-exchange body(ies) given the store of the value found\n", false},
    {"NVAIR_SIGNED_BOOL_FIX", fixSignedBoolConversions, "[nvair] %u sign mask(s) taken out of signed-to-bool conversions\n", false},
    {"NVAIR_ATOMIC_JOIN_FIX", fixAtomicJoinOperands, "[nvair] %u atomic operand(s) from a branch join put through a private slot\n", false},
    {"NVAIR_PRIVATE_CONSTANT_LOAD_FIX", fixPrivateConstantLoads, "[nvair] %u constant-index private load(s) given an opaque index\n", false},
    {"NVAIR_ODD_VECTOR_FIX", scalarizeOddVectors, "[nvair] %u operation(s) on 3-lane 8/16-bit vectors done lane by lane\n", false},
    {"NVAIR_VECTOR_CONSTANT_FIX", scalarizeConstantLaneOps, "[nvair] %u and(s)/shift(s) of a 2/4-lane 8/16-bit vector by a constant done lane by lane\n", false},
    {"NVAIR_DIVISOR_ONE_FIX", guardDivisorOne, "[nvair] %u remainder(s) guarded for a divisor of 1\n", false},
    {"NVAIR_SEXT_DIVIDEND_FIX", hideSignExtendedDividends, "[nvair] %u unsigned division(s) of a sign-extended value given an opaque dividend\n", false},
    {"NVAIR_SUB_NOT_FIX", rewriteSubtractedNots, "[nvair] %u subtraction(s) of a bitwise not made x + (y + 1)\n", false},
    {"NVAIR_SHIFTED_BORROW_FIX", hideShiftedSubtrahends, "[nvair] %u 64-bit product(s) added to or compared with a constant made opaque\n", false},
    {"NVAIR_BOTH_EXTENSIONS_FIX", hideSecondExtensions, "[nvair] %u zero-extended value(s) that are also sign-extended made opaque\n", false},
    {"NVAIR_SATURATED_PRODUCT_FIX", hideSaturatedProducts, "[nvair] %u product(s) given to a saturating add/subtract through an opaque value\n", false},
    {"NVAIR_NARROW_VECTOR_FIX", scalarizeNarrowVectors, "[nvair] %u operation(s) on 2-4 lane 8/16-bit vectors done lane by lane\n", false},
    {"NVAIR_NARROW_DIVISION_FIX", widenNarrowDivisions, "[nvair] %u division(s)/remainder(s) of 8/16-bit values made 32-bit\n", false},
    {"NVAIR_NARROW_SHIFT_FIX", widenNarrowShifts, "[nvair] %u right shift(s) of 8/16-bit values made 32-bit\n", false},
    {"NVAIR_NARROW_COMPARE_FIX", widenNarrowCompares, "[nvair] %u compare(s) of 8/16-bit values made 32-bit\n", false},
    {"NVAIR_MAD_SAT_FIX", lowerMadSat, "[nvair] %u madsat call(s) given the adapter's own body\n", false},
    {"NVAIR_OVERFLOW_FIX", fixOverflowIntrinsics, "[nvair] %u overflow intrinsic(s) made plain arithmetic\n", false},
    {"NVAIR_INTRINSICS", [](LLVMModuleRef, Gen &g) { return defineMissingIntrinsics(g); }, "[nvair] %u intrinsic(s) given bodies\n", true},
    {"NVAIR_I64_FIX", fixWideInstructions, "[nvair] %u 64-bit instruction(s) rewritten\n", true},
    {"NVAIR_SAMPLER_STATE_FIX", fixSamplerStateWords, "[nvair] %u constexpr sampler(s) in the [2 x i64] form rewritten as i64\n", false},
    {"NVAIR_LANE_NUMBER_FIX", narrowLaneNumbers, "[nvair] %u 64-bit lane number(s) made 32-bit\n", false},
    {"NVAIR_THREADGROUP_BOOL_FIX", widenThreadgroupBools, "[nvair] %u threadgroup bool(s) widened to i8\n", false},
    {nullptr, fixGradientSamples, "[nvair] %u 3D / cube gradient sample(s) done at their level\n", false},  // NVAIR_GRADIENT_FIX, NVAIR_CUBE_GRADIENT_FIX
    {"NVAIR_NARROW_JOIN_FIX", hideNarrowJoins, "[nvair] %u extended 8/16-bit value(s) at branch joins made opaque\n", false},
    {"NVAIR_NARROW_MULTIPLY_FIX", hideNarrowProducts, "[nvair] %u product(s) of 16-bit factors given an opaque factor\n", false},
    {"NVAIR_FRAGMENT_LOAD_GUARD", guardFragmentLoads, "[nvair] %u fragment device load(s) kept from a negative index\n", false},
    {"NVAIR_DEMOTE_DISCARD", demoteDiscards, nullptr, true},
    {"NVAIR_HALF_CONSTANT_FIX", foldHalfVectorBitcasts, "[nvair] %u constant(s) with half vectors spelled as bitcasts rewritten\n", false},
    {"NVAIR_LARGE_COPY_LOOP", loopLargeCopies, "[nvair] %u large copy(ies) made word loops\n", true},
    {"NVAIR_FILL_WORDS", fillAndCopyByWords, "[nvair] %u fill(s) and copy(ies) done in words\n", true},  // after the one before
    {"NVAIR_UNALIGNED_WORDS", splitUnalignedWords, "[nvair] %u 64-bit read(s) and write(s) at any place made two\n", false},
    {"NVAIR_EARLIER_READ_FIX", keepEarlierReads, "[nvair] %u read(s) kept apart from a later one in a loop\n", false},
    {"NVAIR_NARROW_PRIVATE_ARRAY_FIX", widenNarrowPrivateArrays, "[nvair] %u private byte / halfword array(s) with masked loads (or on 32-bit words)\n", false},
    {"NVAIR_COUNT_ZERO_FIX", defineCountOfZero, "[nvair] %u clz/ctz call(s) made defined for 0\n", false},
    {"NVAIR_COMPARE_AT_LEVEL", compareAtLevels, "[nvair] %u depth comparison(s) at a level given a sampler that compares there\n", false},  // before the next two, for the rest
    {"NVAIR_COMPARE_GRADIENT_FIX", fixGradientCompares, "[nvair] %u gradient comparison(s) made at level 0\n", false},
    {"NVAIR_COMPARE_LEVEL_FIX", fixDepthCompareLevels, "[nvair] %u depth comparison(s) moved to a level that compares\n", false},
    {"NVAIR_TEXTURE_JOIN_FIX", fixTextureJoins, "[nvair] %u texture(s) and sampler(s) from a branch join marked as each thread's own\n", false},
};

static int hookedRun(void *self, LLVMModuleRef module) {
#ifdef NVAIR_INTERPOSE  // the test build catches every PassManager::run in the process: act for the GeForce plugin's only
    {
        Dl_info caller;
        if (!dladdr(__builtin_return_address(0), &caller) || !isPlugin(caller.dli_fname)) return passManagerRun(self, module);
    }
#endif
    if (const char *dir = getenv("NVAIR_DUMP_INPUT"); dir && module) {
        static int serial;
        char path[1024];
        snprintf(path, sizeof path, "%s/input-%d-%d.ll", dir, (int)getpid(), serial++);
        if (FILE *f = fopen(path, "w")) { char *text = LLVMPrintModuleToString(module); fputs(text, f); LLVMDisposeMessage(text); fclose(f); }
    }
    if (module) {
        Gen g = makeGen(module);
        bool inliningNeeded = false;
        const unsigned votesBefore = votesMade;
        for (const ModuleFix &fix : kModuleFixes) {
            if (fix.switchName && disabled(fix.switchName)) continue;
            unsigned count = fix.apply(module, g);
            if (!count) continue;
            inliningNeeded |= fix.needsInlining;
            if (fix.logFormat && logging()) fprintf(stderr, fix.logFormat, count);
        }
        if (inliningNeeded) inlineBodies(module);
        if (votesMade > votesBefore && !disabled("NVAIR_VOTE_LOOPS")) {
            const unsigned ways = keepTurnsTogether(g);
            if (ways && logging()) fprintf(stderr, "[nvair] %u way(s) out of loops with votes made uncountable\n", ways);
        }
        if (logging()) logBareIntrinsics(module);
    }
    int changed = passManagerRun(self, module);
    if (module) takeOutMissingFunctions(module);
    return changed;
}

static void *hookedClone(void *result, LLVMModuleRef module) {
#ifdef NVAIR_INTERPOSE
    Dl_info caller;
    if (!dladdr(__builtin_return_address(0), &caller) || !isPlugin(caller.dli_fname)) return cloneModule(result, module);
#endif
    if (module && !disabled("NVAIR_COHERENT_FIX"))
        if (unsigned count = coherent::lowerAccesses(module, emitMemoryBarrier); count && logging())
            fprintf(stderr, "[nvair] %u coherent access(es) and fence(s) lowered\n", count);
    if (module && !disabled("NVAIR_LLVM_MATH"))
        if (unsigned count = callMetalsMath(module); count && logging()) fprintf(stderr, "[nvair] %u of LLVM's functions of numbers made Metal's\n", count);
    if (module && !disabled("NVAIR_ENDLESS_STRUCTS")) {
        const unsigned descriptions = endStructDescriptions(module), types = endStructTypes(module);
        if ((descriptions || types) && logging()) fprintf(stderr, "[nvair] structs that lead back to themselves: %u description(s), %u type(s) ended\n", descriptions, types);
    }
    if (module && !disabled("NVAIR_LEVEL_QUERIES")) {
        Gen g = makeGen(module);
        if (unsigned count = answerLevelQueries(module, g); count && logging()) fprintf(stderr, "[nvair] %u question(s) for a sample's level answered\n", count);
    }
    if (module && !disabled("NVAIR_SHORT_COORDINATES"))
        if (unsigned count = widenShortCoordinates(module); count && logging())
            fprintf(stderr, "[nvair] %u texture read(s) and write(s) with 16-bit coordinates widened\n", count);
    return cloneModule(result, module);
}

// Redirect the plugin's imported pointers to PassManager::run and CloneModule (found by value in its data segments).

static void installIntoPlugin() {
    static bool done;
    if (done) return;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i);
        if (!isPlugin(name)) continue;
        redirectImportedPointer((const mach_header_64 *)_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i), (void *)dlsym, (void *)hookedSymbol);
        unsigned n = redirectImportedPointer((const mach_header_64 *)_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i),
                                             (void *)passManagerRun, (void *)hookedRun);
        if (n) n += redirectImportedPointer((const mach_header_64 *)_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i),
                                            (void *)cloneModule, (void *)hookedClone);
        done |= n > 0;  // the wrapper doesn't import it
        if (logging()) fprintf(stderr, "[nvair] %s: %u import(s) redirected\n", name, n);
    }
}

__attribute__((constructor)) static void installFromConstructor() {
    if (const char *log = getenv("NVAIR_LOG"); log && log[0] == '/') freopen(log, "a", stderr);
    watchMemoryLimit();
    installIntoPlugin();
}

#ifdef NVAIR_INTERPOSE  // test build for DYLD_INSERT_LIBRARIES
__attribute__((used, section("__DATA,__interpose"))) static struct { void *replacement, *original; } interposers[] = {
    {(void *)hookedRun, (void *)passManagerRun}, {(void *)hookedClone, (void *)cloneModule},
};
#endif
