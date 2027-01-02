// IntelTextureAtomics.dylib: fixes for OCLP's 3802 Intel Metal compiler (libMTLIntelCompilerPlugin + libIGIL-Metal) on
// Haswell and Ivy Bridge, fed by the macOS 14 front end. Each fix rewrites the module before the back end runs, hooks a
// back-end function, or corrects the IGIL text the back end produces. FIXES.md section 4 lists them, each with the switch
// that turns it off and its test.
//
// Loaded as a weak dependency of libMTLIntelCompilerPlugin.dylib from AppleIntelHD5000GraphicsMTLDriver.bundle (Haswell,
// 12.5 payload) and AppleIntelHD4000GraphicsMTLDriver.bundle (Ivy Bridge, 11.7.10 payloads: an older plugin build whose
// entry points have other names). Tests load it from build/ (Tests/fuzz/gpu.sh BUILD=1).
//   INTELTEX_LOG=1 | <file>        log each rewrite (to a file, e.g. from MTLCompilerService through __XPC_INTELTEX_LOG)
//   INTELTEX_DUMP=<dir>            the lowered modules, and the IGIL text before and after its fixes
//   INTELTEX_DUMP_INPUT=<dir>      every module as it reaches the pass manager
//   INTELTEX_DUMP_REWRITTEN=<dir>  every module after the rewrites
//   INTELTEX_DUMP_KERNELS=<dir>    each pixel shader's SIMD8 and SIMD16 kernels
#include <iterator>
#include <sstream>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <pthread.h>
#include <unistd.h>
#include <sys/mman.h>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include <set>
#include <map>
#include <exception>
#include <functional>
#include <algorithm>
#include <mutex>
#include <atomic>
#include <tuple>
#include <type_traits>
#include <utility>
#include "gen7eu.h"
#include "LLVM38.h"
#include "PluginFile.h"
#include "CoherentAccesses.h"
#include "MemoryLimit.h"

extern "C" int passManagerRun(void *self, LLVMModuleRef module) asm("__ZN4llvm6legacy11PassManager3runERNS_6ModuleE");
// llvm::BasicBlock::replaceSuccessorsPhiUsesWith: the phis that `block` jumps to get their value from `other` instead
extern "C" void replaceSuccessorsPhiUsesWith(LLVMBasicBlockRef block, LLVMBasicBlockRef other) asm("__ZN4llvm10BasicBlock28replaceSuccessorsPhiUsesWithEPS0_");

static bool logging() { return getenv("INTELTEX_LOG") != nullptr; }
// One line per fix that changed something: "[inteltex] <format with the count>".
static void logCount(const char *format, unsigned count) {
    char message[512];
    snprintf(message, sizeof message, format, count);
    fprintf(stderr, "[inteltex] %s\n", message);
}
// A fix is on unless its switch is set to 0.
static bool disabled(const char *setting) {
    const char *value = getenv(setting);
    return value && !strcmp(value, "0");
}
// Debugging: writes `text` to <the directory $setting names>/<name>-[<pid>-]<serial><extension>, numbered per name.
static std::map<std::string, int> *dumpSerials;  // per dump name; allocated once, never destroyed
static void dumpText(const char *setting, const char *name, bool withProcessId, const char *extension, const std::string &text) {
    const char *directory = getenv(setting);
    if (!directory) return;
    if (!dumpSerials) dumpSerials = new std::map<std::string, int>;
    int serial = (*dumpSerials)[name]++;
    char path[1024];
    if (withProcessId) snprintf(path, sizeof path, "%s/%s-%d-%d%s", directory, name, getpid(), serial, extension);
    else snprintf(path, sizeof path, "%s/%s-%d%s", directory, name, serial, extension);
    if (FILE *f = fopen(path, "w")) { fwrite(text.data(), 1, text.size(), f); fclose(f); }
}
static void dumpModule(const char *setting, const char *name, bool withProcessId, LLVMModuleRef module) {
    if (!getenv(setting)) return;
    char *text = LLVMPrintModuleToString(module);
    dumpText(setting, name, withProcessId, ".ll", text);
    LLVMDisposeMessage(text);
}

// ---- IGIL intrinsic table (libIGIL-Metal, exported): name -> ID -> correctly typed declaration -------------------
static const char *const kIGILPath = "/System/Library/Extensions/AppleIntelGraphicsShared.bundle/Contents/MacOS/libIGIL-Metal.dylib";
static struct {
    void *object = nullptr;  // a stand-in IGILIntrinsicInfo: only its vtable pointer
    unsigned (*lookupName)(void *self, const char *name, unsigned length) = nullptr;
    LLVMValueRef (*getDeclaration)(void *self, LLVMModuleRef module, unsigned id, void **types, unsigned count) = nullptr;
} igil;

static bool installIntoBackEnd(void *igil);
static bool resolveIGIL() {
    static int state;
    if (state) return state > 0;
    void *h = dlopen(kIGILPath, RTLD_NOLOAD | RTLD_LAZY);
    if (!h) return false;  // not loaded yet: try again on the next module
    state = -1;
    char *vtable = (char *)dlsym(h, "_ZTVN4llvm17IGILIntrinsicInfoE");
    igil.lookupName = (unsigned (*)(void *, const char *, unsigned))dlsym(h, "_ZNK4llvm17IGILIntrinsicInfo10lookupNameEPKcj");
    igil.getDeclaration = (LLVMValueRef(*)(void *, LLVMModuleRef, unsigned, void **, unsigned))dlsym(
        h, "_ZNK4llvm17IGILIntrinsicInfo14getDeclarationEPNS_6ModuleEjPPNS_4TypeEj");
    if (!vtable || !igil.lookupName || !igil.getDeclaration) return false;
    static void *object[4];
    object[0] = vtable + 16;
    igil.object = object;
    if (!installIntoBackEnd(h)) return false;  // without the LowerImageAtomic hook the rewrite would miscompile
    state = 1;
    return true;
}

static LLVMValueRef igilIntrinsic(LLVMModuleRef module, const char *op) {
    char name[64];
    snprintf(name, sizeof name, "llvm.igil.atom.%s.image", op);
    unsigned id = igil.lookupName(igil.object, name, (unsigned)strlen(name));
    return id ? igil.getDeclaration(igil.object, module, id, nullptr, 0) : nullptr;
}

// ---- step 1: AIR ---------------------------------------------------------------------------------------------------
// MSL texture atomics (Metal 3.1): the plugin's built-in library has no air.atomic_*_explicit_texture_* functions, but the
// back end has image atomics. Three steps turn one into the other:
//   1. here: air.atomic_<op>_explicit_texture_<dim> becomes llvm.igil.atom.<op>i32.image, tagged with the texture's binding;
//   2. hookedLowerImageAtomic puts the tag where the image operand goes (the back end finds that only in the entry block);
//   3. the IGIL text fix replaces the tag with the u<N> declared for that binding.
enum Kind { kFetch, kLoad, kStore, kCompareExchange };
static const struct { const char *air; const char *igilU, *igilS; bool negate; Kind kind; } kOps[] = {
    {"fetch_add", "addi32", "addi32", false, kFetch}, {"fetch_sub", "addi32", "addi32", true, kFetch},
    {"fetch_min", "minu32", "mini32", false, kFetch}, {"fetch_max", "maxu32", "maxi32", false, kFetch},
    {"fetch_and", "andi32", "andi32", false, kFetch}, {"fetch_or", "ori32", "ori32", false, kFetch},
    {"fetch_xor", "xori32", "xori32", false, kFetch}, {"exchange", "xchgi32", "xchgi32", false, kFetch},
    {"load", "ori32", "ori32", false, kLoad},         {"store", "xchgi32", "xchgi32", false, kStore},
    {"compare_exchange_weak", "cmpxchgi32", "cmpxchgi32", false, kCompareExchange},
};
static const char *const kDims[] = {"1d", "1d_array", "2d", "2d_array", "3d", "buffer_1d"};

// Coordinates as <4 x i32>: the scalar or vector coordinate, then the layer if any, zero-filled. ushort coordinates
// (the .i16 functions) are zero-extended.
static LLVMValueRef widen(LLVMBuilderRef b, LLVMTypeRef i32, LLVMValueRef value) {
    return LLVMTypeOf(value) == i32 ? value : LLVMBuildZExt(b, value, i32, "");
}
static LLVMValueRef packCoords(LLVMBuilderRef b, LLVMTypeRef i32, LLVMValueRef coord, LLVMValueRef layer) {
    LLVMValueRef out = LLVMConstNull(LLVMVectorType(i32, 4));
    unsigned n = 0;
    if (LLVMGetTypeKind(LLVMTypeOf(coord)) == 13 /* LLVMVectorTypeKind */) {
        for (unsigned k = 0, count = LLVMGetVectorSize(LLVMTypeOf(coord)); k < count && n < 4; k++)
            out = LLVMBuildInsertElement(b, out, widen(b, i32, LLVMBuildExtractElement(b, coord, LLVMConstInt(i32, k, 0), "")),
                                         LLVMConstInt(i32, n++, 0), "");
    } else {
        out = LLVMBuildInsertElement(b, out, widen(b, i32, coord), LLVMConstInt(i32, n++, 0), "");
    }
    if (layer && n < 4) out = LLVMBuildInsertElement(b, out, widen(b, i32, layer), LLVMConstInt(i32, n++, 0), "");
    return out;  // at most 3 lanes: w is free for the image tag
}

// The image tag, kImageTag | the texture's element in its array | its binding ([[texture(n)]], AIR air.location_index), goes in two places:
//  - the intrinsic's first spare i32 operand: the back end's LowerImageAtomic only finds a texture argument's UAV in
//    the entry block (elsewhere the argument is a copied virtual register and the atomic is silently dropped), so
//    hookedLowerImageAtomic replaces the image operand with the tag. The value (the new value for compare-exchange)
//    travels in the second spare operand and the last argument is 0: for graphics functions IGILTextureTypeEncode
//    overwrites the last argument of every call that takes a texture with encoded texture information;
//  - the coordinates' unused w lane: the IGIL printer can't show such an image operand, so the IGIL text fix finds
//    the texture through coords.w, writes the uN declared for that binding and clears w.
static const unsigned kImageTag = 0x7A100000, kImageTagMask = 0xFFF00000, kElementShift = 12, kBindingMask = 0xFFF, kElementMask = 0xFF;
static long metadataInt(LLVMValueRef value) {
    return value && LLVMIsAConstantInt(value) ? (long)LLVMConstIntGetZExtValue(value) : -1;
}
// The integer `skip` operands after the first `key` among a node's operands, or -1.
static long fieldAfter(const std::vector<LLVMValueRef> &fields, const char *key, unsigned skip = 1) {
    for (size_t k = 0; k + skip < fields.size(); k++)
        if (isString(fields[k], key)) return metadataInt(fields[k + skip]);
    return -1;
}
// The position of the first `key` among a node's operands that has an operand after it, or -1.
static long indexOfKeyWithValue(const std::vector<LLVMValueRef> &fields, const char *key) {
    for (size_t k = 0; k + 1 < fields.size(); k++)
        if (isString(fields[k], key)) return (long)k;
    return -1;
}

extern "C" void mdNodeReplaceOperand(void *node, unsigned index, void *replacement) asm("__ZN4llvm6MDNode18replaceOperandWithEjPNS_8MetadataE");
static bool replaceOperandWithNode(LLVMContextRef context, LLVMValueRef node, unsigned index, std::vector<LLVMValueRef> &operands) {
    void *target = metadataOf(node);
    void *replacement = metadataOf(LLVMMDNodeInContext(context, operands.data(), (unsigned)operands.size()));
    if (!target || !replacement) return false;
    mdNodeReplaceOperand(target, index, replacement);
    return true;
}

// An entry point's node in the module's !air.kernel, !air.fragment or !air.vertex list: !{function, !outputs, !inputs, ...}.
struct EntryPoint {
    const char *list;
    LLVMValueRef node;
    std::vector<LLVMValueRef> operands;
    LLVMValueRef function() const { return operands.empty() ? nullptr : operands[0]; }
};
// Visits every entry point. Each node is read just before its visit, so a visit may rewrite the nodes it has seen.
template <typename Visit> static void forEachEntryPoint(LLVMModuleRef module, Visit visit) {
    for (const char *list : {"air.kernel", "air.fragment", "air.vertex"}) {
        std::vector<LLVMValueRef> nodes(LLVMGetNamedMetadataNumOperands(module, list));
        if (nodes.empty()) continue;
        LLVMGetNamedMetadataOperands(module, list, nodes.data());
        for (LLVMValueRef node : nodes) visit(EntryPoint{list, node, metadataOperands(node)});
    }
}
// Replaces each argument description of every entry point (in its output and input lists) that `rewrite` returns
// operands for. Returns how many it replaced.
template <typename Rewrite> static unsigned rewriteEachArgument(LLVMModuleRef module, Rewrite rewrite) {
    unsigned replaced = 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    forEachEntryPoint(module, [&](const EntryPoint &entry) {
        for (unsigned list = 1; list < entry.operands.size(); list++) {
            std::vector<LLVMValueRef> descriptions = metadataOperands(entry.operands[list]);
            for (unsigned d = 0; d < descriptions.size(); d++) {
                std::vector<LLVMValueRef> replacement = rewrite(entry.function(), metadataOperands(descriptions[d]));
                if (!replacement.empty() && replaceOperandWithNode(context, entry.operands[list], d, replacement)) replaced++;
            }
        }
    });
    return replaced;
}
// The binding of texture parameter `param` of `function`, from !air.kernel / !air.fragment / !air.vertex:
// !{fn, !outputs, !{..., !{i32 param, !"air.texture", !"air.location_index", i32 binding, i32 count, ...}, ...}}
static int textureBinding(LLVMModuleRef module, LLVMValueRef function, unsigned param) {
    int binding = -1;
    forEachEntryPoint(module, [&](const EntryPoint &entry) {
        if (binding >= 0 || entry.operands.size() < 3 || entry.function() != function) return;
        for (LLVMValueRef description : metadataOperands(entry.operands[2])) {
            std::vector<LLVMValueRef> fields = metadataOperands(description);
            if (fields.size() < 5 || metadataInt(fields[0]) != (long)param || !isString(fields[1], "air.texture")) continue;
            for (size_t k = 2; k + 1 < fields.size(); k++)
                if (isString(fields[k], "air.location_index") && LLVMIsAConstantInt(fields[k + 1])) {
                    binding = (int)LLVMConstIntGetZExtValue(fields[k + 1]);
                    return;
                }
        }
    });
    return binding;
}
static LLVMValueRef elementOfHandleArray(LLVMValueRef v);
static LLVMValueRef imageTag(LLVMModuleRef module, LLVMTypeRef i32, LLVMValueRef texture) {
    unsigned element = 0;
    if (LLVMValueRef address = elementOfHandleArray(texture)) {
        element = (unsigned)LLVMConstIntGetZExtValue(LLVMGetOperand(address, (unsigned)LLVMGetNumOperands(address) - 1));
        texture = LLVMGetOperand(address, 0);
    }
    if (!LLVMIsAArgument(texture) || element > kElementMask) return nullptr;
    LLVMValueRef function = LLVMGetParamParent(texture);
    for (unsigned k = 0, count = LLVMCountParams(function); k < count; k++) {
        if (LLVMGetParam(function, k) != texture) continue;
        int binding = textureBinding(module, function, k);
        return binding >= 0 && binding <= (int)kBindingMask ? LLVMConstInt(i32, kImageTag | element << kElementShift | binding, 0) : nullptr;
    }
    return nullptr;
}

static unsigned lowerTextureAtomics(LLVMModuleRef module) {
    unsigned lowered = 0;
    LLVMContextRef ctx = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(ctx), v4 = LLVMVectorType(i32, 4);
    LLVMBuilderRef b = nullptr;
    for (const char *dim : kDims)
    for (int s = 0; s < 4; s++)  // s & 1: signed; s & 2: ushort coordinates (.i16)
    for (const auto &op : kOps) {
        char name[128];
        snprintf(name, sizeof name, "air.atomic_%s_explicit_texture_%s%s.%c.v4i32", op.air, dim, s & 2 ? ".i16" : "", s & 1 ? 's' : 'u');
        LLVMValueRef atomic = LLVMGetNamedFunction(module, name);
        if (!atomic || !LLVMGetFirstUse(atomic)) continue;
        LLVMValueRef intrinsic = igilIntrinsic(module, s & 1 ? op.igilS : op.igilU);
        if (!intrinsic) continue;
        if (!b) b = LLVMCreateBuilderInContext(ctx);
        bool layered = strstr(dim, "_array") != nullptr;
        LLVMValueRef calls[256];
        unsigned count = 0;
        for (LLVMUseRef u = LLVMGetFirstUse(atomic); u && count < 256; u = LLVMGetNextUse(u)) calls[count++] = LLVMGetUser(u);
        for (unsigned i = 0; i < count; i++) {
            LLVMValueRef call = calls[i];
            // Operand layouts (callee last):
            //   fetch/exchange: texture, coord, [layer,] value, order, scope
            //   load:           texture, coord, [layer,] order, scope
            //   store:          texture, value, coord, [layer,] order, scope
            //   cmpxchg:        texture, coord, [layer,] expected*, desired, success, failure, scope
            unsigned extra = layered ? 1 : 0, expect = op.kind == kLoad ? 5 : op.kind == kCompareExchange ? 8 : 6;
            if ((unsigned)LLVMGetNumOperands(call) != expect + extra) continue;
            LLVMValueRef texture = LLVMGetOperand(call, 0), image = imageTag(module, i32, texture);
            if (!image) {  // not an argument with a binding, or its element: left as is, the compile fails
                if (logging()) fprintf(stderr, "[inteltex] %s: texture is not a function argument with a binding, not lowered\n", name);
                continue;
            }
            unsigned c = op.kind == kStore ? 2 : 1;
            LLVMValueRef coord = LLVMGetOperand(call, c), layer = layered ? LLVMGetOperand(call, c + 1) : nullptr;
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef zero = LLVMConstInt(i32, 0, 0);
            LLVMValueRef texturePointer = LLVMIsAArgument(texture) ? LLVMBuildPtrToInt(b, texture, i32, "") : zero;  // an element's handle has no value there
            LLVMValueRef coords = LLVMBuildInsertElement(b, packCoords(b, i32, coord, layer), image, LLVMConstInt(i32, 3, 0), ""), old;
            if (op.kind == kCompareExchange) {
                LLVMValueRef expectedPointer = LLVMGetOperand(call, 1 + extra + 1);
                LLVMValueRef expected = LLVMBuildLoad(b, expectedPointer, "");
                LLVMValueRef expectedX = LLVMBuildExtractElement(b, expected, zero, "");
                LLVMValueRef desiredX = LLVMBuildExtractElement(b, LLVMGetOperand(call, 1 + extra + 2), zero, "");
                LLVMValueRef args[6] = {texturePointer, image, desiredX, coords, expectedX, zero};  // see hookedLowerImageAtomic
                old = LLVMBuildCall(b, intrinsic, args, 6, "");
                LLVMValueRef oldVector = LLVMBuildInsertElement(b, expected, old, zero, "");
                LLVMBuildStore(b, oldVector, expectedPointer);
                LLVMReplaceAllUsesWith(call, LLVMBuildICmp(b, 32 /* LLVMIntEQ */, old, expectedX, ""));
            } else {
                LLVMValueRef value = op.kind == kLoad ? zero
                                   : LLVMBuildExtractElement(b, LLVMGetOperand(call, op.kind == kStore ? 1 : 1 + extra + 1), zero, "");
                if (op.negate) value = LLVMBuildNeg(b, value, "");
                LLVMValueRef args[5] = {texturePointer, image, value, coords, zero};  // see hookedLowerImageAtomic
                old = LLVMBuildCall(b, intrinsic, args, 5, "");
                if (op.kind != kStore) LLVMReplaceAllUsesWith(call, LLVMBuildInsertElement(b, LLVMGetUndef(v4), old, zero, ""));
            }
            LLVMInstructionEraseFromParent(call);
            lowered++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return lowered;
}

// ---- step 2: IGIL --------------------------------------------------------------------------------------------------
// Text helpers for the IGIL fixes.
// To scan one line, copy it: sscanf measures its whole input first, so scanning every line in place takes the text's length squared.
static std::string lineAt(const std::string &text, size_t start) { return text.substr(start, text.find('\n', start) - start); }
static std::vector<std::string> splitLines(const std::string &text) {
    std::vector<std::string> lines;
    for (size_t pos = 0; pos <= text.size();) {
        size_t eol = text.find('\n', pos);
        if (eol == std::string::npos) eol = text.size();
        lines.push_back(text.substr(pos, eol - pos));
        pos = eol + 1;
    }
    return lines;
}
static std::string joinLines(const std::vector<std::string> &lines) {
    std::string text;
    for (size_t i = 0; i < lines.size(); i++) {
        text += lines[i];
        if (i + 1 < lines.size()) text += '\n';
    }
    return text;
}
// Sets the highest temporary register the IGIL text declares: DCL_TEMPS r0..r<last>.
static void declareTemporariesUpTo(std::string &text, unsigned long last) {
    size_t numberAt = text.find("\tDCL_TEMPS r0..r") + 16, numberEnd = text.find_first_not_of("0123456789", numberAt);
    text.replace(numberAt, numberEnd - numberAt, std::to_string(last));
}
static std::string operandRegister(const std::string &token) {  // " r12.x" -> "r12"
    size_t a = token.find_first_not_of(' ');
    if (a == std::string::npos || token[a] != 'r') return "";
    size_t b = token.find_first_not_of("0123456789", a + 1);
    return token.substr(a, (b == std::string::npos ? token.size() : b) - a);
}
static std::vector<std::string> instructionOperands(const std::string &line, std::string *opcode) {  // "\tOP a, b;"
    std::vector<std::string> out;
    size_t a = line.find_first_not_of("\t "), sp = a == std::string::npos ? a : line.find(' ', a);
    if (sp == std::string::npos) return out;
    if (opcode) *opcode = line.substr(a, sp - a);
    size_t end = line.find(';', sp);
    std::string rest = line.substr(sp + 1, (end == std::string::npos ? line.size() : end) - sp - 1);
    for (size_t pos = 0; pos <= rest.size();) {
        size_t comma = rest.find(',', pos);
        if (comma == std::string::npos) comma = rest.size();
        out.push_back(rest.substr(pos, comma - pos));
        pos = comma + 1;
    }
    return out;
}
// The closest line before `before` whose first operand is register reg; its opcode and operands.
static long definition(const std::vector<std::string> &lines, size_t before, const std::string &reg, std::string &opcode,
                       std::vector<std::string> &operands) {
    for (size_t d = before; d-- > 0;) {
        std::vector<std::string> ops = instructionOperands(lines[d], &opcode);
        if (!ops.empty() && operandRegister(ops[0]) == reg && opcode.compare(0, 4, "DCL_")) { operands = ops; return (long)d; }
    }
    return -1;
}

// ---- device and constant reads at one address -------------------------------------------------------------------------
// In a vertex shader iCBE takes LD_RAW rB, address, C0 for a repetition of LD_RAW rA, address, u0 and gives both the device
// buffer's data: a[i] and c[i] of a constant c (i104). Such constant reads get an address of their own, of the same value.
// What each register lane holds, as an expression of what doesn't change; equal expressions are equal values.
class LaneValues {
public:
    std::string of(const std::string &token) const {
        size_t start = token.find_first_not_of(" -");
        if (start == std::string::npos) return token;
        std::string reg = operandRegister(token.substr(start)), lane = token.substr(start);
        auto held = lanes.find(lane);
        std::string value = reg.empty() ? lane : held != lanes.end() ? held->second : whole(reg) + lane.substr(reg.size());
        return token.find('-') < start ? "-" + value : value;
    }
    void execute(const std::string &opcode, const std::vector<std::string> &ops) {
        std::string reg = operandRegister(ops[0]);
        if (reg.empty()) return;
        std::vector<std::string> sources;
        for (size_t k = 1; k < ops.size(); k++) sources.push_back(of(ops[k]));
        std::string target = ops[0].substr(ops[0].find_first_not_of(' '));
        bool oneLane = target.size() == reg.size() + 2;
        if (opcode == "MOV" && oneLane && sources.size() == 1) {
            lanes[target] = sources[0];
            return;
        }
        std::string expression = opcode;
        for (const std::string &source : sources) expression += "," + source;
        if (oneLane) {
            lanes[target] = named(expression);
            return;
        }
        std::string before = target == reg ? "" : "|" + target + "|" + whole(reg);  // some lanes keep their values
        const std::string copied = opcode == "MOV" && target == reg && ops.size() == 2 ? operandRegister(ops[1]) : "";
        std::map<std::string, std::string> copies;
        if (!copied.empty() && ops[1] == " " + copied)
            for (const char *lane : {".x", ".y", ".z", ".w"}) copies[reg + lane] = of(copied + lane);
        for (const char *lane : {".x", ".y", ".z", ".w"}) lanes.erase(reg + lane);
        registers[reg] = named(expression + before);
        for (const auto &[lane, value] : copies) lanes[lane] = value;
        if (opcode == "MOV_SWZ" && target == reg && sources.size() == 4)
            for (int k = 0; k < 4; k++) lanes[reg + "." + "xyzw"[k]] = sources[k];
    }

private:
    std::map<std::string, std::string> lanes, registers;
    std::map<std::string, size_t> names;
    std::string whole(const std::string &reg) const {
        auto held = registers.find(reg);
        return held == registers.end() ? reg : held->second;
    }
    std::string named(const std::string &expression) { return "#" + std::to_string(names.emplace(expression, names.size()).first->second); }
};
static unsigned separateConstantReads(std::string &s) {
    if (disabled("INTEL_VERTEX_BUFFER_READ_FIX") || s.find("VERTEXSHADER") == std::string::npos) return 0;
    if (s.find("DCL_UAVRAW") == std::string::npos || s.find("DCL_CONSTANTBUFFER") == std::string::npos) return 0;
    std::vector<std::string> lines = splitLines(s), out;
    LaneValues values;
    std::set<std::string> deviceAddresses;
    std::map<size_t, std::string> constantReads;  // by line: the address's value
    for (size_t i = 0; i < lines.size(); i++) {
        std::string opcode;
        std::vector<std::string> ops = instructionOperands(lines[i], &opcode);
        if (ops.empty() || !opcode.compare(0, 4, "DCL_")) continue;
        if (opcode == "LD_RAW" && ops.size() == 3 && !operandRegister(ops[1]).empty()) {
            if (!ops[2].compare(0, 2, " u")) deviceAddresses.insert(values.of(ops[1]));
            if (!ops[2].compare(0, 2, " C")) constantReads[i] = values.of(ops[1]);
        }
        values.execute(opcode, ops);
    }
    unsigned long last = 0;
    if (sscanf(s.c_str() + std::min(s.find("DCL_TEMPS r0..r"), s.size()), "DCL_TEMPS r0..r%lu", &last) != 1) return 0;
    unsigned separated = 0;
    for (size_t i = 0; i < lines.size(); i++) {
        auto read = constantReads.find(i);
        if (read == constantReads.end() || !deviceAddresses.count(read->second)) {
            out.push_back(lines[i]);
            continue;
        }
        std::vector<std::string> ops = instructionOperands(lines[i], nullptr);
        std::string flipped = "r" + std::to_string(++last) + ".x", address = "r" + std::to_string(++last) + ".x";
        out.push_back("\tXOR " + flipped + "," + ops[1] + ", 1431655765;");
        out.push_back("\tXOR " + address + ", " + flipped + ", 1431655765;");
        out.push_back("\tLD_RAW " + ops[0].substr(ops[0].find_first_not_of(' ')) + ", " + address + "," + ops[2] + ";");
        separated++;
    }
    if (!separated) return 0;
    s = joinLines(out);
    declareTemporariesUpTo(s, last);
    return separated;
}

// ---- group numbers of partial groups --------------------------------------------------------------------------------
// dispatchThreads: with a grid that groups don't fill runs the partial groups at its far edges as walks of their own, which
// count groups from 0 again (i105). A group that is smaller than asked for along an axis is the last one along it.
class HiddenConstants {  // the DCL_CONSTANTREGISTER blocks: four values the driver fills in per register
public:
    explicit HiddenConstants(std::vector<std::string> &lines) : lines(lines) {}
    std::string lane(const std::string &name, int axis) {  // "c0.x"
        std::string value = name + ", 0, " + std::to_string(4 * axis);
        size_t next = 0;
        for (size_t i = 0; i + kEntries + 1 < lines.size(); i++) {
            unsigned reg;
            if (sscanf(lines[i].c_str(), " DCL_CONSTANTREGISTER c%u", &reg) != 1) continue;
            next = reg + 1;
            for (size_t k = 0; k < kEntries; k++) {
                std::string &entry = lines[i + 2 + k];
                size_t unused = entry.find(kUnused);
                if (unused != std::string::npos) entry.replace(unused, strlen(kUnused), value);
                if (entry.find("\t" + value) != std::string::npos) return "c" + std::to_string(reg) + "." + "xyzw"[k];
            }
        }
        declare(next);
        return lane(name, axis);
    }

private:
    static constexpr size_t kEntries = 4;
    static constexpr const char *kUnused = "UNUSED, 0, 0";
    std::vector<std::string> &lines;
    void declare(size_t reg) {
        std::vector<std::string> block = {"\tDCL_CONSTANTREGISTER c" + std::to_string(reg) + " =", "\t{"};
        for (size_t k = 0; k < kEntries; k++) block.push_back(std::string("\t\t") + kUnused + (k + 1 < kEntries ? "," : ""));
        block.push_back("\t};");
        auto input = std::find_if(lines.begin(), lines.end(), [](const std::string &line) { return line.find("DCL_INPUT") != std::string::npos; });
        lines.insert(input, block.begin(), block.end());
    }
};
static unsigned numberPartialGroups(std::string &s) {
    size_t declared = s.find(", THREAD_GROUP_ID;"), temporaries = s.find("DCL_TEMPS r0..r");
    unsigned long last = 0;
    if (declared == std::string::npos || temporaries == std::string::npos || disabled("INTEL_PARTIAL_GROUP_FIX")) return 0;
    if (sscanf(s.c_str() + temporaries, "DCL_TEMPS r0..r%lu", &last) != 1) return 0;
    size_t name = s.rfind(" i", declared);
    if (name == std::string::npos) return 0;
    const std::string group = s.substr(name, s.find_first_of(".,", name) - name);  // " i0"
    std::vector<std::string> lines = splitLines(s), corrections;
    unsigned numbered = 0;
    HiddenConstants constants(lines);
    for (int axis = 0; axis < 3; axis++) {
        const std::string number = group + "." + "xyz"[axis];
        auto reads = [&](const std::string &line) {
            std::string opcode;
            std::vector<std::string> ops = instructionOperands(line, &opcode);
            return opcode.compare(0, 4, "DCL_") && std::find(ops.begin(), ops.end(), number) != ops.end();
        };
        if (std::none_of(lines.begin(), lines.end(), reads)) continue;
        const std::string count = constants.lane("NUM_WORK_GROUPS", axis), size = constants.lane("LOCAL_WORK_SIZE", axis),
                          full = constants.lane("ENQUEUED_LOCAL_WORK_SIZE", axis);
        auto temporary = [&] { return "r" + std::to_string(++last) + ".x"; };
        const std::string isFull = temporary(), lastGroup = temporary(), result = temporary();
        corrections.push_back("\tICMP.eq " + isFull + ", " + size + ", " + full + ";");
        corrections.push_back("\tAND " + isFull + ", " + isFull + ", 0x1;");
        corrections.push_back("\tIADD " + lastGroup + ", " + count + ", -1;");
        corrections.push_back("\tMOV_CND.nz " + result + ", " + isFull + "," + number + ", " + lastGroup + ";");
        for (std::string &line : lines)
            if (reads(line))
                for (size_t at; (at = line.find(number)) != std::string::npos;) line.replace(at + 1, number.size() - 1, result);
        numbered++;
    }
    if (!numbered) return 0;
    auto first = std::find_if(lines.begin(), lines.end(), [](const std::string &line) { return line.find("DCL_TEMPS") != std::string::npos; });
    lines.insert(first + 1, corrections.begin(), corrections.end());
    s = joinLines(lines);
    declareTemporariesUpTo(s, last);
    return numbered;
}

// ---- pixel coordinates outside the texture, in kernels -----------------------------------------------------------------
// In a kernel the plugin samples at -1 where a pixel coordinate is negative. With a linear filter and clamp_to_zero or a border
// colour that cuts off the blend from -0.5 to 0 (i106); the sampler gets every coordinate right by itself.
static std::string withoutLeadingSpaces(const std::string &operand) {
    return operand.substr(std::min(operand.find_first_not_of(' '), operand.size()));
}
class PixelCoordinates {
public:
    explicit PixelCoordinates(std::vector<std::string> &lines) : lines(lines) {
        for (size_t i = 0; i < lines.size(); i++) {
            unsigned number;
            if (sscanf(lines[i].c_str(), " DCL_CONSTANTREGISTER c%u", &number) == 1) noteConstants(i, "c" + std::to_string(number));
            if (sscanf(lines[i].c_str(), " DCL_SAMPLER s%u", &number) == 1) noteSampler(i, "s" + std::to_string(number));
        }
    }
    bool keep(size_t sample) {  // whether the sample in this line now gets the coordinates the kernel gave
        std::vector<std::string> ops = instructionOperands(lines[sample], nullptr);
        if (ops.size() < 2) return false;
        const std::string coordinates = operandRegister(ops[1]);
        if (coordinates.empty()) return false;
        auto isLinear = [&](const std::string &op) { return linearSamplers.count(withoutLeadingSpaces(op)) != 0; };
        if (std::any_of(ops.begin() + 1, ops.end(), isLinear)) return dropClamps(sample, coordinates);
        return takeOriginal(sample, coordinates);
    }

private:
    std::vector<std::string> &lines;
    std::set<std::string> normalizedFlags, linearSamplers;  // "c0.x"; "s0", those with pixel coordinates

    void noteConstants(size_t block, const std::string &reg) {
        for (size_t k = 0; k < 4 && block + 2 + k < lines.size(); k++)
            if (lines[block + 2 + k].find("SAMPLER_NORMALIZED_COORDS") != std::string::npos) normalizedFlags.insert(reg + "." + "xyzw"[k]);
    }
    void noteSampler(size_t block, const std::string &reg) {
        bool pixels = false, linear = false;
        for (size_t i = block; i < lines.size() && lines[i].find("};") == std::string::npos; i++) {
            pixels |= lines[i].find("NORMALIZED_FALSE") != std::string::npos;
            linear |= lines[i].find("MIN_FILTER_LINEAR") != std::string::npos || lines[i].find("MAG_FILTER_LINEAR") != std::string::npos;
        }
        if (pixels && linear) linearSamplers.insert(reg);
    }
    // A sampler argument: MOV_CND.nz chosen, isNormalized, original, clamped
    bool takeOriginal(size_t sample, const std::string &coordinates) {
        std::string opcode;
        std::vector<std::string> choice, test;
        long chosen = definition(lines, sample, coordinates, opcode, choice);
        if (chosen < 0 || opcode != "MOV_CND.nz" || choice.size() != 4) return false;
        const std::string flag = operandRegister(choice[1]), original = operandRegister(choice[2]);
        long mask = definition(lines, (size_t)chosen, flag, opcode, test);
        if (mask < 0 || opcode != "AND" || original.empty()) return false;
        if (definition(lines, (size_t)mask, flag, opcode, test) < 0 || opcode != "ICMP.eq" || test.size() != 3) return false;
        if (!normalizedFlags.count(withoutLeadingSpaces(test[1]))) return false;
        size_t at = lines[sample].find(" " + coordinates + "(");
        if (at == std::string::npos) return false;
        lines[sample].replace(at + 1, coordinates.size(), original);
        return true;
    }
    // A constexpr sampler: MOV_CND.nz clamped.x, sign.x, minusOne.x, coordinate.x for each lane
    bool dropClamps(size_t sample, const std::string &coordinates) {
        bool dropped = false;
        for (const char *lane : {".x", ".y", ".z"}) {
            std::vector<std::string> clamp;
            long at = clampOf(sample, coordinates + lane, clamp);
            if (at < 0) continue;
            lines[(size_t)at] = "\tMOV " + withoutLeadingSpaces(clamp[0]) + "," + clamp[3] + ";";
            dropped = true;
        }
        return dropped;
    }
    long clampOf(size_t before, std::string lane, std::vector<std::string> &ops) const {
        for (std::string reg = operandRegister(lane); !reg.empty() && lane.size() == reg.size() + 2; reg = operandRegister(lane)) {
            std::string opcode;
            long at = definition(lines, before, reg, opcode, ops);
            if (at < 0) return -1;
            size_t index = std::string("xyzw").find(lane.back());
            if (opcode == "MOV_SWZ" && ops.size() == 5) lane = ops[index + 1];
            else if (opcode == "MOV" && ops.size() == 2) lane = ops[1];
            else return opcode == "MOV_CND.nz" && ops.size() == 4 && isMinusOne((size_t)at, ops[2]) && isSign((size_t)at, ops[1]) ? at : -1;
            lane = withoutLeadingSpaces(lane);
            before = (size_t)at;
        }
        return -1;
    }
    bool isMinusOne(size_t before, const std::string &token) const {
        std::string opcode;
        std::vector<std::string> ops;
        return definition(lines, before, operandRegister(token), opcode, ops) >= 0 && opcode == "MOV" && ops.size() == 2 && ops[1] == " 0xBF800000";
    }
    bool isSign(size_t before, const std::string &token) const {
        std::string opcode;
        std::vector<std::string> ops;
        long mask = definition(lines, before, operandRegister(token), opcode, ops);
        if (mask < 0 || opcode != "AND" || ops.size() != 3 || ops[2] != " 1") return false;
        return definition(lines, (size_t)mask, operandRegister(ops[1]), opcode, ops) >= 0 && opcode == "SHR" && ops.size() == 3 && ops[2] == " 31";
    }
};
static unsigned keepPixelCoordinates(std::string &s) {
    if (s.find("DCL_THREADGROUP") == std::string::npos || s.find("\tSAMPLE") == std::string::npos || disabled("INTEL_PIXEL_COORDINATE_FIX")) return 0;
    std::vector<std::string> lines = splitLines(s);
    PixelCoordinates coordinates(lines);
    unsigned kept = 0;
    for (size_t i = 0; i < lines.size(); i++) kept += !lines[i].compare(0, 7, "\tSAMPLE") && coordinates.keep(i);
    if (kept) s = joinLines(lines);
    return kept;
}

static bool ivyBridgePlugin;  // OCLP's 11.7.10 AppleIntelHD4000GraphicsMTLDriver plugin

// ---- reads of read_write textures --------------------------------------------------------------------------------------
// The plugin reads a read_write texture with LD_UAV_TYPED, through the GPU's data port. That has two faults:
//  - It drops the level, which that instruction has no place for (i118). The level comes in the upper half of the texel's x
//    (describeWritableReads).
//  - The port knows only a few formats, those that Metal has such reads for on these GPUs (R32Float, R32Uint, R32Sint) and on Haswell some
//    unsigned ones. Of all others Haswell reads 0 0 0 1, and Ivy Bridge hangs (n91). Apps use them: Godot's depth of field, FSR 2.
// So the texture gets a second declaration, as one that is only read, and LOAD reads that through the sampler. But only the port sees what the
// same dispatch or draw wrote before. So a shader that writes to the texture too asks for the way: LegacyMetalCompat binds a marker, a
// texture of a size of its own, kMarkerDistance further on if the port knows the format (IntelReadWriteTextures.m). Without a marker, the
// sampler reads: that is never wrong but for the shader's own writes.
// In vertex and fragment functions a cube is a cube, not an array: its face is chosen by a direction, as in cubeReads.
// Writes in vertex functions stay at level 0: iCBE sends no other one with STORE_UAV_TYPED, and refuses STORE_UAV_TYPED_L there.
enum { kMarkerDistance = 64, kMarkerWidth = 13, kMarkerHeight = 7 };  // as in IntelReadWriteTextures.m
struct WritableReads {  // of the module whose IGIL text comes next on this thread
    bool carryLevels;
    std::set<int> cubes, cubeArrays;  // by [[texture(n)]]
};
static thread_local WritableReads writableReads;

// Registers that hold the same constant wherever they are read
class FixedNumbers {
public:
    explicit FixedNumbers(const std::vector<std::string> &lines) {
        for (const std::string &line : lines) {
            Definition d;
            d.operands = instructionOperands(line, &d.opcode);
            if (d.operands.empty() || !d.opcode.compare(0, 4, "DCL_")) continue;
            const std::string reg = operandRegister(d.operands[0]);
            if (!reg.empty()) definitions[reg].push_back(d);
        }
    }
    std::string in(const std::string &reg, char lane) const {  // "" if it isn't the same number everywhere
        const auto found = definitions.find(reg);
        if (found == definitions.end() || found->second.size() != 1) return "";
        const Definition &d = found->second[0];
        const std::string target = trimmed(d.operands[0]);
        const size_t place = std::string("xyzw").find(lane);
        const bool isCopy = d.opcode == "MOV" && d.operands.size() == 2, isSwizzle = d.opcode == "MOV_SWZ" && d.operands.size() == 5 && target == reg;
        if (!isSwizzle && !(isCopy && (target == reg || target == reg + "." + lane))) return "";
        const std::string source = trimmed(d.operands[isSwizzle ? 1 + place : 1]), from = operandRegister(source);
        if (from.empty()) return source.find_first_not_of("0123456789") == std::string::npos ? source : "";
        if (source == from) return in(from, lane);
        return source.size() == from.size() + 2 ? in(from, source.back()) : "";
    }
    std::string ofIndex(const std::string &index) const {  // of "r5.x" in u[r5.x]
        const std::string reg = operandRegister(index);
        return index == reg + ".x" ? in(reg, 'x') : "";
    }

private:
    struct Definition { std::string opcode; std::vector<std::string> operands; };
    std::map<std::string, std::vector<Definition>> definitions;
    static std::string trimmed(const std::string &operand) { return operand.substr(std::min(operand.find_first_not_of(' '), operand.size())); }
};

class ReadableTwins {  // of the shader's read_write textures: the same texture as u0, declared as t0
public:
    struct Twin {
        std::string name, shape;  // without a name if there can't be one
        bool takesDirection, isPortNeeded;
        std::string marker;  // only with isPortNeeded; without a name if nothing tells whether the port knows the format
        long firstOfArray;   // of an array "u[index]": what to add to the index for its twin; -1 for a single texture
    };
private:
    static constexpr const char *kArgument = "KERNEL_ARGUMENT, ", *kLocation = "LOCATION_INDEX, ";
    const std::string &text;
    const FixedNumbers numbers;
    const bool isKernel;
    unsigned long nextResource = 0, nextArgument = 0;
    unsigned long firstFree(const std::string &before) const {
        unsigned long next = 0;
        for (size_t at = 0; (at = text.find(before, at)) != std::string::npos; at++) next = std::max(next, strtoul(text.c_str() + at + before.size(), nullptr, 10) + 1);
        return next;
    }
    static std::string withNumber(std::string block, const std::string &before, unsigned long number) {
        const size_t at = block.find(before) + before.size();
        return block.replace(at, block.find(',', at) - at, std::to_string(number));
    }
    std::string declare(const std::string &shape, const std::string &format, const std::string &block) {
        const std::string name = "t" + std::to_string(nextResource++);
        declarations += "\tDCL_RESOURCE " + name + ", " + shape + ", " + format + " =\n\t" + withNumber(block, kArgument, nextArgument++) + ",\n\t  SAMPLER_NUM, [4294967295]\n\t};\n\n";
        return name;
    }
    // Instructions on buffers name u0 for all of them, whatever u0 is declared as.
    static bool isOnlyReading(const std::string &opcode) {
        for (const char *start : {"DCL_", "LD_UAV_TYPED", "RESINFO", "ADDRESS_OF"})
            if (!opcode.compare(0, strlen(start), start)) return true;
        return opcode.find("_RAW_PTR") != std::string::npos;
    }
    // Only the function's first block writes to "u1": in the others the plugin has the 1 in a register, u[r5.x] (i176).
    std::string byNumber(const std::string &operand) const {
        const std::string name = operand.substr(std::min(operand.find_first_not_of(' '), operand.size()));
        if (name.compare(0, 2, "u[") || name.find(']') == std::string::npos) return name;
        const std::string number = numbers.ofIndex(name.substr(2, name.find(']') - 2));
        return number.empty() ? name : "u" + number;
    }
    bool isWritten(const std::string &writable) const {  // "u0", or "u[" for any texture by its index
        if (text.find("resolved_image") != std::string::npos) return true;  // an atomic, whose texture isn't in the text yet
        for (const std::string &line : splitLines(text)) {
            std::string opcode;
            const std::vector<std::string> operands = instructionOperands(line, &opcode);
            if (isOnlyReading(opcode)) continue;
            for (const std::string &operand : operands) {
                const std::string name = byNumber(operand);
                if (!name.compare(0, writable.size(), writable) && !isdigit(name.c_str()[writable.size()])) return true;
            }
        }
        return false;
    }
    // An array of textures is read as u[r1.x]: any of the writable ones, which then all need a twin in the same order. That's done if they are
    // alike and none is written, which needs no marker.
    void addTwinsOfArray(Twin &twin) {
        static const std::string kStart = "\tDCL_UAVTYPED u";
        std::vector<std::pair<std::string, std::string>> blocks;  // by number: the shape and format, and the block
        std::string alike;
        if (isWritten("u[")) return;
        for (size_t at = 0; (at = text.find(kStart, at)) != std::string::npos; at++) {
            char *end = nullptr;
            const unsigned long number = strtoul(text.c_str() + at + kStart.size(), &end, 10);
            const size_t kindAt = end - text.c_str(), open = text.find('{', at), close = text.find('}', at);
            const std::string kind = text.substr(kindAt, text.find(',', text.find(',', kindAt + 1) + 1) - kindAt);  // ", 2D, FLOAT"
            if (close == std::string::npos || number != blocks.size() || (!alike.empty() && kind != alike) || isWritten("u" + std::to_string(number))) return;
            alike = kind;
            blocks.push_back({kind, text.substr(open, text.find_last_not_of("\n\t ", close - 1) + 1 - open)});
        }
        if (blocks.empty() || !writableReads.cubes.empty() || !writableReads.cubeArrays.empty()) return;
        const std::string shape = alike.substr(2, alike.find(',', 2) - 2), format = alike.substr(alike.rfind(' ') + 1);
        twin.firstOfArray = nextResource;
        for (const auto &block : blocks) declare(shape, format, block.second);
        twin.name = "t[]", twin.shape = shape;
    }
    bool isTextureDeclaredAt(int binding) const {
        for (const char *kind : {"\tDCL_RESOURCE ", "\tDCL_UAVTYPED "})
            for (size_t at = 0; (at = text.find(kind, at)) != std::string::npos; at++) {
                int base = 0, element = 0;
                const size_t location = text.find(kLocation, at);
                if (location != std::string::npos && sscanf(text.c_str() + location + strlen(kLocation), "%d, %d", &base, &element) == 2 && base + element == binding) return true;
            }
        return false;
    }
public:
    std::string declarations;
    std::map<std::string, Twin> twins;  // by the writable one's name
    explicit ReadableTwins(const std::string &igil) : text(igil), numbers(splitLines(igil)), isKernel(igil.find("\tSHADER ") != std::string::npos),
                                                      nextResource(firstFree("DCL_RESOURCE t")), nextArgument(firstFree(kArgument)) {}
    const Twin &of(const std::string &operand) {
        const std::string writable = operand.substr(operand.find_first_not_of(' ')), start = "DCL_UAVTYPED " + writable + ", ";
        auto known = twins.find(writable);
        if (known != twins.end()) return known->second;
        Twin &twin = twins[writable];
        twin.firstOfArray = -1;
        if (!writable.compare(0, 2, "u[")) {
            addTwinsOfArray(twin);
            return twin;
        }
        const size_t declaration = text.find(start), open = text.find('{', declaration), close = text.find('}', declaration), location = text.find(kLocation, declaration);
        if (declaration == std::string::npos || close == std::string::npos || location > close) return twin;
        int binding = 0, element = 0;
        if (sscanf(text.c_str() + location + strlen(kLocation), "%d, %d", &binding, &element) != 2) return twin;
        const bool isCube = writableReads.cubes.count(binding), isCubeArray = writableReads.cubeArrays.count(binding);
        if (isCubeArray && !isKernel) return twin;  // only a sampler reads these
        const size_t shapeAt = declaration + start.size(), formatAt = text.find(", ", shapeAt) + 2;
        const std::string shape = text.substr(shapeAt, formatAt - 2 - shapeAt), format = text.substr(formatAt, text.find(',', formatAt) - formatAt);
        const std::string block = text.substr(open, text.find_last_not_of("\n\t ", close - 1) + 1 - open);
        const bool isInArgumentBuffer = block.find("EMULATION_ARGUMENT, TRUE") != std::string::npos;
        twin.name = declare(shape, format, block);
        twin.shape = isCube ? "CUBE" : isCubeArray ? "CUBEARRAY" : shape;
        twin.takesDirection = isCube && !isKernel;
        twin.isPortNeeded = isWritten(writable);
        const bool canHaveMarker = !isInArgumentBuffer && binding + element < kMarkerDistance && !isTextureDeclaredAt(binding + element + kMarkerDistance);
        if (twin.isPortNeeded && canHaveMarker) twin.marker = declare("2D", "FLOAT", withNumber(block, kLocation, binding + kMarkerDistance));
        return twin;
    }
};

static size_t firstInstruction(const std::vector<std::string> &lines) {  // the line after the last declaration, whose block ends in "};"
    size_t last = 0;
    for (size_t i = 0; i < lines.size(); i++)
        if (!lines[i].compare(0, 5, "\tDCL_")) last = i;
    if (lines[last].find(';') == std::string::npos)
        while (last + 1 < lines.size() && lines[last].compare(0, 3, "\t};")) last++;
    return last + 1;
}

static unsigned readsOfWritableTextures(std::string &s) {
    unsigned long last = 0;
    if (s.find("\tLD_UAV_TYPED ") == std::string::npos || sscanf(s.c_str() + std::min(s.find("DCL_TEMPS r0..r"), s.size()), "DCL_TEMPS r0..r%lu", &last) != 1) return 0;
    const bool carryLevels = writableReads.carryLevels, knowsFormats = !disabled("INTEL_READ_FORMAT_FIX");
    if (!carryLevels && !knowsFormats) return 0;
    ReadableTwins twins(s);
    std::vector<std::string> out;
    unsigned changed = 0;
    auto temporary = [&] { return "r" + std::to_string(++last); };
    auto emit = [&](const std::string &line) { out.push_back("\t" + line + ";"); };
    auto emitDirection = [&](const std::string &texel) {  // the axis gets 1.0 or -1.0, the other two keep x and y
        const std::string side = temporary(), axis = side + ".x", isY = side + ".y", one = side + ".z", y = side + ".w";
        emit("AND " + one + ", " + texel + ".z, 1");
        emit("MOV_CND.nz " + one + ", " + one + ", 0xBF800000, 0x3F800000");
        emit("SHR " + axis + ", " + texel + ".z, 1");
        emit("AND " + isY + ", " + axis + ", 1");
        emit("MOV " + y + ", " + texel + ".y");
        const std::string alongX = temporary(), alongYOrZ = temporary();
        emit("MOV " + alongX + ".x, " + one);
        emit("MOV " + alongX + ".y, " + y);
        emit("MOV " + alongX + ".z, " + texel + ".x");
        emit("MOV " + alongYOrZ + ".x, " + texel + ".x");
        emit("MOV_CND.nz " + alongYOrZ + ".y, " + isY + ", " + one + ", " + y);
        emit("MOV_CND.nz " + alongYOrZ + ".z, " + isY + ", " + y + ", " + one);
        for (const char lane : {'x', 'y', 'z'}) {
            const std::string of = std::string(".") + lane;
            emit("MOV_CND.nz " + texel + of + ", " + axis + ", " + alongYOrZ + of + ", " + alongX + of);
        }
    };
    std::map<std::string, std::string> unknownFormats;  // by marker: 0 if it is bound, so if the port knows the format
    std::vector<std::string> questions;                 // for the markers' sizes, asked once at the shader's start
    auto isFormatUnknownTo = [&](const std::string &marker) {
        std::string &unknown = unknownFormats[marker];
        if (!unknown.empty()) return unknown;
        const std::string size = temporary();
        unknown = temporary() + ".x";
        for (const std::string &line : {"MOV " + unknown + ", 0", "RESINFO_UINT " + size + ", " + unknown + ", " + marker + ", 2D",
                                        "XOR " + size + ".x, " + size + ".x, " + std::to_string(kMarkerWidth),
                                        "XOR " + size + ".y, " + size + ".y, " + std::to_string(kMarkerHeight),
                                        "OR " + unknown + ", " + size + ".x, " + size + ".y"})
            questions.push_back("\t" + line + ";");
        return unknown;
    };
    for (const std::string &line : splitLines(s)) {
        std::string opcode;
        const std::vector<std::string> ops = instructionOperands(line, &opcode);
        if (opcode != "LD_UAV_TYPED" || ops.size() != 3) {
            out.push_back(line);
            continue;
        }
        const std::string result = operandRegister(ops[0]), given = operandRegister(ops[1]), &texture = ops[2], texel = temporary(), level = temporary() + ".x";
        const ReadableTwins::Twin twin = twins.of(texture);
        if (!carryLevels && twin.name.empty()) {
            out.push_back(line);
            continue;
        }
        emit("MOV " + texel + ", " + given);
        emit(carryLevels ? "SHR " + level + ", " + given + ".x, 16" : "MOV " + level + ", 0");
        if (carryLevels) emit("AND " + texel + ".x, " + given + ".x, 0xFFFF");
        const std::string value = temporary();
        auto emitPortRead = [&] { emit("LD_UAV_TYPED " + value + ", " + texel + "," + texture); };
        // The back end moves this read out of loops, as nothing writes what it knows as a texture that is only read. It then also runs where the port reads, and its
        // late answer puts old numbers into the cache that the port's reads and writes share (n132): there it reads outside the texture, which takes no memory.
        // Not on Ivy Bridge, where that wasn't seen, and where this made its back end read old numbers from a kernel's second texture on (i176).
        auto emitSamplerRead = [&](const std::string &portReadsIfZero) {
            if (!portReadsIfZero.empty() && !ivyBridgePlugin) emit("MOV_CND.nz " + texel + ".x, " + portReadsIfZero + ", " + texel + ".x, 0xFFFFFFFF");
            if (twin.takesDirection) emitDirection(texel);
            emit("MOV " + texel + ".w, " + level);
            std::string readable = twin.name;
            if (twin.firstOfArray >= 0) {
                const std::string index = temporary() + ".x";
                emit("IADD " + index + ", " + texture.substr(texture.find('[') + 1, texture.find(']') - texture.find('[') - 1) + ", " + std::to_string(twin.firstOfArray));
                readable = "t[" + index + "]";
            }
            emit(twin.name.empty() ? "LD_UAV_TYPED_SAMPLER " + value + ", " + texel + "," + texture : "LOAD " + value + ", " + texel + ", " + readable + ", " + twin.shape);
        };
        const bool canHangPort = twin.marker.empty() && ivyBridgePlugin;
        if (!twin.name.empty() && (!twin.isPortNeeded || canHangPort)) emitSamplerRead("");
        else {
            std::string isPortWrong = level;
            if (!twin.marker.empty()) {
                isPortWrong = isFormatUnknownTo(twin.marker);
                if (carryLevels) {
                    const std::string either = temporary() + ".x";
                    emit("OR " + either + ", " + level + ", " + isPortWrong);
                    isPortWrong = either;
                }
            }
            emit("IF_CND.z " + isPortWrong);
            emitPortRead();
            out.push_back("\tELSE;");
            emitSamplerRead(isPortWrong);
            out.push_back("\tENDIF;");
        }
        emit("MOV " + result + ", " + value);
        changed++;
    }
    if (!changed) return 0;
    out.insert(out.begin() + firstInstruction(out), questions.begin(), questions.end());
    s = joinLines(out);
    s.insert(s.find("\tDCL_UAVTYPED "), twins.declarations);
    declareTemporariesUpTo(s, last);
    return changed;
}

// ---- writes to arrays of cubes in kernels --------------------------------------------------------------------------------
// The GPU can't write a cube. The plugin declares one that a kernel writes as a 2D array and works out the layer, but not the elements of an
// array of cubes, u[r1.x], though their layers are worked out too: writes to them got lost on Ivy Bridge (i129).
static void countCubesNotLayers(std::string &s) {  // a 2D array's size has its layers in z, a cube array's its cubes
    static const std::string kSize = "\tRESINFO_UINT ", kElement = " u[", kShape = "CUBEARRAY;";
    unsigned long last = 0;
    if (s.find(kShape) == std::string::npos || sscanf(lineAt(s, std::min(s.find("DCL_TEMPS r0..r"), s.size())).c_str(), "DCL_TEMPS r0..r%lu", &last) != 1) return;
    std::vector<std::string> out;
    for (const std::string &line : splitLines(s)) {
        out.push_back(line);
        if (line.compare(0, kSize.size(), kSize) || line.find(kElement) == std::string::npos || line.find(kShape) == std::string::npos) continue;
        const std::string layers = line.substr(kSize.size(), line.find(',') - kSize.size()) + ".z";
        const std::string faces = "r" + std::to_string(last + 1) + ".x", cubes = "r" + std::to_string(last + 2) + ".x", rest = "r" + std::to_string(last + 3) + ".x";
        last += 3;
        out.push_back("\tMOV " + faces + ", 6;");
        out.push_back("\tUDIV " + cubes + ", " + rest + ", " + layers + ", " + faces + ";");
        out.push_back("\tMOV " + layers + ", " + cubes + ";");
    }
    s = joinLines(out);
    declareTemporariesUpTo(s, last);
}
static unsigned writesToArraysOfCubes(std::string &s) {
    static const std::string kDeclaration = "\tDCL_UAVTYPED ";
    if (s.find("\tDCL_THREADGROUP") == std::string::npos || s.find("\tSTORE_UAV_TYPED_L u[") == std::string::npos) return 0;
    if (disabled("INTEL_CUBE_ARRAY_WRITE_FIX")) return 0;
    unsigned changed = 0;
    for (size_t at = 0; (at = s.find(kDeclaration, at)) != std::string::npos; at++) {
        const size_t name = at + kDeclaration.size(), comma = s.find(", ", name), shape = comma + 2, end = s.find(',', shape);
        const std::string declared = s.substr(shape, end - shape);
        if (declared != "CUBE" && declared != "CUBEARRAY") continue;
        if (s.find(", " + s.substr(name, comma - name) + ", ") != std::string::npos) continue;  // a single cube that is asked for its size
        s.replace(shape, declared.size(), "2D_ARRAY");
        changed++;
    }
    if (changed) countCubesNotLayers(s);
    return changed;
}

// ---- cubes in argument buffers that a kernel reads -----------------------------------------------------------------------
// Haswell's plugin makes the textures of an argument buffer arguments of the function, and marks them in the metadata and in the text. It declares a
// cube that a kernel reads once more, as a 2D array, and left the mark out there: the driver took the app's own texture with that index instead, so the
// kernel read that, or 0 if there was none (i138).
struct FlatCube {
    int binding;
    bool isInArgumentBuffer;
};
static thread_local std::vector<FlatCube> flatCubes;  // of the module whose text comes next on this thread, in the order of its arguments
static unsigned markFlatCubesOfArgumentBuffers(std::string &s) {
    static const std::string kDeclaration = "\tDCL_RESOURCE t", kFlat = ", 2D_ARRAY, ", kLocation = "LOCATION_INDEX, ", kUnmarked = "EMULATION_ARGUMENT, FALSE";
    if (flatCubes.empty() || disabled("INTEL_ARGUMENT_CUBE_FIX")) return 0;
    std::map<int, std::vector<size_t>> declared;  // where, by index
    for (size_t at = 0; (at = s.find(kDeclaration, at)) != std::string::npos; at++) {
        const size_t name = at + kDeclaration.size() - 1, end = s.find(',', name), location = s.find(kLocation, end);
        const bool isFlat = !s.compare(end, kFlat.size(), kFlat), isReadAsCube = s.find(", " + s.substr(name, end - name) + ", CUBE") != std::string::npos;
        if (isFlat && isReadAsCube && location != std::string::npos) declared[atoi(&s[location + kLocation.size()])].push_back(at);
    }
    std::vector<size_t> unmarked;
    for (const auto &[binding, places] : declared) {
        std::vector<FlatCube> cubes;
        std::copy_if(flatCubes.begin(), flatCubes.end(), std::back_inserter(cubes), [index = binding](const FlatCube &cube) { return cube.binding == index; });
        if (cubes.size() != places.size()) continue;
        for (size_t k = 0; k < cubes.size(); k++)
            if (const size_t mark = s.find(kUnmarked, places[k]); cubes[k].isInArgumentBuffer && mark < s.find('}', places[k])) unmarked.push_back(mark);
    }
    std::sort(unmarked.rbegin(), unmarked.rend());
    for (const size_t mark : unmarked) s.replace(mark, kUnmarked.size(), "EMULATION_ARGUMENT, TRUE");
    return (unsigned)unmarked.size();
}

// ---- writes to buffer textures in vertex functions -----------------------------------------------------------------------
// The plugin writes with STORE_UAV_TYPED there, which iCBE refuses for a texture declared as BUFFER (i124). As 1D the same texel gets written:
// the GPU takes the kind of texture from the one that is bound. Kernels and fragment functions write with STORE_UAV_TYPED_L, which takes both.
static unsigned vertexBufferWrites(std::string &s) {
    static const std::string kWrite = "\tSTORE_UAV_TYPED ";
    if (disabled("INTEL_VERTEX_BUFFER_WRITE_FIX")) return 0;
    unsigned changed = 0;
    for (size_t at = 0; (at = s.find(kWrite, at)) != std::string::npos; at++) {
        const size_t name = at + kWrite.size();
        const std::string start = "\tDCL_UAVTYPED " + s.substr(name, s.find(',', name) - name) + ", ";
        const size_t shape = s.find(start + "BUFFER,");
        if (shape == std::string::npos) continue;
        s.replace(shape + start.size(), strlen("BUFFER"), "1D");
        changed++;
    }
    return changed;
}

// ---- buffer textures of an array read at one place in vertex functions ---------------------------------------------------
// iCBE fails where a vertex function reads two buffer textures at the same place and an array's index names one of them (`LOAD r, r48, t[r59.x], 1D`):
// `t[pick].read(at)` and `t[pick + 1].read(at)` or `u.read(at)`, and since i135's fix `t[0]` and `t[1]` next to a picked one (i145). It seems to take t[...] for
// t0's kind: with a buffer texture as the first one, the reads of an array of other textures failed, too, as in a loop over its elements. Each further read gets a
// copy of the place that iCBE doesn't see through: bits flipped and flipped back, others for each copy, since it would join equal ones. On Haswell the plugin
// copies the place for every read and may work it out twice, so equal places are found by their values.
static unsigned separateBufferPlaces(std::string &s) {
    static const std::string kPicked = " t[";
    enum { kFlippedBits = 0x55550000 };
    const bool isVertex = s.find("\tVERTEXSHADER ") != std::string::npos || s.find("\tDOMAINSHADER ") != std::string::npos;
    if (disabled("INTEL_BUFFER_PLACE_FIX") || !isVertex || s.find(", BUFFER,") == std::string::npos) return 0;
    unsigned long last = 0;
    if (sscanf(s.c_str() + std::min(s.find("DCL_TEMPS r0..r"), s.size()), "DCL_TEMPS r0..r%lu", &last) != 1) return 0;
    std::vector<std::string> out;
    std::map<std::string, bool> places;  // and whether an array's index named a texture read there
    LaneValues values;
    unsigned separated = 0;
    for (std::string &line : splitLines(s)) {
        std::string opcode;
        const std::vector<std::string> ops = instructionOperands(line, &opcode);
        const bool isRead = opcode == "LOAD" && ops.size() == 4, isPicked = isRead && !ops[2].compare(0, kPicked.size(), kPicked);
        const std::string place = isPicked || (isRead && s.find("\tDCL_RESOURCE" + ops[2] + ", BUFFER,") != std::string::npos) ? operandRegister(ops[1]) : "";
        bool isSamePlace = false;
        if (!place.empty() && ops[1] == " " + place) {
            const auto [known, isFirst] = places.insert({values.of(place + ".x"), isPicked});  // a buffer has no y and z
            isSamePlace = !isFirst && (isPicked || known->second);
            known->second |= isPicked;
        }
        if (!ops.empty() && opcode.compare(0, 4, "DCL_")) values.execute(opcode, ops);
        if (isSamePlace) {
            const std::string flipped = "r" + std::to_string(++last) + ".x", copy = "r" + std::to_string(++last), bits = std::to_string(kFlippedBits + separated);
            out.push_back("\tXOR " + flipped + ", " + place + ".x, " + bits + ";");
            out.push_back("\tXOR " + copy + ".x, " + flipped + ", " + bits + ";");
            for (const char *lane : {".y", ".z", ".w"}) out.push_back("\tMOV " + copy + lane + ", " + place + lane + ";");
            line = "\tLOAD " + ops[0].substr(ops[0].find_first_not_of(' ')) + ", " + copy + "," + ops[2] + "," + ops[3] + ";";
            separated++;
        }
        out.push_back(line);
    }
    if (!separated) return 0;
    s = joinLines(out);
    declareTemporariesUpTo(s, last);
    return separated;
}

// ---- vertex attributes with 10 + 10 + 10 + 2 bits ------------------------------------------------------------------------
// The GPU can't fetch these signed: iCBE's code extends the signs, of the inputs that the plugin names. The plugin takes attribute n for
// input n, but the inputs are the attributes that the shader uses, in the order it declares them: another input got the signs (i128).
struct VertexFormats {  // in an MTLIntelCompilerInput, by attribute
    enum { kOffset = 0x24, kCount = 31 };
    uint32_t values[kCount];
    bool given;
};
static thread_local std::vector<unsigned> attributeOfInput;  // in the vertex function iCBE compiles next on this thread
static std::vector<unsigned> attributesByInput(const std::string &s) {
    static const std::string kInput = "\tDCL_INPUT i", kAttribute = "LOCATION_INDEX, ";
    std::vector<unsigned> attributes;
    for (size_t at = 0; (at = s.find(kInput, at)) != std::string::npos; at++) {
        const size_t end = s.find('\n', at), place = s.find(kAttribute, at);
        if (s.find(", UNKNOWN =", at) > end || place == std::string::npos) continue;  // the vertex's number, for one
        const unsigned long input = strtoul(&s[at + kInput.size()], nullptr, 10), attribute = strtoul(&s[place + kAttribute.size()], nullptr, 10);
        if (input >= VertexFormats::kCount || attribute >= VertexFormats::kCount) return {};
        if (attributes.size() <= input) attributes.resize(input + 1, VertexFormats::kCount);
        attributes[input] = (unsigned)attribute;
    }
    return attributes;
}
static void (*originalPrepareInputs)(void *state, const void *request);
static void prepareInputs(void *state, const void *request) {
    VertexFormats asked;
    memcpy(&asked, (const char *)request + VertexFormats::kOffset, sizeof asked);
    struct { char before[VertexFormats::kOffset]; VertexFormats formats; } ordered = {};  // all that the original reads
    ordered.formats.given = asked.given;
    for (size_t input = 0; input < attributeOfInput.size(); input++)
        if (attributeOfInput[input] < VertexFormats::kCount) ordered.formats.values[input] = asked.values[attributeOfInput[input]];
    originalPrepareInputs(state, &ordered);
}

// ---- samplers of integer cubes in kernels --------------------------------------------------------------------------------
// The hardware looks up 2x2 texels even for a nearest sample. At a cube's corner one is missing, and an integer format then gives 0, unless the
// sampler has a color key. iCBE gives one to a sampler written in a kernel, and the driver to one of the app's, if it goes with an integer cube.
// But iCBE takes a sampler's number for that of its texture, so it asks about another texture or none: the last texel of each face was 0 (i143).
// The kernel's text has the answer for both.
struct SampledTextures {
    uint32_t slots;  // the app's, a bit for each
    bool hasIntegerCube;
};
static thread_local std::map<unsigned long, SampledTextures> texturesOfSampler;  // by its number in the kernel iCBE compiles next on this thread
static std::map<unsigned long, SampledTextures> texturesBySampler(const std::string &s) {
    static const std::string kDeclaration = "\tDCL_RESOURCE t", kPlace = "LOCATION_INDEX, ", kList = "SAMPLER_NUM, [";
    std::map<unsigned long, SampledTextures> samplers;
    for (size_t at = 0; (at = s.find(kDeclaration, at)) != std::string::npos; at++) {
        const std::string declaration = s.substr(at, s.find('}', at) - at), title = lineAt(declaration, 0);
        const size_t place = declaration.find(kPlace), list = declaration.find(kList);
        if (list == std::string::npos) continue;
        const bool isCube = title.find(", CUBE") != std::string::npos, isInteger = title.find(", UINT") != std::string::npos || title.find(", SINT") != std::string::npos;
        const bool isExtra = declaration.find("EMULATION_ARGUMENT, FALSE") == std::string::npos;  // in a list of its own
        unsigned index, element;
        const bool hasSlot = !isExtra && place != std::string::npos && sscanf(&declaration[place + kPlace.size()], "%u, %u", &index, &element) == 2 && index + element < 32;
        for (size_t number = list + kList.size(); number != std::string::npos; number = declaration.find_first_of("0123456789", declaration.find(',', number))) {
            SampledTextures &textures = samplers[strtoul(&declaration[number], nullptr, 10)];  // 4294967295 if there are none, which no sampler has
            textures.slots |= hasSlot ? 1u << (index + element) : 0;
            textures.hasIntegerCube |= isCube && isInteger;
        }
    }
    return samplers;
}
typedef unsigned (*NoteTextures)(const void *processor, const void *textures, const void *declarations, uint32_t *mask, unsigned sampler);
typedef unsigned (*CheckForCube)(const void *processor, const void *annotations, const void *kernel, unsigned sampler, uint32_t *needsKey);
static NoteTextures originalNoteTextures;
static CheckForCube originalCheckForCube;
static unsigned noteTextures(const void *processor, const void *textures, const void *declarations, uint32_t *mask, unsigned sampler) {
    const unsigned result = originalNoteTextures(processor, textures, declarations, mask, sampler);
    if (const auto known = texturesOfSampler.find(sampler); known != texturesOfSampler.end()) *mask = known->second.slots;  // for the driver
    return result;
}
static unsigned checkForCube(const void *processor, const void *annotations, const void *kernel, unsigned sampler, uint32_t *needsKey) {
    enum { kSuccess = 1 };
    const auto known = texturesOfSampler.find(sampler);
    if (known == texturesOfSampler.end()) return originalCheckForCube(processor, annotations, kernel, sampler, needsKey);
    *needsKey = known->second.hasIntegerCube;
    return kSuccess;
}

// ---- immediates assembled into vectors with per-pixel values ---------------------------------------------------------
// In a long fragment function iCBE gets the immediate lanes of a MOV_SWZ that mixes immediates and per-pixel values
// right in only one pixel of eight (i11). FMAX(FMIN(p, -inf), c) is c for any per-pixel p, so those lanes are computed
// per pixel; exact for normal floats and zero, other bit patterns are left alone.
static bool exactThroughFmax(const std::string &immediate) {  // "0x3F800000": a normal float or a zero
    if (immediate.compare(0, 2, "0x") || immediate.size() < 3 || immediate.size() > 10 ||
        immediate.find_first_not_of("0123456789abcdefABCDEF", 2) != std::string::npos)
        return false;
    uint32_t bits = (uint32_t)strtoul(immediate.c_str() + 2, nullptr, 16), exponent = (bits >> 23) & 0xff;
    return (bits & 0x7fffffff) == 0 || (exponent != 0 && exponent != 0xff);
}
static unsigned perPixelSwizzleImmediates(std::string &s) {
    if (disabled("INTEL_SWIZZLE_IMMEDIATE_FIX") || s.find("MOV_SWZ") == std::string::npos) return 0;
    size_t temps = s.find("DCL_TEMPS r0..r");
    if (temps == std::string::npos) return 0;
    unsigned long next = strtoul(s.c_str() + temps + 15, nullptr, 10) + 1;
    std::vector<std::string> lines = splitLines(s);
    auto trim = [](const std::string &t) {
        size_t a = t.find_first_not_of(' '), b = t.find_last_not_of(' ');
        return a == std::string::npos ? std::string() : t.substr(a, b - a + 1);
    };
    std::map<std::string, std::string> immediate;  // registers set once, by MOV rN.x, 0x...: their value ("" otherwise)
    for (const std::string &line : lines) {
        std::string opcode;
        std::vector<std::string> ops = instructionOperands(line, &opcode);
        if (ops.empty() || !opcode.compare(0, 4, "DCL_")) continue;
        std::string dst = operandRegister(ops[0]);
        if (dst.empty()) continue;
        bool isImmediate = opcode == "MOV" && ops.size() == 2 && trim(ops[0]) == dst + ".x" && !trim(ops[1]).compare(0, 2, "0x");
        immediate[dst] = isImmediate && !immediate.count(dst) ? trim(ops[1]) : std::string();
    }
    std::vector<std::string> out;
    unsigned fixed = 0;
    for (std::string &line : lines) {
        std::string opcode;
        std::vector<std::string> ops = instructionOperands(line, &opcode);
        if (opcode != "MOV_SWZ" || ops.size() != 5) { out.push_back(line); continue; }
        std::string dst = trim(ops[0]), reg = operandRegister(dst);
        std::string mask = dst.size() > reg.size() + 1 && dst[reg.size()] == '.' ? dst.substr(reg.size() + 1) : "xyzw";
        std::vector<std::string> sources(ops.begin() + 1, ops.end());
        std::string perPixel;  // a per-pixel source: a register not set by an immediate, or an input
        for (std::string &src : sources) {
            src = trim(src);
            std::string r = operandRegister(src);
            bool input = src.size() > 1 && src[0] == 'i' && isdigit((unsigned char)src[1]);
            if (perPixel.empty() && ((!r.empty() && immediate[r].empty()) || input)) perPixel = src;
        }
        if (perPixel.empty()) { out.push_back(line); continue; }
        std::string indent = line.substr(0, line.find_first_not_of(" \t"));
        std::map<std::string, std::string> made;  // immediate -> its per-pixel register
        bool changed = false;
        for (size_t lane = 0; lane < 4; lane++) {
            if (mask.find("xyzw"[lane]) == std::string::npos) continue;
            std::string &src = sources[lane], r = operandRegister(src);
            std::string value = !r.empty() && src == r + ".x" ? immediate[r] : (src.compare(0, 2, "0x") ? std::string() : src);
            if (value.empty() || !exactThroughFmax(value)) continue;
            if (!made.count(value)) {
                std::string low = "r" + std::to_string(next++), computed = "r" + std::to_string(next++);
                out.push_back(indent + "FMIN " + low + ".x, " + perPixel + ", 0xFF800000;");
                out.push_back(indent + "FMAX " + computed + ".x, " + low + ".x, " + value + ";");
                made[value] = computed + ".x";
            }
            src = made[value];
            changed = true;
        }
        if (!changed) { out.push_back(line); continue; }
        out.push_back(indent + "MOV_SWZ " + dst + ", " + sources[0] + ", " + sources[1] + ", " + sources[2] + ", " + sources[3] + ";");
        fixed++;
    }
    if (!fixed) return 0;
    std::string result = joinLines(out);
    size_t t = result.find("DCL_TEMPS r0..r");
    result.replace(t, result.find(';', t) - t, "DCL_TEMPS r0..r" + std::to_string(next - 1));
    s = result;
    return fixed;
}

// ---- vertex IDs in indirect draws ---------------------------------------------------------------------------------
// In indexed indirect draws VERTEXID leaves out the base vertex unless the shader's system-value constants (c0) also
// list BASE_VERTEX_ID, so vertex shaders that read VERTEXID get it declared (i13). On Ivy Bridge, direct draws after an
// indirect one also need LegacyMetalCompat/IvyBridgeDraws.m.
static bool declareBaseVertex(std::string &s) {
    if (s.find("VERTEXSHADER") == std::string::npos || s.find(", VERTEXID;") == std::string::npos ||
        s.find("BASE_VERTEX_ID") != std::string::npos || disabled("INTEL_BASE_VERTEX_FIX"))
        return false;
    size_t block = s.find("DCL_CONSTANTREGISTER c0 =");
    if (block != std::string::npos) {
        size_t end = s.find("};", block), unused = s.find("UNUSED", block);
        if (end == std::string::npos || unused == std::string::npos || unused > end) return false;
        s.replace(unused, 6, "BASE_VERTEX_ID");
        return true;
    }
    size_t input = s.find("\tDCL_INPUT");
    if (input == std::string::npos) return false;
    s.insert(input, "\tDCL_CONSTANTREGISTER c0 =\n\t{\n\t\tBASE_VERTEX_ID, 0, 0,\n\t\tUNUSED, 0, 0,\n\t\tUNUSED, 0, 0,\n\t\tUNUSED, 0, 0\n\t};\n");
    return true;
}

// ---- fine derivatives -------------------------------------------------------------------------------------------------
// MSL's dfdx / dfdy are fine, but iCBE evaluates the IGIL writer's GRADIENT_X / GRADIENT_Y coarse, one difference per
// 2x2 quad. They become GRADIENT_X_FINE / GRADIENT_Y_FINE (i15).
static unsigned fineGradients(std::string &s) {
    if (disabled("INTEL_FINE_DERIVATIVES_FIX")) return 0;
    unsigned n = 0;
    for (size_t pos = 0; (pos = s.find("GRADIENT_", pos)) != std::string::npos; pos += 9) {
        if (pos && !isspace((unsigned char)s[pos - 1])) continue;
        if (s.compare(pos, 11, "GRADIENT_X ") && s.compare(pos, 11, "GRADIENT_Y ")) continue;
        s.insert(pos + 10, "_FINE");
        n++;
    }
    return n;
}

// ---- explicit-LOD sample coordinates ---------------------------------------------------------------------------------
// For SAMPLE_LC the IGIL writer builds coordinates and LOD in the destination register but names the coordinate register
// as the operand, whose w iCBE reads as the LOD and nothing wrote (i24, i78). The operand becomes the destination
// register. Not cube arrays: their w is the array index and the back end finds the LOD elsewhere (a09).
static unsigned sampleLodOperands(std::string &s) {
    if (disabled("INTEL_SAMPLE_LOD_OPERAND_FIX") || s.find("\tSAMPLE_L") == std::string::npos) return 0;
    unsigned n = 0;
    size_t previous[2] = {std::string::npos, std::string::npos};  // starts of the two lines before this one
    for (size_t pos = 0; pos < s.size();) {
        size_t eol = s.find('\n', pos);
        if (eol == std::string::npos) eol = s.size();
        if (eol > pos) {
            char op[32];
            unsigned d, c;
            int at = 0;
            if (sscanf(lineAt(s, pos).c_str(), "\t%31[A-Z_] r%u, r%u(%n", op, &d, &c, &at) == 3 && at && !strncmp(op, "SAMPLE_L", 8) && d != c &&
                previous[0] != std::string::npos) {
                char coords[64], lod[64];
                snprintf(coords, sizeof coords, "\tMOV r%u.xyz, r%u.xyzx;", d, c);
                snprintf(lod, sizeof lod, "\tMOV r%u.w, ", d);
                auto endsWith = [&](const char *tail) { size_t k = strlen(tail); return eol >= pos + k && !s.compare(eol - k, k, tail); };
                bool shape = endsWith(", 2D;") || endsWith(", 2D_ARRAY;") || endsWith(", CUBE;");
                if (shape && !s.compare(previous[0], strlen(coords), coords) && !s.compare(previous[1], strlen(lod), lod)) {
                    size_t operand = s.find(" r", pos + strlen(op) + 1);  // the coordinate operand, after "rD,"
                    operand = s.find(" r", operand + 2);
                    std::string replacement = " r" + std::to_string(d) + "(";
                    size_t old = operand + 2 + std::to_string(c).size() + 1 - operand;
                    s.replace(operand, old, replacement);
                    eol = s.find('\n', pos);
                    if (eol == std::string::npos) eol = s.size();
                    n++;
                }
            }
            previous[0] = previous[1];
            previous[1] = pos;
            if (s.compare(pos, 1, "\t") || eol - pos < 2) previous[0] = previous[1] = std::string::npos;  // blank or label: no pattern across it
        }
        pos = eol + 1;
    }
    return n;
}

// ---- cube comparisons at a level ----------------------------------------------------------------------------------------
// iCBE takes a cube array's SAMPLE_LC level from rC.w, the array index, so layer n compared at level n (i79). The
// projective SAMPLE_PLC takes the level as an operand but divides coordinates and reference by rC.w, so they are first
// multiplied by max(index, 2^-8); the reference can come back one ulp off (FIXES.md, known limitations). In vertex functions,
// tessellated ones too, it doesn't divide the reference, so nothing is multiplied there, but there a plain cube's SAMPLE_LC
// loses its level too. A plain cube has no index: its rC.w becomes 1.
enum CubeCompare { kArrayDivided, kArrayAsItIs, kPlainCube };
static unsigned cubeCompareLevelsOf(CubeCompare kind, std::string &s) {
    const char *const shape = kind == kPlainCube ? ", CUBE;" : ", CUBEARRAY;";
    if (disabled("INTEL_CUBE_ARRAY_LEVEL_FIX") || s.find(shape) == std::string::npos) return 0;
    const size_t shapeLength = strlen(shape);
    size_t decl = s.find("\tDCL_TEMPS r0..r");
    unsigned last = 0;
    int declLen = 0;
    if (decl == std::string::npos || sscanf(s.c_str() + decl, "\tDCL_TEMPS r0..r%u;%n", &last, &declLen) != 1 || !declLen) return 0;
    unsigned a = last + 1, b = last + 2, n = 0;
    size_t previous = std::string::npos;
    for (size_t pos = 0; pos < s.size();) {
        size_t eol = s.find('\n', pos);
        if (eol == std::string::npos) eol = s.size();
        unsigned d, c, d2;
        int at = 0;
        if (eol > pos && previous != std::string::npos && eol - pos >= shapeLength &&
            sscanf(lineAt(s, pos).c_str(), "\tSAMPLE_LC r%u, r%u(%n", &d, &c, &at) == 2 && at &&
            !s.compare(eol - shapeLength, shapeLength, shape) && sscanf(lineAt(s, previous).c_str(), "\tMOV r%u.w, ", &d2) == 1 && d2 == d) {
            // "(OFFSETS), tT, sS, REF, <shape>;" after "rC("
            std::string tail = s.substr(pos + at, eol - (pos + at));
            size_t close = tail.find("), ");
            size_t refEnd = tail.rfind(shape);
            size_t refStart = refEnd == std::string::npos ? std::string::npos : tail.rfind(", ", refEnd - 1);
            if (close != std::string::npos && refStart != std::string::npos && refStart > close) {
                std::string offsets = tail.substr(0, close), resources = tail.substr(close + 3, refStart - (close + 3));
                std::string ref = tail.substr(refStart + 2, refEnd - (refStart + 2));
                auto r = [](unsigned k) { return "r" + std::to_string(k); };
                std::string prepared, coordinates = r(a);
                if (kind == kArrayDivided) {
                    prepared = "\tFMAX " + r(a) + ".w, " + r(c) + ".wwww, 0x3B800000;\n\tFMUL " + r(a) + ".xyz, " + r(c) + ".xyzx, " + r(a) +
                               ".wwww;\n\tFMUL " + r(b) + ".x, " + ref + ", " + r(a) + ".w;\n";
                    ref = r(b) + ".x";
                } else if (kind == kPlainCube) {
                    prepared = "\tMOV " + r(a) + ".xyz, " + r(c) + ".xyzx;\n\tMOV " + r(a) + ".w, 0x3F800000;\n";
                } else {
                    coordinates = r(c);
                }
                std::string rest = prepared + "\tSAMPLE_PLC " + r(d) + ", " + coordinates + "(" + offsets + "), " + resources + ", " + r(d) + ".w, " + ref + shape;
                s.replace(pos, eol - pos, rest);
                eol = s.find('\n', pos + rest.size() - 1);
                if (eol == std::string::npos) eol = s.size();
                n++;
            }
        }
        previous = eol > pos ? pos : std::string::npos;
        pos = eol + 1;
    }
    if (n) {
        char newDecl[64];
        snprintf(newDecl, sizeof newDecl, "\tDCL_TEMPS r0..r%u;", b);
        s.replace(decl, declLen, newDecl);
    }
    return n;
}
static unsigned cubeCompareLevels(std::string &s) {
    const bool isVertex = s.find("\tVERTEXSHADER ") != std::string::npos || s.find("\tDOMAINSHADER ") != std::string::npos;
    if (!isVertex) return cubeCompareLevelsOf(kArrayDivided, s);
    const unsigned arrays = cubeCompareLevelsOf(kArrayAsItIs, s);
    return arrays + cubeCompareLevelsOf(kPlainCube, s);
}

// ---- a narrow mask after a narrower one --------------------------------------------------------------------------------
// iCBE takes AND rC, rB, 0xFFFF after AND rB, rA, 255 for a 16-bit zero-extension of rA and drops the 255 (i29). The
// second AND changes nothing, so it becomes a MOV.
static unsigned redundantNarrowMasks(std::string &s) {
    if (disabled("INTEL_NARROW_MASK_FIX")) return 0;
    unsigned n = 0;
    size_t previous = std::string::npos;
    for (size_t pos = 0; pos < s.size();) {
        size_t eol = s.find('\n', pos);
        if (eol == std::string::npos) eol = s.size();
        if (eol == pos) { pos = eol + 1; continue; }
        unsigned c, b, b2, a;
        char mask[32], first[32];
        int at = 0;
        if (previous != std::string::npos && sscanf(lineAt(s, pos).c_str(), "\tAND r%u.x, r%u.x, %31[0-9A-Fx];%n", &c, &b, mask, &at) == 3 && at &&
            sscanf(lineAt(s, previous).c_str(), "\tAND r%u.x, r%u.x, %31[0-9A-Fx];", &b2, &a, first) == 3 && b2 == b) {
            unsigned long outer = strtoul(mask, nullptr, 0), inner = strtoul(first, nullptr, 0);
            if ((outer == 0xFFFF || outer == 0xFF) && inner && (inner & ~outer) == 0) {
                char replacement[64];
                int len = snprintf(replacement, sizeof replacement, "\tMOV r%u.x, r%u.x;", c, b);
                s.replace(pos, (size_t)at, replacement, (size_t)len);
                eol = s.find('\n', pos);
                if (eol == std::string::npos) eol = s.size();
                n++;
            }
        }
        previous = pos;
        pos = eol + 1;
    }
    return n;
}

// ---- sign extensions, in the IGIL text --------------------------------------------------------------------------------
// iCBE keeps STOI / BTOI results in 16- / 8-bit registers and extends them where they are read; merged (MOV_CND) with a
// 32-bit value they were read back zero-extended (i45, i57). They become SHL / SAR pairs, which iCBE computes on 32 bits.
static unsigned signExtensions(std::string &s) {
    if (disabled("INTEL_SIGN_EXTEND_FIX") || (s.find("\tSTOI ") == std::string::npos && s.find("\tBTOI ") == std::string::npos)) return 0;
    size_t temps = s.find("\tDCL_TEMPS r0..r");
    if (temps == std::string::npos) return 0;
    unsigned last = (unsigned)strtoul(s.c_str() + temps + 16, nullptr, 10);
    std::vector<std::string> lines = splitLines(s);
    unsigned n = 0;
    for (std::string &l : lines) {
        unsigned d, src;
        char op[8];
        int at = 0;
        // scalar (r.x) and whole-vector (r) forms: a vector STOI of AND results lost the sign the same way when the max
        // that read its lanes wrote them back (VEC=1 seed 4647, i57)
        bool scalar = sscanf(l.c_str(), "\t%7[A-Z] r%u.x, r%u.x;%n", op, &d, &src, &at) == 3 && at == (int)l.size();
        bool vector = !scalar && sscanf(l.c_str(), "\t%7[A-Z] r%u, r%u;%n", op, &d, &src, (at = 0, &at)) == 3 && at == (int)l.size();
        if (!scalar && !vector) continue;
        unsigned shift = !strcmp(op, "STOI") ? 16 : !strcmp(op, "BTOI") ? 24 : 0;
        if (!shift) continue;
        unsigned up = ++last;
        const char *c = scalar ? ".x" : "";
        char buffer[160];
        snprintf(buffer, sizeof buffer, "\tSHL r%u%s, r%u%s, %u;\n\tSAR r%u%s, r%u%s, %u;", up, c, src, c, shift, d, c, up, c, shift);
        l = buffer;
        n++;
    }
    if (!n) return 0;
    std::string out = joinLines(lines);
    declareTemporariesUpTo(out, last);
    s = out;
    return n;
}

// ---- signed compares of a sum with zero, in the IGIL text ---------------------------------------------------------
// In pixel and vertex shaders iCBE folds (x + C) < 0 into x < -C as if the add couldn't wrap, likewise > 0 (i65). Such
// compares become tests of the sum's sign bit and, for > 0 and <= 0, of the sum being 0.
static unsigned signTestsOfSums(std::string &s) {
    if (disabled("INTEL_SUM_SIGN_TEST_FIX") || (s.find("\tPIXELSHADER") == std::string::npos && s.find("\tVERTEXSHADER") == std::string::npos))
        return 0;
    size_t temps = s.find("\tDCL_TEMPS r0..r");
    if (temps == std::string::npos) return 0;
    unsigned last = (unsigned)strtoul(s.c_str() + temps + 16, nullptr, 10);
    std::vector<std::string> lines = splitLines(s);
    std::set<unsigned> zeros, sums;  // registers last set by MOV r.x, 0 / by an IADD
    unsigned n = 0;
    for (std::string &l : lines) {
        unsigned d, a, b;
        int at = 0;
        char op[16], pred[4];
        if (sscanf(l.c_str(), "\tICMP.%3[a-z] r%u.x, r%u.x, r%u.x;%n", pred, &d, &a, &b, &at) == 4 && at == (int)l.size()) {
            static const char *const kPreds[4] = {"lt", "ge", "gt", "le"}, *const kSwapped[4] = {"gt", "le", "lt", "ge"};
            int k = 0;
            while (k < 4 && strcmp(pred, kPreds[k])) k++;
            bool sumFirst = sums.count(a) && zeros.count(b), sumSecond = zeros.count(a) && sums.count(b);
            if (k < 4 && (sumFirst || sumSecond)) {
                unsigned sum = sumFirst ? a : b, zero = sumFirst ? b : a, sign = ++last;
                const char *p = sumFirst ? kPreds[k] : kSwapped[k];  // as sum <p> 0
                char buffer[320];
                if (!strcmp(p, "lt") || !strcmp(p, "ge"))  // negative: the sign bit set; >= 0: clear
                    snprintf(buffer, sizeof buffer, "\tSHR r%u.x, r%u.x, 31;\n\tICMP.%s r%u.x, r%u.x, r%u.x;", sign, sum, !strcmp(p, "lt") ? "ne" : "eq", d, sign, zero);
                else {  // > 0: neither negative nor zero; <= 0: either
                    unsigned isZero = ++last, either = ++last;
                    snprintf(buffer, sizeof buffer,
                             "\tSHR r%u.x, r%u.x, 31;\n\tICMP.eq r%u.x, r%u.x, r%u.x;\n\tAND r%u.x, r%u.x, 0x1;\n\tOR r%u.x, r%u.x, r%u.x;\n\tICMP.%s r%u.x, r%u.x, r%u.x;",
                             sign, sum, isZero, sum, zero, isZero, isZero, either, sign, isZero, !strcmp(p, "gt") ? "eq" : "ne", d, either, zero);
                }
                l = buffer;
                n++;
            }
        }
        // what the line leaves in its destination register
        if (sscanf(l.c_str(), "\t%15s r%u", op, &d) == 2) {
            zeros.erase(d), sums.erase(d);
            if (!strcmp(op, "IADD")) sums.insert(d);
            else if (!strcmp(op, "MOV") && sscanf(l.c_str(), "\tMOV r%u.x, 0;%n", &d, (at = 0, &at)) == 1 && at == (int)l.size()) zeros.insert(d);
        }
    }
    if (!n) return 0;
    std::string out = joinLines(lines);
    declareTemporariesUpTo(out, last);
    s = out;
    return n;
}

// ---- negations feeding a signed divide, in the IGIL text ------------------------------------------------------------
// iCBE folds a negation (IADD r, 0, -x) into the IDIV that reads it as a source modifier and drops it (i26), also when it
// reaches the divide through copies, merges or folded operations (i60, i61). So in a shader with an IDIV every such
// negation becomes XOR -1 and IADD 1.
static unsigned negatedDivideOperands(std::string &s) {
    if (disabled("INTEL_SIGNED_DIV_NEG_FIX") || s.find("\tIDIV ") == std::string::npos) return 0;
    size_t temps = s.find("\tDCL_TEMPS r0..r");
    if (temps == std::string::npos) return 0;
    unsigned last = (unsigned)strtoul(s.c_str() + temps + 16, nullptr, 10);
    std::vector<std::string> lines = splitLines(s);
    std::map<unsigned, int> definitions;
    std::set<unsigned> zeros;  // registers whose only definition is MOV rN.x, 0
    for (const std::string &l : lines) {
        unsigned d;
        if (sscanf(l.c_str(), "\t%*[A-Za-z_0-9.] r%u", &d) != 1) continue;
        definitions[d]++;
        int at = 0;
        if (sscanf(l.c_str(), "\tMOV r%u.x, 0;%n", &d, &at) == 1 && at == (int)l.size()) zeros.insert(d);
    }
    unsigned n = 0;
    for (std::string &l : lines) {
        unsigned d, z, x;
        int at = 0;
        if (sscanf(l.c_str(), "\tIADD r%u.x, r%u.x, -r%u.x;%n", &d, &z, &x, &at) != 3 || at != (int)l.size()) continue;
        if (!zeros.count(z) || definitions[z] != 1) continue;
        unsigned flipped = ++last;
        char buffer[160];
        snprintf(buffer, sizeof buffer, "\tXOR r%u.x, r%u.x, -1;\n\tIADD r%u.x, r%u.x, 1;", flipped, x, d, flipped);
        l = buffer;
        n++;
    }
    if (!n) return 0;
    std::string out = joinLines(lines);
    declareTemporariesUpTo(out, last);
    s = out;
    return n;
}

// ---- loop-carried copies before a loop's exit ------------------------------------------------------------------------
// iCBE propagates a copy taken at the top of a loop body (MOV rOld, rNext) past the next iteration's MOV rNext before
// BREAK_CND, so after the loop rOld held the value of an iteration that never ran (i41). Copies whose register isn't
// read outside the loop move after the BREAK_CND.
static unsigned loopExitCopies(std::string &s) {
    if (disabled("INTEL_LOOP_EXIT_COPY_FIX") || s.find("\tBREAK_CND") == std::string::npos) return 0;
    std::vector<std::string> lines = splitLines(s);
    // registers each line mentions, and the register a line only sets (MOV rN.x, <operand>)
    std::vector<std::set<unsigned>> mentions(lines.size());
    std::vector<int> moveTarget(lines.size(), -1);
    std::vector<std::string> moveSource(lines.size());
    for (size_t i = 0; i < lines.size(); i++) {
        const std::string &l = lines[i];
        for (size_t k = 0; k + 1 < l.size(); k++)
            if (l[k] == 'r' && isdigit((unsigned char)l[k + 1]) && (k == 0 || !isalnum((unsigned char)l[k - 1])))
                mentions[i].insert((unsigned)strtoul(l.c_str() + k + 1, nullptr, 10));
        unsigned d;
        char source[64];
        int at = 0;
        if (sscanf(l.c_str(), "\tMOV r%u.x, %63[^;];%n", &d, source, &at) == 2 && at == (int)l.size())
            moveTarget[i] = (int)d, moveSource[i] = source;
    }
    std::map<unsigned, std::pair<size_t, size_t>> reads;  // the first and last line with each register, other than MOV r.x, <not r>
    for (size_t i = 0; i < lines.size(); i++)
        for (unsigned r : mentions[i]) {
            bool onlySets = moveTarget[i] == (int)r &&
                            !(moveSource[i][0] == 'r' && strtoul(moveSource[i].c_str() + 1, nullptr, 10) == r);
            if (!onlySets) reads.insert({r, {i, i}}).first->second.second = i;
        }
    auto readOutside = [&](unsigned r, size_t top, size_t end) {  // outside lines [top, end]
        auto read = reads.find(r);
        return read != reads.end() && (read->second.first < top || read->second.second > end);
    };
    std::vector<size_t> loops;
    std::vector<std::pair<size_t, std::vector<size_t>>> moves;  // BREAK_CND line, the copies to put after it
    for (size_t i = 0; i < lines.size(); i++) {
        if (lines[i] == "\tLOOP;") { loops.push_back(i); continue; }
        if (lines[i] != "\tENDLOOP;" || loops.empty()) continue;
        size_t top = loops.back();
        loops.pop_back();
        size_t b = i;
        while (b > top + 1 && lines[b - 1].empty()) b--;
        unsigned condition;
        char kind;
        if (b <= top + 1 || sscanf(lines[--b].c_str(), "\tBREAK_CND.%c r%u.x;", &kind, &condition) != 2) continue;
        std::vector<size_t> block;  // the MOVs right before the BREAK_CND, in order
        for (size_t k = b; k > top + 1 && (moveTarget[k - 1] >= 0 || lines[k - 1].empty()); k--)
            if (moveTarget[k - 1] >= 0) block.insert(block.begin(), k - 1);
        std::vector<size_t> moved;
        std::set<unsigned> staying;  // registers written by the copies that stay
        for (size_t c = block.size(); c-- > 0;) {  // from the last copy back, so later copies are already decided
            unsigned d = (unsigned)moveTarget[block[c]];
            bool ok = d != condition && !readOutside(d, top, i);
            for (size_t later = c + 1; ok && later < block.size(); later++) {
                bool laterMoved = std::find(moved.begin(), moved.end(), block[later]) != moved.end();
                if (!laterMoved && mentions[block[later]].count(d)) ok = false;  // a copy that stays reads or writes it
            }
            for (unsigned r : mentions[block[c]])
                if (r != d && staying.count(r)) ok = false;  // its source is overwritten by a copy that stays
            if (ok) moved.insert(moved.begin(), block[c]);
            else staying.insert(d);
        }
        if (!moved.empty()) moves.push_back({b, moved});
    }
    if (moves.empty()) return 0;
    unsigned n = 0;
    std::vector<bool> drop(lines.size(), false);
    std::map<size_t, std::string> after;
    for (auto &m : moves)
        for (size_t c : m.second) drop[c] = true, after[m.first] += '\n' + lines[c], n++;
    std::string out;
    for (size_t i = 0; i < lines.size(); i++) {
        if (drop[i]) continue;
        if (!out.empty() || i) out += '\n';
        out += lines[i];
        if (after.count(i)) out += after[i];
    }
    s = out;
    return n;
}

// ---- right shifts of narrow values ----------------------------------------------------------------------------------
// iCBE gives SHR / SAR of a value it knows is narrow (a constant below 65536, an AND with such a mask) a narrow result
// register, and merging it with a wider copy of the variable dropped the high bits (i40, i54). Such shifts run with
// bit 31 set and XOR it away after, so every register is 32 bits wide; narrow ANDs read through phi copies, min / max,
// signed operations or a 32-bit saturating add are widened the same way (i46, i48, i52, i55).
static unsigned narrowShifts(std::string &s) {
    if (disabled("INTEL_NARROW_SHIFT_FIX") ||
        (s.find("\tSHR ") == std::string::npos && s.find("\tSAR ") == std::string::npos && s.find("\tAND ") == std::string::npos))
        return 0;
    size_t temps = s.find("\tDCL_TEMPS r0..r");
    if (temps == std::string::npos) return 0;
    unsigned last = (unsigned)strtoul(s.c_str() + temps + 16, nullptr, 10);
    std::vector<std::string> lines = splitLines(s);
    // registers with a single definition, which is MOV rN.x, <immediate> or AND rN.x, <source>, <immediate>
    auto immediate = [](const char *text, long &value) {
        char *end;
        value = strtol(text, &end, 0);
        return end != text && *end == 0;
    };
    std::map<unsigned, long> bound;  // register -> the immediate (the value, or the mask)
    std::map<unsigned, int> definitions;
    std::set<unsigned> widened;  // USTOI / UBTOI results: a 16- / 8-bit value zero-extended (VEC=1 seed 3325, i54: the
                                 // shift of USTOI of a constant 7 by 8 came out 7, so (ushort)7 << 5 >> 13 gave 7, not 0)
    for (const std::string &l : lines) {
        unsigned d;
        char source[64], mask[32];
        int at = 0;
        long value;
        if (sscanf(l.c_str(), "\t%*[A-Za-z_0-9.] r%u", &d) != 1) continue;
        definitions[d]++;
        if ((!l.compare(0, 7, "\tUSTOI ") || !l.compare(0, 7, "\tUBTOI ")) && sscanf(l.c_str() + 7, "r%u.x, %63[^;];%n", &d, source, &at) == 2 &&
            at == (int)l.size() - 7)
            widened.insert(d);
        if (sscanf(l.c_str(), "\tMOV r%u.x, %31[-0-9A-Fa-fx];%n", &d, mask, &at) == 2 && at == (int)l.size() && immediate(mask, value))
            bound[d] = value;
        else if (sscanf(l.c_str(), "\tAND r%u.x, %63[^,], %31[-0-9A-Fa-fx];%n", &d, source, mask, &at) == 3 && at == (int)l.size() &&
                 immediate(mask, value))
            bound[d] = value;
    }
    // merge registers: set by two or more MOVs (the back end's phi copies), and the registers copied into one
    std::map<unsigned, int> moves;
    std::vector<std::pair<unsigned, unsigned>> copies;  // (destination, source register) of MOV rD.x, rS.x
    for (const std::string &l : lines) {
        unsigned d, r;
        char source[64];
        int at = 0, at2 = 0;
        if (sscanf(l.c_str(), "\tMOV r%u.x, %63[^;];%n", &d, source, &at) != 2 || at != (int)l.size()) continue;
        moves[d]++;
        if (sscanf(source, "r%u.x%n", &r, &at2) == 1 && at2 == (int)strlen(source)) copies.push_back({d, r});
    }
    std::set<unsigned> intoMerge;
    for (auto &c : copies) if (moves[c.first] >= 2) intoMerge.insert(c.second);
    // registers read by an operation that takes a narrow source as signed (i46) or by a 32-bit saturating add (i48); the
    // narrow saturating opcodes (UBADD / USADD / BADD / SADD) are left alone
    auto saturating = [](const std::string &l) {
        return (!l.compare(0, 6, "\tUADD ") || !l.compare(0, 6, "\tIADD ") || !l.compare(0, 6, "\tUSUB ") || !l.compare(0, 6, "\tISUB ")) &&
               l.find("_sat.") != std::string::npos;
    };
    // single-definition MOV / MOV_SWZ copies are followed lane by lane to the register that computed the value (i52)
    std::map<unsigned, const std::string *> definition;  // registers defined once
    for (const std::string &l : lines) {
        unsigned d;
        if (sscanf(l.c_str(), "\t%*[A-Za-z_0-9.] r%u", &d) == 1 && definitions[d] == 1) definition[d] = &l;
    }
    auto origin = [&](unsigned r, char lane) {
        for (int depth = 0; depth < 16 && definition.count(r); depth++) {
            const std::string &l = *definition[r];
            unsigned d, src[4];
            char c[4];
            int at = 0;
            if (sscanf(l.c_str(), "\tMOV r%u.x, r%u.%c;%n", &d, &src[0], &c[0], &at) == 3 && at == (int)l.size() && lane == 'x')
                r = src[0], lane = c[0];
            else if (sscanf(l.c_str(), "\tMOV r%u, r%u;%n", &d, &src[0], &at) == 2 && at == (int)l.size())
                r = src[0];
            else if (sscanf(l.c_str(), "\tMOV_SWZ r%u, r%u.%c, r%u.%c, r%u.%c, r%u.%c;%n", &d, &src[0], &c[0], &src[1], &c[1], &src[2],
                            &c[2], &src[3], &c[3], &at) == 9 && at == (int)l.size() && lane >= 'w' && lane <= 'z') {
                int k = lane == 'w' ? 3 : lane - 'x';
                r = src[k], lane = c[k];
            } else
                break;
        }
        return r;
    };
    for (const std::string &l : lines) {
        // UDIV too: the AND 255 of (ushort)(uchar)x / 1, divided by 1 and masked with 0xFFFF in a vector, lost its 255 as
        // i29's does (VEC=1 seed 4614, i55; the stock compiler too)
        int skip = (!l.compare(0, 6, "\tIDIV ") || !l.compare(0, 6, "\tUDIV ")) ? 2 : (!l.compare(0, 6, "\tIMAX ") || !l.compare(0, 6, "\tIMIN ") || !l.compare(0, 6, "\tUMAX ") ||
                                                       !l.compare(0, 6, "\tUMIN ") || !l.compare(0, 5, "\tICMP") || saturating(l)) ? 1 : 0;
        if (!skip) continue;
        int seen = 0;
        for (size_t k = 0; k + 1 < l.size(); k++)
            if (l[k] == 'r' && isdigit((unsigned char)l[k + 1]) && (k == 0 || !isalnum((unsigned char)l[k - 1]))) {
                if (seen++ < skip) continue;
                char *end;
                unsigned r = (unsigned)strtoul(l.c_str() + k + 1, &end, 10);
                intoMerge.insert(r);
                if (*end == '.' && end[1]) intoMerge.insert(origin(r, end[1]));
            }
    }
    auto small = [&](const std::string &operand) {
        long value;
        unsigned r;
        int at = 0;
        if (sscanf(operand.c_str(), "r%u.x%n", &r, &at) == 1 && at == (int)operand.size())
            return definitions[r] == 1 && ((bound.count(r) && bound[r] >= 0 && bound[r] < 65536) || widened.count(r));
        return immediate(operand.c_str(), value) && value >= 0 && value < 65536;
    };
    unsigned n = 0;
    for (std::string &l : lines) {
        unsigned d;
        char op[4], source[64], count[64];
        int at = 0;
        if (sscanf(l.c_str(), "\t%3[A-Z] r%u.x, %63[^,], %63[^;];%n", op, &d, source, count, &at) != 4 || at != (int)l.size())
            continue;
        long mask;
        char self[16];
        snprintf(self, sizeof self, "r%u.x", d);
        if (!strcmp(op, "AND") && intoMerge.count(d) && strcmp(source, self) && immediate(count, mask) && mask >= 0 && mask < 65536) {
            // x & mask, copied into a merge register: (x | bit 31) & (mask | bit 31), then bit 31 XORed away
            unsigned high = ++last, masked = ++last;
            char buffer[256];
            snprintf(buffer, sizeof buffer, "\tOR r%u.x, %s, -2147483648;\n\tAND r%u.x, r%u.x, %d;\n\tXOR r%u.x, r%u.x, -2147483648;", high,
                     source, masked, high, (int32_t)((uint32_t)mask | 0x80000000u), d, masked);
            l = buffer;
            n++;
            continue;
        }
        if ((strcmp(op, "SHR") && strcmp(op, "SAR")) || !small(source)) continue;
        unsigned high = ++last, shifted = ++last, bit = ++last, bitShifted = ++last;
        char setHigh[96], buffer[384];
        long value;
        if (source[0] == 'r') snprintf(setHigh, sizeof setHigh, "\tOR r%u.x, %s, -2147483648;", high, source);
        else immediate(source, value), snprintf(setHigh, sizeof setHigh, "\tMOV r%u.x, %d;", high, (int32_t)((uint32_t)value | 0x80000000u));
        snprintf(buffer, sizeof buffer,
                 "%s\n\tSHR r%u.x, r%u.x, %s;\n\tMOV r%u.x, -2147483648;\n\tSHR r%u.x, r%u.x, %s;\n\tXOR r%u.x, r%u.x, r%u.x;",
                 setHigh, shifted, high, count, bit, bitShifted, bit, count, d, shifted, bitShifted);
        l = buffer;
        n++;
    }
    if (!n) return 0;
    std::string out = joinLines(lines);
    declareTemporariesUpTo(out, last);
    s = out;
    return n;
}

// ---- narrow negations ----------------------------------------------------------------------------------------------
// iCBE folds BADD rD, 0, -rX and the BTOI after it into -(sext x) instead of sext(-x), wrong for x = 0x80 (i37). The
// negation becomes XOR 0xFF (0xFFFF for SADD) and an add of 1 of the same width; a 32-bit IADD would lose the BTOI.
static unsigned narrowNegations(std::string &s) {
    if (disabled("INTEL_NARROW_NEGATE_FIX") || (s.find("\tBADD ") == std::string::npos && s.find("\tSADD ") == std::string::npos)) return 0;
    size_t temps = s.find("\tDCL_TEMPS r0..r");
    if (temps == std::string::npos) return 0;
    unsigned last = (unsigned)strtoul(s.c_str() + temps + 16, nullptr, 10);
    unsigned n = 0;
    std::string out;
    out.reserve(s.size() + 256);
    std::set<std::string> zeroMoves;  // the MOV rN.c, 0 lines so far
    for (size_t pos = 0; pos < s.size();) {
        size_t eol = s.find('\n', pos);
        if (eol == std::string::npos) eol = s.size();
        std::string line = s.substr(pos, eol - pos);
        if (!line.compare(0, 6, "\tMOV r") && line.size() > 4 && !line.compare(line.size() - 4, 4, ", 0;")) zeroMoves.insert(line);
        char width, cd, cz, cx;
        unsigned d, z, x;
        int at = 0;
        if (sscanf(line.c_str(), "\t%cADD r%u.%c, r%u.%c, -r%u.%c;%n", &width, &d, &cd, &z, &cz, &x, &cx, &at) == 7 && at &&
            (width == 'B' || width == 'S')) {
            char zero[48];
            snprintf(zero, sizeof zero, "\tMOV r%u.%c, 0;", z, cz);
            if (zeroMoves.count(zero)) {
                unsigned flipped = ++last, one = ++last;
                char buffer[256];
                snprintf(buffer, sizeof buffer, "\tXOR r%u.x, r%u.%c, %s;\n\tMOV r%u.x, 1;\n\t%cADD r%u.%c, r%u.x, r%u.x;", flipped, x, cx,
                         width == 'B' ? "0xFF" : "0xFFFF", one, width, d, cd, flipped, one);
                line = buffer;
                n++;
            }
        }
        out += line;
        if (eol < s.size()) out += '\n';
        pos = eol + 1;
    }
    if (!n) return 0;
    declareTemporariesUpTo(out, last);
    s = out;
    return n;
}

// ---- narrow unsigned divides ---------------------------------------------------------------------------------------
// iCBE drops the AND 0xFF / 0xFFFF that zero-extends a UBDIV / USDIV operand but divides the whole register, so upper
// bits left in a lane were divided too (i30). Each becomes a 32-bit UDIV of copies masked to the lane's width.
static unsigned narrowUnsignedDivides(std::string &s) {
    if (disabled("INTEL_NARROW_UDIV_FIX") || (s.find("\tUBDIV ") == std::string::npos && s.find("\tUSDIV ") == std::string::npos)) return 0;
    size_t temps = s.find("\tDCL_TEMPS r0..r");
    if (temps == std::string::npos) return 0;
    unsigned last = (unsigned)strtoul(s.c_str() + temps + 16, nullptr, 10);
    unsigned n = 0;
    std::string out;
    out.reserve(s.size() + 256);
    for (size_t pos = 0; pos < s.size();) {
        size_t eol = s.find('\n', pos);
        if (eol == std::string::npos) eol = s.size();
        std::string line = s.substr(pos, eol - pos);
        char width;
        unsigned q, r, a, b;
        char cq, cr, ca, cb;
        int at = 0;
        if (sscanf(line.c_str(), "\tU%cDIV r%u.%c, r%u.%c, r%u.%c, r%u.%c;%n", &width, &q, &cq, &r, &cr, &a, &ca, &b, &cb, &at) == 9 && at &&
            (width == 'B' || width == 'S')) {
            const char *mask = width == 'B' ? "0xFF" : "0xFFFF";
            unsigned t1 = ++last, t2 = ++last;
            char buffer[256];
            snprintf(buffer, sizeof buffer, "\tAND r%u.x, r%u.%c, %s;\n\tAND r%u.x, r%u.%c, %s;\n\tUDIV r%u.%c, r%u.%c, r%u.x, r%u.x;", t1, a, ca, mask,
                     t2, b, cb, mask, q, cq, r, cr, t1, t2);
            line = buffer;
            n++;
        }
        out += line;
        if (eol < s.size()) out += '\n';
        pos = eol + 1;
    }
    if (!n) return 0;
    declareTemporariesUpTo(out, last);
    s = out;
    return n;
}

// ---- a narrow mask reached through copies ----------------------------------------------------------------------------
// redundantNarrowMasks' iCBE fold, with the narrower AND reaching the 16-bit one through MOVs (i32) or through an OR,
// XOR or IADD whose other operand iCBE folds to 0 (i76). The register is set from a wider value on another path, so
// the AND stays and is done on 32 bits instead, as in narrowShifts: (x | bit 31) & (mask | bit 31), XOR bit 31 (i43).
static unsigned narrowMasksThroughCopies(std::string &s) {
    if (disabled("INTEL_NARROW_MASK_FIX")) return 0;
    const bool throughOr = !disabled("INTEL_MASK_OR_FIX");
    size_t temps = s.find("\tDCL_TEMPS r0..r");
    if (temps == std::string::npos) return 0;
    unsigned last = (unsigned)strtoul(s.c_str() + temps + 16, nullptr, 10);
    std::vector<std::string> lines = splitLines(s);
    // every definition of rN.x: a MOV from rM.x (source M), an AND with an immediate (mask), or anything else; an OR /
    // XOR / IADD of registers counts as a copy of each register operand
    struct Def { int source; unsigned long mask; };
    std::map<unsigned, std::vector<Def>> defs;
    for (const std::string &l : lines) {
        unsigned d, src, src2;
        char imm[32], op[8];
        int at = 0;
        if (throughOr && sscanf(l.c_str(), "\t%7[A-Z] r%u.x, r%u.x, %n", op, &d, &src, &at) == 3 && at &&
            (!strcmp(op, "OR") || !strcmp(op, "XOR") || !strcmp(op, "IADD"))) {
            defs[d].push_back({(int)src, 0});
            if (sscanf(l.c_str() + at, "r%u.x;", &src2) == 1) defs[d].push_back({(int)src2, 0});
            continue;
        }
        if (sscanf(l.c_str(), "\tMOV r%u.x, r%u.x;", &d, &src) == 2) defs[d].push_back({(int)src, 0});
        else if (sscanf(l.c_str(), "\tAND r%u.x, r%u.x, %31[0-9A-Fx];", &d, &src, imm) == 3) defs[d].push_back({-1, strtoul(imm, nullptr, 0)});
        else if (sscanf(l.c_str(), "\t%*[A-Z_] r%u.", &d) == 1) defs[d].push_back({-1, 0});
    }
    std::function<bool(unsigned, unsigned long, int)> narrower = [&](unsigned r, unsigned long outer, int depth) {
        if (depth > 8) return false;
        auto it = defs.find(r);
        if (it == defs.end()) return false;
        for (const Def &d : it->second) {
            if (d.source >= 0 && narrower((unsigned)d.source, outer, depth + 1)) return true;
            if (d.source < 0 && d.mask && d.mask != outer && (d.mask & ~outer) == 0) return true;
        }
        return false;
    };
    unsigned n = 0;
    for (size_t i = 0; i < lines.size(); i++) {
        unsigned c, b;
        char imm[32];
        int at = 0;
        if (sscanf(lines[i].c_str(), "\tAND r%u.x, r%u.x, %31[0-9A-Fx];%n", &c, &b, imm, &at) == 3 && at) {
            unsigned long outer = strtoul(imm, nullptr, 0);
            if ((outer == 0xFFFF || outer == 0xFF) && narrower(b, outer, 0)) {
                unsigned high = ++last, masked = ++last;
                char buffer[200];
                snprintf(buffer, sizeof buffer, "\tOR r%u.x, r%u.x, -2147483648;\n\tAND r%u.x, r%u.x, %d;\n\tXOR r%u.x, r%u.x, -2147483648;", high, b,
                         masked, high, (int32_t)((uint32_t)outer | 0x80000000u), c, masked);
                lines[i] = buffer;
                n++;
            }
        }
    }
    if (!n) return 0;
    std::string out = joinLines(lines);
    declareTemporariesUpTo(out, last);
    s = out;
    return n;
}

// ---- integer divides in a branch of a pixel shader: SIMD8 only -------------------------------------------------------
// In a SIMD16 pixel kernel iCBE can read stale values it moved into a branch with an integer divide (i77; the IR, the
// IGIL text and the SIMD8 kernel are right; Gen7 splits each divide in two there). Pixel shaders with a divide in an IF,
// a LOOP or anywhere with subroutines are compiled SIMD8 only, as INTEL_SIMD8_PIXEL=1 does for all.
static thread_local bool eightPixelsAtATime;
static bool divideInBranch(const std::string &s) {
    if (s.find("PIXELSHADER") == std::string::npos || disabled("INTEL_PIXEL_DIVIDE_SIMD8_FIX")) return false;
    bool calls = s.find("\tCALL") != std::string::npos;
    int depth = 0;
    for (size_t pos = 0; pos < s.size();) {
        size_t eol = s.find('\n', pos);
        if (eol == std::string::npos) eol = s.size();
        const char *l = s.c_str() + pos;
        if (!strncmp(l, "\tIF_", 4) || !strncmp(l, "\tLOOP;", 6)) depth++;
        else if ((!strncmp(l, "\tENDIF;", 7) || !strncmp(l, "\tENDLOOP;", 9)) && depth > 0) depth--;
        else if ((!strncmp(l, "\tUDIV ", 6) || !strncmp(l, "\tIDIV ", 6) || !strncmp(l, "\tUBDIV ", 7) || !strncmp(l, "\tUSDIV ", 7)) &&
                 (depth > 0 || calls))
            return true;
        pos = eol + 1;
    }
    return false;
}

// ---- shaders that ask which lanes are active -------------------------------------------------------------------------
// iCBE makes a SIMD32 kernel of two halves of 16 lanes, and ACTIVECHANNELMASK there tells a half's own lanes, or the lower
// half's, never all 32. Such a kernel skips the SIMD32 try, which iCBE makes first for Metal, and starts at SIMD16.
// ACTIVECHANNELMASK also puts the lanes into the flag register and copies that to the result. A result only a branch reads
// had its copy moved into the branch (USC::CPassCodeSinkingOpt), after the other side had asked too and overwritten the flag.
// In such a shader the copies stay where they are.
// A SIMD16 pixel kernel numbers its lanes 0 to 15, but has SIMD_SIZE 8 and only the lower 8 lanes in ACTIVECHANNELMASK: pixel
// shaders with any of the group instructions are compiled SIMD8 only.
static bool asksForItsGroup(const std::string &s) {
    if (s.find("PIXELSHADER") == std::string::npos || disabled("INTEL_SIMD_GROUP_FIX")) return false;
    for (const char *instruction : {"\tSIMD_SIZE ", "\tSIMD_ID ", "\tSIMD_SHUFFLE", "\tACTIVECHANNELMASK "})
        if (s.find(instruction) != std::string::npos) return true;
    return false;
}
static thread_local bool asksForActiveLanes;

static thread_local std::string lastIGILForDump;  // INTELTEX_DUMP_KERNELS: the IGIL text iCBE compiles next on this thread
// ---- image atomics -------------------------------------------------------------------------------------------------
// IMM_ATOMIC_<OP> dst, rI, rC, ...  where rC = MOV_SWZ rC, x, y, z, rT.c and MOV rT.c, <kImageTag | element | binding>
//   ->  MOV rC.w, 0;  IMM_ATOMIC_<OP> dst, uM, rC, ...   (uM: the DCL_UAVTYPED with LOCATION_INDEX binding, element)
// An atomic whose texture can't be found gets "unresolved_image", which fails the compile rather than address the
// wrong texture.
static std::map<unsigned, int> uavOfEachTexture(const std::vector<std::string> &lines) {  // by element and binding, as in the tag
    std::map<unsigned, int> uavs;  // DCL_UAVTYPED uM = { ... LOCATION_INDEX, binding, element ... }
    for (size_t i = 0; i < lines.size(); i++) {
        unsigned u, binding, element;
        if (sscanf(lines[i].c_str(), " DCL_UAVTYPED u%u", &u) != 1) continue;
        for (size_t k = i + 1; k < lines.size() && lines[k].find("};") == std::string::npos; k++)
            if (sscanf(lines[k].c_str(), " LOCATION_INDEX, %u, %u", &binding, &element) == 2) {
                if (element <= kElementMask && binding <= kBindingMask) uavs[element << kElementShift | binding] = (int)u;
                break;
            }
    }
    return uavs;
}
// The UAV of the texture step 1 tagged into the w lane of the atomic's coordinates, or -1.
static int taggedImageUAV(const std::vector<std::string> &lines, size_t atomicLine, const std::string &coordinates,
                          const std::map<unsigned, int> &uavs) {
    std::string swizzleOpcode, tagOpcode;
    std::vector<std::string> swizzle, tag;
    if (coordinates.empty() || definition(lines, atomicLine, coordinates, swizzleOpcode, swizzle) < 0 ||
        swizzleOpcode != "MOV_SWZ" || swizzle.size() != 5) return -1;
    std::string tagRegister = operandRegister(swizzle[4]);
    if (tagRegister.empty() || definition(lines, atomicLine, tagRegister, tagOpcode, tag) < 0 || tagOpcode != "MOV" ||
        tag.size() != 2) return -1;
    unsigned long long value = strtoull(tag[1].c_str(), nullptr, 0);
    if ((value & kImageTagMask) != kImageTag) return -1;
    const auto uav = uavs.find((unsigned)value & ~kImageTagMask);
    return uav == uavs.end() ? -1 : uav->second;
}
static void bindImageAtomics(std::string &s) {
    if (s.find("IMM_ATOMIC_") == std::string::npos) return;
    std::vector<std::string> lines = splitLines(s);
    const std::map<unsigned, int> uavs = uavOfEachTexture(lines);
    unsigned fixed = 0, failed = 0;
    std::vector<std::string> out;
    for (size_t i = 0; i < lines.size(); i++) {
        std::string opcode;
        std::vector<std::string> ops = instructionOperands(lines[i], &opcode);
        if (opcode.compare(0, 11, "IMM_ATOMIC_") || ops.size() < 4) {
            out.push_back(lines[i]);
            continue;
        }
        std::string coords = operandRegister(ops[2]);
        int u = taggedImageUAV(lines, i, coords, uavs);
        if (u < 0 && ops[1].find("unresolved_image") == std::string::npos) {  // not one of ours
            out.push_back(lines[i]);
            continue;
        }
        if (u >= 0) {
            size_t indent = lines[i].find_first_not_of("\t ");
            out.push_back(lines[i].substr(0, indent) + "MOV " + coords + ".w, 0;");
            ops[1] = " u" + std::to_string(u);
            fixed++;
        } else {
            ops[1] = " unresolved_image";
            failed++;
        }
        std::string line = lines[i].substr(0, lines[i].find_first_not_of("\t ")) + opcode + " ";
        for (size_t k = 0; k < ops.size(); k++) line += (k ? "," : "") + ops[k];
        out.push_back(line + ";");
    }
    s = joinLines(out);
    if (logging() || failed) fprintf(stderr, "[inteltex] IGIL: %u image atomic operand(s) resolved, %u unresolved\n", fixed, failed);
}

// ---- high halves of products with a small constant, in the IGIL text -------------------------------------------------------
// iCBE takes the high word of a 32 x 32-bit product for 0 where a factor is a constant below 65536 (i102). exact64BitMultiplies finds the constants the shader
// has; the plugin makes more of them when it unrolls a loop, as in `sum += ulong(b) * k` (i126). There the high word is made of 16-bit halves.
static bool isSmallConstant(const std::vector<std::string> &lines, size_t before, std::string reg) {
    enum { kMostCopies = 4 };
    for (int copies = 0; copies < kMostCopies && !reg.empty(); copies++) {
        std::string opcode;
        std::vector<std::string> operands;
        const long at = definition(lines, before, reg, opcode, operands);
        if (at < 0 || opcode != "MOV" || operands.size() != 2) return false;
        const size_t digits = operands[1].find_first_not_of(' ');
        if (digits != std::string::npos && isdigit((unsigned char)operands[1][digits])) {
            const unsigned long value = strtoul(operands[1].c_str() + digits, nullptr, 0);
            return operands[1].find('.') == std::string::npos && value > 1 && value < 0x10000;
        }
        reg = operandRegister(operands[1]), before = (size_t)at;
    }
    return false;
}
static unsigned highHalvesOfSmallProducts(std::string &s) {
    size_t temporaries = s.find("\tDCL_TEMPS r0..r");
    if (disabled("INTEL_SMALL_PRODUCT_FIX") || temporaries == std::string::npos) return 0;
    unsigned last = (unsigned)strtoul(s.c_str() + temporaries + 16, nullptr, 10), fixed = 0;
    std::vector<std::string> lines = splitLines(s);
    for (size_t at = 0; at < lines.size(); at++) {
        char opcode[8];
        unsigned high, low, x, y;
        int end = 0;
        if (sscanf(lines[at].c_str(), "\t%7[A-Z] r%u.x, r%u.x, r%u.x, r%u.x;%n", opcode, &high, &low, &x, &y, &end) != 5 || end != (int)lines[at].size()) continue;
        const bool isSigned = !strcmp(opcode, "IMUL");
        if ((!isSigned && strcmp(opcode, "UMUL")) || s.find("r" + std::to_string(high) + ".") == s.rfind("r" + std::to_string(high) + ".")) continue;
        const std::string first = "r" + std::to_string(x), second = "r" + std::to_string(y);
        if (isSmallConstant(lines, at, first)) std::swap(x, y);
        else if (!isSmallConstant(lines, at, second)) continue;
        const unsigned t = last + 1;
        char text[640];
        snprintf(text, sizeof text,
                 "\t%s r%u.x, r%u.x, r%u.x, r%u.x;\n\tSHR r%u.x, r%u.x, 16;\n\tIMUL r%u.x, r%u.x, r%u.x, r%u.x;\n\tAND r%u.x, r%u.x, 0xFFFF;\n"
                 "\tIMUL r%u.x, r%u.x, r%u.x, r%u.x;\n\tSHR r%u.x, r%u.x, 16;\n\tIADD r%u.x, r%u.x, r%u.x;\n\tSHR r%u.x, r%u.x, 16;",
                 opcode, t, low, x, y, t + 1, x, t + 2, t + 3, t + 1, y, t + 4, x, t + 5, t + 6, t + 4, y, t + 7, t + 6, t + 8, t + 3, t + 7,
                 isSigned ? t + 9 : high, t + 8);
        last = t + 8;
        lines[at] = text;
        if (isSigned) {  // minus the constant where the other factor is negative
            snprintf(text, sizeof text, "\n\tSAR r%u.x, r%u.x, 31;\n\tAND r%u.x, r%u.x, r%u.x;\n\tXOR r%u.x, r%u.x, 0xFFFFFFFF;\n\tIADD r%u.x, r%u.x, 1;\n\tIADD r%u.x, r%u.x, r%u.x;",
                     t + 10, x, t + 11, t + 10, y, t + 12, t + 11, t + 13, t + 12, high, t + 9, t + 13);
            lines[at] += text, last = t + 13;
        }
        fixed++;
    }
    if (!fixed) return 0;
    s = joinLines(lines);
    declareTemporariesUpTo(s, last);
    return fixed;
}

// ---- private memory addressed in several ways, in the IGIL text --------------------------------------------------------
// In vertex and fragment functions the plugin writes an access to private memory as x0[i].x, where i counts words, by byte address (STORE_RAW_SCRATCH,
// LD_RAW_SCRATCH) where the address is a multiple of 8, as in anything with a struct in it, or, where it made one access of several, as all lanes of x0[i].
// Each of them has its own idea of where a word is. And as soon as x0[i] occurs, the variables' places are counted in words, but still used as bytes: the
// second array of a function starts inside the first. Values land on top of each other or are read from places never written (i127). In a function with more
// than one variable or form, all accesses go by byte address then.
struct PrivateAccess { bool stores; unsigned memory, index, reg; std::string lanes; };  // of x<memory>[r<index>.x], for the lanes ("" for all four)
static bool parsePrivateAccess(const std::string &line, PrivateAccess &access) {
    char lanesInMemory[8] = "", lanesOfRegister[8] = "";
    int end = 0;
    const auto isWhole = [&] { return end && end == (int)line.size(); };
    auto &[stores, memory, index, reg, lanes] = access;
    for (const char *form : {"\tMOV x%u[r%u.x].%7[xyzw], r%u.%7[xyzw];%n", "\tMOV x%u[r%u.x].%7[xyzw], r%u;%n", "\tMOV x%u[r%u.x], r%u.%7[xyzw];%n", "\tMOV x%u[r%u.x], r%u;%n"}) {
        const bool hasMemoryLanes = strstr(form, "].%"), hasRegisterLanes = strstr(form, "r%u.%7") != nullptr;
        lanesInMemory[0] = lanesOfRegister[0] = 0, end = 0;
        if (hasMemoryLanes && hasRegisterLanes) sscanf(line.c_str(), form, &memory, &index, lanesInMemory, &reg, lanesOfRegister, &end);
        else if (hasMemoryLanes) sscanf(line.c_str(), form, &memory, &index, lanesInMemory, &reg, &end);
        else if (hasRegisterLanes) sscanf(line.c_str(), form, &memory, &index, &reg, lanesOfRegister, &end);
        else sscanf(line.c_str(), form, &memory, &index, &reg, &end);
        // a register's lanes other than the first ones would need a move of their own: the plugin doesn't write such stores
        if (isWhole() && strncmp("xyzw", lanesOfRegister, strlen(lanesOfRegister)) == 0) return stores = true, lanes = lanesInMemory, true;
    }
    end = 0;
    if (sscanf(line.c_str(), "\tMOV r%u.%7[xyzw], x%u[r%u.x];%n", &reg, lanesOfRegister, &memory, &index, &end) == 4 && isWhole()) return stores = false, lanes = lanesOfRegister, true;
    end = 0;
    if (sscanf(line.c_str(), "\tMOV r%u, x%u[r%u.x];%n", &reg, &memory, &index, &end) == 3 && isWhole()) return stores = false, lanes = "", true;
    return false;
}
// The lines at the start of the function that hold the variables' places: "MOV r4, 8;", for all lanes
static std::vector<size_t> linesPlacingVariables(const std::vector<std::string> &lines, unsigned words) {
    const auto declaresOrCopiesInput = [](const std::string &line) {
        return line.empty() || line.compare(0, 5, "\tDCL_") == 0 || (line.compare(0, 6, "\tMOV r") == 0 && line.find(", i") != std::string::npos);
    };
    std::vector<size_t> found;
    size_t at = 0;
    while (at < lines.size() && lines[at].compare(0, 11, "\tDCL_TEMPS ") != 0) at++;
    for (at++; at < lines.size(); at++) {
        unsigned reg, place;
        int end = 0;
        if (sscanf(lines[at].c_str(), "\tMOV r%u, %u;%n", &reg, &place, &end) == 2 && end == (int)lines[at].size()) {
            if (place && place < words) found.push_back(at);
        } else if (!declaresOrCopiesInput(lines[at])) break;
    }
    return found;
}
static void placeVariablesInBytes(std::vector<std::string> &lines, const std::vector<size_t> &places, size_t declaration, unsigned memory, unsigned words) {
    enum { kWordBytes = 4, kWordsPerElement = 4 };
    for (size_t at : places) {
        unsigned reg = 0, place = 0;
        sscanf(lines[at].c_str(), "\tMOV r%u, %u;", &reg, &place);
        lines[at] = "\tMOV r" + std::to_string(reg) + ", " + std::to_string(place * kWordBytes) + ";";
    }
    lines[declaration] = "\tDCL_INDEXABLETEMP x" + std::to_string(memory) + "[" + std::to_string((words + kWordsPerElement - 1) / kWordsPerElement) + "];";
}
static unsigned privateMemoryByAddress(std::string &s) {
    size_t temporaries = s.find("\tDCL_TEMPS r0..r");
    if (disabled("INTEL_PRIVATE_ADDRESS_FIX") || s.find("\tDCL_INDEXABLETEMP ") == std::string::npos || temporaries == std::string::npos) return 0;
    std::vector<std::string> lines = splitLines(s);
    std::map<size_t, PrivateAccess> accesses;
    std::set<std::string> forms;
    if (s.find("_RAW_SCRATCH ") != std::string::npos) forms.insert("by address");
    for (size_t at = 0; at < lines.size(); at++)
        if (PrivateAccess access; lines[at].compare(0, 5, "\tMOV ") == 0 && parsePrivateAccess(lines[at], access)) accesses[at] = access, forms.insert(access.lanes);
    const size_t declaration = std::find_if(lines.begin(), lines.end(), [](const std::string &line) { return line.compare(0, 19, "\tDCL_INDEXABLETEMP ") == 0; }) - lines.begin();
    unsigned memory = 0, words = 0;
    if (accesses.empty() || declaration == lines.size() || sscanf(lines[declaration].c_str(), "\tDCL_INDEXABLETEMP x%u[%u];", &memory, &words) != 2) return 0;
    const std::vector<size_t> places = linesPlacingVariables(lines, words);
    if (places.empty() && forms.size() < 2) return 0;
    placeVariablesInBytes(lines, places, declaration, memory, words);
    unsigned last = (unsigned)strtoul(s.c_str() + temporaries + 16, nullptr, 10);
    for (const auto &[at, access] : accesses) {
        const unsigned address = last + 1, everyLane = last + 5;
        last = everyLane;
        const std::string mask = access.lanes.empty() ? "" : "." + access.lanes;
        char text[400];
        snprintf(text, sizeof text,
                 "\tSHL r%u.x, r%u.x, 2;\n\tIADD r%u.x, r%u.x, 4;\n\tIADD r%u.x, r%u.x, 8;\n\tIADD r%u.x, r%u.x, 12;\n\tMOV_SWZ r%u, r%u.x, r%u.x, r%u.x, r%u.x;\n",
                 address, access.index, address + 1, address, address + 2, address, address + 3, address, everyLane, address, address + 1, address + 2, address + 3);
        lines[at] = text;
        if (access.stores) snprintf(text, sizeof text, "\tSTORE_RAW_SCRATCH x%u[0]%s, r%u, r%u;", access.memory, mask.c_str(), everyLane, access.reg);
        else snprintf(text, sizeof text, "\tLD_RAW_SCRATCH r%u%s, r%u, x%u[0];", access.reg, mask.c_str(), everyLane, access.memory);
        lines[at] += text;
    }
    s = joinLines(lines);
    declareTemporariesUpTo(s, last);
    return (unsigned)accesses.size();
}

// ---- vectors of constants in memory instructions of vertex functions ------------------------------------------------------
// iCBE keeps only x of a vector that has nothing but constants where a vertex function stores it, or writes or reads a writable texture at it:
// `out[i] = uint4(5, 6, 7, 8)` stored 5, 0, 0, 0 (i133). One lane gets a zero added that iCBE can't foresee.
static bool isConstantLane(const std::vector<std::string> &lines, size_t before, const std::string &lane) {
    std::string opcode;
    std::vector<std::string> operands;
    if (definition(lines, before, operandRegister(lane), opcode, operands) < 0 || opcode != "MOV" || operands.size() != 2) return false;
    const size_t start = operands[1].find_first_not_of(" -");
    return start != std::string::npos && isdigit((unsigned char)operands[1][start]);
}
static long constantVector(const std::vector<std::string> &lines, size_t before, std::string reg) {  // the line that makes `reg` one, or -1
    enum { kMostCopies = 4, kLanes = 4 };
    std::string opcode;
    std::vector<std::string> operands;
    for (int copies = 0; copies < kMostCopies && !reg.empty(); copies++) {
        const long at = definition(lines, before, reg, opcode, operands);
        if (at < 0) return -1;
        if (opcode == "MOV_SWZ" && operands.size() == 1 + kLanes)
            return std::all_of(operands.begin() + 1, operands.end(), [&](const std::string &lane) { return isConstantLane(lines, (size_t)at, lane); }) ? at : -1;
        if (opcode != "MOV" || operands.size() != 2 || operands[1].find('.') != std::string::npos) return -1;
        reg = operandRegister(operands[1]), before = (size_t)at;
    }
    return -1;
}
static unsigned storedConstantVectors(std::string &s) {
    static const struct { const char *instruction; unsigned vector; } kUses[] = {
        {"STORE_RAW", 2}, {"STORE_RAW_PTR", 2}, {"STORE_UAV_TYPED", 1}, {"LD_UAV_TYPED", 1}};
    const bool isDomain = s.find("\tDOMAINSHADER ") != std::string::npos, isVertex = s.find("\tVERTEXSHADER ") != std::string::npos;
    const size_t temporaries = s.find("\tDCL_TEMPS r0..r");
    if (!ivyBridgePlugin || (!isDomain && !isVertex) || temporaries == std::string::npos || disabled("INTEL_CONSTANT_VECTOR_FIX")) return 0;
    std::vector<std::string> lines = splitLines(s);
    std::set<long> vectors;
    for (size_t at = 0; at < lines.size(); at++) {
        std::string opcode;
        const std::vector<std::string> operands = instructionOperands(lines[at], &opcode);
        for (const auto &use : kUses)
            if (opcode == use.instruction && operands.size() > use.vector) vectors.insert(constantVector(lines, at, operandRegister(operands[use.vector])));
    }
    vectors.erase(-1);
    if (vectors.empty()) return 0;
    unsigned long last = strtoul(s.c_str() + temporaries + 16, nullptr, 10);
    for (const long at : vectors) {
        const std::string lane = "r" + std::to_string(last + 1) + ".x", zero = "r" + std::to_string(last + 2) + ".x", odd = "r" + std::to_string(last + 3) + ".x";
        last += 3;
        std::string &line = lines[(size_t)at];
        const size_t end = line.rfind(';'), start = line.rfind(' ', end) + 1;
        const std::string before = line.substr(start, end - start);
        line.replace(start, end - start, lane);
        line = "\tAND " + odd + ", " + (isDomain ? "dom.x" : "i0.x") + ", 1;\n\tSHR " + zero + ", " + odd + ", 1;\n\tIADD " + lane + ", " + before + ", " + zero + ";\n" + line;
    }
    s = joinLines(lines);
    declareTemporariesUpTo(s, last);
    if (isVertex && s.find("\tDCL_INPUT i0.") == std::string::npos) s.insert(s.find("\tDCL_TEMPS "), "\tDCL_INPUT i0.x, VERTEXID;\n");
    return (unsigned)vectors.size();
}

// ---- shifts by vectors in vertex functions --------------------------------------------------------------------------------
// `x << y` of a uint2 is a shift by y & (31, 31, 0, 0) here. In vertex functions iCBE checks if a mask changes the amount or leaves nothing of it, but it
// makes such a vector with a write for each of its numbers, and takes the last one for all lanes: it shifted by 0, and by all of y with (0, 31, 31, 31)
// (i164). The smaller of the amount and 31 is the same amount, and hides the mask. One number for all lanes is right as it is, and so are constants.
static bool isRightAmount(const std::vector<std::string> &lines, size_t before, const std::string &amount) {
    const std::string reg = operandRegister(amount);
    const size_t dot = amount.find('.');
    const bool isOneLane = dot != std::string::npos && amount.size() == dot + 2;
    if (reg.empty() || isOneLane || constantVector(lines, before, reg) >= 0) return true;
    std::string opcode;
    std::vector<std::string> operands;
    const long at = definition(lines, before, reg, opcode, operands);
    if (at < 0 || opcode != "AND") return false;
    return std::any_of(operands.begin() + 1, operands.end(), [&](const std::string &mask) {
        const long vector = constantVector(lines, (size_t)at, operandRegister(mask));
        if (vector < 0) return false;
        const std::vector<std::string> lanes = instructionOperands(lines[(size_t)vector], nullptr);  // the target and four lanes
        return std::all_of(lanes.begin() + 2, lanes.end(), [&](const std::string &lane) { return lane == lanes[1]; });
    });
}
static unsigned shiftsByVectors(std::string &s) {
    const size_t temporaries = s.find("\tDCL_TEMPS r0..r");
    if ((s.find("\tVERTEXSHADER ") == std::string::npos && s.find("\tDOMAINSHADER ") == std::string::npos) || temporaries == std::string::npos || disabled("INTEL_VECTOR_SHIFT_FIX"))
        return 0;
    std::vector<std::string> lines = splitLines(s);
    unsigned long last = strtoul(s.c_str() + temporaries + 16, nullptr, 10);
    unsigned fixed = 0;
    for (size_t at = 0; at < lines.size(); at++) {
        std::string opcode;
        const std::vector<std::string> operands = instructionOperands(lines[at], &opcode);
        if ((opcode != "SHL" && opcode != "SHR" && opcode != "SAR") || operands.size() != 3) continue;
        if (isRightAmount(lines, at, operands[2])) continue;
        const std::string amount = operandRegister(operands[2]);
        const std::string same = "r" + std::to_string(++last);
        std::string &line = lines[at];
        line.replace(line.rfind(amount), amount.size(), same);
        line = "\tUMIN " + same + ", " + amount + ", 31;\n" + line;
        fixed++;
    }
    if (!fixed) return 0;
    s = joinLines(lines);
    declareTemporariesUpTo(s, last);
    return fixed;
}

// ---- textures with a fixed number ---------------------------------------------------------------------------------------
// The plugin names an array's fixed element by a register, u[r69.x], that holds a constant. iCBE keeps equal constants in one register, and if a loop starts with
// the same one (`uint u = 0, v = 1; for (...) swap(u, v)`), it takes the element for one that differs between lanes. Then it reads the number at the place of the
// first running lane, but never works out that place: writes went to another texture or none, depending on what ran before (i148). u1 says the same as u[1].
static bool isDeclared(const std::string &s, const std::string &name) {
    for (const char *declaration : {"\tDCL_UAVTYPED ", "\tDCL_RESOURCE "})
        if (s.find(declaration + name + ",") != std::string::npos || s.find(declaration + name + " ") != std::string::npos) return true;
    return false;
}
static unsigned fixedElementsByNumber(std::string &s) {
    if (disabled("INTEL_FIXED_ELEMENT_FIX") || (s.find(" t[r") == std::string::npos && s.find(" u[r") == std::string::npos)) return 0;
    std::vector<std::string> lines = splitLines(s);
    const FixedNumbers numbers(lines);
    unsigned named = 0;
    for (std::string &line : lines)
        for (const char kind : {'t', 'u'}) {
            const std::string open = std::string(" ") + kind + "[r";
            for (size_t at = 0; (at = line.find(open, at)) != std::string::npos; at++) {
                const size_t index = at + 3, end = line.find(']', at);
                if (end == std::string::npos) break;
                const std::string number = numbers.ofIndex(line.substr(index, end - index));
                if (number.empty() || !isDeclared(s, kind + number)) continue;
                line.replace(at + 1, end - at, kind + number);
                named++;
            }
        }
    if (named) s = joinLines(lines);
    return named;
}

// The plugin copies a tessellated vertex function into the hull shader, for all that is the same for a whole patch, and leaves out what it writes to buffers. It
// forgot the writes to textures, which no hull shader can do. And in the domain shader, which does them, it asked for the instruction that takes a level, where in
// other vertex functions it knows that iCBE only has the one for level 0 there. "Compilation failed" for both.
static unsigned textureWritesOfPatches(std::string &s) {
    static const std::string kWrite = "\tSTORE_UAV_TYPED", kWithLevel = kWrite + "_L ";
    const bool isHull = s.find("\tHULLSHADER ") != std::string::npos, isDomain = s.find("\tDOMAINSHADER ") != std::string::npos;
    if (disabled("INTEL_PATCH_WRITE_FIX") || (!isHull && !isDomain) || s.find(kWrite) == std::string::npos) return 0;
    const std::vector<std::string> lines = splitLines(s);
    const FixedNumbers numbers(lines);
    std::vector<std::string> out;
    unsigned changed = 0;
    for (const std::string &line : lines) {
        const bool isWrite = !line.compare(0, kWrite.size(), kWrite), hasLevel = !line.compare(0, kWithLevel.size(), kWithLevel);
        const size_t level = line.rfind(',');
        const bool isAtLevelZero = isDomain && hasLevel && numbers.in(operandRegister(line.substr(level + 2)), 'x') == "0";
        changed += (isHull && isWrite) || isAtLevelZero;
        if (isAtLevelZero) out.push_back(kWrite + " " + line.substr(kWithLevel.size(), level - kWithLevel.size()) + ";");
        else if (!isHull || !isWrite) out.push_back(line);
    }
    if (changed) s = joinLines(out);
    return changed;
}

struct IGILTextFix {
    unsigned (*apply)(std::string &igil);
    const char *logFormat;  // with %u for the count
};
static const IGILTextFix kIGILTextFixes[] = {
    {textureWritesOfPatches, "%u texture write(s) of a tessellated function done as other vertex functions do"},
    {fineGradients, "%u derivative(s) made fine"},
    {narrowMasksThroughCopies, "%u AND 0xFFFF / 0xFF over a narrower AND done on 32 bits"},
    {narrowUnsignedDivides, "%u UBDIV / USDIV done as UDIV of masked copies"},
    {redundantNarrowMasks, "%u AND 0xFFFF after a narrower AND made a MOV"},
    {narrowNegations, "%u BADD / SADD negation(s) done as XOR and add"},
    {narrowShifts, "%u SHR / SAR of a narrow value done on 32 bits"},
    {loopExitCopies, "%u loop-carried copies moved after the loop's BREAK_CND"},
    {negatedDivideOperands, "%u negation(s) in a shader with an IDIV done as XOR and add"},
    {signTestsOfSums, "%u signed compare(s) of a sum with zero done on its sign bit"},
    {signExtensions, "%u STOI / BTOI done as shift pairs"},
    {sampleLodOperands, "%u explicit-LOD sample(s) given the register holding the LOD"},
    {cubeCompareLevels, "%u cube comparison(s) at a level made projective"},
    {separateConstantReads, "%u constant read(s) at a device read's address given one of their own"},
    {numberPartialGroups, "%u axis(es) of the group number corrected for partial groups"},
    {keepPixelCoordinates, "%u sample(s) in a kernel given their pixel coordinates as they are"},
    {readsOfWritableTextures, "%u read(s) of read_write textures done at their level and in their format"},
    {writesToArraysOfCubes, "%u cube(s) of an array that a kernel writes declared as 2D arrays"},
    {markFlatCubesOfArgumentBuffers, "%u cube(s) of an argument buffer that a kernel reads marked as such"},
    {vertexBufferWrites, "%u buffer texture(s) written in a vertex function declared as 1D"},
    {separateBufferPlaces, "%u read(s) of a buffer texture of an array given a place of their own"},
    {storedConstantVectors, "%u vector(s) of constants that a vertex function stores given a lane that isn't one"},
    {shiftsByVectors, "%u shift(s) by a vector in a vertex function given amounts whose mask iCBE can't see"},
    {highHalvesOfSmallProducts, "%u product(s) with a small constant given their high half"},
    {privateMemoryByAddress, "%u access(es) to private memory done by byte address"},
    {fixedElementsByNumber, "%u fixed element(s) of arrays of textures named by their number"},  // last: others look for elements
};

// A fix that throws would end the compiler service, where the plugin at worst reports an error. Its shader is left as it was then.
static unsigned applyOrLeave(const IGILTextFix &fix, std::string &s) {
    const std::string before = s;
    try {
        return fix.apply(s);
    } catch (const std::exception &error) {
        if (logging()) fprintf(stderr, "[inteltex] a text fix failed (%s) and is left out: ", error.what()), logCount(fix.logFormat, 0);
        s = before;
        return 0;
    }
}

static void fixShaderText(std::string &s) {
    if (s.find("PIXELSHADER") != std::string::npos) {
        unsigned n = perPixelSwizzleImmediates(s);
        if (n && logging()) fprintf(stderr, "[inteltex] %u MOV_SWZ with immediate and per-pixel lanes: immediate lanes computed per pixel\n", n);
        if (n) dumpText("INTELTEX_DUMP", "igil-fixed", false, ".txt", s);
    }
    if (declareBaseVertex(s) && logging()) fprintf(stderr, "[inteltex] vertex shader reads VERTEXID: BASE_VERTEX_ID declared\n");
    for (const IGILTextFix &fix : kIGILTextFixes)
        if (unsigned n = applyOrLeave(fix, s); n && logging()) logCount(fix.logFormat, n);
}

// A tessellated vertex function comes as two shaders, the hull first on Haswell and the domain first on Ivy Bridge, each with a DCL_TEMPS of its own. A fix
// that adds registers has to see one at a time: the second shader would use registers it doesn't declare, and the compiler crash. (s137)
static void fixEachShader(std::string &s) {
    const size_t hull = s.find("\tHULLSHADER "), domain = s.find("\tDOMAINSHADER ");
    if (hull == std::string::npos || domain == std::string::npos) return fixShaderText(s);
    const size_t second = std::max(hull, domain);
    std::string first = s.substr(0, second), last = s.substr(second);
    fixShaderText(first);
    fixShaderText(last);
    s = first + last;
}

// ---- writable elements of arrays of textures in render functions ---------------------------------------------------------
// The driver binds an array's writable textures in vertex and fragment functions by the array's index alone: every element was the first one (i132).
// Each is declared as a texture at an index of its own.
static void bindWritableElements(std::string &s) {
    if (disabled("INTEL_WRITABLE_ELEMENT_FIX") || (s.find("\tPIXELSHADER ") == std::string::npos && s.find("\tVERTEXSHADER ") == std::string::npos && s.find("\tDOMAINSHADER ") == std::string::npos)) return;
    static const std::string kDeclaration = "\tDCL_UAVTYPED ", kPlace = "LOCATION_INDEX, ";
    for (size_t at = 0; (at = s.find(kDeclaration, at)) != std::string::npos; at++) {
        const size_t place = s.find(kPlace, at) + kPlace.size(), end = s.find(',', s.find(", ", place) + 1);
        unsigned index, element;
        if (sscanf(lineAt(s, place).c_str(), "%u, %u,", &index, &element) == 2 && element) s.replace(place, end - place, std::to_string(index + element) + ", 0");
    }
}

extern "C" void intelatomicsFixIGIL(std::string *text) {
    if (getenv("INTELTEX_DUMP_KERNELS")) lastIGILForDump = *text;
    std::string &s = *text;
    dumpText("INTELTEX_DUMP", "igil", false, ".txt", s);
    fixEachShader(s);
    eightPixelsAtATime = divideInBranch(s) || asksForItsGroup(s);
    if (eightPixelsAtATime && logging()) fprintf(stderr, "[inteltex] pixel shader with an integer divide in a branch or group instructions: SIMD8 only\n");
    asksForActiveLanes = s.find("\tACTIVECHANNELMASK ") != std::string::npos;
    attributeOfInput = attributesByInput(s);
    texturesOfSampler = texturesBySampler(s);
    dumpText("INTELTEX_DUMP", "igil-after", false, ".txt", s);
    bindImageAtomics(s);
    bindWritableElements(s);  // after the atomics, which find a texture by its index and element
}

// ---- installation --------------------------------------------------------------------------------------------------
// OCLP 3.0.0's "slimmed 3802" set renames the plugin to _real and puts a wrapper that only passes requests on under the old
// name, so a name alone doesn't tell: the plugin is the one with the IGIL entry points.
static bool hasPluginName(const char *path) {
    return hasFileName(path, {"libMTLIntelCompilerPlugin_real.dylib", "libMTLIntelCompilerPlugin.dylib"});
}
static const unsigned char kPrologue[12] = {0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55, 0x41, 0x54};
// The Ivy Bridge plugin's compileComputeFunctionIGILtoBinary saves fewer registers: push rbp; mov rbp, rsp; push r14;
// push rbx; sub rsp, 0xa0. 14 bytes are the whole instructions that cover the 12-byte jump (none RIP-relative).
static const unsigned char kPrologueIVBCompute[14] = {0x55, 0x48, 0x89, 0xe5, 0x41, 0x56, 0x53, 0x48, 0x81, 0xec, 0xa0, 0x00, 0x00, 0x00};
// compile*FunctionIGILtoBinary(this, std::string &igil, ...): the IGIL text is the second argument (rsi).
static const char *const kIGILEntryPoints[] = {
    "_ZN16MTLIntelCompiler33compileVertexFunctionIGILtoBinaryERNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEERPN3AIR13Serialization25SSerializedCompilerOutputINS8_27SCompilerOutputVertexShaderEEEjP21MTLIntelCompilerInputS7_",
    "_ZN16MTLIntelCompiler34compileComputeFunctionIGILtoBinaryERNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEEP22MTLIntelCSDeviceBinaryRPN3AIR13Serialization25SSerializedCompilerOutputINSA_28SCompilerOutputComputeShaderEEEjS7_",
    "_ZN16MTLIntelCompiler35compileFragmentFunctionIGILtoBinaryERNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEERPN3AIR13Serialization25SSerializedCompilerOutputINS8_26SCompilerOutputPixelShaderEEEjS7_",
    "_ZN16MTLIntelCompiler40compileTessellationFunctionsIGILtoBinaryERNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEERPN3AIR13Serialization25SSerializedCompilerOutputINS8_25SCompilerOutputHullShaderEEERPNSA_INS8_27SCompilerOutputDomainShaderEEEjS7_",
};
// The same entry points in OCLP's 11.7.10 / 11.7.10-22 Ivy Bridge plugin, an older build of the compiler whose outputs
// are MTLIntel*DeviceBinary structs instead of SSerializedCompilerOutput: other mangled names, the same IGIL argument.
// INTEL_IVB_TEXT_FIX=0 leaves them unhooked (the IGIL text fixes off on Ivy Bridge, as before).
static const char *const kIGILEntryPointsIVB[] = {
    "_ZN16MTLIntelCompiler33compileVertexFunctionIGILtoBinaryERNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEEP22MTLIntelVSDeviceBinaryjP21MTLIntelCompilerInputS7_",
    "_ZN16MTLIntelCompiler34compileComputeFunctionIGILtoBinaryERNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEEP22MTLIntelCSDeviceBinaryjS7_",
    "_ZN16MTLIntelCompiler35compileFragmentFunctionIGILtoBinaryERNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEEP22MTLIntelPSDeviceBinaryjS7_",
    "_ZN16MTLIntelCompiler40compileTessellationFunctionsIGILtoBinaryERNSt3__112basic_stringIcNS0_11char_traitsIcEENS0_9allocatorIcEEEER32MTLIntelTessellationDeviceBinaryjS7_",
};

static int hookedRun(void *self, LLVMModuleRef module);
static void hookBuildRequest(void *plugin);
static unsigned char *emit(unsigned char *p, const void *bytes, size_t n) { memcpy(p, bytes, n); return p + n; }
static unsigned char *emitMovRax(unsigned char *p, const void *value) {
    *p++ = 0x48; *p++ = 0xb8;
    memcpy(p, &value, 8);
    return p + 8;
}

// ---- LowerImageAtomic (libIGIL-Metal) ------------------------------------------------------------------------------
using llvm38::SDValue;
static SDValue (*originalLowerImageAtomic)(const void *self, unsigned id, SDValue op, void *dag);
static uint64_t (*constantValue)(const void *self, const SDValue &value, void *dag, bool &flag);
static const unsigned short kISDConstant = 0xa;
using llvm38::EVT;
struct SDLoc { void *debugLoc; unsigned order; };
extern "C" SDValue dagGetConstant(void *dag, uint64_t value, const SDLoc &dl, EVT vt, bool isTarget, bool isOpaque)
    asm("__ZN4llvm12SelectionDAG11getConstantEyRKNS_5SDLocENS_3EVTEbb");
extern "C" char *dagUpdateNodeOperands(void *dag, char *node, const SDValue *ops, size_t count)
    asm("__ZN4llvm12SelectionDAG18UpdateNodeOperandsEPNS_6SDNodeENS_8ArrayRefINS_7SDValueEEE");

// Operand 2 of an image atomic's node is the image, operand 3 the tag (a spare operand).
static bool isTag(const void *self, SDValue value, void *dag) {
    bool flag = true;
    return llvm38::sdOpcode(value.node) == kISDConstant && (constantValue(self, value, dag, flag) & kImageTagMask) == kImageTag;
}
static SDValue hookedLowerImageAtomic(const void *self, unsigned id, SDValue op, void *dag) {
    using namespace llvm38;
    char *operands = sdOperandList(op.node);
    unsigned count = sdOperandCount(op.node);
    SDValue image = sdOperandAt(operands, 2), tag = sdOperandAt(operands, 3);
    if (count > 16) return originalLowerImageAtomic(self, id, op, dag);
    if (isTag(self, image, dag)) return op;  // done already (the legalizer revisits updated nodes)
    if (!isTag(self, tag, dag)) return originalLowerImageAtomic(self, id, op, dag);
    // The image operand becomes the tag constant (valid in every block); the IGIL text fix puts the UAV in its place.
    SDLoc dl = {nullptr, sdIROrder(op.node)};
    EVT vt = sdValueType(tag);
    SDValue ops[16];
    for (unsigned k = 0; k < count; k++) ops[k] = sdOperandAt(operands, k);
    ops[2] = tag;
    ops[3] = ops[4] = dagGetConstant(dag, 0, dl, vt, false, false);
    ops[count - 1] = sdOperandAt(operands, 4);  // the value, back from the second spare operand
    return {dagUpdateNodeOperands(dag, op.node, ops, count), op.resno};
}

// IGILUAVSurface::PrintOperand throws for a register that isn't a UAV, which our image operand (a temporary holding
// the tag) is: print a placeholder instead, which the IGIL text fix replaces (or the IGIL compile rejects).
static void (*originalPrintUAVOperand)(void *self, void *stream, unsigned reg, void *registerInfo);
extern "C" void *streamWrite(void *stream, const char *text, size_t length) asm("__ZN4llvm11raw_ostream5writeEPKcm");
static void hookedPrintUAVOperand(void *self, void *stream, unsigned reg, void *registerInfo) {
    try {
        originalPrintUAVOperand(self, stream, reg, registerInfo);
    } catch (...) {
        streamWrite(stream, "nresolved_image", 15);  // after the 'u' already written
    }
}

static bool overwriteCode(unsigned char *code, const unsigned char *bytes, size_t length) {
    vm_address_t page = (vm_address_t)code & ~(vm_address_t)(vm_page_size - 1);
    if (vm_protect(mach_task_self(), page, vm_page_size * 2, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY)) return false;
    memcpy(code, bytes, length);
    vm_protect(mach_task_self(), page, vm_page_size * 2, false, VM_PROT_READ | VM_PROT_EXECUTE);
    return true;
}
// Inline hook: entry -> replacement; returns a trampoline that runs the relocated prologue and continues. The prologue
// (whole instructions, none RIP-relative, at least the 12 bytes the jump takes) is checked byte for byte.
static void *hookFunction(unsigned char *entry, void *replacement, const unsigned char *prologue = kPrologue,
                          size_t length = sizeof kPrologue) {
    if (length < 12 || memcmp(entry, prologue, length)) return nullptr;
    unsigned char *stub = (unsigned char *)mmap(nullptr, 4096, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (stub == MAP_FAILED) return nullptr;
    static const unsigned char jump[] = {0xff, 0xe0};  // jmp rax
    unsigned char *p = emit(stub, entry, length);
    p = emitMovRax(p, entry + length);
    emit(p, jump, sizeof jump);
    if (mprotect(stub, 4096, PROT_READ | PROT_EXEC)) return nullptr;
    unsigned char patch[12];
    emit(emitMovRax(patch, replacement), jump, sizeof jump);
    return overwriteCode(entry, patch, sizeof patch) ? stub : nullptr;
}


// Entry stub: save the argument registers, intelatomicsFixIGIL(rsi), restore, run the relocated prologue (12 bytes, or
// 14 for the Ivy Bridge compute entry), continue after it. The function's other arguments, including stack ones, are untouched.
static bool hookIGILEntry(unsigned char *entry) {
    size_t length = !memcmp(entry, kPrologue, sizeof kPrologue)                     ? sizeof kPrologue
                    : !memcmp(entry, kPrologueIVBCompute, sizeof kPrologueIVBCompute) ? sizeof kPrologueIVBCompute
                                                                                      : 0;
    if (!length) return false;
    unsigned char *stub = (unsigned char *)mmap(nullptr, 4096, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (stub == MAP_FAILED) return false;
    static const unsigned char save[] = {0x57, 0x56, 0x52, 0x51, 0x41, 0x50, 0x41, 0x51, 0x50};  // push rdi rsi rdx rcx r8 r9 rax
    static const unsigned char argument[] = {0x48, 0x89, 0xf7};                                 // mov rdi, rsi
    static const unsigned char call[] = {0xff, 0xd0};                                           // call rax
    static const unsigned char restore[] = {0x58, 0x41, 0x59, 0x41, 0x58, 0x59, 0x5a, 0x5e, 0x5f};  // pop rax r9 r8 rcx rdx rsi rdi
    static const unsigned char jump[] = {0xff, 0xe0};                                           // jmp rax
    unsigned char *p = stub;
    p = emit(p, save, sizeof save);  // 7 pushes: rsp is 16-byte aligned for the call
    p = emit(p, argument, sizeof argument);
    p = emitMovRax(p, (void *)intelatomicsFixIGIL);
    p = emit(p, call, sizeof call);
    p = emit(p, restore, sizeof restore);
    p = emit(p, entry, length);
    p = emitMovRax(p, entry + length);
    p = emit(p, jump, sizeof jump);
    if (mprotect(stub, 4096, PROT_READ | PROT_EXEC)) return false;
    unsigned char patch[12];
    emit(emitMovRax(patch, stub), jump, sizeof jump);
    return overwriteCode(entry, patch, sizeof patch);
}

// Installs into the loaded plugin once: import redirect (unless interposed already) and the IGIL entry hooks.
static pthread_mutex_t installLock = PTHREAD_MUTEX_INITIALIZER;
static bool textFixInstalled;
// OCLP 3.0.0's libMTLIntelCompilerPlugin.dylib re-exports libMTLIntelCompilerPlugin_real.dylib, so dlsym finds the entry points
// through either: only the image they are in is the plugin.
static bool defines(uint32_t image, void *handle, const char *symbol) {
    Dl_info info;
    void *address = dlsym(handle, symbol);
    return address && dladdr(address, &info) && info.dli_fbase == (const void *)_dyld_get_image_header(image);
}
static void hookPrepareInputs(void *plugin) {
    static const unsigned char kStart[13] = {0x55, 0x48, 0x89, 0xe5, 0x41, 0x56, 0x53, 0x49, 0x89, 0xf6, 0x48, 0x89, 0xfb};
    void *entry = dlsym(plugin, "_ZN16MTLIntelCompiler16prepareVSNOSDataEPN3USC37SCompilerInputStateVertexShaderOpenGLEP21MTLIntelCompilerInput");
    if (entry && !disabled("INTEL_PACKED_VERTEX_FIX"))
        originalPrepareInputs = (decltype(originalPrepareInputs))hookFunction((unsigned char *)entry, (void *)prepareInputs, kStart, sizeof kStart);
    if (logging()) fprintf(stderr, "[inteltex] prepareVSNOSData %s\n", originalPrepareInputs ? "hooked" : "NOT hooked");
}
// Haswell: a tessellated draw's vertex function becomes two shaders, domain and hull, and both results get the list of the
// argument buffers' members. The plugin frees the list after the first and copies and frees it again for the second, which
// ends the compiler service (s138; the stock compiler too): the second gets a list of its own.
static bool (*originalCompileDomain)(char *compiler, void *program, void *output, unsigned options, void *messages);
static bool compileDomainKeepingMembers(char *compiler, void *program, void *output, unsigned options, void *messages) {
    enum { kMembers = 0x118, kMemberCount = 0x120, kMemberSize = 20 };
    char *&members = *(char **)(compiler + kMembers);
    const size_t size = (size_t)*(unsigned *)(compiler + kMemberCount) * kMemberSize;
    char *forHull = members ? new char[size] : nullptr;
    if (forHull) memcpy(forHull, members, size);
    const bool failed = originalCompileDomain(compiler, program, output, options, messages);
    if (failed) delete[] forHull;  // no hull shader follows
    else members = forHull;
    return failed;
}
static void hookCompileDomain(void *plugin) {
    void *entry = dlsym(plugin, "_ZN16MTLIntelCompiler33compileDomainFunctionIGILtoBinaryEPN4iCBE11CProgramIfcERPN3AIR13Serialization25SSerializedCompilerOutputINS3_27SCompilerOutputDomainShaderEEEjRNSt3__112basic_stringIcNSA_11char_traitsIcEENSA_9allocatorIcEEEE");
    if (entry && !ivyBridgePlugin && !disabled("INTEL_PATCH_MEMBERS_FIX"))
        originalCompileDomain = (decltype(originalCompileDomain))hookFunction((unsigned char *)entry, (void *)compileDomainKeepingMembers);
    if (logging()) fprintf(stderr, "[inteltex] compileDomainFunctionIGILtoBinary %s\n", originalCompileDomain ? "hooked" : "NOT hooked");
}
static void installIntoPlugin(bool redirectImport) {
    static bool done;
    if (done) return;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i);
        if (!hasPluginName(name)) continue;
        void *h = dlopen(name, RTLD_NOLOAD | RTLD_LAZY);
        if (!h || (!defines(i, h, kIGILEntryPoints[0]) && !defines(i, h, kIGILEntryPointsIVB[1]))) continue;
        done = true;
        // Told apart by its own entry point, not only by the bundle in its path: test runs load the plugin by leaf name
        // from a temporary folder.
        ivyBridgePlugin = strstr(name, "AppleIntelHD4000GraphicsMTLDriver") || defines(i, h, kIGILEntryPointsIVB[1]);
        unsigned imports = redirectImport ? redirectImportedPointer((const mach_header_64 *)_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i), (void *)passManagerRun, (void *)hookedRun) : 0;
        const char *const *symbols = ivyBridgePlugin ? kIGILEntryPointsIVB : kIGILEntryPoints;
        size_t count = ivyBridgePlugin ? sizeof kIGILEntryPointsIVB / sizeof *kIGILEntryPointsIVB : sizeof kIGILEntryPoints / sizeof *kIGILEntryPoints;
        if (ivyBridgePlugin && disabled("INTEL_IVB_TEXT_FIX")) count = 0;
        unsigned hooks = 0;
        for (size_t s = 0; s < count; s++) {
            unsigned char *entry = h ? (unsigned char *)dlsym(h, symbols[s]) : nullptr;
            if (entry && hookIGILEntry(entry)) hooks++;
        }
        textFixInstalled = count && hooks == count;
        if (textFixInstalled) hookPrepareInputs(h);
        hookCompileDomain(h);
        hookBuildRequest(h);
        if (logging()) fprintf(stderr, "[inteltex] %s: %u import(s) redirected, %u IGIL entry point(s) hooked\n", name, imports, hooks);
    }
}

// ---- IGILUniformAnalysis::getDependency (libIGIL-Metal) ---------------------------------------------------------------
// getDependency(V) reads past the end of the uniformity map's buckets for an instruction with no entry yet (calculate_dep
// asks two levels down, for ashr (add (shl x, c), y), c): garbage, or a compiler-service crash when the map ends at a
// page (i49; the stock compiler too). Such an instruction counts as varying (4); the worklist recomputes its users once
// it gets an entry.
static const unsigned char kGetDependencyPrologue[13] = {0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x53, 0x48, 0x83, 0xec, 0x18};
static unsigned (*originalGetDependency)(void *self, const void *value);
static bool (*uniformHasDependency)(void *self, const void *value);
static std::atomic<unsigned> uniformMisses;
static unsigned hookedGetDependency(void *self, const void *value) {
    if (llvm38::valueId(value) >= llvm38::kFirstInstruction && !uniformHasDependency(self, value)) return uniformMisses++, 4;
    return originalGetDependency(self, value);
}

// ---- IGILUniformAnalysis::updatePHIDepAtJoin (libIGIL-Metal) ----------------------------------------------------------
// Where lanes take different sides of a branch, a value that depends on the side differs between them. The analysis only compares what comes from the blocks
// inside the branch: in `c = t[0]; if (x) { c = t[2]; if (y) ...; else ...; }` c counted as the same for all lanes, and every lane got the first one's texture or
// sampler (i149). What comes straight from the block of the branch is compared here.
struct BranchRegion {  // libIGIL's BranchInfo; the blocks are a DenseSet's buckets
    LLVMValueRef branch;
    LLVMBasicBlockRef join, *blocks;
    unsigned count, tombstones, buckets;
    bool has(LLVMBasicBlockRef block) const { return std::find(blocks, blocks + buckets, block) != blocks + buckets; }
};
enum { kVariesByLane = 4 };
static void (*originalPhisAtJoin)(void *self, LLVMBasicBlockRef join, const BranchRegion *region);
static void (*updateUniformity)(void *self, LLVMValueRef inst, unsigned dependency);
static bool isOtherValueInside(LLVMValueRef phi, LLVMValueRef straight, const BranchRegion &region) {
    for (unsigned i = 0, n = LLVMCountIncoming(phi); i < n; i++) {
        LLVMValueRef value = LLVMGetIncomingValue(phi, i);
        if (value != straight && !LLVMIsUndef(value) && region.has(LLVMGetIncomingBlock(phi, i))) return true;
    }
    return false;
}
static void hookedPhisAtJoin(void *self, LLVMBasicBlockRef join, const BranchRegion *region) {
    originalPhisAtJoin(self, join, region);
    LLVMBasicBlockRef own = LLVMGetInstructionParent(region->branch);
    for (LLVMValueRef phi = LLVMGetFirstInstruction(join); phi && LLVMIsAPHINode(phi); phi = LLVMGetNextInstruction(phi))
        for (unsigned i = 0, n = LLVMCountIncoming(phi); i < n; i++) {
            LLVMValueRef straight = LLVMGetIncomingValue(phi, i);
            if (LLVMGetIncomingBlock(phi, i) != own || LLVMIsUndef(straight) || !isOtherValueInside(phi, straight, *region)) continue;
            if (!uniformHasDependency(self, phi) || originalGetDependency(self, phi) != kVariesByLane) updateUniformity(self, phi, kVariesByLane);
            break;
        }
}
static void hookPhisAtJoin(void *igil) {
    unsigned char *atJoin = (unsigned char *)dlsym(igil, "_ZN4llvm19IGILUniformAnalysis18updatePHIDepAtJoinEPNS_10BasicBlockEPNS_10BranchInfoE");
    updateUniformity = (decltype(updateUniformity))dlsym(igil, "_ZN4llvm19IGILUniformAnalysis12updateDepMapEPKNS_11InstructionENS_11UABaseClass12UADependancyE");
    if (atJoin && updateUniformity && originalGetDependency && !disabled("INTEL_UNIFORM_JOIN_FIX")) originalPhisAtJoin = (decltype(originalPhisAtJoin))hookFunction(atJoin, (void *)hookedPhisAtJoin);
    if (logging()) fprintf(stderr, "[inteltex] libIGIL-Metal: updatePHIDepAtJoin %s\n", originalPhisAtJoin ? "hooked" : "NOT hooked");
}

// ---- IGILHelperFunctions::isValueUsed (Ivy Bridge libIGIL-Metal) ------------------------------------------------------
// IGILair_ldst_handling's isValueUsed walk calls Use::getUser five times per step and allocates a std::set node per user:
// Core Animation's uber shader took 26 s to compile, and WindowServer waited on it for up to a minute at the first boot
// after an install (i74; the stock compiler too). This is the same walk with the same answers: one getUser per use, a
// flat pointer set, an explicit stack. Only the Ivy Bridge build (checked by hash), only for an empty set, which is all
// its callers pass. INTEL_VALUE_USED_CHECK=1 runs the original too and reports any difference.
static const uint64_t kIsValueUsedHashIVB = 0xe6c9c39bb2e6d97dULL;
static const size_t kIsValueUsedSizeIVB = 594;
static bool (*originalIsValueUsed)(void *visited, const char *target, const char *root, const char *begin, const char *end);
extern "C" const char *useGetUser(const char *use) asm("__ZNK4llvm3Use7getUserEv");
struct NameRef { const char *data; size_t length; };
extern "C" NameRef valueGetName(const char *value) asm("__ZNK4llvm5Value7getNameEv");
static std::atomic<unsigned long> valueUsedMismatches, valueUsedCalls, valueUsedSteps, valueUsedRootKinds[256];
namespace valueused {
using namespace llvm38;
// Open addressing on pointers; returns false if already present. Kept per thread and emptied after each walk by
// clearing only the slots it filled (a compile calls the walk thousands of times).
struct PointerSet {
    std::vector<uintptr_t> slots = std::vector<uintptr_t>(1024);
    std::vector<size_t> filled;
    bool insert(uintptr_t p) {
        if (2 * (filled.size() + 1) > slots.size()) grow();
        size_t mask = slots.size() - 1, i = (p >> 4) * 0x9e3779b97f4a7c15ULL >> 20 & mask;
        for (;; i = (i + 1) & mask) {
            if (slots[i] == p) return false;
            if (!slots[i]) return slots[i] = p, filled.push_back(i), true;
        }
    }
    void grow() {
        std::vector<uintptr_t> old(slots.size() * 2);
        old.swap(slots);
        filled.clear();
        for (uintptr_t p : old) if (p) insert(p);
    }
    void clear() {
        for (size_t i : filled) slots[i] = 0;
        filled.clear();
    }
};
static bool namePrefix(const char *function, const char *prefix, size_t n) {
    NameRef name = valueGetName(function);
    return name.length >= n && !memcmp(name.data, prefix, n);
}
struct Frame { const char *value, *next, *end; };
struct Walker { std::vector<Frame> stack; PointerSet visited; };
static bool walk(const char *target, const char *root, const char *begin, const char *end) {
    static thread_local Walker walker;
    struct Reset { Walker &w; ~Reset() { w.stack.clear(); w.visited.clear(); } } reset{walker};
    std::vector<Frame> &stack = walker.stack;
    PointerSet &visited = walker.visited;
    stack.push_back({root, begin, end});
    while (!stack.empty()) {
        Frame &f = stack.back();
        if (f.next == f.end) { stack.pop_back(); continue; }
        const char *use = f.next, *value = f.value;
        f.next = nextUse(use);
        const char *user = useGetUser(use);
        if (!visited.insert((uintptr_t)user)) continue;
        if (logging()) valueUsedSteps++;
        unsigned char kind = valueId(user);
        if (user == target) {
            if (kind == kLoadInstruction || kind == kStoreInstruction) { if (lastOperand(user) == value) return true; continue; }
            return true;
        }
        if (kind == kGEPInstruction) {
            if (operand(user, 0) == value) stack.push_back({user, firstUse(user), nullptr});
            continue;
        }
        if (kind == kLoadInstruction || kind == kStoreInstruction) continue;
        if (kind == kCallInstruction) {
            const char *callee = lastOperand(user);
            if (!callee || valueId(callee) != kFunctionValue || !namePrefix(callee, "llvm.", 5)) continue;  // Function::isIntrinsic
            if (namePrefix(callee, "llvm.igil.ld", 12) || namePrefix(callee, "llvm.igil.st", 12)) continue;
        }
        stack.push_back({user, firstUse(user), nullptr});
    }
    return false;
}
}  // namespace valueused
static void reportValueUsed() {
    fprintf(stderr, "[inteltex] isValueUsed: %lu walks, %lu users visited; roots by value id:", valueUsedCalls.load(), valueUsedSteps.load());
    for (int i = 0; i < 256; i++) if (valueUsedRootKinds[i]) fprintf(stderr, " %d:%lu", i, valueUsedRootKinds[i].load());
    fprintf(stderr, "\n");
}
static bool hookedIsValueUsed(void *visited, const char *target, const char *root, const char *begin, const char *end) {
    if (((const size_t *)visited)[2]) return originalIsValueUsed(visited, target, root, begin, end);  // std::set size
    bool result = valueused::walk(target, root, begin, end);
    if (logging()) {
        static std::once_flag once;
        std::call_once(once, [] { atexit(reportValueUsed); });
        valueUsedCalls++;
        valueUsedRootKinds[llvm38::valueId(root)]++;
    }
    static const bool check = getenv("INTEL_VALUE_USED_CHECK") && !disabled("INTEL_VALUE_USED_CHECK");
    if (check && result != originalIsValueUsed(visited, target, root, begin, end)) {
        valueUsedMismatches++;
        fprintf(stderr, "[inteltex] isValueUsed MISMATCH: fast %d (target %p root %p)\n", result, target, root);
    }
    return result;
}
static uint64_t fnv1a(const unsigned char *p, size_t n) {
    uint64_t h = 0xcbf29ce484222325ULL;
    while (n--) h = (h ^ *p++) * 0x100000001b3ULL;
    return h;
}

// ---- IGILEndifBlockRecovery (libIGIL-Metal) ----------------------------------------------------------------------------
// Where both sides of an `if` end a round of a loop, this pass has them meet in a new block that goes back to the loop's start. It takes
// each side's first successor for the start. A side that ends in `if (done) break;` has the start second: the pass cut off the way out
// instead, and the compiler crashed, or filled the memory until the Mac restarted (i113; the stock compiler too). So such sides are
// turned round before the pass sees them.
static bool (*originalRecoverEndifBlock)(void *pass, void *loop, void *manager);
enum { kLoopBlocks = 0x20, kDeletePass = 1, kRunOnLoop = 17, kRunOnFunction = 17 };  // the loop's list of blocks, its start first; the pass's virtual functions
static LLVMValueRef onlyBranchTo(LLVMBasicBlockRef block) {
    LLVMUseRef use = LLVMGetFirstUse(LLVMBasicBlockAsValue(block));
    return use && !LLVMGetNextUse(use) ? LLVMIsABranchInst(LLVMGetUser(use)) : nullptr;
}
static bool endsRoundOf(LLVMBasicBlockRef start, LLVMBasicBlockRef side) {
    LLVMValueRef end = LLVMGetBasicBlockTerminator(side);
    for (unsigned k = 0; k < LLVMGetNumSuccessors(end); k++) if (LLVMGetSuccessor(end, k) == start) return onlyBranchTo(side);
    return false;
}
static unsigned putStartFirst(LLVMBasicBlockRef start) {
    std::vector<LLVMValueRef> ends;
    for (LLVMUseRef use = LLVMGetFirstUse(LLVMBasicBlockAsValue(start)); use; use = LLVMGetNextUse(use)) {
        LLVMValueRef end = LLVMIsABranchInst(LLVMGetUser(use));
        if (!end || !LLVMIsConditional(end) || LLVMGetSuccessor(end, 0) == start) continue;
        LLVMValueRef fork = onlyBranchTo(LLVMGetInstructionParent(end));
        if (fork && LLVMIsConditional(fork) && endsRoundOf(start, LLVMGetSuccessor(fork, 0)) && endsRoundOf(start, LLVMGetSuccessor(fork, 1))) ends.push_back(end);
    }
    for (LLVMValueRef end : ends) {
        LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetTypeContext(LLVMTypeOf(LLVMGetCondition(end))));
        LLVMPositionBuilderBefore(b, end);
        LLVMSetCondition(end, LLVMBuildNot(b, LLVMGetCondition(end), ""));
        LLVMSetSuccessor(end, 1, LLVMGetSuccessor(end, 0));
        LLVMSetSuccessor(end, 0, start);
        LLVMDisposeBuilder(b);
    }
    return (unsigned)ends.size();
}
static bool recoverEndifBlock(void *pass, void *loop, void *manager) {
    LLVMBasicBlockRef *blocks;
    memcpy(&blocks, (const char *)loop + kLoopBlocks, sizeof blocks);
    const unsigned turned = putStartFirst(blocks[0]);
    if (turned && logging()) fprintf(stderr, "[inteltex] %u way(s) out of a loop kept from IGILEndifBlockRecovery\n", turned);
    return originalRecoverEndifBlock(pass, loop, manager);
}
static void hookRecoverEndifBlock(void *igil) {  // the function has no exported name, but the one that makes the pass does
    void *(*makePass)() = (void *(*)())dlsym(igil, "_Z32createIGILEndifBlockRecoveryPassv");
    if (makePass && !disabled("INTEL_LOOP_EXIT_FIX")) {
        void *pass = makePass(), **functions = *(void ***)pass;
        originalRecoverEndifBlock = (decltype(originalRecoverEndifBlock))hookFunction((unsigned char *)functions[kRunOnLoop], (void *)recoverEndifBlock);
        ((void (*)(void *))functions[kDeletePass])(pass);
    }
    if (logging()) fprintf(stderr, "[inteltex] libIGIL-Metal: IGILEndifBlockRecovery %s\n", originalRecoverEndifBlock ? "hooked" : "NOT hooked");
}

enum { kTypeKindHalf = 1, kTypeKindFloat = 2, kTypeKindInteger = 8, kTypeKindVector = 13, kOpcodeSExt = 32,
       kOpcodeSIToFP = 36, kRealOGT = 2, kRealOLT = 4 };
enum { kTypeKindStruct = 10, kTypeKindArray = 11, kTypeKindPointer = 12, kByValAttribute = 1 << 7, kICmpEQ = 32, kICmpNE = 33 };

// ---- IGILMergeLoads (libIGIL-Metal) ------------------------------------------------------------------------------------
// This pass makes one read of two neighbouring ones, of textures and samplers too, after which the plugin knew neither: what was read from them was 0. Such
// reads are left where a variable picks from an array of them, next to elements at fixed places, also those of a loop that was unrolled (i135). The pass leaves
// reads that aren't aligned, so these aren't while it runs.
//
// It makes one read of numbers that lie within 16 bytes, where the first of them was read, unless a store between them may change what is read. That it asks LLVM,
// but hands over the store and the load themselves instead of their addresses, and since those are no pointers, the answer was always no: in `a = p[4]; p[j] = b;
// c = p[5];` c was what p[5] held before the store, in buffers, threadgroup memory and the function's own arrays (i172). It gets the answer for the addresses.
static bool isHandleType(LLVMTypeRef type);
struct MemoryLocation { const void *pointer; uint64_t size; const void *tags[3]; };
extern "C" MemoryLocation locationOfLoad(LLVMValueRef load) asm("__ZN4llvm14MemoryLocation3getEPKNS_8LoadInstE");
extern "C" MemoryLocation locationOfStore(LLVMValueRef store) asm("__ZN4llvm14MemoryLocation3getEPKNS_9StoreInstE");
extern "C" int aliasResult(void *analyses, const MemoryLocation *a, const MemoryLocation *b) asm("__ZN4llvm9AAResults5aliasERKNS_14MemoryLocationES3_");
extern "C" int scopedAliasResult(void *analysis, const MemoryLocation *a, const MemoryLocation *b) asm("__ZN4llvm21ScopedNoAliasAAResult5aliasERKNS_14MemoryLocationES3_");
static bool mayChange(void *analyses, const MemoryLocation &written, const MemoryLocation &read) {
    enum { kNoAlias = 0 };
    auto addressSpace = [](const MemoryLocation &l) { return LLVMGetPointerAddressSpace(LLVMTypeOf((LLVMValueRef)l.pointer)); };
    void *noState[8] = {};  // it has none; Metal's front end notes in the tags which buffers are different ones
    return addressSpace(written) == addressSpace(read) && scopedAliasResult(noState, &written, &read) != kNoAlias && aliasResult(analyses, &written, &read) != kNoAlias;
}
static int aliasOfAccesses(void *analyses, const MemoryLocation *a, const MemoryLocation *b) {
    LLVMValueRef writer = (LLVMValueRef)a->pointer, load = (LLVMValueRef)b->pointer;
    if (writer == load || !LLVMIsALoadInst(load) || !LLVMIsAInstruction(writer) || LLVMIsALoadInst(writer)) return aliasResult(analyses, a, b);
    const MemoryLocation read = locationOfLoad(load);
    if (LLVMIsAStoreInst(writer)) return mayChange(analyses, locationOfStore(writer), read);
    for (int i = 0; i < LLVMGetNumOperands(writer); i++) {  // atomics, copies and the like
        LLVMValueRef operand = LLVMGetOperand(writer, i);
        const bool leadsToNumbers = LLVMGetTypeKind(LLVMTypeOf(operand)) == kTypeKindPointer && !isHandleType(LLVMTypeOf(operand)) && !LLVMIsAFunction(operand);
        if (leadsToNumbers && mayChange(analyses, {operand, UINT64_MAX, {}}, read)) return true;
    }
    return false;
}
// It states that what it reads at once lies at a word's address, which is true, but then the back end reads the words one by one, writes them to scratch memory and
// reads them from there together. Haswell reads up to four words from any word's address: stated as aligned, they are read in one go, up to three times faster
// than the stock compiler does it (16 numbers in a row, a kernel's uniforms). Vertex and fragment functions read constants in blocks at addresses that are
// multiples of 16 bytes; there the statement would have to be true, and the back end joins such reads well by itself.
static bool kernelOnly(LLVMModuleRef module, LLVMValueRef function);
static unsigned readWordsAtOnce(LLVMValueRef f) {
    enum { kWord = 4, kFourWords = 16, kConstant = 2 };
    if (ivyBridgePlugin || disabled("INTEL_WIDE_READ_FIX")) return 0;
    const bool readsConstantsByWords = kernelOnly(LLVMGetGlobalParent(f), f);
    unsigned wide = 0;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
            if (!LLVMIsALoadInst(inst) || LLVMGetVolatile(inst) || LLVMGetAlignment(inst) != kWord) continue;
            LLVMTypeRef type = LLVMTypeOf(inst), lane = LLVMGetTypeKind(type) == kTypeKindVector ? LLVMGetElementType(type) : nullptr;
            const bool ofWords = lane && (LLVMGetTypeKind(lane) == kTypeKindFloat || (LLVMGetTypeKind(lane) == kTypeKindInteger && LLVMGetIntTypeWidth(lane) == kWord * 8));
            const bool ofConstants = LLVMGetPointerAddressSpace(LLVMTypeOf(LLVMGetOperand(inst, 0))) == kConstant;
            if (ofWords && (readsConstantsByWords || !ofConstants)) LLVMSetAlignment(inst, kFourWords), wide++;
        }
    return wide;
}
static bool (*originalMergeLoads)(void *pass, LLVMValueRef f);
static bool mergeLoads(void *pass, LLVMValueRef f) {
    std::vector<std::pair<LLVMValueRef, unsigned>> alignments;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
            if (LLVMIsALoadInst(inst) && isHandleType(LLVMTypeOf(inst))) alignments.push_back({inst, LLVMGetAlignment(inst)}), LLVMSetAlignment(inst, 1);
    const bool changed = originalMergeLoads(pass, f);
    for (const auto &[load, alignment] : alignments) LLVMSetAlignment(load, alignment);
    if (alignments.size() > 1 && logging()) fprintf(stderr, "[inteltex] %zu load(s) of textures or samplers kept from IGILMergeLoads\n", alignments.size());
    if (const unsigned wide = readWordsAtOnce(f); wide && logging()) fprintf(stderr, "[inteltex] %u load(s) of several words done in one go\n", wide);
    return changed;
}
static void hookMergeLoads(void *igil) {
    void *(*makePass)(void *) = (void *(*)(void *))dlsym(igil, "_Z24createIGILMergeLoadsPassPN4llvm19AnnotationBlockInfoE");
    if (makePass && !disabled("INTEL_FIXED_ELEMENT_FIX")) {
        void *pass = makePass(nullptr), **functions = *(void ***)pass;
        originalMergeLoads = (decltype(originalMergeLoads))hookFunction((unsigned char *)functions[kRunOnFunction], (void *)mergeLoads);
        ((void (*)(void *))functions[kDeletePass])(pass);
    }
    Dl_info library;
    unsigned questions = 0;
    if (makePass && !disabled("INTEL_STALE_RELOAD_FIX") && dladdr((void *)makePass, &library))
        for (uint32_t i = 0; i < _dyld_image_count(); i++)
            if (library.dli_fbase == (const void *)_dyld_get_image_header(i))
                questions = redirectImportedPointer((const mach_header_64 *)library.dli_fbase, _dyld_get_image_vmaddr_slide(i), (void *)aliasResult, (void *)aliasOfAccesses);
    if (logging()) fprintf(stderr, "[inteltex] libIGIL-Metal: IGILMergeLoads %s, %u question(s) about stores answered\n", originalMergeLoads ? "hooked" : "NOT hooked", questions);
}

// ---- the samplers of each texture (libIGIL-Metal) ----------------------------------------------------------------------
// The description of a texture lists the samplers it is used with, and the driver sets up a sampler for the first texture that lists it. The plugin asks for
// a sampler's number by that of the app's argument, but those written in the shader have none and share -1: every texture got the first of them in its
// list instead of its own, so integer cubes kept losing their corners (i143). The number is in what GetSampler returns just before.
typedef SDValue (*GetSampler)(const void *self, SDValue sampler, SDValue, SDValue, const SDLoc *, void *dag, unsigned *argument, unsigned *);
static GetSampler originalGetSampler;
static unsigned (*originalGetSamplerIndex)(const void *samplers, unsigned argument);
static thread_local bool isWrittenInShader;
static thread_local unsigned writtenSampler;  // its number, if so
static SDValue getSampler(const void *self, SDValue sampler, SDValue first, SDValue second, const SDLoc *where, void *dag, unsigned *argument, unsigned *place) {
    const SDValue result = originalGetSampler(self, sampler, first, second, where, dag, argument, place);
    isWrittenInShader = *argument == UINT32_MAX;
    if (isWrittenInShader) writtenSampler = (unsigned)constantValue(self, result, dag, isWrittenInShader);
    return result;
}
static unsigned getSamplerIndex(const void *samplers, unsigned argument) { return isWrittenInShader ? writtenSampler : originalGetSamplerIndex(samplers, argument); }
static void hookSamplerLists(void *igil) {
    unsigned char *sampler = (unsigned char *)dlsym(igil, "_ZNK4llvm18IGILTargetLowering10GetSamplerENS_7SDValueES1_S1_NS_5SDLocERNS_12SelectionDAGERjS5_");
    unsigned char *index = (unsigned char *)dlsym(igil, "_ZN4llvm18IGILSamplerSurface15GetSamplerIndexEj");
    static const unsigned char kStart[] = {0x55, 0x48, 0x89, 0xe5, 0x4c, 0x8b, 0x07, 0x48, 0x83, 0xc7, 0x08, 0x31, 0xc0};
    if (sampler && index && constantValue && !disabled("INTEL_SAMPLER_LIST_FIX")) originalGetSampler = (GetSampler)hookFunction(sampler, (void *)getSampler);
    if (originalGetSampler) originalGetSamplerIndex = (decltype(originalGetSamplerIndex))hookFunction(index, (void *)getSamplerIndex, kStart, sizeof kStart);
    if (logging()) fprintf(stderr, "[inteltex] libIGIL-Metal: GetSamplerIndex %s\n", originalGetSamplerIndex ? "hooked" : "NOT hooked");
}

// The back-end hooks, once libIGIL-Metal is loaded (the plugin loads it on demand).
static void hookTextureOrder(void *igil);
static bool installIntoBackEnd(void *igil) {
    unsigned char *valueUsed = (unsigned char *)dlsym(igil, "_ZN19IGILHelperFunctions11isValueUsedERNSt3__13setIPN4llvm5ValueENS0_4lessIS4_EENS0_9allocatorIS4_EEEEPKS3_SC_NS3_17use_iterator_implIKNS2_3UseEEESG_");
    if (valueUsed && fnv1a(valueUsed, kIsValueUsedSizeIVB) == kIsValueUsedHashIVB && !disabled("INTEL_VALUE_USED_FIX"))
        originalIsValueUsed = (bool (*)(void *, const char *, const char *, const char *, const char *))hookFunction(valueUsed, (void *)hookedIsValueUsed);
    if (logging()) fprintf(stderr, "[inteltex] libIGIL-Metal: isValueUsed %s\n", originalIsValueUsed ? "hooked" : "NOT hooked");
    unsigned char *dependency = (unsigned char *)dlsym(igil, "_ZN4llvm19IGILUniformAnalysis13getDependencyEPKNS_5ValueE");
    uniformHasDependency = (bool (*)(void *, const void *))dlsym(igil, "_ZN4llvm19IGILUniformAnalysis13hasDependencyEPKNS_5ValueE");
    if (dependency && uniformHasDependency && !disabled("INTEL_UNIFORM_DEPENDENCY_FIX"))
        originalGetDependency = (unsigned (*)(void *, const void *))hookFunction(dependency, (void *)hookedGetDependency,
                                                                                 kGetDependencyPrologue, sizeof kGetDependencyPrologue);
    if (logging()) fprintf(stderr, "[inteltex] libIGIL-Metal: getDependency %s\n", originalGetDependency ? "hooked" : "NOT hooked");
    hookPhisAtJoin(igil);
    hookRecoverEndifBlock(igil);
    hookMergeLoads(igil);
    hookTextureOrder(igil);
    unsigned char *lower = (unsigned char *)dlsym(igil, "_ZNK4llvm18IGILTargetLowering16LowerImageAtomicEjNS_7SDValueERNS_12SelectionDAGE");
    unsigned char *print = (unsigned char *)dlsym(igil, "_ZN4llvm14IGILUAVSurface12PrintOperandERNS_11raw_ostreamEjPNS_16IGILRegisterInfoE");
    constantValue = (uint64_t(*)(const void *, const SDValue &, void *, bool &))dlsym(
        igil, "_ZNK4llvm18IGILTargetLowering27get64bitConstantFromSDValueERKNS_7SDValueERNS_12SelectionDAGERb");
    hookSamplerLists(igil);
    if (!lower || !print || !constantValue) return false;
    originalPrintUAVOperand = (void (*)(void *, void *, unsigned, void *))hookFunction(print, (void *)hookedPrintUAVOperand);
    if (originalPrintUAVOperand)
        originalLowerImageAtomic = (SDValue(*)(const void *, unsigned, SDValue, void *))hookFunction(lower, (void *)hookedLowerImageAtomic);
    if (logging()) fprintf(stderr, "[inteltex] libIGIL-Metal: LowerImageAtomic %s\n", originalLowerImageAtomic ? "hooked" : "NOT hooked");
    return originalLowerImageAtomic != nullptr;
}

// ---- kernel attributes the IGIL back end rejects ---------------------------------------------------------------------
// IGILParseMetadata aborts the compiler service on the air.max_work_group_size that
// [[max_total_threads_per_threadgroup(N)]] adds (every Firefox WebGPU device on the Intel GPU was lost). The value is
// only a hint and the parser skips empty attribute nodes, so it becomes !{}.
static unsigned dropMaxWorkGroupSize(LLVMModuleRef module) {
    unsigned dropped = 0;
    void *empty = nullptr;
    forEachEntryPoint(module, [&](const EntryPoint &entry) {
        if (strcmp(entry.list, "air.kernel")) return;
        for (unsigned i = 1; i < entry.operands.size(); i++) {
            std::vector<LLVMValueRef> attribute = metadataOperands(entry.operands[i]);
            if (attribute.empty() || !isString(attribute[0], "air.max_work_group_size")) continue;
            void *node = metadataOf(entry.node);
            if (!empty) empty = metadataOf(LLVMMDNodeInContext(LLVMGetModuleContext(module), nullptr, 0));
            if (!node || !empty) continue;
            mdNodeReplaceOperand(node, i, empty);
            dropped++;
        }
    });
    return dropped;
}

// The plugin's MetadataParser::parseArgument asserts that an argument with air.struct_type_info points to a struct,
// which aborts MTLCompilerService for `device T (&)[N]` arguments (naga writes them; i01). For plain-data structs the
// info is reflection only, so it is dropped from such arguments.
// Struct info that describes plain data only: scalar, vector or plain-struct members; no buffers, textures or samplers.
static bool plainStructInfo(LLVMValueRef info, int depth) {
    if (!info || depth > 8) return false;
    std::vector<LLVMValueRef> members = metadataOperands(info);
    for (size_t i = 0; i < members.size(); i++) {
        LLVMValueRef m = members[i];
        if (m && LLVMIsAMDNode(m)) {
            if (i == 0 || !isString(members[i - 1], "air.struct_type_info") || !plainStructInfo(m, depth + 1)) return false;
            continue;
        }
        unsigned length = 0;
        const char *text = m && LLVMIsAMDString(m) ? LLVMGetMDString(m, &length) : nullptr;
        if (text && length >= 4 && !memcmp(text, "air.", 4) && !isString(m, "air.struct_type_info")) return false;
    }
    return true;
}

static bool isPointerToArray(LLVMValueRef value) {
    enum { kPointerKind = 12, kArrayKind = 11 };  // LLVMTypeKind
    LLVMTypeRef type = LLVMTypeOf(value);
    return LLVMGetTypeKind(type) == kPointerKind && LLVMGetTypeKind(LLVMGetElementType(type)) == kArrayKind;
}
static unsigned dropArrayStructInfo(LLVMModuleRef module) {
    return rewriteEachArgument(module, [](LLVMValueRef function, const std::vector<LLVMValueRef> &description) {
        std::vector<LLVMValueRef> withoutStructInfo;
        long param = description.empty() ? -1 : metadataInt(description[0]);
        long info = indexOfKeyWithValue(description, "air.struct_type_info");
        if (!function || param < 0 || info < 0 || (unsigned long)param >= LLVMCountParams(function)) return withoutStructInfo;
        if (!isPointerToArray(LLVMGetParam(function, (unsigned)param))) return withoutStructInfo;
        if (!plainStructInfo(description[info + 1], 0)) return withoutStructInfo;  // resources inside (indirect arguments)
        for (long j = 0; j < (long)description.size(); j++)
            if (j != info && j != info + 1) withoutStructInfo.push_back(description[j]);
        return withoutStructInfo;
    });
}

// ---- argument-buffer references in the 12.x plugin's emulation --------------------------------------------------------
// The 12.x plugin's argument-buffer emulation writes each hidden buffer's number into the operand after
// "air.location_index". For a reference member the macOS 14 front end puts "air.buffer_size" there first, so the number
// lands in the size and the kernel uses a buffer the driver never binds (Safari's WebGPU compute on Haswell). (i83, s86)
enum EmulatedReferenceOperand { kArgNo, kKind, kSizeKey, kSlot, kLocationKey, kMemberId, kFirstOtherOperand };
static bool hasEmulationSlotInSizeField(const std::vector<LLVMValueRef> &description) {
    return description.size() >= kFirstOtherOperand && isString(description[kKind], "air.buffer") &&
           isString(description[kSizeKey], "air.buffer_size") && metadataInt(description[kSlot]) >= 0 &&
           isString(description[kLocationKey], "air.location_index") && metadataInt(description[kMemberId]) >= 0 &&
           isString(description.back(), "air.emulation_argument");
}
static unsigned moveEmulatedReferenceSlotsToLocation(LLVMModuleRef module) {
    if (disabled("INTEL_EMULATED_REFERENCE_FIX")) return 0;
    return rewriteEachArgument(module, [](LLVMValueRef, const std::vector<LLVMValueRef> &description) {
        std::vector<LLVMValueRef> pointerMemberForm;
        if (!hasEmulationSlotInSizeField(description)) return pointerMemberForm;
        pointerMemberForm = {description[kArgNo], description[kKind], description[kLocationKey], description[kSlot]};
        pointerMemberForm.insert(pointerMemberForm.end(), description.begin() + kFirstOtherOperand, description.end());
        return pointerMemberForm;
    });
}

// ---- argument buffers on Ivy Bridge ---------------------------------------------------------------------------------
// OCLP's 11.7.10 Ivy Bridge plugin doesn't emulate argument buffers and its driver has no argument-buffer runtime: a
// pointer member was read as an offset into the argument buffer itself, and vertex and fragment functions failed to
// build (i85, s61; WebKit's ANGLE puts every WebGL 2 uniform block in one). Each pointer member becomes a hidden buffer
// parameter __ivbab_<argument buffer index>_<id> at a free buffer index counted down from 30 (vertex functions keep
// 0-16 for vertex buffers), which LegacyMetalCompat/IvyBridgeArgumentBindings.m binds; texture and sampler members,
// which crashed the compiler service, likewise become hidden texture and sampler parameters counted down from 30 and 15
// (s86), and arrays of them arrays (s140). An argument buffer that a member points to becomes a hidden parameter first,
// then its members do (s141). Constants stay in the argument buffer.
// (LLVMGetAttributeCountAtIndex dereferences an empty attribute set in this LLVM, so the attributes go over whole)
extern "C" void functionCopyAttributesFrom(void *function, const void *source) asm("__ZN4llvm8Function18copyAttributesFromEPKNS_11GlobalValueE");
extern "C" void basicBlockInsertInto(void *block, void *function, void *before) asm("__ZN4llvm10BasicBlock10insertIntoEPNS_8FunctionEPS0_");
extern "C" void *valueAsMetadataGet(void *value) asm("__ZN4llvm15ValueAsMetadata3getEPNS_5ValueE");

enum { kAbIntegerKind = 8, kAbStructKind = 10, kAbArrayKind = 11, kAbPointerKind = 12 };  // LLVMTypeKind

enum { kSlotBuffer, kSlotTexture, kSlotSampler, kSlotKinds };
struct ArgumentBufferSlot {  // one pointer or handle of an argument buffer, reached by GEP(argument buffer, 0, path...)
    unsigned kind, bufferIndex, id, hidden;
    std::vector<unsigned> path;
    LLVMValueRef kindNode;  // the member's !{n, !"air.buffer", !"air.location_index", id, count, ...}
    LLVMValueRef param = nullptr;
    LLVMTypeRef type = nullptr;  // the pointer or handle type at the path: the hidden parameter's type
    unsigned count = 0;  // of an array of textures or samplers, whose path leads to the array: its length
};


// The members of a struct_type_info node: [!"air.struct_type_info", !nested,] offset, size, count, type name, name,
// !"air.indirect_argument", !kind-or-i32 each. The i32 of a nested member (a metal::array) is its first id.
struct StructInfoMember { long count; LLVMValueRef nested, kind; long firstId, offset; };
static bool structInfoMembers(LLVMValueRef info, std::vector<StructInfoMember> &out) {
    std::vector<LLVMValueRef> ops = metadataOperands(info);
    for (size_t i = 0; i < ops.size();) {
        LLVMValueRef nested = nullptr;
        if (isString(ops[i], "air.struct_type_info")) {
            if (i + 1 >= ops.size() || !LLVMIsAMDNode(ops[i + 1])) return false;
            nested = ops[i + 1];
            i += 2;
        }
        if (i + 7 > ops.size() || !isString(ops[i + 5], "air.indirect_argument")) return false;
        bool node = LLVMIsAMDNode(ops[i + 6]);
        out.push_back({metadataInt(ops[i + 2]), nested, node ? ops[i + 6] : nullptr, node ? -1 : metadataInt(ops[i + 6]), metadataInt(ops[i])});
        i += 7;
    }
    return !out.empty();
}
static bool isArgumentBuffer(const std::vector<LLVMValueRef> &description) { return description.size() > 1 && isString(description[1], "air.indirect_buffer"); }
static bool isBufferKind(LLVMValueRef kind, long &id) {
    std::vector<LLVMValueRef> f = metadataOperands(kind);
    if (f.size() < 2 || (!isString(f[1], "air.buffer") && !isArgumentBuffer(f))) return false;
    id = fieldAfter(f, "air.location_index");
    return id >= 0;
}
// A texture or sampler member: kSlotTexture / kSlotSampler, its id, and the path to its handle in its element (a
// metal::texture2d / metal::sampler struct around one pointer: {0}; the pointer itself: {}). -1 if it isn't one.
static int handleSlotKind(LLVMValueRef kind, LLVMTypeRef element, long &id, std::vector<unsigned> &inner, LLVMTypeRef &pointer) {
    std::vector<LLVMValueRef> f = metadataOperands(kind);
    if (f.size() < 2) return -1;
    int slot = isString(f[1], "air.texture") ? kSlotTexture : isString(f[1], "air.sampler") ? kSlotSampler : -1;
    if (slot < 0 || fieldAfter(f, "air.location_index", 2) > 1 || disabled("INTEL_IVB_ARGUMENT_BUFFER_TEXTURES")) return -1;
    id = fieldAfter(f, "air.location_index");
    inner.clear();
    if (LLVMGetTypeKind(element) == kAbStructKind && LLVMCountStructElementTypes(element) == 1) {
        element = LLVMStructGetTypeAtIndex(element, 0);
        inner.push_back(0);
    }
    pointer = element;
    return id >= 0 && LLVMGetTypeKind(element) == kAbPointerKind ? slot : -1;
}

// What a struct around one thing holds (metal::array, metal::texture2d, metal::sampler), and the path to it.
static LLVMTypeRef unwrapped(LLVMTypeRef type, std::vector<unsigned> &path) {
    while (LLVMGetTypeKind(type) == kAbStructKind && LLVMCountStructElementTypes(type) == 1) {
        type = LLVMStructGetTypeAtIndex(type, 0);
        path.push_back(0);
    }
    return type;
}
// An array of textures or samplers becomes one hidden parameter, an array like the ones that functions take as arguments. (s140)
static bool handleArraySlot(LLVMValueRef kind, LLVMTypeRef element, ArgumentBufferSlot &slot) {
    std::vector<LLVMValueRef> f = metadataOperands(kind);
    if (f.size() < 2 || disabled("INTEL_IVB_ARGUMENT_BUFFER_ARRAYS")) return false;
    const bool isTexture = isString(f[1], "air.texture");
    const long id = fieldAfter(f, "air.location_index"), count = fieldAfter(f, "air.location_index", 2);
    LLVMTypeRef array = unwrapped(element, slot.path);
    if ((!isTexture && !isString(f[1], "air.sampler")) || LLVMGetTypeKind(array) != kAbArrayKind) return false;
    std::vector<unsigned> ignored;
    LLVMTypeRef handle = unwrapped(LLVMGetElementType(array), ignored);
    if (id < 0 || count < 1 || count != (long)LLVMGetArrayLength(array) || LLVMGetTypeKind(handle) != kAbPointerKind) return false;
    slot.kind = isTexture ? kSlotTexture : kSlotSampler;
    slot.id = (unsigned)id;
    slot.count = (unsigned)count;
    slot.kindNode = kind;
    slot.type = LLVMPointerType(LLVMArrayType(handle, slot.count), 0);
    return true;
}

// A struct element that is only padding: [n x i8].
static bool bytePadding(LLVMTypeRef type) {
    return LLVMGetTypeKind(type) == kAbArrayKind && LLVMGetTypeKind(LLVMGetElementType(type)) == kAbIntegerKind &&
           LLVMGetIntTypeWidth(LLVMGetElementType(type)) == 8;
}

// The pointer slots of one argument buffer: pointer members (path {e}) and metal::array members of pointers ({e, 0, j}),
// e being the member's element of the struct type. A struct with a reference member (WebKit's WebGPU writes
// `device array<T, 1> &x [[id(0)]]; uint length [[id(1)]];`) is a packed struct with explicit padding instead, whose
// members are matched to elements by byte offset (i82). False for a layout this pass doesn't follow.
static bool argumentBufferSlots(LLVMValueRef info, LLVMTypeRef structType, unsigned bufferIndex, std::vector<ArgumentBufferSlot> &out,
                                std::vector<ArgumentBufferSlot> &arrays, LLVMTargetDataRef td) {
    std::vector<StructInfoMember> members;
    if (!structInfoMembers(info, members) || LLVMGetTypeKind(structType) != kAbStructKind) return false;
    unsigned elements = LLVMCountStructElementTypes(structType);
    std::vector<unsigned> elementOf(members.size());
    if (elements == members.size()) {
        for (unsigned m = 0; m < members.size(); m++) elementOf[m] = m;
    } else {
        if (!td || elements < members.size() || disabled("INTEL_IVB_PADDED_ARGUMENT_BUFFER_FIX")) return false;
        unsigned m = 0;
        for (unsigned e = 0; e < elements; e++) {
            unsigned long long offset = LLVMOffsetOfElement(td, structType, e);
            if (m < members.size() && members[m].offset >= 0 && offset == (unsigned long long)members[m].offset) elementOf[m++] = e;
            else if (!bytePadding(LLVMStructGetTypeAtIndex(structType, e))) return false;  // an element no member describes
        }
        if (m != members.size()) return false;
    }
    for (unsigned m = 0; m < members.size(); m++) {
        unsigned e = elementOf[m];
        LLVMTypeRef element = LLVMStructGetTypeAtIndex(structType, e);
        long id = -1;
        if (members[m].kind && isBufferKind(members[m].kind, id)) {
            if (LLVMGetTypeKind(element) != kAbPointerKind) return false;
            out.push_back({kSlotBuffer, bufferIndex, (unsigned)id, 0, {e}, members[m].kind});
            out.back().type = element;
            continue;
        }
        std::vector<unsigned> inner;
        LLVMTypeRef pointer = nullptr;
        int handle = members[m].kind ? handleSlotKind(members[m].kind, element, id, inner, pointer) : -1;
        if (handle >= 0) {
            std::vector<unsigned> path = {e};
            path.insert(path.end(), inner.begin(), inner.end());
            out.push_back({(unsigned)handle, bufferIndex, (unsigned)id, 0, path, members[m].kind});
            out.back().type = pointer;
            continue;
        }
        ArgumentBufferSlot array = {0, bufferIndex, 0, 0, {e}, nullptr};
        if (members[m].kind && handleArraySlot(members[m].kind, element, array)) {
            (array.count > 1 ? arrays : out).push_back(array);  // reflection describes an array of one like a single member
            continue;
        }
        if (!members[m].nested) continue;
        std::vector<StructInfoMember> nested;
        if (!structInfoMembers(members[m].nested, nested) || nested.size() != 1 || !nested[0].kind || !isBufferKind(nested[0].kind, id))
            continue;  // a nested struct of something else
        if (LLVMGetTypeKind(element) != kAbStructKind || LLVMCountStructElementTypes(element) != 1) return false;
        LLVMTypeRef pointers = LLVMStructGetTypeAtIndex(element, 0);
        if (LLVMGetTypeKind(pointers) != kAbArrayKind || LLVMGetTypeKind(LLVMGetElementType(pointers)) != kAbPointerKind ||
            nested[0].count != (long)LLVMGetArrayLength(pointers))
            return false;
        // the __elems member's id counts from the array's own first id (!"air.indirect_argument", i32 3 for
        // array<constant B *, 3> b [[id(3)]]), which an argument buffer with two arrays needs
        long first = members[m].firstId > 0 ? members[m].firstId : 0;
        for (unsigned j = 0; j < LLVMGetArrayLength(pointers); j++) {
            out.push_back({kSlotBuffer, bufferIndex, (unsigned)(first + id) + j, 0, {e, 0, j}, nested[0].kind});
            out.back().type = LLVMGetElementType(pointers);
        }
    }
    return true;
}

enum { kOpIntToPtr = 40 };  // LLVMOpcode
// A load the rewrite can replace: of the pointer itself, or of a 64-bit integer through a bitcast.
static bool slotLoad(LLVMValueRef load, LLVMValueRef from) {
    if (!LLVMIsALoadInst(load) || LLVMGetOperand(load, 0) != from) return false;
    LLVMTypeRef t = LLVMTypeOf(load);
    return LLVMGetTypeKind(t) == kAbPointerKind || (LLVMGetTypeKind(t) == kAbIntegerKind && LLVMGetIntTypeWidth(t) == 64);
}

// The loads of an argument buffer's members: also at a run-time index, through several GEPs in a row, which inlined functions leave, and through a
// bitcast: WebKit's copies of a texture or sampler member (`texture2d<float> t = ab.t;`) load it as an i64, and its bind groups with dynamic offsets
// read the first member through a cast of the argument buffer itself.
struct MemberLoad {
    LLVMValueRef inst;
    std::vector<LLVMValueRef> way;  // the indices to what it loads, after the argument buffer's own; those left out at the end are 0
};
static bool isZero(LLVMValueRef value) { return LLVMIsAConstantInt(value) && LLVMConstIntGetZExtValue(value) == 0; }
static unsigned fieldAt(LLVMTypeRef type, unsigned long long bytes, LLVMTargetDataRef layout) {
    unsigned field = 0;
    while (field + 1 < LLVMCountStructElementTypes(type) && LLVMOffsetOfElement(layout, type, field + 1) <= bytes) field++;
    return field;
}
// Appends the indices to what is `bytes` into a value of this type
static void appendWayInto(LLVMTypeRef type, unsigned long long bytes, LLVMTargetDataRef layout, std::vector<LLVMValueRef> &way) {
    for (LLVMTypeRef i32 = LLVMInt32TypeInContext(LLVMGetTypeContext(type));;) {
        const int kind = LLVMGetTypeKind(type);
        unsigned index = 0;
        if (kind == kAbStructKind && LLVMCountStructElementTypes(type)) {
            index = fieldAt(type, bytes, layout);
            bytes -= LLVMOffsetOfElement(layout, type, index);
            type = LLVMStructGetTypeAtIndex(type, index);
        } else if (kind == kAbArrayKind) {
            type = LLVMGetElementType(type);
            const unsigned long long size = LLVMABISizeOfType(layout, type);
            index = size ? (unsigned)(bytes / size) : 0, bytes -= index * size;
        } else {
            return;
        }
        way.push_back(LLVMConstInt(i32, index, 0));
    }
}
// The loads through `cast`, which counts from what `way` leads to in elements of another type: 64-bit words, for a texture beside one copied as a number
static void findLoadsThroughCast(LLVMValueRef cast, unsigned long long bytes, LLVMTypeRef type, LLVMTargetDataRef layout, const std::vector<LLVMValueRef> &way,
                                 std::vector<MemberLoad> &out) {
    for (LLVMUseRef u = LLVMGetFirstUse(cast); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (slotLoad(user, cast)) {
            std::vector<LLVMValueRef> longer = way;
            if (bytes) appendWayInto(type, bytes, layout, longer);
            out.push_back({user, longer});
        } else if (LLVMIsABitCastInst(user)) {
            findLoadsThroughCast(user, bytes, type, layout, way, out);
        } else if (layout && LLVMIsAGetElementPtrInst(user) && LLVMGetOperand(user, 0) == cast && LLVMGetNumOperands(user) == 2 && LLVMIsAConstantInt(LLVMGetOperand(user, 1))) {
            const unsigned long long size = LLVMABISizeOfType(layout, LLVMGetElementType(LLVMTypeOf(cast)));
            findLoadsThroughCast(user, bytes + LLVMConstIntGetZExtValue(LLVMGetOperand(user, 1)) * size, type, layout, way, out);
        }
    }
}
static void findMemberLoads(LLVMValueRef pointer, const std::vector<LLVMValueRef> &way, LLVMTargetDataRef layout, std::vector<MemberLoad> &out) {
    for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (slotLoad(user, pointer)) out.push_back({user, way});
        if (LLVMIsABitCastInst(user)) findLoadsThroughCast(user, 0, LLVMGetElementType(LLVMTypeOf(pointer)), layout, way, out);
        if (!LLVMIsAGetElementPtrInst(user) || LLVMGetOperand(user, 0) != pointer) continue;
        std::vector<LLVMValueRef> longer = way;
        LLVMValueRef first = LLVMGetOperand(user, 1);
        if (!isZero(first)) {  // a step from the element that `way` ends at; from the argument buffer's own start, another argument buffer
            if (way.empty() || !isZero(way.back())) continue;
            longer.back() = first;
        }
        for (int i = 2; i < LLVMGetNumOperands(user); i++) longer.push_back(LLVMGetOperand(user, i));
        findMemberLoads(user, longer, layout, out);
    }
}
// Whether `way` leads to what is at `path`. With `index`, `path` leads to an array, and *index is the place in it, null for the first one.
static bool leadsTo(const std::vector<LLVMValueRef> &way, const std::vector<unsigned> &path, LLVMValueRef *index = nullptr) {
    for (size_t i = 0; i < std::max(path.size(), way.size()); i++) {
        if (index && i == path.size()) continue;
        const unsigned long long wanted = i < path.size() ? path[i] : 0;
        if (i < way.size() ? !LLVMIsAConstantInt(way[i]) || LLVMConstIntGetZExtValue(way[i]) != wanted : wanted != 0) return false;
    }
    if (index) *index = path.size() < way.size() ? way[path.size()] : nullptr;
    return true;
}

// ---- program-scope constants in vertex and fragment functions on Ivy Bridge -----------------------------------------
// The 11.7.10 plugin puts a vertex or fragment function's program-scope constants in an inline constant buffer that its
// driver doesn't bind, so their loads read the app's buffer 0, or 0 (i73; compute kernels are right). Loads at a
// constant address read the initializer instead, and loads of a small array at a run-time index a select over its
// elements.
// Element `index` of a constant aggregate, or null.
static LLVMValueRef constantElement(LLVMValueRef c, unsigned index) {
    LLVMTypeRef type = LLVMTypeOf(c);
    int kind = LLVMGetTypeKind(type);
    if (kind == kAbArrayKind && index >= LLVMGetArrayLength(type)) return nullptr;
    if (kind == kAbStructKind && index >= LLVMCountStructElementTypes(type)) return nullptr;
    if (kind != kAbArrayKind && kind != kAbStructKind) return nullptr;
    if (LLVMIsAConstantAggregateZero(c))
        return LLVMConstNull(kind == kAbArrayKind ? LLVMGetElementType(type) : LLVMStructGetTypeAtIndex(type, index));
    if (LLVMIsAConstantDataSequential(c)) return LLVMGetElementAsConstant(c, index);
    if (LLVMIsAConstantArray(c) || LLVMIsAConstantStruct(c)) return LLVMGetOperand(c, index);
    return nullptr;
}
static bool scalarOrVector(LLVMTypeRef type) {
    int kind = LLVMGetTypeKind(type);
    return kind == 1 || kind == 2 || kind == 3 || kind == 8 || kind == 13;  // half, float, double, integer, vector
}

static unsigned ivbInlineConstants(LLVMModuleRef module) {
    if (disabled("INTEL_IVB_INLINE_CONSTANT_FIX")) return 0;
    if (!LLVMGetNamedMetadataNumOperands(module, "air.vertex") && !LLVMGetNamedMetadataNumOperands(module, "air.fragment")) return 0;
    enum { kGEP = 29 };  // LLVMOpcode
    unsigned replaced = 0;
    LLVMBuilderRef builder = nullptr;
    for (LLVMValueRef global = LLVMGetFirstGlobal(module); global; global = LLVMGetNextGlobal(global)) {
        LLVMValueRef init = LLVMGetInitializer(global);
        if (!init || LLVMIsDeclaration(global) || LLVMGetPointerAddressSpace(LLVMTypeOf(global)) != 2) continue;
        std::vector<LLVMValueRef> users;
        for (LLVMUseRef u = LLVMGetFirstUse(global); u; u = LLVMGetNextUse(u)) users.push_back(LLVMGetUser(u));
        for (LLVMValueRef user : users) {
            // the element a constant path leads to, from the variable itself (path empty) or a constant GEP of it
            std::vector<LLVMValueRef> loads, path;
            LLVMValueRef dynamic = nullptr;  // a run-time last index
            if (LLVMIsALoadInst(user)) {
                loads.push_back(user);
            } else if ((LLVMIsAConstantExpr(user) && LLVMGetConstOpcode(user) == kGEP) || LLVMIsAGetElementPtrInst(user)) {
                int n = LLVMGetNumOperands(user);
                if (n < 3 || LLVMGetOperand(user, 0) != global || !LLVMIsAConstantInt(LLVMGetOperand(user, 1)) ||
                    LLVMConstIntGetZExtValue(LLVMGetOperand(user, 1)) != 0)
                    continue;
                bool ok = true;
                for (int i = 2; i < n; i++) {
                    LLVMValueRef index = LLVMGetOperand(user, i);
                    if (LLVMIsAConstantInt(index)) path.push_back(index);
                    else if (i == n - 1 && LLVMIsAGetElementPtrInst(user)) dynamic = index;
                    else ok = false;
                }
                if (!ok) continue;
                for (LLVMUseRef u = LLVMGetFirstUse(user); u; u = LLVMGetNextUse(u))
                    if (LLVMIsALoadInst(LLVMGetUser(u)) && LLVMGetOperand(LLVMGetUser(u), 0) == user) loads.push_back(LLVMGetUser(u));
            }
            if (loads.empty()) continue;
            LLVMValueRef value = init;
            for (LLVMValueRef index : path)
                if (value) value = constantElement(value, (unsigned)LLVMConstIntGetZExtValue(index));
            if (!value) continue;
            std::vector<LLVMValueRef> elements;  // for a run-time index: the array's elements
            if (dynamic) {
                LLVMTypeRef type = LLVMTypeOf(value);
                if (LLVMGetTypeKind(type) != kAbArrayKind || LLVMGetArrayLength(type) > 64 || !LLVMGetArrayLength(type) ||
                    !scalarOrVector(LLVMGetElementType(type)))
                    continue;
                for (unsigned k = 0; k < LLVMGetArrayLength(type); k++) elements.push_back(constantElement(value, k));
                if (std::find(elements.begin(), elements.end(), nullptr) != elements.end()) continue;
            } else if (!scalarOrVector(LLVMTypeOf(value)))
                continue;
            for (LLVMValueRef load : loads) {
                LLVMValueRef result = value;
                if (dynamic) {
                    if (!builder) builder = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
                    LLVMPositionBuilderBefore(builder, load);
                    result = elements.back();
                    for (size_t k = elements.size() - 1; k-- > 0;) {
                        LLVMValueRef is = LLVMBuildICmp(builder, 32 /* LLVMIntEQ */, dynamic, LLVMConstInt(LLVMTypeOf(dynamic), k, 0), "");
                        result = LLVMBuildSelect(builder, is, elements[k], result, "");
                    }
                }
                if (LLVMTypeOf(result) != LLVMTypeOf(load)) continue;
                LLVMReplaceAllUsesWith(load, result);
                LLVMInstructionEraseFromParent(load);
                replaced++;
            }
            if (LLVMIsAGetElementPtrInst(user) && !LLVMGetFirstUse(user)) LLVMInstructionEraseFromParent(user);
        }
    }
    if (builder) LLVMDisposeBuilder(builder);
    return replaced;
}

// ANGLE's entry functions hand the argument buffer to the translated main (an internal function), so the pointer loads
// are in a callee when the module gets here: every function such an entry calls, transitively, is inlined first
// (alwaysinline and LLVM's always-inliner), which the back end would have done anyway.
static bool passesArgumentBufferToCall(LLVMValueRef function, LLVMValueRef inputs) {
    for (LLVMValueRef description : metadataOperands(inputs)) {
        std::vector<LLVMValueRef> fields = metadataOperands(description);
        long param = fields.size() > 1 && isString(fields[1], "air.indirect_buffer") ? metadataInt(fields[0]) : -1;
        if (param < 0 || (unsigned)param >= LLVMCountParams(function)) continue;
        for (LLVMUseRef use = LLVMGetFirstUse(LLVMGetParam(function, (unsigned)param)); use; use = LLVMGetNextUse(use))
            if (LLVMIsACallInst(LLVMGetUser(use))) return true;
    }
    return false;
}
// Inlines everything that the functions in `work` call, and what that calls; the number of functions inlined.
static size_t inlineCallees(LLVMModuleRef module, std::vector<LLVMValueRef> work) {
    LLVMContextRef context = LLVMGetModuleContext(module);
    std::set<LLVMValueRef> marked;
    unsigned alwaysInline = LLVMGetEnumAttributeKindForName("alwaysinline", 12);
    unsigned noInline = LLVMGetEnumAttributeKindForName("noinline", 8);
    while (!work.empty()) {
        LLVMValueRef f = work.back();
        work.pop_back();
        for (LLVMBasicBlockRef block = LLVMGetFirstBasicBlock(f); block; block = LLVMGetNextBasicBlock(block))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(block); inst; inst = LLVMGetNextInstruction(inst)) {
                LLVMValueRef callee = LLVMIsACallInst(inst) ? LLVMGetCalledValue(inst) : nullptr;
                if (!callee || !LLVMIsAFunction(callee) || LLVMIsDeclaration(callee) || marked.count(callee)) continue;
                marked.insert(callee);
                if (noInline) LLVMRemoveEnumAttributeAtIndex(callee, ~0u, noInline);
                LLVMAddAttributeAtIndex(callee, ~0u, LLVMCreateEnumAttribute(context, alwaysInline, 0));
                work.push_back(callee);
            }
    }
    if (marked.empty() || !alwaysInline) return 0;
    LLVMPassManagerRef passes = LLVMCreatePassManager();
    LLVMAddAlwaysInlinerPass(passes);
    LLVMRunPassManager(passes, module);
    LLVMDisposePassManager(passes);
    return marked.size();
}
static bool inlineArgumentBufferCallees(LLVMModuleRef module) {
    std::vector<LLVMValueRef> callers;
    forEachEntryPoint(module, [&](const EntryPoint &entry) {
        LLVMValueRef function = entry.function();
        if (entry.operands.size() < 3 || !function || !LLVMIsAFunction(function) || LLVMIsDeclaration(function)) return;
        if (passesArgumentBufferToCall(function, entry.operands[2])) callers.push_back(function);
    });
    size_t inlined = inlineCallees(module, callers);
    if (inlined && logging()) fprintf(stderr, "[inteltex] %zu function(s) an argument buffer is passed to inlined\n", inlined);
    return inlined != 0;
}

// A function with more parameters after its own. The name, the attributes and the body move there; the old function is left empty.
static LLVMValueRef withMoreParameters(LLVMModuleRef module, LLVMValueRef function, const std::vector<LLVMTypeRef> &more) {
    LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(function));
    const unsigned own = LLVMCountParamTypes(type);
    std::vector<LLVMTypeRef> types(own);
    LLVMGetParamTypes(type, types.data());
    types.insert(types.end(), more.begin(), more.end());
    const std::string name = LLVMGetValueName(function);
    LLVMSetValueName(function, (name + ".before").c_str());
    LLVMValueRef longer = LLVMAddFunction(module, name.c_str(),
        LLVMFunctionType(LLVMGetReturnType(type), types.data(), (unsigned)types.size(), LLVMIsFunctionVarArg(type)));
    LLVMSetLinkage(longer, LLVMGetLinkage(function));
    functionCopyAttributesFrom(longer, function);  // the attribute set by position: the old parameters keep theirs
    for (unsigned p = 0; p < own; p++) {
        LLVMSetValueName(LLVMGetParam(longer, p), LLVMGetValueName(LLVMGetParam(function, p)));
        LLVMReplaceAllUsesWith(LLVMGetParam(function, p), LLVMGetParam(longer, p));
    }
    while (LLVMBasicBlockRef block = LLVMGetFirstBasicBlock(function)) {
        LLVMRemoveBasicBlockFromParent(block);
        basicBlockInsertInto(block, longer, nullptr);
    }
    return longer;
}

// Everything that uses the pointer or handle that `load` read uses `value` instead. The builder stands before the load.
static void replaceMemberLoad(LLVMBuilderRef builder, LLVMValueRef load, LLVMValueRef value) {
    LLVMTypeRef loaded = LLVMTypeOf(load);
    if (loaded == LLVMTypeOf(value)) {
        LLVMReplaceAllUsesWith(load, value);
    } else if (LLVMGetTypeKind(loaded) == kAbIntegerKind) {  // an i64 copy: its inttoptr to the handle type is the value
        std::vector<LLVMValueRef> handles;
        for (LLVMUseRef w = LLVMGetFirstUse(load); w; w = LLVMGetNextUse(w))
            if (LLVMGetInstructionOpcode(LLVMGetUser(w)) == kOpIntToPtr && LLVMTypeOf(LLVMGetUser(w)) == LLVMTypeOf(value))
                handles.push_back(LLVMGetUser(w));
        for (LLVMValueRef h : handles) {
            LLVMReplaceAllUsesWith(h, value);
            LLVMInstructionEraseFromParent(h);
        }
        if (LLVMGetFirstUse(load)) LLVMReplaceAllUsesWith(load, LLVMBuildPtrToInt(builder, value, loaded, ""));
    } else {
        LLVMReplaceAllUsesWith(load, LLVMBuildBitCast(builder, value, loaded, ""));
    }
    LLVMInstructionEraseFromParent(load);
}

// One that a function is given, or that a member of another points to. (s141)
struct ArgumentBuffer {
    unsigned index;  // the buffer index it is bound at
    LLVMValueRef info;  // its struct_type_info
    LLVMTypeRef type;  // a pointer to its struct
    LLVMValueRef param;  // null if the function never reads the pointer to it
};
static LLVMValueRef structInfoOf(const std::vector<LLVMValueRef> &description) {
    for (size_t k = 0; k + 1 < description.size(); k++)
        if (isString(description[k], "air.struct_type_info")) return description[k + 1];
    return nullptr;
}

// Hidden indices are counted down per kind, in order of argument buffer index and id, as IvyBridgeArgumentBindings.m does too.
struct HiddenIndices {
    std::set<unsigned> used[kSlotKinds];  // by the function's own arguments
    int next[kSlotKinds] = {30, 30, 15}, lowest[kSlotKinds] = {0, 0, 0};
    bool place(std::vector<ArgumentBufferSlot> &slots) {  // false if they don't all fit
        for (ArgumentBufferSlot &s : slots) {
            int &n = next[s.kind];
            while (n >= lowest[s.kind] && used[s.kind].count((unsigned)n)) n--;
            if (n < lowest[s.kind]) return false;
            s.hidden = (unsigned)n--;
        }
        return true;
    }
    bool placeArray(ArgumentBufferSlot &array) {  // at the highest free indices in a row
        int n = next[array.kind], free = 0;
        for (; n >= 0 && free < (int)array.count; n--) free = used[array.kind].count((unsigned)n) ? 0 : free + 1;
        if (free < (int)array.count) return false;
        array.hidden = (unsigned)(n + 1);
        next[array.kind] = n;
        return true;
    }
};

// The function's argument buffers, and the indices that its arguments use. False if one can't be read.
static bool readArguments(LLVMValueRef function, const std::vector<LLVMValueRef> &args, std::vector<ArgumentBuffer> &buffers, HiddenIndices &indices) {
    for (LLVMValueRef arg : args) {
        std::vector<LLVMValueRef> f = metadataOperands(arg);
        if (f.size() < 2) continue;
        const int kind = isArgumentBuffer(f) || isString(f[1], "air.buffer") ? kSlotBuffer : isString(f[1], "air.texture") ? kSlotTexture
                         : isString(f[1], "air.sampler") ? kSlotSampler : -1;
        if (kind < 0) continue;
        const long index = fieldAfter(f, "air.location_index"), count = fieldAfter(f, "air.location_index", 2), param = metadataInt(f[0]);
        if (index < 0 || param < 0 || (unsigned)param >= LLVMCountParams(function)) return false;
        for (long k = 0; k < std::max(count, 1l); k++) indices.used[kind].insert((unsigned)(index + k));
        if (!isArgumentBuffer(f)) continue;
        LLVMValueRef info = structInfoOf(f), value = LLVMGetParam(function, (unsigned)param);
        if (!info) return false;
        buffers.push_back({(unsigned)index, info, LLVMTypeOf(value), value});
    }
    return true;
}

// What a load of a member gets instead: a hidden parameter, an element of one that is an array, or one of the hidden buffers of an array of pointers
struct HiddenLoad {
    LLVMValueRef load, index;  // index: the place in an array, null for the first one
    std::vector<ArgumentBufferSlot *> slots;
};
static bool isInPointerArray(const ArgumentBufferSlot &slot) { return slot.kind == kSlotBuffer && slot.path.size() == 3; }  // {member, 0, place}
static std::vector<ArgumentBufferSlot *> elementsOfPointerArray(const ArgumentBufferSlot &one, std::vector<ArgumentBufferSlot> &slots) {
    std::vector<ArgumentBufferSlot *> elements;
    for (ArgumentBufferSlot &s : slots)
        if (s.bufferIndex == one.bufferIndex && isInPointerArray(s) && s.path[0] == one.path[0]) elements.push_back(&s);  // in order of their ids
    return elements;
}
// The place in an array of pointers that `way` leads to, if a variable picks it
static LLVMValueRef pickedPlace(const std::vector<LLVMValueRef> &way, const ArgumentBufferSlot &slot) {
    LLVMValueRef place = nullptr;
    return isInPointerArray(slot) && leadsTo(way, {slot.path[0], slot.path[1]}, &place) && place && !LLVMIsAConstantInt(place) ? place : nullptr;
}
static std::vector<HiddenLoad> hiddenLoads(const std::vector<ArgumentBuffer> &buffers, std::vector<ArgumentBufferSlot> &slots, const std::vector<ArgumentBufferSlot *> &arrays,
                                           LLVMTargetDataRef layout) {
    std::vector<HiddenLoad> hidden;
    for (const ArgumentBuffer &b : buffers) {
        std::vector<MemberLoad> loads;
        if (b.param) findMemberLoads(b.param, {}, layout, loads);
        for (const MemberLoad &l : loads) {
            HiddenLoad found = {l.inst, nullptr, {}};
            for (ArgumentBufferSlot &s : slots) {
                if (s.bufferIndex != b.index || !found.slots.empty()) continue;
                if (leadsTo(l.way, s.path, s.count ? &found.index : nullptr)) found.slots = {&s};
                else if (LLVMValueRef place = pickedPlace(l.way, s)) found.index = place, found.slots = elementsOfPointerArray(s, slots);
            }
            for (ArgumentBufferSlot *array : arrays)
                if (array->bufferIndex == b.index && found.slots.empty() && leadsTo(l.way, array->path, &found.index)) found.slots = {array};
            if (!found.slots.empty()) hidden.push_back(found);
        }
    }
    return hidden;
}
static LLVMValueRef hiddenValue(LLVMBuilderRef builder, LLVMTypeRef i32, const HiddenLoad &l) {
    enum { kIntEQ = 32 };
    LLVMValueRef value = l.slots.back()->param;
    if (l.slots[0]->count) {
        LLVMValueRef first = LLVMConstInt(i32, 0, 0), place[] = {first, l.index ? l.index : first};
        return LLVMBuildLoad(builder, LLVMBuildInBoundsGEP(builder, value, place, 2, ""), "");
    }
    for (size_t k = l.slots.size() - 1; k-- > 0;)  // splitBufferChoices then does what is done with it on each buffer
        value = LLVMBuildSelect(builder, LLVMBuildICmp(builder, kIntEQ, l.index, LLVMConstInt(LLVMTypeOf(l.index), k, 0), ""), l.slots[k]->param, value, "");
    return value;
}

// What describes a hidden parameter in the function's list of arguments: the member's own description, at its place
static LLVMValueRef describeHidden(LLVMContextRef context, const ArgumentBufferSlot &slot, unsigned param, const std::string &name) {
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    std::vector<LLVMValueRef> f = metadataOperands(slot.kindNode);
    f[0] = LLVMConstInt(i32, param, 0);
    for (size_t k = 0; k + 1 < f.size(); k++) {
        if (isString(f[k], "air.location_index") && k + 2 < f.size()) {
            f[k + 1] = LLVMConstInt(i32, slot.hidden, 0);
            f[k + 2] = LLVMConstInt(i32, std::max(slot.count, 1u), 0);
        }
        if (isString(f[k], "air.arg_name")) f[k + 1] = LLVMMDStringInContext(context, name.c_str(), (unsigned)name.size());
    }
    return LLVMMDNodeInContext(context, f.data(), (unsigned)f.size());
}

// Makes hidden parameters of what the argument buffers' members refer to. Leaves in `buffers` the argument buffers among that, for the next round.
// False if nothing changed.
static bool hideMembers(LLVMModuleRef module, LLVMValueRef node, std::vector<ArgumentBuffer> &buffers, HiddenIndices &indices, LLVMTargetDataRef layout) {
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    const std::vector<LLVMValueRef> parts = metadataOperands(node);
    LLVMValueRef function = parts[0];
    const unsigned params = LLVMCountParams(function);
    const std::string name = LLVMGetValueName(function);
    std::vector<ArgumentBufferSlot> slots, arrays;
    for (const ArgumentBuffer &b : buffers)
        if (LLVMGetTypeKind(b.type) != kAbPointerKind || !argumentBufferSlots(b.info, LLVMGetElementType(b.type), b.index, slots, arrays, layout)) return false;
    const auto isBefore = [](const ArgumentBufferSlot &a, const ArgumentBufferSlot &b) {
        return a.bufferIndex != b.bufferIndex ? a.bufferIndex < b.bufferIndex : a.id < b.id;
    };
    std::sort(slots.begin(), slots.end(), isBefore);
    std::sort(arrays.begin(), arrays.end(), isBefore);
    if (!indices.place(slots)) {
        if (logging()) fprintf(stderr, "[inteltex] %s: %zu argument-buffer pointers/handles, not enough free indices\n", name.c_str(), slots.size());
        return false;
    }
    std::vector<ArgumentBufferSlot *> placed;  // an array that doesn't fit is left as it was
    for (ArgumentBufferSlot &array : arrays)
        if (indices.placeArray(array)) placed.push_back(&array);
    const std::vector<HiddenLoad> loads = hiddenLoads(buffers, slots, placed, layout);
    if (loads.empty()) return false;
    std::vector<ArgumentBufferSlot *> hidden;  // slots that get a parameter, in parameter order
    for (const HiddenLoad &l : loads)
        for (ArgumentBufferSlot *slot : l.slots)
            if (std::find(hidden.begin(), hidden.end(), slot) == hidden.end()) hidden.push_back(slot);
    // the new function: the old parameters, then one per loaded slot; the body moves over
    std::vector<LLVMTypeRef> hiddenTypes;
    for (const ArgumentBufferSlot *s : hidden) hiddenTypes.push_back(s->type);
    LLVMValueRef rewritten = withMoreParameters(module, function, hiddenTypes);
    std::vector<LLVMValueRef> args = metadataOperands(parts[2]);
    for (unsigned h = 0; h < hidden.size(); h++) {
        ArgumentBufferSlot *s = hidden[h];
        const unsigned param = params + h;
        const std::string hiddenName = "__ivbab_" + std::to_string(s->bufferIndex) + "_" + std::to_string(s->id);
        s->param = LLVMGetParam(rewritten, param);
        LLVMSetValueName(s->param, hiddenName.c_str());
        if (s->count)
            for (const char *attribute : {"byval", "nocapture", "readonly"})
                LLVMAddAttributeAtIndex(rewritten, param + 1,
                                        LLVMCreateEnumAttribute(context, LLVMGetEnumAttributeKindForName(attribute, strlen(attribute)), 0));
        args.push_back(describeHidden(context, *s, param, hiddenName));
    }
    LLVMBuilderRef builder = LLVMCreateBuilderInContext(context);
    for (const HiddenLoad &l : loads) {
        LLVMValueRef address = LLVMGetOperand(l.load, 0);
        LLVMPositionBuilderBefore(builder, l.load);
        replaceMemberLoad(builder, l.load, hiddenValue(builder, i32, l));
        while ((LLVMIsAGetElementPtrInst(address) || LLVMIsABitCastInst(address)) && !LLVMGetFirstUse(address)) {
            LLVMValueRef from = LLVMGetOperand(address, 0);
            LLVMInstructionEraseFromParent(address);
            address = from;
        }
    }
    LLVMDisposeBuilder(builder);
    void *entry = metadataOf(node), *argList = metadataOf(LLVMMDNodeInContext(context, args.data(), (unsigned)args.size()));
    if (entry && argList) {
        mdNodeReplaceOperand(entry, 0, valueAsMetadataGet(rewritten));
        mdNodeReplaceOperand(entry, 2, argList);
    }
    if (!LLVMGetFirstUse(function)) LLVMDeleteFunction(function);
    if (logging()) {
        fprintf(stderr, "[inteltex] %s: %zu argument-buffer pointer/handle load(s) read hidden argument(s)", name.c_str(), loads.size());
        for (const ArgumentBufferSlot *s : hidden) fprintf(stderr, s->count ? " %u.%u->%c%u x %u" : " %u.%u->%c%u", s->bufferIndex, s->id, "bts"[s->kind], s->hidden, s->count);
        fprintf(stderr, "\n");
    }
    buffers.clear();
    for (const ArgumentBufferSlot &s : slots) {
        const std::vector<LLVMValueRef> description = metadataOperands(s.kindNode);
        LLVMValueRef info = isArgumentBuffer(description) ? structInfoOf(description) : nullptr;
        if (info) buffers.push_back({s.hidden, info, s.type, s.param});
    }
    return true;
}

// `c ? g.a : g.b`, or an if and else, is a choice between the members' addresses, and what is loaded there can't be a hidden parameter (i153). Each member is
// loaded instead, and the choice made between what they hold: constant memory may be read in advance.
namespace choices {
static bool isChoice(LLVMValueRef v);
static bool isStep(LLVMValueRef v);
static bool pointsNowhere(LLVMValueRef v);
template <typename Visit>
static void eachSource(LLVMValueRef v, Visit visit);
}  // namespace choices
// After a branch a variable may pick from what was chosen in it, as in `s = &g.a; if (c) s = &g.b; s->list[i]`, and a loop may choose anew each time. The variable's number
// isn't known in the branch, so all are loaded after it, and the one that the branch has numbered is taken. That takes starts and steps that are known there.
class NumberedWays {
public:
    enum { kMost = 16 };
    struct Way { LLVMValueRef start; std::vector<LLVMValueRef> steps; };  // the last step first
    std::vector<Way> ways;

    bool find(LLVMValueRef address, const std::vector<LLVMValueRef> &steps) { return findFrom(address, steps, false); }
    LLVMValueRef numberOf(LLVMBuilderRef b, LLVMValueRef address) { return numberFrom(b, address, stepsAt.at(address)); }  // of the way that `address` took
    static bool isConstantStep(LLVMValueRef step) {
        for (int i = 1, n = LLVMIsAGetElementPtrInst(step) ? LLVMGetNumOperands(step) : 0; i < n; i++)
            if (!LLVMIsAConstant(LLVMGetOperand(step, i))) return false;
        return true;
    }

private:
    std::map<LLVMValueRef, std::vector<LLVMValueRef>> stepsAt;  // after each choice
    std::map<LLVMValueRef, LLVMValueRef> numbers;  // of choices

    static LLVMValueRef walk(LLVMValueRef address, std::vector<LLVMValueRef> &steps) {
        for (; choices::isStep(address); address = LLVMGetOperand(address, 0)) steps.push_back(address);
        return address;
    }
    size_t indexOf(LLVMValueRef start, const std::vector<LLVMValueRef> &steps) const {
        return std::find_if(ways.begin(), ways.end(), [&](const Way &way) { return way.start == start && way.steps == steps; }) - ways.begin();
    }
    bool findFrom(LLVMValueRef address, std::vector<LLVMValueRef> steps, bool isBeforeBranch) {
        const size_t known = steps.size();
        address = walk(address, steps);
        if (isBeforeBranch && !std::all_of(steps.begin() + known, steps.end(), isConstantStep)) return false;
        if (!choices::isChoice(address)) {
            if (indexOf(address, steps) == ways.size()) ways.push_back({address, steps});
            return LLVMIsAArgument(address) && ways.size() <= kMost;
        }
        const auto [seen, isNew] = stepsAt.emplace(address, steps);
        if (!isNew) return seen->second == steps;  // a loop that takes further steps has no end of ways
        bool isFound = true;
        choices::eachSource(address, [&](LLVMValueRef source) { isFound = isFound && findFrom(source, steps, isBeforeBranch || LLVMIsAPHINode(address)); });
        return isFound;
    }
    LLVMValueRef numberFrom(LLVMBuilderRef b, LLVMValueRef address, std::vector<LLVMValueRef> steps) {
        LLVMTypeRef i32 = LLVMInt32TypeInContext(LLVMGetTypeContext(LLVMTypeOf(address)));
        address = walk(address, steps);
        if (!choices::isChoice(address)) return LLVMConstInt(i32, indexOf(address, steps), 0);
        if (const auto known = numbers.find(address); known != numbers.end()) return known->second;
        if (LLVMIsASelectInst(address)) {
            LLVMValueRef first = numberFrom(b, LLVMGetOperand(address, 1), steps), second = numberFrom(b, LLVMGetOperand(address, 2), steps);
            LLVMPositionBuilderBefore(b, address);
            return numbers[address] = LLVMBuildSelect(b, LLVMGetOperand(address, 0), first, second, "");
        }
        LLVMPositionBuilderBefore(b, address);
        LLVMValueRef phi = numbers[address] = LLVMBuildPhi(b, i32, "");  // known before its sources: a loop comes back to it
        for (unsigned i = 0, n = LLVMCountIncoming(address); i < n; i++) {
            LLVMBasicBlockRef from = LLVMGetIncomingBlock(address, i);
            LLVMValueRef number = numberFrom(b, LLVMGetIncomingValue(address, i), steps);
            LLVMAddIncoming(phi, &number, &from, 1);
        }
        return phi;
    }
};
class ChosenMember {
public:
    ChosenMember(LLVMBuilderRef builder, LLVMValueRef load) : b(builder), load(load) {}
    bool isKnown() const {  // and chosen at all
        unsigned found = 0;
        return isKnownAt(LLVMGetOperand(load, 0), true, 0, found) && found > 1;
    }
    void replace() {
        LLVMReplaceAllUsesWith(load, valueAt(LLVMGetOperand(load, 0), {}, load));
        LLVMInstructionEraseFromParent(load);
    }

private:
    enum { kMostMembers = NumberedWays::kMost, kDeepest = 32, kIntEQ = 32 };
    LLVMBuilderRef b;
    LLVMValueRef load;

    static bool isInLoop(LLVMValueRef phi) {
        std::vector<LLVMValueRef> open = {phi};
        std::set<LLVMValueRef> seen;
        while (!open.empty()) {
            LLVMValueRef v = open.back();
            open.pop_back();
            if (!choices::isChoice(v) && !choices::isStep(v)) continue;
            bool isBack = false;
            choices::eachSource(v, [&](LLVMValueRef source) {
                isBack |= source == phi;
                if (seen.insert(source).second) open.push_back(source);
            });
            if (isBack) return true;
        }
        return false;
    }
    static bool isKnownAt(LLVMValueRef address, bool isFixed, unsigned depth, unsigned &found) {  // isFixed: a block before it can take the same steps
        if (depth > kDeepest) return false;  // a loop's
        if (choices::isStep(address)) {
            const bool isLast = !leadsToChoice(address);
            return isLast ? ++found <= kMostMembers : isKnownAt(LLVMGetOperand(address, 0), isFixed && NumberedWays::isConstantStep(address), depth + 1, found);
        }
        if (LLVMIsASelectInst(address)) return isKnownAt(LLVMGetOperand(address, 1), isFixed, depth + 1, found) && isKnownAt(LLVMGetOperand(address, 2), isFixed, depth + 1, found);
        if (!LLVMIsAPHINode(address)) return ++found <= kMostMembers;
        if (!isFixed || isInLoop(address)) {  // unless it can be numbered, it is loaded there as it is, for the round after its argument buffers got hidden
            NumberedWays numbered;
            found += numbered.find(address, {}) ? (unsigned)numbered.ways.size() : 1;
            return found <= kMostMembers;
        }
        for (unsigned i = 0, n = LLVMCountIncoming(address); i < n; i++)
            if (!isKnownAt(LLVMGetIncomingValue(address, i), isFixed, depth + 1, found)) return false;
        return true;
    }
    static bool leadsToChoice(LLVMValueRef address) {
        while (choices::isStep(address)) address = LLVMGetOperand(address, 0);
        return choices::isChoice(address);
    }
    // What the load finds at `address` after `steps`, the last one first
    LLVMValueRef valueAt(LLVMValueRef address, std::vector<LLVMValueRef> steps, LLVMValueRef before) {
        while (choices::isStep(address) && leadsToChoice(address)) steps.push_back(address), address = LLVMGetOperand(address, 0);
        if (LLVMIsASelectInst(address)) {
            LLVMValueRef first = valueAt(LLVMGetOperand(address, 1), steps, before), second = valueAt(LLVMGetOperand(address, 2), steps, before);
            LLVMPositionBuilderBefore(b, before);
            return LLVMBuildSelect(b, LLVMGetOperand(address, 0), first, second, "");
        }
        if (LLVMIsAPHINode(address) && (!std::all_of(steps.begin(), steps.end(), NumberedWays::isConstantStep) || isInLoop(address))) {
            NumberedWays numbered;
            return numbered.find(address, steps) ? valueByNumber(address, numbered, before) : loadAfter(steps, address, before);
        }
        if (LLVMIsAPHINode(address)) {
            LLVMPositionBuilderBefore(b, address);
            LLVMValueRef phi = LLVMBuildPhi(b, LLVMTypeOf(load), "");
            std::map<LLVMBasicBlockRef, LLVMValueRef> valueFrom;  // a switch comes from one block several times, always with the same value
            for (unsigned i = 0, n = LLVMCountIncoming(address); i < n; i++) {
                LLVMBasicBlockRef from = LLVMGetIncomingBlock(address, i);
                if (!valueFrom.count(from)) valueFrom[from] = valueAt(LLVMGetIncomingValue(address, i), steps, LLVMGetBasicBlockTerminator(from));
                LLVMAddIncoming(phi, &valueFrom[from], &from, 1);
            }
            return phi;
        }
        return choices::pointsNowhere(address) ? LLVMGetUndef(LLVMTypeOf(load)) : loadAfter(steps, address, before);
    }
    LLVMValueRef valueByNumber(LLVMValueRef address, NumberedWays &numbered, LLVMValueRef before) {
        LLVMValueRef number = numbered.numberOf(b, address), value = nullptr;
        for (unsigned k = 0; k < numbered.ways.size(); k++) {
            LLVMValueRef one = loadAfter(numbered.ways[k].steps, numbered.ways[k].start, before);
            value = value ? LLVMBuildSelect(b, LLVMBuildICmp(b, kIntEQ, number, LLVMConstInt(LLVMTypeOf(number), k, 0), ""), one, value, "") : one;
        }
        return value;
    }
    LLVMValueRef loadAfter(const std::vector<LLVMValueRef> &steps, LLVMValueRef address, LLVMValueRef before) {
        for (size_t k = steps.size(); k-- > 0;) address = copyOf(steps[k], address, before);
        return copyOf(load, address, before);
    }
    LLVMValueRef copyOf(LLVMValueRef inst, LLVMValueRef from, LLVMValueRef before) {
        LLVMValueRef copy = LLVMInstructionClone(inst);
        LLVMSetOperand(copy, 0, from);
        LLVMPositionBuilderBefore(b, before);
        LLVMInsertIntoBuilder(b, copy);
        return copy;
    }
};
// Whether `address` is in one of `buffers`, or in an argument buffer that a member of theirs points to, whatever is chosen on the way
static bool isInArgumentBuffers(const std::vector<ArgumentBuffer> &buffers, LLVMValueRef address) {
    std::vector<LLVMValueRef> open = {address};
    std::set<LLVMValueRef> seen;
    bool isFound = false;
    while (!open.empty()) {
        LLVMValueRef v = open.back();
        open.pop_back();
        if (!seen.insert(v).second || choices::pointsNowhere(v)) continue;
        if (choices::isChoice(v) || choices::isStep(v)) choices::eachSource(v, [&](LLVMValueRef source) { open.push_back(source); });
        else if (LLVMIsALoadInst(v)) open.push_back(LLVMGetOperand(v, 0));
        else if (std::any_of(buffers.begin(), buffers.end(), [&](const ArgumentBuffer &buffer) { return buffer.param == v; })) isFound = true;
        else return false;
    }
    return isFound;
}
static LLVMValueRef onlySourceOf(LLVMValueRef choice) {  // null if there are several
    LLVMValueRef only = nullptr;
    bool isOne = true;
    choices::eachSource(choice, [&](LLVMValueRef source) {
        if (source == choice) return;
        isOne &= !only || source == only;
        only = source;
    });
    return isOne ? only : nullptr;
}
// Choices between a pointer and itself, and casts there and back: the members' hidden parameters leave such, and they hide what a load reads
static void dropDetours(LLVMValueRef function) {
    for (bool isChanged = true; isChanged;) {
        isChanged = false;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(function); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb), next; inst; inst = next) {
                next = LLVMGetNextInstruction(inst);
                LLVMValueRef same = nullptr;
                if (LLVMGetTypeKind(LLVMTypeOf(inst)) != kAbPointerKind) continue;
                if (choices::isChoice(inst)) same = onlySourceOf(inst);
                else if (LLVMIsABitCastInst(inst) && LLVMIsABitCastInst(LLVMGetOperand(inst, 0))) same = LLVMGetOperand(LLVMGetOperand(inst, 0), 0);
                if (!same || LLVMTypeOf(same) != LLVMTypeOf(inst)) continue;
                LLVMReplaceAllUsesWith(inst, same);
                LLVMInstructionEraseFromParent(inst);
                isChanged = true;
            }
    }
}
static LLVMTypeRef typeUsedAs(LLVMValueRef value, std::set<LLVMValueRef> &seen) {  // the type of the texture or pointer that a number is made into
    if (LLVMGetTypeKind(LLVMTypeOf(value)) == kAbPointerKind) return LLVMTypeOf(value);
    if (!seen.insert(value).second) return nullptr;
    LLVMTypeRef type = nullptr;
    for (LLVMUseRef u = LLVMGetFirstUse(value); u && !type; u = LLVMGetNextUse(u))
        if (LLVMValueRef user = LLVMGetUser(u); LLVMIsAIntToPtrInst(user) || choices::isChoice(user)) type = typeUsedAs(user, seen);
    return type;
}
using IsMeant = bool (*)(LLVMValueRef load);
static bool everyMember(LLVMValueRef) { return true; }
static bool isTextureOrSampler(LLVMValueRef load) {
    std::set<LLVMValueRef> seen;
    LLVMTypeRef type = typeUsedAs(load, seen);
    return type && isHandleType(type);
}
// A choice between neighbors, `c ? g.a : g.b`, may come as a computed place among the argument buffer's 64-bit words. It becomes a choice between the words
// that hold what the load is used as.
class ComputedWords {
public:
    ComputedWords(LLVMBuilderRef builder, LLVMTargetDataRef dataLayout) : b(builder), layout(dataLayout) {}
    void nameAll(LLVMValueRef function, const std::vector<ArgumentBuffer> &buffers, IsMeant isMeant) {
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(function); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                LLVMValueRef step = LLVMIsALoadInst(inst) ? LLVMGetOperand(inst, 0) : nullptr;
                if (step && slotLoad(inst, step) && countsWords(step) && isInArgumentBuffers(buffers, step) && isMeant(inst)) chooseWord(inst, step);
            }
    }

private:
    enum { kWordSize = 8, kMostWords = 16, kIntEQ = 32 };
    LLVMBuilderRef b;
    LLVMTargetDataRef layout;

    bool countsWords(LLVMValueRef step) const {
        return LLVMIsAGetElementPtrInst(step) && LLVMGetNumOperands(step) == 2 && !LLVMIsAConstantInt(LLVMGetOperand(step, 1)) && LLVMIsABitCastInst(LLVMGetOperand(step, 0)) &&
               LLVMABISizeOfType(layout, LLVMGetElementType(LLVMTypeOf(step))) == kWordSize;
    }
    void chooseWord(LLVMValueRef load, LLVMValueRef step) {
        LLVMValueRef start = LLVMGetOperand(step, 0), place = LLVMGetOperand(step, 1);
        LLVMTypeRef held = LLVMGetElementType(LLVMTypeOf(LLVMGetOperand(start, 0)));
        std::set<LLVMValueRef> seen;
        LLVMTypeRef wanted = typeUsedAs(load, seen);
        if (!wanted || LLVMGetTypeKind(held) != kAbStructKind) return;
        std::vector<unsigned long long> words;
        for (unsigned long long word = 0; word < LLVMABISizeOfType(layout, held) / kWordSize; word++)
            if (typeAt(held, word * kWordSize) == wanted) words.push_back(word);
        if (words.empty() || words.size() > kMostWords) return;
        LLVMPositionBuilderBefore(b, load);
        LLVMValueRef address = nullptr;
        for (unsigned long long word : words) {
            LLVMValueRef number = LLVMConstInt(LLVMTypeOf(place), word, 0), at = LLVMBuildGEP(b, start, &number, 1, "");
            address = address ? LLVMBuildSelect(b, LLVMBuildICmp(b, kIntEQ, place, number, ""), at, address, "") : at;
        }
        LLVMSetOperand(load, 0, address);
    }
    LLVMTypeRef typeAt(LLVMTypeRef type, unsigned long long bytes) const {  // null inside of something
        for (;;) {
            const int kind = LLVMGetTypeKind(type);
            if (kind == kAbStructKind && LLVMCountStructElementTypes(type)) {
                const unsigned field = fieldAt(type, bytes, layout);
                bytes -= LLVMOffsetOfElement(layout, type, field), type = LLVMStructGetTypeAtIndex(type, field);
            } else if (const unsigned long long size = kind == kAbArrayKind ? LLVMABISizeOfType(layout, LLVMGetElementType(type)) : 0) {
                if (bytes / size >= LLVMGetArrayLength(type)) return nullptr;
                bytes %= size, type = LLVMGetElementType(type);
            } else {
                return bytes ? nullptr : type;
            }
        }
    }
};
static std::vector<LLVMValueRef> loadsOfChosenMembers(LLVMBuilderRef b, LLVMValueRef function, const std::vector<ArgumentBuffer> &buffers, IsMeant isMeant) {
    enum { kConstantMemory = 2 };
    std::vector<LLVMValueRef> loads;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(function); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
            if (!LLVMIsALoadInst(inst) || LLVMGetPointerAddressSpace(LLVMTypeOf(LLVMGetOperand(inst, 0))) != kConstantMemory) continue;
            LLVMValueRef address = LLVMGetOperand(inst, 0);
            if (slotLoad(inst, address) && ChosenMember(b, inst).isKnown() && isInArgumentBuffers(buffers, address) && isMeant(inst)) loads.push_back(inst);
        }
    return loads;
}
static size_t loadBeforeChoices(const std::vector<ArgumentBuffer> &buffers, LLVMTargetDataRef layout, IsMeant isMeant = everyMember) {
    enum { kMostNested = 8 };
    const auto isRead = [](const ArgumentBuffer &buffer) { return buffer.param != nullptr; };
    const auto read = std::find_if(buffers.begin(), buffers.end(), isRead);
    if (disabled("INTEL_CHOSEN_MEMBER_FIX") || read == buffers.end()) return 0;
    LLVMValueRef function = LLVMGetParamParent(read->param);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetTypeContext(LLVMTypeOf(function)));
    size_t count = 0;
    for (int round = 0; round < kMostNested; round++) {  // a chosen argument buffer's members are chosen in the next round
        dropDetours(function);
        if (layout) ComputedWords(b, layout).nameAll(function, buffers, isMeant);
        const std::vector<LLVMValueRef> loads = loadsOfChosenMembers(b, function, buffers, isMeant);
        if (loads.empty()) break;
        for (LLVMValueRef load : loads) ChosenMember(b, load).replace();
        count += loads.size();
    }
    LLVMDisposeBuilder(b);
    if (count && logging()) fprintf(stderr, "[inteltex] %zu load(s) from a chosen member of an argument buffer done for each member\n", count);
    return count;
}

// The front end copies textures and samplers as numbers, and chooses between those. Where one number took part in two choices, the function didn't build.
// The choice is made between the textures instead. (splitMixedChoices does this for the elements of arrays.)
class HandleChoices {
public:
    explicit HandleChoices(LLVMBuilderRef builder) : b(builder) {}
    unsigned chooseHandles(LLVMValueRef function) {
        std::vector<LLVMValueRef> handles;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(function); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                std::set<LLVMValueRef> seen;
                if (LLVMIsAIntToPtrInst(inst) && choices::isChoice(LLVMGetOperand(inst, 0)) && isMadeOfHandles(LLVMGetOperand(inst, 0), LLVMTypeOf(inst), seen)) handles.push_back(inst);
            }
        for (LLVMValueRef handle : handles) {
            LLVMValueRef number = LLVMGetOperand(handle, 0);
            LLVMReplaceAllUsesWith(handle, handleOf(number, LLVMTypeOf(handle)));
            LLVMInstructionEraseFromParent(handle);
        }
        return (unsigned)handles.size();
    }

private:
    LLVMBuilderRef b;
    std::map<LLVMValueRef, LLVMValueRef> handleOfNumber;  // of choices

    static bool isMadeOfHandles(LLVMValueRef number, LLVMTypeRef type, std::set<LLVMValueRef> &seen) {
        if (!seen.insert(number).second || LLVMIsUndef(number)) return true;
        if (LLVMIsAPtrToIntInst(number)) return LLVMTypeOf(LLVMGetOperand(number, 0)) == type && LLVMIsAArgument(LLVMGetOperand(number, 0));
        bool isMade = choices::isChoice(number);
        if (isMade) choices::eachSource(number, [&](LLVMValueRef source) { isMade = isMade && isMadeOfHandles(source, type, seen); });
        return isMade;
    }
    LLVMValueRef handleOf(LLVMValueRef number, LLVMTypeRef type) {
        if (LLVMIsUndef(number)) return LLVMGetUndef(type);
        if (LLVMIsAPtrToIntInst(number)) return LLVMGetOperand(number, 0);
        const auto known = handleOfNumber.find(number);
        if (known != handleOfNumber.end()) return known->second;
        if (LLVMIsASelectInst(number)) {
            LLVMValueRef first = handleOf(LLVMGetOperand(number, 1), type), second = handleOf(LLVMGetOperand(number, 2), type);
            LLVMPositionBuilderBefore(b, number);
            return handleOfNumber[number] = LLVMBuildSelect(b, LLVMGetOperand(number, 0), first, second, "");
        }
        LLVMPositionBuilderBefore(b, number);
        LLVMValueRef phi = handleOfNumber[number] = LLVMBuildPhi(b, type, "");  // known before its sources: a loop's lead back here
        for (unsigned i = 0, n = LLVMCountIncoming(number); i < n; i++) {
            LLVMValueRef source = handleOf(LLVMGetIncomingValue(number, i), type);
            LLVMBasicBlockRef from = LLVMGetIncomingBlock(number, i);
            LLVMAddIncoming(phi, &source, &from, 1);
        }
        return phi;
    }
};
// Addresses and numbers that nothing uses any more: later steps take them for uses of a texture
static void dropUnusedWays(LLVMValueRef function) {
    for (bool isChanged = true; isChanged;) {
        isChanged = false;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(function); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb), next; inst; inst = next) {
                next = LLVMGetNextInstruction(inst);
                const bool isWay = choices::isChoice(inst) || choices::isStep(inst) || LLVMIsAPtrToIntInst(inst) || LLVMIsAIntToPtrInst(inst);
                if (!isWay || LLVMGetFirstUse(inst)) continue;
                LLVMInstructionEraseFromParent(inst);
                isChanged = true;
            }
    }
}
static void chooseHandles(LLVMValueRef function) {
    if (disabled("INTEL_CHOSEN_MEMBER_FIX")) return;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetTypeContext(LLVMTypeOf(function)));
    const unsigned count = HandleChoices(b).chooseHandles(function);
    dropUnusedWays(function);
    LLVMDisposeBuilder(b);
    if (count && logging()) fprintf(stderr, "[inteltex] %u choice(s) between textures' or samplers' numbers made between them\n", count);
}

static unsigned ivbArgumentBuffers(LLVMModuleRef module) {
    if (disabled("INTEL_IVB_ARGUMENT_BUFFER_FIX")) return 0;
    inlineArgumentBufferCallees(module);
    unsigned rewritten = 0;
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    LLVMTargetDataRef layout = dataLayout ? LLVMCreateTargetData(dataLayout) : nullptr;  // for packed structs, see argumentBufferSlots
    forEachEntryPoint(module, [&](const EntryPoint &entry) {
        LLVMValueRef function = entry.function();
        if (entry.operands.size() < 3 || !function || LLVMIsDeclaration(function)) return;
        std::vector<ArgumentBuffer> buffers;
        HiddenIndices indices;
        if (!strcmp(entry.list, "air.vertex")) indices.lowest[kSlotBuffer] = 17;
        if (!readArguments(function, metadataOperands(entry.operands[2]), buffers, indices)) return;
        bool isChanged = false;
        for (bool isHidden = true; isHidden && !buffers.empty(); isChanged |= isHidden) {
            loadBeforeChoices(buffers, layout);
            isHidden = hideMembers(module, entry.node, buffers, indices, layout);
        }
        if (isChanged) chooseHandles(metadataOperands(entry.node)[0]);  // the one with the hidden parameters
        rewritten += isChanged;
    });
    if (layout) LLVMDisposeTargetData(layout);
    return rewritten;
}


// ---- argument-buffer member offsets in vertex and fragment functions on Ivy Bridge ----------------------------------
// In vertex and fragment functions the 11.7.10 back end lays argument buffers out with 4-byte pointers where the C
// layout (compute kernels, IvyBridgeArgumentEncoder.m) has 8, so members after a pointer were read early (i84).
// Each member access addresses the member at its byte offset in the data layout instead (an i8 GEP), which the back
// end doesn't lay out again.
static std::vector<LLVMValueRef> argumentBufferAndChoices(LLVMValueRef param) {  // and the choices between it and others that a shader reads through
    std::vector<LLVMValueRef> pointers = {param};
    for (size_t k = 0; k < pointers.size(); k++)
        for (LLVMUseRef u = LLVMGetFirstUse(pointers[k]); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            if ((LLVMIsASelectInst(user) || LLVMIsAPHINode(user)) && std::find(pointers.begin(), pointers.end(), user) == pointers.end()) pointers.push_back(user);
        }
    return pointers;
}
static unsigned ivbArgumentBufferOffsets(LLVMModuleRef module) {
    if (disabled("INTEL_IVB_ARGUMENT_BUFFER_OFFSETS")) return 0;
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    LLVMTargetDataRef layout = dataLayout ? LLVMCreateTargetData(dataLayout) : nullptr;
    if (!layout) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i8 = LLVMInt8TypeInContext(context), i64 = LLVMInt64TypeInContext(context);
    LLVMBuilderRef builder = LLVMCreateBuilderInContext(context);
    unsigned rewritten = 0;
    for (const char *list : {"air.vertex", "air.fragment"}) {
        std::vector<LLVMValueRef> entries(LLVMGetNamedMetadataNumOperands(module, list));
        if (entries.empty()) continue;
        LLVMGetNamedMetadataOperands(module, list, entries.data());
        for (LLVMValueRef entry : entries) {
            std::vector<LLVMValueRef> parts = metadataOperands(entry);
            if (parts.size() < 3 || !parts[0] || LLVMIsDeclaration(parts[0])) continue;
            LLVMValueRef function = parts[0];
            for (LLVMValueRef arg : metadataOperands(parts[2])) {
                std::vector<LLVMValueRef> f = metadataOperands(arg);
                long index = f.empty() ? -1 : metadataInt(f[0]);
                if (f.size() < 2 || !isString(f[1], "air.indirect_buffer") || index < 0 || (unsigned)index >= LLVMCountParams(function)) continue;
                LLVMValueRef param = LLVMGetParam(function, (unsigned)index);
                LLVMTypeRef pointer = LLVMTypeOf(param);
                if (LLVMGetTypeKind(pointer) != kAbPointerKind || LLVMGetTypeKind(LLVMGetElementType(pointer)) != kAbStructKind) continue;
                LLVMTypeRef structType = LLVMGetElementType(pointer);
                unsigned space = LLVMGetPointerAddressSpace(pointer);
                std::vector<LLVMValueRef> geps, bases = argumentBufferAndChoices(param);  // GEP(base, 0, constant element, ...)
                for (LLVMValueRef base : bases) for (LLVMUseRef u = LLVMGetFirstUse(base); u; u = LLVMGetNextUse(u)) {
                    LLVMValueRef gep = LLVMGetUser(u);
                    if (!LLVMIsAGetElementPtrInst(gep) || LLVMGetOperand(gep, 0) != base || LLVMGetNumOperands(gep) < 3) continue;
                    LLVMValueRef first = LLVMGetOperand(gep, 1), element = LLVMGetOperand(gep, 2);
                    if (!LLVMIsAConstantInt(first) || LLVMConstIntGetZExtValue(first) || !LLVMIsAConstantInt(element)) continue;
                    if (LLVMConstIntGetZExtValue(element) >= LLVMCountStructElementTypes(structType)) continue;
                    geps.push_back(gep);
                }
                for (LLVMValueRef gep : geps) {
                    unsigned e = (unsigned)LLVMConstIntGetZExtValue(LLVMGetOperand(gep, 2));
                    LLVMTypeRef member = LLVMStructGetTypeAtIndex(structType, e);
                    LLVMPositionBuilderBefore(builder, gep);
                    LLVMValueRef offset = LLVMConstInt(i64, LLVMOffsetOfElement(layout, structType, e), 0);
                    LLVMValueRef bytes = LLVMBuildInBoundsGEP(builder, LLVMBuildBitCast(builder, LLVMGetOperand(gep, 0), LLVMPointerType(i8, space), ""), &offset, 1, "");
                    LLVMValueRef at = LLVMBuildBitCast(builder, bytes, LLVMPointerType(member, space), "");
                    int n = LLVMGetNumOperands(gep);
                    if (n > 3) {  // further indices into the member: GEP(member, 0, ...)
                        std::vector<LLVMValueRef> rest = {LLVMConstInt(LLVMTypeOf(LLVMGetOperand(gep, 1)), 0, 0)};
                        for (int i = 3; i < n; i++) rest.push_back(LLVMGetOperand(gep, i));
                        at = LLVMBuildInBoundsGEP(builder, at, rest.data(), (unsigned)rest.size(), "");
                    }
                    if (LLVMTypeOf(at) != LLVMTypeOf(gep)) at = LLVMBuildBitCast(builder, at, LLVMTypeOf(gep), "");
                    LLVMReplaceAllUsesWith(gep, at);
                    LLVMInstructionEraseFromParent(gep);
                    rewritten++;
                }
            }
        }
    }
    LLVMDisposeBuilder(builder);
    LLVMDisposeTargetData(layout);
    return rewritten;
}

// ---- texture/sampler loads through escaped pointers -----------------------------------------------------------------
// IGILTextureTypeEncode follows a texture or sampler array argument's binding through constant-index GEPs, loads and
// stores; a handle loaded through a pointer that was stored to memory and loaded back at a run-time index (ANGLE's
// sampler arrays in loops) crashed the compiler service (a05). Such a load becomes `load &a[idx]`, idx a select over the
// candidate addresses: only integers are selected, never a handle (the pass gives each value one binding).

static bool isHandleType(LLVMTypeRef type) {
    if (LLVMGetTypeKind(type) != kTypeKindPointer) return false;
    LLVMTypeRef pointee = LLVMGetElementType(type);
    if (LLVMGetTypeKind(pointee) != kTypeKindStruct) return false;
    const char *name = LLVMGetStructName(pointee);
    return name && (!strncmp(name, "struct._texture", 15) || !strncmp(name, "struct._depth", 13) ||
                    !strncmp(name, "struct._sampler", 15));
}

// True if the pointer was loaded from memory (through GEPs and bitcasts): the shape ANGLE produces. Selects of
// pointers (`cond ? &t[1] : &t[0]`) crash the pass too, but are left alone: rewritten, the optimizer can fold the
// index back into a select of handles, which the pass gives a single binding (wrong texture instead of a failed
// compile).
static bool loadedPointer(LLVMValueRef pointer) {
    for (int steps = 0; steps < 64; steps++) {
        if (LLVMIsALoadInst(pointer)) return true;
        if (!LLVMIsAGetElementPtrInst(pointer) && !LLVMIsABitCastInst(pointer)) return false;
        pointer = LLVMGetOperand(pointer, 0);
    }
    return false;
}

static unsigned fixEscapedHandleLoads(LLVMModuleRef module) {
    if (disabled("INTEL_HANDLE_FIX")) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i64 = LLVMInt64TypeInContext(context);
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (LLVMIsDeclaration(f)) continue;
        std::vector<LLVMValueRef> arrays;  // byval arrays of handles
        for (unsigned i = 0, n = LLVMCountParams(f); i < n; i++) {
            LLVMValueRef arg = LLVMGetParam(f, i);
            LLVMTypeRef type = LLVMTypeOf(arg);
            if (LLVMGetTypeKind(type) != kTypeKindPointer || !(LLVMGetAttribute(arg) & kByValAttribute)) continue;
            LLVMTypeRef array = LLVMGetElementType(type);
            if (LLVMGetTypeKind(array) == kTypeKindArray && isHandleType(LLVMGetElementType(array)) &&
                LLVMGetArrayLength(array) >= 1 && LLVMGetArrayLength(array) <= 64)
                arrays.push_back(arg);
        }
        if (arrays.empty()) continue;
        std::vector<std::pair<LLVMValueRef, LLVMValueRef>> loads;  // (load, its array)
        for (LLVMBasicBlockRef b = LLVMGetFirstBasicBlock(f); b; b = LLVMGetNextBasicBlock(b))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(b); inst; inst = LLVMGetNextInstruction(inst)) {
                if (!LLVMIsALoadInst(inst)) continue;
                LLVMTypeRef handle = LLVMTypeOf(inst);
                LLVMValueRef match = nullptr;
                unsigned matches = 0;
                for (LLVMValueRef a : arrays)
                    if (LLVMGetElementType(LLVMGetElementType(LLVMTypeOf(a))) == handle) { match = a; matches++; }
                if (matches == 1 && loadedPointer(LLVMGetOperand(inst, 0))) loads.push_back({inst, match});
            }
        if (loads.empty()) continue;
        LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
        for (auto &[load, array] : loads) {
            LLVMValueRef pointer = LLVMGetOperand(load, 0);
            unsigned length = LLVMGetArrayLength(LLVMGetElementType(LLVMTypeOf(array)));
            LLVMPositionBuilderBefore(b, load);
            LLVMValueRef zero = LLVMConstInt(i64, 0, false), index = zero;
            bool typesMatch = true;
            for (unsigned k = 1; k < length && typesMatch; k++) {
                LLVMValueRef indices[2] = {zero, LLVMConstInt(i64, k, false)};
                LLVMValueRef element = LLVMBuildInBoundsGEP(b, array, indices, 2, "");
                typesMatch = LLVMTypeOf(element) == LLVMTypeOf(pointer);
                if (typesMatch)
                    index = LLVMBuildSelect(b, LLVMBuildICmp(b, kICmpEQ, pointer, element, ""), LLVMConstInt(i64, k, false), index, "");
            }
            LLVMValueRef indices[2] = {zero, index};
            LLVMValueRef element = LLVMBuildInBoundsGEP(b, array, indices, 2, "");
            if (!typesMatch || LLVMTypeOf(element) != LLVMTypeOf(pointer)) continue;  // dead helpers; removed later
            LLVMValueRef direct = LLVMBuildLoad(b, element, "");
            LLVMReplaceAllUsesWith(load, direct);
            LLVMInstructionEraseFromParent(load);
            fixed++;
        }
        LLVMDisposeBuilder(b);
    }
    return fixed;
}

// ---- signed bytes and halfwords in vertex functions -----------------------------------------------------------------
// In vertex functions (SIMD4x2) the back end reads the sign-extended top lane of a constant-buffer word that isn't the
// first in its 16 bytes from the first word instead: char4(x).w, short2(x).y, unpack_snorm*(x).w / .y (i02). ANGLE's
// vertex shaders unpack their Y flip that way, so every WebGL draw collapsed. Such extensions and unpacks become
// shl + ashr on the packed word (the unpacks then convert, scale and clamp as MSL defines them).

static unsigned lanes(LLVMTypeRef type) { return LLVMGetTypeKind(type) == kTypeKindVector ? LLVMGetVectorSize(type) : 0; }


// Extends a narrow integer (vector) value to i32 lanes for the widening rewrites below. A vector put together from
// constants with insertelement, or through bitwise operations with a constant operand, is extended lane by lane with
// the constants folded here: the back end sign-extends such constant lanes even in a zext (i35, i51).
// INTEL_NARROW_CONSTANT_LANES_FIX=0 extends the whole vector instead.
static LLVMValueRef extendLanes(LLVMBuilderRef b, LLVMValueRef v, LLVMTypeRef wide, bool sign) {
    static const bool off = disabled("INTEL_NARROW_CONSTANT_LANES_FIX");
    if (off) return sign ? LLVMBuildSExt(b, v, wide, "") : LLVMBuildZExt(b, v, wide, "");
    if (LLVMIsAConstant(v)) return sign ? LLVMConstSExt(v, wide) : LLVMConstZExt(v, wide);
    // (zero extension only, and only where the constant has a lane with its sign bit set: sign-extending it is what the
    // back end does anyway, and changing the shape of other code brought back i47's misread)
    enum { kOpcodeAnd = 23, kOpcodeOr = 24, kOpcodeXor = 25 };
    int op = !sign && lanes(LLVMTypeOf(v)) && LLVMIsABinaryOperator(v) ? LLVMGetInstructionOpcode(v) : 0;
    auto signedLanes = [&](LLVMValueRef c) { return LLVMIsAConstant(c) && LLVMConstZExt(c, wide) != LLVMConstSExt(c, wide); };
    if ((op == kOpcodeAnd || op == kOpcodeOr || op == kOpcodeXor) && (signedLanes(LLVMGetOperand(v, 0)) || signedLanes(LLVMGetOperand(v, 1)))) {
        LLVMValueRef x = extendLanes(b, LLVMGetOperand(v, 0), wide, sign), y = extendLanes(b, LLVMGetOperand(v, 1), wide, sign);
        return op == kOpcodeAnd ? LLVMBuildAnd(b, x, y, "") : op == kOpcodeOr ? LLVMBuildOr(b, x, y, "") : LLVMBuildXor(b, x, y, "");
    }
    if (lanes(LLVMTypeOf(v)) && LLVMIsAInsertElementInst(v)) {
        LLVMValueRef base = extendLanes(b, LLVMGetOperand(v, 0), wide, sign);
        LLVMValueRef element = LLVMGetOperand(v, 1);
        LLVMTypeRef i32 = LLVMGetElementType(wide);
        element = sign ? LLVMBuildSExt(b, element, i32, "") : LLVMBuildZExt(b, element, i32, "");
        return LLVMBuildInsertElement(b, base, element, LLVMGetOperand(v, 2), "");
    }
    return sign ? LLVMBuildSExt(b, v, wide, "") : LLVMBuildZExt(b, v, wide, "");
}
static LLVMTypeRef scalarOf(LLVMTypeRef type) { return lanes(type) ? LLVMGetElementType(type) : type; }
static LLVMTypeRef shaped(LLVMTypeRef scalar, unsigned n) { return n ? LLVMVectorType(scalar, n) : scalar; }
static LLVMValueRef splat(LLVMValueRef scalar, unsigned n) {
    if (!n) return scalar;
    LLVMValueRef elements[16];
    for (unsigned i = 0; i < n && i < 16; i++) elements[i] = scalar;
    return LLVMConstVector(elements, n < 16 ? n : 16);
}
static unsigned subwordBits(LLVMTypeRef type) {  // 8 or 16 for i8 / i16 (or vectors of them), else 0
    LLVMTypeRef scalar = scalarOf(type);
    if (LLVMGetTypeKind(scalar) != kTypeKindInteger) return 0;
    unsigned bits = LLVMGetIntTypeWidth(scalar);
    return bits == 8 || bits == 16 ? bits : 0;
}
// Lanes of a 32-bit word packed with K-bit integers, sign-extended to i32: lane `first` (n = 0) or lanes 0..n-1 as <n x i32>,
// each ashr(shl(word, 32 - K(k + 1)), 32 - K). Shifting the whole word is what the back end gets right; shifts of a
// zero-extended lane would be folded back into the sign extension by the optimizer that runs next.
static LLVMValueRef signedLanes(LLVMBuilderRef b, LLVMTypeRef i32, LLVMValueRef word, unsigned n, unsigned bits, unsigned first) {
    if (!n)
        return LLVMBuildAShr(b, LLVMBuildShl(b, word, LLVMConstInt(i32, 32 - bits * (first + 1), false), ""),
                             LLVMConstInt(i32, 32 - bits, false), "");
    LLVMTypeRef words = LLVMVectorType(i32, n);
    LLVMValueRef zero[16], left[16], right[16];
    for (unsigned k = 0; k < n && k < 16; k++)
        zero[k] = LLVMConstInt(i32, 0, false), left[k] = LLVMConstInt(i32, 32 - bits * (k + 1), false), right[k] = LLVMConstInt(i32, 32 - bits, false);
    LLVMValueRef v = LLVMBuildShuffleVector(b, LLVMBuildInsertElement(b, LLVMGetUndef(words), word, LLVMConstInt(i32, 0, false), ""),
                                            LLVMGetUndef(words), LLVMConstVector(zero, n), "");
    return LLVMBuildAShr(b, LLVMBuildShl(b, v, LLVMConstVector(left, n), ""), LLVMConstVector(right, n), "");
}
// A vector of i8 / i16 that fills 16 or 32 bits, as an i32 word (nullptr otherwise)
static LLVMValueRef wordOf(LLVMBuilderRef b, LLVMTypeRef i32, LLVMValueRef vector) {
    LLVMTypeRef type = LLVMTypeOf(vector);
    unsigned total = lanes(type) * subwordBits(type);
    if (total != 16 && total != 32) return nullptr;
    LLVMValueRef bits = LLVMBuildBitCast(b, vector, LLVMIntTypeInContext(LLVMGetTypeContext(i32), total), "");
    return total == 32 ? bits : LLVMBuildZExt(b, bits, i32, "");
}
// x as a signed i32 (or <n x i32>) when x is a packed vector of i8 / i16 or a lane extracted from one with a constant
// index; nullptr for other values (a lone char or short sits in the low part of its register, which is right)
static LLVMValueRef signedValue(LLVMBuilderRef b, LLVMTypeRef i32, LLVMValueRef x) {
    unsigned bits = subwordBits(LLVMTypeOf(x)), n = lanes(LLVMTypeOf(x));
    if (n) {
        LLVMValueRef word = wordOf(b, i32, x);
        return word ? signedLanes(b, i32, word, n, bits, 0) : nullptr;
    }
    if (!LLVMIsAExtractElementInst(x) || !LLVMIsAConstantInt(LLVMGetOperand(x, 1))) return nullptr;
    LLVMValueRef word = wordOf(b, i32, LLVMGetOperand(x, 0));
    return word ? signedLanes(b, i32, word, 0, bits, (unsigned)LLVMConstIntGetZExtValue(LLVMGetOperand(x, 1))) : nullptr;
}
static LLVMValueRef resized(LLVMBuilderRef b, LLVMValueRef word, LLVMTypeRef type) {  // the signed i32 word as `type`
    unsigned bits = LLVMGetIntTypeWidth(scalarOf(type));
    return bits == 32 ? word : bits < 32 ? LLVMBuildTrunc(b, word, type, "") : LLVMBuildSExt(b, word, type, "");
}
static LLVMValueRef function(LLVMModuleRef module, const char *name, LLVMTypeRef result, LLVMTypeRef param) {
    LLVMValueRef f = LLVMGetNamedFunction(module, name);
    return f ? f : LLVMAddFunction(module, name, LLVMFunctionType(result, &param, 1, 0));
}
static std::string typeSuffix(unsigned n, char kind, unsigned bits) {  // "i32", "v4f32", ...
    char text[16];
    if (n) snprintf(text, sizeof text, "v%u%c%u", n, kind, bits);
    else snprintf(text, sizeof text, "%c%u", kind, bits);
    return text;
}
// air.convert.<to>.s.<from> with an i8 / i16 (or vector) argument: "air.convert.f.f32.s.i8", "air.convert.s.v4i32.s.v4i8"
static bool signedSubwordConvert(LLVMValueRef call, const char *name) {
    if (strncmp(name, "air.convert.", 12) || LLVMGetNumOperands(call) != 2 || !subwordBits(LLVMTypeOf(LLVMGetOperand(call, 0)))) return false;
    const char *last = strrchr(name, '.');
    return last - name >= 2 && last[-1] == 's' && last[-2] == '.';
}

static unsigned fixVertexSignedSubwords(LLVMModuleRef module) {
    if (disabled("INTEL_SIGNED_SUBWORD_FIX") || !LLVMGetNamedMetadataNumOperands(module, "air.vertex")) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), f32 = LLVMFloatTypeInContext(context);
    std::vector<LLVMValueRef> found;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int opcode = LLVMGetInstructionOpcode(inst);
                if ((opcode == kOpcodeSExt || opcode == kOpcodeSIToFP) && subwordBits(LLVMTypeOf(LLVMGetOperand(inst, 0)))) {
                    found.push_back(inst);
                    continue;
                }
                if (!LLVMIsACallInst(inst)) continue;
                LLVMValueRef callee = LLVMGetCalledValue(inst);
                const char *name = callee ? LLVMGetValueName(callee) : "";
                if (!strncmp(name, "air.unpack.snorm4x8.", 20) || !strncmp(name, "air.unpack.snorm2x16.", 21) || signedSubwordConvert(inst, name))
                    found.push_back(inst);
            }
    if (found.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    unsigned fixed = 0;
    for (LLVMValueRef inst : found) {
        LLVMPositionBuilderBefore(b, inst);
        LLVMTypeRef result = LLVMTypeOf(inst);
        LLVMValueRef replacement = nullptr;
        int opcode = LLVMGetInstructionOpcode(inst);
        if (opcode == kOpcodeSExt || opcode == kOpcodeSIToFP) {
            LLVMValueRef value = signedValue(b, i32, LLVMGetOperand(inst, 0));
            if (!value) continue;
            replacement = opcode == kOpcodeSExt ? resized(b, value, result) : LLVMBuildSIToFP(b, value, result, "");
        } else {
            const char *name = LLVMGetValueName(LLVMGetCalledValue(inst));
            LLVMValueRef x = LLVMGetOperand(inst, 0);
            if (!strncmp(name, "air.unpack.", 11)) {
                // air.unpack.snorm4x8.v4f32(i32 x): lane k = clamp(float(int(x << (32 - K(k+1))) >> (32 - K)) / max, -1, 1)
                unsigned bits = !strncmp(name, "air.unpack.snorm4x8.", 20) ? 8 : 16, n = 32 / bits;
                if (lanes(result) != n || LLVMTypeOf(x) != i32) continue;
                LLVMTypeRef words = LLVMVectorType(i32, n), floats = LLVMVectorType(f32, n);
                LLVMValueRef s = signedLanes(b, i32, x, n, bits, 0);
                std::string convert = "air.convert.f." + typeSuffix(n, 'f', 32) + ".s." + typeSuffix(n, 'i', 32);
                LLVMValueRef args[1] = {s};
                LLVMValueRef f = LLVMBuildCall(b, function(module, convert.c_str(), floats, words), args, 1, "");
                f = LLVMBuildFDiv(b, f, splat(LLVMConstReal(f32, bits == 8 ? 127.0 : 32767.0), n), "");
                LLVMValueRef minusOne = splat(LLVMConstReal(f32, -1.0), n);
                f = LLVMBuildSelect(b, LLVMBuildFCmp(b, kRealOLT, f, minusOne, ""), minusOne, f, "");
                if (LLVMGetTypeKind(scalarOf(result)) == kTypeKindHalf) {
                    std::string narrow = "air.convert.f." + typeSuffix(n, 'f', 16) + ".f." + typeSuffix(n, 'f', 32);
                    LLVMValueRef narrowArgs[1] = {f};
                    f = LLVMBuildCall(b, function(module, narrow.c_str(), result, floats), narrowArgs, 1, "");
                } else if (LLVMGetTypeKind(scalarOf(result)) != kTypeKindFloat) {
                    continue;
                }
                replacement = f;
            } else {
                // air.convert.<to>.s.i8|i16|vNi8|vNi16(x): the same conversion of the signed i32 value(s)
                LLVMValueRef word = signedValue(b, i32, x);
                if (!word) continue;
                unsigned n = lanes(LLVMTypeOf(x));
                if (LLVMGetTypeKind(scalarOf(result)) == kTypeKindInteger && !strncmp(name, "air.convert.s.", 14)) {
                    replacement = resized(b, word, result);
                } else {
                    std::string wide(name, strrchr(name, '.') - name);
                    wide += "." + typeSuffix(n, 'i', 32);
                    LLVMValueRef args[1] = {word};
                    replacement = LLVMBuildCall(b, function(module, wide.c_str(), result, shaped(i32, n)), args, 1, "");
                }
            }
        }
        if (!replacement) continue;
        LLVMReplaceAllUsesWith(inst, replacement);
        LLVMInstructionEraseFromParent(inst);
        fixed++;
    }
    LLVMDisposeBuilder(b);
    return fixed;
}

// ---- sample with a bias beyond [-16, 15.99] ------------------------------------------------------------------------
// The sampler applies a bias past 15.99 in full and walks down the mips, where Metal and WGSL clamp it to [-16, 15.99]
// (n53; WebKit passes WGSL's textureSampleBias bias through unclamped). The bias is clamped before the sample.

static const double kMinBias = -16.0, kMaxBias = 15.99;
static bool samplesWithBias(LLVMValueRef function) {  // air.sample_texture_* / air.sample_depth_*, not gradient samples
    const char *name = LLVMGetValueName(function);
    return (!strncmp(name, "air.sample_texture_", 19) || !strncmp(name, "air.sample_depth_", 17)) && !strstr(name, "_grad");
}
static LLVMValueRef clampedBias(LLVMBuilderRef b, LLVMValueRef bias) {
    LLVMTypeRef f32 = LLVMTypeOf(bias);
    LLVMValueRef low = LLVMConstReal(f32, kMinBias), high = LLVMConstReal(f32, kMaxBias);
    if (LLVMIsAConstantFP(bias)) {
        int lossy = 0;
        double value = LLVMConstRealGetDouble(bias, &lossy);
        return value < kMinBias ? low : value > kMaxBias ? high : bias;
    }
    LLVMValueRef aboveLow = LLVMBuildSelect(b, LLVMBuildFCmp(b, kRealOLT, bias, low, ""), low, bias, "");
    return LLVMBuildSelect(b, LLVMBuildFCmp(b, kRealOLT, high, aboveLow, ""), high, aboveLow, "");
}
static unsigned clampSampleBias(LLVMModuleRef module) {
    if (disabled("INTEL_BIAS_CLAMP_FIX")) return 0;
    LLVMTypeRef f32 = LLVMFloatTypeInContext(LLVMGetModuleContext(module));
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    unsigned clamped = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!samplesWithBias(f)) continue;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef call = LLVMGetUser(u);
            int n = LLVMGetNumOperands(call);  // arguments, then the callee: ..., i1 isLevel, float lod, i32, callee
            if (!LLVMIsACallInst(call) || n < 4 || LLVMGetOperand(call, n - 1) != f) continue;
            LLVMValueRef isLevel = LLVMGetOperand(call, n - 4), bias = LLVMGetOperand(call, n - 3);
            if (!LLVMIsAConstantInt(isLevel) || LLVMConstIntGetZExtValue(isLevel) || LLVMTypeOf(bias) != f32) continue;
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef clamp = clampedBias(b, bias);
            if (clamp == bias) continue;
            LLVMSetOperand(call, n - 3, clamp);
            clamped++;
        }
    }
    LLVMDisposeBuilder(b);
    return clamped;
}

// ---- integer textures: gradient samples and texel offsets -----------------------------------------------------------
// Integer textures are only sampled with nearest filtering, where the LOD only picks the level. Three back-end bugs:
// - a gradient sample in a compute kernel crashes it (LowerReadImage_Int): it becomes an explicit-level sample (i08);
// - it ignores the texel offset of integer samples and gathers (a08, i04): the offset goes into the coordinates, in
//   texels of the level read, the level computed in the shader where the GPU would pick it;
// - in compute kernels it adds a gather's offset to the normalized coordinate as is, on any format (i19): those gathers
//   get the same rewrite at level 0.
// The computed level is a nearest mip filter's: log2 of the longer gradient in level-0 texels (+ bias), rounded and
// clamped. A sampler that doesn't mipmap reads level 0 regardless (then the offset is in the wrong level's texels).

static bool runtimeNamesBound(LLVMModuleRef module);
static LLVMValueRef declared(LLVMModuleRef module, const char *name, LLVMTypeRef result, LLVMTypeRef param) {
    LLVMValueRef f = LLVMGetNamedFunction(module, name);
    return f ? f : LLVMAddFunction(module, name, LLVMFunctionType(result, &param, 1, 0));
}
static bool isEntry(LLVMModuleRef module, const char *list, LLVMValueRef function) {
    std::vector<LLVMValueRef> entries(LLVMGetNamedMetadataNumOperands(module, list));
    if (!entries.empty()) LLVMGetNamedMetadataOperands(module, list, entries.data());
    for (LLVMValueRef entry : entries) {
        std::vector<LLVMValueRef> parts = metadataOperands(entry);
        if (!parts.empty() && parts[0] == function) return true;
    }
    return false;
}
static LLVMValueRef callerOf(LLVMValueRef call) { return LLVMGetBasicBlockParent(LLVMGetInstructionParent(call)); }
// Whether a function only runs in one kind of entry point (list: "air.kernel", "air.vertex" or "air.fragment"): such an
// entry, or a function (Tint's and ANGLE's helpers) whose every call is from such a function
static bool onlyIn(LLVMModuleRef module, const char *list, LLVMValueRef function, int depth = 0) {
    if (isEntry(module, list, function)) return true;
    static const char *const kLists[3] = {"air.kernel", "air.vertex", "air.fragment"};
    for (const char *other : kLists)
        if (strcmp(other, list) && isEntry(module, other, function)) return false;
    if (depth > 8) return false;
    bool called = false;
    for (LLVMUseRef u = LLVMGetFirstUse(function); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (!LLVMIsACallInst(user) || LLVMGetOperand(user, LLVMGetNumOperands(user) - 1) != function) return false;
        if (!onlyIn(module, list, callerOf(user), depth + 1)) return false;
        called = true;
    }
    return called;
}
static bool kernelOnly(LLVMModuleRef module, LLVMValueRef function) { return onlyIn(module, "air.kernel", function); }
// air.get_{width,height,depth}_<type>(texture, lod) as a float
static LLVMValueRef textureSize(LLVMBuilderRef b, LLVMModuleRef module, LLVMValueRef texture, const char *type, unsigned d, LLVMValueRef lod) {
    static const char *const kSizes[3] = {"width", "height", "depth"};
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    char name[64];
    snprintf(name, sizeof name, "air.get_%s_%s", kSizes[d], type);
    LLVMTypeRef params[2] = {LLVMTypeOf(texture), i32};
    LLVMValueRef getSize = LLVMGetNamedFunction(module, name);
    if (!getSize) getSize = LLVMAddFunction(module, name, LLVMFunctionType(i32, params, 2, 0));
    LLVMValueRef args[2] = {texture, lod};
    return LLVMBuildUIToFP(b, LLVMBuildCall(b, getSize, args, 2, ""), LLVMFloatTypeInContext(context), "");
}
// rounded (a level + 0.5) clamped to [0, levels - 1] (NaN: 0) and truncated: an i32 level
static LLVMValueRef clampedLevel(LLVMBuilderRef b, LLVMModuleRef module, LLVMValueRef texture, const char *type, LLVMValueRef rounded) {
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), f32 = LLVMFloatTypeInContext(context);
    char name[64];
    snprintf(name, sizeof name, "air.get_num_mip_levels_%s", type);
    LLVMValueRef levels = LLVMBuildCall(b, declared(module, name, i32, LLVMTypeOf(texture)), &texture, 1, "");
    LLVMValueRef top = LLVMBuildUIToFP(b, LLVMBuildSub(b, levels, LLVMConstInt(i32, 1, false), ""), f32, "");
    LLVMValueRef zero = LLVMConstReal(f32, 0.0);
    rounded = LLVMBuildSelect(b, LLVMBuildFCmp(b, 2 /* OGT */, rounded, zero, ""), rounded, zero, "");
    rounded = LLVMBuildSelect(b, LLVMBuildFCmp(b, 4 /* OLT */, rounded, top, ""), rounded, top, "");
    return LLVMBuildFPToSI(b, rounded, i32, "");
}
// The level of the longer of two gradients, whose squared lengths in texels of level 0 are given: 0.5 * log2(the larger one), a float
static LLVMValueRef levelOfLonger(LLVMBuilderRef b, LLVMModuleRef module, LLVMValueRef rho[2]) {
    LLVMTypeRef f32 = LLVMFloatTypeInContext(LLVMGetModuleContext(module));
    LLVMValueRef longer = LLVMBuildSelect(b, LLVMBuildFCmp(b, 2 /* OGT */, rho[0], rho[1], ""), rho[0], rho[1], "");
    LLVMValueRef log = LLVMBuildCall(b, declared(module, "air.fast_log2.f32", f32, f32), &longer, 1, "");
    return LLVMBuildFMul(b, log, LLVMConstReal(f32, 0.5), "");
}
// How long the GPU takes a step through a 3D texture to be, from its three parts in texels: the longest part, 3/8 of the middle one and 1/4 of the shortest
static LLVMValueRef lengthOfStep(LLVMBuilderRef b, const LLVMValueRef parts[3]) {
    LLVMValueRef zero = LLVMConstReal(LLVMTypeOf(parts[0]), 0.0), longest = zero, shortest = nullptr, sum = zero;
    for (unsigned d = 0; d < 3; d++) {
        LLVMValueRef part = LLVMBuildSelect(b, LLVMBuildFCmp(b, 4 /* OLT */, parts[d], zero, ""), LLVMBuildFSub(b, zero, parts[d], ""), parts[d], "");
        longest = LLVMBuildSelect(b, LLVMBuildFCmp(b, 2 /* OGT */, part, longest, ""), part, longest, "");
        shortest = shortest ? LLVMBuildSelect(b, LLVMBuildFCmp(b, 4 /* OLT */, part, shortest, ""), part, shortest, "") : part;
        sum = LLVMBuildFAdd(b, sum, part, "");
    }
    LLVMValueRef middle = LLVMBuildFSub(b, LLVMBuildFSub(b, sum, longest, ""), shortest, "");
    auto share = [&](LLVMValueRef part, double factor) { return LLVMBuildFMul(b, part, LLVMConstReal(LLVMTypeOf(part), factor), ""); };
    return LLVMBuildFAdd(b, longest, LLVMBuildFAdd(b, share(middle, 0.375), share(shortest, 0.25), ""), "");
}
// The level between two mip levels that gradients dPdx and dPdy (normalized coordinates) select: log2 of the longer one in texels of level 0, a float
static LLVMValueRef exactLevel(LLVMBuilderRef b, LLVMModuleRef module, LLVMValueRef texture, const char *type, unsigned dims, LLVMValueRef dPdx, LLVMValueRef dPdy) {
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), f32 = LLVMFloatTypeInContext(context);
    LLVMValueRef rho[2] = {LLVMConstReal(f32, 0.0), LLVMConstReal(f32, 0.0)}, texels[2][3];
    for (unsigned d = 0; d < dims; d++) {
        LLVMValueRef size = textureSize(b, module, texture, type, d, LLVMConstInt(i32, 0, false));
        for (int k = 0; k < 2; k++) {
            texels[k][d] = LLVMBuildFMul(b, LLVMBuildExtractElement(b, k ? dPdy : dPdx, LLVMConstInt(i32, d, false), ""), size, "");
            rho[k] = LLVMBuildFAdd(b, rho[k], LLVMBuildFMul(b, texels[k][d], texels[k][d], ""), "");
        }
    }
    for (int k = 0; k < 2 && dims == 3; k++) {
        LLVMValueRef length = lengthOfStep(b, texels[k]);
        rho[k] = LLVMBuildFMul(b, length, length, "");
    }
    return levelOfLonger(b, module, rho);
}
// The level they select with a nearest mip filter, plus bias (or null), clamped; an i32
static LLVMValueRef selectedLevel(LLVMBuilderRef b, LLVMModuleRef module, LLVMValueRef texture, const char *type, unsigned dims,
                                  LLVMValueRef dPdx, LLVMValueRef dPdy, LLVMValueRef bias) {
    LLVMValueRef half = LLVMConstReal(LLVMFloatTypeInContext(LLVMGetModuleContext(module)), 0.5);
    LLVMValueRef rounded = LLVMBuildFAdd(b, exactLevel(b, module, texture, type, dims, dPdx, dPdy), half, "");
    if (bias) rounded = LLVMBuildFAdd(b, rounded, bias, "");
    return clampedLevel(b, module, texture, type, rounded);
}
static bool integerResult(const char *name, size_t length) {
    for (const char *result : {".s.v4i32", ".u.v4i32", ".s.v4i16", ".u.v4i16"})
        if (length >= 8 && !strcmp(name + length - 8, result)) return true;
    return false;
}

// Gradient samples from integer textures in compute kernels, and those with an offset anywhere: explicit-level samples
// at the level the gradients select.
static unsigned lowerIntegerGradients(LLVMModuleRef module) {
    bool kernels = !disabled("INTEL_KERNEL_GRADIENT_FIX"), offsets = !disabled("INTEL_INTEGER_OFFSET_FIX");
    if ((!kernels && !offsets) || runtimeNamesBound(module)) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef f32 = LLVMFloatTypeInContext(context), i1 = LLVMInt1TypeInContext(context);
    // gradient: the index of dPdx (dPdy follows, then i1, offset, i32); the explicit-level form takes the operands before
    // it, then i1, offset, i1 true, float level, i32
    static const struct { const char *prefix, *plain, *size; unsigned dims, gradient; } kKinds[] = {
        {"air.sample_texture_2d_grad.", "air.sample_texture_2d.", "texture_2d", 2, 3},                    // tex, sampler, coord, dPdx, ...
        {"air.sample_texture_2d_array_grad.", "air.sample_texture_2d_array.", "texture_2d_array", 2, 4},  // ..., coord, layer, dPdx, ...
        {"air.sample_texture_3d_grad.", "air.sample_texture_3d.", "texture_3d", 3, 3},
    };
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    std::vector<LLVMValueRef> functions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) functions.push_back(f);
    for (LLVMValueRef f : functions) {
        const char *name = LLVMGetValueName(f);
        size_t length = strlen(name);
        if (!integerResult(name, length)) continue;
        for (const auto &kind : kKinds) {
            size_t prefix = strlen(kind.prefix);
            if (strncmp(name, kind.prefix, prefix) || strchr(name + prefix, '_')) continue;
            std::vector<LLVMValueRef> calls;
            for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
            for (LLVMValueRef call : calls) {
                int n = LLVMGetNumOperands(call);
                if (!LLVMIsACallInst(call) || n != (int)kind.gradient + 6 || LLVMGetOperand(call, n - 1) != f) continue;
                LLVMValueRef texture = LLVMGetOperand(call, 0), dPdx = LLVMGetOperand(call, kind.gradient), dPdy = LLVMGetOperand(call, kind.gradient + 1);
                bool offset = !LLVMIsAConstantAggregateZero(LLVMGetOperand(call, kind.gradient + 3));
                if (lanes(LLVMTypeOf(dPdx)) != kind.dims || lanes(LLVMTypeOf(dPdy)) != kind.dims ||
                    !((kernels && kernelOnly(module, callerOf(call))) || (offsets && offset)))
                    continue;
                if (!b) b = LLVMCreateBuilderInContext(context);
                LLVMPositionBuilderBefore(b, call);
                LLVMValueRef level = LLVMBuildSIToFP(b, selectedLevel(b, module, texture, kind.size, kind.dims, dPdx, dPdy, nullptr), f32, "");
                std::vector<LLVMValueRef> args;
                for (unsigned k = 0; k < kind.gradient; k++) args.push_back(LLVMGetOperand(call, k));
                args.push_back(LLVMGetOperand(call, kind.gradient + 2));  // i1 (offset)
                args.push_back(LLVMGetOperand(call, kind.gradient + 3));  // offset
                args.push_back(LLVMConstInt(i1, 1, false));
                args.push_back(level);
                args.push_back(LLVMGetOperand(call, kind.gradient + 4));  // i32
                std::vector<LLVMTypeRef> params;
                for (LLVMValueRef arg : args) params.push_back(LLVMTypeOf(arg));
                char plain[96];
                snprintf(plain, sizeof plain, "%s%s", kind.plain, name + length - 7);  // s.v4i32, u.v4i16...
                LLVMValueRef target = LLVMGetNamedFunction(module, plain);
                if (!target) target = LLVMAddFunction(module, plain, LLVMFunctionType(LLVMTypeOf(call), params.data(), (unsigned)params.size(), 0));
                LLVMValueRef replacement = LLVMBuildCall(b, target, args.data(), (unsigned)args.size(), "");
                LLVMReplaceAllUsesWith(call, replacement);
                LLVMInstructionEraseFromParent(call);
                fixed++;
            }
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- gathers from integer textures --------------------------------------------------------------------------------
static const char kGather[] = "air.gather_texture_";
static std::vector<LLVMValueRef> gathersWithResult(LLVMModuleRef module, const std::string &suffix) {  // the calls
    std::vector<LLVMValueRef> calls;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const std::string name = LLVMGetValueName(f);
        if (name.compare(0, strlen(kGather), kGather) || name.size() < suffix.size() || name.compare(name.size() - suffix.size(), suffix.size(), suffix))
            continue;
        for (LLVMUseRef use = LLVMGetFirstUse(f); use; use = LLVMGetNextUse(use)) {
            LLVMValueRef call = LLVMGetUser(use);
            if (LLVMIsACallInst(call) && LLVMGetOperand(call, (unsigned)LLVMGetNumOperands(call) - 1) == f) calls.push_back(call);
        }
    }
    return calls;
}
static bool isVectorOf(LLVMTypeRef type, LLVMTypeRef element) { return LLVMGetTypeKind(type) == kTypeKindVector && LLVMGetElementType(type) == element; }
static std::vector<LLVMValueRef> argumentsOf(LLVMValueRef call) {
    std::vector<LLVMValueRef> arguments;
    for (unsigned i = 0; i + 1 < (unsigned)LLVMGetNumOperands(call); i++) arguments.push_back(LLVMGetOperand(call, i));
    return arguments;
}
static LLVMValueRef callNamed(LLVMBuilderRef b, LLVMModuleRef module, const std::string &name, LLVMTypeRef result, std::vector<LLVMValueRef> arguments) {
    LLVMValueRef function = LLVMGetNamedFunction(module, name.c_str());
    if (!function) {
        std::vector<LLVMTypeRef> types;
        for (LLVMValueRef argument : arguments) types.push_back(LLVMTypeOf(argument));
        function = LLVMAddFunction(module, name.c_str(), LLVMFunctionType(result, types.data(), (unsigned)types.size(), 0));
    }
    return LLVMBuildCall(b, function, arguments.data(), (unsigned)arguments.size(), "");
}
static std::string calledName(LLVMValueRef call) { return LLVMGetValueName(LLVMGetOperand(call, (unsigned)LLVMGetNumOperands(call) - 1)); }

// The plugins have no gather of 16-bit integers from array and cube textures (i97): such a shader failed to compile. They are gathered as
// 32-bit ones and cut.
static unsigned wideGathers(LLVMModuleRef module) {
    if (disabled("INTEL_WIDE_GATHER_FIX") || runtimeNamesBound(module)) return 0;
    const std::string narrow = ".v4i16";
    const std::vector<LLVMValueRef> calls = gathersWithResult(module, narrow);
    if (calls.empty()) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    for (LLVMValueRef call : calls) {
        const std::string name = calledName(call);
        LLVMPositionBuilderBefore(b, call);
        LLVMValueRef wide = callNamed(b, module, name.substr(0, name.size() - narrow.size()) + ".v4i32", LLVMVectorType(LLVMInt32TypeInContext(context), 4), argumentsOf(call));
        LLVMReplaceAllUsesWith(call, LLVMBuildTrunc(b, wide, LLVMTypeOf(call), ""));
        LLVMInstructionEraseFromParent(call);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)calls.size();
}

// The plugins' library takes the sample of a multisampled read at 16-bit coordinates for a 32-bit number, which ended the compiler service for
// integer textures, and has no write of half4 to a texture buffer at a 16-bit position (n87). The forms with 32-bit coordinates are right.
static bool isWrongAtShortCoordinates(const std::string &name) {
    return !name.compare(0, 24, "air.read_texture_2d_ms.i") || !name.compare(0, 30, "air.read_texture_2d_ms_array.i") || name == "air.write_texture_buffer_1d.i16.v4f16";
}
static unsigned wideCoordinates(LLVMModuleRef module) {
    if (disabled("INTEL_SHORT_COORDINATE_FIX") || runtimeNamesBound(module)) return 0;
    const std::string narrow = ".i16.";
    std::vector<LLVMValueRef> calls;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const std::string name = LLVMGetValueName(f);
        if (!isWrongAtShortCoordinates(name) || name.find(narrow) == std::string::npos) continue;
        for (LLVMUseRef use = LLVMGetFirstUse(f); use; use = LLVMGetNextUse(use))
            if (LLVMIsACallInst(LLVMGetUser(use)) && calledName(LLVMGetUser(use)) == name) calls.push_back(LLVMGetUser(use));
    }
    if (calls.empty()) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i16 = LLVMIntTypeInContext(context, 16), i32 = LLVMInt32TypeInContext(context);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    for (LLVMValueRef call : calls) {
        LLVMPositionBuilderBefore(b, call);
        std::vector<LLVMValueRef> arguments = argumentsOf(call);
        for (LLVMValueRef &argument : arguments) {
            LLVMTypeRef type = LLVMTypeOf(argument);
            if (type == i16) argument = LLVMBuildZExt(b, argument, i32, "");
            else if (isVectorOf(type, i16)) argument = LLVMBuildZExt(b, argument, LLVMVectorType(i32, lanes(type)), "");
        }
        std::string name = calledName(call);
        name.erase(name.find(narrow), narrow.size() - 1);
        LLVMReplaceAllUsesWith(call, callNamed(b, module, name, LLVMTypeOf(call), arguments));
        LLVMInstructionEraseFromParent(call);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)calls.size();
}

// In kernels the compiler sets up a nearest sampler that is written in the shader itself, and keeps it within the face where a cube holds
// integers (see IntelSamplers.m). It goes by the texture's type in the argument's description, but takes short and ushort for float (i119).
static unsigned shortCubesAsInt(LLVMModuleRef module) {
    if (disabled("INTEL_SHORT_CUBE_FIX")) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    return rewriteEachArgument(module, [&](LLVMValueRef function, std::vector<LLVMValueRef> description) {
        const std::vector<LLVMValueRef> unchanged;
        if (!function || !kernelOnly(module, function)) return unchanged;
        for (size_t k = 0; k + 1 < description.size(); k++) {
            if (!isString(description[k], "air.arg_type_name")) continue;
            unsigned length = 0;
            const char *text = LLVMGetMDString(description[k + 1], &length);
            std::string type = text ? std::string(text, length) : "";
            const size_t cube = type.find("texturecube"), texel = cube == std::string::npos ? cube : type.find('<', cube);
            if (texel == std::string::npos) return unchanged;
            const std::string rest = type.substr(texel + 1);
            for (const char *narrow : {"short", "ushort"}) {
                if (rest.compare(0, strlen(narrow) + 1, std::string(narrow) + ",")) continue;
                type.replace(texel + 1, strlen(narrow), *narrow == 'u' ? "uint" : "int");
                description[k + 1] = LLVMMDStringInContext(context, type.data(), (unsigned)type.size());
                return description;
            }
        }
        return unchanged;
    });
}

// Ivy Bridge's gather4 of an alpha that an integer format doesn't have returns the bits of 1.0f instead of 1 (i96). The shader can't tell the
// formats apart, but a sample does return 1 then, or 0 in the corner of a cube: where all four texels have those bits and it returns that,
// they are 1.
static unsigned alphaGathers(LLVMModuleRef module) {
    if (disabled("INTEL_ALPHA_GATHER_FIX") || runtimeNamesBound(module)) return 0;
    enum { kIntEQ = 32, kAlpha = 3, kBitsOfOne = 0x3f800000 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    unsigned fixed = 0;
    for (LLVMValueRef call : gathersWithResult(module, ".v4i32")) {
        std::vector<LLVMValueRef> arguments = argumentsOf(call);  // texture, sampler, coordinates, [layer,] [i1, offset,] component, i32
        LLVMValueRef component = arguments[arguments.size() - 2], last = arguments.back();
        if (!LLVMIsAConstantInt(component) || LLVMConstIntGetZExtValue(component) != kAlpha) continue;
        LLVMPositionBuilderBefore(b, call);
        LLVMValueRef gathered = callNamed(b, module, calledName(call), LLVMTypeOf(call), arguments);
        arguments.resize(arguments.size() - 2);  // a sample at level 0 of the same: ..., i1 level, float, i32
        arguments.push_back(LLVMConstInt(LLVMInt1TypeInContext(context), 1, false));
        arguments.push_back(LLVMConstReal(LLVMFloatTypeInContext(context), 0));
        arguments.push_back(last);
        LLVMValueRef sampled = callNamed(b, module, "air.sample" + calledName(call).substr(strlen("air.gather")), LLVMTypeOf(call), arguments);
        LLVMValueRef one = LLVMConstInt(i32, 1, false), bits = LLVMConstInt(i32, kBitsOfOne, false), ones[] = {one, one, one, one};
        LLVMValueRef sampledAlpha = LLVMBuildExtractElement(b, sampled, LLVMConstInt(i32, kAlpha, false), "");
        LLVMValueRef missing = LLVMBuildICmp(b, kIntEQ, sampledAlpha, one, "");
        if (calledName(call).find("_cube") != std::string::npos)
            missing = LLVMBuildOr(b, missing, LLVMBuildICmp(b, kIntEQ, sampledAlpha, LLVMConstInt(i32, 0, false), ""), "");
        for (unsigned lane = 0; lane < 4; lane++) {
            LLVMValueRef same = LLVMBuildICmp(b, kIntEQ, LLVMBuildExtractElement(b, gathered, LLVMConstInt(i32, lane, false), ""), bits, "");
            missing = LLVMBuildAnd(b, missing, same, "");
        }
        LLVMReplaceAllUsesWith(call, LLVMBuildSelect(b, missing, LLVMConstVector(ones, 4), gathered, ""));
        LLVMInstructionEraseFromParent(call);
        fixed++;
    }
    LLVMDisposeBuilder(b);
    return fixed;
}

// ---- green gathers from R32G32 textures ---------------------------------------------------------------------------
// Haswell's and Ivy Bridge's gather4 return red for the green component of R32G32 formats, a hardware erratum (Mesa uses
// a separate surface state for gathers; this driver has none), and the shader can't tell R32G32 from other formats
// (i50, i72). A 2D green gather is also done as a red one, and where the two agree in all four texels the green values
// come from four level-0 samples at the footprint's texel centers, in gather order. Cube gathers keep the erratum.
static unsigned greenGathers(LLVMModuleRef module) {
    if (disabled("INTEL_GATHER_GREEN_FIX") || runtimeNamesBound(module)) return 0;
    enum { kIntEQ = 32, kRealOGT = 2 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), f32 = LLVMFloatTypeInContext(context), i1 = LLVMInt1TypeInContext(context);
    std::vector<LLVMValueRef> gathers;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (!strncmp(name, "air.gather_texture_2d.", 22) || !strncmp(name, "air.gather_texture_2d_array.", 28)) gathers.push_back(f);
    }
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef f : gathers) {
        std::string name = LLVMGetValueName(f);
        bool array = !name.compare(0, 28, "air.gather_texture_2d_array.");
        // tex, sampler, coord, [i32 layer,] i1, offset, i32 component, i32; a sample: ..., offset, i1 level, float, i32
        unsigned offsetIndex = array ? 5 : 4, count = offsetIndex + 3;
        std::string sampleName = "air.sample" + name.substr(strlen("air.gather"));
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
        for (LLVMValueRef call : calls) {
            if (!LLVMIsACallInst(call) || LLVMGetNumOperands(call) != (int)count + 1 || LLVMGetOperand(call, count) != f) continue;
            LLVMValueRef component = LLVMGetOperand(call, offsetIndex + 1), coord = LLVMGetOperand(call, 2);
            LLVMTypeRef result = LLVMTypeOf(call);
            if (!LLVMIsAConstantInt(component) || LLVMConstIntGetZExtValue(component) != 1 || lanes(result) != 4 ||
                lanes(LLVMTypeOf(coord)) != 2 || lanes(LLVMTypeOf(LLVMGetOperand(call, offsetIndex))) != 2)
                continue;
            std::vector<LLVMTypeRef> params;
            for (unsigned i = 0; i <= offsetIndex; i++) params.push_back(LLVMTypeOf(LLVMGetOperand(call, i)));
            params.push_back(i1), params.push_back(f32), params.push_back(i32);
            LLVMValueRef sample = LLVMGetNamedFunction(module, sampleName.c_str());
            if (!sample) sample = LLVMAddFunction(module, sampleName.c_str(), LLVMFunctionType(result, params.data(), (unsigned)params.size(), 0));
            if (!b) b = LLVMCreateBuilderInContext(context);
            LLVMPositionBuilderBefore(b, call);
            std::vector<LLVMValueRef> args(count);
            for (unsigned i = 0; i < count; i++) args[i] = LLVMGetOperand(call, i);
            LLVMValueRef green = LLVMBuildCall(b, f, args.data(), count, "");
            args[offsetIndex + 1] = LLVMConstInt(i32, 0, false);
            LLVMValueRef red = LLVMBuildCall(b, f, args.data(), count, "");
            // compared as integers of the lanes' own width: MetalFX's spatial scaler gathers half4 (a <4 x i32> bitcast of
            // those failed the verifier, and the compiler service aborted on MFX_Scale)
            LLVMTypeRef element = LLVMGetElementType(result);
            int elementKind = LLVMGetTypeKind(element);
            unsigned bits = elementKind == kTypeKindHalf ? 16 : elementKind == kTypeKindInteger ? LLVMGetIntTypeWidth(element) : 32;
            LLVMTypeRef words = LLVMVectorType(LLVMIntTypeInContext(context, bits), 4);
            LLVMValueRef same = LLVMBuildICmp(b, kIntEQ, LLVMBuildBitCast(b, green, words, ""), LLVMBuildBitCast(b, red, words, ""), "");
            LLVMValueRef all = LLVMBuildExtractElement(b, same, LLVMConstInt(i32, 0, false), "");
            for (unsigned k = 1; k < 4; k++) all = LLVMBuildAnd(b, all, LLVMBuildExtractElement(b, same, LLVMConstInt(i32, k, false), ""), "");
            // the footprint's first texel, floor(coord * size - 0.5) + offset, and the texel centers around it
            const char *type = array ? "texture_2d_array" : "texture_2d";
            LLVMValueRef texture = args[0], offset = args[offsetIndex], centers[2][2];
            for (unsigned d = 0; d < 2; d++) {
                LLVMValueRef index = LLVMConstInt(i32, d, false);
                LLVMValueRef size = textureSize(b, module, texture, type, d, LLVMConstInt(i32, 0, false));
                LLVMValueRef p = LLVMBuildFSub(b, LLVMBuildFMul(b, LLVMBuildExtractElement(b, coord, index, ""), size, ""), LLVMConstReal(f32, 0.5), "");
                LLVMValueRef t = LLVMBuildFPToSI(b, p, i32, "");  // toward zero: one less where that was above p
                t = LLVMBuildSub(b, t, LLVMBuildZExt(b, LLVMBuildFCmp(b, kRealOGT, LLVMBuildSIToFP(b, t, f32, ""), p, ""), i32, ""), "");
                t = LLVMBuildAdd(b, t, LLVMBuildExtractElement(b, offset, index, ""), "");
                LLVMValueRef first = LLVMBuildSIToFP(b, t, f32, "");
                for (unsigned k = 0; k < 2; k++)
                    centers[d][k] = LLVMBuildFDiv(b, LLVMBuildFAdd(b, first, LLVMConstReal(f32, k + 0.5), ""), size, "");
            }
            static const unsigned kOrder[4][2] = {{0, 1}, {1, 1}, {1, 0}, {0, 0}};  // (u, v) of the gather's x, y, z, w
            LLVMValueRef emulated = LLVMGetUndef(result);
            std::vector<LLVMValueRef> sampleArgs(args.begin(), args.begin() + offsetIndex + 1);
            sampleArgs[offsetIndex] = LLVMConstNull(LLVMTypeOf(offset));
            sampleArgs.push_back(LLVMConstInt(i1, 1, false)), sampleArgs.push_back(LLVMConstReal(f32, 0)), sampleArgs.push_back(args[count - 1]);
            for (unsigned k = 0; k < 4; k++) {
                LLVMValueRef at = LLVMBuildInsertElement(b, LLVMGetUndef(LLVMTypeOf(coord)), centers[0][kOrder[k][0]], LLVMConstInt(i32, 0, false), "");
                sampleArgs[2] = LLVMBuildInsertElement(b, at, centers[1][kOrder[k][1]], LLVMConstInt(i32, 1, false), "");
                LLVMValueRef texel = LLVMBuildCall(b, sample, sampleArgs.data(), (unsigned)sampleArgs.size(), "");
                emulated = LLVMBuildInsertElement(b, emulated, LLVMBuildExtractElement(b, texel, LLVMConstInt(i32, 1, false), ""),
                                                  LLVMConstInt(i32, k, false), "");
            }
            LLVMReplaceAllUsesWith(call, LLVMBuildSelect(b, all, emulated, green, ""));
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// The state of a sampler written in the shader, as in constexprSampler; 0: the app sets it
static uint64_t writtenState(LLVMValueRef sampler) {
    LLVMValueRef state = LLVMIsAConstant(sampler) && LLVMGetNumOperands(sampler) ? LLVMIsAGlobalVariable(LLVMGetOperand(sampler, 0)) : nullptr;
    LLVMValueRef word = state ? LLVMGetInitializer(state) : nullptr;
    return word && LLVMIsAConstantInt(word) ? LLVMConstIntGetZExtValue(word) : 0;
}
static bool isWrittenWithPixelCoordinates(LLVMValueRef sampler) {
    enum { kPixelCoordinates = 1 << 15 };
    return writtenState(sampler) & kPixelCoordinates;
}
// Whether a sample's sampler takes normalized coordinates, an i1. Only kernels learn it about the app's samplers from the driver.
static LLVMValueRef hasNormalizedCoordinates(LLVMBuilderRef b, LLVMModuleRef module, LLVMValueRef call) {
    enum { kIntNE = 33 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    LLVMValueRef sampler = LLVMGetOperand(call, 1);
    if (writtenState(sampler) || runtimeNamesBound(module) || !kernelOnly(module, callerOf(call)))
        return LLVMConstInt(LLVMInt1TypeInContext(context), !isWrittenWithPixelCoordinates(sampler), false);
    static const char kName[] = "llvm.igil.is.normalized.", kReadNone[] = "readnone";  // without it the compiler takes another operand for the sampler
    LLVMValueRef zero = LLVMConstInt(i32, 0, false), isNormalized = LLVMGetNamedFunction(module, kName), arguments[] = {sampler, zero};
    if (!isNormalized) {
        LLVMTypeRef types[] = {LLVMTypeOf(sampler), i32};
        isNormalized = LLVMAddFunction(module, kName, LLVMFunctionType(i32, types, 2, 0));
        LLVMAddAttributeAtIndex(isNormalized, ~0u /* the function */, LLVMCreateEnumAttribute(context, LLVMGetEnumAttributeKindForName(kReadNone, strlen(kReadNone)), 0));
    }
    return LLVMBuildICmp(b, kIntNE, LLVMBuildCall(b, isNormalized, arguments, 2, ""), zero, "");
}
// Moves a sample's or gather's offset into its coordinates, as texels of the given level.
static void moveOffsetIntoCoordinates(LLVMBuilderRef b, LLVMModuleRef module, LLVMValueRef call, const char *type, unsigned coordIndex, unsigned offsetIndex, LLVMValueRef level) {
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), f32 = LLVMFloatTypeInContext(context);
    LLVMValueRef coord = LLVMGetOperand(call, coordIndex), offset = LLVMGetOperand(call, offsetIndex), isNormalized = hasNormalizedCoordinates(b, module, call);
    for (unsigned d = 0; d < lanes(LLVMTypeOf(offset)); d++) {
        LLVMValueRef index = LLVMConstInt(i32, d, false), texels = LLVMBuildSIToFP(b, LLVMBuildExtractElement(b, offset, index, ""), f32, "");
        LLVMValueRef part = LLVMBuildFDiv(b, texels, textureSize(b, module, LLVMGetOperand(call, 0), type, d, level), "");
        LLVMValueRef moved = LLVMBuildFAdd(b, LLVMBuildExtractElement(b, coord, index, ""), LLVMBuildSelect(b, isNormalized, part, texels, ""), "");
        coord = LLVMBuildInsertElement(b, coord, moved, index, "");
    }
    LLVMSetOperand(call, coordIndex, coord);
    LLVMSetOperand(call, offsetIndex, LLVMConstNull(LLVMTypeOf(offset)));
}

// Texel offsets on integer textures: into the coordinates.
static unsigned foldIntegerSampleOffsets(LLVMModuleRef module) {
    bool integers = !disabled("INTEL_INTEGER_OFFSET_FIX"), kernelGathers = !disabled("INTEL_KERNEL_GATHER_OFFSET_FIX");
    if (!integers && !kernelGathers) return 0;
    bool bound = runtimeNamesBound(module);  // no air.* calls can be added (see fixFloat3Inputs)
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), f32 = LLVMFloatTypeInContext(context), i1 = LLVMInt1TypeInContext(context);
    // after: operands after the offset (the level flag, level or bias and i32 of a sample; component and i32 of a gather;
    // i32 of a gradient sample, left by lowerIntegerGradients only where no calls can be added: level 0)
    static const struct { const char *prefix, *size; unsigned dims, coordIndex, offsetIndex, after; } kKinds[] = {
        {"air.sample_texture_2d.", "texture_2d", 2, 2, 4, 3},                   // tex, sampler, coord, i1, offset, i1 lod, float, i32
        {"air.sample_texture_2d_array.", "texture_2d_array", 2, 2, 5, 3},       // ..., coord, i32 layer, i1, offset, ...
        {"air.sample_texture_3d.", "texture_3d", 3, 2, 4, 3},
        {"air.gather_texture_2d.", "texture_2d", 2, 2, 4, 2},                   // tex, sampler, coord, i1, offset, i32 component, i32
        {"air.gather_texture_2d_array.", "texture_2d_array", 2, 2, 5, 2},       // ..., coord, i32 layer, i1, offset, ...
        {"air.gather_depth_2d.", "depth_2d", 2, 3, 5, 1},                       // tex, sampler, i32, coord, i1, offset, i32
        {"air.gather_depth_2d_array.", "depth_2d_array", 2, 3, 6, 1},           // ..., coord, i32 layer, i1, offset, i32
        {"air.gather_compare_depth_2d.", "depth_2d", 2, 3, 6, 1},               // tex, sampler, i32, coord, float ref, i1, offset, i32
        {"air.gather_compare_depth_2d_array.", "depth_2d_array", 2, 3, 7, 1},   // ..., coord, i32 layer, float ref, i1, offset, i32
        {"air.sample_texture_2d_grad.", "texture_2d", 2, 2, 6, 1},              // tex, sampler, coord, dPdx, dPdy, i1, offset, i32
        {"air.sample_texture_2d_array_grad.", "texture_2d_array", 2, 2, 7, 1},  // ..., coord, i32 layer, dPdx, dPdy, i1, offset, i32
        {"air.sample_texture_3d_grad.", "texture_3d", 3, 2, 6, 1},
    };
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        bool integer = integerResult(name, strlen(name));
        if (!(integer && integers) &&
            !(kernelGathers && (!strncmp(name, "air.gather_texture_", 19) || !strncmp(name, "air.gather_depth_", 17) ||
                                !strncmp(name, "air.gather_compare_depth_", 25))))
            continue;
        for (const auto &kind : kKinds) {
            size_t prefix = strlen(kind.prefix);
            if (strncmp(name, kind.prefix, prefix) || strchr(name + prefix, '_')) continue;  // not 2d_array for 2d, no _grad
            std::vector<LLVMValueRef> calls;
            for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
            for (LLVMValueRef call : calls) {
                int n = LLVMGetNumOperands(call);  // arguments, then the callee
                if (!LLVMIsACallInst(call) || n != (int)(kind.offsetIndex + kind.after + 2) || LLVMGetOperand(call, n - 1) != f) continue;
                LLVMValueRef offset = LLVMGetOperand(call, kind.offsetIndex), coord = LLVMGetOperand(call, kind.coordIndex);
                bool sample = kind.after == 3;
                LLVMValueRef hasLevel = sample ? LLVMGetOperand(call, kind.offsetIndex + 1) : LLVMConstInt(i1, 0, false);
                LLVMValueRef level = sample ? LLVMGetOperand(call, kind.offsetIndex + 2) : nullptr;  // or the bias
                if (LLVMIsAConstantAggregateZero(offset) || lanes(LLVMTypeOf(offset)) != kind.dims || lanes(LLVMTypeOf(coord)) != kind.dims ||
                    !LLVMIsAConstantInt(hasLevel))
                    continue;
                if (!(integer && integers) && !kernelOnly(module, callerOf(call))) continue;  // float: kernel gathers only
                if (!b) b = LLVMCreateBuilderInContext(context);
                LLVMPositionBuilderBefore(b, call);
                LLVMValueRef texture = LLVMGetOperand(call, 0), lod = LLVMConstInt(i32, 0, false);
                if (sample && LLVMConstIntGetZExtValue(hasLevel)) {
                    lod = clampedLevel(b, module, texture, kind.size, LLVMBuildFAdd(b, level, LLVMConstReal(f32, 0.5), ""));
                } else if (sample && !bound && onlyIn(module, "air.fragment", callerOf(call))) {  // made explicit
                    char name[32];
                    snprintf(name, sizeof name, "air.dfdx.v%uf32", kind.dims);
                    LLVMValueRef dPdx = LLVMBuildCall(b, declared(module, name, LLVMTypeOf(coord), LLVMTypeOf(coord)), &coord, 1, "");
                    name[7] = 'y';
                    LLVMValueRef dPdy = LLVMBuildCall(b, declared(module, name, LLVMTypeOf(coord), LLVMTypeOf(coord)), &coord, 1, "");
                    lod = selectedLevel(b, module, texture, kind.size, kind.dims, dPdx, dPdy, level);
                    LLVMSetOperand(call, kind.offsetIndex + 1, LLVMConstInt(i1, 1, false));
                    LLVMSetOperand(call, kind.offsetIndex + 2, LLVMBuildSIToFP(b, lod, f32, ""));
                }
                moveOffsetIntoCoordinates(b, module, call, kind.size, kind.coordIndex, kind.offsetIndex, lod);
                fixed++;
            }
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- saturating multiply-add ----------------------------------------------------------------------------------------
// The back end's madsat (air.mad_sat) misses the carry out of the add (madsat(a, 3u, b) wrapped), and its mul_hi /
// mad_hi are wrong with a constant operand or signed (i21). Both are built from 32-bit operations instead; signed madsat
// saturates by sign when the 64-bit sum's high word disagrees with the low word's sign. 32-bit elements only.
// The high word of a 32 x 32-bit product from 16-bit halves (every partial product fits in 32 bits): unsigned, then
// corrected for signed operands (hi_s = hi_u - (a < 0 ? b : 0) - (b < 0 ? a : 0)).
static LLVMValueRef buildMulHi(LLVMBuilderRef b, LLVMTypeRef i32, LLVMValueRef x, LLVMValueRef y, bool sign) {
    LLVMValueRef sixteen = LLVMConstInt(i32, 16, false), mask = LLVMConstInt(i32, 0xffff, false);
    LLVMValueRef xl = LLVMBuildAnd(b, x, mask, ""), xh = LLVMBuildLShr(b, x, sixteen, "");
    LLVMValueRef yl = LLVMBuildAnd(b, y, mask, ""), yh = LLVMBuildLShr(b, y, sixteen, "");
    LLVMValueRef ll = LLVMBuildMul(b, xl, yl, ""), lh = LLVMBuildMul(b, xl, yh, ""), hl = LLVMBuildMul(b, xh, yl, ""), hh = LLVMBuildMul(b, xh, yh, "");
    LLVMValueRef mid = LLVMBuildAdd(b, LLVMBuildAdd(b, LLVMBuildLShr(b, ll, sixteen, ""), LLVMBuildAnd(b, lh, mask, ""), ""),
                                    LLVMBuildAnd(b, hl, mask, ""), "");
    LLVMValueRef hi = LLVMBuildAdd(b, LLVMBuildAdd(b, hh, LLVMBuildLShr(b, lh, sixteen, ""), ""),
                                   LLVMBuildAdd(b, LLVMBuildLShr(b, hl, sixteen, ""), LLVMBuildLShr(b, mid, sixteen, ""), ""), "");
    if (!sign) return hi;
    LLVMValueRef zero = LLVMConstInt(i32, 0, false);
    LLVMValueRef fromX = LLVMBuildSelect(b, LLVMBuildICmp(b, 40 /* SLT */, x, zero, ""), y, zero, "");
    LLVMValueRef fromY = LLVMBuildSelect(b, LLVMBuildICmp(b, 40 /* SLT */, y, zero, ""), x, zero, "");
    return LLVMBuildSub(b, LLVMBuildSub(b, hi, fromX, ""), fromY, "");
}

// Signed x * y + addend limited to the word's range, from the product's two words
static LLVMValueRef signedMadSat(LLVMBuilderRef b, LLVMValueRef low, LLVMValueRef high, LLVMValueRef addend) {
    enum { kIntEQ = 32, kIntULT = 36, kIntSLT = 40 };
    LLVMTypeRef word = LLVMTypeOf(low);
    const unsigned bits = LLVMGetIntTypeWidth(word);
    const unsigned long long least = 1ull << (bits - 1);
    LLVMValueRef signBit = LLVMConstInt(word, bits - 1, false), sum = LLVMBuildAdd(b, low, addend, "");
    LLVMValueRef carry = LLVMBuildZExt(b, LLVMBuildICmp(b, kIntULT, sum, low, ""), word, "");
    LLVMValueRef top = LLVMBuildAdd(b, LLVMBuildAdd(b, high, LLVMBuildAShr(b, addend, signBit, ""), ""), carry, "");
    LLVMValueRef fits = LLVMBuildICmp(b, kIntEQ, top, LLVMBuildAShr(b, sum, signBit, ""), "");
    LLVMValueRef isNegative = LLVMBuildICmp(b, kIntSLT, top, LLVMConstInt(word, 0, false), "");
    LLVMValueRef limit = LLVMBuildSelect(b, isNegative, LLVMConstInt(word, least, false), LLVMConstInt(word, least - 1, false), "");
    return LLVMBuildSelect(b, fits, sum, limit, "");
}

static unsigned exactMadSat(LLVMModuleRef module) {
    if (disabled("INTEL_MAD_SAT_FIX") || runtimeNamesBound(module)) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    std::vector<LLVMValueRef> functions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) functions.push_back(f);
    for (LLVMValueRef f : functions) {
        const char *name = LLVMGetValueName(f);
        int kind = !strncmp(name, "air.mad_sat.", 12) ? 0 : !strncmp(name, "air.mul_hi.", 11) ? 1 : !strncmp(name, "air.mad_hi.", 11) ? 2 : -1;
        if (kind < 0) continue;
        size_t at = kind == 0 ? 12 : 11;  // the u / s after the prefix
        if ((name[at] != 'u' && name[at] != 's') || name[at + 1] != '.') continue;
        bool sign = name[at] == 's';
        int operands = kind == 1 ? 2 : 3;
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
        for (LLVMValueRef call : calls) {
            if (!LLVMIsACallInst(call) || LLVMGetNumOperands(call) != operands + 1 || LLVMGetOperand(call, operands) != f) continue;
            LLVMTypeRef type = LLVMTypeOf(call);
            unsigned n = lanes(type);
            LLVMTypeRef element = n ? LLVMGetElementType(type) : type;
            if (LLVMGetTypeKind(element) != kTypeKindInteger || LLVMGetIntTypeWidth(element) != 32) continue;
            if (!b) b = LLVMCreateBuilderInContext(context);
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef zero = LLVMConstInt(i32, 0, false), all = LLVMConstInt(i32, 0xffffffffu, false);
            LLVMValueRef result = n ? LLVMGetUndef(type) : nullptr;
            for (unsigned lane = 0; lane < (n ? n : 1); lane++) {
                LLVMValueRef v[3];
                for (int k = 0; k < operands; k++)
                    v[k] = n ? LLVMBuildExtractElement(b, LLVMGetOperand(call, k), LLVMConstInt(i32, lane, false), "") : LLVMGetOperand(call, k);
                LLVMValueRef hi = buildMulHi(b, i32, v[0], v[1], sign);
                if (kind) {  // mulhi(a, b); madhi(a, b, c) = mulhi(a, b) + c
                    LLVMValueRef r = kind == 1 ? hi : LLVMBuildAdd(b, hi, v[2], "");
                    result = n ? LLVMBuildInsertElement(b, result, r, LLVMConstInt(i32, lane, false), "") : r;
                    continue;
                }
                LLVMValueRef lo = LLVMBuildMul(b, v[0], v[1], "");
                LLVMValueRef r;
                if (sign) {
                    r = signedMadSat(b, lo, hi, v[2]);
                } else {
                    LLVMValueRef sum = LLVMBuildAdd(b, lo, v[2], ""), carry = LLVMBuildICmp(b, 36 /* ULT */, sum, lo, "");
                    LLVMValueRef saturate = LLVMBuildOr(b, LLVMBuildICmp(b, 33 /* NE */, hi, zero, ""), carry, "");
                    r = LLVMBuildSelect(b, saturate, all, sum, "");
                }
                result = n ? LLVMBuildInsertElement(b, result, r, LLVMConstInt(i32, lane, false), "") : r;
            }
            LLVMReplaceAllUsesWith(call, result);
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- narrow integer division -----------------------------------------------------------------------------------------
// The back end's narrow divides (USDIV and the like) expect operands extended the way the operation's signedness says,
// but constants and lanes built from them arrive sign-extended (i31). udiv / urem / sdiv / srem on i8 and i16 are done
// on 32-bit lanes. In vertex and fragment functions as_type vector operands went wrong when extended as a whole (a
// crash, or the unsigned remainder): there they and the operands of the narrow min / max / clamp below are widened with
// renderLanes32 (i70; INTEL_NARROW_VECTOR_OPERAND_FIX=0 turns that part off).
static LLVMValueRef unsignedValue(LLVMBuilderRef b, LLVMTypeRef i32, LLVMValueRef x);
// The lanes of an i8 / i16 vector as <N x i32>, zero- or sign-extended, for vertex and fragment functions, where the
// back end's legalization of a narrow vector depends on how it was made: insertelement or constant lanes one by one
// (extendLanes); an as_type or a load from its word with shifts; a trunc from its 32-bit lanes; anything else lane by
// lane (extending the whole vector crashed for as_type<ushort3>(half3), i69).
static LLVMValueRef renderLanes32(LLVMBuilderRef b, LLVMTypeRef i32, LLVMValueRef v, bool sign) {
    unsigned n = lanes(LLVMTypeOf(v)), bits = subwordBits(LLVMTypeOf(v));
    LLVMTypeRef wide = LLVMVectorType(i32, n);
    if (LLVMIsAConstant(v) || LLVMIsAInsertElementInst(v)) return extendLanes(b, v, wide, sign);
    if (LLVMValueRef x = sign ? signedValue(b, i32, v) : unsignedValue(b, i32, v)) return x;
    enum { kTrunc = 30 };
    if (LLVMIsAInstruction(v) && LLVMGetInstructionOpcode(v) == kTrunc && LLVMTypeOf(LLVMGetOperand(v, 0)) == wide) {
        LLVMValueRef w = LLVMGetOperand(v, 0), s = splat(LLVMConstInt(i32, 32 - bits, false), n);
        return sign ? LLVMBuildAShr(b, LLVMBuildShl(b, w, s, ""), s, "") : LLVMBuildAnd(b, w, splat(LLVMConstInt(i32, (1u << bits) - 1, false), n), "");
    }
    LLVMValueRef x = LLVMGetUndef(wide);
    for (unsigned k = 0; k < n; k++) {
        LLVMValueRef lane = LLVMBuildExtractElement(b, v, LLVMConstInt(i32, k, false), "");
        lane = sign ? LLVMBuildSExt(b, lane, i32, "") : LLVMBuildZExt(b, lane, i32, "");
        x = LLVMBuildInsertElement(b, x, lane, LLVMConstInt(i32, k, false), "");
    }
    return x;
}
static unsigned widenNarrowDivisions(LLVMModuleRef module) {
    if (disabled("INTEL_NARROW_DIV_FIX") || runtimeNamesBound(module)) return 0;
    enum { kOpcodeUDiv = 14, kOpcodeSDiv = 15, kOpcodeURem = 17, kOpcodeSRem = 18 };
    bool render = LLVMGetNamedMetadataNumOperands(module, "air.vertex") || LLVMGetNamedMetadataNumOperands(module, "air.fragment");
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    std::vector<LLVMValueRef> divisions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int opcode = LLVMGetInstructionOpcode(inst);
                if (opcode != kOpcodeUDiv && opcode != kOpcodeSDiv && opcode != kOpcodeURem && opcode != kOpcodeSRem) continue;
                LLVMTypeRef type = LLVMTypeOf(inst);
                LLVMTypeRef element = lanes(type) ? LLVMGetElementType(type) : type;
                if (LLVMGetTypeKind(element) == kTypeKindInteger && LLVMGetIntTypeWidth(element) < 32) divisions.push_back(inst);
            }
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef division : divisions) {
        int opcode = LLVMGetInstructionOpcode(division);
        bool sign = opcode == kOpcodeSDiv || opcode == kOpcodeSRem;
        LLVMTypeRef type = LLVMTypeOf(division);
        unsigned n = lanes(type);
        LLVMTypeRef wide = n ? LLVMVectorType(i32, n) : i32;
        if (!b) b = LLVMCreateBuilderInContext(context);
        LLVMPositionBuilderBefore(b, division);
        LLVMValueRef x = LLVMGetOperand(division, 0), y = LLVMGetOperand(division, 1);
        if (n && render && !disabled("INTEL_NARROW_VECTOR_OPERAND_FIX")) {  // i70: as_type<uchar4>(x) % uchar4(41, ...) crashed, char4 % was unsigned
            x = renderLanes32(b, i32, x, sign);
            y = renderLanes32(b, i32, y, sign);
        } else {
            x = extendLanes(b, x, wide, sign);
            y = extendLanes(b, y, wide, sign);
        }
        LLVMValueRef r = opcode == kOpcodeUDiv ? LLVMBuildUDiv(b, x, y, "") : opcode == kOpcodeURem ? LLVMBuildURem(b, x, y, "")
                       : opcode == kOpcodeSDiv ? LLVMBuildSDiv(b, x, y, "") : LLVMBuildSRem(b, x, y, "");
        LLVMValueRef result = LLVMBuildTrunc(b, r, type, "");
        LLVMReplaceAllUsesWith(division, result);
        LLVMInstructionEraseFromParent(division);
        fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- signed division by a power of two --------------------------------------------------------------------------------
// iCBE turns a signed divide by a constant +-2^k into an arithmetic shift, which rounds toward minus infinity: -7 / 4
// came out -2 (i28). Such divides become (x + ((x >> (w - 1)) >>> (w - k))) >> k, negated for -2^k, lane by lane for
// constant vectors.
static unsigned signedPowerOfTwoDivisions(LLVMModuleRef module) {
    if (disabled("INTEL_SDIV_POW2_FIX") || runtimeNamesBound(module)) return 0;
    enum { kOpcodeSDiv = 15 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    auto powerOfTwo = [](LLVMValueRef c, unsigned width, int &k, bool &negative) {  // c = +-2^k, 1 <= k < width
        if (!LLVMIsAConstantInt(c)) return false;
        uint64_t mask = width == 64 ? ~0ull : (1ull << width) - 1, v = LLVMConstIntGetZExtValue(c) & mask;
        negative = (v >> (width - 1)) & 1;
        uint64_t magnitude = negative ? ((~v + 1) & mask) : v;
        if (negative && magnitude == (1ull << (width - 1))) magnitude = 1ull << (width - 1);  // INT_MIN
        if (magnitude < 2 || (magnitude & (magnitude - 1))) return false;
        k = __builtin_ctzll(magnitude);
        return true;
    };
    std::vector<LLVMValueRef> divisions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMGetInstructionOpcode(inst) != kOpcodeSDiv) continue;
                LLVMTypeRef type = LLVMTypeOf(inst);
                unsigned n = lanes(type);
                LLVMTypeRef element = n ? LLVMGetElementType(type) : type;
                if (LLVMGetTypeKind(element) != kTypeKindInteger || LLVMGetIntTypeWidth(element) > 32) continue;
                unsigned width = LLVMGetIntTypeWidth(element);
                LLVMValueRef divisor = LLVMGetOperand(inst, 1);
                bool any = false;
                for (unsigned lane = 0; lane < (n ? n : 1) && !any; lane++) {
                    LLVMValueRef c = n ? (LLVMIsAConstantDataSequential(divisor) ? LLVMGetElementAsConstant(divisor, lane) : nullptr) : divisor;
                    int k;
                    bool negative;
                    any = c && powerOfTwo(c, width, k, negative);
                }
                if (any) divisions.push_back(inst);
            }
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef division : divisions) {
        LLVMTypeRef type = LLVMTypeOf(division);
        unsigned n = lanes(type);
        LLVMTypeRef element = n ? LLVMGetElementType(type) : type;
        unsigned width = LLVMGetIntTypeWidth(element);
        if (!b) b = LLVMCreateBuilderInContext(context);
        LLVMPositionBuilderBefore(b, division);
        LLVMValueRef dividend = LLVMGetOperand(division, 0), divisor = LLVMGetOperand(division, 1);
        LLVMValueRef result = n ? LLVMGetUndef(type) : nullptr;
        for (unsigned lane = 0; lane < (n ? n : 1); lane++) {
            LLVMValueRef index = LLVMConstInt(i32, lane, false);
            LLVMValueRef x = n ? LLVMBuildExtractElement(b, dividend, index, "") : dividend;
            LLVMValueRef c = n ? (LLVMIsAConstantDataSequential(divisor) ? LLVMGetElementAsConstant(divisor, lane)
                                                                          : LLVMBuildExtractElement(b, divisor, index, ""))
                               : divisor;
            int k;
            bool negative;
            LLVMValueRef q;
            if (powerOfTwo(c, width, k, negative)) {
                LLVMValueRef sign = LLVMBuildAShr(b, x, LLVMConstInt(element, width - 1, false), "");
                LLVMValueRef bias = LLVMBuildLShr(b, sign, LLVMConstInt(element, width - k, false), "");
                q = LLVMBuildAShr(b, LLVMBuildAdd(b, x, bias, ""), LLVMConstInt(element, k, false), "");
                if (negative) q = LLVMBuildNeg(b, q, "");
            } else {
                q = LLVMBuildSDiv(b, x, c, "");
            }
            result = n ? LLVMBuildInsertElement(b, result, q, index, "") : q;
        }
        LLVMReplaceAllUsesWith(division, result);
        LLVMInstructionEraseFromParent(division);
        fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- 64-bit multiplies ----------------------------------------------------------------------------------------------
// The back end's 64-bit multiply gets the high word of its 32-bit partial products wrong when a factor is constant (see
// buildMulHi), so a * b and mulhi of 64-bit values came out wrong (i27). They are built from 32-bit limbs with exact high
// words, mulhi / madhi .i64 then corrected for signed factors. Of two widened 32-bit values only a constant below 65536
// is a problem: iCBE takes the high word for 0 (i102). Those stay too where only the low word is used, as in a buffer index.
static bool widened32(LLVMValueRef v) {  // a 64-bit value that is a 32-bit one zero- or sign-extended
    if (LLVMIsAConstantInt(v)) return LLVMConstIntGetZExtValue(v) < (1ull << 32);
    if (!LLVMIsAInstruction(v)) return false;
    int opcode = LLVMGetInstructionOpcode(v);
    return (opcode == 31 /* ZExt */ || opcode == 32 /* SExt */) && LLVMGetIntTypeWidth(LLVMTypeOf(LLVMGetOperand(v, 0))) <= 32;
}

static bool smallFactor(LLVMValueRef v) {
    return LLVMIsAConstantInt(v) && LLVMConstIntGetZExtValue(v) > 1 && LLVMConstIntGetZExtValue(v) < 0x10000;
}
static bool usesHighWord(LLVMValueRef v, std::set<LLVMValueRef> &seen) {
    enum { kOpcodeAdd = 8, kOpcodeSub = 10, kOpcodeMul = 12, kOpcodeShl = 20, kOpcodeAnd = 23, kOpcodeOr = 24, kOpcodeXor = 25, kOpcodeTrunc = 30 };
    if (!seen.insert(v).second) return false;
    for (LLVMUseRef use = LLVMGetFirstUse(v); use; use = LLVMGetNextUse(use)) {
        LLVMValueRef user = LLVMGetUser(use);
        if (LLVMIsAGetElementPtrInst(user)) continue;  // buffers are addressed with 32 bits
        int opcode = LLVMGetInstructionOpcode(user);
        if (opcode == kOpcodeTrunc && LLVMGetIntTypeWidth(LLVMTypeOf(user)) <= 32) continue;
        bool lowFromLow = opcode == kOpcodeAdd || opcode == kOpcodeSub || opcode == kOpcodeMul || opcode == kOpcodeShl || opcode == kOpcodeAnd ||
                          opcode == kOpcodeOr || opcode == kOpcodeXor || LLVMIsAPHINode(user) || LLVMIsASelectInst(user);
        if (!lowFromLow || usesHighWord(user, seen)) return true;
    }
    return false;
}
static bool wrongHighWord(LLVMValueRef product) {
    LLVMValueRef x = LLVMGetOperand(product, 0), y = LLVMGetOperand(product, 1);
    if (lanes(LLVMTypeOf(product)) || !widened32(x) || !widened32(y)) return true;
    std::set<LLVMValueRef> seen;
    return (smallFactor(x) || smallFactor(y)) && usesHighWord(product, seen);
}

static unsigned exact64BitMultiplies(LLVMModuleRef module) {
    if (disabled("INTEL_MUL64_FIX") || runtimeNamesBound(module)) return 0;
    enum { kOpcodeMul = 12 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), i64 = LLVMInt64TypeInContext(context);
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    LLVMValueRef c32 = LLVMConstInt(i64, 32, false);
    auto lo = [&](LLVMValueRef v) { return LLVMBuildTrunc(b, v, i32, ""); };
    auto hi = [&](LLVMValueRef v) { return LLVMBuildTrunc(b, LLVMBuildLShr(b, v, c32, ""), i32, ""); };
    auto join = [&](LLVMValueRef l, LLVMValueRef h) {
        return LLVMBuildOr(b, LLVMBuildZExt(b, l, i64, ""), LLVMBuildShl(b, LLVMBuildZExt(b, h, i64, ""), c32, ""), "");
    };
    auto z = [&](LLVMValueRef v) { return LLVMBuildZExt(b, v, i64, ""); };
    auto mul64 = [&](LLVMValueRef x, LLVMValueRef y) {  // the low 64 bits of x * y
        LLVMValueRef x0 = lo(x), x1 = hi(x), y0 = lo(y), y1 = hi(y);
        LLVMValueRef h = LLVMBuildAdd(b, LLVMBuildAdd(b, buildMulHi(b, i32, x0, y0, false), LLVMBuildMul(b, x0, y1, ""), ""),
                                      LLVMBuildMul(b, x1, y0, ""), "");
        return join(LLVMBuildMul(b, x0, y0, ""), h);
    };
    auto mulhi64 = [&](LLVMValueRef x, LLVMValueRef y, bool sign) {  // the high 64 bits of x * y
        LLVMValueRef x0 = lo(x), x1 = hi(x), y0 = lo(y), y1 = hi(y);
        LLVMValueRef s1 = LLVMBuildAdd(b, LLVMBuildAdd(b, z(buildMulHi(b, i32, x0, y0, false)), z(LLVMBuildMul(b, x0, y1, "")), ""),
                                       z(LLVMBuildMul(b, x1, y0, "")), "");
        LLVMValueRef s2 = LLVMBuildAdd(b, LLVMBuildAdd(b, z(buildMulHi(b, i32, x0, y1, false)), z(buildMulHi(b, i32, x1, y0, false)), ""),
                                       LLVMBuildAdd(b, z(LLVMBuildMul(b, x1, y1, "")), LLVMBuildLShr(b, s1, c32, ""), ""), "");
        LLVMValueRef top = LLVMBuildAdd(b, buildMulHi(b, i32, x1, y1, false), hi(s2), "");
        LLVMValueRef r = join(lo(s2), top);
        if (!sign) return r;
        LLVMValueRef zero = LLVMConstInt(i64, 0, false);
        LLVMValueRef fromX = LLVMBuildSelect(b, LLVMBuildICmp(b, 40 /* SLT */, x, zero, ""), y, zero, "");
        LLVMValueRef fromY = LLVMBuildSelect(b, LLVMBuildICmp(b, 40 /* SLT */, y, zero, ""), x, zero, "");
        return LLVMBuildSub(b, LLVMBuildSub(b, r, fromX, ""), fromY, "");
    };
    auto lanewise = [&](LLVMValueRef inst, int operands, auto &&scalar) {  // scalar(x, y[, z]) per lane
        LLVMTypeRef type = LLVMTypeOf(inst);
        unsigned n = lanes(type);
        LLVMValueRef result = n ? LLVMGetUndef(type) : nullptr;
        for (unsigned lane = 0; lane < (n ? n : 1); lane++) {
            LLVMValueRef v[3];
            for (int k = 0; k < operands; k++)
                v[k] = n ? LLVMBuildExtractElement(b, LLVMGetOperand(inst, k), LLVMConstInt(i32, lane, false), "") : LLVMGetOperand(inst, k);
            LLVMValueRef r = scalar(v);
            result = n ? LLVMBuildInsertElement(b, result, r, LLVMConstInt(i32, lane, false), "") : r;
        }
        return result;
    };
    auto is64 = [&](LLVMTypeRef type) {
        LLVMTypeRef element = lanes(type) ? LLVMGetElementType(type) : type;
        return LLVMGetTypeKind(element) == kTypeKindInteger && LLVMGetIntTypeWidth(element) == 64;
    };
    // a * b
    std::vector<LLVMValueRef> muls;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                if (LLVMGetInstructionOpcode(inst) == kOpcodeMul && is64(LLVMTypeOf(inst)) && wrongHighWord(inst)) muls.push_back(inst);
    for (LLVMValueRef mul : muls) {
        if (!b) b = LLVMCreateBuilderInContext(context);
        LLVMPositionBuilderBefore(b, mul);
        LLVMValueRef r = lanewise(mul, 2, [&](LLVMValueRef *v) { return mul64(v[0], v[1]); });
        LLVMReplaceAllUsesWith(mul, r);
        LLVMInstructionEraseFromParent(mul);
        fixed++;
    }
    // mulhi / madhi
    std::vector<LLVMValueRef> functions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) functions.push_back(f);
    for (LLVMValueRef f : functions) {
        const char *name = LLVMGetValueName(f);
        int kind = !strncmp(name, "air.mul_hi.", 11) ? 1 : !strncmp(name, "air.mad_hi.", 11) ? 2 : -1;
        if (kind < 0 || (name[11] != 'u' && name[11] != 's') || name[12] != '.') continue;
        bool sign = name[11] == 's';
        int operands = kind == 1 ? 2 : 3;
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
        for (LLVMValueRef call : calls) {
            if (!LLVMIsACallInst(call) || LLVMGetNumOperands(call) != operands + 1 || LLVMGetOperand(call, operands) != f || !is64(LLVMTypeOf(call)))
                continue;
            if (!b) b = LLVMCreateBuilderInContext(context);
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef r = lanewise(call, operands, [&](LLVMValueRef *v) {
                LLVMValueRef h = mulhi64(v[0], v[1], sign);
                return kind == 1 ? h : LLVMBuildAdd(b, h, v[2], "");
            });
            LLVMReplaceAllUsesWith(call, r);
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- vector lanes picked by a 64-bit quotient ------------------------------------------------------------------------
// A vector lane picked with an index computed from a 64-bit quotient read the index before the expanded division loop
// wrote it (i33), and an index from a 64-bit shift of a constant crashes the DAG legalizer. Such extractelement /
// insertelement indices become selects. It runs again after the integer-function fold, which can make such a shift's
// base constant (i59).
static bool fromWideDivision(LLVMValueRef v, int depth = 0) {
    if (depth > 6 || !LLVMIsAInstruction(v)) return false;
    int opcode = LLVMGetInstructionOpcode(v);
    LLVMTypeRef type = LLVMTypeOf(v);
    bool wide = LLVMGetTypeKind(type) == kTypeKindInteger && LLVMGetIntTypeWidth(type) == 64;
    if (opcode == 14 || opcode == 15 || opcode == 17 || opcode == 18) return wide;  // udiv, sdiv, urem, srem
    if ((opcode == 20 || opcode == 21 || opcode == 22) && wide && LLVMIsAConstant(LLVMGetOperand(v, 0)) &&
        !LLVMIsAConstant(LLVMGetOperand(v, 1)))  // shl, lshr, ashr of a constant by a variable
        return true;
    bool passes = (opcode >= 8 && opcode <= 25 && opcode != 9 && opcode != 11 && opcode != 13 && opcode != 16 && opcode != 19) ||
                  opcode == 30 || opcode == 31 || opcode == 32 || opcode == 46;  // integer arithmetic, trunc / zext / sext, select
    if (!passes) return false;
    for (int k = 0; k < LLVMGetNumOperands(v); k++)
        if (fromWideDivision(LLVMGetOperand(v, k), depth + 1)) return true;
    return false;
}

static unsigned selectWideDivisionLanes(LLVMModuleRef module) {
    if (disabled("INTEL_WIDE_DIV_INDEX_FIX") || runtimeNamesBound(module)) return 0;
    enum { kOpcodeExtractElement = 50, kOpcodeInsertElement = 51, kIntEQ = 32 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    std::vector<LLVMValueRef> picks;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int opcode = LLVMGetInstructionOpcode(inst);
                if (opcode != kOpcodeExtractElement && opcode != kOpcodeInsertElement) continue;
                LLVMValueRef index = LLVMGetOperand(inst, opcode == kOpcodeExtractElement ? 1 : 2);
                if (!LLVMIsAConstantInt(index) && fromWideDivision(index)) picks.push_back(inst);
            }
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef pick : picks) {
        bool extract = LLVMGetInstructionOpcode(pick) == kOpcodeExtractElement;
        LLVMValueRef vector = LLVMGetOperand(pick, 0), index = LLVMGetOperand(pick, extract ? 1 : 2);
        unsigned n = LLVMGetVectorSize(LLVMTypeOf(vector));
        if (n < 2 || n > 16) continue;
        if (!b) b = LLVMCreateBuilderInContext(context);
        LLVMPositionBuilderBefore(b, pick);
        LLVMTypeRef indexType = LLVMTypeOf(index);
        LLVMValueRef result;
        if (extract) {
            result = LLVMBuildExtractElement(b, vector, LLVMConstInt(i32, n - 1, false), "");
            for (int k = (int)n - 2; k >= 0; k--)
                result = LLVMBuildSelect(b, LLVMBuildICmp(b, kIntEQ, index, LLVMConstInt(indexType, (unsigned)k, false), ""),
                                         LLVMBuildExtractElement(b, vector, LLVMConstInt(i32, (unsigned)k, false), ""), result, "");
        } else {
            LLVMValueRef value = LLVMGetOperand(pick, 1);
            result = vector;
            for (unsigned k = 0; k < n; k++) {
                LLVMValueRef lane = LLVMConstInt(i32, k, false);
                LLVMValueRef chosen = LLVMBuildSelect(b, LLVMBuildICmp(b, kIntEQ, index, LLVMConstInt(indexType, k, false), ""), value,
                                                      LLVMBuildExtractElement(b, vector, lane, ""), "");
                result = LLVMBuildInsertElement(b, result, chosen, lane, "");
            }
        }
        LLVMReplaceAllUsesWith(pick, result);
        LLVMInstructionEraseFromParent(pick);
        fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- magnitudes ---------------------------------------------------------------------------------------------------------
// Apple's front end makes LLVM's own fabs of x < 0 ? -x : x and the like (with fast math, so by default). The plugin knows it for a single
// float only, and crashed on vectors and halves (i163). Metal's own fabs does the same, and the plugin's library has it for all types.
static unsigned metalMagnitudes(LLVMModuleRef module) {
    if (disabled("INTEL_MAGNITUDE_FIX") || runtimeNamesBound(module)) return 0;
    static const char kOfLLVM[] = "llvm.fabs.", kOfMetal[] = "air.fabs.";
    std::vector<LLVMValueRef> functions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        if (!strncmp(LLVMGetValueName(f), kOfLLVM, strlen(kOfLLVM))) functions.push_back(f);
    for (LLVMValueRef f : functions) {
        const std::string name = kOfMetal + std::string(LLVMGetValueName(f)).substr(strlen(kOfLLVM));
        const LLVMTypeRef type = LLVMTypeOf(LLVMGetParam(f, 0));
        LLVMReplaceAllUsesWith(f, declared(module, name.c_str(), type, type));
        LLVMDeleteFunction(f);
    }
    return (unsigned)functions.size();
}

// ---- narrow integer min / max / clamp ---------------------------------------------------------------------------------
// min, max and clamp on 8- and 16-bit integers compare a lane the back end zero-extended against a constant it
// sign-extended: min(uchar2 a, uchar2(130, 183)) returned a (i22). They're done on 32-bit lanes.
static unsigned widenNarrowMinMax(LLVMModuleRef module) {
    if (disabled("INTEL_NARROW_MINMAX_FIX") || runtimeNamesBound(module)) return 0;
    bool render = (LLVMGetNamedMetadataNumOperands(module, "air.vertex") || LLVMGetNamedMetadataNumOperands(module, "air.fragment")) &&
                  !disabled("INTEL_NARROW_VECTOR_OPERAND_FIX");  // signed max(char4, as_type<char4>(x)) was wrong there (seed 245, i70)
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    std::vector<LLVMValueRef> functions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) functions.push_back(f);
    for (LLVMValueRef f : functions) {
        const char *name = LLVMGetValueName(f);
        static const char *const kOps[3] = {"air.min.", "air.max.", "air.clamp."};
        int op = -1;
        for (int k = 0; k < 3; k++) if (!strncmp(name, kOps[k], strlen(kOps[k]))) op = k;
        if (op < 0) continue;
        size_t at = strlen(kOps[op]);
        if ((name[at] != 'u' && name[at] != 's') || name[at + 1] != '.') continue;
        bool sign = name[at] == 's';
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
        for (LLVMValueRef call : calls) {
            int operands = op == 2 ? 3 : 2;
            if (!LLVMIsACallInst(call) || LLVMGetNumOperands(call) != operands + 1 || LLVMGetOperand(call, operands) != f) continue;
            LLVMTypeRef type = LLVMTypeOf(call);
            unsigned n = lanes(type);
            LLVMTypeRef element = n ? LLVMGetElementType(type) : type;
            if (LLVMGetTypeKind(element) != kTypeKindInteger) continue;
            unsigned bits = LLVMGetIntTypeWidth(element);
            if (bits != 8 && bits != 16) continue;
            if (!b) b = LLVMCreateBuilderInContext(context);
            LLVMPositionBuilderBefore(b, call);
            LLVMTypeRef wide = n ? LLVMVectorType(i32, n) : i32;
            std::vector<LLVMValueRef> args;
            std::vector<LLVMTypeRef> params;
            for (int k = 0; k < operands; k++) {
                LLVMValueRef v = LLVMGetOperand(call, k);
                args.push_back(n && render ? renderLanes32(b, i32, v, sign) : extendLanes(b, v, wide, sign));
                params.push_back(wide);
            }
            char wideName[64];
            if (n) snprintf(wideName, sizeof wideName, "%s%c.v%ui32", kOps[op], name[at], n);
            else snprintf(wideName, sizeof wideName, "%s%c.i32", kOps[op], name[at]);
            LLVMValueRef target = LLVMGetNamedFunction(module, wideName);
            if (!target) target = LLVMAddFunction(module, wideName, LLVMFunctionType(wide, params.data(), (unsigned)params.size(), 0));
            LLVMValueRef result = LLVMBuildTrunc(b, LLVMBuildCall(b, target, args.data(), (unsigned)args.size(), ""), type, "");
            LLVMReplaceAllUsesWith(call, result);
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- signed division of a negated value ------------------------------------------------------------------------------
// iCBE folds a negation (0 - v) into the integer divide that uses it as a source modifier and drops it: (-v) % d came
// out as v % d (i26). Such a divide is done on v and negated: select(v == INT_MIN, r, 0 - r), since 0 - INT_MIN is
// INT_MIN again; a remainder by 0 - d is a remainder by d.
static unsigned signedDivisionNegations(LLVMModuleRef module) {
    if (disabled("INTEL_SIGNED_DIV_NEG_FIX") || runtimeNamesBound(module)) return 0;
    enum { kOpcodeSub = 10, kOpcodeSDiv = 15, kOpcodeSRem = 18, kIntEQ = 32 };
    std::vector<LLVMValueRef> divisions;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int opcode = LLVMGetInstructionOpcode(inst);
                if (opcode != kOpcodeSDiv && opcode != kOpcodeSRem) continue;
                LLVMTypeRef type = LLVMTypeOf(inst);
                LLVMTypeRef element = lanes(type) ? LLVMGetElementType(type) : type;
                if (LLVMGetTypeKind(element) == kTypeKindInteger && LLVMGetIntTypeWidth(element) <= 32) divisions.push_back(inst);
            }
    auto negated = [](LLVMValueRef v) -> LLVMValueRef {  // v = 0 - x: x, else null
        if (!LLVMIsABinaryOperator(v) || LLVMGetInstructionOpcode(v) != kOpcodeSub || !LLVMIsNull(LLVMGetOperand(v, 0))) return nullptr;
        return LLVMGetOperand(v, 1);
    };
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef division : divisions) {
        bool remainder = LLVMGetInstructionOpcode(division) == kOpcodeSRem;
        LLVMValueRef dividend = negated(LLVMGetOperand(division, 0)), divisor = negated(LLVMGetOperand(division, 1));
        if (divisor && remainder) {  // the remainder takes the dividend's sign: the divisor's doesn't matter
            LLVMSetOperand(division, 1, divisor);
            divisor = nullptr;
            fixed++;
        }
        if (!dividend && !divisor) continue;
        if (dividend && divisor) {  // (-v) / (-d) = v / d, the INT_MIN cases included
            LLVMSetOperand(division, 0, dividend);
            LLVMSetOperand(division, 1, divisor);
            fixed++;
            continue;
        }
        LLVMValueRef x = dividend ? dividend : divisor;
        LLVMSetOperand(division, dividend ? 0 : 1, x);
        if (!b) b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
        LLVMPositionBuilderBefore(b, LLVMGetNextInstruction(division));
        LLVMTypeRef type = LLVMTypeOf(division);
        unsigned n = lanes(type);
        LLVMTypeRef element = n ? LLVMGetElementType(type) : type;
        LLVMValueRef intMin = LLVMConstInt(element, 1ull << (LLVMGetIntTypeWidth(element) - 1), false);
        if (n) {
            std::vector<LLVMValueRef> splat(n, intMin);
            intMin = LLVMConstVector(splat.data(), n);
        }
        LLVMValueRef isMin = LLVMBuildICmp(b, kIntEQ, x, intMin, "");
        LLVMValueRef negative = LLVMBuildNeg(b, division, "");
        LLVMValueRef result = LLVMBuildSelect(b, isMin, division, negative, "");
        LLVMReplaceAllUsesWith(division, result);
        LLVMSetOperand(negative, 1, division);  // the replacement reached them too
        LLVMSetOperand(result, 1, division);
        fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- integer functions of constants -----------------------------------------------------------------------------------
// iCBE folds integer functions of constants (max(0, 0x04030201), popcount(0xF0u), reverse_bits, extract_bits, ...)
// itself, and what it builds from the folded value can be wrong (i36, i39, i58). They are folded here, with every
// instruction left with only constant operands, so the back end gets the finished constants.

// The constant lanes of an integer scalar or vector, or false if they can't all be read. Only a ConstantDataVector can
// be read lane by lane: a vector argument or instruction, or a constant vector with an undef lane, isn't one (reading it
// crashed the compiler on VEC=1 seed 734), and zeroinitializer is a ConstantAggregateZero.
static bool constantLanes(LLVMValueRef v, std::vector<LLVMValueRef> &out) {
    out.clear();
    unsigned n = lanes(LLVMTypeOf(v));
    if (!n) { if (!LLVMIsAConstantInt(v)) return false; out.push_back(v); return true; }
    if (LLVMIsAConstantAggregateZero(v)) {
        LLVMTypeRef element = LLVMGetElementType(LLVMTypeOf(v));
        if (LLVMGetTypeKind(element) != kTypeKindInteger) return false;
        out.assign(n, LLVMConstNull(element));
        return true;
    }
    if (!LLVMIsAConstantDataSequential(v)) return false;
    for (unsigned k = 0; k < n; k++) {
        LLVMValueRef e = LLVMGetElementAsConstant(v, k);
        if (!e || !LLVMIsAConstantInt(e)) return false;
        out.push_back(e);
    }
    return true;
}

// popcount / clz / ctz of a constant, lane by lane; nullptr if a lane isn't a plain integer of 64 bits or fewer.
static LLVMValueRef foldBitCount(LLVMValueRef x, int which) {
    std::vector<LLVMValueRef> in;
    if (!constantLanes(x, in)) return nullptr;
    std::vector<LLVMValueRef> out;
    for (LLVMValueRef e : in) {
        LLVMTypeRef type = LLVMTypeOf(e);
        unsigned bits = LLVMGetIntTypeWidth(type);
        if (bits > 64) return nullptr;
        unsigned long long v = LLVMConstIntGetZExtValue(e), r = 0;
        if (which == 0) { for (unsigned k = 0; k < bits; k++) r += (v >> k) & 1; }
        else if (which == 1) { r = bits; for (int k = (int)bits - 1; k >= 0; k--) if ((v >> k) & 1) { r = bits - 1 - k; break; } }
        else { r = bits; for (unsigned k = 0; k < bits; k++) if ((v >> k) & 1) { r = k; break; } }
        out.push_back(LLVMConstInt(type, r, false));
    }
    return lanes(LLVMTypeOf(x)) ? LLVMConstVector(out.data(), (unsigned)out.size()) : out[0];
}

// A bitcast between integer scalars and vectors of constants, folded to its lanes: LLVMConstBitCast leaves an integer
// cast to a vector as a constant expression, which can't be read lane by lane (i42). nullptr if a lane isn't a whole
// number of bytes.
static LLVMValueRef foldBitCastConstant(LLVMValueRef a, LLVMTypeRef type) {
    std::vector<LLVMValueRef> in;
    if (!constantLanes(a, in) || in.empty()) return nullptr;
    unsigned from = LLVMGetIntTypeWidth(LLVMTypeOf(in[0]));
    LLVMTypeRef element = lanes(type) ? LLVMGetElementType(type) : type;
    if (LLVMGetTypeKind(element) != kTypeKindInteger) return nullptr;
    unsigned to = LLVMGetIntTypeWidth(element), count = lanes(type) ? lanes(type) : 1;
    if (from % 8 || to % 8 || from > 64 || to > 64 || from * in.size() != to * count) return nullptr;
    std::vector<uint8_t> bytes;  // little-endian, lane 0 first
    for (LLVMValueRef e : in) {
        uint64_t v = LLVMConstIntGetZExtValue(e);
        for (unsigned k = 0; k < from / 8; k++) bytes.push_back((uint8_t)(v >> (8 * k)));
    }
    std::vector<LLVMValueRef> out;
    for (unsigned lane = 0; lane < count; lane++) {
        uint64_t v = 0;
        for (unsigned k = 0; k < to / 8; k++) v |= (uint64_t)bytes[lane * (to / 8) + k] << (8 * k);
        out.push_back(LLVMConstInt(element, v, false));
    }
    return lanes(type) ? LLVMConstVector(out.data(), count) : out[0];
}

// A shift amount that is in range in every lane (LLVM folds larger ones to undef, the GPU masks them).
static bool shiftInRange(LLVMValueRef amount) {
    std::vector<LLVMValueRef> in;
    if (!constantLanes(amount, in)) return false;
    for (LLVMValueRef e : in) if (LLVMConstIntGetZExtValue(e) >= LLVMGetIntTypeWidth(LLVMTypeOf(e))) return false;
    return true;
}

// reverse_bits / rotate / extract_bits / insert_bits of constants, lane by lane (scalar offset and bit-count operands apply
// to every lane); nullptr where a lane isn't a plain integer of 64 bits or fewer, or a bit field reaches past the lane
// (undefined in MSL: left to the back end).
static LLVMValueRef foldBitField(int which, bool sign, LLVMValueRef *args, unsigned count) {  // 0 reverse, 1 rotate, 2 extract, 3 insert
    std::vector<std::vector<LLVMValueRef>> in(count);
    unsigned n = 0;
    for (unsigned k = 0; k < count; k++) {
        if (!constantLanes(args[k], in[k])) return nullptr;
        if (in[k].size() > n) n = (unsigned)in[k].size();
    }
    std::vector<LLVMValueRef> out;
    for (unsigned i = 0; i < n; i++) {
        auto lane = [&](unsigned k) { return in[k].size() == 1 ? in[k][0] : in[k][i]; };
        LLVMTypeRef type = LLVMTypeOf(lane(0));
        unsigned w = LLVMGetIntTypeWidth(type);
        if (w > 64) return nullptr;
        unsigned long long mask = w == 64 ? ~0ull : (1ull << w) - 1, v = LLVMConstIntGetZExtValue(lane(0)) & mask, r = 0;
        if (which == 0) {
            for (unsigned k = 0; k < w; k++) if ((v >> k) & 1) r |= 1ull << (w - 1 - k);
        } else if (which == 1) {
            unsigned s = (unsigned)(LLVMConstIntGetZExtValue(lane(1)) % w);
            r = s ? ((v << s) | (v >> (w - s))) & mask : v;
        } else {
            unsigned long long base = v, offset = LLVMConstIntGetZExtValue(lane(which == 2 ? 1 : 2)),
                               bits = LLVMConstIntGetZExtValue(lane(which == 2 ? 2 : 3));
            if (offset + bits > w) return nullptr;
            unsigned long long field = bits == 64 ? ~0ull : (1ull << bits) - 1;
            if (which == 2) {
                r = bits ? (base >> offset) & field : 0;
                if (sign && bits && bits < w && ((r >> (bits - 1)) & 1)) r |= ~field & mask;
            } else {
                unsigned long long insert = LLVMConstIntGetZExtValue(lane(1)) & mask, m = (field << offset) & mask;
                r = bits ? ((base & ~m) | ((insert << offset) & m)) & mask : base;
            }
        }
        out.push_back(LLVMConstInt(type, r, false));
    }
    return lanes(LLVMTypeOf(args[0])) ? LLVMConstVector(out.data(), (unsigned)out.size()) : out[0];
}

// The folded value of an instruction whose operands are all constants, or nullptr.
static LLVMValueRef foldInstruction(LLVMValueRef inst) {
    enum { kAdd = 8, kSub = 10, kMul = 12, kShl = 20, kLShr = 21, kAShr = 22, kAnd = 23, kOr = 24, kXor = 25, kTrunc = 30,
           kZExt = 31, kSExt = 32, kBitCast = 41, kICmp = 42, kSelect = 46, kExtract = 50, kInsert = 51 };
    int opcode = LLVMGetInstructionOpcode(inst);
    unsigned n = LLVMGetNumOperands(inst);
    if (opcode == 45 /* call */) return nullptr;
    for (unsigned k = 0; k < n; k++) if (!LLVMIsAConstant(LLVMGetOperand(inst, k))) return nullptr;
    LLVMValueRef a = n > 0 ? LLVMGetOperand(inst, 0) : nullptr, c = n > 1 ? LLVMGetOperand(inst, 1) : nullptr;
    LLVMTypeRef type = LLVMTypeOf(inst);
    LLVMTypeRef element = lanes(type) ? LLVMGetElementType(type) : type;
    switch (opcode) {
    case kAdd: case kSub: case kMul: case kAnd: case kOr: case kXor:
        if (LLVMGetTypeKind(element) != kTypeKindInteger) return nullptr;
        return opcode == kAdd ? LLVMConstAdd(a, c) : opcode == kSub ? LLVMConstSub(a, c) : opcode == kMul ? LLVMConstMul(a, c)
             : opcode == kAnd ? LLVMConstAnd(a, c) : opcode == kOr ? LLVMConstOr(a, c) : LLVMConstXor(a, c);
    case kShl: case kLShr: case kAShr:
        if (LLVMGetTypeKind(element) != kTypeKindInteger || !shiftInRange(c)) return nullptr;
        return opcode == kShl ? LLVMConstShl(a, c) : opcode == kLShr ? LLVMConstLShr(a, c) : LLVMConstAShr(a, c);
    case kTrunc: return LLVMConstTrunc(a, type);
    case kZExt: return LLVMConstZExt(a, type);
    case kSExt: return LLVMConstSExt(a, type);
    case kBitCast:
        if (LLVMGetTypeKind(element) != kTypeKindInteger) return nullptr;
        if (LLVMValueRef folded = foldBitCastConstant(a, type)) return folded;
        return LLVMConstBitCast(a, type);
    case kICmp: return LLVMConstICmp(LLVMGetICmpPredicate(inst), a, c);
    case kSelect: return LLVMConstSelect(a, c, LLVMGetOperand(inst, 2));
    case kExtract: return LLVMConstExtractElement(a, c);
    case kInsert: return LLVMConstInsertElement(a, c, LLVMGetOperand(inst, 2));
    default: return nullptr;
    }
}

// hadd / rhadd and the saturating add / subtract of scalar constants, exactly (bits <= 32), or nullptr
static LLVMValueRef foldHalvingOrSaturating(int op, bool sign, LLVMValueRef x, LLVMValueRef y) {
    LLVMTypeRef type = LLVMTypeOf(x);
    if (lanes(type) || !LLVMIsAConstantInt(x) || !LLVMIsAConstantInt(y)) return nullptr;
    unsigned bits = LLVMGetIntTypeWidth(type);
    if (bits > 32) return nullptr;
    long long a = sign ? LLVMConstIntGetSExtValue(x) : (long long)LLVMConstIntGetZExtValue(x);
    long long b = sign ? LLVMConstIntGetSExtValue(y) : (long long)LLVMConstIntGetZExtValue(y);
    long long lo = sign ? -(1ll << (bits - 1)) : 0, hi = sign ? (1ll << (bits - 1)) - 1 : (1ll << bits) - 1, r;
    switch (op) {
    case 11: r = (a + b) >> 1; break;      // hadd: no overflow, rounded down (an arithmetic shift for signed)
    case 12: r = (a + b + 1) >> 1; break;  // rhadd
    case 13: r = std::min(std::max(a + b, lo), hi); break;  // add_sat
    default: r = std::min(std::max(a - b, lo), hi); break;  // sub_sat
    }
    return LLVMConstInt(type, (unsigned long long)r & ((1ull << bits) - 1), false);
}

static unsigned foldConstantCallsOnce(LLVMModuleRef module);
// Folds until nothing changes: a folded call can make another's operands constant (addsat(~1u, hadd(65536u, 36u)): the
// back end folded that addsat as a plain add once hadd's result was known, so extract_bits(x, 0, addsat(...) & 15) took
// 0 bits; mslfuzz2 VEC=1 seed 4630, i56; the stock compiler too).
static unsigned foldConstantCalls(LLVMModuleRef module) {
    if (disabled("INTEL_CONSTANT_CALL_FIX")) return 0;
    unsigned total = 0;
    for (int pass = 0; pass < 8; pass++) {
        unsigned n = foldConstantCallsOnce(module);
        total += n;
        if (!n) break;
    }
    return total;
}
static unsigned foldConstantCallsOnce(LLVMModuleRef module) {
    enum { kULT = 36, kSLT = 40, kUGT = 34, kSGT = 38 };
    std::vector<LLVMValueRef> work;
    unsigned folded = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        int op = !strncmp(name, "air.min.", 8) ? 0 : !strncmp(name, "air.max.", 8) ? 1 : !strncmp(name, "air.clamp.", 10) ? 2
               : !strncmp(name, "air.abs.", 8) ? 3 : !strncmp(name, "air.popcount.", 13) ? 4 : !strncmp(name, "air.clz.", 8) ? 5
               : !strncmp(name, "air.ctz.", 8) ? 6 : !strncmp(name, "air.reverse_bits.", 17) ? 7 : !strncmp(name, "air.rotate.", 11) ? 8
               : !strncmp(name, "air.extract_bits.", 17) ? 9 : !strncmp(name, "air.insert_bits.", 16) ? 10
               : !strncmp(name, "air.hadd.", 9) ? 11 : !strncmp(name, "air.rhadd.", 10) ? 12 : !strncmp(name, "air.add_sat.", 12) ? 13
               : !strncmp(name, "air.sub_sat.", 12) ? 14 : !strncmp(name, "air.min3.", 9) ? 15 : !strncmp(name, "air.max3.", 9) ? 16
               : !strncmp(name, "air.median3.", 12) ? 17 : -1;
        if (op < 0) continue;
        size_t at = op == 2 ? 10 : op == 4 ? 13 : op == 7 || op == 9 ? 17 : op == 8 ? 11 : op == 10 ? 16 : op == 11 ? 9 : op == 12 ? 10
                  : op == 13 || op == 14 || op == 17 ? 12 : op == 15 || op == 16 ? 9 : 8;
        char kind = name[at];  // u / s for min, max, clamp, abs and the bit fields; the type follows directly otherwise
        if ((op <= 3 || op >= 9) && ((kind != 'u' && kind != 's') || name[at + 1] != '.')) continue;
        bool sign = kind == 's';
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
        for (LLVMValueRef call : calls) {
            unsigned args = op == 10 ? 4 : op == 2 || op == 9 || op >= 15 ? 3 : op <= 1 || op == 8 || op >= 11 ? 2 : 1;
            // clz / ctz carry a second operand, the i1 "zero is undefined" flag (air.clz.i32(i32 x, i1 false)), which
            // the fold ignores: it gives the width for 0, which is what false asks for
            if ((op == 5 || op == 6) && LLVMIsACallInst(call) && LLVMGetNumOperands(call) == 3) args = 2;
            if (!LLVMIsACallInst(call) || LLVMGetNumOperands(call) != args + 1 || LLVMGetOperand(call, args) != f) continue;
            LLVMTypeRef type = LLVMTypeOf(call);
            LLVMTypeRef element = lanes(type) ? LLVMGetElementType(type) : type;
            if (LLVMGetTypeKind(element) != kTypeKindInteger) continue;
            // a bit field of 0 bits, whatever the other operands: extract_bits gives 0 and insert_bits its base (MSL), but
            // the back end's lowering shifts by the width, which LLVM folds as poison: w[(uint)((long)(1u |
            // extract_bits(v0, 0u, 0u)) >> s) & 3u] = 1u came out as w[1] in every thread (mslfuzz2 LONG=1 seed 2575, i59;
            // the stock compiler too)
            if (op == 9 || op == 10) {
                LLVMValueRef bits = LLVMGetOperand(call, args - 1);
                if (LLVMIsAConstant(bits) && LLVMIsNull(bits)) {
                    LLVMValueRef r = op == 9 ? LLVMConstNull(type) : LLVMGetOperand(call, 0);
                    for (LLVMUseRef u = LLVMGetFirstUse(call); u; u = LLVMGetNextUse(u)) work.push_back(LLVMGetUser(u));
                    LLVMReplaceAllUsesWith(call, r);
                    LLVMInstructionEraseFromParent(call);
                    folded++;
                    continue;
                }
            }
            bool constant = true;
            for (unsigned k = 0; k < args; k++) constant = constant && LLVMIsAConstant(LLVMGetOperand(call, k));
            if (!constant) continue;
            LLVMValueRef x = LLVMGetOperand(call, 0), r = nullptr;
            if (op <= 2 || op >= 15) {  // min, max, clamp; min3, max3, median3 (min3(240u, 239u, 177u) read through as_type
                                        // got every byte as byte 0, as in i36; mslfuzz2 VEC=1 seed 5854, i58)
                LLVMValueRef y = LLVMGetOperand(call, 1);
                auto mn = [&](LLVMValueRef p, LLVMValueRef q) { return LLVMConstSelect(LLVMConstICmp(sign ? kSLT : kULT, p, q), p, q); };
                auto mx = [&](LLVMValueRef p, LLVMValueRef q) { return LLVMConstSelect(LLVMConstICmp(sign ? kSGT : kUGT, p, q), p, q); };
                LLVMValueRef z = args == 3 ? LLVMGetOperand(call, 2) : nullptr;
                r = op == 0 ? mn(x, y) : op == 1 ? mx(x, y) : op == 2 ? mn(mx(x, y), z) : op == 15 ? mn(mn(x, y), z)
                  : op == 16 ? mx(mx(x, y), z) : mx(mn(x, y), mn(mx(x, y), z));
            } else if (op == 3) {
                r = sign ? LLVMConstSelect(LLVMConstICmp(kSLT, x, LLVMConstNull(type)), LLVMConstSub(LLVMConstNull(type), x), x) : x;
            } else if (op <= 6) {
                r = foldBitCount(x, op - 4);
            } else if (op >= 11) {
                r = foldHalvingOrSaturating(op, sign, x, LLVMGetOperand(call, 1));
            } else {
                LLVMValueRef operands[4];
                for (unsigned k = 0; k < args; k++) operands[k] = LLVMGetOperand(call, k);
                r = foldBitField(op - 7, sign, operands, args);
            }
            if (!r) continue;
            for (LLVMUseRef u = LLVMGetFirstUse(call); u; u = LLVMGetNextUse(u)) work.push_back(LLVMGetUser(u));
            LLVMReplaceAllUsesWith(call, r);
            LLVMInstructionEraseFromParent(call);
            folded++;
        }
    }
    std::set<LLVMValueRef> erased;  // an instruction can be queued once per folded operand
    while (!work.empty()) {  // instructions that may now have only constant operands
        LLVMValueRef inst = work.back();
        work.pop_back();
        if (erased.count(inst) || !LLVMIsAInstruction(inst)) continue;
        LLVMValueRef r = foldInstruction(inst);
        if (!r) continue;
        for (LLVMUseRef u = LLVMGetFirstUse(inst); u; u = LLVMGetNextUse(u)) work.push_back(LLVMGetUser(u));
        LLVMReplaceAllUsesWith(inst, r);
        LLVMInstructionEraseFromParent(inst);
        erased.insert(inst);
    }
    return folded;
}

// ---- saturating add / subtract of constants --------------------------------------------------------------------------
// The back end folds addsat / subsat of two constants as a plain add (addsat(95u, 4294967295u) came out 94), and iCBE
// turns UADD_sat(0, x & 255) into a read of another byte (i38). Such calls are folded here exactly, and an add_sat with
// a zero operand or a sub_sat of zero becomes its other operand.
static unsigned foldConstantSaturation(LLVMModuleRef module) {
    if (disabled("INTEL_CONST_SAT_FIX")) return 0;
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        bool add = !strncmp(name, "air.add_sat.", 12), sub = !strncmp(name, "air.sub_sat.", 12);
        if ((!add && !sub) || (name[12] != 'u' && name[12] != 's') || name[13] != '.') continue;
        bool sign = name[12] == 's';
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
        for (LLVMValueRef call : calls) {
            if (!LLVMIsACallInst(call) || LLVMGetNumOperands(call) != 3 || LLVMGetOperand(call, 2) != f) continue;
            LLVMValueRef x = LLVMGetOperand(call, 0), y = LLVMGetOperand(call, 1);
            LLVMTypeRef type = LLVMTypeOf(call);
            bool zeroX = LLVMIsAConstant(x) && LLVMIsNull(x), zeroY = LLVMIsAConstant(y) && LLVMIsNull(y);
            if (zeroY || (add && zeroX)) {  // x + 0, 0 + y, x - 0
                LLVMReplaceAllUsesWith(call, zeroY ? x : y);
                LLVMInstructionEraseFromParent(call);
                fixed++;
                continue;
            }
            if (!LLVMIsAConstantInt(x) || !LLVMIsAConstantInt(y) || LLVMGetTypeKind(type) != kTypeKindInteger) continue;
            unsigned bits = LLVMGetIntTypeWidth(type);
            if (bits > 32) continue;
            long long r, lo, hi;
            if (sign) {
                long long a = LLVMConstIntGetSExtValue(x), b = LLVMConstIntGetSExtValue(y);
                r = add ? a + b : a - b; lo = -(1ll << (bits - 1)); hi = (1ll << (bits - 1)) - 1;
            } else {
                long long a = (long long)LLVMConstIntGetZExtValue(x), b = (long long)LLVMConstIntGetZExtValue(y);
                r = add ? a + b : a - b; lo = 0; hi = (1ll << bits) - 1;
            }
            r = r < lo ? lo : r > hi ? hi : r;
            LLVMReplaceAllUsesWith(call, LLVMConstInt(type, (unsigned long long)r, sign));
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    return fixed;
}

static LLVMValueRef splat32(LLVMTypeRef type, uint32_t value) {  // value in an i32 or in every lane of an i32 vector
    LLVMValueRef v = LLVMConstInt(scalarOf(type), value, false);
    unsigned n = lanes(type);
    if (!n) return v;
    std::vector<LLVMValueRef> parts(n, v);
    return LLVMConstVector(parts.data(), n);
}
// The same fold happens when the operands become constant only in the plugin's own passes (an unrolled loop's
// addsat(i, -i)): signed results came out as plain sums, and an unsigned one picking a private array element made a
// value read in the same iteration take its next one (i56, i63). The 32-bit add_sat and signed sub_sat calls left after
// the fold above are written out as an add or subtract, compares and selects; unsigned sub_sat was right and stays.
static unsigned expandSaturation(LLVMModuleRef module) {
    if (disabled("INTEL_LATE_SAT_FIX")) return 0;
    enum { kIntULT = 36, kIntSLT = 40 };
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        bool add = !strncmp(name, "air.add_sat.", 12), sub = !strncmp(name, "air.sub_sat.", 12);
        if ((!add && !sub) || (name[12] != 'u' && name[12] != 's') || name[13] != '.') continue;
        bool sign = name[12] == 's';
        if (sub && !sign) continue;
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
        for (LLVMValueRef call : calls) {
            if (!LLVMIsACallInst(call) || LLVMGetNumOperands(call) != 3 || LLVMGetOperand(call, 2) != f) continue;
            LLVMTypeRef type = LLVMTypeOf(call), scalar = scalarOf(type);
            if (LLVMGetTypeKind(scalar) != kTypeKindInteger || LLVMGetIntTypeWidth(scalar) != 32) continue;
            if (!b) b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef x = LLVMGetOperand(call, 0), y = LLVMGetOperand(call, 1), r;
            if (!sign) {  // the sum, or all ones where it wrapped (came out below x)
                LLVMValueRef s = LLVMBuildAdd(b, x, y, "");
                r = LLVMBuildSelect(b, LLVMBuildICmp(b, kIntULT, s, x, ""), splat32(type, 0xffffffffu), s, "");
            } else {  // overflow: the result's sign differs from both operands' (add), or from x's where x and y differ (sub)
                LLVMValueRef s = add ? LLVMBuildAdd(b, x, y, "") : LLVMBuildSub(b, x, y, ""), zero = LLVMConstNull(type);
                LLVMValueRef both = LLVMBuildAnd(b, LLVMBuildXor(b, x, s, ""), LLVMBuildXor(b, add ? y : x, add ? s : y, ""), "");
                LLVMValueRef limit = LLVMBuildSelect(b, LLVMBuildICmp(b, kIntSLT, x, zero, ""), splat32(type, 0x80000000u),
                                                     splat32(type, 0x7fffffffu), "");
                r = LLVMBuildSelect(b, LLVMBuildICmp(b, kIntSLT, both, zero, ""), limit, s, "");
            }
            LLVMReplaceAllUsesWith(call, r);
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- functions the plugin's library lacks or has wrong ------------------------------------------------------------------
// It has no reverse_bits, extract_bits or insert_bits of 64-bit values, nor rotate in vertex and fragment functions: the compiler service
// ended on the undefined reference. Nor does it have addsat and subsat of 8- and 16-bit values there: they came out as plain sums and
// differences, or didn't compile. (i108) Its signed 64-bit madsat takes a sum's low word for its sign, and its rhadd of the largest ulong
// with itself loses the carry. In vertex and fragment functions
// madsat of 8- and 16-bit values doesn't saturate either, their clz, ctz and popcount count 32 bits, hadd and rhadd of an int lose the
// sign, and subsat of a uint isn't saturated. (i110)
namespace missing {
struct Word64 {  // on scalar 64-bit values
    LLVMBuilderRef b;
    LLVMModuleRef module;
    LLVMTypeRef i32, i64;

    LLVMValueRef constant(unsigned long long value) const { return LLVMConstInt(i64, value, false); }
    LLVMValueRef widened(LLVMValueRef v) const { return LLVMTypeOf(v) == i64 ? v : LLVMBuildZExt(b, v, i64, ""); }
    LLVMValueRef shiftCount(LLVMValueRef v) const { return LLVMBuildAnd(b, v, constant(63), ""); }
    LLVMValueRef from64(LLVMValueRef v) const { return shiftCount(LLVMBuildSub(b, constant(64), v, "")); }
    LLVMValueRef unlessEmpty(LLVMValueRef bits, LLVMValueRef v) const {  // 0 for a field of 0 bits, whose shift by 64 isn't one
        enum { kIntEQ = 32 };
        return LLVMBuildSelect(b, LLVMBuildICmp(b, kIntEQ, bits, constant(0), ""), constant(0), v, "");
    }
    LLVMValueRef reverse(LLVMValueRef x) const {
        LLVMValueRef reverse32 = declared(module, "air.reverse_bits.i32", i32, i32), half = constant(32);
        LLVMValueRef low = LLVMBuildTrunc(b, x, i32, ""), high = LLVMBuildTrunc(b, LLVMBuildLShr(b, x, half, ""), i32, "");
        LLVMValueRef newLow = LLVMBuildCall(b, reverse32, &high, 1, ""), newHigh = LLVMBuildCall(b, reverse32, &low, 1, "");
        return LLVMBuildOr(b, LLVMBuildShl(b, LLVMBuildZExt(b, newHigh, i64, ""), half, ""), LLVMBuildZExt(b, newLow, i64, ""), "");
    }
    LLVMValueRef extract(LLVMValueRef x, LLVMValueRef offset, LLVMValueRef bits, bool isSigned) const {
        LLVMValueRef top = LLVMBuildShl(b, x, from64(LLVMBuildAdd(b, offset, bits, "")), "");
        return unlessEmpty(bits, isSigned ? LLVMBuildAShr(b, top, from64(bits), "") : LLVMBuildLShr(b, top, from64(bits), ""));
    }
    LLVMValueRef insert(LLVMValueRef base, LLVMValueRef field, LLVMValueRef offset, LLVMValueRef bits) const {
        LLVMValueRef mask = unlessEmpty(bits, LLVMBuildLShr(b, constant(~0ull), from64(bits), "")), by = shiftCount(offset);
        LLVMValueRef kept = LLVMBuildAnd(b, base, LLVMBuildNot(b, LLVMBuildShl(b, mask, by, ""), ""), "");
        return LLVMBuildOr(b, kept, LLVMBuildShl(b, LLVMBuildAnd(b, field, mask, ""), by, ""), "");
    }
    LLVMValueRef mulAddSaturated(LLVMValueRef x, LLVMValueRef y, LLVMValueRef addend) const {  // signed
        LLVMTypeRef both[2] = {i64, i64};
        LLVMValueRef mulHi = LLVMGetNamedFunction(module, "air.mul_hi.s.i64"), args[2] = {x, y};
        if (!mulHi) mulHi = LLVMAddFunction(module, "air.mul_hi.s.i64", LLVMFunctionType(i64, both, 2, 0));
        return signedMadSat(b, LLVMBuildMul(b, x, y, ""), LLVMBuildCall(b, mulHi, args, 2, ""), addend);
    }
    LLVMValueRef roundedHalfSum(LLVMValueRef x, LLVMValueRef y) const {  // unsigned
        LLVMValueRef one = constant(1), halves = LLVMBuildAdd(b, LLVMBuildLShr(b, x, one, ""), LLVMBuildLShr(b, y, one, ""), "");
        return LLVMBuildAdd(b, halves, LLVMBuildAnd(b, LLVMBuildOr(b, x, y, ""), one, ""), "");
    }
    LLVMValueRef rotate(LLVMValueRef x, LLVMValueRef by) const {
        return LLVMBuildOr(b, LLVMBuildShl(b, x, shiftCount(by), ""), LLVMBuildLShr(b, x, from64(shiftCount(by)), ""), "");
    }
};
struct Word32 {  // on scalar 8-, 16- and 32-bit values
    LLVMBuilderRef b;
    LLVMModuleRef module;
    LLVMTypeRef i32;
    bool isSigned;

    LLVMValueRef constant(long long value) const { return LLVMConstInt(i32, (unsigned long long)value, true); }
    LLVMValueRef widened(LLVMValueRef v) const { return isSigned ? LLVMBuildSExt(b, v, i32, "") : LLVMBuildZExt(b, v, i32, ""); }
    LLVMValueRef limited(LLVMValueRef sum, LLVMTypeRef type) const {  // a sum of narrow values to their type's range
        enum { kIntSGT = 38, kIntSLT = 40 };
        const int values = 1 << LLVMGetIntTypeWidth(type), least = isSigned ? -values / 2 : 0, most = least + values - 1;
        LLVMValueRef raised = LLVMBuildSelect(b, LLVMBuildICmp(b, kIntSLT, sum, constant(least), ""), constant(least), sum, "");
        return LLVMBuildTrunc(b, LLVMBuildSelect(b, LLVMBuildICmp(b, kIntSGT, raised, constant(most), ""), constant(most), raised, ""), type, "");
    }
    LLVMValueRef addSaturated(LLVMValueRef x, LLVMValueRef y) const { return limited(LLVMBuildAdd(b, widened(x), widened(y), ""), LLVMTypeOf(x)); }
    LLVMValueRef subtractSaturated(LLVMValueRef x, LLVMValueRef y) const {
        enum { kIntUGT = 34 };
        if (LLVMTypeOf(x) != i32) return limited(LLVMBuildSub(b, widened(x), widened(y), ""), LLVMTypeOf(x));
        return LLVMBuildSelect(b, LLVMBuildICmp(b, kIntUGT, x, y, ""), LLVMBuildSub(b, x, y, ""), constant(0), "");  // unsigned
    }
    LLVMValueRef mulAddSaturated(LLVMValueRef x, LLVMValueRef y, LLVMValueRef addend) const {
        enum { kIntUGT = 34 };
        LLVMTypeRef type = LLVMTypeOf(x);
        LLVMValueRef sum = LLVMBuildAdd(b, LLVMBuildMul(b, widened(x), widened(y), ""), widened(addend), "");
        if (isSigned) return limited(sum, type);
        LLVMValueRef most = constant((1 << LLVMGetIntTypeWidth(type)) - 1);  // the sum needs all 32 bits
        return LLVMBuildTrunc(b, LLVMBuildSelect(b, LLVMBuildICmp(b, kIntUGT, sum, most, ""), most, sum, ""), type, "");
    }
    LLVMValueRef halfSum(LLVMValueRef x, LLVMValueRef y, bool roundsUp) const {
        LLVMValueRef one = constant(1), halves = LLVMBuildAdd(b, LLVMBuildAShr(b, x, one, ""), LLVMBuildAShr(b, y, one, ""), "");
        LLVMValueRef lastBits = roundsUp ? LLVMBuildOr(b, x, y, "") : LLVMBuildAnd(b, x, y, "");
        return LLVMBuildAdd(b, halves, LLVMBuildAnd(b, lastBits, one, ""), "");
    }
    LLVMValueRef unsignedWord(LLVMValueRef x) const { return LLVMBuildZExt(b, x, i32, ""); }
    LLVMValueRef zeros(const char *name, LLVMValueRef word) const {  // air.clz.i32 or air.ctz.i32
        LLVMTypeRef i1 = LLVMInt1TypeInContext(LLVMGetModuleContext(module)), params[2] = {i32, i1};
        LLVMValueRef f = LLVMGetNamedFunction(module, name), args[2] = {word, LLVMConstInt(i1, 0, false)};
        if (!f) f = LLVMAddFunction(module, name, LLVMFunctionType(i32, params, 2, 0));
        return LLVMBuildCall(b, f, args, 2, "");
    }
    LLVMValueRef leadingZeros(LLVMValueRef x) const {
        const unsigned unused = 32 - LLVMGetIntTypeWidth(LLVMTypeOf(x));
        return LLVMBuildTrunc(b, LLVMBuildSub(b, zeros("air.clz.i32", unsignedWord(x)), constant(unused), ""), LLVMTypeOf(x), "");
    }
    LLVMValueRef trailingZeros(LLVMValueRef x) const {  // of 0: up to the bit above
        LLVMValueRef above = constant(1ll << LLVMGetIntTypeWidth(LLVMTypeOf(x)));
        return LLVMBuildTrunc(b, zeros("air.ctz.i32", LLVMBuildOr(b, unsignedWord(x), above, "")), LLVMTypeOf(x), "");
    }
    LLVMValueRef ones(LLVMValueRef x) const {
        LLVMValueRef word = unsignedWord(x);
        return LLVMBuildTrunc(b, LLVMBuildCall(b, declared(module, "air.popcount.i32", i32, i32), &word, 1, ""), LLVMTypeOf(x), "");
    }
};
enum Function { kNone, kReverse, kExtract, kInsert, kRotate, kAddSaturated, kSubtractSaturated, kMulAddSaturated, kHalfSum, kRoundedHalfSum, kLeadingZeros, kTrailingZeros, kOnes };
static Function function(const char *name) {
    static const struct { const char *prefix; Function function; } kFunctions[] = {
        {"air.reverse_bits.", kReverse}, {"air.extract_bits.", kExtract}, {"air.insert_bits.", kInsert}, {"air.rotate.", kRotate},
        {"air.add_sat.", kAddSaturated}, {"air.sub_sat.", kSubtractSaturated}, {"air.mad_sat.", kMulAddSaturated}, {"air.hadd.", kHalfSum},
        {"air.rhadd.", kRoundedHalfSum}, {"air.clz.", kLeadingZeros}, {"air.ctz.", kTrailingZeros}, {"air.popcount.", kOnes}};
    for (const auto &known : kFunctions)
        if (!strncmp(name, known.prefix, strlen(known.prefix))) return known.function;
    return kNone;
}
static bool isSigned(LLVMValueRef call) { return strstr(LLVMGetValueName(LLVMGetOperand(call, LLVMGetNumOperands(call) - 1)), ".s."); }
static bool isMissing(LLVMModuleRef module, Function function, LLVMValueRef call) {
    LLVMTypeRef type = LLVMTypeOf(call), scalar = scalarOf(type);
    const unsigned bits = LLVMGetTypeKind(scalar) == kTypeKindInteger ? LLVMGetIntTypeWidth(scalar) : 0;
    const bool isNarrow = bits == 8 || bits == 16;
    if (function == kReverse || function == kExtract || function == kInsert) return bits == 64;
    if (function == kMulAddSaturated && bits == 64) return isSigned(call);
    if (function == kRoundedHalfSum && bits == 64) return !isSigned(call);
    if (kernelOnly(module, callerOf(call))) return false;
    switch (function) {
        case kRotate: return bits == 64;
        case kSubtractSaturated: return isNarrow || (bits == 32 && !isSigned(call));
        case kHalfSum: case kRoundedHalfSum: return bits == 32 && isSigned(call) && !lanes(type);  // those of vectors are right
        default: return isNarrow;
    }
}
}  // namespace missing

static unsigned addMissingFunctions(LLVMModuleRef module) {
    if (disabled("INTEL_MISSING_FUNCTION_FIX")) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    std::vector<std::pair<LLVMValueRef, missing::Function>> calls;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const missing::Function function = missing::function(LLVMGetValueName(f));
        if (!function) continue;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef call = LLVMGetUser(u);
            if (LLVMIsACallInst(call) && LLVMGetOperand(call, LLVMGetNumOperands(call) - 1) == f && missing::isMissing(module, function, call))
                calls.push_back({call, function});
        }
    }
    if (calls.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    const missing::Word64 wide = {b, module, i32, LLVMInt64TypeInContext(context)};
    for (const auto &entry : calls) {
        LLVMValueRef call = entry.first;
        const missing::Function function = entry.second;
        LLVMPositionBuilderBefore(b, call);
        const missing::Word32 word = {b, module, i32, missing::isSigned(call)};
        LLVMTypeRef type = LLVMTypeOf(call);
        const unsigned n = lanes(type);
        LLVMValueRef result = n ? LLVMGetUndef(type) : nullptr;
        for (unsigned lane = 0; lane < (n ? n : 1); lane++) {
            LLVMValueRef index = LLVMConstInt(i32, lane, false);
            auto operand = [&](unsigned k) {  // the offset and number of bits are the same for all lanes
                LLVMValueRef v = LLVMGetOperand(call, k);
                return lanes(LLVMTypeOf(v)) ? LLVMBuildExtractElement(b, v, index, "") : v;
            };
            LLVMValueRef x = operand(0), r = nullptr;
            switch (function) {
                case missing::kReverse: r = wide.reverse(x); break;
                case missing::kExtract: r = wide.extract(x, wide.widened(operand(1)), wide.widened(operand(2)), word.isSigned); break;
                case missing::kInsert: r = wide.insert(x, operand(1), wide.widened(operand(2)), wide.widened(operand(3))); break;
                case missing::kRotate: r = wide.rotate(x, operand(1)); break;
                case missing::kAddSaturated: r = word.addSaturated(x, operand(1)); break;
                case missing::kSubtractSaturated: r = word.subtractSaturated(x, operand(1)); break;
                case missing::kMulAddSaturated:
                    r = LLVMTypeOf(x) == wide.i64 ? wide.mulAddSaturated(x, operand(1), operand(2)) : word.mulAddSaturated(x, operand(1), operand(2));
                    break;
                case missing::kHalfSum: r = word.halfSum(x, operand(1), false); break;
                case missing::kRoundedHalfSum: r = LLVMTypeOf(x) == wide.i64 ? wide.roundedHalfSum(x, operand(1)) : word.halfSum(x, operand(1), true); break;
                case missing::kLeadingZeros: r = word.leadingZeros(x); break;
                case missing::kTrailingZeros: r = word.trailingZeros(x); break;
                case missing::kOnes: r = word.ones(x); break;
                case missing::kNone: break;
            }
            result = n ? LLVMBuildInsertElement(b, result, r, index, "") : r;
        }
        LLVMReplaceAllUsesWith(call, result);
        LLVMInstructionEraseFromParent(call);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)calls.size();
}

// The library's pack_float_to_snorm10a2 and its half version put a negative value's sign bits over the fields above it, and pack a
// negative alpha as 0. Each field is packed on its own, and only its bits are kept; the negative alphas come from -alpha. (i111)
// Haswell's modules reach the pass manager twice, so the calls that pack one field are marked.
static unsigned packSignedFields(LLVMModuleRef module) {
    if (disabled("INTEL_SNORM_PACK_FIX")) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    static const char kMark[] = "legacymetal.packed_field";
    const unsigned mark = LLVMGetMDKindIDInContext(context, kMark, sizeof kMark - 1);
    LLVMValueRef marker = LLVMMDNodeInContext(context, nullptr, 0);
    std::vector<LLVMValueRef> calls;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (strncmp(LLVMGetValueName(f), "air.pack.snorm.rgb10a2.", 23)) continue;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u))
            if (LLVMValueRef user = LLVMGetUser(u); LLVMIsACallInst(user) && !LLVMGetMetadata(user, mark)) calls.push_back(user);
    }
    if (calls.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    for (LLVMValueRef call : calls) {
        LLVMPositionBuilderBefore(b, call);
        LLVMValueRef colour = LLVMGetOperand(call, 0), pack = LLVMGetOperand(call, 1);
        auto channel = [&](unsigned k) { return LLVMBuildExtractElement(b, colour, LLVMConstInt(i32, k, false), ""); };
        auto packedAlone = [&](LLVMValueRef value, unsigned k) {
            static const unsigned kFields[4] = {0x3ff, 0x3ffu << 10, 0x3ffu << 20, 3u << 30};
            LLVMValueRef alone = LLVMBuildInsertElement(b, LLVMConstNull(LLVMTypeOf(colour)), value, LLVMConstInt(i32, k, false), "");
            LLVMValueRef field = LLVMBuildCall(b, pack, &alone, 1, "");
            LLVMSetMetadata(field, mark, marker);
            return LLVMBuildAnd(b, field, LLVMConstInt(i32, kFields[k], false), "");
        };
        LLVMValueRef alpha = channel(3), minusAlpha = LLVMBuildFSub(b, LLVMConstNull(LLVMTypeOf(alpha)), alpha, "");
        LLVMValueRef packed = LLVMBuildSub(b, packedAlone(alpha, 3), packedAlone(minusAlpha, 3), "");
        for (unsigned k = 0; k < 3; k++) packed = LLVMBuildOr(b, packed, packedAlone(channel(k), k), "");
        LLVMReplaceAllUsesWith(call, packed);
        LLVMInstructionEraseFromParent(call);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)calls.size();
}

// ---- constexpr samplers of our own -----------------------------------------------------------------------------------
static LLVMValueRef constexprSampler(LLVMModuleRef module, const char *name, uint64_t word, LLVMTypeRef type) {
    LLVMValueRef state = LLVMGetNamedGlobal(module, name);
    if (!state) {
        LLVMContextRef context = LLVMGetModuleContext(module);
        LLVMTypeRef i64 = LLVMInt64TypeInContext(context);
        state = LLVMAddGlobalInAddressSpace(module, i64, name, 2);
        LLVMSetInitializer(state, LLVMConstInt(i64, word, false));
        LLVMSetGlobalConstant(state, 1);
        LLVMSetLinkage(state, 8 /* internal */);
        LLVMSetAlignment(state, 8);
        LLVMValueRef parts[2] = {LLVMMDStringInContext(context, "air.sampler_state", 17), state};
        LLVMAddNamedMetadataOperand(module, "air.sampler_states", LLVMMDNodeInContext(context, parts, 2));
    }
    return LLVMConstBitCast(state, type);
}

// ---- cube gathers: a sampler that keeps seamless addressing -----------------------------------------------------------
// LegacyMetalCompat/IntelSamplers.m gives nearest-filter samplers clamped cube addressing (integer cube textures with tiny faces
// sample as 0 with seamless addressing), but a gather's 2x2 footprint spans face edges and came back clamped there
// (i20). A gather doesn't filter and seamless addressing ignores the address modes, so cube gathers (color and depth,
// not compare) in vertex and fragment functions take a constexpr linear sampler instead, which item 30 leaves seamless.
// Constexpr samplers get clamped addressing for integer cubes only.
static unsigned linearCubeGathers(LLVMModuleRef module) {
    if (disabled("INTEL_CUBE_GATHER_SAMPLER_FIX") || runtimeNamesBound(module)) return 0;
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (strncmp(name, "air.gather_texture_cube.", 24) && strncmp(name, "air.gather_texture_cube_array.", 30) &&
            strncmp(name, "air.gather_depth_cube.", 22) && strncmp(name, "air.gather_depth_cube_array.", 28))
            continue;
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
        for (LLVMValueRef call : calls) {
            int n = LLVMGetNumOperands(call);
            if (!LLVMIsACallInst(call) || n < 3 || LLVMGetOperand(call, n - 1) != f) continue;
            LLVMValueRef sampler = LLVMGetOperand(call, 1);
            const bool isInteger = strstr(name, ".u.") || strstr(name, ".s.");
            if ((LLVMIsAConstant(sampler) && !isInteger) || kernelOnly(module, callerOf(call))) continue;  // kernels are right
            const uint64_t kLinear = 0x807bff0000080a49ull;  // the rest default
            LLVMSetOperand(call, 1, constexprSampler(module, "__air_sampler_state.cube_gather", kLinear, LLVMTypeOf(sampler)));
            fixed++;
        }
    }
    return fixed;
}

// ---- cube reads in vertex and fragment functions --------------------------------------------------------------------
// The driver describes a cube that a kernel reads to the hardware as a 2D array, but not one that a vertex or fragment function reads (i99), nor one
// that a kernel takes out of an array of cubes (i129). Gen7's plain read (ld) of a cube takes its three coordinates for a direction to choose the face,
// as floats, and then the two that aren't on the face's axis for the texel, as integers. So the axis gets 1.0 or -1.0, larger than any texel's bits are
// as a float.
// Haswell's modules reach the pass manager twice, so rewritten reads are marked. Textures with access::read_write are read another way,
// which takes the texel and the face as they are.
static bool readsWritable(LLVMValueRef read) {  // the last argument: access::sample 0, read 1, read_write 3
    LLVMValueRef access = LLVMGetOperand(read, LLVMGetNumArgOperands(read) - 1);
    return LLVMIsAConstantInt(access) && LLVMConstIntGetZExtValue(access) == 3;
}
static bool convertsHandle(LLVMValueRef v) {  // the plugin and copies of structs take some handles through a number
    enum { kOpPtrToInt = 39 };
    const int opcode = LLVMIsAInstruction(v) ? (int)LLVMGetInstructionOpcode(v) : 0;
    return opcode == kOpPtrToInt || opcode == kOpIntToPtr;
}
static bool isElementOfArray(LLVMValueRef texture) {  // not a member of an argument buffer, which the plugin makes an argument of its own
    enum { kPrivateMemory = 0 };
    while (convertsHandle(texture)) texture = LLVMGetOperand(texture, 0);
    return LLVMIsALoadInst(texture) && LLVMGetPointerAddressSpace(LLVMTypeOf(LLVMGetOperand(texture, 0))) == kPrivateMemory;
}
static bool readsFlatCube(LLVMModuleRef module, LLVMValueRef read) {
    return kernelOnly(module, callerOf(read)) && !isElementOfArray(LLVMGetOperand(read, 0));
}
static unsigned cubeReads(LLVMModuleRef module) {
    if (disabled("INTEL_CUBE_READ_FIX") || runtimeNamesBound(module)) return 0;
    enum { kIntEQ = 32 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), i1 = LLVMInt1TypeInContext(context);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    auto constant = [&](unsigned value) { return LLVMConstInt(i32, value, false); };
    static const char kMark[] = "legacymetal.cube_direction";
    unsigned mark = LLVMGetMDKindIDInContext(context, kMark, sizeof kMark - 1);
    LLVMValueRef marker = LLVMMDNodeInContext(context, nullptr, 0);
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        const bool isDepth = !strncmp(name, "air.read_depth_cube.", 20);
        if (!isDepth && strncmp(name, "air.read_texture_cube.", 22)) continue;
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
        for (LLVMValueRef call : calls) {  // texture, [i32,] coordinates, face, level, i32
            const unsigned coordinates = isDepth ? 2 : 1, face = coordinates + 1;
            if (!LLVMIsACallInst(call) || LLVMGetNumOperands(call) != (int)face + 4 || LLVMGetOperand(call, face + 3) != f || readsWritable(call) || readsFlatCube(module, call) ||
                LLVMTypeOf(LLVMGetOperand(call, coordinates)) != LLVMVectorType(i32, 2) || LLVMGetMetadata(call, mark))
                continue;
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef texel = LLVMGetOperand(call, coordinates), side = LLVMGetOperand(call, face);
            LLVMValueRef x = LLVMBuildExtractElement(b, texel, constant(0), ""), y = LLVMBuildExtractElement(b, texel, constant(1), "");
            LLVMValueRef axis = LLVMBuildLShr(b, side, constant(1), ""), isNegative = LLVMBuildTrunc(b, side, i1, "");
            LLVMValueRef onX = LLVMBuildICmp(b, kIntEQ, axis, constant(0), ""), onY = LLVMBuildICmp(b, kIntEQ, axis, constant(1), "");
            LLVMValueRef one = LLVMBuildSelect(b, isNegative, constant(0xbf800000), constant(0x3f800000), "");
            LLVMValueRef first = LLVMBuildSelect(b, onX, one, x, ""), second = LLVMBuildSelect(b, onY, one, y, "");
            LLVMValueRef third = LLVMBuildSelect(b, onX, x, LLVMBuildSelect(b, onY, y, one, ""), "");
            LLVMValueRef direction = LLVMBuildInsertElement(b, LLVMGetUndef(LLVMTypeOf(texel)), first, constant(0), "");
            LLVMSetOperand(call, coordinates, LLVMBuildInsertElement(b, direction, second, constant(1), ""));
            LLVMSetOperand(call, face, third);
            LLVMSetMetadata(call, mark, marker);
            fixed++;
        }
    }
    LLVMDisposeBuilder(b);
    return fixed;
}

// The level of a read of a read_write texture goes into the upper half of the texel's x, which readsOfWritableTextures takes apart in the IGIL text
// (i118). Textures are up to 16384 texels wide; a coordinate or level above 65535 becomes 65535, still outside. A module whose reads are all at
// level 0 stays as it is. Haswell's modules reach the pass manager twice, so the module is marked.
static bool isLevelZero(LLVMValueRef level) { return LLVMIsAConstantInt(level) && !LLVMConstIntGetZExtValue(level); }
static int bindingOf(LLVMModuleRef module, LLVMValueRef texture) {
    if (!LLVMIsAArgument(texture)) return -1;
    LLVMValueRef function = LLVMGetParamParent(texture);
    unsigned position = 0;
    while (LLVMGetParam(function, position) != texture) position++;
    return textureBinding(module, function, position);
}
static unsigned describeWritableReads(LLVMModuleRef module) {
    static const char kMark[] = "legacymetal.read_levels";
    if (LLVMGetNamedMetadataNumOperands(module, kMark)) return 0;
    writableReads = {};
    if (runtimeNamesBound(module)) return 0;
    std::vector<LLVMValueRef> reads;  // texture, texel, [face,] [layer,] level, access
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const std::string name = LLVMGetValueName(f);
        static const std::string kRead = "air.read_texture_";
        if (name.compare(0, kRead.size(), kRead)) continue;
        const std::string type = name.substr(kRead.size(), name.find('.', kRead.size()) - kRead.size());
        if (type != "2d" && type != "2d_array" && type != "3d" && type != "cube" && type != "cube_array") continue;
        for (LLVMUseRef use = LLVMGetFirstUse(f); use; use = LLVMGetNextUse(use)) {
            LLVMValueRef call = LLVMGetUser(use);
            if (!LLVMIsACallInst(call) || LLVMGetCalledValue(call) != f || LLVMGetNumArgOperands(call) < 4 || !readsWritable(call)) continue;
            reads.push_back(call);
            if (type == "cube") writableReads.cubes.insert(bindingOf(module, LLVMGetOperand(call, 0)));
            if (type == "cube_array") writableReads.cubeArrays.insert(bindingOf(module, LLVMGetOperand(call, 0)));
        }
    }
    auto levelOf = [](LLVMValueRef call) { return LLVMGetNumArgOperands(call) - 2; };
    if (disabled("INTEL_READ_LEVEL_FIX") || std::all_of(reads.begin(), reads.end(), [&](LLVMValueRef call) { return isLevelZero(LLVMGetOperand(call, levelOf(call))); })) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    LLVMValueRef first = LLVMConstInt(i32, 0, false), most = LLVMConstInt(i32, 0xffff, false);
    auto upTo16Bits = [&](LLVMValueRef value) { return LLVMBuildSelect(b, LLVMBuildICmp(b, 34 /* UGT */, value, most, ""), most, value, ""); };
    for (LLVMValueRef call : reads) {
        LLVMPositionBuilderBefore(b, call);
        LLVMValueRef texel = LLVMGetOperand(call, 1), level = upTo16Bits(LLVMGetOperand(call, levelOf(call)));
        LLVMValueRef x = upTo16Bits(LLVMBuildExtractElement(b, texel, first, ""));
        LLVMValueRef both = LLVMBuildOr(b, x, LLVMBuildShl(b, level, LLVMConstInt(i32, 16, false), ""), "");
        LLVMSetOperand(call, 1, LLVMBuildInsertElement(b, texel, both, first, ""));
        LLVMSetOperand(call, levelOf(call), first);
    }
    LLVMDisposeBuilder(b);
    LLVMAddNamedMetadataOperand(module, kMark, LLVMMDNodeInContext(context, &first, 1));
    writableReads.carryLevels = true;
    return (unsigned)reads.size();
}

static bool isReadInKernel(LLVMValueRef texture) {
    for (LLVMUseRef u = LLVMGetFirstUse(texture); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        const std::string name = LLVMIsACallInst(user) ? calledName(user) : "";
        const bool isCubeRead = !name.compare(0, 21, "air.read_texture_cube") || !name.compare(0, 19, "air.read_depth_cube");
        if (isCubeRead && LLVMGetOperand(user, 0) == texture && !readsWritable(user)) return true;
        if (convertsHandle(user) && isReadInKernel(user)) return true;
    }
    return false;
}
static unsigned noteFlatCubes(LLVMModuleRef module) {  // for markFlatCubesOfArgumentBuffers
    flatCubes.clear();
    forEachEntryPoint(module, [&](const EntryPoint &entry) {
        LLVMValueRef function = entry.function();
        if (entry.operands.size() < 3 || !function || !isEntry(module, "air.kernel", function)) return;
        for (LLVMValueRef description : metadataOperands(entry.operands[2])) {
            const std::vector<LLVMValueRef> fields = metadataOperands(description);
            if (fields.size() < 5 || !isString(fields[1], "air.texture")) continue;
            const unsigned position = (unsigned)metadataInt(fields[0]);
            if (position >= LLVMCountParams(function) || !isReadInKernel(LLVMGetParam(function, position))) continue;
            const bool isInArgumentBuffer = std::any_of(fields.begin() + 2, fields.end(), [](LLVMValueRef field) { return isString(field, "air.emulation_argument"); });
            flatCubes.push_back({textureBinding(module, function, position), isInArgumentBuffer});
        }
    });
    return 0;
}

// The plain read has no place for a cube array's layer: it always read the first cube (i107). A sample has, so these reads become samples
// at the texel's center, with a nearest filter and the level given.
static unsigned cubeArrayReads(LLVMModuleRef module) {
    if (disabled("INTEL_CUBE_READ_FIX") || runtimeNamesBound(module)) return 0;
    enum { kIntEQ = 32 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), i1 = LLVMInt1TypeInContext(context), f32 = LLVMFloatTypeInContext(context);
    LLVMTypeRef float3 = LLVMVectorType(f32, 3);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    auto constant = [&](unsigned value) { return LLVMConstInt(i32, value, false); };
    unsigned fixed = 0;
    std::vector<LLVMValueRef> reads;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (!strncmp(name, "air.read_texture_cube_array.", 28) || !strncmp(name, "air.read_depth_cube_array.", 26)) reads.push_back(f);
    }
    LLVMTypeRef sampler = LLVMGetTypeByName(module, "struct._sampler_t");
    if (!sampler) sampler = LLVMStructCreateNamed(context, "struct._sampler_t");
    for (LLVMValueRef read : reads) {
        const std::string name = LLVMGetValueName(read);
        const bool isDepth = !name.compare(0, 15, "air.read_depth_");
        const char *const type = isDepth ? "depth_cube_array" : "texture_cube_array";
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(read); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
        for (LLVMValueRef call : calls) {  // texture, [i32,] texel, face, layer, level, i32
            const unsigned texel = isDepth ? 2 : 1;
            if (!LLVMIsACallInst(call) || LLVMGetNumOperands(call) != (int)texel + 6 || LLVMGetOperand(call, texel + 5) != read || readsWritable(call) ||
                readsFlatCube(module, call))
                continue;
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef texture = LLVMGetOperand(call, 0), side = LLVMGetOperand(call, texel + 1), layer = LLVMGetOperand(call, texel + 2);
            LLVMValueRef level = LLVMGetOperand(call, texel + 3), size = textureSize(b, module, texture, type, 0, level);
            LLVMValueRef onFace[2], back[2];  // from -1 to 1
            for (unsigned i = 0; i < 2; i++) {
                LLVMValueRef center = LLVMBuildFAdd(b, LLVMBuildUIToFP(b, LLVMBuildExtractElement(b, LLVMGetOperand(call, texel), constant(i), ""), f32, ""), LLVMConstReal(f32, 0.5), "");
                onFace[i] = LLVMBuildFSub(b, LLVMBuildFDiv(b, LLVMBuildFAdd(b, center, center, ""), size, ""), LLVMConstReal(f32, 1), "");
                back[i] = LLVMBuildFSub(b, LLVMConstReal(f32, 0), onFace[i], "");
            }
            LLVMValueRef axis = LLVMBuildLShr(b, side, constant(1), ""), isNegative = LLVMBuildTrunc(b, side, i1, "");
            LLVMValueRef onX = LLVMBuildICmp(b, kIntEQ, axis, constant(0), ""), onY = LLVMBuildICmp(b, kIntEQ, axis, constant(1), "");
            auto either = [&](LLVMValueRef ifNegative, LLVMValueRef otherwise) { return LLVMBuildSelect(b, isNegative, ifNegative, otherwise, ""); };
            LLVMValueRef one = either(LLVMConstReal(f32, -1), LLVMConstReal(f32, 1));
            LLVMValueRef parts[3] = {  // the faces' own directions, from the Metal specification
                LLVMBuildSelect(b, onX, one, LLVMBuildSelect(b, onY, onFace[0], either(back[0], onFace[0]), ""), ""),
                LLVMBuildSelect(b, onY, one, back[1], ""),
                LLVMBuildSelect(b, onX, either(onFace[0], back[0]), LLVMBuildSelect(b, onY, either(back[1], onFace[1]), one, ""), "")};
            LLVMValueRef direction = LLVMGetUndef(float3);
            for (unsigned i = 0; i < 3; i++) direction = LLVMBuildInsertElement(b, direction, parts[i], constant(i), "");
            const std::string wanted = "air.sample_" + name.substr(strlen("air.read_"));
            const uint64_t kNearestLevel = 0x807bff0000082049ull;  // mip_filter::nearest, the rest default
            std::vector<LLVMValueRef> arguments = {texture, constexprSampler(module, "__air_sampler_state.cube_read", kNearestLevel, LLVMPointerType(sampler, 2))};
            if (isDepth) arguments.push_back(LLVMGetOperand(call, 1));
            arguments.insert(arguments.end(), {direction, layer, LLVMConstInt(i1, 1, false), LLVMBuildUIToFP(b, level, f32, ""), constant(0)});
            LLVMValueRef sample = LLVMGetNamedFunction(module, wanted.c_str());
            if (!sample) {
                std::vector<LLVMTypeRef> types;
                for (LLVMValueRef argument : arguments) types.push_back(LLVMTypeOf(argument));
                sample = LLVMAddFunction(module, wanted.c_str(), LLVMFunctionType(LLVMTypeOf(call), types.data(), (unsigned)types.size(), 0));
            }
            LLVMReplaceAllUsesWith(call, LLVMBuildCall(b, sample, arguments.data(), (unsigned)arguments.size(), ""));
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    LLVMDisposeBuilder(b);
    return fixed;
}

// ---- constexpr samplers from newer front ends ----------------------------------------------------------------------
// Xcode 26's front end (metalfe-32023.850) writes a constexpr sampler as a [2 x i64] constant (the second word 0, bit
// 63 of the first clear); the runtime compiler that goes with the 3802 back end writes one i64, the same word with bit
// 63 set. IGILInlineSamplerLowering dereferences null on the array and kills MTLCompilerService (iMovie's viewer stays
// black; i05). Such globals become that i64; their uses and the sampler-state metadata go to it.
extern "C" void *valueAsMetadata(LLVMValueRef value) asm("__ZN4llvm15ValueAsMetadata3getEPNS_5ValueE");

static unsigned fixSamplerStateWords(LLVMModuleRef module) {
    if (disabled("INTEL_SAMPLER_STATE_FIX")) return 0;
    enum { kArrayKind = 11 };  // LLVMTypeKind
    std::vector<LLVMValueRef> states(LLVMGetNamedMetadataNumOperands(module, "air.sampler_states"));
    if (states.empty()) return 0;
    LLVMGetNamedMetadataOperands(module, "air.sampler_states", states.data());
    LLVMTypeRef i64 = LLVMInt64TypeInContext(LLVMGetModuleContext(module));
    unsigned fixed = 0;
    for (LLVMValueRef state : states) {  // !{!"air.sampler_state", [2 x i64] addrspace(2)* @__air_sampler_state}
        std::vector<LLVMValueRef> parts = metadataOperands(state);
        void *node = metadataOf(state);
        if (parts.size() != 2 || !isString(parts[0], "air.sampler_state") || !node) continue;
        LLVMValueRef global = parts[1] ? LLVMIsAGlobalVariable(parts[1]) : nullptr;
        LLVMValueRef words = global ? LLVMGetInitializer(global) : nullptr;
        LLVMTypeRef type = words ? LLVMTypeOf(words) : nullptr;
        bool zero = words && LLVMIsAConstantAggregateZero(words);  // a state with every field 0 is a zeroinitializer
        if (!type || LLVMGetTypeKind(type) != kArrayKind || LLVMGetArrayLength(type) != 2 || LLVMGetElementType(type) != i64 ||
            !(zero || LLVMIsAConstantDataArray(words)))
            continue;
        uint64_t first = zero ? 0 : LLVMConstIntGetZExtValue(LLVMGetElementAsConstant(words, 0));
        uint64_t second = zero ? 0 : LLVMConstIntGetZExtValue(LLVMGetElementAsConstant(words, 1));
        if (second && logging()) fprintf(stderr, "[inteltex] sampler state: second word 0x%llx not representable, dropped\n", (unsigned long long)second);
        std::string name = LLVMGetValueName(global);
        LLVMValueRef word = LLVMAddGlobalInAddressSpace(module, i64, (name + ".word").c_str(), LLVMGetPointerAddressSpace(LLVMTypeOf(global)));
        LLVMSetInitializer(word, LLVMConstInt(i64, first | 1ull << 63, false));
        LLVMSetGlobalConstant(word, 1);
        LLVMSetLinkage(word, LLVMGetLinkage(global));
        LLVMSetAlignment(word, 8);
        mdNodeReplaceOperand(node, 1, valueAsMetadata(word));
        LLVMReplaceAllUsesWith(global, LLVMConstBitCast(word, LLVMTypeOf(global)));
        LLVMDeleteGlobal(global);
        LLVMSetValueName(word, name.c_str());
        fixed++;
    }
    return fixed;
}

// ---- explicit LODs in compute kernels ------------------------------------------------------------------------------
// Samplers in compute kernels on Haswell and Ivy Bridge blend between mip levels only in the middle quarter of each
// step (level n + f reads n for f <= 0.375, n + 1 for f >= 0.625); vertex and fragment functions blend over the whole
// step (s19). An explicit level with a fraction becomes n + 0.375 + f / 4, which gives weight f; whole levels and
// gradients are left alone. Modules can reach the pass manager twice, so remapped calls are marked
// (!intel.level_remapped).

static unsigned remapComputeLevels(LLVMModuleRef module) {
    if (disabled("INTEL_COMPUTE_TRILINEAR_FIX") || !LLVMGetNamedMetadataNumOperands(module, "air.kernel")) return 0;
    enum { kRealOEQ = 1, kRealOGT = 2 };  // LLVMRealPredicate
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), f32 = LLVMFloatTypeInContext(context);
    static const char kMark[] = "intel.level_remapped";
    unsigned mark = LLVMGetMDKindIDInContext(context, kMark, sizeof kMark - 1);
    LLVMValueRef marker = LLVMMDNodeInContext(context, nullptr, 0);
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (strncmp(name, "air.sample_", 11) || strstr(name, "_grad")) continue;
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
        for (LLVMValueRef call : calls) {
            int n = LLVMGetNumOperands(call);  // arguments (..., i1 level flag, float level or bias, i32), then the callee
            if (!LLVMIsACallInst(call) || n < 5 || LLVMGetOperand(call, n - 1) != f || LLVMGetMetadata(call, mark)) continue;
            LLVMValueRef flag = LLVMGetOperand(call, n - 4), level = LLVMGetOperand(call, n - 3);
            if (!LLVMIsAConstantInt(flag) || LLVMConstIntGetZExtValue(flag) != 1 || LLVMTypeOf(level) != f32) continue;
            LLVMValueRef mapped;
            if (LLVMIsAConstantFP(level)) {
                int lossy = 0;
                double l = LLVMConstRealGetDouble(level, &lossy), whole = floor(l);
                if (l == whole) continue;
                mapped = LLVMConstReal(f32, whole + 0.375 + (l - whole) * 0.25);
            } else {
                if (!b) b = LLVMCreateBuilderInContext(context);
                LLVMPositionBuilderBefore(b, call);
                LLVMValueRef truncated = LLVMBuildSIToFP(b, LLVMBuildFPToSI(b, level, i32, ""), f32, "");
                LLVMValueRef whole = LLVMBuildSelect(b, LLVMBuildFCmp(b, kRealOGT, truncated, level, ""),
                                                     LLVMBuildFSub(b, truncated, LLVMConstReal(f32, 1.0), ""), truncated, "");  // floor
                LLVMValueRef fraction = LLVMBuildFSub(b, level, whole, "");
                LLVMValueRef middle = LLVMBuildFAdd(b, LLVMBuildFAdd(b, whole, LLVMConstReal(f32, 0.375), ""),
                                                    LLVMBuildFMul(b, fraction, LLVMConstReal(f32, 0.25), ""), "");
                mapped = LLVMBuildSelect(b, LLVMBuildFCmp(b, kRealOEQ, fraction, LLVMConstReal(f32, 0.0), ""), level, middle, "");
            }
            LLVMSetOperand(call, n - 3, mapped);
            LLVMSetMetadata(call, mark, marker);
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- threadgroup bools ---------------------------------------------------------------------------------------------
// LLVM shrinks a threadgroup bool to an i1 global, and the back end can't select i1 loads and stores in threadgroup
// memory ("Cannot select" aborts MTLCompilerService; a10). Such globals become i8, accessed volatile, or the back
// end's GlobalOpt shrinks them back to i1.

static unsigned widenThreadgroupBools(LLVMModuleRef module) {
    if (disabled("INTEL_THREADGROUP_BOOL_FIX")) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i1 = LLVMInt1TypeInContext(context), i8 = LLVMInt8TypeInContext(context);
    std::vector<LLVMValueRef> globals;
    for (LLVMValueRef g = LLVMGetFirstGlobal(module); g; g = LLVMGetNextGlobal(g))
        if (LLVMGetPointerAddressSpace(LLVMTypeOf(g)) == 3 && LLVMGetElementType(LLVMTypeOf(g)) == i1) globals.push_back(g);
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef g : globals) {
        std::vector<LLVMValueRef> users;
        bool plain = true;  // only loads from it and stores to it
        for (LLVMUseRef u = LLVMGetFirstUse(g); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            if (LLVMIsALoadInst(user) || (LLVMIsAStoreInst(user) && LLVMGetOperand(user, 1) == g && LLVMGetOperand(user, 0) != g)) users.push_back(user);
            else plain = false;
        }
        if (!plain) continue;
        std::string name = LLVMGetValueName(g);
        LLVMValueRef wide = LLVMAddGlobalInAddressSpace(module, i8, (name + ".i8").c_str(), 3);
        LLVMValueRef init = LLVMGetInitializer(g);
        LLVMSetInitializer(wide, init && LLVMIsAConstantInt(init) ? LLVMConstInt(i8, LLVMConstIntGetZExtValue(init), false) : LLVMGetUndef(i8));
        LLVMSetLinkage(wide, LLVMGetLinkage(g));
        LLVMSetAlignment(wide, 1);
        if (!b) b = LLVMCreateBuilderInContext(context);
        for (LLVMValueRef user : users) {
            LLVMPositionBuilderBefore(b, user);
            if (LLVMIsALoadInst(user)) {
                // != 0 rather than a truncation, which the DAG combiner turns back into an i1 load
                LLVMValueRef load = LLVMBuildLoad(b, wide, "");
                LLVMSetVolatile(load, 1);
                LLVMValueRef value = LLVMBuildICmp(b, 33 /* LLVMIntNE */, load, LLVMConstInt(i8, 0, false), "");
                LLVMReplaceAllUsesWith(user, value);
            } else {
                LLVMSetVolatile(LLVMBuildStore(b, LLVMBuildZExt(b, LLVMGetOperand(user, 0), i8, ""), wide), 1);
            }
            LLVMInstructionEraseFromParent(user);
        }
        LLVMDeleteGlobal(g);
        LLVMSetValueName(wide, name.c_str());
        fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- threadgroup atomics that only ever hold constants -------------------------------------------------------------
// The back end turns relaxed threadgroup atomics into plain loads and stores before its GlobalOpt, which then shrinks an
// atomic only ever stored constants to an i1 it can't store ("Cannot select ... Constant:i1", i86). A volatile read of it
// at the start of each function that stores to it keeps GlobalOpt off it; the atomics themselves stay.

enum { kThreadgroupAddressSpace = 3, kMaxConstantExprDepth = 8 };
static LLVMValueRef threadgroupGlobalUnder(LLVMValueRef pointer) {  // the global a constant GEP / bitcast chain starts at
    for (int depth = 0; pointer && depth < kMaxConstantExprDepth; depth++) {
        if (LLVMIsAGlobalVariable(pointer))
            return LLVMGetPointerAddressSpace(LLVMTypeOf(pointer)) == kThreadgroupAddressSpace ? pointer : nullptr;
        if (!LLVMIsAConstantExpr(pointer) || LLVMGetNumOperands(pointer) < 1) return nullptr;
        pointer = LLVMGetOperand(pointer, 0);
    }
    return nullptr;
}
static bool isThreadgroupAtomicStore(LLVMValueRef inst) {
    static const char kAtomicStorePrefix[] = "air.atomic.local.store.";
    LLVMValueRef callee = LLVMIsACallInst(inst) ? LLVMGetCalledValue(inst) : nullptr;
    const char *name = callee ? LLVMGetValueName(callee) : nullptr;
    return name && !strncmp(name, kAtomicStorePrefix, sizeof kAtomicStorePrefix - 1);
}
struct ThreadgroupAtomicStore { LLVMValueRef global, function, pointer; };
static unsigned pinConstantThreadgroupAtomics(LLVMModuleRef module) {
    if (disabled("INTEL_THREADGROUP_ATOMIC_FIX")) return 0;
    std::map<LLVMValueRef, bool> storesOnlyConstants;
    std::vector<ThreadgroupAtomicStore> stores;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (!isThreadgroupAtomicStore(inst)) continue;
                LLVMValueRef pointer = LLVMGetOperand(inst, 0), global = threadgroupGlobalUnder(pointer);
                if (!global || !LLVMIsAConstantExpr(pointer)) continue;
                bool constant = LLVMIsAConstantInt(LLVMGetOperand(inst, 1)) != nullptr;
                auto known = storesOnlyConstants.find(global);
                storesOnlyConstants[global] = (known == storesOnlyConstants.end() || known->second) && constant;
                stores.push_back({global, f, pointer});
            }
    LLVMBuilderRef b = nullptr;
    std::set<std::pair<LLVMValueRef, LLVMValueRef>> pinned;  // (function, global)
    for (const ThreadgroupAtomicStore &store : stores) {
        if (!storesOnlyConstants[store.global] || !pinned.insert({store.function, store.global}).second) continue;
        LLVMValueRef first = LLVMGetFirstInstruction(LLVMGetFirstBasicBlock(store.function));
        if (!b) b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
        LLVMPositionBuilderBefore(b, first);
        LLVMSetVolatile(LLVMBuildLoad(b, store.pointer, ""), 1);
    }
    if (b) LLVMDisposeBuilder(b);
    return (unsigned)pinned.size();
}

// ---- float3 vertex and fragment inputs -------------------------------------------------------------------------------
// The back end drops the move of a float3 vertex input into a register when a component is copied straight to an
// output (`out.o = in.a.y` read 0 or garbage; i06), and in fragment functions a float3 input's z given straight to
// sample_compare as the reference compares with its x (i09); ANGLE writes both. Each <3 x float> parameter of a vertex
// or fragment function goes through air.fast_fmax(a, a) first, exact even for NaN, which makes the back end load it.
// Only before the plugin binds air.* calls to its runtime library (runtimeNamesBound).
// Whether the plugin has already turned the module's air.* calls into the runtime library's air_* functions (a later
// pass-manager run on the same module): air.* calls added then are never resolved and crash the back end.
static bool runtimeNamesBound(LLVMModuleRef module) {
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        if (!strncmp(LLVMGetValueName(f), "air_", 4)) return true;
    return false;
}

static unsigned fixFloat3Inputs(LLVMModuleRef module) {
    if (runtimeNamesBound(module)) return 0;
    std::vector<LLVMValueRef> entryFunctions;
    for (const char *list : {"air.vertex", "air.fragment"}) {
        if (disabled(!strcmp(list, "air.vertex") ? "INTEL_VERTEX_FLOAT3_FIX" : "INTEL_FRAGMENT_FLOAT3_FIX")) continue;
        std::vector<LLVMValueRef> entries(LLVMGetNamedMetadataNumOperands(module, list));
        if (!entries.empty()) LLVMGetNamedMetadataOperands(module, list, entries.data());
        entryFunctions.insert(entryFunctions.end(), entries.begin(), entries.end());
    }
    if (entryFunctions.empty()) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef f32 = LLVMFloatTypeInContext(context), v3f32 = LLVMVectorType(f32, 3);
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef node : entryFunctions) {
        std::vector<LLVMValueRef> parts = metadataOperands(node);
        LLVMValueRef function = parts.empty() ? nullptr : parts[0];
        if (!function || LLVMIsDeclaration(function) || !LLVMGetFirstBasicBlock(function)) continue;
        LLVMValueRef first = LLVMGetFirstInstruction(LLVMGetFirstBasicBlock(function));
        if (!first) continue;
        for (unsigned p = 0; p < LLVMCountParams(function); p++) {
            LLVMValueRef param = LLVMGetParam(function, p);
            if (LLVMTypeOf(param) != v3f32 || !LLVMGetFirstUse(param)) continue;
            std::vector<LLVMValueRef> users;
            bool done = false;
            for (LLVMUseRef u = LLVMGetFirstUse(param); u; u = LLVMGetNextUse(u)) {
                LLVMValueRef user = LLVMGetUser(u);
                const char *callee = LLVMIsACallInst(user) ? LLVMGetValueName(LLVMGetOperand(user, LLVMGetNumOperands(user) - 1)) : "";
                if ((!strcmp(callee, "air.fast_fmax.v3f32") || !strcmp(callee, "air_fast_fmax_v3f32")) &&
                    LLVMGetOperand(user, 0) == param && LLVMGetOperand(user, 1) == param)
                    done = true;  // this module's second pass
                else users.push_back(user);
            }
            if (done) continue;
            LLVMValueRef fmax = LLVMGetNamedFunction(module, "air.fast_fmax.v3f32");
            LLVMTypeRef params[2] = {v3f32, v3f32};
            if (!fmax) fmax = LLVMAddFunction(module, "air.fast_fmax.v3f32", LLVMFunctionType(v3f32, params, 2, 0));
            if (!b) b = LLVMCreateBuilderInContext(context);
            LLVMPositionBuilderBefore(b, first);
            LLVMValueRef args[2] = {param, param};
            LLVMValueRef read = LLVMBuildCall(b, fmax, args, 2, "");
            for (LLVMValueRef user : users)
                for (int i = 0; i < LLVMGetNumOperands(user); i++)
                    if (LLVMGetOperand(user, i) == param) LLVMSetOperand(user, i, read);
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- get_num_samples ------------------------------------------------------------------------------------------------
// get_num_samples() returns 1 in a fragment function that takes a buffer argument, at any sample count, which broke
// ANGLE's alpha-to-coverage emulation (i10). A render pipeline's sample count is fixed at compile time and the module
// carries it (!air.state !{!"msaaLevel", i32 N}): the calls become that constant.
static unsigned foldNumSamples(LLVMModuleRef module) {
    LLVMValueRef f = LLVMGetNamedFunction(module, "air.get_num_samples.i32");
    if (disabled("INTEL_NUM_SAMPLES_FIX") || !f || !LLVMGetFirstUse(f)) return 0;
    int samples = 0;
    std::vector<LLVMValueRef> states(LLVMGetNamedMetadataNumOperands(module, "air.state"));
    if (!states.empty()) LLVMGetNamedMetadataOperands(module, "air.state", states.data());
    for (LLVMValueRef state : states) {
        std::vector<LLVMValueRef> parts = metadataOperands(state);
        if (parts.size() == 2 && isString(parts[0], "msaaLevel") && LLVMIsAConstantInt(parts[1]))
            samples = (int)LLVMConstIntGetZExtValue(parts[1]);
    }
    if (samples < 1 || samples > 16) return 0;
    std::vector<LLVMValueRef> calls;
    for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) calls.push_back(LLVMGetUser(u));
    unsigned fixed = 0;
    for (LLVMValueRef call : calls) {
        if (!LLVMIsACallInst(call) || LLVMGetOperand(call, LLVMGetNumOperands(call) - 1) != f) continue;
        LLVMReplaceAllUsesWith(call, LLVMConstInt(LLVMTypeOf(call), samples, false));
        LLVMInstructionEraseFromParent(call);
        fixed++;
    }
    return fixed;
}

// ---- dynamically indexed private arrays ----------------------------------------------------------------------------
// In vertex and fragment functions the back end addresses a dynamically indexed private array two ways (constant-offset
// stores by byte address in raw scratch, variable-index accesses as x0[i].x), so elements written one way and read the
// other came back 0 or stale (i07, i34). Variable-index loads and stores into an array of at most 16 numbers or vectors
// become accesses at every constant index plus selects (out of range: the last element read, nothing stored), for the
// whole array or none of it, since one access left as it was is the mix this works around (i44).

static LLVMValueRef allocaBase(LLVMValueRef pointer) {  // the alloca a pointer is derived from by GEPs and bitcasts, or null
    for (int depth = 0; pointer && depth < 8; depth++) {
        if (LLVMIsAAllocaInst(pointer)) return pointer;
        if (LLVMIsAGetElementPtrInst(pointer) || LLVMIsABitCastInst(pointer)) pointer = LLVMGetOperand(pointer, 0);
        else return nullptr;
    }
    return nullptr;
}

// Whether a private array is only ever loaded and stored through GEPs and bitcasts of it (and named by llvm.* intrinsics:
// lifetime markers, memcpy, memset). Anything else -- a select or phi of pointers into it, a call, the pointer stored or
// converted -- keeps it in private memory, where the back end forwards a stale load of an element past a store to it
// (see splitPrivatePointerSelects); the selects below would turn every variable-index store into such loads and stores.
static bool onlyDirectAccesses(LLVMValueRef pointer, int depth = 0) {
    if (depth > 8) return false;
    for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (LLVMIsALoadInst(user)) continue;
        if (LLVMIsAStoreInst(user)) {
            if (LLVMGetOperand(user, 0) == pointer) return false;  // the address itself stored
            continue;
        }
        if ((LLVMIsAGetElementPtrInst(user) || LLVMIsABitCastInst(user)) && LLVMGetOperand(user, 0) == pointer) {
            if (!onlyDirectAccesses(user, depth + 1)) return false;
            continue;
        }
        if (LLVMIsACallInst(user)) {
            const char *name = LLVMGetValueName(LLVMGetCalledValue(user));
            if (name && !strncmp(name, "llvm.", 5)) continue;
        }
        return false;
    }
    return true;
}

// ---- private arrays of bytes and halfwords done on 32-bit words --------------------------------------------------
// After the private-array rewrites the back end forwarded a stored 32-bit value to a narrow load of a uchar / ushort
// private array without masking it (i47). Arrays of 8- or 16-bit integers reached only through element GEPs, loads and
// stores become arrays of i32 (stores zero-extend, loads truncate), before i07's rewrite. Not on Ivy Bridge, whose
// 11.7.10 compiler gets i47 right as it is and wrong with the words.
static unsigned widenNarrowPrivateArrays(LLVMModuleRef module) {
    if (disabled("INTEL_NARROW_PRIVATE_ARRAY_FIX") || ivyBridgePlugin || runtimeNamesBound(module)) return 0;
    enum { kArrayKind = 11 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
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
        if (LLVMGetTypeKind(element) != kTypeKindInteger) continue;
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
        if (!b) b = LLVMCreateBuilderInContext(context);
        LLVMPositionBuilderBefore(b, alloca);
        LLVMValueRef wide = LLVMBuildAlloca(b, LLVMArrayType(i32, length), "");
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
                    LLVMBuildStore(b, LLVMBuildZExt(b, LLVMGetOperand(user, 0), i32, ""), slot);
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

// A variable index may leave its array and stay inside the variable: `thread float *flat = &m[0][0]; flat[i]` over a float m[3][4], or a struct walked
// by bytes. The optimizer gives both the address of an array's element (i169).
namespace flatwalks {
enum { kArrayKind = 11, kStructKind = 10 };
enum { kAdd = 8, kURem = 17, kSRem = 18, kLShr = 21, kAnd = 23, kTrunc = 30, kZExt = 31, kSExt = 32, kPHI = 44, kCall = 45, kSelect = 46 };  // LLVMOpcode
static const unsigned long long kAnything = ~0ull;

static unsigned long long largestOfWidth(LLVMValueRef v) {
    unsigned width = LLVMGetIntTypeWidth(LLVMTypeOf(v));
    return width < 64 ? (1ull << width) - 1 : kAnything;
}
static unsigned long long constantOperand(LLVMValueRef inst, unsigned operand) {
    LLVMValueRef v = LLVMGetOperand(inst, operand);
    return LLVMIsAConstantInt(v) ? LLVMConstIntGetZExtValue(v) : kAnything;
}
static unsigned long long lastTurn(LLVMValueRef phi) {  // of a loop that counts by one from a constant until it's equal to a constant
    if (LLVMCountIncoming(phi) != 2) return kAnything;
    for (unsigned i = 0; i < 2; i++) {
        LLVMValueRef start = LLVMGetIncomingValue(phi, 1 - i), next = LLVMGetIncomingValue(phi, i);
        LLVMValueRef branch = LLVMGetBasicBlockTerminator(LLVMGetIncomingBlock(phi, i));
        if (!LLVMIsAConstantInt(start) || !LLVMIsAInstruction(next) || LLVMGetInstructionOpcode(next) != kAdd) continue;
        if (LLVMGetOperand(next, 0) != phi || constantOperand(next, 1) != 1 || !LLVMIsABranchInst(branch) || !LLVMIsConditional(branch)) continue;
        LLVMValueRef condition = LLVMGetCondition(branch);
        if (!LLVMIsAICmpInst(condition) || LLVMGetICmpPredicate(condition) != kICmpEQ || LLVMGetOperand(condition, 0) != next) continue;
        unsigned long long end = constantOperand(condition, 1);
        if (end != kAnything && LLVMConstIntGetZExtValue(start) < end) return end - 1;
    }
    return kAnything;
}
static unsigned long long largest(LLVMValueRef v, int depth = 0) {  // that the integer v can be, if it isn't negative
    if (LLVMIsAConstantInt(v)) return LLVMConstIntGetZExtValue(v);
    const unsigned long long any = largestOfWidth(v);
    if (depth > 6 || !LLVMIsAInstruction(v)) return any;
    const auto operand = [&](unsigned k) { return largest(LLVMGetOperand(v, k), depth + 1); };
    switch (LLVMGetInstructionOpcode(v)) {
        case kZExt: case kSExt: case kTrunc: return std::min(any, operand(0));
        case kAnd: return std::min(operand(0), operand(1));
        case kURem: case kSRem: { const unsigned long long by = constantOperand(v, 1); return by && by != kAnything ? by - 1 : any; }
        case kLShr: { const unsigned long long by = constantOperand(v, 1); return by < 64 ? operand(0) >> by : any; }
        case kSelect: return std::max(operand(1), operand(2));
        case kPHI: return lastTurn(v);
        case kCall: {
            const char *name = LLVMGetValueName(LLVMGetCalledValue(v));
            return name && !strncmp(name, "air.min.", 8) ? std::min(operand(0), operand(1)) : any;
        }
        default: return any;
    }
}

class Variable {  // a private one
public:
    Variable(LLVMBuilderRef builder, LLVMTargetDataRef dataLayout, LLVMValueRef variable)
        : b(builder), layout(dataLayout), whole(variable), type(LLVMGetAllocatedType(variable)), context(LLVMGetTypeContext(type)) {}
    // How many elements lie from the place on that `gep` gives with its variable index at 0 to the variable's end; 0 if that place isn't known
    unsigned long long elementsFrom(LLVMValueRef gep, unsigned variableOperand, LLVMTypeRef array) {
        const unsigned long long stride = LLVMABISizeOfType(layout, LLVMGetElementType(array)), size = LLVMABISizeOfType(layout, type);
        const unsigned long long element = storedBytes(LLVMGetElementType(LLVMTypeOf(gep)));
        if (!findStart(gep, variableOperand) || !stride || start + element > size) return 0;
        return (size - start - element) / stride + 1;
    }
    LLVMValueRef element(unsigned long long k, LLVMTypeRef array, LLVMTypeRef value) {  // after elementsFrom
        enum { kByteBits = 8 };
        LLVMTypeRef i32 = LLVMInt32TypeInContext(context), t = type;
        unsigned long long at = start + k * LLVMABISizeOfType(layout, LLVMGetElementType(array));
        LLVMValueRef further = LLVMConstInt(i32, at, false);
        std::vector<LLVMValueRef> path = {LLVMConstInt(i32, 0, false)};
        while (t != value && (LLVMGetTypeKind(t) == kArrayKind || LLVMGetTypeKind(t) == kStructKind)) {
            const unsigned step = LLVMGetTypeKind(t) == kStructKind ? memberAt(t, at) : (unsigned)(at / LLVMABISizeOfType(layout, LLVMGetElementType(t)));
            at -= LLVMGetTypeKind(t) == kStructKind ? LLVMOffsetOfElement(layout, t, step) : step * LLVMABISizeOfType(layout, LLVMGetElementType(t));
            t = LLVMGetTypeKind(t) == kStructKind ? LLVMStructGetTypeAtIndex(t, step) : LLVMGetElementType(t);
            path.push_back(LLVMConstInt(i32, step, false));
        }
        if (t == value && !at) return LLVMBuildGEP(b, whole, path.data(), (unsigned)path.size(), "");
        LLVMValueRef bytes = LLVMBuildBitCast(b, whole, LLVMPointerType(LLVMIntTypeInContext(context, kByteBits), 0), "");
        return LLVMBuildBitCast(b, LLVMBuildGEP(b, bytes, &further, 1, ""), LLVMPointerType(value, 0), "");
    }

private:
    LLVMBuilderRef b;
    LLVMTargetDataRef layout;
    LLVMValueRef whole;
    LLVMTypeRef type;
    LLVMContextRef context;
    unsigned long long start = 0;

    unsigned long long storedBytes(LLVMTypeRef t) { return lanes(t) ? lanes(t) * LLVMABISizeOfType(layout, LLVMGetElementType(t)) : LLVMABISizeOfType(layout, t); }
    unsigned memberAt(LLVMTypeRef structure, unsigned long long at) {
        unsigned member = 0;
        for (unsigned k = 1; k < LLVMCountStructElementTypes(structure); k++)
            if (LLVMOffsetOfElement(layout, structure, k) <= at) member = k;
        return member;
    }
    bool findStart(LLVMValueRef pointer, unsigned variableOperand) {
        start = 0;
        for (; pointer != whole; pointer = LLVMGetOperand(pointer, 0), variableOperand = 0) {
            if (LLVMIsABitCastInst(pointer)) continue;
            if (!LLVMIsAGetElementPtrInst(pointer)) return false;
            LLVMTypeRef t = LLVMTypeOf(LLVMGetOperand(pointer, 0));
            for (unsigned k = 1; k < (unsigned)LLVMGetNumOperands(pointer); k++) {
                LLVMValueRef index = LLVMGetOperand(pointer, k);
                if (k != variableOperand && !LLVMIsAConstantInt(index)) return false;
                const unsigned long long step = k == variableOperand ? 0 : LLVMConstIntGetZExtValue(index);
                const bool member = LLVMGetTypeKind(t) == kStructKind;
                start += member ? LLVMOffsetOfElement(layout, t, (unsigned)step) : step * LLVMABISizeOfType(layout, LLVMGetElementType(t));
                t = member ? LLVMStructGetTypeAtIndex(t, (unsigned)step) : LLVMGetElementType(t);
            }
        }
        return true;
    }
};
}  // namespace flatwalks

static unsigned selectPrivateArrayIndices(LLVMModuleRef module) {
    if (disabled("INTEL_PRIVATE_ARRAY_FIX")) return 0;
    std::map<LLVMValueRef, bool> direct;  // alloca -> onlyDirectAccesses
    enum { kArrayKind = 11, kStructKind = 10, kPointerKind = 12, kIntEQ = 32, kMaxElements = 16 };
    std::vector<LLVMValueRef> geps;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                if (LLVMIsAGetElementPtrInst(inst) && allocaBase(LLVMGetOperand(inst, 0))) geps.push_back(inst);
    // the GEPs with one variable index (not the first) into an array of 2..16 elements; dynamic = that operand
    auto arrayStep = [&](LLVMValueRef gep, int &dynamic) -> LLVMTypeRef {
        int n = LLVMGetNumOperands(gep);  // pointer, indices
        bool usable = true;
        dynamic = -1;
        for (int i = 1; i < n && usable; i++)
            if (!LLVMIsAConstantInt(LLVMGetOperand(gep, i))) usable = dynamic < 0, dynamic = i;
        if (!usable || dynamic < 2) return nullptr;  // exactly one variable index, and not the first (pointer-step) one
        // the type the variable index steps through: walk the pointee type with the indices before it
        LLVMTypeRef t = LLVMGetElementType(LLVMTypeOf(LLVMGetOperand(gep, 0)));
        for (int i = 2; i < dynamic && t; i++) {
            if (LLVMGetTypeKind(t) == kArrayKind) t = LLVMGetElementType(t);
            else if (LLVMGetTypeKind(t) == kStructKind) t = LLVMStructGetTypeAtIndex(t, (unsigned)LLVMConstIntGetZExtValue(LLVMGetOperand(gep, i)));
            else t = nullptr;
        }
        if (!t || LLVMGetTypeKind(t) != kArrayKind || LLVMGetArrayLength(t) < 2 || LLVMGetArrayLength(t) > kMaxElements) return nullptr;
        return t;
    };
    auto bitsOf = [](LLVMTypeRef type) -> unsigned {  // plain integer / floating-point scalars and vectors; 0 otherwise
        unsigned count = lanes(type) ? lanes(type) : 1;
        LLVMTypeRef e = lanes(type) ? LLVMGetElementType(type) : type;
        int kind = LLVMGetTypeKind(e);
        unsigned bits = kind == kTypeKindInteger ? LLVMGetIntTypeWidth(e) : kind == 1 ? 16 : kind == 2 ? 32 : kind == 3 ? 64 : 0;
        return bits * count;
    };
    auto plainValue = [&](LLVMTypeRef value) {  // plain data only: texture and sampler handles picked by a select break the back end (a05)
        int kind = LLVMGetTypeKind(scalarOf(value));
        return kind == kTypeKindInteger || kind == 1 /* half */ || kind == 2 /* float */ || kind == 3 /* double */;
    };
    LLVMBuilderRef b = nullptr;
    // A load or store through a bitcast of the element's address to a type of the same size (the front end stores
    // `p[i] = x` as <2 x i16> when x was a ushort2 view) becomes one of the element's own type plus a bitcast of the
    // value, so that the GEP below has only plain loads and stores (mslfuzz2 VEC=1 seed 1469).
    for (LLVMValueRef gep : geps) {
        int dynamic;
        LLVMTypeRef t = arrayStep(gep, dynamic);
        if (!t) continue;
        LLVMTypeRef element = LLVMGetElementType(t);
        unsigned elementBits = plainValue(element) ? bitsOf(element) : 0;
        if (!elementBits) continue;
        std::vector<LLVMValueRef> casts;
        for (LLVMUseRef u = LLVMGetFirstUse(gep); u; u = LLVMGetNextUse(u))
            if (LLVMIsABitCastInst(LLVMGetUser(u))) casts.push_back(LLVMGetUser(u));
        for (LLVMValueRef cast : casts) {
            std::vector<LLVMValueRef> accesses;
            bool same = true;
            for (LLVMUseRef u = LLVMGetFirstUse(cast); u && same; u = LLVMGetNextUse(u)) {
                LLVMValueRef user = LLVMGetUser(u);
                bool load = LLVMIsALoadInst(user), store = !load && LLVMIsAStoreInst(user) && LLVMGetOperand(user, 1) == cast;
                LLVMTypeRef value = load ? LLVMTypeOf(user) : store ? LLVMTypeOf(LLVMGetOperand(user, 0)) : nullptr;
                same = value && plainValue(value) && bitsOf(value) == elementBits;
                if (same) accesses.push_back(user);
            }
            if (!same || accesses.empty()) continue;
            if (!b) b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
            for (LLVMValueRef access : accesses) {
                LLVMPositionBuilderBefore(b, access);
                if (LLVMIsALoadInst(access)) {
                    LLVMValueRef whole = LLVMBuildLoad(b, gep, "");
                    LLVMReplaceAllUsesWith(access, LLVMBuildBitCast(b, whole, LLVMTypeOf(access), ""));
                } else {
                    LLVMBuildStore(b, LLVMBuildBitCast(b, LLVMGetOperand(access, 0), element, ""), gep);
                }
                LLVMInstructionEraseFromParent(access);
            }
            if (!LLVMGetFirstUse(cast)) LLVMInstructionEraseFromParent(cast);
        }
    }
    // An array is rewritten whole or not at all: one variable-index access left as the front end wrote it next to
    // rewritten ones is exactly the mix of element slots and byte addresses this works around.
    auto rewritable = [&](LLVMValueRef gep, std::vector<LLVMValueRef> *out) {
        bool usable = true;
        for (LLVMUseRef u = LLVMGetFirstUse(gep); u && usable; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            bool load = LLVMIsALoadInst(user), store = !load && LLVMIsAStoreInst(user) && LLVMGetOperand(user, 1) == gep && LLVMGetOperand(user, 0) != gep;
            LLVMTypeRef value = load ? LLVMTypeOf(user) : store ? LLVMTypeOf(LLVMGetOperand(user, 0)) : nullptr;
            if (value && plainValue(value)) { if (out) out->push_back(user); }
            else usable = false;
        }
        return usable;
    };
    auto hasVariableIndex = [](LLVMValueRef gep) {
        for (int i = 1; i < LLVMGetNumOperands(gep); i++)
            if (!LLVMIsAConstantInt(LLVMGetOperand(gep, i))) return true;
        return false;
    };
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout ? dataLayout : "");
    if (!b) b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    // How many elements the variable index can reach: those of its array, or if it may leave that one, all to the variable's end
    auto reach = [&](LLVMValueRef gep, int dynamic, LLVMTypeRef array) -> unsigned long long {
        const unsigned long long length = LLVMGetArrayLength(array);
        if (flatwalks::largest(LLVMGetOperand(gep, dynamic)) < length) return length;
        return std::max(length, flatwalks::Variable(b, layout, allocaBase(gep)).elementsFrom(gep, dynamic, array));
    };
    std::set<LLVMValueRef> partial;  // allocas with a variable-index access that can't be rewritten, such as t[a].q[b] (i127), or one that reaches too far
    for (LLVMValueRef gep : geps) {
        int dynamic = -1;
        LLVMTypeRef array = hasVariableIndex(gep) ? arrayStep(gep, dynamic) : nullptr;
        if (hasVariableIndex(gep) && (!array || !rewritable(gep, nullptr) || reach(gep, dynamic, array) > kMaxElements)) partial.insert(allocaBase(LLVMGetOperand(gep, 0)));
    }
    unsigned fixed = 0;
    for (LLVMValueRef gep : geps) {
        int n = LLVMGetNumOperands(gep), dynamic;
        LLVMTypeRef t = arrayStep(gep, dynamic);
        if (!t) continue;
        LLVMValueRef base = allocaBase(LLVMGetOperand(gep, 0));
        if (partial.count(base)) continue;
        auto known = direct.find(base);
        if (known == direct.end()) known = direct.emplace(base, onlyDirectAccesses(base)).first;
        if (!known->second) continue;  // stays in memory: left as the front end wrote it
        const unsigned length = (unsigned)reach(gep, dynamic, t), ownLength = LLVMGetArrayLength(t);
        flatwalks::Variable variable(b, layout, base);
        variable.elementsFrom(gep, dynamic, t);
        std::vector<LLVMValueRef> users;
        bool usable = rewritable(gep, &users);
        if (!usable || users.empty()) continue;
        LLVMValueRef index = LLVMGetOperand(gep, dynamic);
        LLVMTypeRef indexType = LLVMTypeOf(index);
        for (LLVMValueRef user : users) {
            LLVMPositionBuilderBefore(b, user);
            const bool loads = LLVMIsALoadInst(user);
            LLVMTypeRef valueType = LLVMTypeOf(loads ? user : LLVMGetOperand(user, 0));
            std::vector<LLVMValueRef> indices(n - 1), slots(length);
            for (int i = 1; i < n; i++) indices[i - 1] = LLVMGetOperand(gep, i);
            for (unsigned k = 0; k < length; k++) {
                indices[dynamic - 1] = LLVMConstInt(indexType, k, false);
                slots[k] = k < ownLength ? LLVMBuildGEP(b, LLVMGetOperand(gep, 0), indices.data(), n - 1, "") : variable.element(k, t, valueType);
            }
            if (loads) {
                LLVMValueRef value = LLVMBuildLoad(b, slots[length - 1], "");
                for (int k = (int)length - 2; k >= 0; k--)
                    value = LLVMBuildSelect(b, LLVMBuildICmp(b, kIntEQ, index, LLVMConstInt(indexType, k, false), ""), LLVMBuildLoad(b, slots[k], ""), value, "");
                LLVMReplaceAllUsesWith(user, value);
            } else {
                LLVMValueRef value = LLVMGetOperand(user, 0);
                for (unsigned k = 0; k < length; k++) {
                    LLVMValueRef old = LLVMBuildLoad(b, slots[k], "");
                    LLVMBuildStore(b, LLVMBuildSelect(b, LLVMBuildICmp(b, kIntEQ, index, LLVMConstInt(indexType, k, false), ""), value, old, ""), slots[k]);
                }
            }
            LLVMInstructionEraseFromParent(user);
            fixed++;
        }
        if (!LLVMGetFirstUse(gep)) LLVMInstructionEraseFromParent(gep);
    }
    LLVMDisposeTargetData(layout);
    LLVMDisposeBuilder(b);
    return fixed;
}

// ---- selects of pointers into one buffer -----------------------------------------------------------------------------
// For a load through select(c, &in[i], &in[j]) the back end loops over the distinct surfaces in the SIMD group, and
// that loop takes flag register f0.1 without saving it, so an enclosing else-branch's condition kept there flipped
// (i23). A select of two GEPs of the same pointer becomes one GEP with the differing indices selected: the same
// address, no surface loop. Device and constant pointers only (private ones: splitPrivatePointerSelects). Where the two
// differ in a struct field, which no index can pick, and only loads use the select, each load becomes a select of the
// loads of both fields: in a uniform block an argument buffer points to (Ivy Bridge's hidden buffer), RetroArch's
// pixel_transparency failed to compile in iCBE with the select of field addresses (i90). Ivy Bridge only for now.
static bool onlyConstantIndices(const std::vector<LLVMValueRef> &indices) {
    for (LLVMValueRef index : indices)
        if (!LLVMIsAConstantInt(index)) return false;
    return !indices.empty();
}
static unsigned loadBothFields(LLVMBuilderRef b, LLVMValueRef sel) {  // both lie in the object the pointer points to
    std::vector<LLVMValueRef> loads;
    for (LLVMUseRef u = LLVMGetFirstUse(sel); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (!LLVMIsALoadInst(user) || LLVMGetVolatile(user)) return 0;
        loads.push_back(user);
    }
    if (loads.empty()) return 0;
    LLVMValueRef condition = LLVMGetOperand(sel, 0), first = LLVMGetOperand(sel, 1), second = LLVMGetOperand(sel, 2);
    for (LLVMValueRef load : loads) {
        LLVMPositionBuilderBefore(b, load);
        LLVMValueRef fromFirst = LLVMBuildLoad(b, first, ""), fromSecond = LLVMBuildLoad(b, second, "");
        LLVMSetAlignment(fromFirst, LLVMGetAlignment(load));
        LLVMSetAlignment(fromSecond, LLVMGetAlignment(load));
        LLVMReplaceAllUsesWith(load, LLVMBuildSelect(b, condition, fromFirst, fromSecond, ""));
        LLVMInstructionEraseFromParent(load);
    }
    LLVMInstructionEraseFromParent(sel);
    return 1;
}
static unsigned selectBufferIndices(LLVMModuleRef module) {
    if (disabled("INTEL_BUFFER_SELECT_FIX")) return 0;
    enum { kArrayKind = 11, kStructKind = 10, kPointerKind = 12, kVectorKind = 13 };
    std::vector<LLVMValueRef> selects;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                if (LLVMIsASelectInst(inst) && LLVMGetTypeKind(LLVMTypeOf(inst)) == kPointerKind) {
                    unsigned space = LLVMGetPointerAddressSpace(LLVMTypeOf(inst));
                    if (space == 1 || space == 2) selects.push_back(inst);
                }
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    auto parts = [](LLVMValueRef v, LLVMValueRef &base, std::vector<LLVMValueRef> &indices) {
        indices.clear();
        if (!LLVMIsAGetElementPtrInst(v)) { base = v; return; }
        base = LLVMGetOperand(v, 0);
        for (int i = 1; i < LLVMGetNumOperands(v); i++) indices.push_back(LLVMGetOperand(v, i));
    };
    for (LLVMValueRef sel : selects) {
        LLVMValueRef condition = LLVMGetOperand(sel, 0), baseA, baseB;
        std::vector<LLVMValueRef> a, b2;
        parts(LLVMGetOperand(sel, 1), baseA, a);
        parts(LLVMGetOperand(sel, 2), baseB, b2);
        if (baseA != baseB) continue;
        if (a.empty() && b2.size() == 1) a.push_back(LLVMConstNull(LLVMTypeOf(b2[0])));
        if (b2.empty() && a.size() == 1) b2.push_back(LLVMConstNull(LLVMTypeOf(a[0])));
        if (a.empty() || a.size() != b2.size()) continue;
        // indices may differ only where they step through a pointer, an array or a vector (struct field numbers are constants)
        bool usable = true;
        LLVMTypeRef t = LLVMTypeOf(baseA);
        for (size_t k = 0; k < a.size() && usable && t; k++) {
            if (LLVMTypeOf(a[k]) != LLVMTypeOf(b2[k])) usable = false;
            int kind = LLVMGetTypeKind(t);
            if (kind == kStructKind) {
                if (a[k] != b2[k]) usable = false;
                else t = LLVMStructGetTypeAtIndex(t, (unsigned)LLVMConstIntGetZExtValue(a[k]));
            } else if (kind == kPointerKind || kind == kArrayKind || kind == kVectorKind) t = LLVMGetElementType(t);
            else usable = false;
        }
        if (!usable || !t) {
            if (!ivyBridgePlugin || !onlyConstantIndices(a) || !onlyConstantIndices(b2)) continue;
            if (!b) b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
            fixed += loadBothFields(b, sel);
            continue;
        }
        if (!b) b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
        LLVMPositionBuilderBefore(b, sel);
        std::vector<LLVMValueRef> indices(a.size());
        for (size_t k = 0; k < a.size(); k++) indices[k] = a[k] == b2[k] ? a[k] : LLVMBuildSelect(b, condition, a[k], b2[k], "");
        LLVMValueRef gep = LLVMBuildGEP(b, baseA, indices.data(), (unsigned)indices.size(), "");
        if (LLVMTypeOf(gep) != LLVMTypeOf(sel)) {  // shouldn't happen: both arms had the select's type
            LLVMInstructionEraseFromParent(gep);
            continue;
        }
        LLVMReplaceAllUsesWith(sel, gep);
        LLVMInstructionEraseFromParent(sel);
        fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- loads and stores through a select of private pointers ----------------------------------------------------------
// A pointer into a private array picked with a select keeps the array in private memory, where the back end forwards a
// load of an element past a store to it (i17; the stock compiler too), and the variable-index rewrite makes many such
// loads and stores. A load through such a select becomes a select of the two loads, a store two stores (each pointer
// gets the value or its old contents), so the array can stay in registers. Runs before the variable-index rewrite.
static unsigned splitPrivatePointerSelects(LLVMModuleRef module) {
    if (disabled("INTEL_PRIVATE_SELECT_FIX")) return 0;
    enum { kPointerKind = 12 };
    std::vector<LLVMValueRef> selects;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                if (LLVMIsASelectInst(inst) && LLVMGetTypeKind(LLVMTypeOf(inst)) == kPointerKind &&
                    allocaBase(LLVMGetOperand(inst, 1)) && allocaBase(LLVMGetOperand(inst, 2)))
                    selects.push_back(inst);
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef sel : selects) {
        std::vector<LLVMValueRef> users;
        bool usable = true;
        for (LLVMUseRef u = LLVMGetFirstUse(sel); u && usable; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            bool load = LLVMIsALoadInst(user), store = !load && LLVMIsAStoreInst(user) && LLVMGetOperand(user, 1) == sel && LLVMGetOperand(user, 0) != sel;
            LLVMTypeRef value = load ? LLVMTypeOf(user) : store ? LLVMTypeOf(LLVMGetOperand(user, 0)) : nullptr;
            int kind = value ? LLVMGetTypeKind(scalarOf(value)) : -1;
            if (value && !LLVMGetVolatile(user) && (kind == kTypeKindInteger || kind == 1 /* half */ || kind == 2 /* float */ || kind == 3 /* double */))
                users.push_back(user);
            else
                usable = false;
        }
        if (!usable || users.empty()) continue;
        if (!b) b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
        LLVMValueRef condition = LLVMGetOperand(sel, 0), first = LLVMGetOperand(sel, 1), second = LLVMGetOperand(sel, 2);
        for (LLVMValueRef user : users) {
            LLVMPositionBuilderBefore(b, user);
            if (LLVMIsALoadInst(user)) {
                LLVMValueRef a = LLVMBuildLoad(b, first, ""), c = LLVMBuildLoad(b, second, "");
                LLVMReplaceAllUsesWith(user, LLVMBuildSelect(b, condition, a, c, ""));
            } else {  // in order, so that two arms naming one element end with the stored value
                LLVMValueRef value = LLVMGetOperand(user, 0);
                LLVMBuildStore(b, LLVMBuildSelect(b, condition, value, LLVMBuildLoad(b, first, ""), ""), first);
                LLVMBuildStore(b, LLVMBuildSelect(b, condition, LLVMBuildLoad(b, second, ""), value, ""), second);
            }
            LLVMInstructionEraseFromParent(user);
            fixed++;
        }
        if (!LLVMGetFirstUse(sel)) LLVMInstructionEraseFromParent(sel);
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- chains of short branches --------------------------------------------------------------------------------------
// iCBE's register allocator (CStructRegionTree::StructuralAnalysis) takes exponential time on chains of short
// conditional branches that fall through to a shared block, as `if (a && b && c && d)` compiles: 8 such tests take over
// ten minutes, and Chrome's GPU watchdog kills the process (i12). Pure computing blocks are folded into their
// predecessor with the conditions combined by selects, and if-then(-else) shapes become selects. Tunables:
// INTEL_BRANCH_CHAIN_MOVE (most instructions a moved block may have, default 16), INTEL_BRANCH_CHAIN_MIN (conditional
// branches before it runs, default 12). Phis become selects only for numbers and vectors, never handles (a05).

using BlockPredecessors = std::map<LLVMBasicBlockRef, std::vector<LLVMBasicBlockRef>>;
static BlockPredecessors blockPredecessors(LLVMValueRef f) {
    BlockPredecessors preds;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
        if (LLVMValueRef term = LLVMGetBasicBlockTerminator(bb))
            for (unsigned i = 0, n = LLVMGetNumSuccessors(term); i < n; i++) preds[LLVMGetSuccessor(term, i)].push_back(bb);
    return preds;
}

namespace flatten {
enum { kFunctionIndex = ~0u, kMaxSteps = 4096 };
static int maxMoved = 16;

static bool hasAttribute(LLVMValueRef call, LLVMValueRef callee, const char *name) {
    unsigned kind = LLVMGetEnumAttributeKindForName(name, strlen(name));
    return kind && (LLVMGetEnumAttributeAtIndex(callee, kFunctionIndex, kind) || LLVMGetCallSiteEnumAttribute(call, kFunctionIndex, kind));
}

// An instruction that can run on a path that didn't run it before: arithmetic, compares, selects, casts, vector and
// aggregate element moves, address arithmetic, and calls of air functions that read no memory and aren't SIMD-group
// operations. Not loads, stores, integer division (a zero divisor), phis or terminators.
static bool speculatable(LLVMValueRef inst) {
    int op = LLVMGetInstructionOpcode(inst);
    if ((op >= 8 && op <= 13) || op == 16 || op == 19 || (op >= 20 && op <= 25) || (op >= 29 && op <= 38) || op == 41 ||
        op == 42 || op == 43 || op == 46 || (op >= 50 && op <= 54))
        return true;  // add..fmul, fdiv, frem, shifts/logic, gep, casts but ptr<->int, bitcast, icmp, fcmp, select, vectors
    if (op != 45 || !LLVMIsACallInst(inst)) return false;
    LLVMValueRef callee = LLVMGetCalledValue(inst);
    const char *name = callee ? LLVMGetValueName(callee) : "";
    return !strncmp(name, "air.", 4) && LLVMIsDeclaration(callee) && !strstr(name, "simd") && !strstr(name, "quad") &&
           hasAttribute(inst, callee, "readnone") && !hasAttribute(inst, callee, "convergent");
}

// A block that can be folded into its predecessor: at most maxMoved speculatable instructions, a branch at the end.
static bool movable(LLVMBasicBlockRef bb) {
    LLVMValueRef term = LLVMGetBasicBlockTerminator(bb);
    if (!term || !LLVMIsABranchInst(term)) return false;
    int n = 0;
    for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst && inst != term; inst = LLVMGetNextInstruction(inst))
        if (++n > maxMoved || !speculatable(inst)) return false;
    return true;
}

// Whether the phis of `bb` that take different values from `a` and `b` can become selects: numbers and vectors of them.
static bool selectablePhis(LLVMBasicBlockRef bb, LLVMBasicBlockRef a, LLVMBasicBlockRef b) {
    for (LLVMValueRef phi = LLVMGetFirstInstruction(bb); phi && LLVMIsAPHINode(phi); phi = LLVMGetNextInstruction(phi)) {
        LLVMValueRef fromA = nullptr, fromB = nullptr;
        for (unsigned i = 0, n = LLVMCountIncoming(phi); i < n; i++) {
            if (LLVMGetIncomingBlock(phi, i) == a) fromA = LLVMGetIncomingValue(phi, i);
            if (LLVMGetIncomingBlock(phi, i) == b) fromB = LLVMGetIncomingValue(phi, i);
        }
        int kind = LLVMGetTypeKind(scalarOf(LLVMTypeOf(phi)));
        if (fromA && fromB && fromA != fromB && kind != kTypeKindInteger && kind != kTypeKindHalf && kind != kTypeKindFloat && kind != 3)
            return false;
    }
    return true;
}

static void moveBody(LLVMBuilderRef b, LLVMBasicBlockRef from, LLVMValueRef before) {  // all but the terminator
    LLVMValueRef term = LLVMGetBasicBlockTerminator(from);
    for (LLVMValueRef inst = LLVMGetFirstInstruction(from), next; inst && inst != term; inst = next) {
        next = LLVMGetNextInstruction(inst);
        LLVMInstructionRemoveFromParent(inst);
        LLVMPositionBuilderBefore(b, before);
        LLVMInsertIntoBuilder(b, inst);
    }
}

// Rewrites the phis of `bb` that have an entry from `from`: it becomes the entry from `to`, or, where `to` has one too,
// both become one entry from `to` with the value merge(phi, value from `to`, value from `from`). A switch from several
// cases keeps one entry per case: `from`'s switch, moved into `to`, still has them (i53).
template <typename Merge>
static void retargetPhis(LLVMBuilderRef b, LLVMBasicBlockRef bb, LLVMBasicBlockRef from, LLVMBasicBlockRef to, Merge merge) {
    std::vector<LLVMValueRef> phis;
    for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst && LLVMIsAPHINode(inst); inst = LLVMGetNextInstruction(inst)) phis.push_back(inst);
    for (LLVMValueRef phi : phis) {
        std::vector<LLVMValueRef> values;
        std::vector<LLVMBasicBlockRef> blocks;
        LLVMValueRef fromValue = nullptr, toValue = nullptr;
        unsigned n = LLVMCountIncoming(phi), fromEntries = 0;
        for (unsigned i = 0; i < n; i++) {
            LLVMBasicBlockRef in = LLVMGetIncomingBlock(phi, i);
            if (in == from) fromValue = LLVMGetIncomingValue(phi, i), fromEntries++;
            else if (in == to) toValue = LLVMGetIncomingValue(phi, i);
            else values.push_back(LLVMGetIncomingValue(phi, i)), blocks.push_back(in);
        }
        if (!fromValue) continue;  // nothing comes from `from`
        for (unsigned k = 0; k < (toValue ? 1 : fromEntries); k++) {
            values.push_back(toValue ? merge(phi, toValue, fromValue) : fromValue);
            blocks.push_back(to);
        }
        LLVMPositionBuilderBefore(b, phi);
        LLVMValueRef replacement = LLVMBuildPhi(b, LLVMTypeOf(phi), "");
        LLVMAddIncoming(replacement, values.data(), blocks.data(), (unsigned)values.size());
        LLVMReplaceAllUsesWith(phi, replacement);
        LLVMInstructionEraseFromParent(phi);
    }
}

static unsigned conditionalBranches(LLVMValueRef f) {
    unsigned n = 0;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb)) {
        LLVMValueRef term = LLVMGetBasicBlockTerminator(bb);
        n += term && LLVMIsABranchInst(term) && LLVMIsConditional(term);
    }
    return n;
}

// A rewrite changes the branches of a few blocks only, so the predecessors are kept up to date across the steps: collecting
// them again for each step took most of the time in functions with hundreds of branches.
static void forgetEdgesFrom(BlockPredecessors &preds, LLVMBasicBlockRef bb) {  // before bb's terminator changes or goes
    LLVMValueRef term = LLVMGetBasicBlockTerminator(bb);
    for (unsigned i = 0, n = LLVMGetNumSuccessors(term); i < n; i++) {
        std::vector<LLVMBasicBlockRef> &from = preds[LLVMGetSuccessor(term, i)];
        from.erase(std::find(from.begin(), from.end(), bb));
    }
}
static void noteEdgesFrom(BlockPredecessors &preds, LLVMBasicBlockRef bb) {  // once bb has its new terminator
    LLVMValueRef term = LLVMGetBasicBlockTerminator(bb);
    for (unsigned i = 0, n = LLVMGetNumSuccessors(term); i < n; i++) preds[LLVMGetSuccessor(term, i)].push_back(bb);
}
static void deleteBlock(BlockPredecessors &preds, LLVMBasicBlockRef bb) {  // one whose edges are forgotten already
    preds.erase(bb);
    LLVMDeleteBasicBlock(bb);
}

// One rewrite in `f`; false when there is nothing left to do. `preds` are f's predecessors, kept up to date here.
static bool step(LLVMBuilderRef b, LLVMValueRef f, BlockPredecessors &preds, LLVMValueRef yes, LLVMValueRef no) {
    auto onlyFrom = [&](LLVMBasicBlockRef bb, LLVMBasicBlockRef p) { return preds[bb].size() == 1 && preds[bb][0] == p; };
    auto hasPhis = [](LLVMBasicBlockRef bb) { LLVMValueRef first = LLVMGetFirstInstruction(bb); return first && LLVMIsAPHINode(first); };
    for (LLVMBasicBlockRef p = LLVMGetFirstBasicBlock(f); p; p = LLVMGetNextBasicBlock(p)) {
        LLVMValueRef term = LLVMGetBasicBlockTerminator(p);
        if (!term || !LLVMIsABranchInst(term)) continue;
        if (!LLVMIsConditional(term)) {
            // p: br s, and p is s's only predecessor: s's instructions join p's
            LLVMBasicBlockRef s = LLVMGetSuccessor(term, 0);
            if (s == p || !onlyFrom(s, p)) continue;
            LLVMValueRef sTerm = LLVMGetBasicBlockTerminator(s);
            if (!sTerm) continue;
            while (hasPhis(s)) {  // one predecessor: each phi has the one entry
                LLVMValueRef phi = LLVMGetFirstInstruction(s);
                LLVMReplaceAllUsesWith(phi, LLVMGetIncomingValue(phi, 0));
                LLVMInstructionEraseFromParent(phi);
            }
            for (unsigned i = 0, n = LLVMGetNumSuccessors(sTerm); i < n; i++)
                retargetPhis(b, LLVMGetSuccessor(sTerm, i), s, p, [](LLVMValueRef, LLVMValueRef t, LLVMValueRef) { return t; });
            forgetEdgesFrom(preds, p);
            forgetEdgesFrom(preds, s);
            LLVMInstructionEraseFromParent(term);
            for (LLVMValueRef inst = LLVMGetFirstInstruction(s), next; inst; inst = next) {
                next = LLVMGetNextInstruction(inst);
                LLVMInstructionRemoveFromParent(inst);
                LLVMPositionBuilderAtEnd(b, p);
                LLVMInsertIntoBuilder(b, inst);
            }
            noteEdgesFrom(preds, p);
            deleteBlock(preds, s);
            return true;
        }
        LLVMValueRef c = LLVMGetCondition(term);
        LLVMBasicBlockRef t = LLVMGetSuccessor(term, 0), e = LLVMGetSuccessor(term, 1);
        if (t == e || t == p || e == p) continue;
        for (int side = 0; side < 2; side++) {
            // p: br c, s, other (s on the true side when side == 0), p is s's only predecessor, s only computes
            LLVMBasicBlockRef s = side ? e : t, other = side ? t : e;
            if (!onlyFrom(s, p) || hasPhis(s) || !movable(s)) continue;
            LLVMValueRef sTerm = LLVMGetBasicBlockTerminator(s);
            auto viaS = [&](LLVMValueRef sValue, LLVMValueRef pValue) {  // the value that depends on whether p went to s
                if (sValue == pValue) return sValue;
                LLVMPositionBuilderBefore(b, term);
                return side ? LLVMBuildSelect(b, c, pValue, sValue, "") : LLVMBuildSelect(b, c, sValue, pValue, "");
            };
            if (!LLVMIsConditional(sTerm)) {
                LLVMBasicBlockRef j = LLVMGetSuccessor(sTerm, 0);
                if (j == other) {
                    // triangle: p: br c, s, j; s: br j
                    if (!selectablePhis(j, p, s)) continue;
                    moveBody(b, s, term);
                    retargetPhis(b, j, s, p, [&](LLVMValueRef, LLVMValueRef pValue, LLVMValueRef sValue) { return viaS(sValue, pValue); });
                    forgetEdgesFrom(preds, p);
                    forgetEdgesFrom(preds, s);
                    LLVMPositionBuilderBefore(b, term);
                    LLVMBuildBr(b, j);
                    LLVMInstructionEraseFromParent(term);
                    noteEdgesFrom(preds, p);
                    deleteBlock(preds, s);
                    return true;
                }
                // diamond: p: br c, t, e; t: br j; e: br j (both arms movable, j not p)
                LLVMValueRef oTerm = LLVMGetBasicBlockTerminator(other);
                if (side || j == p || !onlyFrom(other, p) || hasPhis(other) || !movable(other) || LLVMIsConditional(oTerm) ||
                    LLVMGetSuccessor(oTerm, 0) != j || !selectablePhis(j, t, e))
                    continue;
                moveBody(b, t, term);
                moveBody(b, e, term);
                retargetPhis(b, j, t, p, [](LLVMValueRef, LLVMValueRef, LLVMValueRef tValue) { return tValue; });
                retargetPhis(b, j, e, p, [&](LLVMValueRef, LLVMValueRef tValue, LLVMValueRef eValue) {
                    if (tValue == eValue) return tValue;
                    LLVMPositionBuilderBefore(b, term);
                    return LLVMBuildSelect(b, c, tValue, eValue, "");
                });
                forgetEdgesFrom(preds, p);
                forgetEdgesFrom(preds, t);
                forgetEdgesFrom(preds, e);
                LLVMPositionBuilderBefore(b, term);
                LLVMBuildBr(b, j);
                LLVMInstructionEraseFromParent(term);
                noteEdgesFrom(preds, p);
                deleteBlock(preds, t);
                deleteBlock(preds, e);
                return true;
            }
            // shared destination: p: br c, s, other; s: br d, x, other (either order) -> p: br c', x, other
            LLVMValueRef d = LLVMGetCondition(sTerm);
            LLVMBasicBlockRef s0 = LLVMGetSuccessor(sTerm, 0), s1 = LLVMGetSuccessor(sTerm, 1);
            if ((s0 == other) == (s1 == other)) continue;
            bool otherOnTrue = s0 == other;  // in s
            LLVMBasicBlockRef x = otherOnTrue ? s1 : s0;
            if (x == p || x == s || !selectablePhis(other, p, s)) continue;
            moveBody(b, s, term);
            LLVMPositionBuilderBefore(b, term);
            // reach x iff (p goes to s) and (s goes to x)
            LLVMValueRef toX;
            if (!side) toX = otherOnTrue ? LLVMBuildSelect(b, c, d, yes, "") : LLVMBuildSelect(b, c, d, no, "");  // c && ...
            else toX = otherOnTrue ? LLVMBuildSelect(b, c, yes, d, "") : LLVMBuildSelect(b, c, no, d, "");       // !c && ...
            retargetPhis(b, other, s, p, [&](LLVMValueRef, LLVMValueRef pValue, LLVMValueRef sValue) { return viaS(sValue, pValue); });
            retargetPhis(b, x, s, p, [](LLVMValueRef, LLVMValueRef, LLVMValueRef sValue) { return sValue; });
            forgetEdgesFrom(preds, p);
            forgetEdgesFrom(preds, s);
            LLVMPositionBuilderBefore(b, term);
            // toX as computed is "goes to the 'other' side" when otherOnTrue (select(c, d, true) / select(c, true, d))
            if (otherOnTrue) LLVMBuildCondBr(b, toX, other, x);
            else LLVMBuildCondBr(b, toX, x, other);
            LLVMInstructionEraseFromParent(term);
            noteEdgesFrom(preds, p);
            deleteBlock(preds, s);
            return true;
        }
    }
    return false;
}
}  // namespace flatten

// ---- one buffer viewed as different types --------------------------------------------------------------------------
// The 3802 back end reorders or forwards an access of one type past an access of another type to the same address, as
// WGSL's buffer views (Tint casts one byte pointer to each view's type) and aggregate copies of such a buffer do (i16,
// i18). Accesses through a device or threadgroup root cast to two or more element types in one function, or both
// copied and viewed, are made volatile, which keeps them in order. A cast that only feeds a copy into private memory
// is no view: a volatile copy there lost values.
static bool sharedPointer(LLVMValueRef v) {
    LLVMTypeRef t = LLVMTypeOf(v);
    if (LLVMGetTypeKind(t) != kTypeKindPointer) return false;
    unsigned space = LLVMGetPointerAddressSpace(t);
    return space == 1 || space == 3;
}
static LLVMValueRef pointerRoot(LLVMValueRef p) {
    for (int depth = 0; depth < 16 && p && (LLVMIsAGetElementPtrInst(p) || LLVMIsABitCastInst(p)); depth++) p = LLVMGetOperand(p, 0);
    return p;
}
static bool copyCall(LLVMValueRef inst) {  // llvm.memcpy / llvm.memmove
    if (!LLVMIsACallInst(inst)) return false;
    const char *name = LLVMGetValueName(LLVMGetCalledValue(inst));
    return name && (!strncmp(name, "llvm.memcpy.", 12) || !strncmp(name, "llvm.memmove.", 13));
}
static bool onlyCopied(LLVMValueRef cast) {  // a cast that is nothing but a memcpy / memmove operand: not a view
    LLVMUseRef u = LLVMGetFirstUse(cast);
    if (!u) return false;
    for (; u; u = LLVMGetNextUse(u))
        if (!copyCall(LLVMGetUser(u))) return false;
    return true;
}
static unsigned volatilizePunnedAccesses(LLVMModuleRef module) {
    if (disabled("INTEL_TYPE_PUN_FIX")) return 0;
    unsigned marked = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstBasicBlock(f)) continue;
        // casts of one shared pointer to different element types
        std::map<LLVMValueRef, std::vector<LLVMValueRef>> castsOf;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                if (LLVMIsABitCastInst(inst) && sharedPointer(inst) && sharedPointer(LLVMGetOperand(inst, 0)) && !onlyCopied(inst))
                    castsOf[pointerRoot(LLVMGetOperand(inst, 0))].push_back(inst);
        // memcpy / memmove calls and the shared roots they copy to or from
        std::map<LLVMValueRef, std::vector<LLVMValueRef>> copiesOf;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (!LLVMIsACallInst(inst) || LLVMGetNumOperands(inst) < 6) continue;
                const char *name = LLVMGetValueName(LLVMGetCalledValue(inst));
                if (!name || (strncmp(name, "llvm.memcpy.", 12) && strncmp(name, "llvm.memmove.", 13))) continue;
                for (int k = 0; k < 2; k++)
                    if (sharedPointer(LLVMGetOperand(inst, k))) copiesOf[pointerRoot(LLVMGetOperand(inst, k))].push_back(inst);
            }
        std::vector<LLVMValueRef> punned, copies;
        for (auto &entry : castsOf) {
            bool differ = false;
            for (LLVMValueRef c : entry.second)
                differ = differ || LLVMGetElementType(LLVMTypeOf(c)) != LLVMGetElementType(LLVMTypeOf(entry.second[0]));
            auto copied = copiesOf.find(entry.first);
            if (copied != copiesOf.end()) copies.insert(copies.end(), copied->second.begin(), copied->second.end());
            if (differ || copied != copiesOf.end()) punned.insert(punned.end(), entry.second.begin(), entry.second.end());
        }
        if (punned.empty()) continue;
        LLVMValueRef yes = LLVMConstInt(LLVMInt1TypeInContext(LLVMGetModuleContext(module)), 1, false);
        for (LLVMValueRef call : copies) {  // llvm.memcpy(dest, src, length, align, isvolatile)
            if (LLVMGetOperand(call, 4) == yes) continue;
            LLVMSetOperand(call, 4, yes);
            marked++;
        }
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                bool load = LLVMIsALoadInst(inst), store = LLVMIsAStoreInst(inst);
                if (!load && !store) continue;
                bool reached = false;
                for (LLVMValueRef p = LLVMGetOperand(inst, load ? 0 : 1); p && !reached;
                     p = (LLVMIsAGetElementPtrInst(p) || LLVMIsABitCastInst(p)) ? LLVMGetOperand(p, 0) : nullptr)
                    reached = std::find(punned.begin(), punned.end(), p) != punned.end();
                if (!reached) continue;
                LLVMSetVolatile(inst, 1);
                marked++;
            }
    }
    return marked;
}

// ---- tables after an odd number of bytes ------------------------------------------------------------------------------
// A shader's constant tables follow each other in one block. The back end leaves room between them where the next one's alignment asks for it, but writes some
// of them, `int t[3][4]` after 19 letters, right behind the one before: every number read from it was made of the bytes of two (i173). In the order of their
// alignments no table needs any room before it, so that they get if the order they are in would.
enum { kConstantSpace = 2 };
static unsigned alignmentOf(LLVMTargetDataRef layout, LLVMValueRef table) {
    const unsigned stated = LLVMGetAlignment(table);
    return stated ? stated : LLVMABIAlignmentOfType(layout, LLVMGetElementType(LLVMTypeOf(table)));
}
static bool needRoomBetween(LLVMTargetDataRef layout, const std::vector<LLVMValueRef> &tables) {
    unsigned long long end = 0;
    for (LLVMValueRef table : tables) {
        if (end % alignmentOf(layout, table)) return true;
        end += LLVMABISizeOfType(layout, LLVMGetElementType(LLVMTypeOf(table)));
    }
    return false;
}
static void moveToTheEnd(LLVMModuleRef module, LLVMValueRef table) {
    const std::string name = LLVMGetValueName(table);
    LLVMSetValueName(table, "");
    LLVMValueRef moved = LLVMAddGlobalInAddressSpace(module, LLVMGetElementType(LLVMTypeOf(table)), name.c_str(), kConstantSpace);
    LLVMSetInitializer(moved, LLVMGetInitializer(table));
    LLVMSetGlobalConstant(moved, LLVMIsGlobalConstant(table));
    LLVMSetLinkage(moved, LLVMGetLinkage(table));
    LLVMSetAlignment(moved, LLVMGetAlignment(table));
    LLVMReplaceAllUsesWith(table, moved);
    LLVMDeleteGlobal(table);
}
static unsigned orderTables(LLVMModuleRef module) {
    if (disabled("INTEL_TABLE_ORDER_FIX")) return 0;
    std::vector<LLVMValueRef> tables;
    for (LLVMValueRef global = LLVMGetFirstGlobal(module); global; global = LLVMGetNextGlobal(global))
        if (LLVMGetPointerAddressSpace(LLVMTypeOf(global)) == kConstantSpace && LLVMGetInitializer(global)) tables.push_back(global);
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout ? dataLayout : "");
    const bool outOfOrder = needRoomBetween(layout, tables);
    if (outOfOrder) {
        std::stable_sort(tables.begin(), tables.end(), [&](LLVMValueRef a, LLVMValueRef b) { return alignmentOf(layout, a) > alignmentOf(layout, b); });
        for (LLVMValueRef table : tables) moveToTheEnd(module, table);
    }
    LLVMDisposeTargetData(layout);
    return outOfOrder ? (unsigned)tables.size() : 0;
}

// ---- inserts at a run-time index into vectors of bools, bytes and halfwords ----------------------------------------
// The back end lowers such an insert to a vector select it has no pattern for and aborts ("Cannot select ... v2i8 =
// IGILISD::SELECT", i88; WebGPU's dynamically indexed bool vectors). Each one becomes a select per lane between the new
// value and the lane's old one, inserted at constant indices.

enum { kNarrowestFullLaneBits = 32 };
static bool narrowIntegerLanes(LLVMTypeRef vector) {
    if (!lanes(vector)) return false;
    LLVMTypeRef element = LLVMGetElementType(vector);
    return LLVMGetTypeKind(element) == kTypeKindInteger && LLVMGetIntTypeWidth(element) < kNarrowestFullLaneBits;
}
static bool insertsAtRunTimeIndex(LLVMValueRef inst) {
    return LLVMIsAInsertElementInst(inst) && !LLVMIsAConstant(LLVMGetOperand(inst, 2)) && narrowIntegerLanes(LLVMTypeOf(inst));
}
static LLVMValueRef insertBySelects(LLVMBuilderRef b, LLVMValueRef insert) {
    LLVMValueRef vector = LLVMGetOperand(insert, 0), value = LLVMGetOperand(insert, 1), index = LLVMGetOperand(insert, 2);
    LLVMValueRef result = vector;
    for (unsigned k = 0, count = lanes(LLVMTypeOf(vector)); k < count; k++) {
        LLVMValueRef lane = LLVMConstInt(LLVMTypeOf(index), k, false);
        LLVMValueRef chosen = LLVMBuildSelect(b, LLVMBuildICmp(b, kICmpEQ, index, lane, ""), value,
                                              LLVMBuildExtractElement(b, vector, lane, ""), "");
        result = LLVMBuildInsertElement(b, result, chosen, lane, "");
    }
    return result;
}
static unsigned selectNarrowVectorInserts(LLVMModuleRef module) {
    if (disabled("INTEL_NARROW_VECTOR_INSERT_FIX")) return 0;
    std::vector<LLVMValueRef> inserts;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                if (insertsAtRunTimeIndex(inst)) inserts.push_back(inst);
    if (inserts.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    for (LLVMValueRef insert : inserts) {
        LLVMPositionBuilderBefore(b, insert);
        LLVMReplaceAllUsesWith(insert, insertBySelects(b, insert));
        LLVMInstructionEraseFromParent(insert);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)inserts.size();
}

static unsigned flattenBranchChains(LLVMModuleRef module) {
    if (disabled("INTEL_BRANCH_CHAIN_FIX")) return 0;
    const char *setting = getenv("INTEL_BRANCH_CHAIN_MIN");
    unsigned minimum = setting ? (unsigned)atoi(setting) : 12, rewrites = 0;
    if (const char *move = getenv("INTEL_BRANCH_CHAIN_MOVE")) flatten::maxMoved = atoi(move);
    LLVMBuilderRef b = nullptr;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstBasicBlock(f) || flatten::conditionalBranches(f) < minimum) continue;
        if (!b) b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
        LLVMTypeRef i1 = LLVMInt1TypeInContext(LLVMGetModuleContext(module));
        LLVMValueRef yes = LLVMConstInt(i1, 1, false), no = LLVMConstInt(i1, 0, false);
        BlockPredecessors preds = blockPredecessors(f);
        for (int i = 0; i < flatten::kMaxSteps && flatten::step(b, f, preds, yes, no); i++) rewrites++;
    }
    if (b) LLVMDisposeBuilder(b);
    return rewrites;
}

// ---- early exits from nested ifs -----------------------------------------------------------------------------------
// The plugin's IGIL emitter writes only nested IF/ELSE/ENDIF. An edge that leaves an if somewhere other than
// where its arms meet (an early return from deep in nested ifs) makes the block it reaches an IGIL subroutine called from
// each path there, together with all the code after it, and the escapes in that code multiply the paths again. In
// RetroArch's cleanEdge (three inlined sliceDist calls, each returning from many arms) that gave 4068 CALLs and 5560
// registers, minutes of compiling, and a pixel shader whose first draw hangs the GPU (the driver's
// IGAccelRenderCommandEncoder::writePSState reads past its data, i89). LLVM's StructurizeCFG (AMDGPU's, in the plugin's
// libLLVM) first rewrites such functions into single-entry single-exit regions steered by flow predicates, after merging
// their returns into one. Only where escapes nest deeply: some structurized functions fail in iCBE (vectorscale's and
// crt-guest-advanced's, whose escapes the emitter handles; a vectorscale pass with 11 on one path, 31 CALLs), so milder
// cases are left as they were. Measure: the most escaping edges on one path through a function, a call counting its
// callee's most (the plugin inlines later); from INTEL_STRUCTURIZE_MIN (default 12: that many made a shader bigger than the
// driver's buffer, and the first draw crashed the app; cleanEdge has 22) that function and its callees with escapes are
// rewritten, those without loops.

extern "C" void *createUnifyFunctionExitNodesPass() asm("__ZN4llvm32createUnifyFunctionExitNodesPassEv");
extern "C" void *createLowerSwitchPass() asm("__ZN4llvm21createLowerSwitchPassEv");
extern "C" void *createStructurizeCFGPass(bool skipUniformRegions) asm("__ZN4llvm24createStructurizeCFGPassEb");
extern "C" void *globalPassRegistry() asm("_LLVMGetGlobalPassRegistry");
extern "C" void registerLoopInfo(void *passRegistry) asm("__ZN4llvm33initializeLoopInfoWrapperPassPassERNS_12PassRegistryE");
// legacy::FunctionPassManager::add(Pass *), which LLVMCreateFunctionPassManagerForModule's manager is
extern "C" void functionPassManagerAdd(LLVMPassManagerRef passes, void *pass) asm("__ZN4llvm6legacy19FunctionPassManager3addEPNS_4PassE");

namespace escapes {
// A function's blocks by index, block 0 the entry; index `exit` is a virtual block after each block without successors.
struct Graph {
    std::vector<LLVMBasicBlockRef> blocks;
    std::vector<std::vector<int>> successors, predecessors;
    int exit = 0;
};
static Graph graphOf(LLVMValueRef f) {
    Graph g;
    std::map<LLVMBasicBlockRef, int> index;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb)) {
        index[bb] = (int)g.blocks.size();
        g.blocks.push_back(bb);
    }
    g.exit = (int)g.blocks.size();
    g.successors.resize(g.exit + 1);
    g.predecessors.resize(g.exit + 1);
    for (int i = 0; i < g.exit; i++) {
        LLVMValueRef term = LLVMGetBasicBlockTerminator(g.blocks[i]);
        unsigned n = term ? LLVMGetNumSuccessors(term) : 0;
        for (unsigned k = 0; k < n; k++) g.successors[i].push_back(index[LLVMGetSuccessor(term, k)]);
        if (!n) g.successors[i].push_back(g.exit);
    }
    for (int i = 0; i <= g.exit; i++)
        for (int s : g.successors[i]) g.predecessors[s].push_back(i);
    return g;
}
static std::vector<int> postOrder(const std::vector<std::vector<int>> &edges, int root) {
    std::vector<int> order;
    std::vector<char> seen(edges.size());
    std::vector<std::pair<int, size_t>> stack{{root, 0}};
    seen[root] = 1;
    while (!stack.empty()) {
        auto &[node, next] = stack.back();
        if (next < edges[node].size()) {
            int s = edges[node][next++];
            if (!seen[s]) {
                seen[s] = 1;
                stack.push_back({s, 0});
            }
        } else {
            order.push_back(node);
            stack.pop_back();
        }
    }
    return order;
}
// Immediate dominators over `edges` from `root` (Cooper, Harvey and Kennedy); -1 where `root` doesn't reach
static std::vector<int> immediateDominators(const std::vector<std::vector<int>> &edges, const std::vector<std::vector<int>> &reverse,
                                            int root) {
    std::vector<int> order = postOrder(edges, root), rank(edges.size(), -1), idom(edges.size(), -1);
    for (size_t i = 0; i < order.size(); i++) rank[order[i]] = (int)i;
    idom[root] = root;
    for (bool changed = true; changed;) {
        changed = false;
        for (auto it = order.rbegin(); it != order.rend(); ++it) {
            if (*it == root) continue;
            int candidate = -1;
            for (int p : reverse[*it]) {
                if (idom[p] < 0) continue;
                if (candidate < 0) { candidate = p; continue; }
                int a = candidate, b = p;
                while (a != b) {
                    while (rank[a] < rank[b]) a = idom[a];
                    while (rank[b] < rank[a]) b = idom[b];
                }
                candidate = a;
            }
            if (candidate >= 0 && idom[*it] != candidate) {
                idom[*it] = candidate;
                changed = true;
            }
        }
    }
    return idom;
}
class DominatorTree {
public:
    DominatorTree(const std::vector<std::vector<int>> &edges, const std::vector<std::vector<int>> &reverse, int root)
        : parent(immediateDominators(edges, reverse, root)), entered(edges.size()), left(edges.size()) {
        std::vector<std::vector<int>> children(edges.size());
        for (int i = 0; i < (int)parent.size(); i++)
            if (parent[i] >= 0 && i != root) children[parent[i]].push_back(i);
        int clock = 0;
        for (std::vector<std::pair<int, size_t>> path{{root, 0}}; !path.empty();) {
            auto &[node, next] = path.back();
            if (!next) entered[node] = ++clock;
            if (next < children[node].size()) {
                const int child = children[node][next++];
                path.push_back({child, 0});
            } else {
                left[node] = ++clock;
                path.pop_back();
            }
        }
    }
    int operator[](int block) const { return parent[block]; }  // its immediate dominator, the root's is itself, -1: not reached
    bool dominates(int a, int b) const {
        if (a == b) return true;
        return a >= 0 && b >= 0 && parent[a] >= 0 && parent[b] >= 0 && entered[a] < entered[b] && left[b] < left[a];
    }

private:
    std::vector<int> parent, entered, left;  // the last two: when a walk through the tree came to a block and left it for good
};
// escaping[i][k]: block i's k-th successor edge leaves an if (a branch block dominating i) somewhere other than where its
// arms meet (the branch block's immediate post-dominator)
static std::vector<std::vector<char>> escapingEdges(const Graph &g, const DominatorTree &idom, const DominatorTree &ipdom) {
    std::vector<std::vector<char>> escaping(g.exit);
    for (int u = 0; u < g.exit; u++) {
        escaping[u].assign(g.successors[u].size(), 0);
        if (idom[u] < 0) continue;
        for (size_t k = 0; k < g.successors[u].size(); k++) {
            int v = g.successors[u][k];
            if (v == g.exit) continue;
            for (int b = u;; b = idom[b]) {
                int merge = ipdom[b];
                bool inRegion = g.successors[b].size() == 2 && merge >= 0 && u != merge && ipdom.dominates(merge, u);
                bool leaves = v != merge && !(idom.dominates(b, v) && ipdom.dominates(merge, v));
                if (inRegion && leaves) {
                    escaping[u][k] = 1;
                    break;
                }
                if (idom[b] == b) break;
            }
        }
    }
    return escaping;
}
struct Function {
    bool hasEscapes = false, hasLoop = false;
    unsigned most = 0;  // escaping edges on one path, callees' counted at their calls
    std::vector<LLVMValueRef> callees;
};
using Functions = std::map<LLVMValueRef, Function>;
static const Function &measure(LLVMValueRef f, Functions &functions) {
    if (auto it = functions.find(f); it != functions.end()) return it->second;
    functions[f];  // an entry before the callees' (a recursive call then counts 0)
    Graph g = graphOf(f);
    const DominatorTree idom(g.successors, g.predecessors, 0), ipdom(g.predecessors, g.successors, g.exit);
    std::vector<std::vector<char>> escaping = escapingEdges(g, idom, ipdom);
    std::vector<unsigned> callWeight(g.exit), best(g.exit + 1);
    std::vector<LLVMValueRef> callees;
    for (int i = 0; i < g.exit; i++)
        for (LLVMValueRef inst = LLVMGetFirstInstruction(g.blocks[i]); inst; inst = LLVMGetNextInstruction(inst)) {
            LLVMValueRef callee = LLVMIsACallInst(inst) ? LLVMGetCalledValue(inst) : nullptr;
            if (!callee || !LLVMIsAFunction(callee) || LLVMIsDeclaration(callee) || callee == f) continue;
            callWeight[i] += measure(callee, functions).most;
            callees.push_back(callee);
        }
    bool hasEscapes = false, hasLoop = false;
    for (int u : postOrder(g.successors, 0)) {  // successors before their block: the longest path from each block
        if (u == g.exit) continue;
        unsigned longest = 0;
        for (size_t k = 0; k < g.successors[u].size(); k++) {
            int v = g.successors[u][k];
            if (v != g.exit && idom.dominates(v, u)) {  // back to a loop header
                hasLoop = true;
                continue;
            }
            hasEscapes |= escaping[u][k];
            longest = std::max(longest, escaping[u][k] + best[v]);
        }
        best[u] = callWeight[u] + longest;
    }
    Function &stored = functions[f];
    stored.hasEscapes = hasEscapes;
    stored.hasLoop = hasLoop;
    stored.most = best[0];
    stored.callees = callees;
    return stored;
}
static void markWithCallees(LLVMValueRef f, const Functions &functions, std::set<LLVMValueRef> &marked) {
    if (!marked.insert(f).second) return;
    for (LLVMValueRef callee : functions.at(f).callees) markWithCallees(callee, functions, marked);
}
}  // namespace escapes

static LLVMPassManagerRef newStructurizingPasses(LLVMModuleRef module) {
    registerLoopInfo(globalPassRegistry());  // StructurizeCFG needs it but doesn't register it, and neither does Haswell's plugin
    LLVMPassManagerRef passes = LLVMCreateFunctionPassManagerForModule(module);
    functionPassManagerAdd(passes, createUnifyFunctionExitNodesPass());  // StructurizeCFG leaves a function's top region as it is
    functionPassManagerAdd(passes, createLowerSwitchPass());
    functionPassManagerAdd(passes, createStructurizeCFGPass(false));
    LLVMInitializeFunctionPassManager(passes);
    return passes;
}
static unsigned structurizerMinimum() {
    const char *setting = getenv("INTEL_STRUCTURIZE_MIN");
    return setting ? (unsigned)atoi(setting) : 12;
}
// The functions whose escapes nest deeply, with their callees.
static std::set<LLVMValueRef> functionsToStructurize(LLVMModuleRef module, escapes::Functions &functions) {
    std::set<LLVMValueRef> marked;
    if (disabled("INTEL_STRUCTURIZE_FIX")) return marked;
    const unsigned minimum = structurizerMinimum();
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        if (LLVMGetFirstBasicBlock(f) && escapes::measure(f, functions).most >= minimum) escapes::markWithCallees(f, functions, marked);
    return marked;
}
static thread_local bool compilingWithoutStructurizer;
static thread_local unsigned structurizedInThisRequest;
static unsigned structurizeNestedEscapes(LLVMModuleRef module) {
    if (compilingWithoutStructurizer) return 0;
    escapes::Functions functions;
    unsigned structurized = 0;
    LLVMPassManagerRef passes = nullptr;
    for (LLVMValueRef f : functionsToStructurize(module, functions)) {
        const escapes::Function &measured = functions.at(f);
        if (!measured.hasEscapes || measured.hasLoop) continue;
        if (!passes) passes = newStructurizingPasses(module);
        structurized += LLVMRunFunctionPassManager(passes, f) != 0;
    }
    if (passes) {
        LLVMFinalizeFunctionPassManager(passes);
        LLVMDisposePassManager(passes);
    }
    structurizedInThisRequest += structurized;
    return structurized;
}

// iCBE refuses some structurized functions that it compiles as they were (RetroArch's xbrz-freescale), and their escape counts
// don't tell them from cleanEdge's, which needs the structurizer. So a request that fails after its functions were structurized
// is compiled again without that, from the module's bitcode as it came: a clone would share the argument metadata, which
// Haswell's plugin rewrites while it compiles. The plugin compiles on the thread that calls it, and the module stays the
// caller's. The arguments are the same in both plugins; the ones without a name are passed on as they are.
struct WithoutStructurizer {
    WithoutStructurizer() { compilingWithoutStructurizer = true; }
    ~WithoutStructurizer() { compilingWithoutStructurizer = false; }
};
// A call through a visible_function_table has no function the plugin could compile in, and its uniformity analysis crashes on that, and with it the
// compiler service, which macOS starts again only after 10 seconds: each such shader kept an app waiting, and gave it no reason. It's refused
// before the plugin sees it. A shader that never gets to such a call is fine: the clean-up takes the call out. (n90)
static bool callsThroughTable(LLVMValueRef instruction) {
    if (!LLVMIsACallInst(instruction)) return false;
    LLVMValueRef called = LLVMGetCalledValue(instruction);
    return !LLVMIsAConstant(called) && !LLVMIsAInlineAsm(called);
}
static bool callsThroughTables(LLVMModuleRef module) {
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef block = LLVMGetFirstBasicBlock(f); block; block = LLVMGetNextBasicBlock(block))
            for (LLVMValueRef i = LLVMGetFirstInstruction(block); i; i = LLVMGetNextInstruction(i))
                if (callsThroughTable(i)) return true;
    return false;
}
static void takeOutUnreachedCode(LLVMModuleRef module) {
    LLVMPassManagerRef cleanUp = LLVMCreatePassManager();
    LLVMAddCFGSimplificationPass(cleanUp);
    LLVMRunPassManager(cleanUp, module);
    LLVMDisposePassManager(cleanUp);
}
static const char *reasonToRefuse(LLVMModuleRef module) {
    if (disabled("INTEL_REFUSE_TABLES_FIX") || !callsThroughTables(module)) return nullptr;
    takeOutUnreachedCode(module);
    return callsThroughTables(module) ? "This GPU's compiler does not support visible_function_table" : nullptr;
}
using BuildRequest = int (*)(void *compiler, void *request, uintptr_t, unsigned flags, LLVMModuleRef module, uintptr_t,
                             uintptr_t, uintptr_t, uintptr_t, void **reply, size_t *replySize, char **message);
static BuildRequest originalBuildRequest;
static int hookedBuildRequest(void *compiler, void *request, uintptr_t a2, unsigned flags, LLVMModuleRef module, uintptr_t a5,
                              uintptr_t a6, uintptr_t a7, uintptr_t a8, void **reply, size_t *replySize, char **message) {
    if (const char *reason = module ? reasonToRefuse(module) : nullptr) {
        if (logging()) fprintf(stderr, "[inteltex] refused: %s\n", reason);
        if (message) *message = strdup(reason);
        return 1;
    }
    escapes::Functions functions;
    LLVMMemoryBufferRef asItCame = module && !functionsToStructurize(module, functions).empty() ? LLVMWriteBitcodeToMemoryBuffer(module) : nullptr;
    structurizedInThisRequest = 0;
    int result = originalBuildRequest(compiler, request, a2, flags, module, a5, a6, a7, a8, reply, replySize, message);
    LLVMModuleRef fresh = nullptr;
    if (result && asItCame && structurizedInThisRequest && !LLVMParseBitcodeInContext2(LLVMGetModuleContext(module), asItCame, &fresh)) {
        if (logging()) fprintf(stderr, "[inteltex] the structurized shader didn't compile (%d): compiling it without the structurizer\n", result);
        WithoutStructurizer duringThisCall;
        result = originalBuildRequest(compiler, request, a2, flags, fresh, a5, a6, a7, a8, reply, replySize, message);
    }
    if (fresh) LLVMDisposeModule(fresh);
    if (asItCame) LLVMDisposeMemoryBuffer(asItCame);
    return result;
}
static void hookBuildRequest(void *plugin) {
    if (void *entry = dlsym(plugin, "MTLCompilerBuildRequestWithOptions"))
        originalBuildRequest = (BuildRequest)hookFunction((unsigned char *)entry, (void *)hookedBuildRequest);
    if (logging()) fprintf(stderr, "[inteltex] MTLCompilerBuildRequestWithOptions %s\n", originalBuildRequest ? "hooked" : "NOT hooked");
}

// ---- private arrays that are never in use together ------------------------------------------------------------------
// The plugin gives every private array its own scratch memory, and the driver refuses a pipeline whose fragment shader needs
// more than 64 KB of it per thread (allocatePerUnitThreadCount: "Compilation failed"), 8 KB for each of 8 pixels.
// RetroArch's crt-geom keeps the tables of 24 phosphor masks in branches of their own, in two inlined copies of a function:
// 40 arrays, 13 KB. In a fragment function with more than kPrivateBudget bytes of private variables, arrays of one type share
// their memory if no path through the function uses both. (Arrays used one after the other could share too, but the back end may
// forward the first one's loads past the stores to the second: i17, i87.)
namespace sharing {
enum { kPrivateBudget = 6144, kArrayKind = 11, kStructKind = 10 };  // the rest of the 8 KB is for the registers iCBE spills
static unsigned privateBytes(LLVMTypeRef type) {  // roughly: no padding between struct members
    int kind = LLVMGetTypeKind(type);
    if (kind == kArrayKind) return LLVMGetArrayLength(type) * privateBytes(LLVMGetElementType(type));
    if (kind == kStructKind) {
        unsigned bytes = 0;
        for (unsigned i = 0; i < LLVMCountStructElementTypes(type); i++) bytes += privateBytes(LLVMStructGetTypeAtIndex(type, i));
        return bytes;
    }
    if (unsigned n = lanes(type)) return (n == 3 ? 4 : n) * privateBytes(LLVMGetElementType(type));
    if (kind == kTypeKindInteger) return (LLVMGetIntTypeWidth(type) + 7) / 8;
    return kind == 1 /* half */ ? 2 : kind == 2 /* float */ ? 4 : 8;
}
static bool isConstantOne(LLVMValueRef value) { return LLVMIsAConstantInt(value) && LLVMConstIntGetZExtValue(value) == 1; }
using Blocks = std::set<int>;
static void collectBlocks(LLVMValueRef pointer, const std::map<LLVMBasicBlockRef, int> &indexOf, Blocks &blocks) {  // that use the array
    for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (LLVMIsAGetElementPtrInst(user) || LLVMIsABitCastInst(user))
            collectBlocks(user, indexOf, blocks);
        else
            blocks.insert(indexOf.at(LLVMGetInstructionParent(user)));
    }
}
static bool hasVariableIndex(LLVMValueRef pointer) {
    for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (LLVMIsAGetElementPtrInst(user))
            for (int i = 1; i < LLVMGetNumOperands(user); i++)
                if (!LLVMIsAConstantInt(LLVMGetOperand(user, i))) return true;
        if ((LLVMIsAGetElementPtrInst(user) || LLVMIsABitCastInst(user)) && hasVariableIndex(user)) return true;
    }
    return false;
}
using Reach = std::vector<std::vector<char>>;  // [a][b]: a path of at least one edge leads from block a to block b
static bool exclusive(const Blocks &some, const Blocks &others, const Reach &reach) {
    for (int a : some)
        for (int b : others)
            if (a == b || reach[a][b] || reach[b][a]) return false;
    return true;
}
struct Slot {  // an array that others were folded into
    LLVMValueRef array;
    std::vector<Blocks> users;
};
static unsigned shareWithin(LLVMValueRef f) {
    std::vector<LLVMValueRef> arrays;
    unsigned total = 0;
    for (LLVMValueRef inst = LLVMGetFirstInstruction(LLVMGetFirstBasicBlock(f)); inst; inst = LLVMGetNextInstruction(inst)) {
        if (!LLVMIsAAllocaInst(inst) || !isConstantOne(LLVMGetOperand(inst, 0))) continue;
        LLVMTypeRef type = LLVMGetAllocatedType(inst);
        total += privateBytes(type);
        int kind = LLVMGetTypeKind(type);
        if ((kind == kArrayKind || kind == kStructKind) && onlyDirectAccesses(inst)) arrays.push_back(inst);
    }
    if (total <= kPrivateBudget) return 0;
    escapes::Graph g = escapes::graphOf(f);
    std::map<LLVMBasicBlockRef, int> indexOf;
    Reach reach(g.exit, std::vector<char>(g.exit + 1));
    for (int block = 0; block < g.exit; block++) {
        indexOf[g.blocks[block]] = block;
        for (int s : g.successors[block])
            if (!reach[block][s])
                for (int reached : escapes::postOrder(g.successors, s)) reach[block][reached] = 1;
    }
    // Arrays with constant indices only leave the memory, unless they share it with one that has a variable index
    std::map<std::pair<LLVMTypeRef, bool>, std::vector<Slot>> slots;
    unsigned shared = 0;
    for (LLVMValueRef array : arrays) {
        Blocks blocks;
        collectBlocks(array, indexOf, blocks);
        std::vector<Slot> &candidates = slots[{LLVMGetAllocatedType(array), hasVariableIndex(array)}];
        auto slot = std::find_if(candidates.begin(), candidates.end(), [&](const Slot &s) {
            return LLVMGetAlignment(s.array) == LLVMGetAlignment(array) &&
                   std::all_of(s.users.begin(), s.users.end(), [&](const Blocks &other) { return exclusive(blocks, other, reach); });
        });
        if (slot == candidates.end()) {
            candidates.push_back({array, {blocks}});
            continue;
        }
        slot->users.push_back(blocks);
        LLVMReplaceAllUsesWith(array, slot->array);  // the slot's own alloca comes first in the entry block
        LLVMInstructionEraseFromParent(array);
        shared++;
    }
    return shared;
}
}  // namespace sharing
static unsigned sharePrivateArrays(LLVMModuleRef module) {
    if (disabled("INTEL_PRIVATE_SHARING_FIX")) return 0;
    unsigned shared = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        if (LLVMGetFirstBasicBlock(f) && isEntry(module, "air.fragment", f)) shared += sharing::shareWithin(f);
    return shared;
}

// ---- halfword vectors viewed as bytes in vertex and fragment functions --------------------------------------------
// as_type<uchar4>(ushort2) and as_type<char4>(short2) abort the compile of a vertex or fragment function in
// IGILTargetLowering::ReplaceNodeResults (i62; compute functions are right). In such modules each of these bitcasts
// becomes its bytes, put together lane by lane from shifted halfwords. Runs after the other rewrites.
static unsigned splitHalfwordBytes(LLVMModuleRef module) {
    if (disabled("INTEL_HALFWORD_BYTES_FIX")) return 0;
    if (!LLVMGetNamedMetadataNumOperands(module, "air.vertex") && !LLVMGetNamedMetadataNumOperands(module, "air.fragment")) return 0;
    enum { kBitCast = 41 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i8 = LLVMIntTypeInContext(context, 8), i32 = LLVMInt32TypeInContext(context);
    std::vector<LLVMValueRef> found;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMGetInstructionOpcode(inst) != kBitCast) continue;
                LLVMTypeRef to = LLVMTypeOf(inst), from = LLVMTypeOf(LLVMGetOperand(inst, 0));
                if (subwordBits(to) == 8 && subwordBits(from) == 16 && lanes(from) && lanes(to) == 2 * lanes(from)) found.push_back(inst);
            }
    if (found.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    for (LLVMValueRef inst : found) {
        LLVMPositionBuilderBefore(b, inst);
        LLVMValueRef halves = LLVMGetOperand(inst, 0), bytes = LLVMGetUndef(LLVMTypeOf(inst));
        for (unsigned k = 0; k < lanes(LLVMTypeOf(inst)); k++) {
            LLVMValueRef half = LLVMBuildZExt(b, LLVMBuildExtractElement(b, halves, LLVMConstInt(i32, k / 2, false), ""), i32, "");
            if (k & 1) half = LLVMBuildLShr(b, half, LLVMConstInt(i32, 8, false), "");
            bytes = LLVMBuildInsertElement(b, bytes, LLVMBuildTrunc(b, half, i8, ""), LLVMConstInt(i32, k, false), "");
        }
        LLVMReplaceAllUsesWith(inst, bytes);
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)found.size();
}

// ---- byte vectors viewed as halfwords on Ivy Bridge -----------------------------------------------------------------
// Ivy Bridge's iCBE reads a half of as_type<short2>(uchar4) / as_type<ushort2>(char4) (BPACK, then SUNPACK) wrong when
// a byte lane is a known 0 (i75; the stock compiler too). Such bitcasts become their halfwords put together with
// shifts, only where a byte lane is a known 0: elsewhere BPACK is right and the shifts could trip the narrow-shift
// handling instead. Runs after the other rewrites.
static bool knownZeroByteLane(LLVMValueRef v, int depth = 0) {
    enum { kAnd = 23, kInsertElement = 51 };
    if (depth > 8) return false;
    if (LLVMIsAConstantAggregateZero(v)) return true;
    bool data = LLVMIsAConstantDataSequential(v) != nullptr;
    if (data || LLVMIsAConstantVector(v)) {
        for (unsigned k = 0; k < lanes(LLVMTypeOf(v)); k++) {
            LLVMValueRef e = data ? LLVMGetElementAsConstant(v, k) : LLVMGetOperand(v, k);
            if (e && LLVMIsAConstantInt(e) && LLVMConstIntGetZExtValue(e) == 0) return true;
        }
        return false;
    }
    if (!LLVMIsAInstruction(v)) return false;
    int opcode = LLVMGetInstructionOpcode(v);
    if (opcode == kInsertElement) {
        LLVMValueRef x = LLVMGetOperand(v, 1);
        if (LLVMIsAConstantInt(x) && LLVMConstIntGetZExtValue(x) == 0) return true;
        return knownZeroByteLane(LLVMGetOperand(v, 0), depth + 1);
    }
    if (opcode == kAnd) return knownZeroByteLane(LLVMGetOperand(v, 0), depth + 1) || knownZeroByteLane(LLVMGetOperand(v, 1), depth + 1);
    return false;
}
static unsigned packByteHalfwords(LLVMModuleRef module) {
    if (disabled("INTEL_BYTE_HALFWORDS_FIX") || !ivyBridgePlugin) return 0;
    enum { kBitCast = 41 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i16 = LLVMIntTypeInContext(context, 16), i32 = LLVMInt32TypeInContext(context);
    std::vector<LLVMValueRef> found;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMGetInstructionOpcode(inst) != kBitCast) continue;
                LLVMTypeRef to = LLVMTypeOf(inst), from = LLVMTypeOf(LLVMGetOperand(inst, 0));
                if (subwordBits(from) == 8 && subwordBits(to) == 16 && lanes(to) && lanes(from) == 2 * lanes(to) &&
                    knownZeroByteLane(LLVMGetOperand(inst, 0)))
                    found.push_back(inst);
            }
    if (found.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    for (LLVMValueRef inst : found) {
        LLVMPositionBuilderBefore(b, inst);
        LLVMValueRef bytes = LLVMGetOperand(inst, 0), halves = LLVMGetUndef(LLVMTypeOf(inst));
        for (unsigned k = 0; k < lanes(LLVMTypeOf(inst)); k++) {
            LLVMValueRef low = LLVMBuildZExt(b, LLVMBuildExtractElement(b, bytes, LLVMConstInt(i32, 2 * k, false), ""), i32, "");
            LLVMValueRef high = LLVMBuildZExt(b, LLVMBuildExtractElement(b, bytes, LLVMConstInt(i32, 2 * k + 1, false), ""), i32, "");
            LLVMValueRef half = LLVMBuildOr(b, low, LLVMBuildShl(b, high, LLVMConstInt(i32, 8, false), ""), "");
            halves = LLVMBuildInsertElement(b, halves, LLVMBuildTrunc(b, half, i16, ""), LLVMConstInt(i32, k, false), "");
        }
        LLVMReplaceAllUsesWith(inst, halves);
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)found.size();
}

// ---- compares of byte and halfword vectors in vertex and fragment functions ----------------------------------------
// In vertex and fragment functions the back end's legalization of i8 / i16 vectors depends on how each was made:
// compares of byte vectors crashed the compiler service (SelectionDAG::getZeroExtendInReg) or came out wrong, and so
// did per-lane selects by them (i64); arithmetic and bitwise operations crashed the same way (i66). Such compares,
// selects and operations are done on <N x i32> lanes (extendLanes for vectors put together with insertelement, the
// packed word with shifts otherwise), and phis of such vectors get a 32-bit phi beside them.
// INTEL_NARROW_VECTOR_ARITH_FIX=0 leaves the arithmetic alone.
// The zero-extended lanes of a packed vector of i8 / i16 (16 or 32 bits), from its word: (word >> bits * k) & mask.
static LLVMValueRef unsignedValue(LLVMBuilderRef b, LLVMTypeRef i32, LLVMValueRef x) {
    unsigned bits = subwordBits(LLVMTypeOf(x)), n = lanes(LLVMTypeOf(x));
    LLVMValueRef word = n && n <= 16 ? wordOf(b, i32, x) : nullptr;
    if (!word) return nullptr;
    LLVMTypeRef words = LLVMVectorType(i32, n);
    LLVMValueRef zero[16], right[16], mask[16];
    for (unsigned k = 0; k < n; k++)
        zero[k] = LLVMConstInt(i32, 0, false), right[k] = LLVMConstInt(i32, bits * k, false), mask[k] = LLVMConstInt(i32, (1u << bits) - 1, false);
    LLVMValueRef v = LLVMBuildShuffleVector(b, LLVMBuildInsertElement(b, LLVMGetUndef(words), word, LLVMConstInt(i32, 0, false), ""),
                                            LLVMGetUndef(words), LLVMConstVector(zero, n), "");
    return LLVMBuildAnd(b, LLVMBuildLShr(b, v, LLVMConstVector(right, n), ""), LLVMConstVector(mask, n), "");
}
static unsigned widenNarrowVectorCompares(LLVMModuleRef module) {
    bool compares = !disabled("INTEL_NARROW_VECTOR_COMPARE_FIX"), arithmetic = !disabled("INTEL_NARROW_VECTOR_ARITH_FIX");
    if (!compares && !arithmetic) return 0;
    if (!LLVMGetNamedMetadataNumOperands(module, "air.vertex") && !LLVMGetNamedMetadataNumOperands(module, "air.fragment")) return 0;
    enum { kAdd = 8, kSub = 10, kMul = 12, kShl = 20, kLShr = 21, kAShr = 22, kAnd = 23, kOr = 24, kXor = 25, kICmp = 42, kPHI = 44,
           kSelect = 46, kIntSGT = 38, kIntSLE = 41 };
    LLVMTypeRef i32 = LLVMInt32TypeInContext(LLVMGetModuleContext(module));
    std::vector<LLVMValueRef> found, narrow;  // compares; selects and operations done on 32-bit lanes
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int op = LLVMGetInstructionOpcode(inst);
                bool vector = lanes(LLVMTypeOf(inst)) && subwordBits(LLVMTypeOf(inst));
                if (op == kICmp && compares && lanes(LLVMTypeOf(LLVMGetOperand(inst, 0))) && subwordBits(LLVMTypeOf(LLVMGetOperand(inst, 0))))
                    found.push_back(inst);
                else if (op == kSelect && compares && vector && lanes(LLVMTypeOf(LLVMGetOperand(inst, 0))))
                    narrow.push_back(inst);
                else if (arithmetic && vector && (op == kAdd || op == kSub || op == kMul || (op >= kShl && op <= kXor) || op == kPHI))
                    narrow.push_back(inst);
            }
    if (found.empty() && narrow.empty()) return 0;
    std::set<LLVMValueRef> isNarrow(narrow.begin(), narrow.end());
    std::map<LLVMValueRef, LLVMValueRef> wideOf;  // one of `narrow`, or the trunc that replaced it: its 32-bit lanes
    std::function<LLVMValueRef(LLVMValueRef)> wideValue;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    // v's lanes as <N x i32> before `at`: kind 0 with any high bits, 1 zero-extended, 2 sign-extended (renderLanes32 for
    // values that aren't one of `narrow`).
    auto operand = [&](LLVMValueRef v, LLVMValueRef at, int kind) -> LLVMValueRef {
        unsigned n = lanes(LLVMTypeOf(v)), bits = subwordBits(LLVMTypeOf(v));
        auto known = wideOf.find(v);
        LLVMValueRef w = known != wideOf.end() ? known->second : isNarrow.count(v) ? wideValue(v) : nullptr;
        LLVMPositionBuilderBefore(b, at);
        if (w && kind == 1) return LLVMBuildAnd(b, w, splat(LLVMConstInt(i32, (1u << bits) - 1, false), n), "");
        if (w && kind == 2) {
            LLVMValueRef s = splat(LLVMConstInt(i32, 32 - bits, false), n);
            return LLVMBuildAShr(b, LLVMBuildShl(b, w, s, ""), s, "");
        }
        if (w) return w;
        return renderLanes32(b, i32, v, kind == 2);
    };
    wideValue = [&](LLVMValueRef inst) -> LLVMValueRef {  // built before `inst`, from its operands' 32-bit lanes
        auto known = wideOf.find(inst);
        if (known != wideOf.end()) return known->second;
        int op = LLVMGetInstructionOpcode(inst);
        LLVMValueRef w;
        if (op == kPHI) {  // its incoming values are added below, once every operation has its 32-bit value
            LLVMPositionBuilderBefore(b, inst);
            return wideOf[inst] = LLVMBuildPhi(b, LLVMVectorType(i32, lanes(LLVMTypeOf(inst))), "");
        }
        if (op == kSelect) {
            LLVMValueRef x = operand(LLVMGetOperand(inst, 1), inst, 0), y = operand(LLVMGetOperand(inst, 2), inst, 0);
            LLVMPositionBuilderBefore(b, inst);
            w = LLVMBuildSelect(b, LLVMGetOperand(inst, 0), x, y, "");
        } else {  // the high bits matter for the value lshr / ashr shift and for every shift amount
            LLVMValueRef x = operand(LLVMGetOperand(inst, 0), inst, op == kLShr ? 1 : op == kAShr ? 2 : 0);
            LLVMValueRef y = operand(LLVMGetOperand(inst, 1), inst, op >= kShl && op <= kAShr ? 1 : 0);
            LLVMPositionBuilderBefore(b, inst);
            w = op == kAdd ? LLVMBuildAdd(b, x, y, "") : op == kSub ? LLVMBuildSub(b, x, y, "") : op == kMul ? LLVMBuildMul(b, x, y, "")
              : op == kShl ? LLVMBuildShl(b, x, y, "") : op == kLShr ? LLVMBuildLShr(b, x, y, "") : op == kAShr ? LLVMBuildAShr(b, x, y, "")
              : op == kAnd ? LLVMBuildAnd(b, x, y, "") : op == kOr ? LLVMBuildOr(b, x, y, "") : LLVMBuildXor(b, x, y, "");
        }
        wideOf[inst] = w;
        return w;
    };
    for (LLVMValueRef inst : narrow) wideValue(inst);
    for (LLVMValueRef inst : narrow) {  // phis: a loop-carried vector goes around the loop as 32-bit lanes
        if (LLVMGetInstructionOpcode(inst) != kPHI) continue;
        LLVMValueRef w = wideOf[inst];
        std::map<LLVMBasicBlockRef, LLVMValueRef> fromBlock;  // a switch with several cases to here: one value per block (i53)
        for (unsigned k = 0, n = LLVMCountIncoming(inst); k < n; k++) {
            LLVMBasicBlockRef from = LLVMGetIncomingBlock(inst, k);
            LLVMValueRef &value = fromBlock[from];
            if (!value) value = operand(LLVMGetIncomingValue(inst, k), LLVMGetBasicBlockTerminator(from), 0);
            LLVMAddIncoming(w, &value, &from, 1);
        }
    }
    for (LLVMValueRef inst : narrow) {  // the narrow vector for the other uses: stores, lane reads, casts, phis
        LLVMValueRef at = inst;
        while (LLVMIsAPHINode(at)) at = LLVMGetNextInstruction(at);  // (after the block's phis)
        LLVMPositionBuilderBefore(b, at);
        LLVMValueRef w = wideOf[inst], t = LLVMBuildTrunc(b, w, LLVMTypeOf(inst), "");
        LLVMReplaceAllUsesWith(inst, t);
        wideOf[t] = w;
    }
    for (LLVMValueRef inst : narrow) {
        wideOf.erase(inst);
        LLVMInstructionEraseFromParent(inst);
    }
    for (LLVMValueRef inst : found) {
        int predicate = LLVMGetICmpPredicate(inst);
        int kind = predicate >= kIntSGT && predicate <= kIntSLE ? 2 : 1;
        LLVMValueRef x = operand(LLVMGetOperand(inst, 0), inst, kind), y = operand(LLVMGetOperand(inst, 1), inst, kind);
        LLVMPositionBuilderBefore(b, inst);
        LLVMReplaceAllUsesWith(inst, LLVMBuildICmp(b, predicate, x, y, ""));
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)(found.size() + narrow.size());
}

// ---- compares of a 0/1 value with 1 in vertex and fragment functions --------------------------------------------------
// Inverting icmp eq (and (and x, 1), y), 1, the back end turns the compare of a 0/1 value into the value itself, drops
// the `& 1` and tests the whole register, so pixels where x & y had higher bits set took the wrong branch (i68). In
// such modules each icmp eq / ne of a value that can only be 0 or 1 with 1 becomes icmp ne / eq with 0.
static bool zeroOrOne(LLVMValueRef v, int depth = 0) {
    if (LLVMIsAConstantInt(v)) return LLVMConstIntGetZExtValue(v) <= 1;
    if (depth > 8 || !LLVMIsAInstruction(v)) return false;
    enum { kLShr = 21, kAnd = 23, kOr = 24, kXor = 25, kZExt = 31, kSelect = 46 };
    switch (LLVMGetInstructionOpcode(v)) {
    case kAnd: return zeroOrOne(LLVMGetOperand(v, 0), depth + 1) || zeroOrOne(LLVMGetOperand(v, 1), depth + 1);
    case kOr: case kXor: return zeroOrOne(LLVMGetOperand(v, 0), depth + 1) && zeroOrOne(LLVMGetOperand(v, 1), depth + 1);
    case kSelect: return zeroOrOne(LLVMGetOperand(v, 1), depth + 1) && zeroOrOne(LLVMGetOperand(v, 2), depth + 1);
    case kZExt: return LLVMGetTypeKind(LLVMTypeOf(LLVMGetOperand(v, 0))) == kTypeKindInteger && LLVMGetIntTypeWidth(LLVMTypeOf(LLVMGetOperand(v, 0))) == 1;
    case kLShr: {
        LLVMValueRef amount = LLVMGetOperand(v, 1);
        return LLVMIsAConstantInt(amount) && LLVMConstIntGetZExtValue(amount) == LLVMGetIntTypeWidth(LLVMTypeOf(v)) - 1;
    }
    default: return false;
    }
}
static unsigned bitTestCompares(LLVMModuleRef module) {
    if (disabled("INTEL_BIT_TEST_COMPARE_FIX")) return 0;
    if (!LLVMGetNamedMetadataNumOperands(module, "air.vertex") && !LLVMGetNamedMetadataNumOperands(module, "air.fragment")) return 0;
    enum { kICmp = 42, kIntEQ = 32, kIntNE = 33 };
    std::vector<LLVMValueRef> found;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMGetInstructionOpcode(inst) != kICmp || LLVMGetTypeKind(LLVMTypeOf(LLVMGetOperand(inst, 0))) != kTypeKindInteger) continue;
                int predicate = LLVMGetICmpPredicate(inst);
                LLVMValueRef one = LLVMGetOperand(inst, 1);
                if ((predicate == kIntEQ || predicate == kIntNE) && LLVMIsAConstantInt(one) && LLVMConstIntGetZExtValue(one) == 1 &&
                    !LLVMIsAConstant(LLVMGetOperand(inst, 0)) && zeroOrOne(LLVMGetOperand(inst, 0)))
                    found.push_back(inst);
            }
    if (found.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    for (LLVMValueRef inst : found) {
        LLVMPositionBuilderBefore(b, inst);
        LLVMValueRef v = LLVMGetOperand(inst, 0);
        LLVMReplaceAllUsesWith(inst, LLVMBuildICmp(b, LLVMGetICmpPredicate(inst) == kIntEQ ? kIntNE : kIntEQ, v, LLVMConstNull(LLVMTypeOf(v)), ""));
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)found.size();
}

// ---- 64-bit division and variable shifts in vertex and fragment functions ---------------------------------------------
// 64-bit division and remainder, and i64 shifts by a non-constant amount, crash the compiler service in vertex and
// fragment functions (i67; compute functions are right). In such modules, outside functions only kernels call, each is
// done on 32-bit halves: shifts as 32-bit shifts and a select on s & 32, division as 64 shift-and-subtract steps (a
// 65-bit remainder, so divisors above 2^63 are right). Division by zero gives all ones and the dividend.
// Conversions from float and half to 64-bit integers crash it too, since the plugin's library shifts by a variable in them (i122).
// They are done in halves as well: upper = |x| / 2^32, lower = |x| - upper * 2^32, both exact.
namespace int64 {
enum { kUDiv = 14, kSDiv = 15, kURem = 17, kSRem = 18, kShl = 20, kLShr = 21, kAShr = 22,
       kIntEQ = 32, kIntNE = 33, kIntUGT = 34, kIntUGE = 35, kIntULT = 36 };
struct Halves { LLVMValueRef lo, hi; };  // i32, or <N x i32> for <N x i64>

struct Builder {
    LLVMBuilderRef b;
    LLVMContextRef context;
    LLVMTypeRef i32, i64, type;  // type: i32 or <N x i32>
    unsigned n;
    LLVMValueRef c(unsigned v) { return splat(LLVMConstInt(i32, v, false), n); }
    LLVMValueRef shl(LLVMValueRef x, LLVMValueRef y) { return LLVMBuildShl(b, x, y, ""); }
    LLVMValueRef lshr(LLVMValueRef x, LLVMValueRef y) { return LLVMBuildLShr(b, x, y, ""); }
    LLVMValueRef ashr(LLVMValueRef x, LLVMValueRef y) { return LLVMBuildAShr(b, x, y, ""); }
    LLVMValueRef bitOr(LLVMValueRef x, LLVMValueRef y) { return LLVMBuildOr(b, x, y, ""); }
    LLVMValueRef bitXor(LLVMValueRef x, LLVMValueRef y) { return LLVMBuildXor(b, x, y, ""); }
    LLVMValueRef cmp(int predicate, LLVMValueRef x, LLVMValueRef y) { return LLVMBuildICmp(b, predicate, x, y, ""); }
    LLVMValueRef sel(LLVMValueRef c, LLVMValueRef x, LLVMValueRef y) { return LLVMBuildSelect(b, c, x, y, ""); }
    LLVMValueRef bit(LLVMValueRef condition) { return LLVMBuildZExt(b, condition, type, ""); }

    Halves split(LLVMValueRef v) {  // v: i64 or <N x i64>
        auto one = [&](LLVMValueRef s) -> Halves {
            return {LLVMBuildTrunc(b, s, i32, ""), LLVMBuildTrunc(b, LLVMBuildLShr(b, s, LLVMConstInt(i64, 32, false), ""), i32, "")};
        };
        if (!n) return one(v);
        Halves h = {LLVMGetUndef(type), LLVMGetUndef(type)};
        for (unsigned k = 0; k < n; k++) {
            LLVMValueRef index = LLVMConstInt(i32, k, false);
            Halves lane = one(LLVMBuildExtractElement(b, v, index, ""));
            h.lo = LLVMBuildInsertElement(b, h.lo, lane.lo, index, "");
            h.hi = LLVMBuildInsertElement(b, h.hi, lane.hi, index, "");
        }
        return h;
    }
    LLVMValueRef join(Halves h, LLVMTypeRef wide) {
        auto one = [&](LLVMValueRef lo, LLVMValueRef hi) {
            return LLVMBuildOr(b, LLVMBuildZExt(b, lo, i64, ""), LLVMBuildShl(b, LLVMBuildZExt(b, hi, i64, ""), LLVMConstInt(i64, 32, false), ""), "");
        };
        if (!n) return one(h.lo, h.hi);
        LLVMValueRef v = LLVMGetUndef(wide);
        for (unsigned k = 0; k < n; k++) {
            LLVMValueRef index = LLVMConstInt(i32, k, false);
            v = LLVMBuildInsertElement(b, v, one(LLVMBuildExtractElement(b, h.lo, index, ""), LLVMBuildExtractElement(b, h.hi, index, "")), index, "");
        }
        return v;
    }
    Halves add(Halves x, Halves y) {
        LLVMValueRef lo = LLVMBuildAdd(b, x.lo, y.lo, "");
        return {lo, LLVMBuildAdd(b, LLVMBuildAdd(b, x.hi, y.hi, ""), bit(cmp(kIntULT, lo, x.lo)), "")};
    }
    Halves negatedWhere(Halves x, LLVMValueRef mask) {  // mask: 0 or ~0 in each lane; ~x + 1 where it is ~0
        return add({bitXor(x.lo, mask), bitXor(x.hi, mask)}, {LLVMBuildAnd(b, mask, c(1), ""), c(0)});
    }
    Halves shifted(int op, Halves x, LLVMValueRef amount) {  // amount: the low half of the shift amount
        LLVMValueRef t = LLVMBuildAnd(b, amount, c(31), ""), back = LLVMBuildSub(b, c(31), t, "");
        LLVMValueRef far = cmp(kIntNE, LLVMBuildAnd(b, amount, c(32), ""), c(0));  // by 32..63
        if (op == kShl) {  // the bits moved up from lo: (lo >> 1) >> (31 - t), which is 0 for t = 0
            LLVMValueRef lo = shl(x.lo, t), hi = bitOr(shl(x.hi, t), lshr(lshr(x.lo, c(1)), back));
            return {sel(far, c(0), lo), sel(far, lo, hi)};
        }
        LLVMValueRef lo = bitOr(lshr(x.lo, t), shl(shl(x.hi, c(1)), back));
        LLVMValueRef hi = op == kAShr ? ashr(x.hi, t) : lshr(x.hi, t), fill = op == kAShr ? ashr(x.hi, c(31)) : c(0);
        return {sel(far, hi, lo), sel(far, fill, hi)};
    }
    LLVMValueRef floatToWord(LLVMValueRef x) {  // lane by lane: the plugin has no such conversion of vectors
        if (!n) return LLVMBuildFPToUI(b, x, i32, "");
        LLVMValueRef words = LLVMGetUndef(type);
        for (unsigned k = 0; k < n; k++) {
            LLVMValueRef index = LLVMConstInt(i32, k, false);
            words = LLVMBuildInsertElement(b, words, LLVMBuildFPToUI(b, LLVMBuildExtractElement(b, x, index, ""), i32, ""), index, "");
        }
        return words;
    }
    Halves converted(LLVMValueRef x, bool isSigned) {  // x: a float, half or vector of them
        LLVMTypeRef floats = shaped(LLVMFloatTypeInContext(context), n);
        if (LLVMTypeOf(x) != floats) x = LLVMBuildFPExt(b, x, floats, "");
        LLVMValueRef bits = LLVMBuildBitCast(b, x, type, ""), size = LLVMBuildBitCast(b, LLVMBuildAnd(b, bits, c(0x7fffffff), ""), floats, "");
        auto number = [&](double v) { return splat(LLVMConstReal(LLVMFloatTypeInContext(context), v), n); };
        LLVMValueRef hi = floatToWord(LLVMBuildFMul(b, size, number(0x1p-32), ""));
        LLVMValueRef rest = LLVMBuildFSub(b, size, LLVMBuildFMul(b, LLVMBuildUIToFP(b, hi, floats, ""), number(0x1p32), ""), "");
        const Halves result = {floatToWord(rest), hi};
        return isSigned ? negatedWhere(result, ashr(bits, c(31))) : result;
    }
    // x / y and x % y by 64 shift-and-subtract steps, in a loop between the end of `bb` (left without a terminator)
    // and `tail`
    void divide(LLVMBasicBlockRef bb, LLVMBasicBlockRef tail, Halves x, Halves y, Halves &q, Halves &r) {
        LLVMBasicBlockRef loop = LLVMAppendBasicBlockInContext(context, LLVMGetBasicBlockParent(bb), "");
        LLVMMoveBasicBlockAfter(loop, bb);
        LLVMPositionBuilderAtEnd(b, bb);
        LLVMBuildBr(b, loop);
        LLVMPositionBuilderAtEnd(b, loop);
        LLVMValueRef step = LLVMBuildPhi(b, i32, ""), xl = LLVMBuildPhi(b, type, ""), xh = LLVMBuildPhi(b, type, "");
        LLVMValueRef rl = LLVMBuildPhi(b, type, ""), rh = LLVMBuildPhi(b, type, ""), ql = LLVMBuildPhi(b, type, ""), qh = LLVMBuildPhi(b, type, "");
        LLVMValueRef top = cmp(kIntNE, lshr(rh, c(31)), c(0));  // bit 64 of 2r + (next bit of x)
        LLVMValueRef sh = bitOr(shl(rh, c(1)), lshr(rl, c(31))), sl = bitOr(shl(rl, c(1)), lshr(xh, c(31)));
        LLVMValueRef fits = bitOr(top, bitOr(cmp(kIntUGT, sh, y.hi), LLVMBuildAnd(b, cmp(kIntEQ, sh, y.hi), cmp(kIntUGE, sl, y.lo), "")));
        LLVMValueRef dl = LLVMBuildSub(b, sl, y.lo, ""), dh = LLVMBuildSub(b, LLVMBuildSub(b, sh, y.hi, ""), bit(cmp(kIntULT, sl, y.lo)), "");
        LLVMValueRef rl2 = sel(fits, dl, sl), rh2 = sel(fits, dh, sh);
        LLVMValueRef ql2 = bitOr(shl(ql, c(1)), bit(fits)), qh2 = bitOr(shl(qh, c(1)), lshr(ql, c(31)));
        LLVMValueRef xl2 = shl(xl, c(1)), xh2 = bitOr(shl(xh, c(1)), lshr(xl, c(31)));
        LLVMValueRef next = LLVMBuildAdd(b, step, LLVMConstInt(i32, 1, false), "");
        LLVMBuildCondBr(b, LLVMBuildICmp(b, kIntEQ, next, LLVMConstInt(i32, 64, false), ""), tail, loop);
        LLVMBasicBlockRef from[2] = {bb, loop};
        auto incoming = [&](LLVMValueRef phi, LLVMValueRef first, LLVMValueRef again) {
            LLVMValueRef values[2] = {first, again};
            LLVMAddIncoming(phi, values, from, 2);
        };
        incoming(step, LLVMConstInt(i32, 0, false), next);
        incoming(xl, x.lo, xl2), incoming(xh, x.hi, xh2);
        incoming(rl, c(0), rl2), incoming(rh, c(0), rh2), incoming(ql, c(0), ql2), incoming(qh, c(0), qh2);
        q = {ql2, qh2}, r = {rl2, rh2};
    }
};

// Moves `inst` and everything after it in its block into a new block right after it; the block is left without a terminator. The successors' phis follow
// and stay the same objects, as callers remember some: a loop of one block is its own successor.
static LLVMBasicBlockRef splitAt(LLVMBuilderRef b, LLVMContextRef context, LLVMValueRef inst) {
    LLVMBasicBlockRef bb = LLVMGetInstructionParent(inst);
    LLVMBasicBlockRef tail = LLVMAppendBasicBlockInContext(context, LLVMGetBasicBlockParent(bb), "");
    LLVMMoveBasicBlockAfter(tail, bb);
    replaceSuccessorsPhiUsesWith(bb, tail);
    for (LLVMValueRef v = inst, next; v; v = next) {
        next = LLVMGetNextInstruction(v);
        LLVMInstructionRemoveFromParent(v);
        LLVMPositionBuilderAtEnd(b, tail);
        LLVMInsertIntoBuilder(b, v);
    }
    return tail;
}
}  // namespace int64

// ---- the order of reads and writes of a texture (libIGIL-Metal) -----------------------------------------------------------
// Intel's library declares that reading a texture depends on no memory, which is wrong for one that the shader also writes: in `a = t.read(p); t.write(v, p);
// t.fence(); b = t.read(p);` instruction selection, which goes block by block, made one read of the two, and may move others past a write (n132). So where a
// function reads and writes textures, its writes and syncs get blocks of their own before that. LLVM's own passes believe the declaration as well: the one for
// loops' counters moved a read from before a loop that writes to behind it. They get the truth, and instruction selection, which needs it, the old declaration.
namespace textureOrder {
static bool (*originalLowerIntrinsics)(void *pass, LLVMValueRef f);
static bool isCallOf(LLVMValueRef inst, const char *start) {
    LLVMValueRef callee = LLVMIsACallInst(inst) ? LLVMGetCalledValue(inst) : nullptr;
    return callee && LLVMIsAFunction(callee) && !strncmp(LLVMGetValueName(callee), start, strlen(start));
}
static const long kAnyTexture = -1;
static long textureOf(LLVMValueRef readOrWrite) {  // a number for each texture, the last argument; an array's may not be known here
    LLVMValueRef last = LLVMGetOperand(readOrWrite, LLVMGetNumOperands(readOrWrite) - 2);  // the last operand is the function
    return LLVMIsAConstantInt(last) ? (long)LLVMConstIntGetZExtValue(last) : kAnyTexture;
}
static bool isWriteOrSync(LLVMValueRef inst) {
    if (isCallOf(inst, "llvm.igil.sync")) return true;
    if (!isCallOf(inst, "llvm.igil.") || flatten::hasAttribute(inst, LLVMGetCalledValue(inst), "readnone") || flatten::hasAttribute(inst, LLVMGetCalledValue(inst), "readonly")) return false;
    for (int i = 0; i < LLVMGetNumOperands(inst) - 1; i++)
        if (isHandleType(LLVMTypeOf(LLVMGetOperand(inst, i)))) return true;
    return false;
}
static unsigned separateWrites(LLVMValueRef f) {
    std::vector<LLVMValueRef> firstOfBlocks;  // where a run of writes and syncs begins or is over
    std::set<long> read, written;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb)) {
        LLVMValueRef before = nullptr;
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; before = inst, inst = LLVMGetNextInstruction(inst)) {
            if (isCallOf(inst, "llvm.igil.read.")) read.insert(textureOf(inst));
            else if (isCallOf(inst, "llvm.igil.write.")) written.insert(textureOf(inst));
            else if (isWriteOrSync(inst) && !isCallOf(inst, "llvm.igil.sync")) written.insert(kAnyTexture);  // an atomic
            const bool isBorder = before && !LLVMIsAPHINode(before) && isWriteOrSync(before) != isWriteOrSync(inst);
            if (isBorder && inst != LLVMGetBasicBlockTerminator(bb)) firstOfBlocks.push_back(inst);
        }
    }
    const bool readsWritten = !read.empty() && !written.empty() && (read.count(kAnyTexture) || written.count(kAnyTexture) ||
        std::any_of(read.begin(), read.end(), [&](long texture) { return written.count(texture) != 0; }));
    if (!readsWritten || firstOfBlocks.empty()) return 0;
    LLVMContextRef context = LLVMGetModuleContext(LLVMGetGlobalParent(f));
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    for (LLVMValueRef first : firstOfBlocks) {
        LLVMBasicBlockRef before = LLVMGetInstructionParent(first), after = int64::splitAt(b, context, first);
        LLVMPositionBuilderAtEnd(b, before);
        LLVMBuildBr(b, after);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)firstOfBlocks.size();
}
static const char kDependsOnNothing[] = "readnone", kDependsOnMemory[] = "readonly";
static unsigned kindOf(const char *attribute) { return LLVMGetEnumAttributeKindForName(attribute, strlen(attribute)); }
static LLVMAttributeRef made(LLVMValueRef function, const char *attribute) {
    return LLVMCreateEnumAttribute(LLVMGetModuleContext(LLVMGetGlobalParent(function)), kindOf(attribute), 0);
}
static bool isReadOfWritable(LLVMValueRef read) {
    enum { kAccess = 3, kReadWrite = 3 };  // until the lowering, the last argument's low bits are the texture's access
    const long last = textureOf(read);
    return last == kAnyTexture || (last & kAccess) == kReadWrite;
}
static void redeclare(LLVMValueRef function, const char *from, const char *to) {
    LLVMRemoveEnumAttributeAtIndex(function, flatten::kFunctionIndex, kindOf(from));
    LLVMAddAttributeAtIndex(function, flatten::kFunctionIndex, made(function, to));
}
static std::vector<LLVMValueRef> readsDeclaredAs(LLVMModuleRef m, const char *attribute) {
    std::vector<LLVMValueRef> declarations;
    for (LLVMValueRef f = LLVMGetFirstFunction(m); f; f = LLVMGetNextFunction(f)) {
        const bool isRead = !strncmp(LLVMGetValueName(f), "llvm.igil.read.", strlen("llvm.igil.read."));
        if (isRead && LLVMGetEnumAttributeAtIndex(f, flatten::kFunctionIndex, kindOf(attribute))) declarations.push_back(f);
    }
    return declarations;
}
static unsigned tellWhatReadsDependOn(LLVMModuleRef m) {
    unsigned told = 0;
    for (LLVMValueRef declaration : readsDeclaredAs(m, kDependsOnNothing)) {
        std::vector<LLVMValueRef> ofWritable, others;
        for (LLVMUseRef use = LLVMGetFirstUse(declaration); use; use = LLVMGetNextUse(use))
            if (LLVMValueRef call = LLVMIsACallInst(LLVMGetUser(use))) (isReadOfWritable(call) ? ofWritable : others).push_back(call);
        if (ofWritable.empty()) continue;
        redeclare(declaration, kDependsOnNothing, kDependsOnMemory);
        for (LLVMValueRef call : ofWritable) LLVMRemoveCallSiteEnumAttribute(call, flatten::kFunctionIndex, kindOf(kDependsOnNothing));
        for (LLVMValueRef call : others) LLVMAddCallSiteAttribute(call, flatten::kFunctionIndex, made(declaration, kDependsOnNothing));
        told += (unsigned)ofWritable.size();
    }
    return told;
}
static bool (*originalInlineBuiltIns)(void *pass, LLVMModuleRef m);
static bool inlineBuiltIns(void *pass, LLVMModuleRef m) {  // the first pass after which all reads are there
    const bool changed = originalInlineBuiltIns(pass, m);
    const unsigned told = tellWhatReadsDependOn(m);
    if (told && logging()) fprintf(stderr, "[inteltex] %u read(s) of writable textures depend on memory\n", told);
    return changed || told;
}
static void *(*originalMakeInliner)(const void *subtarget, void *blocks, const void *machine, bool flag);
static void *makeInliner(const void *subtarget, void *blocks, const void *machine, bool flag) {  // needs the compiler's own objects, so the first real one is used
    void *pass = originalMakeInliner(subtarget, blocks, machine, flag);
    static std::once_flag once;
    std::call_once(once, [pass] {
        void **functions = *(void ***)pass;
        originalInlineBuiltIns = (decltype(originalInlineBuiltIns))hookFunction((unsigned char *)functions[kRunOnFunction], (void *)inlineBuiltIns);
        if (logging()) fprintf(stderr, "[inteltex] libIGIL-Metal: BiFInliner %s\n", originalInlineBuiltIns ? "hooked" : "NOT hooked");
    });
    return pass;
}
static bool lowerIntrinsics(void *pass, LLVMValueRef f) {
    for (LLVMValueRef declaration : readsDeclaredAs(LLVMGetGlobalParent(f), kDependsOnMemory)) redeclare(declaration, kDependsOnMemory, kDependsOnNothing);
    const bool changed = originalLowerIntrinsics(pass, f);
    const unsigned borders = separateWrites(f);
    if (borders && logging()) fprintf(stderr, "[inteltex] writes of textures kept in order with reads: %u border(s)\n", borders);
    return changed || borders;
}
static void hook(void *igil) {
    void *(*makePass)() = (void *(*)())dlsym(igil, "_Z31createIGILIntrinsicLoweringPassv");
    if (makePass && !disabled("INTEL_TEXTURE_ORDER_FIX")) {
        void *pass = makePass(), **functions = *(void ***)pass;
        originalLowerIntrinsics = (decltype(originalLowerIntrinsics))hookFunction((unsigned char *)functions[kRunOnFunction], (void *)lowerIntrinsics);
        ((void (*)(void *))functions[kDeletePass])(pass);
        // push rbp; mov rbp, rsp; push r15, r14, r12, rbx; mov r14, rdx
        static const unsigned char kMakeInliner[] = {0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x54, 0x53, 0x49, 0x89, 0xd6};
        void *entry = dlsym(igil, "_Z20createBiFInlinerPassPKN4llvm13IGILSubtargetEPNS_19AnnotationBlockInfoEPKNS_17IGILTargetMachineEb");
        if (entry && originalLowerIntrinsics) originalMakeInliner = (decltype(originalMakeInliner))hookFunction((unsigned char *)entry, (void *)makeInliner, kMakeInliner, sizeof kMakeInliner);
    }
    if (logging()) fprintf(stderr, "[inteltex] libIGIL-Metal: IGILIntrinsicLowering %s\n", originalLowerIntrinsics ? "hooked" : "NOT hooked");
}
}  // namespace textureOrder
static void hookTextureOrder(void *igil) { textureOrder::hook(igil); }

// ---- tables of buffers ----------------------------------------------------------------------------------------------
// A variable may pick from a table of buffers, as in `constant Light *lights[] = {first, second}; lights[i]->color`, which MoltenVK writes for Vulkan's arrays
// of buffers. In vertex and fragment functions the plugin read the shader's first buffer whatever was picked, and it refused tables of constant buffers
// (i166). A pick becomes a choice between the places it can be at, and LLVM makes values of the table's entries: splitBufferChoices knows such choices.
// The table can be any private variable with buffers in it: an array of structs, a struct with an array, arrays of arrays.
extern "C" void *createSROAPass() asm("__ZN4llvm14createSROAPassEv");
class BuffersInVariable {
public:
    BuffersInVariable(LLVMBuilderRef builder, LLVMValueRef variable) : b(builder), variable(variable) {}
    static bool isOne(LLVMValueRef value) { return LLVMIsAAllocaInst(value) && holdsBuffers(LLVMGetAllocatedType(value)); }
    bool arePickedByVariable() {
        return isOne(variable) && findAccesses(variable, {}) && std::any_of(accesses.begin(), accesses.end(), [](const Access &access) { return isPicked(access.place); });
    }
    void pickByChoice() {
        for (Access &access : accesses) {
            if (!isPicked(access.place)) continue;
            LLVMPositionBuilderBefore(b, access.instruction);
            if (LLVMIsALoadInst(access.instruction)) LLVMReplaceAllUsesWith(access.instruction, chosen(access.place, 0));
            else store(LLVMGetOperand(access.instruction, 0), access.place, 0, nullptr);
            LLVMInstructionEraseFromParent(access.instruction);
        }
    }

private:
    enum { kMostWays = 64 };
    using Place = std::vector<LLVMValueRef>;  // the indices of a part of the variable
    struct Access { LLVMValueRef instruction; Place place; };
    LLVMBuilderRef b;
    LLVMValueRef variable;
    std::vector<Access> accesses;

    static bool holdsBuffers(LLVMTypeRef type) {
        switch (LLVMGetTypeKind(type)) {
            case kTypeKindPointer: return (LLVMGetPointerAddressSpace(type) == 1 || LLVMGetPointerAddressSpace(type) == 2) && !isHandleType(type);
            case kTypeKindArray: return holdsBuffers(LLVMGetElementType(type));
            case kTypeKindStruct:
                for (unsigned k = 0; k < LLVMCountStructElementTypes(type); k++)
                    if (holdsBuffers(LLVMStructGetTypeAtIndex(type, k))) return true;
                return false;
            default: return false;
        }
    }
    static std::vector<LLVMValueRef> usersOf(LLVMValueRef value) {
        std::vector<LLVMValueRef> users;
        for (LLVMUseRef use = LLVMGetFirstUse(value); use; use = LLVMGetNextUse(use)) users.push_back(LLVMGetUser(use));
        return users;
    }
    static bool isPicked(const Place &place) {
        return std::any_of(place.begin(), place.end(), [](LLVMValueRef index) { return !LLVMIsAConstantInt(index); });
    }
    bool findAccesses(LLVMValueRef pointer, const Place &place) {  // false: something is done with a part of it that isn't known here
        for (LLVMValueRef user : usersOf(pointer)) {
            if (LLVMIsALoadInst(user) || (LLVMIsAStoreInst(user) && LLVMGetOperand(user, 0) != pointer)) {
                if (waysTo(place) > kMostWays) return false;
                accesses.push_back({user, place});
            } else if (LLVMIsAGetElementPtrInst(user) && isZero(LLVMGetOperand(user, 1))) {
                Place part = place;
                for (unsigned k = 2; k < (unsigned)LLVMGetNumOperands(user); k++) part.push_back(LLVMGetOperand(user, k));
                if (!findAccesses(user, part)) return false;
            } else if (!LLVMIsABitCastInst(user) || isPicked(place)) {  // a cast of a known part is for a copy, or marks its lifetime
                return false;
            }
        }
        return true;
    }
    static bool isZero(LLVMValueRef index) { return LLVMIsAConstantInt(index) && !LLVMConstIntGetZExtValue(index); }
    LLVMTypeRef typeAt(const Place &place, size_t depth) const {
        LLVMTypeRef type = LLVMGetAllocatedType(variable);
        for (size_t k = 0; k < depth; k++)
            type = LLVMGetTypeKind(type) == kTypeKindStruct ? LLVMStructGetTypeAtIndex(type, (unsigned)LLVMConstIntGetZExtValue(place[k])) : LLVMGetElementType(type);
        return type;
    }
    unsigned lengthAt(const Place &place, size_t depth) const {
        LLVMTypeRef type = typeAt(place, depth);
        return LLVMGetTypeKind(type) == kTypeKindArray ? LLVMGetArrayLength(type) : lanes(type);
    }
    unsigned long long waysTo(const Place &place) const {
        unsigned long long ways = 1;
        for (size_t k = 0; k < place.size(); k++)
            if (!LLVMIsAConstantInt(place[k])) ways *= lengthAt(place, k);
        return ways;
    }
    static size_t firstPicked(const Place &place, size_t from) {
        return std::find_if(place.begin() + from, place.end(), [](LLVMValueRef index) { return !LLVMIsAConstantInt(index); }) - place.begin();
    }
    LLVMValueRef addressOf(const Place &place) {
        Place indices = {LLVMConstInt(LLVMInt32TypeInContext(LLVMGetTypeContext(LLVMTypeOf(variable))), 0, false)};
        indices.insert(indices.end(), place.begin(), place.end());
        return LLVMBuildInBoundsGEP(b, variable, indices.data(), (unsigned)indices.size(), "");
    }
    LLVMValueRef chosen(Place place, size_t from) {
        const size_t picked = firstPicked(place, from);
        if (picked == place.size()) return LLVMBuildLoad(b, addressOf(place), "");
        LLVMValueRef index = place[picked], value = nullptr;
        for (unsigned k = 0, length = lengthAt(place, picked); k < length; k++) {
            place[picked] = LLVMConstInt(LLVMTypeOf(index), k, false);
            LLVMValueRef here = chosen(place, picked + 1);
            value = value ? LLVMBuildSelect(b, LLVMBuildICmp(b, kICmpEQ, index, place[picked], ""), here, value, "") : here;
        }
        return value;
    }
    void store(LLVMValueRef value, Place place, size_t from, LLVMValueRef isHere) {
        const size_t picked = firstPicked(place, from);
        if (picked == place.size()) {
            LLVMValueRef address = addressOf(place);
            LLVMBuildStore(b, LLVMBuildSelect(b, isHere, value, LLVMBuildLoad(b, address, ""), ""), address);
            return;
        }
        LLVMValueRef index = place[picked];
        for (unsigned k = 0, length = lengthAt(place, picked); k < length; k++) {
            place[picked] = LLVMConstInt(LLVMTypeOf(index), k, false);
            LLVMValueRef isThis = LLVMBuildICmp(b, kICmpEQ, index, place[picked], "");
            store(value, place, picked + 1, isHere ? LLVMBuildAnd(b, isHere, isThis, "") : isThis);
        }
    }
};
template <typename Visit>
static void eachInstruction(LLVMValueRef f, Visit visit) {
    for (LLVMBasicBlockRef block = LLVMGetFirstBasicBlock(f); block; block = LLVMGetNextBasicBlock(block))
        for (LLVMValueRef i = LLVMGetFirstInstruction(block); i; i = LLVMGetNextInstruction(i)) visit(i);
}
static bool passesBuffersInVariable(LLVMValueRef call) {
    if (!LLVMIsACallInst(call) || !LLVMIsAFunction(LLVMGetCalledValue(call)) || LLVMIsDeclaration(LLVMGetCalledValue(call))) return false;
    const std::vector<LLVMValueRef> arguments = argumentsOf(call);
    return std::any_of(arguments.begin(), arguments.end(), [](LLVMValueRef argument) {
        LLVMValueRef variable = LLVMGetTypeKind(LLVMTypeOf(argument)) == kTypeKindPointer ? allocaBase(argument) : nullptr;
        return variable && BuffersInVariable::isOne(variable);
    });
}
static void inlineCalleesWithTables(LLVMModuleRef module) {
    std::vector<LLVMValueRef> callers;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        bool passes = false;
        eachInstruction(f, [&](LLVMValueRef i) { passes = passes || passesBuffersInVariable(i); });
        if (passes) callers.push_back(f);
    }
    if (!callers.empty()) inlineCallees(module, callers);
}
static std::vector<BuffersInVariable> pickedTables(LLVMBuilderRef b, LLVMValueRef f) {
    std::vector<BuffersInVariable> tables;
    eachInstruction(f, [&](LLVMValueRef i) {
        if (BuffersInVariable table(b, i); table.arePickedByVariable()) tables.push_back(table);
    });
    return tables;
}
static unsigned choicesFromBufferTables(LLVMModuleRef module) {
    if (disabled("INTEL_BUFFER_TABLE_FIX")) return 0;
    inlineCalleesWithTables(module);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    LLVMPassManagerRef passes = LLVMCreateFunctionPassManagerForModule(module);
    functionPassManagerAdd(passes, createSROAPass());
    LLVMInitializeFunctionPassManager(passes);
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        std::vector<BuffersInVariable> tables = pickedTables(b, f);
        for (BuffersInVariable &table : tables) table.pickByChoice();
        if (!tables.empty()) LLVMRunFunctionPassManager(passes, f);
        fixed += tables.size();
    }
    LLVMFinalizeFunctionPassManager(passes);
    LLVMDisposePassManager(passes);
    LLVMDisposeBuilder(b);
    return fixed;
}

// ---- pointers chosen between buffers -------------------------------------------------------------------------------
// The front end makes one load of `c ? a[i] : b[j]`, through a pointer that a phi or select picks. In vertex and fragment
// functions the plugin names an access's buffer when it compiles the shader, and it named the first one: b[j] read a[j].
// In kernels it loops over the buffers that the SIMD group's threads picked; now and then that loop never ended, and
// pointers swapped in a loop read the wrong buffer (i101). So each buffer gets a pointer of its own, which follows the
// choices that lead to that buffer and stays at its start for the others, and a number tells which buffer was chosen. A
// load becomes one load per buffer and selects of their values; a store or a call is done for the chosen buffer only.
namespace choices {
static bool isChoice(LLVMValueRef v) { return LLVMIsAPHINode(v) || LLVMIsASelectInst(v); }
static bool pointsNowhere(LLVMValueRef v) { return LLVMIsUndef(v) || LLVMIsNull(v); }
static bool isStep(LLVMValueRef v) { return LLVMIsAGetElementPtrInst(v) || LLVMIsABitCastInst(v); }  // the same buffer as its operand
static bool isBufferPointer(LLVMValueRef v) {
    LLVMTypeRef type = LLVMTypeOf(v);
    if (LLVMGetTypeKind(type) != kTypeKindPointer) return false;
    unsigned space = LLVMGetPointerAddressSpace(type);
    return space == 1 || space == 2;
}
template <typename Visit>
static void eachSource(LLVMValueRef v, Visit visit) {  // the pointers v is made from
    if (LLVMIsAPHINode(v))
        for (unsigned i = 0, n = LLVMCountIncoming(v); i < n; i++) visit(LLVMGetIncomingValue(v, i));
    else if (LLVMIsASelectInst(v)) visit(LLVMGetOperand(v, 1)), visit(LLVMGetOperand(v, 2));
    else visit(LLVMGetOperand(v, 0));
}

// The buffers `pointer` can point into, or none if one of them isn't known at the function's start
static std::vector<LLVMValueRef> buffersOf(LLVMValueRef pointer) {
    std::vector<LLVMValueRef> buffers, open = {pointer};
    std::set<LLVMValueRef> seen;
    while (!open.empty()) {
        LLVMValueRef v = open.back();
        open.pop_back();
        if (!seen.insert(v).second || pointsNowhere(v)) continue;
        if (isChoice(v) || isStep(v)) eachSource(v, [&](LLVMValueRef source) { open.push_back(source); });
        else if (LLVMIsAArgument(v) || LLVMIsAConstant(v)) buffers.push_back(v);
        else return {};
    }
    std::sort(buffers.begin(), buffers.end());  // one order for every pointer of the function
    return buffers;
}

class Function {
public:
    Function(LLVMBuilderRef builder, LLVMValueRef function)
        : b(builder), f(function), context(LLVMGetTypeContext(LLVMTypeOf(function))), i32(LLVMInt32TypeInContext(context)) {}
    void split(LLVMValueRef access, unsigned operand, const std::vector<LLVMValueRef> &buffers) {
        if (LLVMIsALoadInst(access)) splitLoad(access, buffers);
        else splitAccess(access, operand, buffers);
    }
    LLVMValueRef number(LLVMValueRef buffer) { return LLVMConstInt(i32, numbers.emplace(buffer, (unsigned)numbers.size()).first->second, false); }
    // The number of the buffer `pointer` points into
    LLVMValueRef chosen(LLVMValueRef pointer) {
        if (LLVMIsUndef(pointer)) return LLVMGetUndef(i32);
        if (LLVMIsNull(pointer)) return LLVMConstInt(i32, ~0u, false);
        if (isStep(pointer)) return chosen(LLVMGetOperand(pointer, 0));
        if (!isChoice(pointer)) return number(pointer);
        auto known = chosenOf.find(pointer);
        if (known != chosenOf.end()) return known->second;
        if (LLVMIsASelectInst(pointer)) {
            LLVMValueRef first = chosen(LLVMGetOperand(pointer, 1)), second = chosen(LLVMGetOperand(pointer, 2));
            return chosenOf[pointer] = selectLike(pointer, first, second);
        }
        LLVMValueRef phi = chosenOf[pointer] = phiLike(pointer, i32);  // known before its sources: a loop's lead back here
        fillLike(pointer, phi, [&](LLVMValueRef source) { return chosen(source); });
        return phi;
    }
    // Does `access` once for each buffer, with the pointer that pointerFor(buffer) gives, where `which` is that buffer's number
    template <typename PointerFor>
    void splitAmong(LLVMValueRef access, unsigned operand, LLVMValueRef which, const std::vector<LLVMValueRef> &buffers, PointerFor pointerFor) {
        LLVMTypeRef type = LLVMTypeOf(access);
        bool returns = LLVMGetTypeKind(type) != 0;  // void
        LLVMValueRef value = returns ? LLVMGetUndef(type) : nullptr;
        for (LLVMValueRef buffer : buffers) {
            LLVMValueRef to = pointerFor(buffer);
            LLVMBasicBlockRef before = LLVMGetInstructionParent(access), after = int64::splitAt(b, context, access);
            LLVMBasicBlockRef only = LLVMAppendBasicBlockInContext(context, f, "");
            LLVMMoveBasicBlockAfter(only, before);
            LLVMPositionBuilderAtEnd(b, before);
            LLVMBuildCondBr(b, LLVMBuildICmp(b, kICmpEQ, which, number(buffer), ""), only, after);
            LLVMPositionBuilderAtEnd(b, only);
            LLVMValueRef done = cloneInto(access, operand, to);
            LLVMBuildBr(b, after);
            if (!returns) continue;
            LLVMPositionBuilderBefore(b, access);
            LLVMValueRef phi = LLVMBuildPhi(b, type, ""), values[2] = {value, done};
            LLVMBasicBlockRef from[2] = {before, only};
            LLVMAddIncoming(phi, values, from, 2);
            value = phi;
        }
        if (returns) LLVMReplaceAllUsesWith(access, value);
        LLVMInstructionEraseFromParent(access);
    }

private:
    LLVMBuilderRef b;
    LLVMValueRef f;
    LLVMContextRef context;
    LLVMTypeRef i32;
    std::map<LLVMValueRef, unsigned> numbers;
    std::map<LLVMValueRef, LLVMValueRef> chosenOf;
    std::map<std::pair<LLVMValueRef, LLVMValueRef>, LLVMValueRef> intoOf;

    LLVMValueRef phiLike(LLVMValueRef phi, LLVMTypeRef type) {
        LLVMPositionBuilderBefore(b, phi);
        return LLVMBuildPhi(b, type, "");
    }
    template <typename Value>
    void fillLike(LLVMValueRef phi, LLVMValueRef made, Value value) {
        for (unsigned i = 0, n = LLVMCountIncoming(phi); i < n; i++) {
            LLVMValueRef v = value(LLVMGetIncomingValue(phi, i));
            LLVMBasicBlockRef from = LLVMGetIncomingBlock(phi, i);
            LLVMAddIncoming(made, &v, &from, 1);
        }
    }
    LLVMValueRef selectLike(LLVMValueRef select, LLVMValueRef first, LLVMValueRef second) {
        LLVMPositionBuilderBefore(b, select);
        return LLVMBuildSelect(b, LLVMGetOperand(select, 0), first, second, "");
    }
    LLVMValueRef startOf(LLVMValueRef buffer, LLVMTypeRef type) {
        if (LLVMTypeOf(buffer) == type) return buffer;
        if (LLVMIsAConstant(buffer)) return LLVMConstBitCast(buffer, type);
        LLVMPositionBuilderBefore(b, LLVMGetFirstInstruction(LLVMGetFirstBasicBlock(f)));
        return LLVMBuildBitCast(b, buffer, type, "");
    }
    // `pointer` where it points into `buffer`; elsewhere somewhere from the buffer's start on: what's read there isn't used
    LLVMValueRef into(LLVMValueRef buffer, LLVMValueRef pointer) {
        if (pointer == buffer) return buffer;
        auto key = std::make_pair(buffer, pointer);
        auto known = intoOf.find(key);
        if (known != intoOf.end()) return known->second;
        LLVMTypeRef type = LLVMTypeOf(pointer);
        if (LLVMIsAPHINode(pointer)) {
            LLVMValueRef phi = intoOf[key] = phiLike(pointer, type);
            fillLike(pointer, phi, [&](LLVMValueRef source) { return into(buffer, source); });
            return phi;
        }
        if (LLVMIsASelectInst(pointer)) {
            LLVMValueRef first = into(buffer, LLVMGetOperand(pointer, 1)), second = into(buffer, LLVMGetOperand(pointer, 2));
            return intoOf[key] = selectLike(pointer, first, second);
        }
        if (!isStep(pointer)) return intoOf[key] = startOf(buffer, type);
        LLVMValueRef source = into(buffer, LLVMGetOperand(pointer, 0)), step = LLVMInstructionClone(pointer);
        LLVMSetOperand(step, 0, source);
        if (LLVMIsAGetElementPtrInst(step)) LLVMSetIsInBounds(step, false);
        LLVMPositionBuilderBefore(b, pointer);
        LLVMInsertIntoBuilder(b, step);
        return intoOf[key] = step;
    }
    LLVMValueRef cloneInto(LLVMValueRef access, unsigned operand, LLVMValueRef pointer) {
        LLVMValueRef clone = LLVMInstructionClone(access);
        LLVMSetOperand(clone, operand, pointer);
        LLVMInsertIntoBuilder(b, clone);
        return clone;
    }
    void splitLoad(LLVMValueRef load, const std::vector<LLVMValueRef> &buffers) {
        LLVMValueRef pointer = LLVMGetOperand(load, 0), which = chosen(pointer), value = nullptr;
        for (LLVMValueRef buffer : buffers) {
            LLVMValueRef from = into(buffer, pointer);
            LLVMPositionBuilderBefore(b, load);
            LLVMValueRef loaded = cloneInto(load, 0, from);
            value = value ? LLVMBuildSelect(b, LLVMBuildICmp(b, kICmpEQ, which, number(buffer), ""), loaded, value, "") : loaded;
        }
        LLVMReplaceAllUsesWith(load, value);
        LLVMInstructionEraseFromParent(load);
    }
    void splitAccess(LLVMValueRef access, unsigned operand, const std::vector<LLVMValueRef> &buffers) {
        LLVMValueRef pointer = LLVMGetOperand(access, operand);
        splitAmong(access, operand, chosen(pointer), buffers, [&](LLVMValueRef buffer) { return into(buffer, pointer); });
    }
};

// In a kernel the plugin also loops for a pointer that a select picks within one buffer (it can follow a phi's). There the
// access gets the buffer's start plus a chosen offset in bytes. (32 bits: no buffer of these GPUs has offsets that need more.)
class Offsets {
public:
    Offsets(LLVMBuilderRef builder, LLVMTargetDataRef dataLayout, LLVMContextRef context)
        : b(builder), layout(dataLayout), i8(LLVMInt8TypeInContext(context)), i32(LLVMInt32TypeInContext(context)), i64(LLVMInt64TypeInContext(context)) {}
    static bool isPickedBySelect(LLVMValueRef pointer) {
        return isPicked(pointer, [](LLVMValueRef v) { return LLVMIsASelectInst(v) != nullptr; });
    }
    static bool isPickedByPhi(LLVMValueRef pointer) {
        return isPicked(pointer, [](LLVMValueRef v) { return LLVMIsAPHINode(v) != nullptr; });
    }
    template <typename Picks>
    static bool isPicked(LLVMValueRef pointer, Picks picks) {
        std::vector<LLVMValueRef> open = {pointer};
        std::set<LLVMValueRef> seen;
        while (!open.empty()) {
            LLVMValueRef v = open.back();
            open.pop_back();
            if (picks(v)) return true;
            if (seen.insert(v).second && (isChoice(v) || isStep(v))) eachSource(v, [&](LLVMValueRef source) { open.push_back(source); });
        }
        return false;
    }
    void useFor(LLVMValueRef access, unsigned operand, LLVMValueRef buffer) {
        LLVMValueRef pointer = LLVMGetOperand(access, operand), chosen = offset(pointer);
        LLVMTypeRef type = LLVMTypeOf(pointer), bytes = LLVMPointerType(i8, LLVMGetPointerAddressSpace(type));
        LLVMPositionBuilderBefore(b, access);
        LLVMValueRef wide = LLVMBuildSExt(b, chosen, i64, ""), at = LLVMBuildGEP(b, LLVMBuildBitCast(b, buffer, bytes, ""), &wide, 1, "");
        LLVMSetOperand(access, operand, LLVMBuildBitCast(b, at, type, ""));
    }
    LLVMValueRef elementFor(LLVMValueRef load, LLVMValueRef array) {  // the element of an array of pointers that `load` reads
        LLVMValueRef pointer = LLVMGetOperand(load, 0), chosen = offset(pointer);
        LLVMPositionBuilderBefore(b, load);
        LLVMValueRef indices[2] = {LLVMConstInt(i64, 0, false), LLVMBuildZExt(b, LLVMBuildLShr(b, chosen, constant(3), ""), i64, "")};
        return LLVMBuildLoad(b, LLVMBuildInBoundsGEP(b, array, indices, 2, ""), "");
    }
    LLVMValueRef bytesInto(LLVMValueRef pointer) { return offset(pointer); }
    bool isAt(LLVMValueRef pointer, unsigned long long bytes) {
        LLVMValueRef fixed = offset(pointer);
        return LLVMIsAConstantInt(fixed) && LLVMConstIntGetZExtValue(fixed) == bytes;
    }
    bool isAtFixedMultipleOf(LLVMValueRef pointer, unsigned bytes) {
        LLVMValueRef fixed = offset(pointer);
        return LLVMIsAConstantInt(fixed) && LLVMConstIntGetZExtValue(fixed) % bytes == 0;
    }
    struct Word { LLVMValueRef address, shift; };
    // The 32-bit word of the private `variable` that the byte `further` after the pointer is in, and that byte's first bit
    Word wordAround(LLVMValueRef access, LLVMValueRef pointer, LLVMValueRef variable, unsigned further) {
        LLVMValueRef bytes = offset(pointer);
        LLVMPositionBuilderBefore(b, access);
        bytes = LLVMBuildAdd(b, bytes, constant(further), "");
        LLVMValueRef words = LLVMBuildBitCast(b, variable, LLVMPointerType(i32, 0), ""), index = LLVMBuildLShr(b, bytes, constant(2), "");
        return {LLVMBuildGEP(b, words, &index, 1, ""), LLVMBuildShl(b, LLVMBuildAnd(b, bytes, constant(3), ""), constant(3), "")};
    }

private:
    LLVMBuilderRef b;
    LLVMTargetDataRef layout;
    LLVMTypeRef i8, i32, i64;
    std::map<LLVMValueRef, LLVMValueRef> offsets;

    LLVMValueRef constant(unsigned long long bytes) { return LLVMConstInt(i32, bytes, false); }
    LLVMValueRef as32Bits(LLVMValueRef index) {
        unsigned width = LLVMGetIntTypeWidth(LLVMTypeOf(index));
        return width == 32 ? index : width > 32 ? LLVMBuildTrunc(b, index, i32, "") : LLVMBuildSExt(b, index, i32, "");
    }
    LLVMValueRef offset(LLVMValueRef pointer) {  // from the start of the buffer it points into
        if (!isChoice(pointer) && !isStep(pointer)) return constant(0);
        auto known = offsets.find(pointer);
        if (known != offsets.end()) return known->second;
        if (LLVMIsASelectInst(pointer)) {
            LLVMValueRef first = offset(LLVMGetOperand(pointer, 1)), second = offset(LLVMGetOperand(pointer, 2));
            LLVMPositionBuilderBefore(b, pointer);
            return offsets[pointer] = LLVMBuildSelect(b, LLVMGetOperand(pointer, 0), first, second, "");
        }
        if (LLVMIsAPHINode(pointer)) {
            LLVMPositionBuilderBefore(b, pointer);
            LLVMValueRef phi = offsets[pointer] = LLVMBuildPhi(b, i32, "");  // known before its sources: a loop's lead back here
            for (unsigned i = 0, n = LLVMCountIncoming(pointer); i < n; i++) {
                LLVMValueRef source = offset(LLVMGetIncomingValue(pointer, i));
                LLVMBasicBlockRef from = LLVMGetIncomingBlock(pointer, i);
                LLVMAddIncoming(phi, &source, &from, 1);
            }
            return phi;
        }
        LLVMValueRef source = offset(LLVMGetOperand(pointer, 0));
        return offsets[pointer] = LLVMIsAGetElementPtrInst(pointer) ? stepped(source, pointer) : source;
    }
    LLVMValueRef stepped(LLVMValueRef source, LLVMValueRef gep) {
        LLVMPositionBuilderBefore(b, gep);
        LLVMTypeRef type = LLVMTypeOf(LLVMGetOperand(gep, 0));
        for (unsigned k = 1; k < (unsigned)LLVMGetNumOperands(gep); k++) {
            LLVMValueRef index = LLVMGetOperand(gep, k), step;
            if (LLVMGetTypeKind(type) == kTypeKindStruct) {
                unsigned field = (unsigned)LLVMConstIntGetZExtValue(index);
                step = constant(LLVMOffsetOfElement(layout, type, field));
                type = LLVMStructGetTypeAtIndex(type, field);
            } else {
                type = LLVMGetElementType(type);
                step = LLVMBuildMul(b, as32Bits(index), constant(LLVMABISizeOfType(layout, type)), "");
            }
            source = LLVMBuildAdd(b, source, step, "");
        }
        return source;
    }
};

struct Access { LLVMValueRef inst; unsigned operand; std::vector<LLVMValueRef> buffers; };
// The buffer pointers f's loads, stores and calls use, if a choice or step made them
template <typename Visit>
static void eachAccess(LLVMValueRef f, Visit visit) {
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
            bool load = LLVMIsALoadInst(inst), store = LLVMIsAStoreInst(inst), call = LLVMIsACallInst(inst);
            if ((!load && !store && !call) || (load && LLVMGetTypeKind(LLVMTypeOf(inst)) == kTypeKindPointer)) continue;
            unsigned first = store ? 1 : 0, end = call ? LLVMGetNumOperands(inst) - 1 : first + 1;  // a call's last is the callee
            for (unsigned k = first; k < end; k++) {
                LLVMValueRef pointer = LLVMGetOperand(inst, k);
                if (isBufferPointer(pointer) && (isChoice(pointer) || isStep(pointer))) visit(inst, k, pointer);
            }
        }
}
static bool canBeNull(LLVMValueRef pointer) {
    std::vector<LLVMValueRef> open = {pointer};
    std::set<LLVMValueRef> seen;
    while (!open.empty()) {
        LLVMValueRef v = open.back();
        open.pop_back();
        if (LLVMIsNull(v)) return true;
        if (seen.insert(v).second && (isChoice(v) || isStep(v))) eachSource(v, [&](LLVMValueRef source) { open.push_back(source); });
    }
    return false;
}
// f's accesses through pointers chosen between buffers, or between one and null where the plugin has no addresses; of a call with several such pointers
// only the first
static std::vector<Access> accessesOf(LLVMValueRef f, bool hasAddresses) {
    std::vector<Access> accesses;
    eachAccess(f, [&](LLVMValueRef inst, unsigned operand, LLVMValueRef pointer) {
        if (!accesses.empty() && accesses.back().inst == inst) return;
        std::vector<LLVMValueRef> buffers = buffersOf(pointer);
        if (buffers.size() > 1 || (buffers.size() == 1 && !hasAddresses && canBeNull(pointer))) accesses.push_back({inst, operand, buffers});
    });
    return accesses;
}
static std::vector<Access> accessesWithinOneBuffer(LLVMValueRef f) {
    std::vector<Access> accesses;
    eachAccess(f, [&](LLVMValueRef inst, unsigned operand, LLVMValueRef pointer) {
        if (!Offsets::isPickedBySelect(pointer)) return;
        std::vector<LLVMValueRef> buffers = buffersOf(pointer);
        if (buffers.size() == 1) accesses.push_back({inst, operand, buffers});
    });
    return accesses;
}
static bool choosesPointers(LLVMValueRef f) {
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
            if (isChoice(inst) && isBufferPointer(inst)) return true;
    return false;
}
}  // namespace choices
static unsigned splitBufferChoices(LLVMModuleRef module) {
    if (disabled("INTEL_BUFFER_CHOICE_FIX")) return 0;
    LLVMBuilderRef b = nullptr;
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstBasicBlock(f) || !choices::choosesPointers(f)) continue;
        if (!b) b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
        choices::Function function(b, f);
        const bool hasAddresses = kernelOnly(module, f);
        for (auto accesses = choices::accessesOf(f, hasAddresses); !accesses.empty(); accesses = choices::accessesOf(f, hasAddresses))
            for (const choices::Access &access : accesses) function.split(access.inst, access.operand, access.buffers), fixed++;
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// ---- buffer pointers compared ---------------------------------------------------------------------------------------
// In vertex and fragment functions every buffer has the address 0 for the plugin: it crashed where a shader asks if a pointer is null, and took any two buffers
// for the same one (i167). The buffers' numbers are compared, and where in them the pointers are. Whether the app has set a buffer can't be known there:
// one that the function takes counts as set. Kernels have the addresses, but a null that was chosen wasn't null for them: there the chosen buffer is asked.
class BufferCompares {
public:
    BufferCompares(LLVMBuilderRef builder, LLVMTargetDataRef layout, LLVMValueRef function, bool hasAddresses)
        : b(builder), function(builder, function), offsets(builder, layout, LLVMGetTypeContext(LLVMTypeOf(function))), hasAddresses(hasAddresses) {}
    bool isWrong(LLVMValueRef inst) const {
        if (!LLVMIsAICmpInst(inst) || !choices::isBufferPointer(LLVMGetOperand(inst, 0))) return false;
        if (LLVMGetICmpPredicate(inst) != kICmpEQ && LLVMGetICmpPredicate(inst) != kICmpNE) return false;
        LLVMValueRef first = LLVMGetOperand(inst, 0), second = LLVMGetOperand(inst, 1);
        if (LLVMIsNull(first)) std::swap(first, second);
        std::vector<LLVMValueRef> buffers = choices::buffersOf(first), others = choices::buffersOf(second);
        if (buffers.empty() || (others.empty() && !LLVMIsNull(second))) return false;
        if (hasAddresses) return LLVMIsNull(second) && choices::canBeNull(first);
        return LLVMIsNull(second) || buffers.size() > 1 || buffers != others;
    }
    void correct(LLVMValueRef compare) {
        LLVMValueRef first = LLVMGetOperand(compare, 0), second = LLVMGetOperand(compare, 1);
        if (LLVMIsNull(first)) std::swap(first, second);
        LLVMValueRef isSame = LLVMIsNull(second) ? isNull(compare, first) : isSamePlace(compare, first, second);
        LLVMReplaceAllUsesWith(compare, LLVMGetICmpPredicate(compare) == kICmpEQ ? isSame : LLVMBuildNot(b, isSame, ""));
        LLVMInstructionEraseFromParent(compare);
    }

private:
    LLVMBuilderRef b;
    choices::Function function;
    choices::Offsets offsets;
    bool hasAddresses;

    LLVMValueRef isNull(LLVMValueRef compare, LLVMValueRef pointer) {
        LLVMValueRef number = function.chosen(pointer), nowhere = function.chosen(LLVMConstNull(LLVMTypeOf(pointer)));
        LLVMPositionBuilderBefore(b, compare);
        LLVMValueRef result = LLVMBuildICmp(b, kICmpEQ, number, nowhere, "");
        if (!hasAddresses) return result;
        for (LLVMValueRef buffer : choices::buffersOf(pointer)) {
            LLVMValueRef isMissing = LLVMBuildICmp(b, kICmpEQ, buffer, LLVMConstNull(LLVMTypeOf(buffer)), "");
            result = LLVMBuildOr(b, result, LLVMBuildAnd(b, LLVMBuildICmp(b, kICmpEQ, number, function.chosen(buffer), ""), isMissing, ""), "");
        }
        return result;
    }
    LLVMValueRef isSamePlace(LLVMValueRef compare, LLVMValueRef first, LLVMValueRef second) {
        LLVMValueRef numbers[2] = {function.chosen(first), function.chosen(second)}, places[2] = {offsets.bytesInto(first), offsets.bytesInto(second)};
        LLVMPositionBuilderBefore(b, compare);
        return LLVMBuildAnd(b, LLVMBuildICmp(b, kICmpEQ, numbers[0], numbers[1], ""), LLVMBuildICmp(b, kICmpEQ, places[0], places[1], ""), "");
    }
};
static unsigned compareBufferNumbers(LLVMModuleRef module) {
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    if (disabled("INTEL_BUFFER_COMPARE_FIX") || !dataLayout) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout);
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstBasicBlock(f)) continue;
        BufferCompares compares(b, layout, f, kernelOnly(module, f));
        std::vector<LLVMValueRef> wrong;
        eachInstruction(f, [&](LLVMValueRef inst) { if (compares.isWrong(inst)) wrong.push_back(inst); });
        for (LLVMValueRef compare : wrong) compares.correct(compare);
        fixed += wrong.size();
    }
    LLVMDisposeTargetData(layout);
    LLVMDisposeBuilder(b);
    return fixed;
}

static unsigned chooseBufferOffsets(LLVMModuleRef module) {
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    if (disabled("INTEL_BUFFER_CHOICE_FIX") || !dataLayout) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout);
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstBasicBlock(f) || !kernelOnly(module, f) || !choices::choosesPointers(f)) continue;
        choices::Offsets offsets(b, layout, context);
        for (const choices::Access &access : choices::accessesWithinOneBuffer(f)) offsets.useFor(access.inst, access.operand, access.buffers[0]), fixed++;
    }
    LLVMDisposeTargetData(layout);
    LLVMDisposeBuilder(b);
    return fixed;
}

// The plugin follows an array's textures and samplers through an index. A choice between their addresses ended it: a phi, as from a choice in a choice
// (i121), and a select, as from any choice between two textures (i136). Their load is done at a chosen index. The front end may pick between local copies
// of the elements, one variable each: those variables become the elements first. So does a copy of a whole array, as a function gets that takes it by value:
// where a variable also picked from the array itself, what was read through the copy was 0 (i137).
static bool isHandleArray(LLVMValueRef v) {
    LLVMTypeRef type = LLVMTypeOf(v), array = LLVMGetTypeKind(type) == kTypeKindPointer ? LLVMGetElementType(type) : type;
    return LLVMIsAArgument(v) && LLVMGetTypeKind(array) == kTypeKindArray && isHandleType(LLVMGetElementType(array));
}
static LLVMValueRef elementOfHandleArray(LLVMValueRef v) {  // the address v was loaded from, if that is a constant place in such an array
    LLVMValueRef from = LLVMIsALoadInst(v) ? LLVMGetOperand(v, 0) : nullptr;
    if (!from || !LLVMIsAGetElementPtrInst(from) || !isHandleArray(LLVMGetOperand(from, 0))) return nullptr;
    for (unsigned k = 1; k < (unsigned)LLVMGetNumOperands(from); k++)
        if (!LLVMIsAConstantInt(LLVMGetOperand(from, k))) return nullptr;
    return from;
}
static unsigned long long placeOfHandle(LLVMValueRef load) {  // a load that elementOfHandleArray knows
    LLVMValueRef address = LLVMGetOperand(load, 0);
    return LLVMConstIntGetZExtValue(LLVMGetOperand(address, (unsigned)LLVMGetNumOperands(address) - 1));
}
// An atomic on an element that a variable picks is done on the chosen one: a branch for each, as the tag of step 1 names one texture (i130). So is
// everything else with an array's writable textures. The plugin looks the element's number up in private memory, and iCBE takes it from one
// thread: threads that picked different ones all wrote to the first one's, and where a constant picks, some wrote to a number that no texture has, which
// hung the GPU (i132). In vertex functions samples with a picked sampler are too, on Haswell as well: iCBE took both vertices of a pair to the first one's
// sampler (i134).
static bool isTextureAtomic(LLVMValueRef inst) {
    const std::string name = LLVMIsACallInst(inst) ? calledName(inst) : "";
    return coherent::hasPrefix(name, "air.atomic_") && name.find("_explicit_texture_") != std::string::npos;
}
static bool isWritableArray(LLVMModuleRef module, LLVMValueRef array) {
    LLVMValueRef function = LLVMGetParamParent(array);
    unsigned param = 0;
    while (LLVMGetParam(function, param) != array) param++;
    bool isWritable = false;
    forEachEntryPoint(module, [&](const EntryPoint &entry) {
        if (entry.operands.size() < 3 || entry.function() != function) return;
        for (LLVMValueRef description : metadataOperands(entry.operands[2])) {
            std::vector<LLVMValueRef> fields = metadataOperands(description);
            if (fields.empty() || metadataInt(fields[0]) != (long)param) continue;
            for (LLVMValueRef field : fields) isWritable |= isString(field, "air.write") || isString(field, "air.read_write");
        }
    });
    return isWritable;
}
struct PickedAccess { LLVMValueRef call, array; unsigned operand; };  // operand: the texture's or sampler's, which the call gets from the array
enum { kTextureOperand = 0, kSamplerOperand = 1 };
static LLVMValueRef arrayPickedFrom(LLVMValueRef call, unsigned operand) {  // the array that the operand is loaded from, at a place that isn't fixed
    LLVMValueRef handle = LLVMIsACallInst(call) && LLVMGetNumOperands(call) > (int)operand + 1 ? LLVMGetOperand(call, operand) : nullptr;
    if (!handle || !LLVMIsALoadInst(handle) || elementOfHandleArray(handle)) return nullptr;
    std::vector<LLVMValueRef> arrays = choices::buffersOf(LLVMGetOperand(handle, 0));
    return arrays.size() == 1 && isHandleArray(arrays[0]) ? arrays[0] : nullptr;
}
struct PickedPlace { unsigned operand = 0, count = 0; };  // of an address in arrays and structs: the first index that isn't fixed, and how many elements it picks from
static PickedPlace pickedPlaceIn(LLVMValueRef address) {
    enum { kFirstOfPlaces = 1 };  // operand 0 is where the address starts, 1 steps over whole ones of that
    if (!LLVMIsAGetElementPtrInst(address) || !LLVMIsAConstantInt(LLVMGetOperand(address, kFirstOfPlaces))) return {};
    LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(LLVMGetOperand(address, 0)));
    for (unsigned k = kFirstOfPlaces + 1, n = (unsigned)LLVMGetNumOperands(address); k < n; k++) {
        LLVMValueRef index = LLVMGetOperand(address, k);
        const bool isArray = LLVMGetTypeKind(type) == kTypeKindArray;
        if (!LLVMIsAConstantInt(index)) return isArray ? PickedPlace{k, LLVMGetArrayLength(type)} : PickedPlace{};
        if (!isArray && LLVMGetTypeKind(type) != kTypeKindStruct) return {};
        type = isArray ? LLVMGetElementType(type) : LLVMStructGetTypeAtIndex(type, (unsigned)LLVMConstIntGetZExtValue(index));
    }
    return {};
}
static LLVMValueRef loadElement(LLVMBuilderRef b, LLVMValueRef address, unsigned picked, unsigned element) {
    std::vector<LLVMValueRef> place;
    for (unsigned i = 1, n = (unsigned)LLVMGetNumOperands(address); i < n; i++) {
        LLVMValueRef index = LLVMGetOperand(address, i);
        place.push_back(i == picked ? LLVMConstInt(LLVMTypeOf(index), element, false) : index);
    }
    return LLVMBuildLoad(b, LLVMBuildInBoundsGEP(b, LLVMGetOperand(address, 0), place.data(), (unsigned)place.size(), ""), "");
}
static void doForEachElement(LLVMBuilderRef b, LLVMContextRef context, LLVMValueRef access, unsigned operand) {
    enum { kIntEQ = 32 };
    const LLVMValueRef handle = LLVMGetOperand(access, operand), address = LLVMGetOperand(handle, 0);
    const auto [picked, count] = pickedPlaceIn(address);
    if (!count) return;
    const LLVMValueRef index = LLVMGetOperand(address, picked);
    LLVMBasicBlockRef asking = LLVMGetInstructionParent(access), after = int64::splitAt(b, context, access);
    std::vector<LLVMValueRef> results;
    std::vector<LLVMBasicBlockRef> blocks;
    for (unsigned k = 0; k < count; k++) {
        LLVMBasicBlockRef own = asking;
        if (const bool isLast = k + 1 == count; !isLast) {
            own = LLVMAppendBasicBlockInContext(context, LLVMGetBasicBlockParent(after), "");
            LLVMBasicBlockRef others = LLVMAppendBasicBlockInContext(context, LLVMGetBasicBlockParent(after), "");
            LLVMMoveBasicBlockAfter(own, asking), LLVMMoveBasicBlockAfter(others, own);
            LLVMPositionBuilderAtEnd(b, asking);
            LLVMBuildCondBr(b, LLVMBuildICmp(b, kIntEQ, index, LLVMConstInt(LLVMTypeOf(index), k, false), ""), own, others);
            asking = others;
        }
        LLVMPositionBuilderAtEnd(b, own);
        LLVMValueRef element = loadElement(b, address, picked, k), copy = LLVMInstructionClone(access);
        LLVMInsertIntoBuilder(b, copy);
        LLVMSetOperand(copy, operand, element);
        LLVMBuildBr(b, after);
        results.push_back(copy), blocks.push_back(own);
    }
    if (LLVMGetFirstUse(access)) {
        LLVMPositionBuilderBefore(b, LLVMGetFirstInstruction(after));
        LLVMValueRef result = LLVMBuildPhi(b, LLVMTypeOf(access), "");
        LLVMAddIncoming(result, results.data(), blocks.data(), (unsigned)results.size());
        LLVMReplaceAllUsesWith(access, result);
    }
    LLVMInstructionEraseFromParent(access);
    if (!LLVMGetFirstUse(handle)) LLVMInstructionEraseFromParent(handle);
}
static bool loadsHandle(LLVMValueRef inst) {
    if (!LLVMIsALoadInst(inst)) return false;
    LLVMTypeRef type = LLVMTypeOf(inst);
    return isHandleType(type) || (LLVMGetTypeKind(type) == kTypeKindInteger && LLVMGetIntTypeWidth(type) == 64);
}
struct HandleCopy { LLVMValueRef variable, element = nullptr; std::vector<LLVMValueRef> writes; bool isPicked = false; };  // writes: and lifetime marks
static bool isLifetimeMark(LLVMValueRef inst) { return LLVMIsACallInst(inst) && coherent::hasPrefix(calledName(inst), "llvm.lifetime."); }
static bool followCopy(LLVMValueRef pointer, HandleCopy &copy, std::set<LLVMValueRef> &seen) {  // false if it isn't one element's copy throughout
    if (!seen.insert(pointer).second) return true;
    for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (LLVMIsALoadInst(user)) continue;
        if (choices::isChoice(user) || LLVMIsABitCastInst(user)) {
            copy.isPicked |= choices::isChoice(user);
            if (!followCopy(user, copy, seen)) return false;
        } else if (isLifetimeMark(user)) {
            copy.writes.push_back(user);
        } else {
            if (!LLVMIsAStoreInst(user) || LLVMGetOperand(user, 1) != copy.variable || copy.element) return false;
            copy.element = elementOfHandleArray(LLVMGetOperand(user, 0));
            if (!copy.element) return false;
            copy.writes.push_back(user);
        }
    }
    return true;
}
static void dropHandleCopies(LLVMBuilderRef b, LLVMValueRef f) {
    std::vector<HandleCopy> copies;
    LLVMBasicBlockRef entry = LLVMGetFirstBasicBlock(f);
    for (LLVMValueRef inst = entry ? LLVMGetFirstInstruction(entry) : nullptr; inst; inst = LLVMGetNextInstruction(inst)) {
        HandleCopy copy = {inst};
        std::set<LLVMValueRef> seen;
        if (LLVMIsAAllocaInst(inst) && isHandleType(LLVMGetElementType(LLVMTypeOf(inst))) && followCopy(inst, copy, seen) && copy.element && copy.isPicked)
            copies.push_back(copy);
    }
    for (const HandleCopy &copy : copies) {
        LLVMValueRef element = LLVMInstructionClone(copy.element);
        LLVMPositionBuilderBefore(b, copy.variable);
        LLVMInsertIntoBuilder(b, element);
        for (LLVMValueRef write : copy.writes) LLVMInstructionEraseFromParent(write);
        LLVMReplaceAllUsesWith(copy.variable, element);
        LLVMInstructionEraseFromParent(copy.variable);
    }
}
struct ArrayCopy { LLVMValueRef variable, array = nullptr; std::set<unsigned long long> words; std::vector<LLVMValueRef> loads, writes; };  // writes: and lifetime marks
enum { kCopiedWord = 4, kWordsOfHandle = 2 };  // the front end copies an array as handles, or in halves of them
struct ArrayPart { LLVMValueRef array = nullptr; unsigned long long at = 0; unsigned words = 0; };  // at: in bytes
static ArrayPart partOfHandleArray(choices::Offsets &offsets, LLVMValueRef v) {  // what v was loaded from, if that is a fixed place in such an array
    LLVMValueRef address = LLVMIsALoadInst(v) ? LLVMGetOperand(v, 0) : nullptr, array = address;
    while (array && choices::isStep(array)) array = LLVMGetOperand(array, 0);
    if (!array || !isHandleArray(array)) return {};
    const bool isHalf = LLVMGetTypeKind(LLVMTypeOf(v)) == kTypeKindInteger && LLVMGetIntTypeWidth(LLVMTypeOf(v)) == 8 * kCopiedWord;
    LLVMValueRef at = offsets.bytesInto(address);
    if (!(isHalf || loadsHandle(v)) || !LLVMIsAConstantInt(at)) return {};
    return {array, LLVMConstIntGetZExtValue(at), isHalf ? 1u : kWordsOfHandle};
}
static bool isOnlyLoadedFrom(LLVMValueRef pointer, std::set<LLVMValueRef> &seen) {  // also through choices and steps
    if (!seen.insert(pointer).second) return true;
    for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (LLVMIsALoadInst(user) || isLifetimeMark(user)) continue;
        if (!(choices::isChoice(user) || choices::isStep(user)) || !isOnlyLoadedFrom(user, seen)) return false;
    }
    return true;
}
enum class Choices { kEndTheSearch, kMayLoadToo };
// false if anything but elements of one array, each at its own place, is put there
static bool followArrayCopy(choices::Offsets &offsets, LLVMValueRef pointer, ArrayCopy &copy, Choices picked = Choices::kEndTheSearch) {
    for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (loadsHandle(user)) copy.loads.push_back(user);
        else if (isLifetimeMark(user)) copy.writes.push_back(user);
        else if (choices::isStep(user)) {
            if (!followArrayCopy(offsets, user, copy, picked)) return false;
        } else if (std::set<LLVMValueRef> seen; picked == Choices::kMayLoadToo && choices::isChoice(user)) {
            if (!isOnlyLoadedFrom(user, seen)) return false;
        } else {
            const ArrayPart part = LLVMIsAStoreInst(user) && LLVMGetOperand(user, 1) == pointer ? partOfHandleArray(offsets, LLVMGetOperand(user, 0)) : ArrayPart{};
            if (!part.array || (copy.array && copy.array != part.array) || !offsets.isAt(pointer, part.at)) return false;
            for (unsigned k = 0; k < part.words; k++) copy.words.insert(part.at / kCopiedWord + k);
            copy.array = part.array, copy.writes.push_back(user);
        }
    }
    return true;
}
static bool isWhole(const ArrayCopy &copy) {
    return copy.array && copy.words.size() == kWordsOfHandle * LLVMGetArrayLength(LLVMGetElementType(LLVMTypeOf(copy.array)));
}
static void eraseWithSteps(LLVMValueRef pointer) {
    while (LLVMUseRef use = LLVMGetFirstUse(pointer)) eraseWithSteps(LLVMGetUser(use));
    LLVMInstructionEraseFromParent(pointer);
}
static void eraseUnusedLoad(LLVMValueRef load) {  // and the steps to its address
    for (LLVMValueRef inst = load, from; (LLVMIsALoadInst(inst) || choices::isStep(inst)) && !LLVMGetFirstUse(inst); inst = from) {
        from = LLVMGetOperand(inst, 0);
        LLVMInstructionEraseFromParent(inst);
    }
}
// `load` may have loaded the handle as a number. In vertex and fragment functions the plugin takes a texture made from one for a writable one.
static void replaceHandleLoad(LLVMBuilderRef b, LLVMValueRef load, LLVMValueRef handle) {
    if (LLVMTypeOf(load) == LLVMTypeOf(handle)) {
        LLVMReplaceAllUsesWith(load, handle);
    } else {
        std::vector<LLVMValueRef> made;
        for (LLVMUseRef u = LLVMGetFirstUse(load); u; u = LLVMGetNextUse(u))
            if (LLVMGetInstructionOpcode(LLVMGetUser(u)) == kOpIntToPtr && LLVMTypeOf(LLVMGetUser(u)) == LLVMTypeOf(handle)) made.push_back(LLVMGetUser(u));
        for (LLVMValueRef v : made) LLVMReplaceAllUsesWith(v, handle), LLVMInstructionEraseFromParent(v);
        if (LLVMGetFirstUse(load)) LLVMReplaceAllUsesWith(load, LLVMBuildPtrToInt(b, handle, LLVMTypeOf(load), ""));
    }
    LLVMInstructionEraseFromParent(load);
}
// The front end may have moved an element's load into both sides of a branch.
static LLVMValueRef onlyLoadOf(LLVMValueRef phi) {  // one of the loads, if all sources of the phi load the same element
    LLVMValueRef first = nullptr;
    for (unsigned i = 0, n = LLVMCountIncoming(phi); i < n; i++) {
        LLVMValueRef load = LLVMGetIncomingValue(phi, i), element = elementOfHandleArray(load);
        if (!element) return nullptr;
        if (!first) first = load;
        else if (LLVMGetOperand(element, 0) != LLVMGetOperand(elementOfHandleArray(first), 0) || placeOfHandle(load) != placeOfHandle(first)) return nullptr;
    }
    return first;
}
static void loadOnceAfterBranches(LLVMBuilderRef b, LLVMValueRef f) {
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb)) {
        LLVMValueRef afterPhis = LLVMGetFirstInstruction(bb);
        while (LLVMIsAPHINode(afterPhis)) afterPhis = LLVMGetNextInstruction(afterPhis);
        for (LLVMValueRef phi = LLVMGetFirstInstruction(bb), next; LLVMIsAPHINode(phi); phi = next) {
            next = LLVMGetNextInstruction(phi);
            LLVMValueRef load = onlyLoadOf(phi);
            if (!load) continue;
            LLVMValueRef address = LLVMInstructionClone(LLVMGetOperand(load, 0)), moved = LLVMInstructionClone(load);
            LLVMPositionBuilderBefore(b, afterPhis);
            LLVMInsertIntoBuilder(b, address), LLVMInsertIntoBuilder(b, moved);
            LLVMSetOperand(moved, 0, address);
            LLVMReplaceAllUsesWith(phi, moved);
            LLVMInstructionEraseFromParent(phi);
        }
    }
}
// The front end may copy a whole array at once. expandConstantCopies made numbers of the handles there, which ended the compiler service (n108, n113).
static void copyHandleByHandle(LLVMBuilderRef b, choices::Offsets &offsets, LLVMValueRef f) {
    enum { kHandleSize = kWordsOfHandle * kCopiedWord };
    struct WholeCopy { LLVMValueRef call, array; unsigned handles; };
    std::vector<WholeCopy> copies;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
            if (!copyCall(inst) || !LLVMIsAConstantInt(LLVMGetOperand(inst, 2))) continue;
            LLVMValueRef array = LLVMGetOperand(inst, 1);
            while (choices::isStep(array)) array = LLVMGetOperand(array, 0);
            const unsigned long long bytes = LLVMConstIntGetZExtValue(LLVMGetOperand(inst, 2));
            if (!isHandleArray(array) || !offsets.isAt(LLVMGetOperand(inst, 1), 0) || bytes % kHandleSize) continue;
            if (bytes > kHandleSize * LLVMGetArrayLength(LLVMGetElementType(LLVMTypeOf(array)))) continue;
            copies.push_back({inst, array, (unsigned)(bytes / kHandleSize)});
        }
    LLVMTypeRef i32 = LLVMInt32TypeInContext(LLVMGetTypeContext(LLVMTypeOf(f)));
    for (const WholeCopy &copy : copies) {
        LLVMPositionBuilderBefore(b, copy.call);
        LLVMValueRef to = LLVMGetOperand(copy.call, 0);
        const unsigned space = LLVMGetPointerAddressSpace(LLVMTypeOf(to));
        for (unsigned k = 0; k < copy.handles; k++) {
            LLVMValueRef element[] = {LLVMConstInt(i32, 0, false), LLVMConstInt(i32, k, false)}, byte = LLVMConstInt(i32, k * kHandleSize, false);
            LLVMValueRef handle = LLVMBuildLoad(b, LLVMBuildInBoundsGEP(b, copy.array, element, 2, ""), "");
            LLVMBuildStore(b, handle, LLVMBuildBitCast(b, LLVMBuildGEP(b, to, &byte, 1, ""), LLVMPointerType(LLVMTypeOf(handle), space), ""));
        }
        LLVMInstructionEraseFromParent(copy.call);
    }
}
static unsigned dropArrayCopies(LLVMBuilderRef b, LLVMTargetDataRef layout, LLVMValueRef f) {
    choices::Offsets offsets(b, layout, LLVMGetTypeContext(LLVMTypeOf(f)));
    copyHandleByHandle(b, offsets, f);
    std::vector<ArrayCopy> copies;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
            ArrayCopy copy = {inst};
            if (LLVMIsAAllocaInst(inst) && followArrayCopy(offsets, inst, copy) && isWhole(copy))
                copies.push_back(copy);
        }
    std::set<LLVMValueRef> copied;
    for (const ArrayCopy &copy : copies) {
        for (LLVMValueRef load : copy.loads) replaceHandleLoad(b, load, offsets.elementFor(load, copy.array));
        for (LLVMValueRef write : copy.writes) {
            if (LLVMIsAStoreInst(write)) copied.insert(LLVMGetOperand(write, 0));
            LLVMInstructionEraseFromParent(write);
        }
    }
    for (const ArrayCopy &copy : copies) eraseWithSteps(copy.variable);  // last: `offsets` knows the steps by their addresses
    for (LLVMValueRef load : copied) eraseUnusedLoad(load);
    return (unsigned)copies.size();
}
// A variable with an array's textures in another order (`t[0] = u[1]; t[1] = u[0]; t[i].write(...)`): writes went to the texture of any thread. Such a variable
// holds the elements' numbers instead, and what is loaded from it is loaded from the array at that number. (n113)
class ReorderedArray {
public:
    ReorderedArray(LLVMBuilderRef builder, LLVMTargetDataRef dataLayout, choices::Offsets &pointerOffsets, LLVMValueRef alloca)
        : b(builder), layout(dataLayout), offsets(pointerOffsets), variable(alloca), i32(LLVMInt32TypeInContext(LLVMGetTypeContext(LLVMTypeOf(alloca)))) {}
    bool isKnown() {  // and read at a place that isn't fixed
        const bool isRead = follow(variable) && array && !loads.empty();
        return isRead && !std::all_of(loads.begin(), loads.end(), [&](LLVMValueRef load) { return LLVMIsAConstantInt(offsets.bytesInto(LLVMGetOperand(load, 0))); });
    }
    void holdNumbers() {
        enum { kHandleSize = kWordsOfHandle * kCopiedWord };
        LLVMPositionBuilderBefore(b, variable);
        const unsigned count = (unsigned)(LLVMABISizeOfType(layout, LLVMGetElementType(LLVMTypeOf(variable))) / kHandleSize);
        numbers = LLVMBuildAlloca(b, LLVMArrayType(i32, count), "");
        for (LLVMValueRef write : writes) {
            LLVMValueRef from = elementNumber(LLVMGetOperand(loadBehind(LLVMGetOperand(write, 0)), 0), write);
            LLVMBuildStore(b, from, placeOf(LLVMGetOperand(write, 1), write));
        }
        for (LLVMValueRef load : loads) {
            LLVMValueRef place = placeOf(LLVMGetOperand(load, 0), load), first = LLVMConstInt(i32, 0, false), element[] = {first, LLVMBuildLoad(b, place, "")};
            replaceHandleLoad(b, load, LLVMBuildLoad(b, LLVMBuildInBoundsGEP(b, array, element, 2, ""), ""));
        }
        for (LLVMValueRef write : writes) LLVMInstructionEraseFromParent(write);
    }

private:
    LLVMBuilderRef b;
    LLVMTargetDataRef layout;
    choices::Offsets &offsets;
    LLVMValueRef variable, array = nullptr, numbers = nullptr;
    LLVMTypeRef i32;
    std::vector<LLVMValueRef> loads, writes;
    std::set<LLVMValueRef> seen;

    enum { kICmp = 42 };
    static LLVMValueRef loadBehind(LLVMValueRef v) {
        while (LLVMIsAPtrToIntInst(v) || LLVMIsAIntToPtrInst(v)) v = LLVMGetOperand(v, 0);
        return v;
    }
    static bool isNullTexture(LLVMValueRef v) { return LLVMIsACallInst(v) && coherent::hasPrefix(calledName(v), "air.get_null_"); }
    static bool asksForNull(LLVMValueRef handle) {
        for (LLVMUseRef u = LLVMGetFirstUse(handle); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            if (LLVMIsACallInst(user) ? coherent::hasPrefix(calledName(user), "air.is_null_") : LLVMIsAIntToPtrInst(user) && asksForNull(user)) return true;
        }
        return false;
    }
    bool follow(LLVMValueRef pointer) {
        if (!seen.insert(pointer).second) return true;
        for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            if (isLifetimeMark(user) || LLVMGetInstructionOpcode(user) == kICmp) continue;
            if (loadsHandle(user) && !asksForNull(user)) loads.push_back(user);
            else if (choices::isStep(user)) {
                if (!follow(user)) return false;
            } else if (choices::isChoice(user)) {  // maybe with other variables or arrays
                if (!isOnlyEmptied(user)) return false;
            } else if (!LLVMIsAStoreInst(user) || LLVMGetOperand(user, 1) != pointer || !takes(user)) return false;
        }
        return true;
    }
    bool isOnlyEmptied(LLVMValueRef pointer) {  // the loop that puts none into each element of a new variable
        if (!seen.insert(pointer).second) return true;
        for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            const bool isWay = choices::isStep(user) || choices::isChoice(user);
            const bool isEmptied = LLVMIsAStoreInst(user) && LLVMGetOperand(user, 1) == pointer && isNullTexture(LLVMGetOperand(user, 0));
            if (LLVMGetInstructionOpcode(user) != kICmp && !isEmptied && !(isWay && isOnlyEmptied(user))) return false;
        }
        return true;
    }
    bool takes(LLVMValueRef write) {  // an element of the one array; the textures that a new variable gets first are none
        LLVMValueRef load = loadBehind(LLVMGetOperand(write, 0)), address = LLVMIsALoadInst(load) ? LLVMGetOperand(load, 0) : nullptr;
        if (isNullTexture(load)) return true;
        const std::vector<LLVMValueRef> from = address ? choices::buffersOf(address) : std::vector<LLVMValueRef>();
        if (from.size() != 1 || !isHandleArray(from[0]) || (array && array != from[0])) return false;
        if (!loadsHandle(load) && !isSameHalf(load, write)) return false;
        array = from[0], writes.push_back(write);
        return true;
    }
    bool isSameHalf(LLVMValueRef load, LLVMValueRef write) {
        const ArrayPart part = partOfHandleArray(offsets, load);
        LLVMValueRef to = offsets.bytesInto(LLVMGetOperand(write, 1));
        return part.words == 1 && LLVMIsAConstantInt(to) && LLVMConstIntGetZExtValue(to) % (kWordsOfHandle * kCopiedWord) == part.at % (kWordsOfHandle * kCopiedWord);
    }
    LLVMValueRef elementNumber(LLVMValueRef address, LLVMValueRef before) {
        enum { kHandleShift = 3 };  // a handle has 8 bytes
        LLVMValueRef bytes = offsets.bytesInto(address);
        LLVMPositionBuilderBefore(b, before);
        return LLVMBuildLShr(b, bytes, LLVMConstInt(i32, kHandleShift, false), "");
    }
    LLVMValueRef placeOf(LLVMValueRef pointer, LLVMValueRef before) {
        LLVMValueRef indices[] = {LLVMConstInt(i32, 0, false), elementNumber(pointer, before)};
        return LLVMBuildInBoundsGEP(b, numbers, indices, 2, "");
    }
};
static unsigned numberReorderedArrays(LLVMBuilderRef b, LLVMTargetDataRef layout, LLVMValueRef f) {
    choices::Offsets offsets(b, layout, LLVMGetTypeContext(LLVMTypeOf(f)));
    std::vector<ReorderedArray> arrays;
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
            if (!LLVMIsAAllocaInst(inst)) continue;
            ReorderedArray array(b, layout, offsets, inst);
            if (array.isKnown()) arrays.push_back(array);
        }
    for (ReorderedArray &array : arrays) array.holdNumbers();
    return (unsigned)arrays.size();
}
// The rewrites of accesses to an entry function's arrays of textures and samplers don't see those of a function that gets the array, a copy of it or an element.
// The plugin inlines every function later, so these are inlined before.
static LLVMTypeRef withoutStructs(LLVMTypeRef type) {  // around a single value
    while (LLVMGetTypeKind(type) == kTypeKindStruct && LLVMCountStructElementTypes(type) == 1) type = LLVMStructGetTypeAtIndex(type, 0);
    return type;
}
static bool holdsHandles(LLVMTypeRef type) {  // an array of them, by reference or by value
    type = withoutStructs(LLVMGetTypeKind(type) == kTypeKindPointer ? LLVMGetElementType(type) : type);
    return LLVMGetTypeKind(type) == kTypeKindArray && isHandleType(withoutStructs(LLVMGetElementType(type)));
}
static bool passesHandlesOn(LLVMValueRef f) {
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
            LLVMValueRef callee = LLVMIsACallInst(inst) ? LLVMGetCalledValue(inst) : nullptr;
            if (!callee || !LLVMIsAFunction(callee) || LLVMIsDeclaration(callee)) continue;
            for (unsigned k = 0; k < LLVMCountParams(callee); k++) {
                LLVMValueRef argument = LLVMGetOperand(inst, k);
                if (holdsHandles(LLVMTypeOf(argument)) || (LLVMIsALoadInst(argument) && isHandleType(LLVMTypeOf(argument)))) return true;
            }
        }
    return false;
}
// Two calls that get an array by value may share its copy: a phi of whole arrays, one built in each branch before the second call. Nothing sees which array its
// elements come from, and a picked one read as 0 (i147). Each element gets a phi of its own, which loadOnceAfterBranches knows.
class MergedArrays {
public:
    MergedArrays(LLVMBuilderRef b, LLVMValueRef f) : b(b), f(f) {}
    void split() {
        std::vector<LLVMValueRef> elements;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                if (LLVMIsAExtractValueInst(inst) && isHandleType(LLVMTypeOf(inst)) && LLVMIsAPHINode(LLVMGetOperand(inst, 0))) elements.push_back(inst);
        for (LLVMValueRef element : elements) {
            const Place place = placeOf(element);
            if (std::set<LLVMValueRef> seen; !isBuiltAt(LLVMGetOperand(element, 0), place, seen)) continue;
            LLVMReplaceAllUsesWith(element, elementAt(LLVMGetOperand(element, 0), place));
            LLVMInstructionEraseFromParent(element);
        }
    }

private:
    using Place = std::vector<unsigned>;
    LLVMBuilderRef b;
    LLVMValueRef f;
    std::map<std::pair<LLVMValueRef, Place>, LLVMValueRef> phis;
    static Place placeOf(LLVMValueRef inst) {  // of an extractvalue or insertvalue
        const unsigned *indices = LLVMGetIndices(inst);
        return Place(indices, indices + LLVMGetNumIndices(inst));
    }
    static bool overlap(const Place &a, const Place &b) { return std::equal(a.begin(), a.begin() + std::min(a.size(), b.size()), b.begin()); }
    static LLVMValueRef insertAt(LLVMValueRef array, const Place &place) {  // what put something there, or what the array starts from
        while (LLVMIsAInsertValueInst(array) && !overlap(placeOf(array), place)) array = LLVMGetOperand(array, 0);
        return array;
    }
    static bool isBuiltAt(LLVMValueRef array, const Place &place, std::set<LLVMValueRef> &seen) {  // an element of its own on every way there
        array = insertAt(array, place);
        if (LLVMIsAInsertValueInst(array)) return placeOf(array) == place;
        if (!LLVMIsAPHINode(array)) return false;
        if (!seen.insert(array).second) return true;
        for (unsigned i = 0, n = LLVMCountIncoming(array); i < n; i++)
            if (!isBuiltAt(LLVMGetIncomingValue(array, i), place, seen)) return false;
        return true;
    }
    LLVMValueRef elementAt(LLVMValueRef array, const Place &place) {  // where isBuiltAt
        array = insertAt(array, place);
        if (LLVMIsAInsertValueInst(array)) return LLVMGetOperand(array, 1);
        LLVMValueRef &known = phis[{array, place}];
        if (known) return known;
        LLVMPositionBuilderBefore(b, array);
        LLVMValueRef phi = known = LLVMBuildPhi(b, elementType(array, place), "");
        for (unsigned i = 0, n = LLVMCountIncoming(array); i < n; i++) {
            LLVMValueRef element = elementAt(LLVMGetIncomingValue(array, i), place);
            LLVMBasicBlockRef from = LLVMGetIncomingBlock(array, i);
            LLVMAddIncoming(phi, &element, &from, 1);
        }
        return phi;
    }
    static LLVMTypeRef elementType(LLVMValueRef array, const Place &place) {
        LLVMTypeRef type = LLVMTypeOf(array);
        for (unsigned index : place) type = LLVMGetTypeKind(type) == kTypeKindStruct ? LLVMStructGetTypeAtIndex(type, index) : LLVMGetElementType(type);
        return type;
    }
};
static unsigned inlineHandleArrayCallees(LLVMModuleRef module) {
    if (disabled("INTEL_HANDLE_CHOICE_FIX")) return 0;
    std::vector<LLVMValueRef> callers;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) if (passesHandlesOn(f)) callers.push_back(f);
    const unsigned inlined = (unsigned)inlineCallees(module, callers);
    if (!inlined) return 0;
    LLVMPassManagerRef passes = LLVMCreatePassManager();
    LLVMAddInstructionCombiningPass(passes);  // elements are found by their place in the array itself, not in a struct around it
    LLVMRunPassManager(passes, module);
    LLVMDisposePassManager(passes);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) MergedArrays(b, f).split();
    LLVMDisposeBuilder(b);
    return inlined;
}
// A choice between a texture of an array and one that is an argument of its own (`c ? t[i] : u`), or between those of two arrays, ended the compiler service. The
// front end picks between loaded handles, or between their addresses, with u in a variable of its own. What is done with the chosen one is done for each place
// it can come from: arrays, and arguments of their own (i146).
// If all come from one array, but the choice is between loaded handles and a variable picked one of them (textures that change places in a loop), writes went to
// any of them. There the element's number is chosen instead. So it is where handles were loaded as numbers and chosen after branches (`c = t[0]; if (x) { c = t[2];
// ...}`): the plugin takes a texture made from a number for a writable one, and reads of it got lost (i149).
static LLVMValueRef onlyHandleIn(LLVMValueRef variable) {  // an argument or a fixed element of an array, if nothing else is ever put there
    LLVMValueRef handle = nullptr;
    std::vector<LLVMValueRef> open = {variable};
    std::set<LLVMValueRef> seen;
    while (!open.empty()) {
        LLVMValueRef pointer = open.back();
        open.pop_back();
        if (!seen.insert(pointer).second) continue;
        for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef user = LLVMGetUser(u);
            if (LLVMIsALoadInst(user) || isLifetimeMark(user)) continue;
            if (choices::isChoice(user) || choices::isStep(user)) {
                open.push_back(user);
                continue;
            }
            const bool isFirstStore = LLVMIsAStoreInst(user) && LLVMGetOperand(user, 1) == variable && !handle;
            LLVMValueRef stored = isFirstStore ? LLVMGetOperand(user, 0) : nullptr;
            if (!stored || !(LLVMIsAArgument(stored) || elementOfHandleArray(stored))) return nullptr;
            handle = stored;
        }
    }
    return handle;
}
static bool isHandleStep(LLVMValueRef v) {  // the same handle as its operand's, or the one at that address
    return choices::isStep(v) || LLVMIsALoadInst(v) || LLVMIsAIntToPtrInst(v) || LLVMIsAPtrToIntInst(v);
}
static LLVMValueRef arrayCopiedTo(choices::Offsets &offsets, LLVMValueRef variable) {  // if it holds all of one array's elements, as in a function that gets the array by value
    ArrayCopy copy = {variable};
    return followArrayCopy(offsets, variable, copy, Choices::kMayLoadToo) && isWhole(copy) ? copy.array : nullptr;
}
static bool isFixedMember(LLVMValueRef load) {  // a texture or sampler that Haswell's plugin gets from an argument buffer, maybe as a number
    enum { kConstantMemory = 2 };
    LLVMValueRef address = !ivyBridgePlugin && loadsHandle(load) ? LLVMGetOperand(load, 0) : nullptr;
    if (!address || LLVMGetPointerAddressSpace(LLVMTypeOf(address)) != kConstantMemory) return false;
    while (choices::isStep(address) && NumberedWays::isConstantStep(address)) address = LLVMGetOperand(address, 0);
    return LLVMIsAArgument(address) && !isHandleArray(address);
}
static LLVMValueRef stepsBefore(LLVMBuilderRef b, LLVMValueRef address) {  // the same steps where the builder stands
    if (!choices::isStep(address)) return address;
    LLVMValueRef from = stepsBefore(b, LLVMGetOperand(address, 0)), step = LLVMInstructionClone(address);
    LLVMSetOperand(step, 0, from);
    LLVMInsertIntoBuilder(b, step);
    return step;
}
static LLVMValueRef loadMember(LLVMBuilderRef b, LLVMValueRef load, LLVMTypeRef type) {  // as a texture or sampler, never as a number
    enum { kConstantMemory = 2 };
    LLVMValueRef address = LLVMGetOperand(load, 0);
    while (LLVMIsABitCastInst(address)) address = LLVMGetOperand(address, 0);
    address = stepsBefore(b, address);
    LLVMValueRef first = LLVMConstInt(LLVMInt32TypeInContext(LLVMGetTypeContext(type)), 0, false), place[] = {first, first};
    while (LLVMGetTypeKind(LLVMGetElementType(LLVMTypeOf(address))) == kTypeKindStruct) address = LLVMBuildInBoundsGEP(b, address, place, 2, "");
    if (LLVMGetElementType(LLVMTypeOf(address)) != type) address = LLVMBuildBitCast(b, address, LLVMPointerType(type, kConstantMemory), "");
    return LLVMBuildLoad(b, address, "");
}
struct HandlePlaces {
    std::vector<LLVMValueRef> all;
    std::map<LLVMValueRef, LLVMValueRef> source;  // of each: an array that is an argument, the load of a fixed element or member, or a handle that is an argument
    bool isMixed = false;  // several, and an array is among them
    bool isChosenLate = false;  // all come from one array, and what was loaded there is chosen with a picked element among it, or is a number
};
static bool isPickedElement(LLVMValueRef load) {
    LLVMValueRef address = LLVMGetOperand(load, 0);
    while (LLVMIsABitCastInst(address)) address = LLVMGetOperand(address, 0);
    return !isHandleArray(address) && !elementOfHandleArray(load) && !LLVMIsAAllocaInst(address);
}
static HandlePlaces placesOf(choices::Offsets &offsets, LLVMValueRef handle) {  // none if one of them isn't known
    HandlePlaces places;
    std::vector<LLVMValueRef> open = {handle};
    std::set<LLVMValueRef> seen;
    bool isChoiceOfHandles = false, isNumber = false, hasPickedElement = false;
    while (!open.empty()) {
        LLVMValueRef v = open.back();
        open.pop_back();
        if (!seen.insert(v).second || choices::pointsNowhere(v)) continue;
        isChoiceOfHandles |= choices::isChoice(v) && isHandleType(LLVMTypeOf(v));
        isNumber |= LLVMIsAIntToPtrInst(v) != nullptr;
        if (isFixedMember(v)) {
            places.all.push_back(v), places.source[v] = v, places.isMixed = true;
            continue;
        }
        hasPickedElement |= LLVMIsALoadInst(v) && isPickedElement(v);
        if (choices::isChoice(v) || isHandleStep(v)) {
            choices::eachSource(v, [&](LLVMValueRef source) { open.push_back(source); });
            continue;
        }
        const bool isHandle = isHandleType(LLVMTypeOf(v)) && (LLVMIsAArgument(v) || LLVMIsAConstant(v));
        LLVMValueRef source = isHandle || isHandleArray(v) ? v : LLVMIsAAllocaInst(v) ? onlyHandleIn(v) : nullptr;
        if (!source && LLVMIsAAllocaInst(v)) source = arrayCopiedTo(offsets, v);
        if (!source) return {};
        places.all.push_back(v), places.source[v] = source;
        places.isMixed |= isHandleArray(source) || LLVMIsALoadInst(source);
    }
    places.isMixed &= places.all.size() > 1;
    const bool isOneArray = places.all.size() == 1 && isHandleArray(places.source.at(places.all[0]));
    places.isChosenLate = isOneArray && ((isChoiceOfHandles && hasPickedElement) || isNumber);
    return places;
}
// A number beside each phi and select that a handle comes through
class Beside {
public:
    Beside(LLVMBuilderRef builder, LLVMTypeRef type, std::function<LLVMValueRef(LLVMValueRef)> numberOf) : b(builder), i32(type), atSource(std::move(numberOf)) {}
    LLVMValueRef of(LLVMValueRef v) {
        if (choices::pointsNowhere(v)) return LLVMGetUndef(i32);
        if (!choices::isChoice(v)) return atSource(v);
        auto known = made.find(v);
        if (known != made.end()) return known->second;
        if (LLVMIsASelectInst(v)) {
            LLVMValueRef first = of(LLVMGetOperand(v, 1)), second = of(LLVMGetOperand(v, 2));
            LLVMPositionBuilderBefore(b, v);
            return made[v] = LLVMBuildSelect(b, LLVMGetOperand(v, 0), first, second, "");
        }
        LLVMPositionBuilderBefore(b, v);
        LLVMValueRef phi = made[v] = LLVMBuildPhi(b, i32, "");  // known before its sources: a loop's lead back here
        for (unsigned i = 0, n = LLVMCountIncoming(v); i < n; i++) {
            LLVMValueRef source = of(LLVMGetIncomingValue(v, i));
            LLVMBasicBlockRef from = LLVMGetIncomingBlock(v, i);
            LLVMAddIncoming(phi, &source, &from, 1);
        }
        return phi;
    }

private:
    LLVMBuilderRef b;
    LLVMTypeRef i32;
    std::function<LLVMValueRef(LLVMValueRef)> atSource;
    std::map<LLVMValueRef, LLVMValueRef> made;
};
static unsigned splitMixedChoices(LLVMBuilderRef b, LLVMTargetDataRef layout, LLVMValueRef f) {
    struct MixedAccess { LLVMValueRef call; unsigned operand; HandlePlaces places; };
    enum { kHandleShift = 3 };  // a handle has 8 bytes
    LLVMContextRef context = LLVMGetTypeContext(LLVMTypeOf(f));
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), i64 = LLVMInt64TypeInContext(context);
    choices::Function function(b, f);
    choices::Offsets offsets(b, layout, context);
    auto nextAccess = [&](MixedAccess &access) {
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst))
                for (unsigned k = 0; LLVMIsACallInst(inst) && k + 1 < (unsigned)LLVMGetNumOperands(inst); k++) {
                    if (!isHandleType(LLVMTypeOf(LLVMGetOperand(inst, k)))) continue;
                    HandlePlaces places = placesOf(offsets, LLVMGetOperand(inst, k));
                    if (!places.isMixed && !places.isChosenLate) continue;
                    access = {inst, k, places};
                    return true;
                }
        return false;
    };
    Beside which(b, i32, [&](LLVMValueRef v) { return isHandleStep(v) && !isFixedMember(v) ? which.of(LLVMGetOperand(v, 0)) : function.number(v); });
    Beside bytes(b, i32, [&](LLVMValueRef v) {
        if (isFixedMember(v)) return LLVMConstInt(i32, 0, false);
        if (LLVMIsALoadInst(v)) return offsets.bytesInto(LLVMGetOperand(v, 0));
        return isHandleStep(v) ? bytes.of(LLVMGetOperand(v, 0)) : LLVMConstInt(i32, 0, false);
    });
    unsigned split = 0;
    for (MixedAccess access; nextAccess(access); split++) {
        LLVMValueRef handle = LLVMGetOperand(access.call, access.operand), place = which.of(handle), at = bytes.of(handle);
        auto handleIn = [&](LLVMValueRef chosen) {
            LLVMValueRef from = access.places.source.at(chosen);
            LLVMPositionBuilderBefore(b, access.call);
            if (isFixedMember(from)) return loadMember(b, from, LLVMTypeOf(handle));
            if (LLVMIsALoadInst(from)) {
                LLVMValueRef address = LLVMInstructionClone(LLVMGetOperand(from, 0)), load = LLVMInstructionClone(from);
                LLVMInsertIntoBuilder(b, address), LLVMInsertIntoBuilder(b, load);
                LLVMSetOperand(load, 0, address);
                return load;
            }
            if (!isHandleArray(from)) return from;
            LLVMValueRef indices[2] = {LLVMConstInt(i64, 0, false), LLVMBuildZExt(b, LLVMBuildLShr(b, at, LLVMConstInt(i32, kHandleShift, false), ""), i64, "")};
            return LLVMBuildLoad(b, LLVMBuildInBoundsGEP(b, from, indices, 2, ""), "");
        };
        if (access.places.isMixed) function.splitAmong(access.call, access.operand, place, access.places.all, handleIn);
        else LLVMSetOperand(access.call, access.operand, handleIn(access.places.all[0]));
    }
    return split;
}
// The front end copies a texture out of an array as a number (i149).
static unsigned loadNumbersAsHandles(LLVMBuilderRef b, LLVMTargetDataRef layout, LLVMValueRef f) {
    std::vector<std::pair<LLVMValueRef, LLVMValueRef>> loads;  // and the array each reads
    for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
        for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
            if (!loadsHandle(inst) || LLVMGetTypeKind(LLVMTypeOf(inst)) != kTypeKindInteger) continue;
            std::vector<LLVMValueRef> arrays = choices::buffersOf(LLVMGetOperand(inst, 0));
            if (arrays.size() == 1 && isHandleArray(arrays[0])) loads.push_back({inst, arrays[0]});
        }
    choices::Offsets offsets(b, layout, LLVMGetTypeContext(LLVMTypeOf(f)));
    for (auto &[load, array] : loads) replaceHandleLoad(b, load, offsets.elementFor(load, array));
    return (unsigned)loads.size();
}
static unsigned indexChosenHandles(LLVMModuleRef module) {
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    if (disabled("INTEL_HANDLE_CHOICE_FIX") || !dataLayout) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout);
    unsigned fixed = 0, mixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        fixed += loadNumbersAsHandles(b, layout, f);
        loadOnceAfterBranches(b, f);
        dropHandleCopies(b, f);
        fixed += dropArrayCopies(b, layout, f);
        fixed += numberReorderedArrays(b, layout, f);
        if (LLVMGetFirstBasicBlock(f) && !disabled("INTEL_MIXED_CHOICE_FIX")) mixed += splitMixedChoices(b, layout, f);
        std::vector<std::pair<LLVMValueRef, LLVMValueRef>> loads;  // and the array each reads
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                LLVMValueRef address = loadsHandle(inst) ? LLVMGetOperand(inst, 0) : nullptr;
                if (!address || !(choices::Offsets::isPickedByPhi(address) || choices::Offsets::isPickedBySelect(address))) continue;
                std::vector<LLVMValueRef> arrays = choices::buffersOf(address);
                if (arrays.size() == 1 && isHandleArray(arrays[0])) loads.push_back({inst, arrays[0]});
            }
        choices::Offsets offsets(b, layout, context);
        for (auto &[load, array] : loads) replaceHandleLoad(b, load, offsets.elementFor(load, array)), fixed++;
    }
    LLVMDisposeTargetData(layout);
    LLVMDisposeBuilder(b);
    if (mixed) {  // the choices that nothing uses anymore still ended the service
        LLVMPassManagerRef passes = LLVMCreatePassManager();
        LLVMAddAggressiveDCEPass(passes);
        LLVMRunPassManager(passes, module);
        LLVMDisposePassManager(passes);
    }
    return fixed + mixed;
}
// A choice between members of an argument buffer, `(c ? g.a : g.b).read(...)`, ended the compiler service on Haswell, too (i153). There each member is loaded
// before the choice, every element of an array for one that a variable picks, and splitMixedChoices does what is done with the chosen one for each of them.
static bool isChosen(LLVMValueRef load) {
    for (LLVMUseRef u = LLVMGetFirstUse(load); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (choices::isChoice(user) || (LLVMIsAIntToPtrInst(user) && isChosen(user))) return true;
    }
    return false;
}
static void chooseFromAllMembers(LLVMBuilderRef b, LLVMValueRef load, LLVMValueRef address) {
    enum { kIntEQ = 32 };
    const auto [picked, count] = pickedPlaceIn(address);
    LLVMValueRef index = LLVMGetOperand(address, picked), chosen = nullptr;
    LLVMPositionBuilderBefore(b, load);
    for (unsigned k = count; k-- > 0;) {
        LLVMValueRef place = LLVMConstInt(LLVMTypeOf(index), k, false), member = LLVMInstructionClone(address), one = LLVMInstructionClone(load);
        LLVMSetOperand(member, picked, place);
        LLVMInsertIntoBuilder(b, member);
        LLVMSetOperand(one, 0, LLVMBuildBitCast(b, member, LLVMTypeOf(LLVMGetOperand(load, 0)), ""));
        LLVMInsertIntoBuilder(b, one);
        chosen = chosen ? LLVMBuildSelect(b, LLVMBuildICmp(b, kIntEQ, index, place, ""), one, chosen, "") : one;
    }
    LLVMReplaceAllUsesWith(load, chosen);
    LLVMInstructionEraseFromParent(load);
}
static bool isChosenInCallee(LLVMModuleRef module, LLVMBuilderRef b) {  // a function that gets the argument buffer, and that the front end didn't inline
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstUse(f)) continue;
        std::vector<ArgumentBuffer> pointers;
        for (unsigned k = 0; k < LLVMCountParams(f); k++) pointers.push_back({k, nullptr, nullptr, LLVMGetParam(f, k)});
        if (!loadsOfChosenMembers(b, f, pointers, isTextureOrSampler).empty()) return true;
    }
    return false;
}
static unsigned loadChosenMembers(LLVMModuleRef module) {
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    if (disabled("INTEL_CHOSEN_MEMBER_FIX") || !dataLayout) return 0;
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    if (isChosenInCallee(module, b)) inlineArgumentBufferCallees(module);
    size_t count = 0;
    forEachEntryPoint(module, [&](const EntryPoint &entry) {
        LLVMValueRef function = entry.function();
        std::vector<ArgumentBuffer> buffers;
        HiddenIndices indices;
        if (entry.operands.size() < 3 || !function || LLVMIsDeclaration(function) || !readArguments(function, metadataOperands(entry.operands[2]), buffers, indices)) return;
        count += loadBeforeChoices(buffers, layout, isTextureOrSampler);
        std::vector<std::pair<LLVMValueRef, LLVMValueRef>> picks;  // and the address in the array
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(function); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (!loadsHandle(inst) || !isChosen(inst) || !isTextureOrSampler(inst) || !isInArgumentBuffers(buffers, LLVMGetOperand(inst, 0))) continue;
                LLVMValueRef address = LLVMGetOperand(inst, 0);
                while (LLVMIsABitCastInst(address)) address = LLVMGetOperand(address, 0);
                if (pickedPlaceIn(address).count) picks.push_back({inst, address});
            }
        for (const auto &[load, address] : picks) chooseFromAllMembers(b, load, address);
        count += picks.size();
    });
    LLVMDisposeBuilder(b);
    LLVMDisposeTargetData(layout);
    return (unsigned)count;
}
// Haswell's plugin makes each element of an argument buffer's arrays an argument of its own, and ends the compiler service where a variable picks one, or
// lets a write go to the first (s140). There every access to a texture or with a sampler that is picked is done with a branch for each element too, and a
// picked buffer is chosen from all of them.
static LLVMValueRef pickedInArgumentBuffer(LLVMValueRef load) {  // the address, if `load` gets a handle or a pointer from a place that isn't fixed
    enum { kConstantMemory = 2 };
    if (!LLVMIsALoadInst(load) || LLVMGetTypeKind(LLVMTypeOf(load)) != kTypeKindPointer) return nullptr;
    LLVMValueRef address = LLVMGetOperand(load, 0);
    const bool isInConstantMemory = LLVMGetPointerAddressSpace(LLVMTypeOf(address)) == kConstantMemory;
    return isInConstantMemory && pickedPlaceIn(address).count ? address : nullptr;
}
static void chooseFromAllElements(LLVMBuilderRef b, LLVMValueRef load, LLVMValueRef address) {
    enum { kIntEQ = 32 };
    const auto [picked, count] = pickedPlaceIn(address);
    LLVMValueRef index = LLVMGetOperand(address, picked);
    LLVMPositionBuilderBefore(b, load);
    LLVMValueRef chosen = loadElement(b, address, picked, count - 1);
    for (unsigned k = count - 1; k-- > 0;)
        chosen = LLVMBuildSelect(b, LLVMBuildICmp(b, kIntEQ, index, LLVMConstInt(LLVMTypeOf(index), k, false), ""), loadElement(b, address, picked, k), chosen, "");
    LLVMReplaceAllUsesWith(load, chosen);
    LLVMInstructionEraseFromParent(load);
}
static unsigned picksInArgumentBuffers(LLVMModuleRef module) {
    if (disabled("INTEL_ARGUMENT_PICK_FIX")) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        for (bool isDone = false; !isDone;) {  // an element's own members may be picked as well
            std::vector<LLVMValueRef> buffers;
            std::vector<PickedAccess> accesses;
            for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
                for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                    if (!isHandleType(LLVMTypeOf(inst)) && pickedInArgumentBuffer(inst)) buffers.push_back(inst);
                    for (unsigned k : {kTextureOperand, kSamplerOperand}) {
                        if (!LLVMIsACallInst(inst) || LLVMGetNumOperands(inst) <= (int)k + 1) continue;
                        LLVMValueRef handle = LLVMGetOperand(inst, k);
                        if (!isHandleType(LLVMTypeOf(handle)) || !pickedInArgumentBuffer(handle)) continue;
                        accesses.push_back({inst, handle, k});
                        break;
                    }
                }
            for (LLVMValueRef load : buffers) chooseFromAllElements(b, load, LLVMGetOperand(load, 0));
            for (const PickedAccess &a : accesses) doForEachElement(b, context, a.call, a.operand);
            fixed += (unsigned)(buffers.size() + accesses.size());
            isDone = buffers.empty() && accesses.empty();
        }
    }
    LLVMDisposeBuilder(b);
    return fixed;
}
// If a vertex function picks anything from an array of multisampled textures at run time, also a size, iCBE reads the last texture of all for each element,
// fixed ones too: it never sets the register that should hold the number. (i142)
static bool isMultisampled(LLVMValueRef access) { return calledName(access).find("_2d_ms") != std::string::npos; }
// Of a tessellated function the plugin moves all that is the same for a whole patch into the hull shader, on Haswell also the choice of a texture. That
// can't be handed over like a number, and its declaration, which names no components, ended the compiler service. (i150)
static bool isTessellated(LLVMModuleRef module, LLVMValueRef function) {
    bool isPatchFunction = false;
    forEachEntryPoint(module, [&](const EntryPoint &entry) {
        for (size_t k = 1; entry.function() == function && k < entry.operands.size(); k++) {
            const std::vector<LLVMValueRef> parts = metadataOperands(entry.operands[k]);
            isPatchFunction |= !parts.empty() && isString(parts[0], "air.patch");
        }
    });
    return isPatchFunction;
}
static unsigned accessesToPickedElements(LLVMModuleRef module) {
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    if (disabled("INTEL_PICKED_ELEMENT_FIX") || !dataLayout) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout);
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        std::vector<PickedAccess> accesses;
        const bool isVertex = isEntry(module, "air.vertex", f), mayMoveToHull = isVertex && !ivyBridgePlugin && isTessellated(module, f);
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                LLVMValueRef textures = arrayPickedFrom(inst, kTextureOperand), samplers = isVertex ? arrayPickedFrom(inst, kSamplerOperand) : nullptr;
                if (textures && (mayMoveToHull || isTextureAtomic(inst) || isWritableArray(module, textures) || (isVertex && isMultisampled(inst)))) accesses.push_back({inst, textures, kTextureOperand});
                else if (samplers) accesses.push_back({inst, samplers, kSamplerOperand});
            }
        choices::Offsets offsets(b, layout, context);
        for (const PickedAccess &a : accesses) LLVMSetOperand(a.call, a.operand, offsets.elementFor(LLVMGetOperand(a.call, a.operand), a.array));
        for (const PickedAccess &a : accesses)
            if (!elementOfHandleArray(LLVMGetOperand(a.call, a.operand))) doForEachElement(b, context, a.call, a.operand);
        fixed += (unsigned)accesses.size();
    }
    LLVMDisposeTargetData(layout);
    LLVMDisposeBuilder(b);
    return fixed;
}

// For that the plugin inlines a copy of the whole function into the hull shader. If the function writes anything, the inliner first copies the arrays of textures
// and samplers it gets by value, and that copy in private memory ended the compiler service too. No shader can write to such an array: by reference it's the same.
static bool isArrayByValue(LLVMValueRef argument) {
    return LLVMGetTypeKind(LLVMTypeOf(argument)) == kTypeKindPointer && (LLVMGetAttribute(argument) & kByValAttribute) && holdsHandles(LLVMTypeOf(argument));
}
static unsigned patchArraysByReference(LLVMModuleRef module) {
    if (disabled("INTEL_PATCH_ARRAY_FIX")) return 0;
    unsigned changed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!isEntry(module, "air.vertex", f) || !isTessellated(module, f)) continue;
        for (unsigned k = 0; k < LLVMCountParams(f); k++) {
            if (!isArrayByValue(LLVMGetParam(f, k))) continue;
            LLVMRemoveAttribute(LLVMGetParam(f, k), kByValAttribute);
            changed++;
        }
    }
    return changed;
}

// ---- reads of private memory after a store at a run-time index --------------------------------------------------------
// After a copy between two private structs the plugin took what the copy had stored for what the variable holds, past a later store at a run-time index, so
// that store was missing from every element read afterwards (i127: `S o = s; o.t[i] = a;`). So it did in padded structs, whose fields are reached through a
// bitcast like a copy's words. In such variables, if they are also stored to at a run-time index, reads are volatile. Not in those that are only cleared:
// they come out right, and volatile reads made a long kernel wrong (n72).
static bool isAccessed(LLVMValueRef pointer) {
    for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (LLVMIsALoadInst(user) || LLVMIsAStoreInst(user)) return true;
        if ((LLVMIsABitCastInst(user) || LLVMIsAGetElementPtrInst(user)) && isAccessed(user)) return true;
    }
    return false;
}
static bool isSeenAsAnotherType(LLVMValueRef pointer) {
    for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        if (LLVMIsABitCastInst(user) ? isAccessed(user) : LLVMIsAGetElementPtrInst(user) && isSeenAsAnotherType(user)) return true;
    }
    return false;
}
static bool isStoreAtVariableIndex(LLVMValueRef inst) {
    if (!LLVMIsAStoreInst(inst)) return false;
    for (LLVMValueRef pointer = LLVMGetOperand(inst, 1); LLVMIsAGetElementPtrInst(pointer) || LLVMIsABitCastInst(pointer); pointer = LLVMGetOperand(pointer, 0))
        for (int i = 1; LLVMIsAGetElementPtrInst(pointer) && i < LLVMGetNumOperands(pointer); i++)
            if (!LLVMIsAConstantInt(LLVMGetOperand(pointer, i))) return true;
    return false;
}
static unsigned volatilePrivateReloads(LLVMModuleRef module) {
    if (disabled("INTEL_PRIVATE_RELOAD_FIX")) return 0;
    unsigned marked = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        std::set<LLVMValueRef> storedTo;
        std::vector<LLVMValueRef> loads;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMIsALoadInst(inst) && !LLVMGetVolatile(inst)) loads.push_back(inst);
                else if (isStoreAtVariableIndex(inst)) storedTo.insert(allocaBase(LLVMGetOperand(inst, 1)));
            }
        for (LLVMValueRef load : loads) {
            LLVMValueRef variable = allocaBase(LLVMGetOperand(load, 0));
            if (variable && storedTo.count(variable) && isSeenAsAnotherType(variable)) LLVMSetVolatile(load, 1), marked++;
        }
    }
    return marked;
}

static LLVMValueRef onlyVariable(LLVMValueRef pointer) {  // the one private variable it points into, also if it's chosen between places there (i169)
    std::vector<LLVMValueRef> open = {pointer};
    std::set<LLVMValueRef> seen;
    LLVMValueRef variable = nullptr;
    while (!open.empty()) {
        LLVMValueRef v = open.back();
        open.pop_back();
        if (!seen.insert(v).second) continue;
        if (choices::isChoice(v) || choices::isStep(v)) choices::eachSource(v, [&](LLVMValueRef source) { open.push_back(source); });
        else if (!LLVMIsAAllocaInst(v) || (variable && variable != v)) return nullptr;
        else variable = v;
    }
    return variable;
}
static bool isCopyOrLifetime(LLVMValueRef inst) {  // copies and clears are taken apart later
    LLVMValueRef callee = LLVMIsACallInst(inst) ? LLVMGetCalledValue(inst) : nullptr;
    const std::string name = callee ? LLVMGetValueName(callee) : "";
    return !name.compare(0, 8, "llvm.mem") || !name.compare(0, 13, "llvm.lifetime");
}

// ---- bytes and halfwords in private memory ----------------------------------------------------------------------------
// In vertex and fragment functions the back end has no instruction for a byte or halfword in private memory, or vectors of them: `ushort t[3][5]` or an array
// of structs with a uchar, read at a run-time index, ended the compiler service, and an array of uchar3 kept it busy forever (i127). Such an access becomes one
// of the 32-bit words around it (volatile: instruction selection narrows a plain one back). Runs after the rewrites that get rid of run-time indices.
class PrivateWords {
public:
    PrivateWords(LLVMBuilderRef builder, LLVMTargetDataRef layout, LLVMContextRef context)
        : b(builder), i16(LLVMIntTypeInContext(context, 16)), i32(LLVMInt32TypeInContext(context)), offsets(builder, layout, context) {}
    static bool isNarrow(LLVMTypeRef type) { return subwordBits(type) || LLVMGetTypeKind(scalarOf(type)) == kTypeKindHalf; }
    void replace(LLVMValueRef access, LLVMValueRef variable) {
        const bool loads = LLVMIsALoadInst(access);
        LLVMValueRef pointer = LLVMGetOperand(access, loads ? 0 : 1), value = loads ? nullptr : LLVMGetOperand(access, 0);
        LLVMTypeRef type = LLVMTypeOf(loads ? access : value);
        const unsigned count = lanes(type) ? lanes(type) : 1, size = subwordBits(type) == 8 ? 1 : 2, together = lanesPerWord(access, count, size);
        LLVMValueRef loaded = LLVMGetUndef(type);
        for (unsigned first = 0; first < count; first += together) {
            const unsigned n = std::min(together, count - first);
            const auto word = offsets.wordAround(access, pointer, variable, first * size);
            LLVMValueRef old = LLVMBuildLoad(b, word.address, "");
            LLVMSetVolatile(old, 1), LLVMSetAlignment(old, kWordSize);
            if (loads) {
                for (unsigned k = 0; k < n; k++) loaded = withLane(loaded, first + k, narrow(shiftedBy(old, word.shift, k * size), scalarOf(type)));
                continue;
            }
            LLVMValueRef bits = constant(0), mask = constant(n * size == kWordSize ? ~0u : (1u << (8 * n * size)) - 1);
            for (unsigned k = 0; k < n; k++) bits = LLVMBuildOr(b, bits, LLVMBuildShl(b, widened(lane(value, first + k)), constant(8 * k * size), ""), "");
            LLVMValueRef kept = LLVMBuildAnd(b, old, LLVMBuildXor(b, LLVMBuildShl(b, mask, word.shift, ""), constant(~0u), ""), "");
            LLVMValueRef put = LLVMBuildStore(b, LLVMBuildOr(b, kept, LLVMBuildShl(b, bits, word.shift, ""), ""), word.address);
            LLVMSetVolatile(put, 1), LLVMSetAlignment(put, kWordSize);
        }
        if (loads) LLVMReplaceAllUsesWith(access, loaded);
        LLVMInstructionEraseFromParent(access);
    }

private:
    enum { kWordSize = 4 };
    LLVMBuilderRef b;
    LLVMTypeRef i16, i32;
    choices::Offsets offsets;

    LLVMValueRef constant(unsigned v) { return LLVMConstInt(i32, v, false); }
    static unsigned lanesPerWord(LLVMValueRef access, unsigned count, unsigned size) {  // one, where a vector may start anywhere
        const unsigned whole = (count == 3 ? 4 : count) * size, alignment = LLVMGetAlignment(access);
        return alignment && alignment < std::min(whole, (unsigned)kWordSize) ? 1 : kWordSize / size;
    }
    LLVMValueRef lane(LLVMValueRef value, unsigned k) { return lanes(LLVMTypeOf(value)) ? LLVMBuildExtractElement(b, value, constant(k), "") : value; }
    LLVMValueRef withLane(LLVMValueRef value, unsigned k, LLVMValueRef number) {
        return lanes(LLVMTypeOf(value)) ? LLVMBuildInsertElement(b, value, number, constant(k), "") : number;
    }
    LLVMValueRef shiftedBy(LLVMValueRef word, LLVMValueRef shift, unsigned bytes) {
        return LLVMBuildLShr(b, word, LLVMBuildAdd(b, shift, constant(8 * bytes), ""), "");
    }
    LLVMValueRef narrow(LLVMValueRef word, LLVMTypeRef number) {
        return subwordBits(number) ? LLVMBuildTrunc(b, word, number, "") : LLVMBuildBitCast(b, LLVMBuildTrunc(b, word, i16, ""), number, "");
    }
    LLVMValueRef widened(LLVMValueRef number) {
        return LLVMBuildZExt(b, subwordBits(LLVMTypeOf(number)) ? number : LLVMBuildBitCast(b, number, i16, ""), i32, "");
    }
};
// Instruction selection makes a narrow load of a word that is only used in part, as in `t[i] & 255` or `char(t[i])` (a shift up and down), too, unless it
// is volatile
static bool isUsedInPart(LLVMValueRef load) {
    enum { kOpcodeShl = 20, kOpcodeLShr = 21, kOpcodeAShr = 22, kOpcodeAnd = 23, kOpcodeTrunc = 30 };
    if (LLVMGetTypeKind(LLVMTypeOf(load)) != kTypeKindInteger) return false;
    for (LLVMUseRef u = LLVMGetFirstUse(load); u; u = LLVMGetNextUse(u)) {
        const int operation = LLVMIsAInstruction(LLVMGetUser(u)) ? LLVMGetInstructionOpcode(LLVMGetUser(u)) : 0;
        if (operation == kOpcodeTrunc || operation == kOpcodeAnd || (operation >= kOpcodeShl && operation <= kOpcodeAShr)) return true;
    }
    return false;
}
static unsigned narrowPrivateAccesses(LLVMModuleRef module) {
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    if (disabled("INTEL_NARROW_PRIVATE_FIX") || !dataLayout) return 0;
    enum { kWordAlignment = 4 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout);
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstBasicBlock(f) || kernelOnly(module, f)) continue;
        std::vector<std::pair<LLVMValueRef, LLVMValueRef>> accesses;  // each with its variable
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                const bool loads = LLVMIsALoadInst(inst);
                if (!loads && !LLVMIsAStoreInst(inst)) continue;
                const bool isNarrow = PrivateWords::isNarrow(LLVMTypeOf(loads ? inst : LLVMGetOperand(inst, 0)));
                if (!isNarrow && !(loads && isUsedInPart(inst))) continue;
                LLVMValueRef variable = onlyVariable(LLVMGetOperand(inst, loads ? 0 : 1));
                if (!variable || !sharing::hasVariableIndex(variable)) continue;  // ends up in registers
                if (isNarrow) accesses.push_back({inst, variable});
                else LLVMSetVolatile(inst, 1), fixed++;
            }
        PrivateWords words(b, layout, context);
        for (const auto &[access, variable] : accesses) {
            if (LLVMGetAlignment(variable) < kWordAlignment) LLVMSetAlignment(variable, kWordAlignment);
            words.replace(access, variable), fixed++;
        }
    }
    LLVMDisposeTargetData(layout);
    LLVMDisposeBuilder(b);
    return fixed;
}

// ---- over-aligned byte accesses to private memory ------------------------------------------------------------------
// A byte or halfword load from private memory aligned to 4 or more (the first small field of a 16-byte-aligned struct
// in a dynamically indexed private array) has no instruction pattern in the back end and aborts MTLCompilerService
// (c03). Lowering the alignment doesn't last, so such an access becomes a volatile one of its 32-bit word (instruction
// selection narrows a plain one back). For `row.normal[k]` of a packed_short3, Xcode's newer compilers state the alignment of the first number, which isn't
// true of the second: there, the place in the word is worked out. The volatile access of a variable that would otherwise be kept in registers ended the compiler
// service itself in vertex and fragment functions, and in kernels plain reads beside it gave old values (all i171).
static bool isAtWordAsStated(LLVMTargetDataRef layout, LLVMValueRef pointer) {  // no step by a computed number of elements that aren't whole words
    enum { kWord = 4 };
    std::vector<LLVMValueRef> open = {pointer};
    std::set<LLVMValueRef> seen;
    while (!open.empty()) {
        LLVMValueRef v = open.back();
        open.pop_back();
        if (!seen.insert(v).second || (!choices::isStep(v) && !choices::isChoice(v))) continue;
        choices::eachSource(v, [&](LLVMValueRef source) { open.push_back(source); });
        if (!LLVMIsAGetElementPtrInst(v)) continue;
        LLVMTypeRef type = LLVMTypeOf(LLVMGetOperand(v, 0));
        for (unsigned k = 1; k < (unsigned)LLVMGetNumOperands(v); k++) {
            LLVMValueRef index = LLVMGetOperand(v, k);
            if (LLVMGetTypeKind(type) == kTypeKindStruct) {
                type = LLVMStructGetTypeAtIndex(type, (unsigned)LLVMConstIntGetZExtValue(index));
                continue;
            }
            type = LLVMGetElementType(type);
            if (!LLVMIsAConstantInt(index) && LLVMABISizeOfType(layout, type) % kWord) return false;
        }
    }
    return true;
}
static bool endsUpInRegisters(LLVMValueRef pointer) {  // the back end's SROA sees to it, unless an access is volatile
    for (LLVMUseRef u = LLVMGetFirstUse(pointer); u; u = LLVMGetNextUse(u)) {
        LLVMValueRef user = LLVMGetUser(u);
        const bool isStep = LLVMIsAGetElementPtrInst(user) || LLVMIsABitCastInst(user), isStored = LLVMIsAStoreInst(user) && LLVMGetOperand(user, 0) == pointer;
        if (isStep ? !endsUpInRegisters(user) : isStored || (!LLVMIsALoadInst(user) && !LLVMIsAStoreInst(user) && !isCopyOrLifetime(user))) return false;
    }
    return !sharing::hasVariableIndex(pointer);
}
static unsigned wordPrivateSubwords(LLVMModuleRef module) {
    if (disabled("INTEL_PRIVATE_ALIGN_FIX")) return 0;
    enum { kIntegerKind = 8 };  // LLVMTypeKind
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), i32Pointer = LLVMPointerType(i32, 0);
    std::vector<LLVMValueRef> accesses;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                bool load = LLVMIsALoadInst(inst), store = !load && LLVMIsAStoreInst(inst);
                if (!load && !store) continue;
                LLVMValueRef pointer = LLVMGetOperand(inst, load ? 0 : 1);
                LLVMTypeRef type = load ? LLVMTypeOf(inst) : LLVMTypeOf(LLVMGetOperand(inst, 0));
                if (LLVMGetPointerAddressSpace(LLVMTypeOf(pointer)) != 0 || LLVMGetTypeKind(type) != kIntegerKind || !subwordBits(type) ||
                    LLVMGetAlignment(inst) < 4)
                    continue;
                LLVMValueRef variable = disabled("INTEL_STATED_ALIGNMENT_FIX") ? nullptr : onlyVariable(pointer);
                if (!variable || !endsUpInRegisters(variable)) accesses.push_back(inst);
            }
    }
    if (accesses.empty()) return 0;
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout ? dataLayout : "");
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    PrivateWords words(b, layout, context);
    for (LLVMValueRef inst : accesses) {
        LLVMValueRef to = LLVMGetOperand(inst, LLVMIsALoadInst(inst) ? 0 : 1);
        if (!disabled("INTEL_STATED_ALIGNMENT_FIX") && !isAtWordAsStated(layout, to)) {
            LLVMValueRef variable = onlyVariable(to);
            const unsigned natural = subwordBits(LLVMTypeOf(LLVMIsALoadInst(inst) ? inst : LLVMGetOperand(inst, 0))) / 8;
            LLVMSetAlignment(inst, natural);
            if (!variable) continue;
            LLVMSetAlignment(variable, std::max(LLVMGetAlignment(variable), 4u));
            words.replace(inst, variable);
            continue;
        }
        LLVMPositionBuilderBefore(b, inst);
        bool load = LLVMIsALoadInst(inst);
        LLVMValueRef pointer = LLVMGetOperand(inst, load ? 0 : 1);
        LLVMTypeRef type = load ? LLVMTypeOf(inst) : LLVMTypeOf(LLVMGetOperand(inst, 0));
        LLVMValueRef word = LLVMBuildBitCast(b, pointer, i32Pointer, "");
        LLVMValueRef old = LLVMBuildLoad(b, word, "");
        LLVMSetVolatile(old, 1);
        LLVMSetAlignment(old, 4);
        if (load) {
            LLVMReplaceAllUsesWith(inst, LLVMBuildTrunc(b, old, type, ""));
        } else {
            unsigned long long mask = subwordBits(type) == 8 ? 0xffu : 0xffffu;
            LLVMValueRef kept = LLVMBuildAnd(b, old, LLVMConstInt(i32, ~mask & 0xffffffffu, false), "");
            LLVMValueRef merged = LLVMBuildOr(b, kept, LLVMBuildZExt(b, LLVMGetOperand(inst, 0), i32, ""), "");
            LLVMValueRef put = LLVMBuildStore(b, merged, word);
            LLVMSetVolatile(put, 1);
            LLVMSetAlignment(put, 4);
        }
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeTargetData(layout);
    LLVMDisposeBuilder(b);
    return (unsigned)accesses.size();
}

// In vertex and fragment functions the plugin reads a buffer of only float4s or only half2s through a typed view, whose index it takes
// from the last step to the element. Steps below it were lost if they are in elements of another type, as in
// `((device const float4 *)(bytes + offset))[i]`, or in a loop: with `p++` there, every *p read the first element. Such a load gets the
// buffer's start plus one offset in bytes. (i109)
static bool losesStep(LLVMValueRef pointer) {
    struct Place { LLVMValueRef v; bool stepped, castBelowStep; };
    std::vector<Place> open = {{pointer, false, false}};
    std::set<LLVMValueRef> seen;
    while (!open.empty()) {
        Place at = open.back();
        open.pop_back();
        if (LLVMIsAPHINode(at.v)) return true;
        if (!seen.insert(at.v).second || (!choices::isStep(at.v) && !choices::isChoice(at.v))) continue;
        if (LLVMIsAGetElementPtrInst(at.v)) {
            if (at.castBelowStep) return true;
            at.stepped = true;
        } else if (LLVMIsABitCastInst(at.v)) {
            at.castBelowStep = at.stepped;
        }
        choices::eachSource(at.v, [&](LLVMValueRef source) { open.push_back({source, at.stepped, at.castBelowStep}); });
    }
    return false;
}
// The one buffer the pointer points into, if it is known wherever the pointer is
static LLVMValueRef onlyBuffer(LLVMValueRef function, LLVMValueRef pointer) {
    std::vector<LLVMValueRef> open = {pointer};
    std::set<LLVMValueRef> seen;
    LLVMValueRef buffer = nullptr;
    bool isChosen = false;
    while (!open.empty()) {
        LLVMValueRef v = open.back();
        open.pop_back();
        if (!seen.insert(v).second || choices::pointsNowhere(v)) continue;
        isChosen |= choices::isChoice(v);
        if (choices::isChoice(v) || choices::isStep(v)) choices::eachSource(v, [&](LLVMValueRef source) { open.push_back(source); });
        else if (buffer) return nullptr;
        else buffer = v;
    }
    if (!buffer || !isChosen || !LLVMIsAInstruction(buffer)) return buffer;
    return LLVMGetInstructionParent(buffer) == LLVMGetFirstBasicBlock(function) ? buffer : nullptr;
}
static bool readThroughTypedView(LLVMValueRef load) {
    LLVMTypeRef type = LLVMTypeOf(load);
    const unsigned n = lanes(type);
    if (LLVMGetPointerAddressSpace(LLVMTypeOf(LLVMGetOperand(load, 0))) != 1) return false;
    const int kind = LLVMGetTypeKind(scalarOf(type));
    return (n == 4 && kind == kTypeKindFloat) || (n == 2 && kind == kTypeKindHalf);
}
static unsigned keepBufferSteps(LLVMModuleRef module) {
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    if (disabled("INTEL_BUFFER_STEP_FIX") || !dataLayout) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout);
    unsigned fixed = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstBasicBlock(f) || kernelOnly(module, f)) continue;
        std::vector<LLVMValueRef> loads;
        choices::eachAccess(f, [&](LLVMValueRef inst, unsigned, LLVMValueRef pointer) {
            if (LLVMIsALoadInst(inst) && readThroughTypedView(inst) && losesStep(pointer)) loads.push_back(inst);
        });
        choices::Offsets offsets(b, layout, context);
        for (LLVMValueRef load : loads) {
            if (LLVMValueRef buffer = onlyBuffer(f, LLVMGetOperand(load, 0))) offsets.useFor(load, 0, buffer), fixed++;
        }
    }
    LLVMDisposeTargetData(layout);
    LLVMDisposeBuilder(b);
    return fixed;
}

// The plugin inlines every function and then makes one load of two that a phi joins. So functions that are passed different
// buffers are inlined and simplified the same way here: then the choices are there to be split, and the plugin makes no new
// ones. Before flattenBranchChains, for the branches this brings together.
static unsigned inlineBufferCallees(LLVMModuleRef module) {
    if (disabled("INTEL_BUFFER_CHOICE_FIX")) return 0;
    std::map<std::pair<LLVMValueRef, int>, std::set<LLVMValueRef>> buffersPassed;  // by function and parameter
    std::vector<LLVMValueRef> callers;
    bool different = false;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        bool passes = false;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                LLVMValueRef callee = LLVMIsACallInst(inst) ? LLVMGetCalledValue(inst) : nullptr;
                if (!callee || !LLVMIsAFunction(callee) || LLVMIsDeclaration(callee)) continue;
                for (int k = 0; k < LLVMGetNumOperands(inst) - 1; k++) {
                    if (!choices::isBufferPointer(LLVMGetOperand(inst, k))) continue;
                    std::set<LLVMValueRef> &passed = buffersPassed[{callee, k}];
                    for (LLVMValueRef buffer : choices::buffersOf(LLVMGetOperand(inst, k))) passed.insert(buffer);
                    different = different || passed.size() > 1;
                    passes = true;
                }
            }
        if (passes) callers.push_back(f);
    }
    unsigned inlined = different ? (unsigned)inlineCallees(module, callers) : 0;
    if (!inlined) return 0;
    LLVMPassManagerRef passes = LLVMCreatePassManager();
    LLVMAddInstructionCombiningPass(passes);
    LLVMAddCFGSimplificationPass(passes);
    LLVMAddInstructionCombiningPass(passes);
    LLVMRunPassManager(passes, module);
    LLVMDisposePassManager(passes);
    return inlined;
}

// In vertex and fragment functions the plugin can't load or store a vector of 64-bit integers from or to a buffer (it looked
// up the name of an operation it doesn't have), nor store one of 3 lanes below 32 bits ("Store of vector3 i8
// unsupported!"): both ended the compiler (i103). They are done lane by lane.
static unsigned laneBytes(LLVMTypeRef vector) {
    LLVMTypeRef lane = LLVMGetElementType(vector);
    switch (LLVMGetTypeKind(lane)) {
        case kTypeKindInteger: return LLVMGetIntTypeWidth(lane) / 8;
        case kTypeKindHalf: return 2;
        default: return 4;
    }
}
static unsigned splitRenderVectors(LLVMModuleRef module) {
    if (disabled("INTEL_RENDER_VECTOR_FIX")) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    std::vector<LLVMValueRef> found;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstBasicBlock(f) || kernelOnly(module, f)) continue;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                bool load = LLVMIsALoadInst(inst);
                if ((!load && !LLVMIsAStoreInst(inst)) || !choices::isBufferPointer(LLVMGetOperand(inst, load ? 0 : 1))) continue;
                LLVMTypeRef type = LLVMTypeOf(load ? inst : LLVMGetOperand(inst, 0));
                if (lanes(type) && (laneBytes(type) == 8 || (!load && lanes(type) == 3 && laneBytes(type) < 4))) found.push_back(inst);
            }
    }
    if (found.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    for (LLVMValueRef inst : found) {
        LLVMPositionBuilderBefore(b, inst);
        bool load = LLVMIsALoadInst(inst);
        LLVMValueRef vector = load ? nullptr : LLVMGetOperand(inst, 0), pointer = LLVMGetOperand(inst, load ? 0 : 1);
        LLVMTypeRef type = LLVMTypeOf(load ? inst : vector), lanePointer = LLVMPointerType(LLVMGetElementType(type), LLVMGetPointerAddressSpace(LLVMTypeOf(pointer)));
        LLVMValueRef first = LLVMBuildBitCast(b, pointer, lanePointer, ""), loaded = LLVMGetUndef(type);
        for (unsigned lane = 0; lane < lanes(type); lane++) {
            LLVMValueRef index = LLVMConstInt(i32, lane, false), at = LLVMBuildGEP(b, first, &index, 1, "");
            LLVMValueRef access = load ? LLVMBuildLoad(b, at, "") : LLVMBuildStore(b, LLVMBuildExtractElement(b, vector, index, ""), at);
            LLVMSetAlignment(access, laneBytes(type));
            LLVMSetVolatile(access, LLVMGetVolatile(inst));
            if (load) loaded = LLVMBuildInsertElement(b, loaded, access, index, "");
        }
        if (load) LLVMReplaceAllUsesWith(inst, loaded);
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)found.size();
}

static bool isFloatToInt64(LLVMValueRef inst) {  // "air.convert.<s|u>.[v<N>]i64.f.<type>"
    return LLVMIsACallInst(inst) && coherent::hasPrefix(calledName(inst), "air.convert.") && calledName(inst).find("i64.f.") != std::string::npos;
}
static unsigned expandRenderInt64(LLVMModuleRef module) {
    using namespace int64;
    if (disabled("INTEL_RENDER_INT64_FIX")) return 0;
    if (!LLVMGetNamedMetadataNumOperands(module, "air.vertex") && !LLVMGetNamedMetadataNumOperands(module, "air.fragment")) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    std::vector<LLVMValueRef> found;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstBasicBlock(f) || kernelOnly(module, f)) continue;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                int op = LLVMGetInstructionOpcode(inst);
                LLVMTypeRef scalar = scalarOf(LLVMTypeOf(inst));
                if (LLVMGetTypeKind(scalar) != kTypeKindInteger || LLVMGetIntTypeWidth(scalar) != 64) continue;
                if (op == kUDiv || op == kSDiv || op == kURem || op == kSRem ||
                    (op >= kShl && op <= kAShr && !LLVMIsAConstant(LLVMGetOperand(inst, 1))) || isFloatToInt64(inst))
                    found.push_back(inst);
            }
    }
    if (found.empty()) return 0;
    Builder g;
    g.b = LLVMCreateBuilderInContext(context), g.context = context;
    g.i32 = LLVMInt32TypeInContext(context), g.i64 = LLVMInt64TypeInContext(context);
    for (LLVMValueRef inst : found) {
        int op = LLVMGetInstructionOpcode(inst);
        LLVMTypeRef wide = LLVMTypeOf(inst);
        g.n = lanes(wide), g.type = shaped(g.i32, g.n);
        LLVMPositionBuilderBefore(g.b, inst);
        if (isFloatToInt64(inst)) {
            const bool isSigned = coherent::hasPrefix(calledName(inst), "air.convert.s.");
            LLVMReplaceAllUsesWith(inst, g.join(g.converted(LLVMGetOperand(inst, 0), isSigned), wide));
            LLVMInstructionEraseFromParent(inst);
            continue;
        }
        Halves x = g.split(LLVMGetOperand(inst, 0)), y = g.split(LLVMGetOperand(inst, 1)), result;
        if (op >= kShl && op <= kAShr) {
            result = g.shifted(op, x, y.lo);
        } else {
            bool sign = op == kSDiv || op == kSRem;
            LLVMValueRef sx = sign ? g.ashr(x.hi, g.c(31)) : nullptr, sy = sign ? g.ashr(y.hi, g.c(31)) : nullptr;
            if (sign) x = g.negatedWhere(x, sx), y = g.negatedWhere(y, sy);
            LLVMBasicBlockRef bb = LLVMGetInstructionParent(inst), tail = splitAt(g.b, context, inst);
            Halves q, r;
            g.divide(bb, tail, x, y, q, r);
            LLVMPositionBuilderBefore(g.b, inst);
            result = op == kUDiv ? q : op == kURem ? r : op == kSDiv ? g.negatedWhere(q, g.bitXor(sx, sy)) : g.negatedWhere(r, sx);
        }
        LLVMReplaceAllUsesWith(inst, g.join(result, wide));
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(g.b);
    return (unsigned)found.size();
}

// ---- the sign of a number widened to 64 bits -----------------------------------------------------------------------------
// In vertex and fragment functions the back end makes one load of `long(numbers[i])`, whose high word is 0 where the sign belongs, so long(-1) read
// from a buffer was 4294967295 (i126). The high word is made from the low one's sign bit.
static unsigned signsOfWidenedNumbers(LLVMModuleRef module) {
    using namespace int64;
    enum { kSExt = 32, kIsWide = 64, kIsBool = 1 };
    if (disabled("INTEL_WIDE_SIGN_FIX")) return 0;
    std::vector<LLVMValueRef> found;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstBasicBlock(f) || kernelOnly(module, f)) continue;
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                if (LLVMGetInstructionOpcode(inst) != kSExt || LLVMGetIntTypeWidth(scalarOf(LLVMTypeOf(inst))) != kIsWide) continue;
                if (LLVMGetIntTypeWidth(scalarOf(LLVMTypeOf(LLVMGetOperand(inst, 0)))) == kIsBool) continue;
                std::set<LLVMValueRef> seen;
                if (usesHighWord(inst, seen)) found.push_back(inst);
            }
    }
    if (found.empty()) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    Builder g;
    g.b = LLVMCreateBuilderInContext(context), g.context = context;
    g.i32 = LLVMInt32TypeInContext(context), g.i64 = LLVMInt64TypeInContext(context);
    for (LLVMValueRef inst : found) {
        LLVMValueRef narrow = LLVMGetOperand(inst, 0);
        LLVMTypeRef wide = LLVMTypeOf(inst);
        g.n = lanes(wide), g.type = shaped(g.i32, g.n);
        LLVMPositionBuilderBefore(g.b, inst);
        LLVMValueRef word = LLVMTypeOf(narrow) == g.type ? narrow : LLVMBuildSExt(g.b, narrow, g.type, "");
        LLVMReplaceAllUsesWith(inst, g.join({word, g.ashr(word, g.c(31))}, wide));
        LLVMInstructionEraseFromParent(inst);
    }
    LLVMDisposeBuilder(g.b);
    return (unsigned)found.size();
}

// ---- SIMD16 pixel kernels with a clobbered value ---------------------------------------------------------------------
// Under a SIMD16 pixel kernel's register pressure, iCBE's allocator can give a compare whose result is only used
// through the flag a register that still holds a live value, which the compare then overwrites (i14; SIMD8 kernels
// are right). iCBE's CompilePixelShaderOpenGL is wrapped: when gen7eu::findCompareClobber finds that in the SIMD16
// kernel, the shader is compiled again SIMD8 only. INTEL_SIMD8_PIXEL=1 asks for SIMD8 only for every fragment function
// (testing). The clobber check reads Haswell's iCBE output only; Ivy Bridge's is wrapped for the SIMD level only (i77).
// The C export: (compiler, platform index, ?, OPTIMIZER_LEVEL, SIMD_LEVEL, input state, ?,
// AIR::SCompilerOutputPixelShader **, PLATFORM_STR *); it fills the caller's output block, which holds the SIMD8/16/32
// kernel pointers at 0x47fb and their sizes (uint32) at 0x4813.
typedef long (*CompilePixelShaderFn)(void *, int, void *, int, int, void *, void *, void *, void *);
static CompilePixelShaderFn originalCompilePixelShader;
static const char *const kICBEPaths[] = {
    "/Library/GPUBundles/AppleIntelHD5000GraphicsGLDriver.bundle/Contents/MacOS/iCBE.dylib",  // the plugin's order
    "/System/Library/Extensions/AppleIntelHD5000GraphicsGLDriver.bundle/Contents/MacOS/iCBE.dylib",
};
// INTELTEX_DUMP_KERNELS=<dir> (debugging): each pixel shader compile's SIMD8 and SIMD16 kernels as
// ps-<pid>-<n>[-clobbered]-simd8/16.bin, their first constant register as ps-<pid>-<n>.info and the IGIL text they came
// from as ps-<pid>-<n>.igil.
static void dumpPixelKernels(void *output, const char *tag) {
    const char *dir = getenv("INTELTEX_DUMP_KERNELS");
    const uint8_t *block = output ? *(uint8_t **)output : nullptr;
    if (!dir || !block) return;
    static std::atomic<int> serial;
    int n = serial++;
    char path[1024];
    for (int k = 0; k < 2; k++) {
        const uint8_t *kernel = nullptr;
        uint32_t size = 0;
        memcpy(&kernel, block + 0x47fb + 8 * k, sizeof kernel);
        memcpy(&size, block + 0x4813 + 4 * k, sizeof size);
        if (!kernel || !size || size > (1u << 20)) continue;
        snprintf(path, sizeof path, "%s/ps-%d-%04d%s-simd%d.bin", dir, getpid(), n, tag, k ? 16 : 8);
        if (FILE *f = fopen(path, "wb")) { fwrite(kernel, 1, size, f); fclose(f); }
    }
    uint32_t start8 = 0, start16 = 0;  // the kernels' first constant/setup register (3DSTATE_PS dispatch GRF start)
    memcpy(&start8, block + 0x481f, 4);
    memcpy(&start16, block + 0x4823, 4);
    snprintf(path, sizeof path, "%s/ps-%d-%04d%s.info", dir, getpid(), n, tag);
    if (FILE *f = fopen(path, "w")) { fprintf(f, "start8 %u start16 %u\n", start8, start16); fclose(f); }
    snprintf(path, sizeof path, "%s/ps-%d-%04d%s.igil", dir, getpid(), n, tag);
    if (!lastIGILForDump.empty())
        if (FILE *f = fopen(path, "w")) { fputs(lastIGILForDump.c_str(), f); fclose(f); }
}

static long hookedCompilePixelShader(void *compiler, int platform, void *a3, int optimizer, int simd, void *input, void *a7,
                                     void *output, void *platformInfo) {
    if (getenv("INTEL_SIMD8_PIXEL") && !disabled("INTEL_SIMD8_PIXEL")) simd = 1;
    if (eightPixelsAtATime) simd = 1;  // set by intelatomicsFixIGIL for the IGIL text this compiles
    eightPixelsAtATime = false;
    long result = originalCompilePixelShader(compiler, platform, a3, optimizer, simd, input, a7, output, platformInfo);
    if (!result || simd == 1 || !output || disabled("INTEL_SIMD16_CLOBBER_FIX")) return dumpPixelKernels(output, ""), result;
    const uint8_t *block = *(uint8_t **)output, *kernel16 = nullptr;
    uint32_t size16 = 0;
    if (!block) return result;
    memcpy(&kernel16, block + 0x4803, sizeof kernel16);
    memcpy(&size16, block + 0x4817, sizeof size16);
    if (!kernel16 || !size16 || size16 > (1u << 20)) return result;
    gen7eu::Clobber c;
    int found = gen7eu::findCompareClobber(kernel16, size16, &c);
    if (found < 0) {
        if (logging()) fprintf(stderr, "[inteltex] SIMD16 pixel kernel (%u bytes): %s\n", size16, found == -1 ? "no clobber" : "not followed");
        dumpPixelKernels(output, "");
        return result;
    }
    if (logging()) fprintf(stderr, "[inteltex] SIMD16 pixel kernel: #%d overwrites #%d's value, which #%d reads: SIMD8 only\n",
                           c.clobber, c.writer, c.reader);
    dumpPixelKernels(output, "-clobbered");
    long again = originalCompilePixelShader(compiler, platform, a3, optimizer, 1, input, a7, output, platformInfo);
    if (again) return dumpPixelKernels(output, ""), again;
    return originalCompilePixelShader(compiler, platform, a3, optimizer, simd, input, a7, output, platformInfo);  // as before
}
// Ivy Bridge's iCBE (the HD 4000 GL driver's) exports the same CompilePixelShaderOpenGL, its fourth and fifth arguments
// the OPTIMIZER_LEVEL and SIMD_LEVEL it hands to USC::CompilePixelShaderOpenGL. Only the SIMD level is changed there: the
// output block isn't read, its layout is unverified on that build.
static CompilePixelShaderFn originalCompilePixelShaderIVB;
static long hookedCompilePixelShaderIVB(void *compiler, int platform, void *a3, int optimizer, int simd, void *input, void *a7,
                                        void *output, void *platformInfo) {
    if (getenv("INTEL_SIMD8_PIXEL") && !disabled("INTEL_SIMD8_PIXEL")) simd = 1;
    if (eightPixelsAtATime) simd = 1;  // set by intelatomicsFixIGIL for the IGIL text this compiles
    eightPixelsAtATime = false;
    return originalCompilePixelShaderIVB(compiler, platform, a3, optimizer, simd, input, a7, output, platformInfo);
}
// Out of registers, iCBE's allocator displaces values: it moves one to another register and goes on with it there (USC::CTreeScanColorPool::
// Displace). With values that live on through nested branches that goes wrong (i93): the shader computes wrong results, is refused
// because no place is left, or never finishes compiling, because a merge point (phi) displaces the same value once for each block that
// leads to it, and the value then follows itself in the list of those set aside. iCBE has a way out: a pool that finds nothing to
// displace gives up, iCBE takes back what this allocator did, and its older one, which colors a graph, allocates the registers. Now the
// pool gives up as soon as it would have to displace a value. Only the builds checked by hash: their pools give up with the flag at 0x198.
static const uint64_t kDisplaceHashIvyBridge = 0xa8c5e65905bd32aULL, kDisplaceHashHaswell = 0xa8580b4155b7d70aULL;
static const size_t kDisplaceSize = 780;
enum { kNothingToDisplace = 2 };
static int giveUpInsteadOfDisplacing(char *pool, void *, void *, void *, void *, bool, char *, bool, bool, void **fresh) {
    if (logging()) fprintf(stderr, "[inteltex] register allocator: out of registers, the older allocator takes over\n");
    pool[0x198] = true;
    *fresh = nullptr;
    return kNothingToDisplace;
}
static void hookDisplace(void *iCBE) {
    unsigned char *displace = (unsigned char *)dlsym(iCBE, "_ZN3USC18CTreeScanColorPool8DisplaceERN4iSTD11CLinkedListIPNS_19CGen4LIRInstructionENS_10"
                                                           "CAllocatorEE9CIteratorEPNS_18CGen4LIRBasicBlockENS_9TimeStampESB_bPNS_16LifetimeIntervalEbbRSD_");
    const uint64_t hash = displace ? fnv1a(displace, kDisplaceSize) : 0;
    const bool known = hash == kDisplaceHashIvyBridge || hash == kDisplaceHashHaswell;
    const bool hooked = known && !disabled("INTEL_DISPLACE_FIX") && hookFunction(displace, (void *)giveUpInsteadOfDisplacing);
    if (logging()) fprintf(stderr, "[inteltex] iCBE Displace %s\n", hooked ? "hooked" : "NOT hooked");
}
// After registers went to scratch memory, iCBE drops the saves that no later load reads (USC::CSpillFillManager::
// BasicBlockSpillCodeCleanup). Of a load that fills several registers it only counts the first, so the saves of the others are dropped
// too, and those registers come back with what another thread left there: a varying whose two barycentric coordinates were saved is 0 or
// anything in single pixels (i100). Now every save stays: one that nobody reads costs less than one that is missing.
static const uint64_t kSaveCleanupHashIvyBridge = 0x60495fc35350e767ULL, kSaveCleanupHashHaswell = 0x776deac228b1e3d6ULL;
static const size_t kSaveCleanupSize = 3750, kBranchPastDroppingSaves = 0xc60;
static void keepEverySave(void *iCBE) {
    static const unsigned char jumpAlways[] = {0x90, 0xe9};  // nop, jmp: in place of je (0f 84), with its distance
    unsigned char *cleanup = (unsigned char *)dlsym(iCBE, "_ZN3USC17CSpillFillManager26BasicBlockSpillCodeCleanupEPNS_18CGen4LIRBasicBlockEPKNS_"
                                                          "24CShaderDebugLocationInfoEjj");
    const uint64_t hash = cleanup ? fnv1a(cleanup, kSaveCleanupSize) : 0;
    const bool known = hash == kSaveCleanupHashIvyBridge || hash == kSaveCleanupHashHaswell;
    const bool patched = known && !disabled("INTEL_KEEP_SAVES_FIX") && overwriteCode(cleanup + kBranchPastDroppingSaves, jumpAlways, sizeof jumpAlways);
    if (logging()) fprintf(stderr, "[inteltex] iCBE saves %s\n", patched ? "all kept" : "NOT patched");
}
static void fixRegisterAllocator(void *iCBE) {
    hookDisplace(iCBE);
    keepEverySave(iCBE);
}
static void (*originalSelectWidths)(void *kernel, unsigned, unsigned, bool *simd8, bool *simd16, bool *simd32);
static void selectWidths(void *kernel, unsigned instructions, unsigned instructions16, bool *simd8, bool *simd16, bool *simd32) {
    originalSelectWidths(kernel, instructions, instructions16, simd8, simd16, simd32);
    if (!asksForActiveLanes || !*simd32) return;
    *simd32 = false;
    *simd16 = true;
    if (logging()) fprintf(stderr, "[inteltex] kernel asks which lanes are active: SIMD16 instead of SIMD32\n");
}
static void hookSelectWidths(void *iCBE) {
    unsigned char *entry = (unsigned char *)dlsym(iCBE, "_ZN3USC31CGen7ComputeShaderKernelProgram26SelectSimdCompilationSizesEjjRbS1_S1_");
    if (entry) originalSelectWidths = (decltype(originalSelectWidths))hookFunction(entry, (void *)selectWidths);
    if (logging()) fprintf(stderr, "[inteltex] iCBE SelectSimdCompilationSizes %s\n", originalSelectWidths ? "hooked" : "NOT hooked");
}
// USC::CGen4LIRInstruction::CanBeSinked passes on to a virtual function: push rbp; mov rbp, rsp; mov rax, [rdi]; pop rbp;
// jmp [rax + offset]. An instruction has its opcode at 0x18; iCBE's names for these three: FLAGTOREG, FLAGBITSTOREG, ANDFLAGBITSTOREG.
enum { kInstructionOpcode = 0x18, kFirstCopyOfFlag = 0x14, kLastCopyOfFlag = 0x16 };
static bool (*originalMayMove)(const char *instruction);
static bool mayMove(const char *instruction) {
    int opcode;
    memcpy(&opcode, instruction + kInstructionOpcode, sizeof opcode);
    return !(asksForActiveLanes && opcode >= kFirstCopyOfFlag && opcode <= kLastCopyOfFlag) && originalMayMove(instruction);
}
static void hookMayMove(void *iCBE) {
    unsigned char *entry = (unsigned char *)dlsym(iCBE, "_ZNK3USC19CGen4LIRInstruction11CanBeSinkedEv");
    unsigned char prologue[] = {0x55, 0x48, 0x89, 0xe5, 0x48, 0x8b, 0x07, 0x5d, 0xff, 0xa0, 0, 0, 0, 0};
    if (entry) memcpy(prologue + 10, entry + 10, 2);  // the offset: any table of up to 64 KB
    if (entry) originalMayMove = (decltype(originalMayMove))hookFunction(entry, (void *)mayMove, prologue, sizeof prologue);
    if (logging()) fprintf(stderr, "[inteltex] iCBE CanBeSinked %s\n", originalMayMove ? "hooked" : "NOT hooked");
}
// iCBE's last step reorders the finished instructions (USC::ISAScheduler). It notes the flags an instruction uses in groups of eight lanes: of a
// copy from or to a whole flag register, one lane wide itself, only the first group. A kernel that picks a texture or a sampler at run time saves
// the flags, finds the first lane and puts them back; a comparison of the other lanes went past the save, its result was lost and older flags
// decided for those lanes (i139). Now such a copy uses all four groups. A register range: its first group, their number and their type.
enum { kRangeStart = 8, kRangeCount = 9, kRangeType = 10, kFlagGroups = 0x1a, kGroupsOfFlagRegister = 4 };
static void (*originalNoteRegisters)(unsigned char *operand, int which, const void *instruction, void *decoder);
static void noteRegisters(unsigned char *operand, int which, const void *instruction, void *decoder) {
    originalNoteRegisters(operand, which, instruction, decoder);
    if (operand[kRangeType] != kFlagGroups) return;
    operand[kRangeStart] &= ~(kGroupsOfFlagRegister - 1);
    operand[kRangeCount] = kGroupsOfFlagRegister;
}
static void hookNoteRegisters(void *iCBE) {
    if (disabled("INTEL_FLAG_COPY_FIX")) return;
    unsigned char *entry = (unsigned char *)dlsym(iCBE, "_ZN3USC12ISAScheduler9COpndInfo21InitializeRegIteratorENS0_11OpndRegTypeEPKNS0_9CInstInfoERNS_"
                                                        "25CGen6EUInstructionDecoderE");
    if (entry) originalNoteRegisters = (decltype(originalNoteRegisters))hookFunction(entry, (void *)noteRegisters);
    if (logging()) fprintf(stderr, "[inteltex] iCBE InitializeRegIterator %s\n", originalNoteRegisters ? "hooked" : "NOT hooked");
}
// A kernel that runs 32 lanes at once sends its messages in two halves, and a variable has registers for each half. The number of a texture that
// is picked from an array has one register for both (USC::CLirCSVariable_Scalar): reads and samples count its halves as one, but size queries, samples
// with gradients, reads of multisampled textures and accesses to writable ones as two. Only the first is loaded, so half of the threads took whatever
// the other register held for the number, mostly the first texture (i141). The two functions that load such a number now count one half.
typedef uintptr_t (*LoadPickedSource)(void *decomposer, unsigned operand, unsigned channel, unsigned, unsigned char *variable, bool, uint32_t flags);
typedef uintptr_t (*LoadPickedDestination)(void *decomposer, unsigned operand, unsigned channel, unsigned char *variable, uint32_t flags);
static LoadPickedSource originalLoadPickedSource;
static LoadPickedDestination originalLoadPickedDestination;
static void countOneHalf(unsigned char *variable) {
    enum { kVariableBits = 0x32, kHalves = 3 << 13, kOneHalf = 1 << 13 };
    uint16_t bits;
    memcpy(&bits, variable + kVariableBits, sizeof bits);
    bits = (uint16_t)((bits & ~kHalves) | kOneHalf);
    memcpy(variable + kVariableBits, &bits, sizeof bits);
}
static uintptr_t loadPickedSource(void *decomposer, unsigned operand, unsigned channel, unsigned index, unsigned char *variable, bool flag, uint32_t flags) {
    countOneHalf(variable);
    return originalLoadPickedSource(decomposer, operand, channel, index, variable, flag, flags);
}
static uintptr_t loadPickedDestination(void *decomposer, unsigned operand, unsigned channel, unsigned char *variable, uint32_t flags) {
    countOneHalf(variable);
    return originalLoadPickedDestination(decomposer, operand, channel, variable, flags);
}
static void hookPickedNumbers(void *iCBE) {
    if (disabled("INTEL_PICKED_NUMBER_FIX")) return;
    unsigned char *source = (unsigned char *)dlsym(iCBE, "_ZN3USC36CGen7_0ChannelSerialShaderDecomposer13LoadSourceVarEjNS_14SHADER_CHANNELEjRNS_21CLirCSVariable_ScalarEbNS_24SGen4LIRInstructionFlagsE");
    unsigned char *destination = (unsigned char *)dlsym(iCBE, "_ZN3USC36CGen7_0ChannelSerialShaderDecomposer18LoadDestinationVarEjNS_14SHADER_CHANNELERNS_21CLirCSVariable_ScalarENS_24SGen4LIRInstructionFlagsE");
    if (source) originalLoadPickedSource = (LoadPickedSource)hookFunction(source, (void *)loadPickedSource);
    if (destination) originalLoadPickedDestination = (LoadPickedDestination)hookFunction(destination, (void *)loadPickedDestination);
    if (logging()) fprintf(stderr, "[inteltex] iCBE LoadSourceVar and LoadDestinationVar %s\n", originalLoadPickedSource && originalLoadPickedDestination ? "hooked" : "NOT hooked");
}
// Before it gives out registers, iCBE reorders the instructions of a whole region (USC::CPassRegionPreschedulerOpt) along a graph of what has to stay
// in order. CGen4LIRDepGraph::BuildDepGraph puts memory accesses into it: a read stays after the store before it and before the store after it. Two kinds
// of reads are missing there: of all those before a region's first store only the first is held back from it (the loop over them ends after one), and
// reads of a vertex program aren't known as reads at all, as their class doesn't override IsLdInstruction. `r = d[0]; t = *p; *q = r;` then
// read *p after the store, and `d[2] = s; r = d[j];` in a vertex function read d[j] before it (i175). Both get their edges here.
namespace dependencies {
enum EdgeType { kReadBeforeStore = 3, kReadAfterStore = 4 };
typedef int (*AddEdge)(char *graph, const char *from, const char *to, unsigned reg, unsigned channels, EdgeType type, unsigned latency, bool, bool, bool);
typedef int (*BuildGraph)(char *graph, unsigned options);
static const uint64_t kBuildGraphHash = 0xa8c7f3cf2c6c7ce6ULL;  // the same code in Haswell's iCBE and in Ivy Bridge's
static const size_t kBuildGraphSize = 2484;
static AddEdge addEdge;
static BuildGraph originalBuildGraph;
static const void *vertexReads[2];  // the vtables of the forgotten classes, one for each GPU

// The layout of the graph, of its two sets of node numbers, and of a node
enum { kNodeCount = 0x23c, kNodes = 0x240, kReads = 0x248, kStores = 0x270, kOrdersMemory = 0x2da };
enum { kArrayElements = 0x18, kSetPlaces = 0x10, kSetMembers = 0x18, kSetCapacity = 0x20, kSetCount = 0x24, kNodeInstruction = 0x18 };
template <typename T> static T field(const char *object, size_t offset) {
    T value;
    memcpy(&value, object + offset, sizeof value);
    return value;
}
static bool contains(const char *set, uint32_t number) {
    if (number >= field<uint32_t>(set, kSetCapacity)) return false;
    const uint32_t place = field<const uint32_t *>(set, kSetPlaces)[number] - 1;
    return place < field<uint32_t>(set, kSetCount) && field<const uint32_t *>(set, kSetMembers)[place] == number;
}
static bool isForgottenRead(const char *node) {
    const void *const table = field<const void *>(field<const char *>(node, kNodeInstruction), 0);
    return table == vertexReads[0] || table == vertexReads[1];
}
static void addMissingEdges(char *graph) {
    const char *const *const nodes = field<const char *const *>(field<const char *>(graph, kNodes), kArrayElements);
    const char *lastStore = nullptr;
    std::vector<const char *> readsSinceStore;  // those that the original doesn't hold back from the next store
    bool isFirstKnownRead = true;
    unsigned added = 0;
    for (uint32_t number = 0; number < field<uint32_t>(graph, kNodeCount); number++) {
        const char *const node = nodes[number];
        if (!node) continue;
        if (contains(graph + kStores, number)) {
            for (const char *read : readsSinceStore) addEdge(graph, read, node, 0, 0, kReadBeforeStore, 1, false, false, false), added++;
            readsSinceStore.clear();
            lastStore = node;
        } else if (isForgottenRead(node)) {
            if (lastStore) addEdge(graph, lastStore, node, 0, 0, kReadAfterStore, 1, false, false, false), added++;
            readsSinceStore.push_back(node);
        } else if (!lastStore && contains(graph + kReads, number)) {
            if (!isFirstKnownRead) readsSinceStore.push_back(node);
            isFirstKnownRead = false;
        }
    }
    if (added && logging()) fprintf(stderr, "[inteltex] iCBE prescheduler: %u more edge(s) between reads and stores\n", added);
}
static int buildGraph(char *graph, unsigned options) {
    if (field<bool>(graph, kOrdersMemory) && field<const void *>(graph, kNodes)) addMissingEdges(graph);
    return originalBuildGraph(graph, options);
}
static void hook(void *iCBE) {
    if (disabled("INTEL_READ_ORDER_FIX")) return;
    unsigned char *const build = (unsigned char *)dlsym(iCBE, "_ZN3USC16CGen4LIRDepGraph13BuildDepGraphEj");
    addEdge = (AddEdge)dlsym(iCBE, "_ZN3USC16CGen4LIRDepGraph7AddEdgeEPNS_16CLirDepGraphNodeES2_jjNS_12LIR_DEP_TYPEEjbbb");
    static const char *const kVertexReads[] = {"_ZTVN3USC20CGen7CPLdInstructionE", "_ZTVN3USC22CGen7_5CPLdInstructionE"};
    enum { kVtableStart = 0x10 };
    for (int k = 0; k < 2; k++) if (const char *table = (const char *)dlsym(iCBE, kVertexReads[k])) vertexReads[k] = table + kVtableStart;
    const bool isKnown = build && addEdge && vertexReads[0] && vertexReads[1] && fnv1a(build, kBuildGraphSize) == kBuildGraphHash;
    if (isKnown) originalBuildGraph = (BuildGraph)hookFunction(build, (void *)buildGraph);
    if (logging()) fprintf(stderr, "[inteltex] iCBE BuildDepGraph %s\n", originalBuildGraph ? "hooked" : "NOT hooked");
}
}  // namespace dependencies
// The two functions have no name to look up: each is found by code that only it has, and starts at the prologue before that.
template <size_t kLength> static unsigned char *functionWith(void *iCBE, const unsigned char (&code)[kLength]) {
    Dl_info info;
    const void *known = dlsym(iCBE, "CompilePixelShaderOpenGL");
    if (!known || !dladdr(known, &info)) return nullptr;
    unsigned long size = 0;
    unsigned char *text = getsectiondata((const mach_header_64 *)info.dli_fbase, "__TEXT", "__text", &size), *end = text + size;
    unsigned char *found = text ? std::search(text, end, code, code + kLength) : end;
    if (!text || found == end || std::search(found + 1, end, code, code + kLength) != end) return nullptr;
    enum { kFarthest = 0x100 };
    for (unsigned char *start = found; start > text && start > found - kFarthest; start--)
        if (!memcmp(start, kPrologue, sizeof kPrologue)) return start;
    return nullptr;
}
static void hookCubeSamplers(void *iCBE) {
    if (disabled("INTEL_KERNEL_CUBE_SAMPLER_FIX")) return;
    static const unsigned char kBitOfSampler[] = {0xba, 1, 0, 0, 0, 0x45, 0x85, 0xff, 0x74, 0x09, 0x44, 0x89, 0xfe, 0x01, 0xd2, 0xff, 0xce, 0x75, 0xfa};
    static const unsigned char kIsInteger[] = {0x83, 0xe0, 0xfe, 0x83, 0xf8, 0x04, 0x75, 0x0a, 0x48, 0x8b, 0x45, 0xd0, 0xc7, 0x00, 1, 0, 0, 0};
    unsigned char *note = functionWith(iCBE, kBitOfSampler), *check = functionWith(iCBE, kIsInteger);
    if (note && check) {
        originalCheckForCube = (CheckForCube)hookFunction(check, (void *)checkForCube);
        if (originalCheckForCube) originalNoteTextures = (NoteTextures)hookFunction(note, (void *)noteTextures);
    }
    if (logging()) fprintf(stderr, "[inteltex] iCBE SetSamplerTextureMask %s\n", originalNoteTextures ? "hooked" : "NOT hooked");
}
// A vertex function reads a multisampled texture with two messages: LD_MCS fetches the texel's sample table, LD2DMS reads the sample. The last source of
// such an instruction is the message's header, a copy of r0. But CGen7CPSampleInstruction::Initialize plans four sources for LD2DMS where it needs five (for
// newer chips it does), so the table was the last one, and the sampler took texel offsets and a channel mask from it. The table fills only a
// part of its register, and none of it for a lane that a branch leaves out: the rest is what the thread before left there, and the read got 0 or garbage
// (i144). The fifth source is the header of the LD_MCS before it.
enum { kInstructionSources = 0x20, kInstructionSourceCount = 0x30, kOpcodeFetchSampleTable = 0x100, kOpcodeReadSample = 0xd2, kSourcesOfFetch = 2, kPlannedSources = 4 };
struct LIRSource { uint32_t reg; uint8_t rest[4]; };
static const void *vertexTextureInstruction;  // the vtable of USC::CGen7CPSampleInstruction
static thread_local uint32_t headerOfFetch;
static int (*originalAllocateOperands)(char *instruction);
static int (*originalAddInstruction)(void *list, char *instruction);
static uint16_t &sourceCount(char *instruction) { return *(uint16_t *)(instruction + kInstructionSourceCount); }
static bool isVertexTextureInstruction(const char *instruction, int wantedOpcode) {
    int opcode;
    memcpy(&opcode, instruction + kInstructionOpcode, sizeof opcode);
    return opcode == wantedOpcode && *(const void *const *)instruction == vertexTextureInstruction;
}
static int allocateOperands(char *instruction) {
    if (isVertexTextureInstruction(instruction, kOpcodeReadSample) && sourceCount(instruction) == kPlannedSources) sourceCount(instruction)++;
    return originalAllocateOperands(instruction);
}
static int addInstruction(void *list, char *instruction) {
    LIRSource *sources = *(LIRSource **)(instruction + kInstructionSources);
    if (isVertexTextureInstruction(instruction, kOpcodeFetchSampleTable) && sourceCount(instruction) == kSourcesOfFetch)
        headerOfFetch = sources[kSourcesOfFetch - 1].reg;
    if (isVertexTextureInstruction(instruction, kOpcodeReadSample) && sourceCount(instruction) == kPlannedSources + 1)
        sources[kPlannedSources].reg = headerOfFetch;
    return originalAddInstruction(list, instruction);
}
static void hookSampleReads(void *iCBE) {
    if (disabled("INTEL_SAMPLE_HEADER_FIX")) return;
    static const unsigned char kPrologueOfAdd[] = {0x55, 0x48, 0x89, 0xe5, 0x48, 0x83, 0xec, 0x10, 0x48, 0x8d, 0x55, 0xf8};
    enum { kBeforeFunctions = 0x10 };  // a vtable's address point comes after two words
    const char *table = (const char *)dlsym(iCBE, "_ZTVN3USC24CGen7CPSampleInstructionE");
    unsigned char *allocate = (unsigned char *)dlsym(iCBE, "_ZN3USC19CGen4LIRInstruction21AllocateOperandArraysEv");
    unsigned char *add = (unsigned char *)dlsym(iCBE, "_ZN3USC29CDecomposedLirInstructionList14AddInstructionEPNS_19CGen4LIRInstructionE");
    if (table && allocate && add) {
        vertexTextureInstruction = table + kBeforeFunctions;
        originalAddInstruction = (decltype(originalAddInstruction))hookFunction(add, (void *)addInstruction, kPrologueOfAdd, sizeof kPrologueOfAdd);
        if (originalAddInstruction) originalAllocateOperands = (decltype(originalAllocateOperands))hookFunction(allocate, (void *)allocateOperands);
    }
    if (logging()) fprintf(stderr, "[inteltex] iCBE AllocateOperandArrays %s\n", originalAllocateOperands ? "hooked" : "NOT hooked");
}
static void installICBEHook() {
    static bool done;
    if (done) return;
    if (ivyBridgePlugin) {
        done = true;
        const char *path = "/System/Library/Extensions/AppleIntelHD4000GraphicsGLDriver.bundle/Contents/MacOS/iCBE.dylib";
        void *h = dlopen(path, RTLD_NOLOAD | RTLD_LAZY);
        if (!h) h = dlopen(path, RTLD_LAZY);
        unsigned char *entry = h ? (unsigned char *)dlsym(h, "CompilePixelShaderOpenGL") : nullptr;
        if (h) fixRegisterAllocator(h), hookSelectWidths(h), hookMayMove(h), hookNoteRegisters(h), hookPickedNumbers(h), hookCubeSamplers(h), hookSampleReads(h), dependencies::hook(h);
        if (entry) originalCompilePixelShaderIVB = (CompilePixelShaderFn)hookFunction(entry, (void *)hookedCompilePixelShaderIVB);
        if (logging()) fprintf(stderr, "[inteltex] Ivy Bridge iCBE CompilePixelShaderOpenGL %s\n", originalCompilePixelShaderIVB ? "hooked" : "NOT hooked");
        return;
    }
    done = true;
    void *h = nullptr;
    for (const char *path : kICBEPaths) if ((h = dlopen(path, RTLD_NOLOAD | RTLD_LAZY))) break;
    for (const char *path : kICBEPaths) if (!h && (h = dlopen(path, RTLD_LAZY))) break;  // the plugin loads it on demand
    unsigned char *entry = h ? (unsigned char *)dlsym(h, "CompilePixelShaderOpenGL") : nullptr;
    if (h) fixRegisterAllocator(h), hookSelectWidths(h), hookMayMove(h), hookNoteRegisters(h), hookPickedNumbers(h), hookCubeSamplers(h), hookSampleReads(h), dependencies::hook(h);
    if (entry) originalCompilePixelShader = (CompilePixelShaderFn)hookFunction(entry, (void *)hookedCompilePixelShader);
    if (logging()) fprintf(stderr, "[inteltex] iCBE CompilePixelShaderOpenGL %s\n", originalCompilePixelShader ? "hooked" : "NOT hooked");
}

// ---- loops that never exit -------------------------------------------------------------------------------------------
// LLVM leaves a block that only branches back to itself where a specialized loop can't advance (MPS reductions with a
// zero stride), and nested in MPSGraph's outer-axis reductions the back end's compile of it never finishes (i71; the
// stock compiler too). A thread reaching such a loop would hang the GPU, so it returns instead.
enum { kOpcodeBr = 2, kTypeKindVoid = 0 };
static unsigned returnFromEndlessLoops(LLVMModuleRef module) {
    if (disabled("INTEL_INFINITE_LOOP_FIX")) return 0;
    unsigned n = 0;
    LLVMBuilderRef builder = nullptr;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (LLVMIsDeclaration(f)) continue;
        LLVMTypeRef result = LLVMGetReturnType(LLVMGetElementType(LLVMTypeOf(f)));
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb)) {
            LLVMValueRef branch = LLVMGetBasicBlockTerminator(bb);
            if (!branch || LLVMGetFirstInstruction(bb) != branch || LLVMGetInstructionOpcode(branch) != kOpcodeBr || LLVMIsConditional(branch) ||
                LLVMGetNumSuccessors(branch) != 1 || LLVMGetSuccessor(branch, 0) != bb)
                continue;
            if (!builder) builder = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
            LLVMPositionBuilderBefore(builder, branch);
            if (LLVMGetTypeKind(result) == kTypeKindVoid) LLVMBuildRetVoid(builder);
            else LLVMBuildRet(builder, LLVMGetUndef(result));
            LLVMInstructionEraseFromParent(branch);
            n++;
        }
    }
    if (builder) LLVMDisposeBuilder(builder);
    return n;
}

// ---- Kepler's three: half constants, gradient compares, struct copies ------------------------------------------------
// Three tests written for the Kepler adapter (n05, n12, n13) fail on Intel too, Ivy Bridge and Haswell alike, with the
// stock compiler as well; the same three rewrites as GeForceAIRCompat (NVIDIAAdapter/nvair.cpp) fix them here.

// Half vectors spelled as bitcasts in constants, bitcast (<1 x i32> <i32 bits> to <2 x half>) (WGSL `const` f16
// matrices), made IGILTargetLowering::processGlobalData recurse until the compiler crashed (n13). In global
// initializers each such bitcast becomes the plain half vector it stands for.
static double halfBitsValue(unsigned h) {
    int sign = (h >> 15) & 1, exponent = (h >> 10) & 31;
    unsigned mantissa = h & 1023;
    double v;
    if (exponent == 0) v = std::ldexp((double)mantissa, -24);
    else if (exponent == 31) v = mantissa ? NAN : INFINITY;
    else v = std::ldexp((double)(mantissa | 1024), exponent - 25);
    return sign ? -v : v;
}
static bool constantIntBytes(LLVMValueRef c, std::vector<uint8_t> &bytes) {  // low element first
    auto add = [&](LLVMValueRef v) {
        if (!v || !LLVMIsAConstantInt(v)) return false;
        unsigned width = LLVMGetIntTypeWidth(LLVMTypeOf(v));
        if (width % 8 || width > 64) return false;
        unsigned long long x = LLVMConstIntGetZExtValue(v);
        for (unsigned k = 0; k < width / 8; k++) bytes.push_back((uint8_t)(x >> (8 * k)));
        return true;
    };
    LLVMTypeRef t = LLVMTypeOf(c);
    if (LLVMGetTypeKind(t) == kTypeKindInteger) return add(c);
    if (LLVMGetTypeKind(t) != kTypeKindVector) return false;
    for (unsigned i = 0; i < LLVMGetVectorSize(t); i++)
        if (!add(LLVMIsAConstantDataVector(c) ? LLVMGetElementAsConstant(c, i) : LLVMIsAConstantVector(c) ? LLVMGetOperand(c, i) : nullptr))
            return false;
    return true;
}
static LLVMValueRef foldHalfBitcasts(LLVMContextRef context, LLVMValueRef c, bool &changed, int depth = 0) {
    enum { kOpBitCast = 41 };
    if (!c || depth > 16) return c;
    LLVMTypeRef t = LLVMTypeOf(c), half = LLVMHalfTypeInContext(context);
    if (LLVMIsAConstantExpr(c) && LLVMGetConstOpcode(c) == kOpBitCast && LLVMGetTypeKind(t) == kTypeKindVector && LLVMGetElementType(t) == half) {
        std::vector<uint8_t> bytes;
        unsigned n = LLVMGetVectorSize(t);
        if (!constantIntBytes(LLVMGetOperand(c, 0), bytes) || bytes.size() != 2 * n) return c;
        std::vector<LLVMValueRef> halves;
        for (unsigned i = 0; i < n; i++) halves.push_back(LLVMConstReal(half, halfBitsValue(bytes[2 * i] | bytes[2 * i + 1] << 8)));
        changed = true;
        return LLVMConstVector(halves.data(), n);
    }
    bool isStruct = LLVMIsAConstantStruct(c), isArray = LLVMIsAConstantArray(c), isVector = LLVMIsAConstantVector(c);
    if (!isStruct && !isArray && !isVector) return c;
    unsigned n = (unsigned)LLVMGetNumOperands(c);
    std::vector<LLVMValueRef> elements(n);
    bool inner = false;
    for (unsigned i = 0; i < n; i++) elements[i] = foldHalfBitcasts(context, LLVMGetOperand(c, i), inner, depth + 1);
    if (!inner) return c;
    changed = true;
    if (isArray) return LLVMConstArray(LLVMGetElementType(t), elements.data(), n);
    if (isVector) return LLVMConstVector(elements.data(), n);
    return LLVMGetStructName(t) ? LLVMConstNamedStruct(t, elements.data(), n)
                                : LLVMConstStructInContext(context, elements.data(), n, LLVMIsPackedStruct(t));
}
static unsigned foldHalfVectorBitcasts(LLVMModuleRef module) {
    if (disabled("INTEL_HALF_CONSTANT_FIX")) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    unsigned fixed = 0;
    for (LLVMValueRef v = LLVMGetFirstGlobal(module); v; v = LLVMGetNextGlobal(v)) {
        LLVMValueRef init = LLVMIsDeclaration(v) ? nullptr : LLVMGetInitializer(v);
        if (!init) continue;
        bool changed = false;
        LLVMValueRef folded = foldHalfBitcasts(context, init, changed);
        if (changed) LLVMSetInitializer(v, folded), fixed++;
    }
    return fixed;
}

// Instruction selection gives up on depth comparisons with gradients (sample_compare with gradient2d and its 2D-array,
// cube and cube-array forms) in kernels and fragment functions (n05, i78; ANGLE avoids them, LegacyMetalCompat/ANGLE.m).
// Each becomes the level form of the same comparison, which the plugin compiles (i24), at the level the gradients
// select with a nearest mip filter: 2D levels as for integer textures (selectedLevel), cube levels from the derivatives
// of the major axis's face coordinates, as GeForceAIRCompat's gradient samples. The 3802 runtime compiler's forms only.
// The level between two mip levels that a cube gradient selects, a float: 0.5 * log2(max over dPdx, dPdy of |d(face s, t)|^2 * size^2);
// a zero major axis gives NaN.
static LLVMValueRef exactCubeLevel(LLVMBuilderRef b, LLVMModuleRef module, LLVMValueRef texture, const char *type, LLVMValueRef coord,
                                      LLVMValueRef dPdx, LLVMValueRef dPdy) {
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), f32 = LLVMFloatTypeInContext(context);
    auto lane = [&](LLVMValueRef v, unsigned k) { return LLVMBuildExtractElement(b, v, LLVMConstInt(i32, k, false), ""); };
    auto absolute = [&](LLVMValueRef x) {
        return LLVMBuildSelect(b, LLVMBuildFCmp(b, 4 /* OLT */, x, LLVMConstReal(f32, 0.0), ""), LLVMBuildFSub(b, LLVMConstReal(f32, 0.0), x, ""), x, "");
    };
    LLVMValueRef x = lane(coord, 0), y = lane(coord, 1), z = lane(coord, 2), ax = absolute(x), ay = absolute(y), az = absolute(z);
    LLVMValueRef isX = LLVMBuildAnd(b, LLVMBuildFCmp(b, 3 /* OGE */, ax, ay, ""), LLVMBuildFCmp(b, 3 /* OGE */, ax, az, ""), "");
    LLVMValueRef yOverZ = LLVMBuildFCmp(b, 3 /* OGE */, ay, az, "");
    auto pick = [&](LLVMValueRef px, LLVMValueRef py, LLVMValueRef pz) {  // the major axis's component, then the two others
        return LLVMBuildSelect(b, isX, px, LLVMBuildSelect(b, yOverZ, py, pz, ""), "");
    };
    LLVMValueRef ma = pick(x, y, z), b1 = LLVMBuildSelect(b, isX, y, x, ""), b2 = pick(z, z, y);
    LLVMValueRef twoMa2 = LLVMBuildFMul(b, LLVMConstReal(f32, 2.0), LLVMBuildFMul(b, ma, ma, ""), "");
    LLVMValueRef size = textureSize(b, module, texture, type, 0, LLVMConstInt(i32, 0, false)), rho[2];
    for (int k = 0; k < 2; k++) {
        LLVMValueRef g = k ? dPdy : dPdx, gx = lane(g, 0), gy = lane(g, 1), gz = lane(g, 2);
        LLVMValueRef dma = pick(gx, gy, gz), db1 = LLVMBuildSelect(b, isX, gy, gx, ""), db2 = pick(gz, gz, gy);
        LLVMValueRef ds = LLVMBuildFDiv(b, LLVMBuildFSub(b, LLVMBuildFMul(b, db1, ma, ""), LLVMBuildFMul(b, b1, dma, ""), ""), twoMa2, "");
        LLVMValueRef dt = LLVMBuildFDiv(b, LLVMBuildFSub(b, LLVMBuildFMul(b, db2, ma, ""), LLVMBuildFMul(b, b2, dma, ""), ""), twoMa2, "");
        LLVMValueRef ss = LLVMBuildFMul(b, ds, size, ""), tt = LLVMBuildFMul(b, dt, size, "");
        rho[k] = LLVMBuildFAdd(b, LLVMBuildFMul(b, ss, ss, ""), LLVMBuildFMul(b, tt, tt, ""), "");
    }
    return levelOfLonger(b, module, rho);
}
// The level it selects with a nearest mip filter, clamped (NaN: 0); an i32
static LLVMValueRef cubeSelectedLevel(LLVMBuilderRef b, LLVMModuleRef module, LLVMValueRef texture, const char *type, LLVMValueRef coord,
                                      LLVMValueRef dPdx, LLVMValueRef dPdy) {
    LLVMValueRef half = LLVMConstReal(LLVMFloatTypeInContext(LLVMGetModuleContext(module)), 0.5);
    return clampedLevel(b, module, texture, type, LLVMBuildFAdd(b, exactCubeLevel(b, module, texture, type, coord, dPdx, dPdy), half, ""));
}
static unsigned fixGradientCompares(LLVMModuleRef module) {
    if (disabled("INTEL_COMPARE_GRADIENT_FIX")) return 0;
    enum { kPointerKind = 12 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef f32 = LLVMFloatTypeInContext(context), i1 = LLVMInt1TypeInContext(context), i32 = LLVMInt32TypeInContext(context);
    LLVMTypeRef v2 = LLVMVectorType(f32, 2), v3 = LLVMVectorType(f32, 3), v2i = LLVMVectorType(i32, 2);
    // gradient form: (texture, sampler, i32, coord, [i32 layer,] float reference, dPdx, dPdy, [i1 has offset, int2 offset,] i32)
    // level form:    (texture, sampler, i32, coord, [i32 layer,] float reference, [i1 has offset, int2 offset,] i1 1, float 0, i32)
    static const struct { const char *grad, *level, *type; bool cube, array; } kForms[] = {
        {"air.sample_compare_depth_2d_grad.f32", "air.sample_compare_depth_2d.f32", "depth_2d", false, false},
        {"air.sample_compare_depth_2d_array_grad.f32", "air.sample_compare_depth_2d_array.f32", "depth_2d_array", false, true},
        {"air.sample_compare_depth_cube_grad.f32", "air.sample_compare_depth_cube.f32", "depth_cube", true, false},
        {"air.sample_compare_depth_cube_array_grad.f32", "air.sample_compare_depth_cube_array.f32", "depth_cube_array", true, true},
    };
    unsigned fixed = 0;
    LLVMBuilderRef b = nullptr;
    for (const auto &form : kForms) {
        LLVMValueRef f = LLVMGetNamedFunction(module, form.grad);
        if (!f || !LLVMIsDeclaration(f) || !LLVMGetFirstUse(f)) continue;
        LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(f)), params[12];
        unsigned count = LLVMCountParamTypes(type), r = form.array ? 5 : 4;
        if (count != (form.cube ? r + 4 : r + 6) || count > 12 || LLVMGetReturnType(type) != f32) continue;
        LLVMGetParamTypes(type, params);
        LLVMTypeRef coord = form.cube ? v3 : v2;
        if (LLVMGetTypeKind(params[0]) != kPointerKind || LLVMGetTypeKind(params[1]) != kPointerKind || params[2] != i32 || params[3] != coord ||
            (form.array && params[4] != i32) || params[r] != f32 || params[r + 1] != coord || params[r + 2] != coord)
            continue;
        if (!form.cube && (params[r + 3] != i1 || params[r + 4] != v2i || params[r + 5] != i32)) continue;
        if (form.cube && params[r + 3] != i32) continue;
        LLVMTypeRef levelParams[12];
        unsigned n = 0;
        for (unsigned k = 0; k <= r; k++) levelParams[n++] = params[k];
        if (!form.cube) levelParams[n++] = i1, levelParams[n++] = v2i;
        levelParams[n++] = i1, levelParams[n++] = f32, levelParams[n++] = i32;
        LLVMValueRef levelForm = LLVMGetNamedFunction(module, form.level);
        if (!levelForm) levelForm = LLVMAddFunction(module, form.level, LLVMFunctionType(f32, levelParams, n, 0));
        else if (LLVMCountParamTypes(LLVMGetElementType(LLVMTypeOf(levelForm))) != n) continue;
        std::vector<LLVMValueRef> calls;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u))
            if (LLVMValueRef call = LLVMIsACallInst(LLVMGetUser(u)))
                if (LLVMGetCalledValue(call) == f) calls.push_back(call);
        for (LLVMValueRef call : calls) {
            if (!b) b = LLVMCreateBuilderInContext(context);
            LLVMPositionBuilderBefore(b, call);
            LLVMValueRef args[12];
            unsigned a = 0;
            for (unsigned k = 0; k <= r; k++) args[a++] = LLVMGetOperand(call, k);
            if (!form.cube) args[a++] = LLVMGetOperand(call, r + 3), args[a++] = LLVMGetOperand(call, r + 4);
            LLVMValueRef texture = LLVMGetOperand(call, 0), dPdx = LLVMGetOperand(call, r + 1), dPdy = LLVMGetOperand(call, r + 2);
            LLVMValueRef level = form.cube ? cubeSelectedLevel(b, module, texture, form.type, LLVMGetOperand(call, 3), dPdx, dPdy)
                                           : selectedLevel(b, module, texture, form.type, 2, dPdx, dPdy, nullptr);
            args[a++] = LLVMConstInt(i1, 1, 0), args[a++] = LLVMBuildSIToFP(b, level, f32, ""), args[a++] = LLVMGetOperand(call, count - 1);
            LLVMReplaceAllUsesWith(call, LLVMBuildCall(b, levelForm, args, a, ""));
            LLVMInstructionEraseFromParent(call);
            fixed++;
        }
    }
    if (b) LLVMDisposeBuilder(b);
    return fixed;
}

// In compute kernels the back end rounds the level of a gradient sample to a whole one, so textures lost the blend of two mip levels, and it
// crashes on cubes of integers (i117). In vertex functions cubes are sampled at the wrong level, in fragment functions cubes of integers. These
// samples are taken at the level the gradients select, which the shader computes: the exact one, or the nearest for integers.
// lowerIntegerGradients has done the other integer textures.
struct GradientSample {
    std::string type, plainName;  // "texture_2d_array", and the name of the form that takes a level
    unsigned coord, dPdx, dimensions;
    bool isCube, isInteger;
};
static bool parseGradientSample(const std::string &name, GradientSample &sample) {  // "air.sample_<type>_grad.<result>"
    static const std::string kSample = "air.sample_", kGradient = "_grad.";
    const size_t end = name.find(kGradient);
    if (name.compare(0, kSample.size(), kSample) || end == std::string::npos) return false;
    sample.type = name.substr(kSample.size(), end - kSample.size());
    const bool isDepth = !sample.type.compare(0, 6, "depth_");
    if (!isDepth && sample.type.compare(0, 8, "texture_")) return false;  // sample_compare_depth_*: fixGradientCompares
    sample.plainName = kSample + sample.type + "." + name.substr(end + kGradient.size());
    sample.isCube = sample.type.find("_cube") != std::string::npos;
    sample.isInteger = integerResult(name.c_str(), name.size());
    sample.dimensions = sample.isCube || sample.type.find("_3d") != std::string::npos ? 3 : 2;
    sample.coord = isDepth ? 3 : 2;  // texture, sampler, [i32,] coordinates, [i32 layer,] dPdx, dPdy, [i1, offset,] i32
    sample.dPdx = sample.coord + (sample.type.find("_array") != std::string::npos ? 2 : 1);
    return true;
}
static LLVMValueRef sampledLevel(LLVMBuilderRef b, LLVMModuleRef module, const GradientSample &sample, const std::vector<LLVMValueRef> &arguments) {
    LLVMTypeRef f32 = LLVMFloatTypeInContext(LLVMGetModuleContext(module));
    LLVMValueRef texture = arguments[0], coord = arguments[sample.coord], dPdx = arguments[sample.dPdx], dPdy = arguments[sample.dPdx + 1];
    const char *type = sample.type.c_str();
    if (sample.isInteger) return LLVMBuildSIToFP(b, cubeSelectedLevel(b, module, texture, type, coord, dPdx, dPdy), f32, "");
    LLVMValueRef level = sample.isCube ? exactCubeLevel(b, module, texture, type, coord, dPdx, dPdy)
                                       : exactLevel(b, module, texture, type, sample.dimensions, dPdx, dPdy);
    LLVMValueRef zero = LLVMConstReal(f32, 0.0);
    return LLVMBuildSelect(b, LLVMBuildFCmp(b, 2 /* OGT */, level, zero, ""), level, zero, "");  // no gradient: log2(0); NaN: 0
}
static unsigned kernelGradientSamples(LLVMModuleRef module) {
    if (disabled("INTEL_KERNEL_GRADIENT_FIX") || runtimeNamesBound(module)) return 0;
    LLVMValueRef isExplicit = LLVMConstInt(LLVMInt1TypeInContext(LLVMGetModuleContext(module)), 1, false);
    std::vector<std::pair<LLVMValueRef, GradientSample>> samples;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        GradientSample sample;
        if (!parseGradientSample(LLVMGetValueName(f), sample) || (sample.isInteger && !sample.isCube)) continue;
        for (LLVMUseRef use = LLVMGetFirstUse(f); use; use = LLVMGetNextUse(use)) {
            LLVMValueRef call = LLVMGetUser(use);
            const unsigned count = sample.dPdx + (sample.isCube ? 3 : 5);  // with the gradients and what follows them
            if (!LLVMIsACallInst(call) || LLVMGetCalledValue(call) != f || LLVMGetNumArgOperands(call) != count) continue;
            if (kernelOnly(module, callerOf(call)) || (sample.isCube && (sample.isInteger || onlyIn(module, "air.vertex", callerOf(call))))) samples.push_back({call, sample});
        }
    }
    if (samples.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    for (const auto &[call, sample] : samples) {
        LLVMPositionBuilderBefore(b, call);
        const std::vector<LLVMValueRef> arguments = argumentsOf(call);
        std::vector<LLVMValueRef> atLevel(arguments.begin(), arguments.begin() + sample.dPdx);
        atLevel.insert(atLevel.end(), arguments.begin() + sample.dPdx + 2, arguments.end() - 1);  // the offset, if any
        atLevel.insert(atLevel.end(), {isExplicit, sampledLevel(b, module, sample, arguments), arguments.back()});
        LLVMReplaceAllUsesWith(call, callNamed(b, module, sample.plainName, LLVMTypeOf(call), atLevel));
        LLVMInstructionEraseFromParent(call);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)samples.size();
}

// ---- the level a sample would take ---------------------------------------------------------------------------------------
// calculate_clamped_lod and calculate_unclamped_lod crash the compiler: the driver doesn't support them and says so, but MoltenVK writes them on every GPU for
// Vulkan's textureQueryLod (i165). Fragment functions work the level out from the change of the coordinates between pixels. The clamped one stays
// within the texture's levels and the limits of a sampler written in the shader; those of an app's sampler can't be known here.
static float halfAt(uint64_t word, unsigned bit) {
    const uint16_t bits = (uint16_t)(word >> bit);
    _Float16 number;
    memcpy(&number, &bits, sizeof number);
    return number;
}
static LLVMValueRef limitedLevel(LLVMBuilderRef b, LLVMModuleRef module, LLVMValueRef call, const std::string &type, LLVMValueRef level) {
    enum { kLowestLevel = 24, kHighestLevel = 40 };  // where the sampler's state has lod_clamp
    LLVMValueRef texture = LLVMGetOperand(call, 0);
    LLVMTypeRef f32 = LLVMTypeOf(level), i32 = LLVMInt32TypeInContext(LLVMGetModuleContext(module));
    auto larger = [&](LLVMValueRef x, LLVMValueRef y) { return LLVMBuildSelect(b, LLVMBuildFCmp(b, kRealOGT, x, y, ""), x, y, ""); };
    auto smaller = [&](LLVMValueRef x, LLVMValueRef y) { return LLVMBuildSelect(b, LLVMBuildFCmp(b, kRealOLT, x, y, ""), x, y, ""); };
    LLVMValueRef levels = callNamed(b, module, "air.get_num_mip_levels_" + type, i32, {texture});
    LLVMValueRef last = LLVMBuildUIToFP(b, LLVMBuildSub(b, levels, LLVMConstInt(i32, 1, false), ""), f32, "");
    const uint64_t state = writtenState(LLVMGetOperand(call, 1));
    LLVMValueRef lowest = LLVMConstReal(f32, state ? halfAt(state, kLowestLevel) : 0), highest = state ? smaller(last, LLVMConstReal(f32, halfAt(state, kHighestLevel))) : last;
    return smaller(larger(level, lowest), highest);  // NaN: the lowest
}
static unsigned levelQueries(LLVMModuleRef module) {
    if (disabled("INTEL_LEVEL_QUERY_FIX") || runtimeNamesBound(module)) return 0;
    enum { kTexture = 0, kCoordinates = 2 };
    static const std::string kForms[] = {"air.calculate_unclamped_lod_", "air.calculate_clamped_lod_"};
    std::vector<LLVMValueRef> queries;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (const std::string &form : kForms)
            if (!strncmp(LLVMGetValueName(f), form.c_str(), form.size()))
                for (LLVMValueRef call : coherent::callsOf(f))
                    if (onlyIn(module, "air.fragment", callerOf(call))) queries.push_back(call);
    if (queries.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    for (LLVMValueRef call : queries) {
        LLVMPositionBuilderBefore(b, call);
        const std::string name = calledName(call);
        const bool isClamped = !name.compare(0, kForms[1].size(), kForms[1]);
        const std::string type = name.substr(kForms[isClamped].size());
        LLVMValueRef texture = LLVMGetOperand(call, kTexture), coord = LLVMGetOperand(call, kCoordinates), gradients[2];
        const unsigned dimensions = lanes(LLVMTypeOf(coord));
        for (unsigned k = 0; k < 2; k++)
            gradients[k] = callNamed(b, module, (k ? "air.dfdy.v" : "air.dfdx.v") + std::to_string(dimensions) + "f32", LLVMTypeOf(coord), {coord});
        LLVMValueRef level = type.find("_cube") != std::string::npos ? exactCubeLevel(b, module, texture, type.c_str(), coord, gradients[0], gradients[1])
                                                                     : exactLevel(b, module, texture, type.c_str(), dimensions, gradients[0], gradients[1]);
        LLVMReplaceAllUsesWith(call, isClamped ? limitedLevel(b, module, call, type, level) : level);
        LLVMInstructionEraseFromParent(call);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)queries.size();
}

// ---- sample_compare with a bias ------------------------------------------------------------------------------------
// The back end can't select a depth comparison with an LOD bias ("Cannot select" aborts MTLCompilerService, taking the
// page's WebGL context). Fragment functions compare at a level instead, which they work out from the change of the
// coordinates between pixels, plus the bias; other functions have no level that a bias could change, so there it is dropped (i03).
static LLVMValueRef biasedLevel(LLVMBuilderRef b, LLVMModuleRef module, LLVMValueRef call, LLVMValueRef bias) {
    enum { kTexture = 0, kCoordinates = 3 };
    static const std::string kCompare = "air.sample_compare_";
    const std::string name = calledName(call), type = name.substr(kCompare.size(), name.find('.', kCompare.size()) - kCompare.size());
    LLVMValueRef texture = LLVMGetOperand(call, kTexture), coord = LLVMGetOperand(call, kCoordinates), gradients[2];
    const unsigned dimensions = lanes(LLVMTypeOf(coord));
    for (unsigned k = 0; k < 2; k++)
        gradients[k] = callNamed(b, module, (k ? "air.dfdy.v" : "air.dfdx.v") + std::to_string(dimensions) + "f32", LLVMTypeOf(coord), {coord});
    const bool isCube = type.find("_cube") != std::string::npos;
    LLVMValueRef level = isCube ? exactCubeLevel(b, module, texture, type.c_str(), coord, gradients[0], gradients[1])
                                : exactLevel(b, module, texture, type.c_str(), dimensions, gradients[0], gradients[1]);
    level = LLVMBuildFAdd(b, level, clampedBias(b, bias), "");
    LLVMValueRef zero = LLVMConstReal(LLVMTypeOf(level), 0.0);
    return LLVMBuildSelect(b, LLVMBuildFCmp(b, kRealOGT, level, zero, ""), level, zero, "");  // no change: log2(0); NaN: 0
}
static unsigned levelsOfBiasedCompares(LLVMModuleRef module) {
    if (disabled("INTEL_COMPARE_BIAS_FIX")) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef f32 = LLVMFloatTypeInContext(context);
    std::vector<LLVMValueRef> biased;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (strncmp(name, "air.sample_compare_depth_", 25) || strstr(name, "_grad")) continue;
        for (LLVMUseRef u = LLVMGetFirstUse(f); u; u = LLVMGetNextUse(u)) {
            LLVMValueRef call = LLVMGetUser(u);
            const int n = LLVMGetNumOperands(call);  // arguments, then the callee
            if (!LLVMIsACallInst(call) || n < 4 || LLVMGetOperand(call, n - 1) != f) continue;
            LLVMValueRef isLevel = LLVMGetOperand(call, n - 4), bias = LLVMGetOperand(call, n - 3);
            if (!LLVMIsAConstantInt(isLevel) || LLVMConstIntGetZExtValue(isLevel) || LLVMTypeOf(bias) != f32) continue;
            int lossy = 0;
            if (!LLVMIsAConstantFP(bias) || LLVMConstRealGetDouble(bias, &lossy) != 0.0) biased.push_back(call);
        }
    }
    const bool canAskForSizes = !runtimeNamesBound(module);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    for (LLVMValueRef call : biased) {
        const int isLevel = LLVMGetNumOperands(call) - 4, level = isLevel + 1;
        LLVMPositionBuilderBefore(b, call);
        if (canAskForSizes && onlyIn(module, "air.fragment", callerOf(call))) {
            LLVMSetOperand(call, level, biasedLevel(b, module, call, LLVMGetOperand(call, level)));
            LLVMSetOperand(call, isLevel, LLVMConstInt(LLVMInt1TypeInContext(context), 1, false));
        } else {
            LLVMSetOperand(call, level, LLVMConstReal(f32, 0.0));
        }
    }
    LLVMDisposeBuilder(b);
    return (unsigned)biased.size();
}

// ---- computed texel offsets ----------------------------------------------------------------------------------------
// The compiler only knows texel offsets that are constants. A computed one crashes it in kernels and vertex functions, whose pass for samplers
// with pixel coordinates reads the offset's parts as constants without a look, and it refuses all but gathers in fragment functions (i115). Such
// offsets go into the coordinates, as texels of the level that is read. Where the sampler blends two levels, each has texels of its own, so both
// are read and blended here. Whether a sampler of the app's does shows in one more sample, at the level between the two: without a blend it
// gives the nearer level's texels. Neighbouring pixels may differ in their offsets, so where the GPU would pick the level it is worked out from
// the sample's own coordinates.
// The GPU ignores every offset where a sampler has pixel coordinates; Intel's pass moves them into the coordinates in kernels only, so for samplers
// written in the shader it is done here in the other functions. foldIntegerSampleOffsets does the same for all offsets on integer textures.
struct OffsetSample {
    LLVMValueRef call;
    std::string type, plainName;  // "depth_2d_array", and the name of the form that takes a level
    unsigned coord, offset, dimensions;
    bool isGather, hasGradients;
};
static bool parseOffsetSample(LLVMModuleRef module, LLVMValueRef call, OffsetSample &sample) {  // "air.<sample|gather>_[compare_]<type>[_grad].<result>"
    static const std::string kGather = "air.gather_", kCompare = "compare_", kGradient = "_grad";
    sample.call = call;
    sample.plainName = calledName(call);
    if (integerResult(sample.plainName.c_str(), sample.plainName.size())) return false;
    sample.isGather = !sample.plainName.compare(0, kGather.size(), kGather);
    const size_t gradient = sample.plainName.find(kGradient + ".");
    sample.hasGradients = gradient != std::string::npos;
    if (sample.hasGradients) sample.plainName.erase(gradient, kGradient.size());
    sample.type = sample.plainName.substr(kGather.size(), sample.plainName.find('.', kGather.size()) - kGather.size());
    if (!sample.type.compare(0, kCompare.size(), kCompare)) sample.type.erase(0, kCompare.size());

    // texture, sampler, [i32,] coordinates, [i32 layer,] [reference,] [dPdx, dPdy,] i1, offset, [i1 is a level, level or bias,] [component,] i32
    const std::vector<LLVMValueRef> arguments = argumentsOf(call);
    LLVMContextRef context = LLVMGetModuleContext(module);
    sample.coord = sample.offset = 0;
    for (unsigned i = 0; i < arguments.size(); i++) {
        if (!sample.coord && isVectorOf(LLVMTypeOf(arguments[i]), LLVMFloatTypeInContext(context))) sample.coord = i;
        if (isVectorOf(LLVMTypeOf(arguments[i]), LLVMInt32TypeInContext(context))) sample.offset = i;
    }
    if (!sample.coord || !sample.offset) return false;
    sample.dimensions = lanes(LLVMTypeOf(arguments[sample.offset]));
    return lanes(LLVMTypeOf(arguments[sample.coord])) == sample.dimensions && (sample.isGather || sample.hasGradients || LLVMIsAConstantInt(arguments[sample.offset + 1]));
}
static bool isOffsetWrong(LLVMModuleRef module, const OffsetSample &sample) {
    const std::vector<LLVMValueRef> arguments = argumentsOf(sample.call);
    LLVMValueRef function = callerOf(sample.call), offset = arguments[sample.offset];
    if (LLVMIsAConstantAggregateZero(offset)) return false;
    if (isWrittenWithPixelCoordinates(arguments[1]) && !kernelOnly(module, function)) return true;
    return !LLVMIsAConstant(offset) && (!onlyIn(module, "air.fragment", function) || !sample.isGather);
}

// The level a sample asks for, a float: given, selected by its gradients or, in fragment functions, by those of its coordinates
static LLVMValueRef requestedLevel(LLVMBuilderRef b, LLVMModuleRef module, const OffsetSample &sample) {
    const std::vector<LLVMValueRef> arguments = argumentsOf(sample.call);
    LLVMValueRef coord = arguments[sample.coord], gradients[2], bias = nullptr;
    if (sample.hasGradients) {
        std::copy_n(arguments.begin() + sample.offset - 3, 2, gradients);
    } else {
        if (LLVMConstIntGetZExtValue(arguments[sample.offset + 1])) return arguments[sample.offset + 2];
        if (!onlyIn(module, "air.fragment", callerOf(sample.call))) return LLVMConstReal(LLVMFloatTypeInContext(LLVMGetModuleContext(module)), 0);
        const std::string vector = ".v" + std::to_string(sample.dimensions) + "f32";
        for (unsigned k = 0; k < 2; k++) gradients[k] = callNamed(b, module, (k ? "air.dfdy" : "air.dfdx") + vector, LLVMTypeOf(coord), {coord});
        bias = arguments[sample.offset + 2];
    }
    LLVMValueRef level = exactLevel(b, module, arguments[0], sample.type.c_str(), sample.dimensions, gradients[0], gradients[1]);
    return bias ? LLVMBuildFAdd(b, level, bias, "") : level;
}
// The same sample at a level, with its offset as texels of `texels`, a level's number
static LLVMValueRef sampledAt(LLVMBuilderRef b, LLVMModuleRef module, const OffsetSample &sample, LLVMValueRef level, LLVMValueRef texels) {
    std::vector<LLVMValueRef> arguments = argumentsOf(sample.call);
    unsigned offset = sample.offset;
    LLVMValueRef last = arguments.back();
    arguments.resize(offset + 1);
    arguments.insert(arguments.end(), {LLVMConstInt(LLVMInt1TypeInContext(LLVMGetModuleContext(module)), 1, false), level, last});
    if (sample.hasGradients) arguments.erase(arguments.begin() + offset - 3, arguments.begin() + offset - 1), offset -= 2;
    LLVMValueRef call = callNamed(b, module, sample.plainName, LLVMTypeOf(sample.call), arguments);
    LLVMPositionBuilderBefore(b, call);
    moveOffsetIntoCoordinates(b, module, call, sample.type.c_str(), sample.coord, offset, texels);
    LLVMPositionBuilderBefore(b, sample.call);
    return call;
}
// answer(lane) for each lane of a vector, or for a scalar as a whole
template <typename Answer> static LLVMValueRef forLanes(LLVMBuilderRef b, LLVMModuleRef module, LLVMTypeRef type, Answer answer) {
    const unsigned count = lanes(type);
    if (!count) return answer([](LLVMValueRef v) { return v; });
    LLVMValueRef result = LLVMGetUndef(type);
    for (unsigned k = 0; k < count; k++) {
        LLVMValueRef index = LLVMConstInt(LLVMInt32TypeInContext(LLVMGetModuleContext(module)), k, false);
        result = LLVMBuildInsertElement(b, result, answer([&](LLVMValueRef v) { return LLVMBuildExtractElement(b, v, index, ""); }), index, "");
    }
    return result;
}
static LLVMValueRef withOffsetInCoordinates(LLVMBuilderRef b, LLVMModuleRef module, const OffsetSample &sample) {
    enum { kNoMipFilter = 0, kNearestMipFilter = 1, kMipFilterShift = 13, kMipFilterMask = 3, kIntEQ = 32, kRealOEQ = 1 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), f32 = LLVMFloatTypeInContext(context);
    LLVMValueRef texture = LLVMGetOperand(sample.call, 0), level = requestedLevel(b, module, sample);
    auto numberOf = [&](double more) { return clampedLevel(b, module, texture, sample.type.c_str(), LLVMBuildFAdd(b, level, LLVMConstReal(f32, more), "")); };
    const uint64_t state = writtenState(LLVMGetOperand(sample.call, 1));
    const unsigned mipFilter = state >> kMipFilterShift & kMipFilterMask;
    if (state && mipFilter == kNoMipFilter) return sampledAt(b, module, sample, level, LLVMConstInt(i32, 0, false));
    int lossy = 0;
    const bool isWhole = LLVMIsAConstantFP(level) && LLVMConstRealGetDouble(level, &lossy) == floor(LLVMConstRealGetDouble(level, &lossy));
    if (isWhole || (state && mipFilter == kNearestMipFilter)) return sampledAt(b, module, sample, level, numberOf(0.5));
    LLVMValueRef low = numberOf(0), high = numberOf(1), lowLevel = LLVMBuildSIToFP(b, low, f32, "");
    LLVMValueRef isOne = LLVMBuildICmp(b, kIntEQ, low, high, "");  // below level 0 or above the last
    LLVMValueRef weight = LLVMBuildSelect(b, isOne, LLVMConstReal(f32, 0), LLVMBuildFSub(b, level, lowLevel, ""), "");
    LLVMValueRef lower = sampledAt(b, module, sample, lowLevel, low), upper = sampledAt(b, module, sample, LLVMBuildSIToFP(b, high, f32, ""), high);
    LLVMTypeRef scalar = scalarOf(LLVMTypeOf(lower));
    if (scalar != f32) weight = LLVMBuildFPTrunc(b, weight, scalar, "");
    LLVMValueRef nearer = state ? nullptr : numberOf(0.5), between = state ? nullptr : sampledAt(b, module, sample, level, nearer);
    LLVMValueRef isUpper = state ? nullptr : LLVMBuildICmp(b, kIntEQ, nearer, high, "");
    return forLanes(b, module, LLVMTypeOf(lower), [&](auto lane) {
        LLVMValueRef x = lane(lower), y = lane(upper), blend = LLVMBuildFAdd(b, x, LLVMBuildFMul(b, LLVMBuildFSub(b, y, x, ""), weight, ""), "");
        if (state) return blend;
        LLVMValueRef single = LLVMBuildSelect(b, isUpper, y, x, "");
        return LLVMBuildSelect(b, LLVMBuildFCmp(b, kRealOEQ, lane(between), single, ""), single, blend, "");
    });
}
static unsigned foldComputedOffsets(LLVMModuleRef module) {
    if (disabled("INTEL_COMPUTED_OFFSET_FIX") || runtimeNamesBound(module)) return 0;
    std::vector<OffsetSample> samples;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (strncmp(name, "air.sample_", 11) && strncmp(name, "air.gather_", 11)) continue;
        for (LLVMUseRef use = LLVMGetFirstUse(f); use; use = LLVMGetNextUse(use)) {
            LLVMValueRef call = LLVMGetUser(use);
            OffsetSample sample;
            if (LLVMIsACallInst(call) && LLVMGetCalledValue(call) == f && parseOffsetSample(module, call, sample) && isOffsetWrong(module, sample)) samples.push_back(sample);
        }
    }
    if (samples.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    for (const OffsetSample &sample : samples) {
        LLVMPositionBuilderBefore(b, sample.call);
        if (sample.isGather) {
            LLVMValueRef first = LLVMConstInt(LLVMInt32TypeInContext(LLVMGetModuleContext(module)), 0, false);
            moveOffsetIntoCoordinates(b, module, sample.call, sample.type.c_str(), sample.coord, sample.offset, first);
        } else {
            LLVMReplaceAllUsesWith(sample.call, withOffsetInCoordinates(b, module, sample));
            LLVMInstructionEraseFromParent(sample.call);
        }
    }
    LLVMDisposeBuilder(b);
    return (unsigned)samples.size();
}

// Struct copies (llvm.memcpy of a constant length): the back end moves a copy's loads above an earlier store that may
// alias its source, the stock compiler too, although the alias scopes say they may alias (n12). Each word-aligned copy
// of whole words up to 32 KiB becomes 32-bit loads and stores (in loops, the back end spent minutes on its own copies of more than 1 KiB, n128), volatile on the device and threadgroup side (the HD 4000
// still reordered plain ones, i80; a volatile copy into private memory loses values, i16). Runs after
// volatilizePunnedAccesses, which would otherwise take the new i32 views for punning.
// In vertex and fragment functions, copies to or from private memory that aren't whole words are done too, in pieces: the back end's own ones ended the
// compiler service (i127), and narrowPrivateAccesses can do those pieces.
static bool isPrivatePointer(LLVMValueRef pointer) { return LLVMGetPointerAddressSpace(LLVMTypeOf(pointer)) == 0; }
static unsigned knownAlignment(choices::Offsets &offsets, LLVMValueRef pointer, unsigned stated) {  // up to a word; raises that of a private variable to one
    enum { kWord = 4 };
    LLVMValueRef variable = isPrivatePointer(pointer) ? allocaBase(pointer) : nullptr;
    if (!variable || !offsets.isAtFixedMultipleOf(pointer, kWord)) return std::min(std::max(stated, 1u), (unsigned)kWord);
    if (LLVMGetAlignment(variable) < kWord) LLVMSetAlignment(variable, kWord);
    return kWord;
}
static void copyInPieces(LLVMBuilderRef b, choices::Offsets &offsets, LLVMValueRef copy) {
    enum { kByteBits = 8 };
    LLVMValueRef to = LLVMGetOperand(copy, 0), from = LLVMGetOperand(copy, 1);
    LLVMContextRef context = LLVMGetTypeContext(LLVMTypeOf(to));
    const unsigned length = (unsigned)LLVMConstIntGetZExtValue(LLVMGetOperand(copy, 2)), stated = (unsigned)LLVMConstIntGetZExtValue(LLVMGetOperand(copy, 3));
    const unsigned alignment = std::min(knownAlignment(offsets, to, stated), knownAlignment(offsets, from, stated));
    LLVMPositionBuilderBefore(b, copy);
    for (unsigned at = 0, size; at < length; at += size) {
        for (size = alignment; size > length - at;) size /= 2;
        LLVMTypeRef piece = LLVMIntTypeInContext(context, kByteBits * size);
        const auto placed = [&](LLVMValueRef pointer) {
            LLVMValueRef index = LLVMConstInt(LLVMInt32TypeInContext(context), at, false);
            return LLVMBuildBitCast(b, LLVMBuildGEP(b, pointer, &index, 1, ""), LLVMPointerType(piece, LLVMGetPointerAddressSpace(LLVMTypeOf(pointer))), "");
        };
        LLVMValueRef value = LLVMBuildLoad(b, placed(from), ""), store = LLVMBuildStore(b, value, placed(to));
        LLVMSetAlignment(value, size), LLVMSetAlignment(store, size);
        LLVMSetVolatile(value, !isPrivatePointer(from)), LLVMSetVolatile(store, !isPrivatePointer(to));
    }
    LLVMInstructionEraseFromParent(copy);
}
// The back end clears a struct of bytes or half-words in words, also where it doesn't begin at a multiple of four: some of them missed, and in a
// function's own variable they ended the compiler service (i170)
static unsigned clearInPieces(LLVMModuleRef module) {
    if (disabled("INTEL_UNALIGNED_CLEAR_FIX")) return 0;
    enum { kTo = 0, kValue = 1, kLength = 2, kAlignment = 3, kIsVolatile = 4, kArguments = 5, kWord = 4, kMostPieces = 1024, kByteBits = 8 };
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    if (!dataLayout) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout);
    choices::Offsets offsets(b, layout, context);
    std::vector<LLVMValueRef> clears;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        eachInstruction(f, [&](LLVMValueRef inst) {
            LLVMValueRef callee = LLVMIsACallInst(inst) ? LLVMGetCalledValue(inst) : nullptr;
            if (!callee || strncmp(LLVMGetValueName(callee), "llvm.memset.", 12) || LLVMGetNumArgOperands(inst) != kArguments) return;
            LLVMValueRef value = LLVMGetOperand(inst, kValue), length = LLVMGetOperand(inst, kLength), alignment = LLVMGetOperand(inst, kAlignment);
            if (!LLVMIsAConstantInt(value) || !LLVMIsAConstantInt(length) || !LLVMIsAConstantInt(alignment)) return;
            const unsigned long long size = std::max(1ull, LLVMConstIntGetZExtValue(alignment));
            if (size < kWord && LLVMConstIntGetZExtValue(length) <= kMostPieces * size) clears.push_back(inst);
        });
    clears.erase(std::remove_if(clears.begin(), clears.end(), [&](LLVMValueRef clear) {
        LLVMValueRef to = LLVMGetOperand(clear, kTo);
        return isPrivatePointer(to) && offsets.isAtFixedMultipleOf(to, kWord);
    }), clears.end());
    for (LLVMValueRef clear : clears) {
        LLVMPositionBuilderBefore(b, clear);
        const unsigned size = std::max(1u, (unsigned)LLVMConstIntGetZExtValue(LLVMGetOperand(clear, kAlignment)));
        const unsigned pieces = (unsigned)LLVMConstIntGetZExtValue(LLVMGetOperand(clear, kLength)) / size;
        LLVMTypeRef piece = LLVMIntTypeInContext(context, kByteBits * size), i32 = LLVMInt32TypeInContext(context);
        LLVMValueRef to = LLVMGetOperand(clear, kTo), value = LLVMConstInt(piece, 0x0101 * LLVMConstIntGetZExtValue(LLVMGetOperand(clear, kValue)), false);
        to = LLVMBuildBitCast(b, to, LLVMPointerType(piece, LLVMGetPointerAddressSpace(LLVMTypeOf(to))), "");
        for (unsigned k = 0; k < pieces; k++) {
            LLVMValueRef index = LLVMConstInt(i32, k, false);
            LLVMSetAlignment(LLVMBuildStore(b, value, LLVMBuildGEP(b, to, &index, 1, "")), size);
        }
        LLVMInstructionEraseFromParent(clear);
    }
    LLVMDisposeTargetData(layout);
    LLVMDisposeBuilder(b);
    return (unsigned)clears.size();
}
static unsigned expandConstantCopies(LLVMModuleRef module) {
    if (disabled("INTEL_COPY_EXPAND_FIX")) return 0;
    enum { kLongestCopy = 32 * 1024 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    std::vector<LLVMValueRef> copies, inPieces;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                LLVMValueRef callee = LLVMIsACallInst(inst) ? LLVMGetCalledValue(inst) : nullptr;
                if (!callee || strncmp(LLVMGetValueName(callee), "llvm.memcpy.", 12) || LLVMGetNumArgOperands(inst) != 5) continue;
                LLVMValueRef length = LLVMGetOperand(inst, 2), align = LLVMGetOperand(inst, 3), isVolatile = LLVMGetOperand(inst, 4);
                if (!LLVMIsAConstantInt(length) || !LLVMIsAConstantInt(align) || !LLVMIsAConstantInt(isVolatile)) continue;
                unsigned long long bytes = LLVMConstIntGetZExtValue(length);
                if (bytes < 1 || bytes > kLongestCopy || LLVMConstIntGetZExtValue(isVolatile)) continue;
                if (bytes % 4 == 0 && LLVMConstIntGetZExtValue(align) >= 4) copies.push_back(inst);
                else if (!kernelOnly(module, f) && (isPrivatePointer(LLVMGetOperand(inst, 0)) || isPrivatePointer(LLVMGetOperand(inst, 1)))) inPieces.push_back(inst);
            }
    if (copies.empty() && inPieces.empty()) return 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    if (const char *dataLayout = LLVMGetDataLayoutStr(module); dataLayout && !inPieces.empty()) {
        LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout);
        choices::Offsets offsets(b, layout, context);
        for (LLVMValueRef copy : inPieces) copyInPieces(b, offsets, copy);
        LLVMDisposeTargetData(layout);
    }
    for (LLVMValueRef copy : copies) {
        LLVMPositionBuilderBefore(b, copy);
        LLVMValueRef dst = LLVMGetOperand(copy, 0), src = LLVMGetOperand(copy, 1);
        dst = LLVMBuildBitCast(b, dst, LLVMPointerType(i32, LLVMGetPointerAddressSpace(LLVMTypeOf(dst))), "");
        src = LLVMBuildBitCast(b, src, LLVMPointerType(i32, LLVMGetPointerAddressSpace(LLVMTypeOf(src))), "");
        unsigned words = (unsigned)(LLVMConstIntGetZExtValue(LLVMGetOperand(copy, 2)) / 4);
        for (unsigned k = 0; k < words; k++) {
            LLVMValueRef index = LLVMConstInt(i32, k, 0);
            LLVMValueRef word = LLVMBuildLoad(b, LLVMBuildGEP(b, src, &index, 1, ""), "");
            LLVMSetAlignment(word, 4);
            LLVMValueRef store = LLVMBuildStore(b, word, LLVMBuildGEP(b, dst, &index, 1, ""));
            LLVMSetAlignment(store, 4);
            unsigned from = LLVMGetPointerAddressSpace(LLVMTypeOf(src)), to = LLVMGetPointerAddressSpace(LLVMTypeOf(dst));
            if (from == 1 || from == 3) LLVMSetVolatile(word, 1);  // device and threadgroup memory: see above
            if (to == 1 || to == 3) LLVMSetVolatile(store, 1);
        }
        LLVMInstructionEraseFromParent(copy);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)(copies.size() + inPieces.size());
}

// Vectors of three halves or halfwords in private memory next to such a copy, as in `S s = d[0]; x = s.v[i];` with half3 v[3]: the optimizer puts
// one together from the copy's words as a 48-bit integer, which the back end can't do, and it came out as 0 (i98). They have room for a fourth
// component, unless packed, so all four are read and written.
static bool holdsFourthComponent(LLVMValueRef pointer, unsigned alignment) {
    enum { kFourHalves = 8 };
    return alignment ? alignment >= kFourHalves : LLVMIsAGetElementPtrInst(pointer) || LLVMIsAAllocaInst(pointer);
}
static bool isThreeHalves(LLVMTypeRef type) {
    if (LLVMGetTypeKind(type) != kTypeKindVector || LLVMGetVectorSize(type) != 3) return false;
    LLVMTypeRef component = LLVMGetElementType(type);
    return LLVMGetTypeKind(component) == kTypeKindHalf ||
           (LLVMGetTypeKind(component) == kTypeKindInteger && LLVMGetIntTypeWidth(component) == 16);
}
static unsigned widenPrivateThreeHalves(LLVMModuleRef module) {
    if (disabled("INTEL_THREE_HALVES_FIX")) return 0;
    enum { kPrivate = 0 };
    std::vector<LLVMValueRef> accesses;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f))
        for (LLVMBasicBlockRef bb = LLVMGetFirstBasicBlock(f); bb; bb = LLVMGetNextBasicBlock(bb))
            for (LLVMValueRef inst = LLVMGetFirstInstruction(bb); inst; inst = LLVMGetNextInstruction(inst)) {
                const bool stores = LLVMIsAStoreInst(inst);
                if (!stores && !LLVMIsALoadInst(inst)) continue;
                LLVMValueRef pointer = LLVMGetOperand(inst, stores ? 1 : 0);
                LLVMTypeRef type = LLVMTypeOf(pointer);
                if (LLVMGetPointerAddressSpace(type) == kPrivate && isThreeHalves(LLVMGetElementType(type)) &&
                    holdsFourthComponent(pointer, LLVMGetAlignment(inst)))
                    accesses.push_back(inst);
            }
    if (accesses.empty()) return 0;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    LLVMValueRef lanes[] = {LLVMConstInt(i32, 0, false), LLVMConstInt(i32, 1, false), LLVMConstInt(i32, 2, false), LLVMGetUndef(i32)};
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    for (LLVMValueRef access : accesses) {
        LLVMPositionBuilderBefore(b, access);
        const bool stores = LLVMIsAStoreInst(access);
        LLVMValueRef pointer = LLVMGetOperand(access, stores ? 1 : 0);
        LLVMTypeRef three = LLVMGetElementType(LLVMTypeOf(pointer)), four = LLVMVectorType(LLVMGetElementType(three), 4);
        pointer = LLVMBuildBitCast(b, pointer, LLVMPointerType(four, kPrivate), "");
        LLVMValueRef undefined = LLVMGetUndef(stores ? three : four), wide;
        if (stores) {
            wide = LLVMBuildStore(b, LLVMBuildShuffleVector(b, LLVMGetOperand(access, 0), undefined, LLVMConstVector(lanes, 4), ""), pointer);
        } else {
            wide = LLVMBuildLoad(b, pointer, "");
            LLVMReplaceAllUsesWith(access, LLVMBuildShuffleVector(b, wide, undefined, LLVMConstVector(lanes, 3), ""));
        }
        LLVMSetAlignment(wide, LLVMGetAlignment(access));
        LLVMSetVolatile(wide, LLVMGetVolatile(access));
        LLVMInstructionEraseFromParent(access);
    }
    LLVMDisposeBuilder(b);
    return (unsigned)accesses.size();
}

// Private arrays indexed with a variable whose size isn't a multiple of 16 bytes, as `int n[17] = {}`: where the array is cleared or copied whole,
// the back end merges the stores into wider ones, takes the array to start at a multiple of their size from then on and makes addresses in it
// with an or. But the copies of a SIMD group's threads lie one right after the other, so with 68 bytes the second thread's starts at 4, and its
// n[1] was n[0] and its n[3] was n[2] (i95, in kernels; the stock compiler too). Such variables are padded to a multiple of 16 bytes. Those of vertex and
// fragment functions are only padded to whole words, for narrowPrivateAccesses. Runs after selectPrivateArrayIndices, which wants to see the arrays as the
// front end declared them.
static unsigned padUnevenArrays(LLVMModuleRef module) {
    const char *dataLayout = LLVMGetDataLayoutStr(module);
    if (disabled("INTEL_UNEVEN_ARRAY_FIX") || !dataLayout) return 0;
    enum { kWidestStore = 16, kWord = 4 };
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i8 = LLVMInt8TypeInContext(context), i32 = LLVMInt32TypeInContext(context);
    LLVMTargetDataRef layout = LLVMCreateTargetData(dataLayout);
    LLVMBuilderRef b = LLVMCreateBuilderInContext(context);
    unsigned padded = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        LLVMBasicBlockRef entry = LLVMGetFirstBasicBlock(f);
        const unsigned unit = kernelOnly(module, f) ? kWidestStore : kWord;
        for (LLVMValueRef inst = entry ? LLVMGetFirstInstruction(entry) : nullptr, next; inst; inst = next) {
            next = LLVMGetNextInstruction(inst);
            if (!LLVMIsAAllocaInst(inst) || !sharing::isConstantOne(LLVMGetOperand(inst, 0)) || !sharing::hasVariableIndex(inst)) continue;
            const unsigned uneven = LLVMABISizeOfType(layout, LLVMGetAllocatedType(inst)) % unit;
            if (!uneven) continue;
            LLVMTypeRef members[] = {LLVMGetAllocatedType(inst), LLVMArrayType(i8, unit - uneven)};
            LLVMPositionBuilderBefore(b, inst);
            LLVMValueRef variable = LLVMBuildAlloca(b, LLVMStructTypeInContext(context, members, 2, false), "");
            LLVMSetAlignment(variable, LLVMGetAlignment(inst));
            LLVMValueRef firstMember[] = {LLVMConstInt(i32, 0, 0), LLVMConstInt(i32, 0, 0)};
            LLVMReplaceAllUsesWith(inst, LLVMBuildGEP(b, variable, firstMember, 2, ""));
            LLVMInstructionEraseFromParent(inst);
            padded++;
        }
    }
    LLVMDisposeBuilder(b);
    LLVMDisposeTargetData(layout);
    return padded;
}

// ---- inline asm ---------------------------------------------------------------------------------------------------
// ANGLE writes __asm__("") into every loop it translates; IGILInstructionCleanup asks every call for its callee's name
// and dereferences null for inline asm, crashing the compiler service (i81; Electron windows with Skia's blur shadows
// stayed blank). Metal has no inline asm to run, and the front end's loop passes are done by now: the call is dropped.
static unsigned dropInlineAsm(LLVMModuleRef module) {
    return disabled("INTEL_INLINE_ASM_FIX") ? 0 : dropUnusedInlineAsmCalls(module);
}

// ---- MSL 3.2's coherent accesses and fences --------------------------------------------------------------------------
// Common/CoherentAccesses.h. The plugin crashed on them (IGILUniformAnalysis::updateArgsDependency). A SIMD group is one
// hardware thread here, so its barrier waits for nobody: it is the memory fence alone. (s09, s80)
static void emitSimdgroupBarrier(LLVMModuleRef module, LLVMBuilderRef builder, LLVMValueRef memoryFlags, LLVMValueRef) {
    static const char kBarrier[] = "air.simdgroup.barrier";
    enum { ThreadScopeSimdgroup = 4 };
    LLVMTypeRef i32 = LLVMInt32TypeInContext(LLVMGetModuleContext(module)), parameters[] = {i32, i32};
    LLVMValueRef barrier = LLVMGetNamedFunction(module, kBarrier);
    if (!barrier) barrier = LLVMAddFunction(module, kBarrier, LLVMFunctionType(LLVMVoidTypeInContext(LLVMGetModuleContext(module)), parameters, 2, 0));
    LLVMValueRef arguments[] = {memoryFlags, LLVMConstInt(i32, ThreadScopeSimdgroup, 0)};
    LLVMBuildCall(builder, barrier, arguments, 2, "");
}
static unsigned lowerCoherentAccesses(LLVMModuleRef module) {
    return disabled("INTEL_COHERENT_FIX") ? 0 : coherent::lowerAccesses(module, emitSimdgroupBarrier);
}

// ---- loops whose rounds fork ------------------------------------------------------------------------------------------
// The IGIL emitter goes through the code after an `if` once for each side, unless the sides meet before they can go elsewhere. A round of
// "if (a) { ...; if (b) break; } else { ...; if (c) break; }" goes on from both sides, so in a loop that the plugin unrolls each round
// doubled the code: 8 rounds made 762 calls, 12 rounds 12282, and with 16 the compiler filled the memory until the Mac restarted (i114;
// the stock compiler too). Such loops are marked to stay loops.
namespace rolled {
struct Loop {
    int start;
    std::vector<char> has;       // by block
    std::vector<int> lastBlocks;  // those that go back to the start
};
static std::vector<Loop> loopsOf(const escapes::Graph &g, const escapes::DominatorTree &idom) {
    std::map<int, Loop> loops;
    for (int block = 0; block < g.exit; block++)
        for (int start : g.successors[block]) {
            if (start == g.exit || !idom.dominates(start, block)) continue;
            Loop &loop = loops.insert({start, {start, std::vector<char>(g.exit + 1), {}}}).first->second;
            loop.lastBlocks.push_back(block);
            loop.has[start] = 1;
            for (std::vector<int> open{block}; !open.empty();) {
                const int inside = open.back();
                open.pop_back();
                if (loop.has[inside]) continue;
                loop.has[inside] = 1;
                open.insert(open.end(), g.predecessors[inside].begin(), g.predecessors[inside].end());
            }
        }
    std::vector<Loop> found;
    for (auto &entry : loops) found.push_back(std::move(entry.second));
    return found;
}
// A round goes on from both sides of a branch that only meet again outside the loop.
static bool roundsFork(const escapes::Graph &g, const escapes::DominatorTree &ipdom, const Loop &loop) {
    for (int block = 0; block < g.exit; block++) {
        if (!loop.has[block] || g.successors[block].size() < 2 || ipdom[block] < 0 || loop.has[ipdom[block]]) continue;
        int sidesInLoop = 0;
        for (int side : g.successors[block]) sidesInLoop += loop.has[side];
        if (sidesInLoop > 1) return true;
    }
    return false;
}
// Loop metadata is a node whose first operand is the node itself; the last blocks of a loop have to share it.
static bool keepRolled(LLVMContextRef context, const escapes::Graph &g, const Loop &loop) {
    static const char kUnroll[] = "llvm.loop.unroll.";
    const unsigned kind = LLVMGetMDKindIDInContext(context, "llvm.loop", 9);
    LLVMValueRef nothing = LLVMMDNodeInContext(context, nullptr, 0), disable = LLVMMDStringInContext(context, "llvm.loop.unroll.disable", 24);
    std::vector<LLVMValueRef> operands{nothing};
    if (LLVMValueRef known = LLVMGetMetadata(LLVMGetBasicBlockTerminator(g.blocks[loop.lastBlocks[0]]), kind)) {
        const std::vector<LLVMValueRef> old = metadataOperands(known);
        for (size_t k = 1; k < old.size(); k++) {
            const std::vector<LLVMValueRef> hint = metadataOperands(old[k]);
            unsigned length = 0;
            const char *name = hint.empty() || !hint[0] ? nullptr : LLVMGetMDString(hint[0], &length);
            if (name && length >= sizeof kUnroll - 1 && !memcmp(name, kUnroll, sizeof kUnroll - 1)) {
                if (isString(hint[0], "llvm.loop.unroll.disable")) return false;
                continue;  // [[unroll]] would win
            }
            operands.push_back(old[k]);
        }
    }
    operands.push_back(LLVMMDNodeInContext(context, &disable, 1));
    LLVMValueRef node = LLVMMDNodeInContext(context, operands.data(), (unsigned)operands.size());
    mdNodeReplaceOperand(metadataOf(node), 0, metadataOf(node));
    for (int block : loop.lastBlocks) LLVMSetMetadata(LLVMGetBasicBlockTerminator(g.blocks[block]), kind, node);
    return true;
}
}  // namespace rolled
static unsigned keepForkingLoopsRolled(LLVMModuleRef module) {
    if (disabled("INTEL_FORKING_LOOP_FIX")) return 0;
    unsigned kept = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        if (!LLVMGetFirstBasicBlock(f)) continue;
        const escapes::Graph g = escapes::graphOf(f);
        const escapes::DominatorTree idom(g.successors, g.predecessors, 0), ipdom(g.predecessors, g.successors, g.exit);
        for (const rolled::Loop &loop : rolled::loopsOf(g, idom))
            if (rolled::roundsFork(g, ipdom, loop)) kept += rolled::keepRolled(LLVMGetModuleContext(module), g, loop);
    }
    return kept;
}

// ---- SIMD groups and quad groups --------------------------------------------------------------------------------------
// Of these functions the plugin builds only simd_shuffle with its _up, _down and _xor forms and simd_broadcast, and refuses _down in
// fragment functions (i168). It crashes on the others, on all quad-group functions and on the quad-group attributes. Its back end can tell which lanes of the SIMD group are
// active, though, and the rest is made of that mask and of shuffles. A quad is four lanes, 4k to 4k + 3: in a fragment function 2 x 2
// pixels in Metal's order. Helper threads are the ones whose pixel isn't covered. (i94, i112)
namespace groups {
enum { kIntEQ = 32, kIntNE = 33, kIntUGE = 35, kIntULT = 36, kIntULE = 37, kIntSGT = 38, kIntSLT = 40, kIntUGT = 34, kRealOGT = 2, kRealOLT = 4 };

struct Group {
    LLVMBuilderRef b;
    LLVMModuleRef module;
    LLVMValueRef body;  // the function that is being built
    bool isQuad, isOnlyInKernels = true;
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context), f32 = LLVMFloatTypeInContext(context);

    LLVMValueRef number(unsigned n) const { return LLVMConstInt(i32, n, false); }
    LLVMValueRef ask(const char *intrinsic, std::vector<LLVMValueRef> arguments = {}) const {
        const unsigned id = igil.lookupName(igil.object, intrinsic, (unsigned)strlen(intrinsic));
        return LLVMBuildCall(b, igil.getDeclaration(igil.object, module, id, nullptr, 0), arguments.data(), (unsigned)arguments.size(), "");
    }
    LLVMValueRef lane() const { return ask("llvm.igil.get.simd.id"); }
    LLVMValueRef size() const { return isQuad ? number(4) : ask("llvm.igil.get.simd.size"); }
    LLVMValueRef first() const { return isQuad ? LLVMBuildAnd(b, lane(), number(~3u), "") : number(0); }
    LLVMValueRef place() const { return isQuad ? LLVMBuildAnd(b, lane(), number(3), "") : lane(); }
    LLVMValueRef everyPlace() const { return isQuad ? number(15) : LLVMBuildLShr(b, number(~0u), LLVMBuildSub(b, number(32), size(), ""), ""); }
    LLVMValueRef lowest(LLVMValueRef places) const { return missing::Word32{b, module, i32, false}.zeros("air.ctz.i32", places); }
    LLVMValueRef from(LLVMValueRef word, LLVMValueRef place) const {
        return ask("llvm.igil.simd.shuffle", {word, isQuad ? LLVMBuildOr(b, first(), place, "") : place});
    }
    LLVMValueRef active() const {
        LLVMValueRef mask = ask("llvm.igil.active.channel.mask");
        staysWhereItIs(mask);
        return isQuad ? LLVMBuildAnd(b, LLVMBuildLShr(b, mask, first(), ""), number(15), "") : mask;
    }
    LLVMValueRef ballot(LLVMValueRef condition, LLVMValueRef everyone) const {  // each side sees its own threads
        LLVMBasicBlockRef yes = block(), no = block(), after = block();
        LLVMBuildCondBr(b, condition, yes, no);
        LLVMPositionBuilderAtEnd(b, yes);
        LLVMValueRef with = active();
        LLVMBuildBr(b, after);
        LLVMPositionBuilderAtEnd(b, no);
        LLVMValueRef without = LLVMBuildXor(b, everyone, active(), "");
        LLVMBuildBr(b, after);
        LLVMPositionBuilderAtEnd(b, after);
        LLVMValueRef votes = LLVMBuildPhi(b, i32, ""), values[] = {with, without};
        LLVMBasicBlockRef blocks[] = {yes, no};
        LLVMAddIncoming(votes, values, blocks, 2);
        return votes;
    }
    LLVMBasicBlockRef block() const { return LLVMAppendBasicBlockInContext(context, body, ""); }

private:
    // Two masks are different values, even with the same call in both branches of an if: LLVM may neither merge, move nor double them.
    void staysWhereItIs(LLVMValueRef mask) const {
        static std::atomic<unsigned> made;
        const std::string number = std::to_string(made++);
        LLVMAddCallSiteAttribute(mask, ~0u, LLVMCreateStringAttribute(context, "mask", 4, number.data(), (unsigned)number.size()));
        for (const char *kind : {"convergent", "noduplicate"})
            LLVMAddCallSiteAttribute(mask, ~0u, LLVMCreateEnumAttribute(context, LLVMGetEnumAttributeKindForName(kind, strlen(kind)), 0));
    }
};

// Values travel between lanes as 32-bit words.
static LLVMValueRef toWord(const Group &g, LLVMValueRef value) {
    LLVMTypeRef type = LLVMTypeOf(value);
    if (LLVMGetTypeKind(type) == kTypeKindFloat) return LLVMBuildBitCast(g.b, value, g.i32, "");
    if (LLVMGetTypeKind(type) == kTypeKindHalf) value = LLVMBuildBitCast(g.b, value, LLVMIntTypeInContext(g.context, 16), "");
    return type == g.i32 ? value : LLVMBuildZExt(g.b, value, g.i32, "");
}
static LLVMValueRef fromWord(const Group &g, LLVMValueRef word, LLVMTypeRef type) {
    if (type == g.i32) return word;
    if (LLVMGetTypeKind(type) == kTypeKindFloat) return LLVMBuildBitCast(g.b, word, type, "");
    if (LLVMGetTypeKind(type) != kTypeKindHalf) return LLVMBuildTrunc(g.b, word, type, "");
    return LLVMBuildBitCast(g.b, LLVMBuildTrunc(g.b, word, LLVMIntTypeInContext(g.context, 16), ""), type, "");
}

enum Operation { kSum, kProduct, kMinimum, kMaximum, kAnd, kOr, kXor };
enum Range { kAllThreads, kUpToThisThread, kBeforeThisThread };
struct Reduction { const char *name; Operation operation; Range range = kAllThreads; };
static const Reduction kReductions[] = {
    {"sum.", kSum}, {"product.", kProduct}, {"min.", kMinimum}, {"max.", kMaximum}, {"and.", kAnd}, {"or.", kOr}, {"xor.", kXor},
    {"prefix_inclusive_sum.", kSum, kUpToThisThread}, {"prefix_inclusive_product.", kProduct, kUpToThisThread},
    {"prefix_exclusive_sum.", kSum, kBeforeThisThread}, {"prefix_exclusive_product.", kProduct, kBeforeThisThread},
};

// Numbers of up to 32 bits as float or int
struct Arithmetic {
    const Group &g;
    Operation operation;
    bool isFloat, isSigned;

    LLVMTypeRef type() const { return isFloat ? g.f32 : g.i32; }
    LLVMValueRef widened(LLVMValueRef x) const {
        if (LLVMTypeOf(x) == type()) return x;
        return isFloat ? LLVMBuildFPExt(g.b, x, g.f32, "") : isSigned ? LLVMBuildSExt(g.b, x, g.i32, "") : LLVMBuildZExt(g.b, x, g.i32, "");
    }
    LLVMValueRef narrowed(LLVMValueRef x, LLVMTypeRef to) const {
        return LLVMTypeOf(x) == to ? x : isFloat ? LLVMBuildFPTrunc(g.b, x, to, "") : LLVMBuildTrunc(g.b, x, to, "");
    }
    LLVMValueRef neutral() const {
        switch (operation) {
            case kProduct: return one(type());
            case kMinimum: return isFloat ? LLVMConstReal(g.f32, INFINITY) : g.number(isSigned ? 0x7fffffff : ~0u);
            case kMaximum: return isFloat ? LLVMConstReal(g.f32, -INFINITY) : g.number(isSigned ? 0x80000000 : 0);
            case kAnd: return g.number(~0u);
            default: return LLVMConstNull(type());
        }
    }
    LLVMValueRef combined(LLVMValueRef x, LLVMValueRef y) const {
        switch (operation) {
            case kSum: return isFloat ? LLVMBuildFAdd(g.b, x, y, "") : LLVMBuildAdd(g.b, x, y, "");
            case kProduct: return isFloat ? LLVMBuildFMul(g.b, x, y, "") : LLVMBuildMul(g.b, x, y, "");
            case kMinimum: return LLVMBuildSelect(g.b, isFloat ? LLVMBuildFCmp(g.b, kRealOLT, y, x, "") : LLVMBuildICmp(g.b, isSigned ? kIntSLT : kIntULT, y, x, ""), y, x, "");
            case kMaximum: return LLVMBuildSelect(g.b, isFloat ? LLVMBuildFCmp(g.b, kRealOGT, y, x, "") : LLVMBuildICmp(g.b, isSigned ? kIntSGT : kIntUGT, y, x, ""), y, x, "");
            case kAnd: return LLVMBuildAnd(g.b, x, y, "");
            case kOr: return LLVMBuildOr(g.b, x, y, "");
            case kXor: return LLVMBuildXor(g.b, x, y, "");
        }
        return nullptr;
    }

private:
    static LLVMValueRef one(LLVMTypeRef type) { return LLVMGetTypeKind(type) == kTypeKindFloat ? LLVMConstReal(type, 1) : LLVMConstInt(type, 1, false); }
};

// A loop over the active places, with the same turns in every lane
static LLVMValueRef reduced(const Group &g, LLVMValueRef x, LLVMValueRef active, const Reduction &reduction, bool isSigned) {
    const int kind = LLVMGetTypeKind(LLVMTypeOf(x));
    const Arithmetic numbers = {g, reduction.operation, kind == kTypeKindHalf || kind == kTypeKindFloat, isSigned};
    LLVMValueRef word = toWord(g, numbers.widened(x)), self = g.place();
    LLVMBasicBlockRef before = LLVMGetInsertBlock(g.b), loop = g.block(), after = g.block();
    LLVMBuildBr(g.b, loop);
    LLVMPositionBuilderAtEnd(g.b, loop);
    LLVMValueRef left = LLVMBuildPhi(g.b, g.i32, ""), result = LLVMBuildPhi(g.b, numbers.type(), ""), start = numbers.neutral();
    LLVMAddIncoming(left, &active, &before, 1), LLVMAddIncoming(result, &start, &before, 1);
    LLVMValueRef place = g.lowest(left), next = numbers.combined(result, fromWord(g, g.from(word, place), numbers.type()));
    if (reduction.range != kAllThreads)
        next = LLVMBuildSelect(g.b, LLVMBuildICmp(g.b, reduction.range == kUpToThisThread ? kIntULE : kIntULT, place, self, ""), next, result, "");
    LLVMValueRef rest = LLVMBuildAnd(g.b, left, LLVMBuildSub(g.b, left, g.number(1), ""), "");
    LLVMAddIncoming(left, &rest, &loop, 1), LLVMAddIncoming(result, &next, &loop, 1);
    LLVMBuildCondBr(g.b, LLVMBuildICmp(g.b, kIntNE, rest, g.number(0), ""), loop, after);
    LLVMPositionBuilderAtEnd(g.b, after);
    return numbers.narrowed(next, LLVMTypeOf(x));
}

enum Way { kPick, kPickXor, kShift, kRotate, kFill };
enum Missing { kForQuads, kForQuadsAndPixels, kForAll };  // the plugin has the other forms for SIMD groups
struct Move {
    const char *name;
    Way way;
    bool isUp = false;
    Missing missing = kForQuads;
    bool isMissingIn(const Group &g) const { return g.isQuad || missing == kForAll || (missing == kForQuadsAndPixels && !g.isOnlyInKernels); }
};
static const Move kMoves[] = {
    {"broadcast.", kPick}, {"shuffle.", kPick}, {"shuffle_xor.", kPickXor}, {"shuffle_up.", kShift, true}, {"shuffle_down.", kShift, false, kForQuadsAndPixels},
    {"shuffle_rotate_up.", kRotate, true, kForAll}, {"shuffle_rotate_down.", kRotate, false, kForAll},
    {"shuffle_and_fill_up.", kFill, true, kForAll}, {"shuffle_and_fill_down.", kFill, false, kForAll},
};

// The arguments: data, [filling,] number or distance[, modulo]
static LLVMValueRef moved(const Group &g, const Move &move, const std::vector<LLVMValueRef> &arguments) {
    const bool fills = move.way == kFill;
    LLVMValueRef data = toWord(g, arguments[0]), distance = LLVMBuildZExt(g.b, arguments[fills ? 2 : 1], g.i32, "");
    if (move.way == kPick) return g.from(data, LLVMBuildAnd(g.b, distance, g.number(3), ""));
    if (move.way == kPickXor) return g.from(data, LLVMBuildXor(g.b, g.place(), LLVMBuildAnd(g.b, distance, g.number(3), ""), ""));
    // A filling goes round in rows of `modulo` places, the others in the whole group.
    LLVMValueRef row = fills ? LLVMBuildZExt(g.b, arguments[3], g.i32, "") : g.size();
    LLVMValueRef self = g.place(), inRow = LLVMBuildURem(g.b, self, row, ""), steps = LLVMBuildURem(g.b, distance, row, "");
    LLVMValueRef target = LLVMBuildAdd(g.b, inRow, move.isUp ? LLVMBuildSub(g.b, row, steps, "") : steps, "");
    LLVMValueRef isPastRow = LLVMBuildICmp(g.b, kIntUGE, target, row, "");
    target = LLVMBuildSelect(g.b, isPastRow, LLVMBuildSub(g.b, target, row, ""), target, "");
    LLVMValueRef source = LLVMBuildAdd(g.b, LLVMBuildSub(g.b, self, inRow, ""), target, ""), value = g.from(data, source);
    if (move.way == kRotate) return value;
    LLVMValueRef instead = fills ? g.from(toWord(g, arguments[1]), source) : data;  // a shift past the end keeps the thread's own value
    return LLVMBuildSelect(g.b, isPastRow, move.isUp ? value : instead, move.isUp ? instead : value, "");
}

static bool isMovable(LLVMTypeRef type) {
    const int kind = LLVMGetTypeKind(scalarOf(type));
    return kind == kTypeKindFloat || kind == kTypeKindHalf || (kind == kTypeKindInteger && LLVMGetIntTypeWidth(scalarOf(type)) > 1 && LLVMGetIntTypeWidth(scalarOf(type)) <= 32);
}
template <typename Answer> static LLVMValueRef forEachLane(const Group &g, const std::vector<LLVMValueRef> &arguments, Answer answer) {
    LLVMTypeRef type = LLVMTypeOf(arguments[0]);
    if (!lanes(type)) return answer(arguments);
    LLVMValueRef result = LLVMGetUndef(type);
    for (unsigned k = 0; k < lanes(type); k++) {
        std::vector<LLVMValueRef> ofLane = arguments;
        for (LLVMValueRef &argument : ofLane)
            if (LLVMTypeOf(argument) == type) argument = LLVMBuildExtractElement(g.b, argument, g.number(k), "");
        result = LLVMBuildInsertElement(g.b, result, answer(ofLane), g.number(k), "");
    }
    return result;
}

// The result of the function `name`, without its air.simd_ or air.quad_, or null: the plugin has it, or nobody.
static LLVMValueRef answer(const Group &g, const std::string &name, const std::vector<LLVMValueRef> &arguments, LLVMTypeRef result) {
    auto is = [&](const char *function) { return coherent::hasPrefix(name, function); };
    auto isTrue = [&](LLVMValueRef v) { return LLVMBuildICmp(g.b, kIntNE, v, g.number(0), ""); };
    auto asVote = [&](LLVMValueRef v) { return LLVMGetIntTypeWidth(result) > 32 ? LLVMBuildZExt(g.b, v, result, "") : LLVMBuildTrunc(g.b, v, result, ""); };
    if (is("active_threads_mask")) return asVote(g.active());
    if (is("is_first")) return LLVMBuildICmp(g.b, kIntEQ, g.place(), g.lowest(g.active()), "");
    if (is("is_helper_thread")) return LLVMConstNull(result);  // in a kernel; see answerHelpers
    if (arguments.empty()) return nullptr;
    LLVMValueRef x = arguments[0];
    if (is("ballot")) return asVote(g.ballot(x, g.active()));
    if (is("vote_any") || is("vote_all")) {
        LLVMValueRef word = LLVMGetIntTypeWidth(LLVMTypeOf(x)) > 32 ? LLVMBuildTrunc(g.b, x, g.i32, "") : LLVMBuildZExt(g.b, x, g.i32, ""), every = g.everyPlace();
        LLVMValueRef votes = LLVMBuildAnd(g.b, word, every, "");
        return is("vote_any") ? isTrue(votes) : LLVMBuildICmp(g.b, kIntEQ, votes, every, "");
    }
    if (name == "any") return isTrue(g.ballot(x, g.active()));
    if (name == "all") {
        LLVMValueRef everyone = g.active();
        return LLVMBuildICmp(g.b, kIntEQ, g.ballot(x, everyone), everyone, "");
    }
    if (!isMovable(LLVMTypeOf(x)) || LLVMTypeOf(x) != result) return nullptr;
    if (is("broadcast_first.")) {
        LLVMValueRef first = g.lowest(g.active());
        return forEachLane(g, arguments, [&](const std::vector<LLVMValueRef> &of) { return fromWord(g, g.from(toWord(g, of[0]), first), LLVMTypeOf(of[0])); });
    }
    for (const Reduction &reduction : kReductions) {
        if (!is(reduction.name)) continue;
        LLVMValueRef everyone = g.active();
        const bool isSigned = name[strlen(reduction.name)] == 's';
        return forEachLane(g, arguments, [&](const std::vector<LLVMValueRef> &of) { return reduced(g, of[0], everyone, reduction, isSigned); });
    }
    for (const Move &move : kMoves)
        if (is(move.name) && move.isMissingIn(g) && arguments.size() == (move.way == kFill ? 4 : 2))
            return forEachLane(g, arguments, [&](const std::vector<LLVMValueRef> &of) { return fromWord(g, moved(g, move, of), LLVMTypeOf(of[0])); });
    return nullptr;
}

// Gives every call a function of its own that works the result out, inlined at the end.
static unsigned answerCalls(LLVMModuleRef module) {
    LLVMContextRef context = LLVMGetModuleContext(module);
    std::vector<LLVMValueRef> functions, bodies;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const std::string name = LLVMGetValueName(f);
        if (LLVMIsDeclaration(f) && (coherent::hasPrefix(name, "air.simd_") || coherent::hasPrefix(name, "air.quad_"))) functions.push_back(f);
    }
    unsigned answered = 0;
    LLVMAttributeRef inlined = LLVMCreateEnumAttribute(context, LLVMGetEnumAttributeKindForName("alwaysinline", 12), 0);
    for (LLVMValueRef f : functions)
        for (LLVMValueRef call : coherent::callsOf(f)) {
            LLVMTypeRef type = LLVMGetElementType(LLVMTypeOf(f));
            LLVMValueRef body = LLVMAddFunction(module, "inteltex.group", type);
            Group g = {LLVMCreateBuilderInContext(context), module, body, coherent::hasPrefix(LLVMGetValueName(f), "air.quad_"), kernelOnly(module, callerOf(call))};
            LLVMPositionBuilderAtEnd(g.b, g.block());
            std::vector<LLVMValueRef> arguments;
            for (unsigned k = 0; k < LLVMCountParams(body); k++) arguments.push_back(LLVMGetParam(body, k));
            LLVMValueRef result = answer(g, LLVMGetValueName(f) + strlen("air.simd_"), arguments, LLVMGetReturnType(type));
            if (result) LLVMBuildRet(g.b, result);
            LLVMDisposeBuilder(g.b);
            if (!result) { LLVMDeleteFunction(body); continue; }
            LLVMAddAttributeAtIndex(body, ~0u, inlined);
            LLVMSetOperand(call, LLVMGetNumOperands(call) - 1, body);
            bodies.push_back(body);
            answered++;
        }
    if (!answered) return 0;
    LLVMPassManagerRef passes = LLVMCreatePassManager();
    LLVMAddAlwaysInlinerPass(passes);
    LLVMRunPassManager(passes, module);
    LLVMDisposePassManager(passes);
    for (LLVMValueRef body : bodies) if (!LLVMGetFirstUse(body)) LLVMDeleteFunction(body);
    return answered;
}

// ---- group functions on the way out of a loop
// `if (mine) { sum = simd_sum(x); break; }`: the threads that leave together sum up. To LLVM such a block is no part of the
// loop, so the back end puts it behind the loop's end, where all threads are together again. A way back to the loop's start,
// which no thread takes (one that gets there is active), makes the block a part of the loop. The block where all ways out of the
// loop meet stays outside: the code after a loop is for all threads.
static bool asksWhoIsActive(LLVMBasicBlockRef block) {
    for (LLVMValueRef i = LLVMGetFirstInstruction(block); i; i = LLVMGetNextInstruction(i)) {
        LLVMValueRef callee = LLVMIsACallInst(i) ? LLVMGetCalledValue(i) : nullptr;
        const std::string name = callee && LLVMIsAFunction(callee) ? LLVMGetValueName(callee) : "";
        for (const char *prefix : {"air.simd_", "air.quad_"})
            if (coherent::hasPrefix(name, prefix) && !coherent::hasPrefix(name.substr(strlen(prefix)), "shuffle") &&
                !coherent::hasPrefix(name.substr(strlen(prefix)), "is_helper")) return true;
    }
    return false;
}
static std::vector<rolled::Loop> innerLoopsFirst(const escapes::Graph &g, const escapes::DominatorTree &idom) {
    std::vector<rolled::Loop> loops = rolled::loopsOf(g, idom);
    auto size = [](const rolled::Loop &loop) { return std::count(loop.has.begin(), loop.has.end(), 1); };
    std::stable_sort(loops.begin(), loops.end(), [&](const rolled::Loop &a, const rolled::Loop &b) { return size(a) < size(b); });
    return loops;
}
// `from` goes on to its successor `k`, or, where no thread is active, back to `header`
static void addWayBack(LLVMModuleRef module, LLVMValueRef function, LLVMBasicBlockRef from, unsigned k, LLVMBasicBlockRef header) {
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMValueRef end = LLVMGetBasicBlockTerminator(from);
    Group g = {LLVMCreateBuilderInContext(context), module, function, false};
    LLVMBasicBlockRef next;
    if (!LLVMGetNumSuccessors(end)) {  // a return of its own
        next = g.block();
        LLVMPositionBuilderAtEnd(g.b, next);
        LLVMValueRef result = LLVMGetNumOperands(end) ? LLVMGetOperand(end, 0) : nullptr;
        result ? LLVMBuildRet(g.b, result) : LLVMBuildRetVoid(g.b);
    } else {
        next = LLVMGetSuccessor(end, k);
        if (LLVMGetNumSuccessors(end) > 1) {  // on the edge
            LLVMBasicBlockRef edge = g.block();
            flatten::retargetPhis(g.b, next, from, edge, [](LLVMValueRef, LLVMValueRef, LLVMValueRef leaving) { return leaving; });
            LLVMSetSuccessor(end, k, edge);
            from = edge, end = nullptr;
        }
    }
    if (end) LLVMInstructionEraseFromParent(end);
    LLVMPositionBuilderAtEnd(g.b, from);
    LLVMBuildCondBr(g.b, LLVMBuildICmp(g.b, kIntNE, g.active(), g.number(0), ""), next, header);
    for (LLVMValueRef phi = LLVMGetFirstInstruction(header); phi && LLVMIsAPHINode(phi); phi = LLVMGetNextInstruction(phi)) {
        LLVMValueRef nothing = LLVMGetUndef(LLVMTypeOf(phi));
        LLVMAddIncoming(phi, &nothing, &from, 1);
    }
    LLVMDisposeBuilder(g.b);
}
static bool keepOneWayOutInItsLoop(LLVMModuleRef module, LLVMValueRef function) {
    const escapes::Graph g = escapes::graphOf(function);
    const escapes::DominatorTree idom(g.successors, g.predecessors, 0), ipdom(g.predecessors, g.successors, g.exit);
    for (const rolled::Loop &loop : innerLoopsFirst(g, idom)) {
        int meeting = loop.start;
        while (meeting >= 0 && meeting != g.exit && loop.has[meeting]) meeting = ipdom[meeting];
        for (int inside = 0; inside < g.exit; inside++) {
            if (!loop.has[inside]) continue;
            for (int out : g.successors[inside]) {
                if (loop.has[out] || out == meeting || out == g.exit) continue;
                std::vector<std::pair<int, unsigned>> ends;  // where the blocks that only this way out leads to go on elsewhere
                bool asks = false;
                for (int block = 0; block < g.exit; block++) {
                    if (!idom.dominates(out, block) || (meeting >= 0 && meeting != g.exit && idom.dominates(meeting, block))) continue;
                    asks |= asksWhoIsActive(g.blocks[block]);
                    for (unsigned k = 0; k < g.successors[block].size(); k++) {
                        const int next = g.successors[block][k];
                        if (next == g.exit || next == meeting || !idom.dominates(out, next)) ends.push_back({block, k});
                    }
                }
                if (!asks || ends.empty()) continue;
                for (const auto &[block, k] : ends) addWayBack(module, function, g.blocks[block], k, g.blocks[loop.start]);
                return true;
            }
        }
    }
    return false;
}
static unsigned keepWaysOutInTheirLoops(LLVMModuleRef module) {
    enum { kMostWaysOut = 256 };
    unsigned kept = 0;
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        bool asks = false;
        for (LLVMBasicBlockRef block = LLVMGetFirstBasicBlock(f); block && !asks; block = LLVMGetNextBasicBlock(block)) asks = asksWhoIsActive(block);
        while (asks && kept < kMostWaysOut && keepOneWayOutInItsLoop(module, f)) kept++;
    }
    return kept;
}

// The argument with the pixel's coverage, [[sample_mask]]: a parameter more where the function has none
static LLVMValueRef coverageArgument(LLVMModuleRef module, const EntryPoint &entry) {
    static const char kCoverage[] = "air.sample_mask_in";
    LLVMContextRef context = LLVMGetModuleContext(module);
    LLVMTypeRef i32 = LLVMInt32TypeInContext(context);
    std::vector<LLVMValueRef> arguments = metadataOperands(entry.operands[2]);
    for (LLVMValueRef argument : arguments) {
        std::vector<LLVMValueRef> description = metadataOperands(argument);
        if (description.size() > 1 && isString(description[1], kCoverage)) return LLVMGetParam(entry.function(), (unsigned)metadataInt(description[0]));
    }
    LLVMValueRef function = withMoreParameters(module, entry.function(), {i32});
    const unsigned last = LLVMCountParams(function) - 1;
    auto text = [&](const char *s) { return LLVMMDStringInContext(context, s, (unsigned)strlen(s)); };
    std::vector<LLVMValueRef> description = {LLVMConstInt(i32, last, false), text(kCoverage), text("air.arg_type_name"), text("uint"), text("air.arg_name"), text("coverage")};
    arguments.push_back(LLVMMDNodeInContext(context, description.data(), (unsigned)description.size()));
    replaceOperandWithNode(context, entry.node, 2, arguments);
    mdNodeReplaceOperand(metadataOf(entry.node), 0, valueAsMetadataGet(function));
    LLVMDeleteFunction(entry.function());
    return LLVMGetParam(function, last);
}

// simd_is_helper_thread and quad_is_helper_thread in fragment functions: threads whose pixel isn't covered.
static std::vector<LLVMValueRef> helperCalls(LLVMModuleRef module) {
    std::vector<LLVMValueRef> calls;
    for (const char *name : {"air.simd_is_helper_thread", "air.quad_is_helper_thread"})
        if (LLVMValueRef f = LLVMGetNamedFunction(module, name))
            for (LLVMValueRef call : coherent::callsOf(f)) calls.push_back(call);
    return calls;
}
static unsigned answerHelpers(LLVMModuleRef module) {
    if (helperCalls(module).empty()) return 0;
    std::vector<LLVMValueRef> entries;
    forEachEntryPoint(module, [&](const EntryPoint &entry) { if (!strcmp(entry.list, "air.fragment") && entry.function()) entries.push_back(entry.function()); });
    inlineCallees(module, entries);  // the coverage is an argument of the entry point
    unsigned answered = 0;
    LLVMBuilderRef b = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    forEachEntryPoint(module, [&](const EntryPoint &entry) {
        if (strcmp(entry.list, "air.fragment") || !entry.function() || entry.operands.size() < 3) return;
        std::vector<LLVMValueRef> calls = helperCalls(module);
        calls.erase(std::remove_if(calls.begin(), calls.end(), [&](LLVMValueRef call) { return callerOf(call) != entry.function(); }), calls.end());
        if (calls.empty()) return;
        LLVMValueRef coverage = coverageArgument(module, entry);
        for (LLVMValueRef call : calls) {
            LLVMPositionBuilderBefore(b, call);
            LLVMReplaceAllUsesWith(call, LLVMBuildICmp(b, kIntEQ, coverage, LLVMConstNull(LLVMTypeOf(coverage)), ""));
            LLVMInstructionEraseFromParent(call);
            answered++;
        }
    });
    LLVMDisposeBuilder(b);
    return answered;
}

// What each quad-group attribute, which the plugin doesn't know, is worked out from
enum Attribute { kThreadInQuad, kQuadInThreadgroup, kQuadsInThreadgroup, kQuadsInFullThreadgroup };
static const struct { const char *name; Attribute attribute; const char *known; } kAttributes[] = {
    {"air.thread_index_in_quadgroup", kThreadInQuad, "air.thread_index_in_simdgroup"},
    {"air.quadgroup_index_in_threadgroup", kQuadInThreadgroup, "air.simdgroup_index_in_threadgroup"},
    {"air.quadgroups_per_threadgroup", kQuadsInThreadgroup, "air.thread_index_in_simdgroup"},
    {"air.dispatch_quadgroups_per_threadgroup", kQuadsInFullThreadgroup, "air.thread_index_in_simdgroup"},
};
static LLVMValueRef valueOf(const Group &g, Attribute attribute, LLVMValueRef known) {
    LLVMValueRef two = g.number(2);
    if (attribute == kThreadInQuad) return LLVMBuildAnd(g.b, known, g.number(3), "");
    if (attribute == kQuadInThreadgroup)
        return LLVMBuildAdd(g.b, LLVMBuildMul(g.b, known, LLVMBuildLShr(g.b, g.size(), two, ""), ""), LLVMBuildLShr(g.b, g.lane(), two, ""), "");
    const char *size = attribute == kQuadsInThreadgroup ? "llvm.igil.get.local.size" : "llvm.igil.get.enqueued.local.size";
    LLVMValueRef threads = g.number(1);
    for (unsigned axis = 0; axis < 3; axis++) threads = LLVMBuildMul(g.b, threads, g.ask(size, {g.number(axis)}), "");
    return LLVMBuildLShr(g.b, LLVMBuildAdd(g.b, threads, g.number(3), ""), two, "");
}
static unsigned answerAttributes(LLVMModuleRef module) {
    LLVMContextRef context = LLVMGetModuleContext(module);
    return rewriteEachArgument(module, [&](LLVMValueRef function, std::vector<LLVMValueRef> description) {
        const long param = description.size() < 2 ? -1 : metadataInt(description[0]);
        const auto *quad = std::find_if(std::begin(kAttributes), std::end(kAttributes), [&](const auto &a) { return param >= 0 && isString(description[1], a.name); });
        if (quad == std::end(kAttributes) || !function || (unsigned long)param >= LLVMCountParams(function)) return std::vector<LLVMValueRef>();
        LLVMValueRef argument = LLVMGetParam(function, (unsigned)param);
        std::vector<LLVMValueRef> users;
        for (LLVMUseRef use = LLVMGetFirstUse(argument); use; use = LLVMGetNextUse(use)) users.push_back(LLVMGetUser(use));
        Group g = {LLVMCreateBuilderInContext(context), module, function, false};
        LLVMPositionBuilderBefore(g.b, LLVMGetFirstInstruction(LLVMGetFirstBasicBlock(function)));
        LLVMTypeRef type = LLVMTypeOf(argument);
        LLVMValueRef value = valueOf(g, quad->attribute, type == g.i32 ? argument : LLVMBuildZExt(g.b, argument, g.i32, ""));
        if (type != g.i32) value = LLVMBuildTrunc(g.b, value, type, "");
        LLVMDisposeBuilder(g.b);
        for (LLVMValueRef user : users)
            for (int k = 0; k < LLVMGetNumOperands(user); k++) if (LLVMGetOperand(user, k) == argument) LLVMSetOperand(user, k, value);
        description[1] = LLVMMDStringInContext(context, quad->known, (unsigned)strlen(quad->known));
        return description;
    });
}

static unsigned answerSizes(LLVMModuleRef module) {  // threads_per_simdgroup as a function: where a filling's rows are the whole group
    unsigned answered = 0;
    for (const char *name : {"air.get_simdgroup_size.i16", "air.get_simdgroup_size.i32"})
        if (LLVMValueRef f = LLVMGetNamedFunction(module, name))
            for (LLVMValueRef call : coherent::callsOf(f)) {
                Group g = {LLVMCreateBuilderInContext(LLVMGetModuleContext(module)), module, nullptr, false};
                LLVMPositionBuilderBefore(g.b, call);
                LLVMReplaceAllUsesWith(call, LLVMTypeOf(call) == g.i32 ? g.size() : LLVMBuildTrunc(g.b, g.size(), LLVMTypeOf(call), ""));
                LLVMInstructionEraseFromParent(call);
                LLVMDisposeBuilder(g.b);
                answered++;
            }
    return answered;
}

static unsigned answerGroups(LLVMModuleRef module) {
    if (disabled("INTEL_SIMD_GROUP_FIX") || !resolveIGIL()) return 0;
    if (const unsigned kept = keepWaysOutInTheirLoops(module); kept && logging())
        fprintf(stderr, "[inteltex] %u way(s) out of a loop with SIMD-group functions kept in the loop\n", kept);
    const unsigned attributes = answerAttributes(module), helpers = answerHelpers(module), sizes = answerSizes(module);
    return attributes + helpers + sizes + answerCalls(module);
}
}  // namespace groups

enum PluginScope { kEveryPlugin, kIvyBridgeOnly, kHaswellOnly };
enum Condition { kAlways, kOnlyIfPreviousChanged };
struct ModuleFix {
    unsigned (*apply)(LLVMModuleRef module);
    const char *logFormat;  // with %u for the count
    PluginScope scope = kEveryPlugin;
    Condition condition = kAlways;
};
// In this order: some rewrites prepare the module for later ones.
static const ModuleFix kModuleFixes[] = {
    {lowerCoherentAccesses, "%u coherent access(es) and fence(s) lowered"},  // first: the others don't know them
    {groups::answerGroups, "%u SIMD-group and quad-group function(s) and attribute(s) made of the active lanes and shuffles"},
    {ivbInlineConstants, "%u load(s) of program-scope constants read their values", kIvyBridgeOnly},
    {ivbArgumentBuffers, "%u function(s): argument-buffer pointers made hidden buffers", kIvyBridgeOnly},
    {ivbArgumentBufferOffsets, "%u argument-buffer member access(es) in vertex/fragment functions done at byte offsets", kIvyBridgeOnly},
    {metalMagnitudes, "%u type(s) of LLVM's fabs made Metal's"},
    {dropInlineAsm, "%u inline asm call(s) dropped"},
    {dropMaxWorkGroupSize, "%u air.max_work_group_size attribute(s) dropped"},
    {returnFromEndlessLoops, "%u loop(s) that never exit made returns"},
    {dropArrayStructInfo, "struct info dropped from %u array-of-struct argument(s)"},
    {moveEmulatedReferenceSlotsToLocation, "%u argument-buffer reference(s) given the hidden buffer the driver binds", kHaswellOnly},
    {fixEscapedHandleLoads, "%u texture/sampler load(s) through escaped pointers re-indexed into the argument"},
    {fixVertexSignedSubwords, "%u signed i8/i16 conversion(s) in a vertex function done on the 32-bit word"},
    {fixGradientCompares, "%u depth comparison(s) with gradients done at level 0"},
    {foldHalfVectorBitcasts, "%u constant(s) with half vectors spelled as bitcasts rewritten"},
    {levelQueries, "%u question(s) for a sample's level answered"},
    {levelsOfBiasedCompares, "%u depth comparison(s) with an LOD bias made at a level"},
    {clampSampleBias, "%u sample bias(es) clamped to [-16, 15.99]"},  // after levelsOfBiasedCompares, whose biases are gone
    {lowerIntegerGradients, "%u integer gradient sample(s) done at the level the gradients select"},
    {kernelGradientSamples, "%u gradient sample(s) in kernels, or of cubes in vertex functions, done at the level the gradients select"},
    {widenNarrowDivisions, "%u 8/16-bit division(s) done on 32-bit lanes"},  // before signedDivisionNegations, which then sees the 32-bit divides
    {signedDivisionNegations, "%u signed division(s) of a negated value done on the value"},
    {selectWideDivisionLanes, "%u vector lane(s) picked by a 64-bit quotient done with selects"},
    {signedPowerOfTwoDivisions, "%u signed division(s) by a power of two done with shifts"},  // after the two division rewrites above
    {foldConstantCalls, "%u integer function call(s) of constants folded"},
    {selectWideDivisionLanes, "%u vector lane(s) picked by a 64-bit shift of a folded constant done with selects", kEveryPlugin, kOnlyIfPreviousChanged},  // the fold can leave a shift of a constant as an index (i59)
    {widenNarrowMinMax, "%u 8/16-bit min / max / clamp call(s) done on 32-bit lanes"},
    {foldConstantSaturation, "%u addsat / subsat of constants folded"},
    {expandSaturation, "%u 32-bit addsat / signed subsat written out as add, compares and selects"},  // after the fold: what's left may still become constant in the plugin's passes
    {addMissingFunctions, "%u call(s) of functions that the plugin's library lacks or has wrong written out"},
    {packSignedFields, "%u snorm10a2 pack(s) done field by field"},
    {exactMadSat, "%u madsat / mulhi / madhi call(s) done with 32-bit operations"},
    {exact64BitMultiplies, "%u 64-bit multiply / mulhi / madhi call(s) built from 32-bit limbs"},
    {inlineHandleArrayCallees, "%u function(s) that are passed textures or samplers of an array inlined"},  // before the rewrites that look at where a handle comes from
    {loadChosenMembers, "%u texture/sampler load(s) from a chosen member of an argument buffer done for each member", kHaswellOnly},  // for the next
    {indexChosenHandles, "%u texture/sampler load(s) from a chosen place in an array done at a chosen index"},
    {picksInArgumentBuffers, "%u use(s) of what a variable picks in an argument buffer done for each element", kHaswellOnly},
    {cubeReads, "%u cube read(s) given the hardware's coordinates"},
    {noteFlatCubes, "%u"},
    {describeWritableReads, "%u read(s) of read_write textures given their level in x"},
    {cubeArrayReads, "%u cube array read(s) done as samples"},
    {wideGathers, "%u gather(s) of 16-bit integers done with 32 bits"},
    {wideCoordinates, "%u read(s) and write(s) at 16-bit texture coordinates done at 32-bit ones"},
    {shortCubesAsInt, "%u 16-bit integer cube(s) in a kernel called 32-bit ones"},
    {alphaGathers, "%u alpha gather(s) from integer textures checked against a sample", kIvyBridgeOnly},  // before the next, whose sampler is for gathers only
    {linearCubeGathers, "%u cube gather(s) given a linear constexpr sampler (seamless at face edges)"},
    {greenGathers, "%u green gather(s) checked against a red one, sampled where the two agree"},  // before foldIntegerSampleOffsets, which then fixes the offsets of both gathers
    {foldIntegerSampleOffsets, "%u integer texture sample(s): texel offset moved into the coordinates"},
    {fixSamplerStateWords, "%u constexpr sampler(s) in the [2 x i64] form rewritten as i64"},
    {foldComputedOffsets, "%u computed texel offset(s) moved into the coordinates"},  // reads those samplers' words
    {remapComputeLevels, "%u explicit level(s) in a compute kernel remapped for the sampler's mip blend"},
    {selectNarrowVectorInserts, "%u insert(s) at a run-time index into a bool / byte / halfword vector done with a select per lane"},
    {widenThreadgroupBools, "%u threadgroup bool(s) widened to i8"},
    {pinConstantThreadgroupAtomics, "%u threadgroup atomic(s) holding only constants read once, volatile"},
    {fixFloat3Inputs, "%u float3 vertex/fragment input(s) read through fmax"},
    {foldNumSamples, "%u get_num_samples() call(s) replaced by the pipeline's sample count"},
    {splitPrivatePointerSelects, "%u load(s)/store(s) through a select of private pointers split per pointer"},
    {choicesFromBufferTables, "%u table(s) of buffers that a variable picks from made choices between buffers"},  // before the rewrites of private arrays, which pad such tables
    {widenNarrowPrivateArrays, "%u private array(s) of bytes / halfwords done on 32-bit words"},  // before selectPrivateArrayIndices, which then rewrites the i32 arrays
    {selectPrivateArrayIndices, "%u variable-index private array access(es) done at constant indices"},
    {wordPrivateSubwords, "%u aligned byte/halfword access(es) to private memory done on the 32-bit word"},  // after the one before it: a variable without a variable index ends up in registers
    {padUnevenArrays, "%u private array(s) padded to a multiple of 16 bytes"},
    {sharePrivateArrays, "%u private array(s) put in the memory of one that no path uses with them"},
    {volatilizePunnedAccesses, "%u access(es) to a buffer viewed as different types made volatile"},
    {clearInPieces, "%u clear(s) of small numbers done one by one"},
    {expandConstantCopies, "%u constant-length copie(s) done as loads and stores"},  // after volatilizePunnedAccesses (see there)
    {widenPrivateThreeHalves, "%u private vector(s) of 3 halves read or written as 4", kEveryPlugin, kOnlyIfPreviousChanged},
    {inlineBufferCallees, "%u function(s) that are passed different buffers inlined"},  // before the next, for the branches this brings together
    {flattenBranchChains, "%u short branch(es) folded into selects"},
    {selectBufferIndices, "%u select(s) of pointers into one buffer turned into a selected index or loads of both fields"},  // after flattenBranchChains, whose selects can pick pointers
    {compareBufferNumbers, "%u compare(s) of buffer pointers done with the buffers' numbers"},  // before the split, as the choices are still there
    {splitBufferChoices, "%u access(es) through a pointer chosen between buffers done per buffer"},  // after the two rewrites above, which make and remove such selects
    {chooseBufferOffsets, "%u access(es) in a kernel through a pointer selected within a buffer done at a selected offset"},  // after the split, which leaves such pointers
    {accessesToPickedElements, "%u call(s) with a writable, multisampled or patch texture or a sampler that a variable picks from an array done with a branch for each"},  // after the loads at a chosen index
    {keepBufferSteps, "%u load(s) in a vertex/fragment function done at an offset in bytes from the buffer's start"},
    {volatilePrivateReloads, "%u load(s) from private variables that are copied and stored to at a run-time index made volatile"},
    {structurizeNestedEscapes, "%u function(s) with nested early exits structurized"},  // after the rewrites that change the control flow
    {keepForkingLoopsRolled, "%u loop(s) whose rounds fork kept from unrolling"},
    {bitTestCompares, "%u compare(s) of a 0/1 value with 1 in a vertex/fragment module done as a compare with 0"},
    {narrowPrivateAccesses, "%u byte / halfword access(es) to private memory in a vertex/fragment function done on the 32-bit word"},
    {splitRenderVectors, "%u vector load(s)/store(s) in a vertex/fragment function done lane by lane"},
    {expandRenderInt64, "%u 64-bit division(s) / variable shift(s) / conversion(s) in a vertex/fragment function done on 32-bit halves"},
    {signsOfWidenedNumbers, "%u sign extension(s) to 64 bits in a vertex/fragment function done on 32-bit halves"},  // after the rewrite above, which has such numbers as factors
    {widenNarrowVectorCompares, "%u compare(s), select(s) and operation(s) on byte / halfword vectors in a vertex/fragment module done on 32-bit lanes"},
    {splitHalfwordBytes, "%u bitcast(s) of halfwords to bytes in a vertex/fragment module done lane by lane"},  // after the rewrites above, which see the module as before
    {packByteHalfwords, "%u bitcast(s) of bytes to halfwords put together lane by lane (Ivy Bridge)"},
    {orderTables, "%u constant table(s) put in the order of their alignments"},  // after the rewrites that add tables
    {patchArraysByReference, "%u array(s) of textures or samplers passed to a tessellated function by reference"},  // last: other rewrites know such arrays by this
};

static bool appliesToThisPlugin(PluginScope scope) {
    return scope == kEveryPlugin || (scope == kIvyBridgeOnly) == ivyBridgePlugin;
}
// INTEL_LLVM_ARGS="-print-after-all ...": options of the plugin's LLVM, for diagnostics
static void parseLLVMOptionsOnce() {
    static bool optionsParsed;
    const char *llvmArgs = getenv("INTEL_LLVM_ARGS");
    if (!llvmArgs || optionsParsed) return;
    optionsParsed = true;
    std::istringstream words(llvmArgs);
    static std::vector<std::string> options{std::istream_iterator<std::string>(words), {}};
    std::vector<const char *> argv = {"IntelTextureAtomics"};
    for (const std::string &option : options) argv.push_back(option.c_str());
    LLVMParseCommandLineOptions((int)argv.size(), argv.data(), "");
}
static void applyModuleFixes(LLVMModuleRef module) {
    parseLLVMOptionsOnce();
    unsigned previousChanges = 0;
    for (const ModuleFix &fix : kModuleFixes) {
        bool runs = appliesToThisPlugin(fix.scope) && (fix.condition == kAlways || previousChanges);
        unsigned changes = runs ? fix.apply(module) : 0;
        if (changes && logging()) logCount(fix.logFormat, changes);
        previousChanges = changes;
    }
}
static void lowerTextureAtomicCalls(LLVMModuleRef module) {
    unsigned n = lowerTextureAtomics(module);
    if (n && logging()) fprintf(stderr, "[inteltex] %u texture atomic call(s) lowered\n", n);
    for (LLVMValueRef f = LLVMGetFirstFunction(module); f; f = LLVMGetNextFunction(f)) {
        const char *name = LLVMGetValueName(f);
        if (!strstr(name, "air.atomic_") || !strstr(name, "_texture_") || !LLVMGetFirstUse(f)) continue;
        char *type = LLVMPrintTypeToString(LLVMTypeOf(f));
        fprintf(stderr, "[inteltex] not lowered: %s %s\n", name, type);  // the compile fails
        LLVMDisposeMessage(type);
    }
    if (n) dumpModule("INTELTEX_DUMP", "lowered", false, module);
}
static bool installHooksOnce() {  // true once texture atomics can be lowered
    pthread_mutex_lock(&installLock);
    installIntoPlugin(false);  // test process: the plugin was dlopened after we were inserted
    installICBEHook();
    bool canLowerTextureAtomics = textFixInstalled && resolveIGIL();
    pthread_mutex_unlock(&installLock);
    return canLowerTextureAtomics;
}

static int hookedRun(void *self, LLVMModuleRef module) {
    bool canLowerTextureAtomics = installHooksOnce();
    if (module) {
        dumpModule("INTELTEX_DUMP_INPUT", "input", true, module);  // compiler services run in parallel: per process
        applyModuleFixes(module);
        dumpModule("INTELTEX_DUMP_REWRITTEN", "rewritten", true, module);
        if (canLowerTextureAtomics) lowerTextureAtomicCalls(module);
    }
    int result = passManagerRun(self, module);
    if (unsigned n = uniformMisses.exchange(0); n && logging())
        fprintf(stderr, "[inteltex] uniformity analysis: %u dependency read(s) of an instruction it had not reached\n", n);
    return result;
}

__attribute__((constructor)) static void installFromConstructor() {
    if (const char *log = getenv("INTELTEX_LOG"); log && log[0] == '/' && freopen(log, "a", stderr)) setvbuf(stderr, nullptr, _IOLBF, 0);
    watchMemoryLimit();
    installIntoPlugin(true);
}

#ifdef INTELTEX_INTERPOSE  // test build for DYLD_INSERT_LIBRARIES
__attribute__((used, section("__DATA,__interpose"))) static struct { void *replacement, *original; } interposers[] = {
    {(void *)hookedRun, (void *)passManagerRun},
};
#endif
