// MSL 3.2's coherent accesses and fences, for the old compiler plugins. Include after the LLVM C API declarations.
//
// MSL 3.2 (MoltenVK and Firefox ask for it) has AIR these plugins' libraries don't: coherent(device) buffers and
// memory_coherence_device textures go through air.<operation>.device_coherent.<type>, and atomic_thread_fence is
// air.atomic.fence(flags, order, scope). The loads and stores become volatile ones, the texture operations the library's plain
// ones, and the fences what emitFence builds; a relaxed fence orders nothing. OCLP 3.0.0's translation makes the texture reads
// plain itself but loses integer reads' sign (air.read_texture_2d.v4i32, which the libraries don't have): they get the unsigned
// one's name, the same for the 32-bit formats these GPUs can read and write in one shader. (s09, s80, n56)
#pragma once
#include <string>
#include <vector>

namespace coherent {
enum { ThreadScopeDevice = 2, MemoryOrderRelaxed = 0 };
enum { IntegerKind = 8, ArrayKind = 11, VectorKind = 13 };  // LLVMTypeKind
using EmitFence = void (*)(LLVMModuleRef module, LLVMBuilderRef builder, LLVMValueRef memoryFlags, LLVMValueRef scope);

static bool hasPrefix(const std::string &name, const char *prefix) { return name.rfind(prefix, 0) == 0; }

static bool isConstant(LLVMValueRef value, unsigned long long expected) {
    return LLVMIsAConstantInt(value) && LLVMConstIntGetZExtValue(value) == expected;
}

static std::vector<LLVMValueRef> callsOf(LLVMValueRef function) {
    std::vector<LLVMValueRef> calls;
    for (LLVMUseRef use = LLVMGetFirstUse(function); use; use = LLVMGetNextUse(use))
        if (LLVMValueRef call = LLVMIsACallInst(LLVMGetUser(use)))
            if (LLVMGetCalledValue(call) == function) calls.push_back(call);
    return calls;
}

static unsigned scalarBytes(LLVMTypeRef type) {
    while (LLVMGetTypeKind(type) == VectorKind || LLVMGetTypeKind(type) == ArrayKind) type = LLVMGetElementType(type);
    if (LLVMGetTypeKind(type) == IntegerKind) return (LLVMGetIntTypeWidth(type) + 7) / 8;
    LLVMContextRef context = LLVMGetTypeContext(type);
    return type == LLVMHalfTypeInContext(context) ? 2 : type == LLVMFloatTypeInContext(context) ? 4 : 1;
}

// The library's name for a texture operation, or "" if `name` is none or is that already.
static std::string plainTextureOperation(const std::string &name) {
    static const std::string marker = ".device_coherent.";
    if (!hasPrefix(name, "air.")) return "";
    std::string plain = name;
    if (size_t at = plain.find(marker); at != std::string::npos) plain.replace(at, marker.size(), ".");
    if (hasPrefix(plain, "air.read_texture_")) {
        size_t lanes = plain.find('.', strlen("air."));
        if (lanes != std::string::npos && (!plain.compare(lanes, 5, ".v4i3") || !plain.compare(lanes, 5, ".v4i1"))) plain.insert(lanes, ".u");
    }
    return plain == name ? "" : plain;
}

static bool renameTo(LLVMModuleRef module, LLVMValueRef function, const std::string &name) {
    LLVMValueRef existing = LLVMGetNamedFunction(module, name.c_str());
    if (existing && LLVMTypeOf(existing) != LLVMTypeOf(function)) return false;
    if (existing) LLVMReplaceAllUsesWith(function, existing);
    else LLVMSetValueName(function, name.c_str());
    return true;
}

// Aligned as its scalars: the call doesn't say, and a packed vector's address is no better.
static void makeVolatile(LLVMValueRef access, LLVMTypeRef accessed) {
    LLVMSetVolatile(access, 1);
    LLVMSetAlignment(access, scalarBytes(accessed));
}

static unsigned lowerAccesses(LLVMModuleRef module, EmitFence emitFence) {
    LLVMBuilderRef builder = LLVMCreateBuilderInContext(LLVMGetModuleContext(module));
    unsigned lowered = 0;
    for (LLVMValueRef function = LLVMGetFirstFunction(module), next; function; function = next) {
        next = LLVMGetNextFunction(function);
        if (!LLVMIsDeclaration(function) || !LLVMGetFirstUse(function)) continue;
        const std::string name = LLVMGetValueName(function);
        const bool isFence = name == "air.atomic.fence", isLoad = hasPrefix(name, "air.load.device_coherent."),
                   isStore = hasPrefix(name, "air.store.device_coherent.");
        const std::vector<LLVMValueRef> calls = callsOf(function);
        if (!isFence && !isLoad && !isStore) {
            const std::string plain = plainTextureOperation(name);
            if (!plain.empty() && renameTo(module, function, plain)) lowered += (unsigned)calls.size();
            continue;
        }
        for (LLVMValueRef call : calls) {
            LLVMPositionBuilderBefore(builder, call);
            LLVMValueRef first = LLVMGetOperand(call, 0);
            if (isFence) {
                if (!isConstant(LLVMGetOperand(call, 1), MemoryOrderRelaxed)) emitFence(module, builder, first, LLVMGetOperand(call, 2));
            } else if (isLoad) {
                LLVMValueRef load = LLVMBuildLoad(builder, first, "");
                makeVolatile(load, LLVMTypeOf(call));
                LLVMReplaceAllUsesWith(call, load);
            } else {
                makeVolatile(LLVMBuildStore(builder, first, LLVMGetOperand(call, 1)), LLVMTypeOf(first));
            }
            LLVMInstructionEraseFromParent(call);
            lowered++;
        }
    }
    LLVMDisposeBuilder(builder);
    return lowered;
}
}  // namespace coherent
