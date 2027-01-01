// AMDTextureAtomics.dylib: fixes for the 12.5 and 12.7.6 AMD shader compilers (AMDShared + libAMDIL902 + ATIRadeonX4000SCLib) that
// OCLP installs for GCN GPUs on macOS 13+. It works in four places:
//   - ILEntryFunc::initialize, before it reads the metadata of a function's inputs: the names of their types (a68);
//   - ILPluginHelper::compileShader, on the LLVM 5 AIR module before libAMDIL902 lowers it: the module fixes
//     (kModuleFixes), and texture atomics, which libAMDIL902 drops: each becomes a texture write whose lod operand
//     carries a tag (0x7A7000xx) naming the operation;
//   - SCCompileShader, on the AMD IL before SC compiles it: tagged stores become uav_<op>_ext_direct atomics, plus the
//     IL fixes;
//   - after SCCompileShader, Southern Islands only: the wait states and L1 bypasses SC leaves out (sihazard.c).
// The LLVM 5 internals it pokes are pinned to libAMDIL902 by UUID and __TEXT hash. FIXES.md section 2 lists the fixes,
// each with the switch that turns it off and its test.
//
// Installed as AMDShared.bundle/Contents/MacOS/AMDTextureAtomics.dylib, a weak dependency of AMDShared. Tests compile
// in-process with it from build/ (Tests/verify.sh, Tests/fuzz/gpu.sh BUILD=1: Tests/tools/localcc.dylib).
//   TEXATOMIC_LOG=1             log each rewrite
//   TEXATOMIC_DUMP_DIR=<dir>    each module (as received and after the fixes) and its IL; from MTLCompilerService
//                               through __XPC_TEXATOMIC_DUMP_DIR, with __XPC_DYLD_LIBRARY_PATH naming a folder with
//                               AMDShared and this library
//   TEXATOMIC_DUMP_MODULE=1, TEXATOMIC_DUMP=1   the module / the IL on stderr
//   TEXATOMIC_LLVM_ARGS="..."   libAMDIL902's own LLVM options (e.g. -print-after-all)
#include "sihazard.h"
#include "../Common/MemoryLimit.h"
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

// ---- hooked functions -------------------------------------------------------------------------------------------
// A static member: (Module&, std::string& il, char*&, uint64&, char*&, uint64&, std::string&).
extern bool initializeEntry(void *entry, void *module, bool flag) asm("__ZN4llvm11ILEntryFunc10initializeEPNS_6ModuleEb");  // reads the metadata of the inputs
extern bool compileShader(void *module, void *il, void *a, void *b, void *c, void *d, void *e)
    asm("__ZN4llvm12amdMtlPlugin14ILPluginHelper13compileShaderERNS_6ModuleERNSt3__112basic_stringIcNS4_11char_traitsIcEENS4_9allocatorIcEEEERPcRySD_SE_SB_");
typedef void (*SCPrintFn)(void *userData, char *unused, char *format, va_list args);
extern int SCCompileShader(void *sc, void *src, void *out);
extern int SCDumpILShader(void *userData, const void *tokens, uint32_t sizeBytes, SCPrintFn print);
extern int ilXltTextToBinary(const char *text, void **binary, unsigned *dwords);
extern int SCGetInstructionSet(int family, int revision, int deviceID);
extern void *operatorNewArray(unsigned long) asm("__Znam");  // AMDShared frees the machine code with delete[]
extern void operatorDeleteArray(void *) asm("__ZdaPv");

static bool logging(void) { return getenv("TEXATOMIC_LOG") != NULL; }
// A fix is on unless its switch is set to 0. No switch may start with AMD_SC_: libSC reads every variable with that
// prefix as one of its own options and throws on one it doesn't know, which crashes SCCompileShader.
static bool disabled(const char *setting) {
    const char *value = getenv(setting);
    return value && !strcmp(value, "0");
}

// ---- pinned LLVM 5 API inside libAMDIL902 -----------------------------------------------------------------------
// OCLP's 12.7.6-GCN-Extended and 12.5 libAMDIL902 (the same code, linked at three addresses), and the same files patched by
// libAMDIL902/make_parser_fix.py, which keeps symbols and data layouts. Identified by the LC_UUID and the SHA-256 of the __TEXT
// segment's bytes after the load commands, independent of the code signature (tools/textpin.py computes the same values).
static const unsigned char kProviderUUIDs[][16] = {
    {0xd1, 0xdd, 0x66, 0xb4, 0x1d, 0xe4, 0x36, 0x39, 0xad, 0x04, 0xa0, 0xfe, 0x2a, 0xc6, 0x8a, 0xae},   // 12.7.6-GCN-Extended
    {0xd5, 0xcf, 0x00, 0x07, 0x89, 0x35, 0x31, 0x93, 0xb3, 0xf1, 0xd0, 0xb3, 0xdd, 0x0d, 0xcc, 0x91},   // 12.5 and 12.5-GCN-25
    {0xd5, 0xce, 0x00, 0x0a, 0x89, 0x35, 0x31, 0x93, 0xb3, 0xf1, 0xd0, 0xb3, 0xdd, 0x0d, 0xcc, 0x91}};  // 12.5-25
static const unsigned char kProviderTextHashes[][32] = {{
    0x50, 0x56, 0x8d, 0x67, 0x34, 0x16, 0xa4, 0xeb, 0x65, 0x13, 0xf5, 0x0d, 0xe0, 0x9c, 0x43, 0x2e,
    0x75, 0x3a, 0x0a, 0x00, 0xd0, 0x3c, 0x23, 0x75, 0x11, 0xf4, 0x28, 0x44, 0xab, 0x8f, 0x84, 0x74}, {
    0xa4, 0x57, 0x50, 0xbd, 0x63, 0x1a, 0xce, 0xad, 0xfc, 0xd0, 0x16, 0x6e, 0x19, 0xbe, 0xb4, 0x04,
    0x6e, 0x98, 0xf6, 0xa3, 0xcf, 0xfd, 0x06, 0x3d, 0xbe, 0xa3, 0x86, 0xab, 0xc3, 0xe3, 0x55, 0xcb}, {
    0xb4, 0xc4, 0x78, 0x40, 0x1b, 0x76, 0xb9, 0x61, 0xfe, 0xb9, 0x47, 0xc9, 0xb6, 0xa3, 0xae, 0x50,
    0x88, 0x11, 0xcb, 0x38, 0xd9, 0x48, 0xcc, 0x7e, 0xde, 0x51, 0x53, 0x9d, 0x88, 0x3c, 0x74, 0xb4}, {
    0x8d, 0x7b, 0x7a, 0xf3, 0x20, 0x12, 0xc6, 0xd6, 0xba, 0xa4, 0xa9, 0xaa, 0x68, 0x87, 0x46, 0x77,
    0x6d, 0x14, 0xc4, 0xac, 0xf7, 0xb2, 0xa5, 0x58, 0xcb, 0xd7, 0xdb, 0xe7, 0x37, 0x76, 0x57, 0x48}, {
    0x44, 0xa0, 0x43, 0x1f, 0x24, 0xc8, 0x38, 0x7f, 0xd4, 0x4d, 0x36, 0x9c, 0x86, 0x6a, 0x39, 0xfa,
    0xd3, 0x30, 0x13, 0x3a, 0x95, 0x19, 0x70, 0x17, 0x7c, 0xfa, 0xfc, 0x9c, 0x04, 0x11, 0x25, 0x6a}, {
    0xb9, 0xf5, 0x01, 0x72, 0x36, 0x65, 0x73, 0xf0, 0xb0, 0x59, 0xe8, 0x5e, 0x1f, 0xe1, 0x7b, 0xc1,
    0x4a, 0x52, 0x80, 0xa2, 0x89, 0xa8, 0x90, 0x4b, 0x00, 0x50, 0xe4, 0x16, 0xcc, 0x67, 0xb0, 0xd3}, {
    0x99, 0xc6, 0x3b, 0x9b, 0xf0, 0x35, 0xf7, 0x47, 0x4c, 0xfb, 0x54, 0x6e, 0x11, 0x85, 0x14, 0x4c,
    0x83, 0x40, 0xa7, 0xe6, 0xde, 0xaf, 0x73, 0xb4, 0x05, 0xcf, 0x72, 0x4b, 0x16, 0xc1, 0xcc, 0x9b}, {
    0x63, 0x4c, 0xdc, 0x72, 0xa5, 0xbe, 0xec, 0x0a, 0xa4, 0xd2, 0x66, 0x9a, 0x86, 0x94, 0x6e, 0x61,
    0x4f, 0x53, 0x2f, 0xe3, 0xac, 0xb3, 0xfc, 0x1a, 0x53, 0x4d, 0xc7, 0x34, 0x19, 0x49, 0xb8, 0x69}, {
    0x0b, 0xf5, 0x3e, 0x9f, 0x7e, 0x5b, 0xd6, 0x66, 0xaa, 0xdc, 0x12, 0xc6, 0x35, 0xbe, 0x83, 0x8e,
    0x9c, 0x04, 0x63, 0xa8, 0xc1, 0x67, 0x12, 0x11, 0x85, 0xe9, 0x75, 0x25, 0x36, 0xd3, 0x90, 0x8e}, {
    0x5c, 0xfc, 0xb3, 0xf7, 0xb7, 0xdf, 0xd5, 0x1b, 0xbd, 0x77, 0xa0, 0x8e, 0x27, 0x3e, 0x48, 0xac,
    0x75, 0x46, 0xe1, 0x02, 0xfe, 0xd4, 0xb4, 0x62, 0x39, 0xa2, 0xe8, 0x6e, 0xfa, 0xfe, 0x34, 0x66}, {
    0xe4, 0x38, 0x93, 0xcb, 0x0b, 0x79, 0xed, 0x81, 0x99, 0xad, 0x29, 0x80, 0x13, 0xb2, 0xe1, 0xcc,
    0xc3, 0x7c, 0xa5, 0x51, 0x03, 0x46, 0x90, 0x06, 0x40, 0x6c, 0xbb, 0xb1, 0xa2, 0x76, 0x9c, 0x49}, {
    0xcb, 0x32, 0x9d, 0x19, 0xd9, 0x19, 0x41, 0xd5, 0x2d, 0xa1, 0x39, 0x08, 0xe8, 0x0f, 0x7a, 0xc3,
    0xb5, 0x15, 0x3b, 0xa1, 0x84, 0xcd, 0xc2, 0xf3, 0x06, 0x5b, 0xe0, 0x37, 0xc9, 0x5a, 0xf6, 0xa7}, {
    0x56, 0xdf, 0x17, 0x9a, 0x64, 0x0a, 0x63, 0x55, 0xd7, 0x6f, 0xd8, 0x90, 0x65, 0xb5, 0x7e, 0x5e,
    0x35, 0x19, 0xa7, 0x1e, 0x11, 0xd3, 0x46, 0x93, 0xf5, 0xdb, 0x32, 0x73, 0x5f, 0xfc, 0x36, 0x2a}, {
    0xc8, 0x54, 0x90, 0xfc, 0xa1, 0x03, 0xe0, 0x52, 0x07, 0xa7, 0xf8, 0xd5, 0xfc, 0x3e, 0x5a, 0x9d,
    0x2a, 0xb3, 0x0d, 0xb9, 0x14, 0x50, 0xe7, 0x07, 0xa0, 0xe2, 0x11, 0x6b, 0x14, 0xbd, 0xa0, 0xa8}};
// 12.7.6-GCN-Extended: stock; patches 1-11; and without patch 4, 5, 6, 7, 8, 9, 10 or 11 (the tests' "without the fix"). 12.5: stock, patches 1-11.
// 12.5-25 and 12.5-GCN-25: stock, patches 2-11 (OCLP's own stub stands in for patch 1).

static bool isProviderUUID(const unsigned char *uuid) {
    for (size_t k = 0; k < sizeof kProviderUUIDs / sizeof kProviderUUIDs[0]; k++)
        if (!memcmp(uuid, kProviderUUIDs[k], sizeof kProviderUUIDs[k])) return true;
    return false;
}

// True if `bytes` is one of the pinned libAMDIL902 builds.
static bool isPinnedProvider(const char *bytes, size_t length) {
    if (length < sizeof(struct mach_header_64)) return false;
    const struct mach_header_64 *header = (const struct mach_header_64 *)bytes;
    if (header->magic != MH_MAGIC_64 || sizeof *header + header->sizeofcmds > length) return false;
    const unsigned char *uuid = NULL;
    uint64_t textEnd = 0;
    const char *p = bytes + sizeof *header;
    for (uint32_t i = 0; i < header->ncmds; i++, p += ((const struct load_command *)p)->cmdsize) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_UUID) uuid = ((const struct uuid_command *)lc)->uuid;
        if (lc->cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)lc)->segname, SEG_TEXT))
            textEnd = ((const struct segment_command_64 *)lc)->fileoff + ((const struct segment_command_64 *)lc)->filesize;
    }
    size_t start = sizeof *header + header->sizeofcmds;
    if (!uuid || !isProviderUUID(uuid) || textEnd <= start || textEnd > length) return false;
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes + start, (CC_LONG)(textEnd - start), hash);
    for (size_t k = 0; k < sizeof kProviderTextHashes / sizeof kProviderTextHashes[0]; k++)
        if (!memcmp(hash, kProviderTextHashes[k], sizeof hash)) return true;
    return false;
}

typedef struct { const char *data; size_t size; } StringRef;
// ArrayRef<T> by value: a 16-byte aggregate, so it goes in two registers only if both are free (otherwise on the stack).
typedef struct { void **data; size_t size; } ArrayRef;
typedef struct { const void *lhs, *rhs; unsigned char lhsKind, rhsKind; } Twine;  // LLVM 5: 8-byte children
enum { kTwineEmpty = 1, kTwineCString = 3 };

static struct {
    bool valid;
    void *(*getFunction)(void *module, const char *name, size_t size);
    void *(*getOrInsertFunction)(void *module, const char *name, size_t size, void *functionType);
    void *(*functionTypeGet)(void *result, void **params, size_t count, bool varArg);
    void *(*constantIntGet)(void *type, uint64_t value, bool isSigned);
    void *(*getInt32Ty)(void *context);
    void *(*getVoidTy)(void *context);
    void *(*getContext)(void *value);
    void *(*getUser)(void *use);
    void (*replaceUsesOfWith)(void *user, void *from, void *to);
    // For atomics whose result is used: a volatile load placeholder that carries the result in the IL.
    void *(*pointerTypeGet)(void *element, unsigned addressSpace);
    void *(*intToPtr)(void *constant, void *type, bool onlyIfReduced);
    void *(*getInt64Ty)(void *context);
    void *(*userNew)(size_t size, unsigned operands);
    void (*loadInst)(void *self, void *type, void *pointer, const void *name, bool isVolatile, void *insertBefore);
    void (*insertAfter)(void *self, void *position);
    void (*replaceAllUsesWith)(void *self, void *with);
    // Creating calls and the helper instructions for atomic load/store/compare-exchange.
    void (*instruction)(void *self, void *type, unsigned opcode, void *operands, unsigned count, void *insertBefore);
    void (*callInit)(void *self, void *functionType, void *callee, ArrayRef args, ArrayRef bundles, const void *name);
    void (*eraseFromParent)(void *self);
    void (*extractElement)(void *self, void *vector, void *index, const void *name, void *insertBefore);
    void (*insertElement)(void *self, void *vector, void *element, void *index, const void *name, void *insertBefore);
    void (*storeInst)(void *self, void *value, void *pointer, void *insertBefore);
    void *(*cmpCreate)(unsigned opcode, unsigned predicate, void *lhs, void *rhs, const void *name, void *insertBefore);
    void *(*splat)(unsigned count, void *element);
    // ushort coordinates (the .i16 variants): zero-extended to the 32-bit forms.
    void *(*castCreate)(unsigned opcode, void *value, void *type, const void *name, void *insertBefore);
    void *(*vectorTypeGet)(void *element, unsigned count);
    void *(*getInt16Ty)(void *context);
    void (*moduleDump)(void *module);  // llvm::Module::dump() (stderr), for TEXATOMIC_DUMP_MODULE
    void (*parseOptions)(int argc, const char *const *argv, const char *overview);  // LLVMParseCommandLineOptions
    // Escaped argument-table pointers (fixEscapedHandleLoads); optional, that fix only.
    bool (*hasByValAttr)(void *argument);
    StringRef (*structName)(void *structType);
    void (*buildLazyArguments)(void *function);
    void (*addFnAttr)(void *function, const char *kind, size_t kindSize, const char *value, size_t valueSize);
    void (*eraseFunction)(void *function);  // optional, ldexpHalfAsFloat only
    void (*addFunctionAttribute)(void *function, unsigned index, int kind);  // quadGroupsOfActiveThreads
    StringRef (*getName)(const void *value);  // groupCallsApart
    void *(*addCallAttribute)(const void *attributes, void *context, unsigned index, StringRef kind, StringRef value);  // same
    void *(*getFloatTy)(void *context);     // ldexpHalfAsFloat and shiftIntegerGatherCoords
    void *(*binaryCreate)(unsigned opcode, void *lhs, void *rhs, const void *name, void *insertBefore);  // shiftIntegerGatherCoords
    void *(*constantFP)(void *type, double value);  // same
    void *(*getInt1Ty)(void *context);  // loadThreadgroupBoolsAsBytes
    void *(*getInt8Ty)(void *context);  // same
    // twoWordSamplerStates
    void *(*getNamedMetadata)(void *module, const Twine *name);
    unsigned (*namedMDNumOperands)(void *namedMD);
    void *(*namedMDGetOperand)(void *namedMD, unsigned i);
    void (*setInitializer)(void *global, void *constant);
    // privateArrayIndexedStores
    void *(*gepCreate)(void *sourceType, void *pointer, ArrayRef indices, const Twine *name, void *insertBefore);
    void (*selectInit)(void *self, void *condition, void *ifTrue, void *ifFalse, const Twine *name, void *insertBefore);
    // cubeIntegerGathers
    void *(*extractValueCreate)(void *aggregate, ArrayRef indices, const Twine *name, void *insertBefore);
    void *(*undefGet)(void *type);  // bitcastLaneExtracts
    // floatAtomicsAsInteger
    void *(*splitBasicBlock)(void *block, void *instructionNode, const Twine *name);
    void (*branchInit)(void *self, void *destination, void *insertBefore);
    void (*condBranchInit)(void *self, void *ifTrue, void *ifFalse, void *condition, void *insertBefore);
    void *(*mdStringGet)(void *context, const char *string, size_t length);  // loop metadata (rolledOuterLoops)
    void *(*mdTupleGet)(void *context, void **operands, size_t count);
    void *(*mdTupleGetDistinct)(void *context, void **operands, size_t count);
    void (*mdReplaceOperandWith)(void *node, unsigned index, void *metadata);
    void (*setMetadataNamed)(void *instruction, const char *kind, size_t length, void *node);
    void (*allocaInit)(void *self, void *type, unsigned addressSpace, const Twine *name, void *insertBefore);
    void **structurizerVtable;  // the pass that turns branches into IL loops (keepLoopExits)
    bool (*structurizeLoops)(void *pass, void *machineFunction);
    void **constantTablesVtable;  // the pass that turns variables filled with constants into tables (tablesInOrder)
    bool (*makeConstantTables)(void *pass, void *module);
    const char *instructionDescriptions;
    void *(*createMachineInstruction)(void *machineFunction, const void *description, void *const *debugLocation, bool noImplicit);
    void *(*insertMachineInstruction)(void *machineBlock, void *before, void *instruction);
} api;
static void hookLoopStructurizer(void);
static void hookConstantTables(void);

static void *resolveIn(const char *bytes, size_t length, const struct symtab_command *table, uint64_t textAddress,
                       void *base, const char *name) {
    const struct nlist_64 *symbols = (const struct nlist_64 *)(bytes + table->symoff);
    for (uint32_t i = 0; i < table->nsyms; i++) {
        const struct nlist_64 *s = &symbols[i];
        if ((s->n_type & N_STAB) || (s->n_type & N_TYPE) != N_SECT || s->n_un.n_strx >= table->strsize) continue;
        if (!strcmp(bytes + table->stroff + s->n_un.n_strx, name)) return (char *)base + (s->n_value - textAddress);
    }
    return NULL;
}

static bool resolveAPI(void) {
    static int state;  // 0 = not tried, 1 = ok, -1 = unavailable
    if (state) return state > 0;
    state = -1;
    Dl_info info;
    if (!dladdr((void *)compileShader, &info) || !info.dli_fname) return false;
    FILE *f = fopen(info.dli_fname, "rb");
    if (!f) return false;
    fseek(f, 0, SEEK_END);
    long length = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *bytes = malloc(length);
    bool read = fread(bytes, 1, length, f) == (size_t)length;
    fclose(f);
    if (!read || !isPinnedProvider(bytes, (size_t)length)) {
        if (logging()) fprintf(stderr, "[texatomic] %s is not the pinned libAMDIL902, disabled\n", info.dli_fname);
        free(bytes);
        return false;
    }
    const struct mach_header_64 *header = (const struct mach_header_64 *)bytes;
    const struct symtab_command *table = NULL;
    uint64_t textAddress = 0;
    const char *p = bytes + sizeof *header;
    for (uint32_t i = 0; i < header->ncmds; i++, p += ((const struct load_command *)p)->cmdsize) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SYMTAB) table = (const struct symtab_command *)lc;
        if (lc->cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)lc)->segname, SEG_TEXT))
            textAddress = ((const struct segment_command_64 *)lc)->vmaddr;
    }
    if (table && textAddress) {
#define RESOLVE(field, symbol) api.field = resolveIn(bytes, length, table, textAddress, info.dli_fbase, symbol)
        RESOLVE(getFunction, "__ZNK4llvm6Module11getFunctionENS_9StringRefE");
        RESOLVE(getOrInsertFunction, "__ZN4llvm6Module19getOrInsertFunctionENS_9StringRefEPNS_12FunctionTypeE");
        RESOLVE(functionTypeGet, "__ZN4llvm12FunctionType3getEPNS_4TypeENS_8ArrayRefIS2_EEb");
        RESOLVE(constantIntGet, "__ZN4llvm11ConstantInt3getEPNS_4TypeEyb");
        RESOLVE(getInt32Ty, "__ZN4llvm4Type10getInt32TyERNS_11LLVMContextE");
        RESOLVE(getVoidTy, "__ZN4llvm4Type9getVoidTyERNS_11LLVMContextE");
        RESOLVE(getContext, "__ZNK4llvm5Value10getContextEv");
        RESOLVE(getUser, "__ZNK4llvm3Use7getUserEv");
        RESOLVE(replaceUsesOfWith, "__ZN4llvm4User17replaceUsesOfWithEPNS_5ValueES2_");
        RESOLVE(pointerTypeGet, "__ZN4llvm11PointerType3getEPNS_4TypeEj");
        RESOLVE(intToPtr, "__ZN4llvm12ConstantExpr11getIntToPtrEPNS_8ConstantEPNS_4TypeEb");
        RESOLVE(getInt64Ty, "__ZN4llvm4Type10getInt64TyERNS_11LLVMContextE");
        RESOLVE(userNew, "__ZN4llvm4UsernwEmj");
        RESOLVE(loadInst, "__ZN4llvm8LoadInstC1EPNS_4TypeEPNS_5ValueERKNS_5TwineEbPNS_11InstructionE");
        RESOLVE(insertAfter, "__ZN4llvm11Instruction11insertAfterEPS0_");
        RESOLVE(replaceAllUsesWith, "__ZN4llvm5Value18replaceAllUsesWithEPS0_");
        RESOLVE(instruction, "__ZN4llvm11InstructionC2EPNS_4TypeEjPNS_3UseEjPS0_");
        RESOLVE(callInit, "__ZN4llvm8CallInst4initEPNS_12FunctionTypeEPNS_5ValueENS_8ArrayRefIS4_EENS5_INS_17OperandBundleDefTIS4_EEEERKNS_5TwineE");
        RESOLVE(eraseFromParent, "__ZN4llvm11Instruction15eraseFromParentEv");
        RESOLVE(extractElement, "__ZN4llvm18ExtractElementInstC1EPNS_5ValueES2_RKNS_5TwineEPNS_11InstructionE");
        RESOLVE(insertElement, "__ZN4llvm17InsertElementInstC1EPNS_5ValueES2_S2_RKNS_5TwineEPNS_11InstructionE");
        RESOLVE(storeInst, "__ZN4llvm9StoreInstC1EPNS_5ValueES2_PNS_11InstructionE");
        RESOLVE(cmpCreate, "__ZN4llvm7CmpInst6CreateENS_11Instruction8OtherOpsENS0_9PredicateEPNS_5ValueES5_RKNS_5TwineEPS1_");
        RESOLVE(splat, "__ZN4llvm14ConstantVector8getSplatEjPNS_8ConstantE");
        RESOLVE(castCreate, "__ZN4llvm8CastInst6CreateENS_11Instruction7CastOpsEPNS_5ValueEPNS_4TypeERKNS_5TwineEPS1_");
        RESOLVE(vectorTypeGet, "__ZN4llvm10VectorType3getEPNS_4TypeEj");
        RESOLVE(getInt16Ty, "__ZN4llvm4Type10getInt16TyERNS_11LLVMContextE");
        RESOLVE(moduleDump, "__ZNK4llvm6Module4dumpEv");
        RESOLVE(parseOptions, "_LLVMParseCommandLineOptions");
        RESOLVE(hasByValAttr, "__ZNK4llvm8Argument12hasByValAttrEv");
        RESOLVE(structName, "__ZNK4llvm10StructType7getNameEv");
        RESOLVE(buildLazyArguments, "__ZNK4llvm8Function18BuildLazyArgumentsEv");
        RESOLVE(addFnAttr, "__ZN4llvm8Function9addFnAttrENS_9StringRefES1_");
        RESOLVE(addFunctionAttribute, "__ZN4llvm8Function12addAttributeEjNS_9Attribute8AttrKindE");
        RESOLVE(getName, "__ZNK4llvm5Value7getNameEv");
        RESOLVE(addCallAttribute, "__ZNK4llvm13AttributeList12addAttributeERNS_11LLVMContextEjNS_9StringRefES3_");
        RESOLVE(eraseFunction, "__ZN4llvm8Function15eraseFromParentEv");
        RESOLVE(getFloatTy, "__ZN4llvm4Type10getFloatTyERNS_11LLVMContextE");
        RESOLVE(getInt1Ty, "__ZN4llvm4Type9getInt1TyERNS_11LLVMContextE");
        RESOLVE(getInt8Ty, "__ZN4llvm4Type9getInt8TyERNS_11LLVMContextE");
        RESOLVE(binaryCreate, "__ZN4llvm14BinaryOperator6CreateENS_11Instruction9BinaryOpsEPNS_5ValueES4_RKNS_5TwineEPS1_");
        RESOLVE(constantFP, "__ZN4llvm10ConstantFP3getEPNS_4TypeEd");
        RESOLVE(getNamedMetadata, "__ZNK4llvm6Module16getNamedMetadataERKNS_5TwineE");
        RESOLVE(namedMDNumOperands, "__ZNK4llvm11NamedMDNode14getNumOperandsEv");
        RESOLVE(namedMDGetOperand, "__ZNK4llvm11NamedMDNode10getOperandEj");
        RESOLVE(setInitializer, "__ZN4llvm14GlobalVariable14setInitializerEPNS_8ConstantE");
        RESOLVE(gepCreate, "__ZN4llvm17GetElementPtrInst6CreateEPNS_4TypeEPNS_5ValueENS_8ArrayRefIS4_EERKNS_5TwineEPNS_11InstructionE");
        RESOLVE(selectInit, "__ZN4llvm10SelectInstC2EPNS_5ValueES2_S2_RKNS_5TwineEPNS_11InstructionE");
        RESOLVE(undefGet, "__ZN4llvm10UndefValue3getEPNS_4TypeE");
        RESOLVE(splitBasicBlock, "__ZN4llvm10BasicBlock15splitBasicBlockENS_14ilist_iteratorINS_12ilist_detail12node_optionsINS_11InstructionELb0ELb0EvEELb0ELb0EEERKNS_5TwineE");
        RESOLVE(branchInit, "__ZN4llvm10BranchInstC2EPNS_10BasicBlockEPNS_11InstructionE");
        RESOLVE(condBranchInit, "__ZN4llvm10BranchInstC2EPNS_10BasicBlockES2_PNS_5ValueEPNS_11InstructionE");
        RESOLVE(mdStringGet, "__ZN4llvm8MDString3getERNS_11LLVMContextENS_9StringRefE");
        RESOLVE(mdTupleGet, "__ZN4llvm7MDTuple3getERNS_11LLVMContextENS_8ArrayRefIPNS_8MetadataEEE");
        RESOLVE(mdTupleGetDistinct, "__ZN4llvm7MDTuple11getDistinctERNS_11LLVMContextENS_8ArrayRefIPNS_8MetadataEEE");
        RESOLVE(mdReplaceOperandWith, "__ZN4llvm6MDNode18replaceOperandWithEjPNS_8MetadataE");
        RESOLVE(setMetadataNamed, "__ZN4llvm11Instruction11setMetadataENS_9StringRefEPNS_6MDNodeE");
        RESOLVE(allocaInit, "__ZN4llvm10AllocaInstC2EPNS_4TypeEjRKNS_5TwineEPNS_11InstructionE");
        RESOLVE(extractValueCreate, "__ZN4llvm16ExtractValueInst6CreateEPNS_5ValueENS_8ArrayRefIjEERKNS_5TwineEPNS_11InstructionE");
        RESOLVE(structurizerVtable, "__ZTVN4llvm12ILCFGPerformE");
        RESOLVE(structurizeLoops, "__ZN4llvm12ILCFGPerform20runOnMachineFunctionERNS_15MachineFunctionE");
        RESOLVE(constantTablesVtable, "__ZTVN12_GLOBAL__N_111ILStorePoolE");
        RESOLVE(makeConstantTables, "__ZN12_GLOBAL__N_111ILStorePool11runOnModuleERN4llvm6ModuleE");
        RESOLVE(instructionDescriptions, "__ZN4llvm7ILInstsE");
        RESOLVE(createMachineInstruction, "__ZN4llvm15MachineFunction18CreateMachineInstrERKNS_11MCInstrDescERKNS_8DebugLocEb");
        RESOLVE(insertMachineInstruction, "__ZN4llvm17MachineBasicBlock6insertENS_14ilist_iteratorINS_12ilist_detail12node_optionsINS_12MachineInstrELb1ELb1EvEELb0ELb0EEEPS4_");
#undef RESOLVE
        api.valid = api.getFunction && api.getOrInsertFunction && api.functionTypeGet && api.constantIntGet &&
                    api.getInt32Ty && api.getVoidTy && api.getContext && api.getUser && api.replaceUsesOfWith &&
                    api.pointerTypeGet && api.intToPtr && api.getInt64Ty && api.userNew && api.loadInst &&
                    api.insertAfter && api.replaceAllUsesWith && api.instruction && api.callInit && api.eraseFromParent &&
                    api.extractElement && api.insertElement && api.storeInst && api.cmpCreate && api.splat &&
                    api.castCreate && api.vectorTypeGet && api.getInt16Ty;
    }
    free(bytes);
    if (api.valid) hookLoopStructurizer(), hookConstantTables();
    state = api.valid ? 1 : -1;
    return api.valid;
}

// LLVM 5 Value: Type *VTy @0, Use *UseList @8, u8 SubclassID @16, u32 NumUserOperands:28 | flags @20.
// Use: Value *Val @0, Use *Next @8, Prev @16 (24 bytes). Fixed operands are co-allocated in front of the User.
// Instruction is 56 bytes; CallInst adds AttributeList Attrs @56 and FunctionType *FTy @64.
// FunctionType: ContainedTys @16, [0] = return type. GlobalValue::ValueType @24.
enum { kUseSize = 24, kOpcodeFSub = 14, kOpcodeFDiv = 19, kOpcodeZExt = 37, kOpcodeUIToFP = 41, kOpcodeFPTrunc = 43, kOpcodeFPExt = 44, kOpcodeCall = 54, kOpcodeICmp = 51, kPredicateEQ = 32, kPredicateNE = 33 };
static void *typeOf(void *value) { return *(void **)value; }
enum { kValueUseList = 8, kUseNext = 8, kUsePrev = 16 };
static void *firstUse(void *value) { return *(void **)((char *)value + kValueUseList); }
static void *nextUse(void *use) { return *(void **)((char *)use + kUseNext); }
static unsigned char subclassID(void *value) { return *(unsigned char *)((char *)value + 16); }
static uint32_t operandBits(void *user) { return *(uint32_t *)((char *)user + 20); }
static unsigned numOperands(void *user) { return operandBits(user) & 0x0FFFFFFF; }
static bool hungOffUses(void *user) { return operandBits(user) & (1u << 30); }
static void *operand(void *user, unsigned i) { return *(void **)((char *)user - (numOperands(user) - i) * kUseSize); }
static void *returnType(void *functionType) { return (*(void ***)((char *)functionType + 16))[0]; }
static void *firstParameterType(void *functionType) { return (*(void ***)((char *)functionType + 16))[1]; }
static void *globalValueType(void *global) { return *(void **)((char *)global + 24); }
static uint16_t subclassData(void *value) { return *(uint16_t *)((char *)value + 0x12); }
static bool hasLazyArguments(void *function) { return *(unsigned char *)((char *)function + 0x12) & 1; }  // SubclassData bit 0
// byte 17: HasValueHandle:1, SubclassOptionalData:7, whose bit 0 is NoUnsignedWrap
static bool hasNoUnsignedWrap(void *value) { return (*(unsigned char *)((char *)value + 17) >> 1) & 1; }
static const Twine kNoName = {NULL, NULL, kTwineEmpty, kTwineEmpty};

// ---- step 1: AIR -------------------------------------------------------------------------------------------------
// Operation codes carried in the tag; 9 = compare-exchange (value.x = desired, value.y = expected).
enum { kOpAdd = 1, kOpSub, kOpMin, kOpMax, kOpAnd, kOpOr, kOpXor, kOpExchange, kOpCompareExchange };
static const struct { const char *air; unsigned code; } kOps[] = {
    {"fetch_add", kOpAdd}, {"fetch_sub", kOpSub}, {"fetch_min", kOpMin}, {"fetch_max", kOpMax},
    {"fetch_and", kOpAnd}, {"fetch_or", kOpOr},   {"fetch_xor", kOpXor}, {"exchange", kOpExchange},
};
static const char *const kDims[] = {"1d", "1d_array", "2d", "2d_array", "3d", "buffer_1d"};
// Texture buffers have no lod operand (write: texture, coord, value, access); their tag goes in value.w instead,
// which R32 formats ignore.
static bool isBuffer(const char *dim) { return !strncmp(dim, "buffer", 6); }
// Tag (the write's lod operand): 0x7A70 | id (bits 8-15, 0 = result unused) | op (bits 0-6) | signed (bit 7).
// An atomic whose result is used gets id >= 1 and a volatile load from 0x7A710000_000000<id> placed right after it,
// which takes over the result's uses; the IL pass turns the load into a copy of the atomic's return register.
enum { kTagBase = 0x7A700000, kTagSigned = 0x80, kMaxResults = 255 };
static const uint64_t kResultAddressBase = 0x7A71000000000000ULL;

typedef struct {
    void *module, *context, *i32, *zero;
    void *narrow[3], *wide[3];  // i16, <2 x i16>, <3 x i16> and their 32-bit forms
    unsigned char functionID;  // SubclassID of a Function
    unsigned results, lowered;
} Lowering;

static void *calls(void *function, void **out, unsigned max) {
    unsigned n = 0;
    for (void *use = firstUse(function); use && n < max; use = nextUse(use)) out[n++] = api.getUser(use);
    if (n < max) out[n] = NULL;
    return out;
}

// A well-formed call of `function`: callee last, fixed (co-allocated) operands, the expected operand count.
static bool isCall(void *call, void *function, unsigned operands) {
    return !hungOffUses(call) && numOperands(call) == operands && operand(call, operands - 1) == function;
}

static void *tagFor(Lowering *L, unsigned op, bool isSigned, unsigned id) {
    return api.constantIntGet(L->i32, kTagBase | (id << 8) | op | (isSigned ? kTagSigned : 0), false);
}

// air.write_texture_<dim>.<sign>.v4i32 with the given parameter types, or NULL if a different declaration exists.
static void *writeFunction(Lowering *L, const char *dim, char sign, void **params, unsigned count, void **typeOut) {
    char name[96];
    snprintf(name, sizeof name, "air.write_texture_%s.%c.v4i32", dim, sign);
    void *type = api.functionTypeGet(api.getVoidTy(L->context), params, count, false);
    void *write = api.getOrInsertFunction(L->module, name, strlen(name), type);
    if (!write || subclassID(write) != L->functionID) return NULL;  // a bitcast: existing declaration of another type
    if (typeOut) *typeOut = type;
    return write;
}

static void *createCall(void *function, void *functionType, void **args, unsigned count, void *insertBefore) {
    unsigned operands = count + 1;
    char *call = api.userNew(128, operands);  // sizeof(CallInst) is 72 in LLVM 5
    api.instruction(call, returnType(functionType), kOpcodeCall, call - operands * kUseSize, operands, insertBefore);
    memset(call + 56, 0, 128 - 56);  // CallInst::Attrs (empty AttributeList) and FTy before init
    api.callInit(call, functionType, function, (ArrayRef){args, count}, (ArrayRef){NULL, 0}, &kNoName);
    return call;
}

// A ushort coordinate or layer as the 32-bit value the texture write takes.
static void *widen(Lowering *L, void *value, void *before) {
    for (int k = 0; k < 3; k++)
        if (typeOf(value) == L->narrow[k]) return api.castCreate(kOpcodeZExt, value, L->wide[k], &kNoName, before);
    return value;
}

// Tagged write (texture, coords, [array,] value, tag, scope) in front of `before`.
static bool createTaggedWrite(Lowering *L, const char *dim, char sign, void **head, unsigned headCount, void *value,
                              void *tag, void *scope, void *before) {
    void *args[8], *params[8], *type;
    unsigned n = 0;
    for (unsigned k = 0; k < headCount; k++) args[n++] = k ? widen(L, head[k], before) : head[k];
    if (isBuffer(dim)) {
        if (tag != L->zero) {
            void *tagged = api.userNew(96, 3);
            api.insertElement(tagged, value, tag, api.constantIntGet(L->i32, 3, false), &kNoName, before);
            value = tagged;
        }
        args[n++] = value;
        args[n++] = scope;
    } else {
        args[n++] = value;
        args[n++] = tag;
        args[n++] = scope;
    }
    for (unsigned k = 0; k < n; k++) params[k] = typeOf(args[k]);
    void *write = writeFunction(L, dim, sign, params, n, &type);
    if (!write) return false;
    createCall(write, type, args, n, before);
    return true;
}

// Volatile load from the result address of `id`; inserted after `after`.
static void *createResultLoad(Lowering *L, void *vectorType, unsigned id, void *after) {
    void *pointerType = api.pointerTypeGet(vectorType, 1);
    void *address = api.intToPtr(api.constantIntGet(api.getInt64Ty(L->context), kResultAddressBase | id, false), pointerType, false);
    void *load = api.userNew(96, 1);  // sizeof(LoadInst) is 56 in LLVM 5; extra room is harmless
    api.loadInst(load, vectorType, address, &kNoName, true, NULL);
    api.insertAfter(load, after);
    return load;
}

// fetch_<op> / exchange: retarget the call itself to a tagged texture write (same operands, void).
// Operands: texture, coords, [array,] value, memory order, scope, callee.
static void lowerFetchViaNewWrite(Lowering *L, void *atomic, unsigned op, const char *dim, char sign);
static bool lowerFetchCall(Lowering *L, void *call, unsigned op, const char *dim, char sign, bool isArray);

static void lowerFetch(Lowering *L, void *atomic, unsigned op, const char *dim, char sign, bool isArray, bool narrow) {
    if (isBuffer(dim)) { lowerFetchViaNewWrite(L, atomic, op, dim, sign); return; }
    void *list[256];
    calls(atomic, list, 256);
    if (narrow) {  // ushort coordinates: a new write with widened ones
        for (unsigned i = 0; i < 256 && list[i]; i++)
            if (isCall(list[i], atomic, isArray ? 7 : 6)) lowerFetchCall(L, list[i], op, dim, sign, isArray);
        return;
    }
    void *atomicType = globalValueType(atomic);
    for (unsigned i = 0; i < 256 && list[i]; i++) {
        void *call = list[i];
        unsigned n = isArray ? 7 : 6;
        if (!isCall(call, atomic, n) || operand(call, n - 3) != L->zero) continue;
        bool clash = false;  // the order operand is found by value; no other operand may be the same constant
        for (unsigned k = 0; k < n - 3; k++) clash |= operand(call, k) == L->zero;
        if (clash) { lowerFetchCall(L, call, op, dim, sign, isArray); continue; }
        if (firstUse(call) && L->results == kMaxResults) continue;
        void *params[8];
        for (unsigned k = 0; k < n - 1; k++) params[k] = typeOf(operand(call, k));
        void *writeType;
        void *write = writeFunction(L, dim, sign, params, n - 1, &writeType);
        // The call keeps the atomic's <4 x i32> type and FunctionType; a texture write must be void or instruction
        // selection fails. Retype it: Value::VTy and CallInst::FTy (located by value).
        void **fty = NULL;
        for (int k = 7; k < 10 && !fty; k++)
            if (((void **)call)[k] == atomicType) fty = &((void **)call)[k];
        if (!write || !fty) continue;
        unsigned id = 0;
        if (firstUse(call)) {
            id = ++L->results;
            api.replaceAllUsesWith(call, createResultLoad(L, typeOf(call), id, call));
        }
        api.replaceUsesOfWith(call, L->zero, tagFor(L, op, sign == 's', id));
        api.replaceUsesOfWith(call, atomic, write);
        *fty = writeType;
        *(void **)call = api.getVoidTy(L->context);
        L->lowered++;
    }
}

// fetch_<op>/exchange(texture, coord, [array,] value, order, scope): a new tagged write in front (texture buffers:
// value.w = tag; other dimensions: the tag as the write's lod).
static bool lowerFetchCall(Lowering *L, void *call, unsigned op, const char *dim, char sign, bool isArray) {
    if (L->results == kMaxResults) return false;
    unsigned v = isArray ? 3 : 2, id = firstUse(call) ? L->results + 1 : 0;
    void *head[3] = {operand(call, 0), operand(call, 1), isArray ? operand(call, 2) : NULL};
    if (!createTaggedWrite(L, dim, sign, head, isArray ? 3 : 2, operand(call, v), tagFor(L, op, sign == 's', id), operand(call, v + 2), call))
        return false;
    if (id) {
        L->results = id;
        api.replaceAllUsesWith(call, createResultLoad(L, typeOf(call), id, call));
    }
    api.eraseFromParent(call);
    L->lowered++;
    return true;
}

static void lowerFetchViaNewWrite(Lowering *L, void *atomic, unsigned op, const char *dim, char sign) {
    void *list[256];
    calls(atomic, list, 256);
    for (unsigned i = 0; i < 256 && list[i]; i++)
        if (isCall(list[i], atomic, 6)) lowerFetchCall(L, list[i], op, dim, sign, false);
}

// atomic_store(texture, value, coords, [array,] order, scope): a plain texture write; a 32-bit texel store is atomic.
static void lowerStore(Lowering *L, void *atomic, const char *dim, char sign, bool isArray) {
    void *list[256];
    calls(atomic, list, 256);
    for (unsigned i = 0; i < 256 && list[i]; i++) {
        void *call = list[i];
        unsigned n = isArray ? 7 : 6;
        if (!isCall(call, atomic, n)) continue;
        void *head[3] = {operand(call, 0), operand(call, 2), isArray ? operand(call, 3) : NULL};
        if (!createTaggedWrite(L, dim, sign, head, isArray ? 3 : 2, operand(call, 1), L->zero, operand(call, n - 2), call))
            continue;
        api.eraseFromParent(call);
        L->lowered++;
    }
}

// atomic_load(texture, coords, [array,] order, scope) -> <4 x i32>: an atomic or with 0 that returns the old value.
static void lowerLoad(Lowering *L, void *atomic, const char *dim, char sign, bool isArray) {
    void *list[256];
    calls(atomic, list, 256);
    for (unsigned i = 0; i < 256 && list[i]; i++) {
        void *call = list[i];
        unsigned n = isArray ? 6 : 5;
        if (!isCall(call, atomic, n)) continue;
        if (!firstUse(call)) { api.eraseFromParent(call); L->lowered++; continue; }
        if (L->results == kMaxResults) continue;
        unsigned id = L->results + 1;
        void *head[3] = {operand(call, 0), operand(call, 1), isArray ? operand(call, 2) : NULL};
        void *zeros = api.splat(4, L->zero);
        if (!createTaggedWrite(L, dim, sign, head, isArray ? 3 : 2, zeros, tagFor(L, kOpOr, false, id), operand(call, n - 2), call))
            continue;
        L->results = id;
        api.replaceAllUsesWith(call, createResultLoad(L, typeOf(call), id, call));
        api.eraseFromParent(call);
        L->lowered++;
    }
}

// atomic_compare_exchange_weak(texture, coords, [array,] <4 x i32>* expected, desired, success, failure, scope) -> i1.
// The tagged write carries <desired.x, expected.x, ..>; the old value comes back through a result load, then
// success = old.x == expected.x and *expected = old (unchanged on success, the current value on failure).
static void lowerCompareExchange(Lowering *L, void *atomic, const char *dim, char sign, bool isArray) {
    void *list[256];
    calls(atomic, list, 256);
    for (unsigned i = 0; i < 256 && list[i]; i++) {
        void *call = list[i];
        unsigned n = isArray ? 9 : 8, e = isArray ? 3 : 2;
        if (!isCall(call, atomic, n) || L->results == kMaxResults) continue;
        void *expectedPointer = operand(call, e), *desired = operand(call, e + 1);
        void *vectorType = typeOf(desired);
        void *expected = api.userNew(96, 1);
        api.loadInst(expected, vectorType, expectedPointer, &kNoName, false, call);
        void *expectedX = api.userNew(96, 2);
        api.extractElement(expectedX, expected, L->zero, &kNoName, call);
        void *packed = api.userNew(96, 3);
        api.insertElement(packed, desired, expectedX, api.constantIntGet(L->i32, 1, false), &kNoName, call);
        unsigned id = L->results + 1;
        void *head[3] = {operand(call, 0), operand(call, 1), isArray ? operand(call, 2) : NULL};
        if (!createTaggedWrite(L, dim, sign, head, isArray ? 3 : 2, packed, tagFor(L, kOpCompareExchange, false, id),
                               operand(call, n - 2), call))
            continue;  // leaves dead helper instructions, removed by the backend's own cleanup
        L->results = id;
        void *old = createResultLoad(L, vectorType, id, call);
        void *oldX = api.userNew(96, 2);
        api.extractElement(oldX, old, L->zero, &kNoName, NULL);
        api.insertAfter(oldX, old);
        void *success = api.cmpCreate(kOpcodeICmp, kPredicateEQ, oldX, expectedX, &kNoName, NULL);
        api.insertAfter(success, oldX);
        void *store = api.userNew(96, 2);
        api.storeInst(store, old, expectedPointer, NULL);
        api.insertAfter(store, success);
        api.replaceAllUsesWith(call, success);
        api.eraseFromParent(call);
        L->lowered++;
    }
}

static unsigned lowerTextureAtomics(void *module) {
    Lowering L = {.module = module};
    for (size_t d = 0; d < sizeof kDims / sizeof kDims[0]; d++)
    for (int s = 0; s < 4; s++) {
        const char *dim = kDims[d];
        char sign = s & 1 ? 's' : 'u', name[128];
        bool isArray = strstr(dim, "_array") != NULL, narrow = s >= 2;  // narrow: ushort coordinates (.i16)
        for (int kind = 0; kind < (int)(sizeof kOps / sizeof kOps[0]) + 3; kind++) {
            const char *air = kind < (int)(sizeof kOps / sizeof kOps[0]) ? kOps[kind].air
                            : (const char *[]){"store", "load", "compare_exchange_weak"}[kind - sizeof kOps / sizeof kOps[0]];
            snprintf(name, sizeof name, "air.atomic_%s_explicit_texture_%s%s.%c.v4i32", air, dim, narrow ? ".i16" : "", sign);
            void *atomic = api.getFunction(module, name, strlen(name));
            if (!atomic || !firstUse(atomic)) continue;
            if (!L.context) {
                L.context = api.getContext(atomic);
                L.i32 = api.getInt32Ty(L.context);
                L.zero = api.constantIntGet(L.i32, 0, false);
                L.functionID = subclassID(atomic);
                L.narrow[0] = api.getInt16Ty(L.context);
                L.wide[0] = L.i32;
                for (int k = 1; k < 3; k++) {
                    L.narrow[k] = api.vectorTypeGet(L.narrow[0], k + 1);
                    L.wide[k] = api.vectorTypeGet(L.i32, k + 1);
                }
            }
            unsigned before = L.lowered;
            if (kind < (int)(sizeof kOps / sizeof kOps[0])) lowerFetch(&L, atomic, kOps[kind].code, dim, sign, isArray, narrow);
            else if (!strcmp(air, "store")) lowerStore(&L, atomic, dim, sign, isArray);
            else if (!strcmp(air, "load")) lowerLoad(&L, atomic, dim, sign, isArray);
            else lowerCompareExchange(&L, atomic, dim, sign, isArray);
            if (logging()) fprintf(stderr, "[texatomic] %s: %u call(s) lowered%s\n", name, L.lowered - before,
                                   firstUse(atomic) ? ", some left (unsupported shape)" : "");
        }
    }
    return L.lowered;
}

// ---- step 1b: AIR, texture/sampler loads through escaped pointers --------------------------------------------------
// libAMDIL902 lowers a texture / sampler handle load from a GEP of a byval handle array argument to an argument-table
// load, but a load through any other pointer to a scratch load: ANGLE's sampler arrays indexed in loops read garbage,
// sampled 0 or hung the GPU (a05). Each handle load whose pointer doesn't lead back to an argument or alloca gets
// `v = select(p == &a[k], load &a[k], v)` for each element k of each byval handle array of that type; the original
// load stays as the fallback for private pointers.
// LLVM 5 list layouts in the pinned library (Function::args, BasicBlock::insertInto, Function::eraseFromParent):
// Module::FunctionList sentinel @0x18; Function: Parent @0x28, list node @0x38, BasicBlocks sentinel @0x48,
// Arguments @0x58, NumArgs @0x60 (Argument = 40 bytes; lazily built while SubclassData bit 0 @0x12 is set);
// BasicBlock: node @0x18, InstList sentinel @0x28, Parent @0x38; Instruction: node @0x18, Parent @0x28.
// ilist nodes: Prev @0, Next @8. GetElementPtrInst: SourceElementType @0x38, ResultElementType @0x40.
enum { kModuleFunctions = 0x18, kFunctionValueType = 0x18, kFunctionParent = 0x28, kFunctionNode = 0x38, kFunctionBlocks = 0x48,
       kFunctionArgs = 0x58, kFunctionNumArgs = 0x60, kArgumentSize = 40, kBlockNode = 0x18, kBlockInstructions = 0x28,
       kBlockParent = 0x38, kInstructionNode = 0x18, kInstructionParent = 0x28 };
enum { kTypeStruct = 13, kTypeArray = 14, kTypePointer = 15, kTypeVector = 16 };  // Type::TypeID @8
enum { kValueArgument = 0, kValueFunction = 5, kValueGlobalVariable = 8, kValueInstruction = 24 };  // SubclassID; an instruction's is kValueInstruction + opcode
enum { kOpcodeAlloca = 29, kOpcodeLoad = 30, kOpcodeStore = 31, kOpcodeGEP = 32, kOpcodeIntToPtr = 46, kOpcodeBitCast = 47, kOpcodePHI = 53, kOpcodeSelect = 55 };
enum { kMaxHandleVariables = 32, kMaxPointerSteps = 8, kMaxHandleArrays = 8, kMaxHandleElements = 32, kMaxHandleLoads = 256, kMaxUsers = 64, kMaxOrigins = 32 };

static void *nextNode(void *node) { return *(void **)((char *)node + 8); }
static void *prevNode(void *node) { return *(void **)node; }  // ilist_node_base: Prev @0, Next @8
static unsigned typeID(void *type) { return *(unsigned char *)((char *)type + 8); }
static void *elementType(void *type) { return (*(void ***)((char *)type + 16))[0]; }  // pointee / array element
static unsigned numContainedTypes(void *type) { return *(unsigned *)((char *)type + 12); }  // Type::NumContainedTys
static uint64_t arrayLength(void *type) { return *(uint64_t *)((char *)type + 32); }
static uint32_t typeSubclassData(void *type) { return *(uint32_t *)((char *)type + 8) >> 8; }  // the bits above TypeID
static bool isInstruction(void *value, unsigned opcode) { return subclassID(value) == kValueInstruction + opcode; }
static bool isVolatileLoad(void *load) { return subclassData(load) & 1; }

// Texture or sampler handle: a pointer to %struct._texture_*, %struct._depth_* or %struct._sampler_t.
static bool isHandleType(void *type) {
    if (typeID(type) != kTypePointer || typeID(elementType(type)) != kTypeStruct) return false;
    StringRef name = api.structName(elementType(type));
    return name.data && ((name.size > 15 && !strncmp(name.data, "struct._texture", 15)) ||
                         (name.size > 13 && !strncmp(name.data, "struct._depth", 13)) ||
                         (name.size >= 15 && !strncmp(name.data, "struct._sampler", 15)));
}

// Plain store of `value` into the operand slot `i` of a newly created user (the slot's Val is still null):
// Use::set + Value::addUse (Prev carries 2 tag bits).
static void setNewOperand(void *user, unsigned i, void *value) {
    char *use = (char *)user - (numOperands(user) - i) * kUseSize;
    void **list = (void **)((char *)value + kValueUseList);
    *(void **)use = value;
    void *next = *list;
    *(void **)(use + kUseNext) = next;
    if (next) {
        uintptr_t *prev = (uintptr_t *)((char *)next + kUsePrev);
        *prev = (uintptr_t)(use + kUseNext) | (*prev & 3);
    }
    uintptr_t *prev = (uintptr_t *)(use + kUsePrev);
    *prev = (uintptr_t)list | (*prev & 3);
    *list = use;
}

static void setGEPElementTypes(char *gep, void *sourceElementType, void *resultElementType) {
    *(void **)(gep + 0x38) = sourceElementType;
    *(void **)(gep + 0x40) = resultElementType;
}

static void *createInstruction(void *type, unsigned opcode, void **operands, unsigned count, size_t size) {
    char *inst = api.userNew(size, count);
    api.instruction(inst, type, opcode, inst - count * kUseSize, count, NULL);
    for (unsigned i = 0; i < count; i++) setNewOperand(inst, i, operands[i]);
    return inst;
}

// The base a pointer is computed from: through GEPs and bitcasts, and through selects whose arms agree.
// Returns true if every path ends at an argument, an alloca or a constant/global (the backend knows where those point).
static bool knownBase(void *pointer, int depth) {
    for (int steps = 0; steps < 64; steps++) {
        unsigned char id = subclassID(pointer);
        if (id < kValueInstruction) return true;  // Argument, global, constant
        if (isInstruction(pointer, kOpcodeAlloca)) return true;
        if (isInstruction(pointer, kOpcodeGEP) || isInstruction(pointer, kOpcodeBitCast)) {
            if (hungOffUses(pointer) || numOperands(pointer) < 1) return false;
            pointer = operand(pointer, 0);
            continue;
        }
        if (isInstruction(pointer, kOpcodeSelect) && depth < 4 && !hungOffUses(pointer) && numOperands(pointer) == 3)
            return knownBase(operand(pointer, 1), depth + 1) && knownBase(operand(pointer, 2), depth + 1);
        return false;  // a pointer loaded from memory, a phi, a call result, ...
    }
    return false;
}

typedef struct { void *argument, *arrayType, *handleType; unsigned length; } HandleArray;

// Where a shader picks between an array's element and a texture that is an argument of its own (`c ? t[i] : u`), the front end puts u into a variable and
// picks between the addresses. libAMDIL902 can't load it from there: what was written to u got lost (i146).
typedef struct { void *address, *argument; } HandleVariable;
static bool isStoredThrough(void *pointer, int steps) {
    for (void *use = firstUse(pointer); use; use = nextUse(use)) {
        void *user = api.getUser(use);
        if (isInstruction(user, kOpcodeStore)) return true;
        const bool leadsOn = isInstruction(user, kOpcodeBitCast) || isInstruction(user, kOpcodeGEP) || isInstruction(user, kOpcodePHI) || isInstruction(user, kOpcodeSelect);
        if (leadsOn && (!steps || isStoredThrough(user, steps - 1))) return true;
    }
    return false;
}
static void *onlyArgumentIn(void *variable) {  // or NULL if something else may be stored there
    void *argument = NULL;
    for (void *use = firstUse(variable); use; use = nextUse(use)) {
        void *user = api.getUser(use);
        if (isInstruction(user, kOpcodeStore)) {
            if (argument || operand(user, 1) != variable || subclassID(operand(user, 0)) != kValueArgument) return NULL;
            argument = operand(user, 0);
        } else if (!isInstruction(user, kOpcodeLoad) && !isInstruction(user, kOpcodeCall) && isStoredThrough(user, kMaxPointerSteps)) {
            return NULL;
        }
    }
    return argument;
}

// Every variable and argument that a pointer can lead into, through all selects and phis on the way
typedef struct { void *all[kMaxOrigins], *choices[kMaxOrigins]; unsigned count, numChoices; } Origins;
static void *anyOperand(void *user, unsigned i);
static bool findOrigins(void *pointer, Origins *origins) {  // false if one of them can't be named
    while (isInstruction(pointer, kOpcodeGEP) || isInstruction(pointer, kOpcodeBitCast)) pointer = anyOperand(pointer, 0);
    void **list = origins->all;
    unsigned *count = &origins->count;
    const bool isPhi = isInstruction(pointer, kOpcodePHI), isChoice = isPhi || isInstruction(pointer, kOpcodeSelect);
    if (isChoice) list = origins->choices, count = &origins->numChoices;
    else if (subclassID(pointer) != kValueArgument && !isInstruction(pointer, kOpcodeAlloca)) return false;
    for (unsigned i = 0; i < *count; i++) if (list[i] == pointer) return true;
    if (*count == kMaxOrigins) return false;
    list[(*count)++] = pointer;
    for (unsigned i = isPhi ? 0 : 1; isChoice && i < numOperands(pointer); i++) if (!findOrigins(anyOperand(pointer, i), origins)) return false;
    return true;
}
// Between the address of a variable and one in an argument, libAMDIL902 can't tell which memory to load from.
static bool isMixedChoice(void *pointer) {
    Origins origins = {.count = 0};
    bool hasVariable = false, hasArgument = false;
    if (!findOrigins(pointer, &origins)) return false;
    for (unsigned i = 0; i < origins.count; i++) *(subclassID(origins.all[i]) == kValueArgument ? &hasArgument : &hasVariable) = true;
    return hasVariable && hasArgument;
}

// LLVM may load a handle as a number and turn that into the handle: what the function works with then is the inttoptr.
static void *handleFrom(void *load, void *i64) {
    if (typeOf(load) != i64) return load;
    void *use = firstUse(load), *user = use ? api.getUser(use) : NULL;
    return user && !nextUse(use) && isInstruction(user, kOpcodeIntToPtr) ? user : load;
}

// If the comparisons below go through everything that such a choice can lead to, the load through it isn't needed, and has to go: libAMDIL902 may load from a
// memory that it never declares, which ends the compiler service. Returns the texture of one of the variables then, to compare the others against, or NULL.
static void *variableIfAllAreKnown(void *pointer, void *handle, const HandleArray *arrays, unsigned numArrays, const HandleVariable *variables, unsigned numVariables) {
    Origins origins = {.count = 0};
    void *known = NULL;
    if (!isMixedChoice(pointer) || !findOrigins(pointer, &origins)) return NULL;
    for (unsigned i = 0; i < origins.count; i++) {
        bool isListed = false;
        for (unsigned a = 0; a < numArrays; a++) isListed |= origins.all[i] == arrays[a].argument && arrays[a].handleType == handle;
        for (unsigned v = 0; v < numVariables; v++) {
            if (origins.all[i] != variables[v].address || typeOf(variables[v].argument) != handle || typeOf(variables[v].address) != api.pointerTypeGet(handle, 0)) continue;
            isListed = true, known = variables[v].argument;
        }
        if (!isListed) return NULL;
    }
    return known;
}

static unsigned fixFunctionHandleLoads(void *function, void *i64) {
    if (hasLazyArguments(function)) api.buildLazyArguments(function);
    char *args = *(char **)((char *)function + kFunctionArgs);
    size_t numArgs = *(size_t *)((char *)function + kFunctionNumArgs);
    HandleArray arrays[kMaxHandleArrays];
    unsigned numArrays = 0;
    for (size_t i = 0; i < numArgs && numArrays < kMaxHandleArrays; i++) {
        void *arg = args + i * kArgumentSize, *type = typeOf(arg);
        if (subclassID(arg) != kValueArgument || typeID(type) != kTypePointer) continue;
        void *array = elementType(type);
        if (typeID(array) != kTypeArray || !isHandleType(elementType(array)) || !api.hasByValAttr(arg)) continue;
        if (!firstUse(arg)) continue;  // no pointer leads into an unused array, and libAMDIL902 can't compile loads from one (a49)
        uint64_t length = arrayLength(array);
        if (length < 1 || length > kMaxHandleElements) continue;
        arrays[numArrays++] = (HandleArray){arg, array, elementType(array), (unsigned)length};
    }
    if (!numArrays) return 0;
    // Collect first, rewrite after: the rewrite inserts instructions into the lists being walked.
    void *loads[kMaxHandleLoads];
    HandleVariable variables[kMaxHandleVariables];
    unsigned numLoads = 0, numVariables = 0;
    const bool findsVariables = !disabled("AMD_MIXED_CHOICE_FIX");
    char *blocks = (char *)function + kFunctionBlocks;
    for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
        char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
        if (*(void **)(block + kBlockParent) != function) return 0;  // layout mismatch: leave the module alone
        for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
            char *inst = in - kInstructionNode;
            if (*(void **)(inst + kInstructionParent) != block) return 0;
            if (findsVariables && isInstruction(inst, kOpcodeAlloca) && numVariables < kMaxHandleVariables) {
                void *argument = onlyArgumentIn(inst);
                if (argument) variables[numVariables++] = (HandleVariable){inst, argument};
            }
            if (!isInstruction(inst, kOpcodeLoad) || hungOffUses(inst) || numOperands(inst) != 1) continue;
            bool matches = false;
            for (unsigned a = 0; a < numArrays; a++) matches |= typeOf(handleFrom(inst, i64)) == arrays[a].handleType;
            if (!matches || numLoads == kMaxHandleLoads) continue;
            const bool isMixed = findsVariables && isMixedChoice(operand(inst, 0));
            if (isMixed || !knownBase(operand(inst, 0), 0)) loads[numLoads++] = inst;
        }
    }
    unsigned fixed = 0;
    for (unsigned l = 0; l < numLoads; l++) {
        void *load = loads[l], *loaded = handleFrom(load, i64), *pointer = operand(load, 0), *handle = typeOf(loaded);
        void *pointerType = api.pointerTypeGet(handle, 0);
        if (loaded != load && findsVariables && typeOf(pointer) == api.pointerTypeGet(i64, 0)) pointer = api.castCreate(kOpcodeBitCast, pointer, pointerType, &kNoName, load);
        if (typeOf(pointer) != pointerType) continue;  // only private (address space 0) pointers to the handle
        void *users[kMaxUsers];
        unsigned numUsers = 0;
        bool tooMany = false;
        for (void *use = firstUse(loaded); use; use = nextUse(use)) {
            if (numUsers == kMaxUsers) { tooMany = true; break; }
            void *user = api.getUser(use);
            bool seen = false;
            for (unsigned u = 0; u < numUsers; u++) seen |= users[u] == user;
            if (!seen) users[numUsers++] = user;
        }
        if (tooMany || !numUsers) continue;
        void *position = loaded, *value = loaded, *zero = api.constantIntGet(i64, 0, false);
        void *knownVariable = findsVariables ? variableIfAllAreKnown(pointer, handle, arrays, numArrays, variables, numVariables) : NULL;
        if (knownVariable) value = knownVariable;
        for (unsigned a = 0; a < numArrays; a++) {
            if (arrays[a].handleType != handle) continue;
            for (unsigned k = 0; k < arrays[a].length; k++) {
                void *gepOperands[3] = {arrays[a].argument, zero, api.constantIntGet(i64, k, false)};
                char *element = createInstruction(pointerType, kOpcodeGEP, gepOperands, 3, 128);
                setGEPElementTypes(element, arrays[a].arrayType, handle);
                api.insertAfter(element, position);
                void *same = api.cmpCreate(kOpcodeICmp, kPredicateEQ, pointer, element, &kNoName, NULL);
                api.insertAfter(same, element);
                void *direct = api.userNew(96, 1);
                api.loadInst(direct, handle, element, &kNoName, false, NULL);
                api.insertAfter(direct, same);
                void *selectOperands[3] = {same, direct, value};
                value = createInstruction(handle, kOpcodeSelect, selectOperands, 3, 96);
                api.insertAfter(value, direct);
                position = value;
            }
        }
        for (unsigned v = 0; v < numVariables; v++) {
            if (typeOf(variables[v].address) != pointerType || typeOf(variables[v].argument) != handle) continue;
            void *same = api.cmpCreate(kOpcodeICmp, kPredicateEQ, pointer, variables[v].address, &kNoName, NULL);
            api.insertAfter(same, position);
            void *selectOperands[3] = {same, variables[v].argument, value};
            value = position = createInstruction(handle, kOpcodeSelect, selectOperands, 3, 96);
            api.insertAfter(value, same);
        }
        for (unsigned u = 0; u < numUsers; u++) api.replaceUsesOfWith(users[u], loaded, value);
        fixed++;
    }
    return fixed;
}

static unsigned fixEscapedHandleLoads(void *module) {
    if (disabled("AMD_HANDLE_FIX") || !api.hasByValAttr || !api.structName || !api.buildLazyArguments) return 0;
    char *functions = (char *)module + kModuleFunctions;
    void *i64 = NULL;
    unsigned fixed = 0;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode;
        if (*(void **)(function + kFunctionParent) != module) return fixed;  // layout mismatch
        char *blocks = function + kFunctionBlocks;
        if (nextNode(blocks) == blocks) continue;  // a declaration
        if (!i64) i64 = api.getInt64Ty(api.getContext(function));
        unsigned n = fixFunctionHandleLoads(function, i64);
        if (n && logging()) fprintf(stderr, "[texatomic] %u texture/sampler load(s) through escaped pointers routed to the argument table\n", n);
        fixed += n;
    }
    return fixed;
}

// Metal's fast math marks functions "no-nans-fp-math"="true", and LLVM 5's instruction selection then treats compares
// as NaN-free (`x <= t` for `if (x > t)`), but Apple's current compilers keep compares false for NaN and shaders rely
// on it (Blender EEVEE's volume lighting; a06). The attribute is set to "false"; the other fast-math options stay.
static unsigned keepCompareNaNs(void *module) {
    if (disabled("AMD_NAN_FIX") || !api.addFnAttr) return 0;
    static const char kKind[] = "no-nans-fp-math", kValue[] = "false";
    char *functions = (char *)module + kModuleFunctions;
    unsigned changed = 0;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode;
        if (*(void **)(function + kFunctionParent) != module) return changed;  // layout mismatch
        char *blocks = function + kFunctionBlocks;
        if (nextNode(blocks) == blocks) continue;  // a declaration
        api.addFnAttr(function, kKind, sizeof kKind - 1, kValue, sizeof kValue - 1);
        changed++;
    }
    return changed;
}

// libAMDIL902's ldexp on half returns wrong values (0, inf), and half3 crashes MTLCompilerService (its vec3 widening
// table has no air.fast_ldexp.v4f16) (a07). Every half is exact as a float, so it's computed as float; the half
// declarations go too, because a vec3 one is widened even with no calls left.
static unsigned ldexpHalfAsFloat(void *module) {
    if (disabled("AMD_LDEXP_FIX") || !api.eraseFunction || !api.getFloatTy) return 0;
    static const struct { const char *half, *wide; unsigned width; } kForms[] = {
        {"air.ldexp.f16", "air.ldexp.f32", 1},
        {"air.ldexp.v2f16", "air.ldexp.v2f32", 2},
        {"air.ldexp.v3f16", "air.ldexp.v3f32", 3},
        {"air.ldexp.v4f16", "air.ldexp.v4f32", 4},
    };
    unsigned changed = 0;
    for (size_t f = 0; f < sizeof kForms / sizeof kForms[0]; f++) {
        void *half = api.getFunction(module, kForms[f].half, strlen(kForms[f].half));
        if (!half) continue;
        void *context = api.getContext(half);
        void *wide = api.getFloatTy(context), *i32 = api.getInt32Ty(context);
        void *exponent = i32;
        if (kForms[f].width > 1) {
            wide = api.vectorTypeGet(wide, kForms[f].width);
            exponent = api.vectorTypeGet(i32, kForms[f].width);
        }
        void *params[2] = {wide, exponent};
        void *type = api.functionTypeGet(wide, params, 2, false);
        void *floatForm = api.getOrInsertFunction(module, kForms[f].wide, strlen(kForms[f].wide), type);
        if (!floatForm || subclassID(floatForm) != subclassID(half)) continue;  // a bitcast: existing declaration of another type
        for (void *use = firstUse(half); use;) {
            void *call = api.getUser(use);
            use = nextUse(use);
            if (!isCall(call, half, 3) || typeOf(operand(call, 1)) != exponent) continue;
            void *args[2] = {api.castCreate(kOpcodeFPExt, operand(call, 0), wide, &kNoName, call), operand(call, 1)};
            void *result = createCall(floatForm, type, args, 2, call);
            api.replaceAllUsesWith(call, api.castCreate(kOpcodeFPTrunc, result, typeOf(call), &kNoName, call));
            api.eraseFromParent(call);
            changed++;
        }
        if (!firstUse(half)) api.eraseFunction(half);
    }
    return changed;
}

static bool gatherFixEnabled(void) {
    return !disabled("AMD_GATHER_FIX");
}

// Gather on integer textures: libAMDIL902 asks fetch4 for unnormalized coordinates but passes normalized ones (every
// gather returned the corner texels; normalizeFetch4 turns that back), and GCN forces nearest filtering on integer
// formats, which leaves gather half a texel off (AMD's open drivers subtract 0.5 / size too) (a08). Not cube textures.
static unsigned shiftIntegerGatherCoords(void *module) {
    if (!gatherFixEnabled() || !api.getFloatTy || !api.binaryCreate || !api.constantFP) return 0;
    static const char *const kDimensions[] = {"2d", "2d_array"}, *const kTypes[] = {"s.v4i32", "u.v4i32", "s.v4i16", "u.v4i16"};
    unsigned shifted = 0;
    for (size_t dim = 0; dim < sizeof kDimensions / sizeof kDimensions[0]; dim++)
    for (size_t t = 0; t < sizeof kTypes / sizeof kTypes[0]; t++) {
        char name[64];
        snprintf(name, sizeof name, "air.gather_texture_%s.%s", kDimensions[dim], kTypes[t]);
        void *gather = api.getFunction(module, name, strlen(name));
        if (!gather) continue;
        void *context = api.getContext(gather);
        void *i32 = api.getInt32Ty(context), *f32 = api.getFloatTy(context);
        void *half = api.constantFP(f32, 0.5), *zero = api.constantIntGet(i32, 0, false);
        for (void *use = firstUse(gather); use; use = nextUse(use)) {
            void *call = api.getUser(use);
            if (hungOffUses(call) || numOperands(call) < 3 || operand(call, numOperands(call) - 1) != gather) continue;
            void *texture = operand(call, 0), *coord = operand(call, 2), *result = coord;
            for (unsigned c = 0; c < 2; c++) {
                char sizeName[64];
                snprintf(sizeName, sizeof sizeName, "air.get_%s_texture_%s", c ? "height" : "width", kDimensions[dim]);
                void *params[2] = {typeOf(texture), i32}, *args[2] = {texture, zero};
                void *type = api.functionTypeGet(i32, params, 2, false);
                void *size = api.getOrInsertFunction(module, sizeName, strlen(sizeName), type);
                if (!size || subclassID(size) != subclassID(gather)) return shifted;  // a bitcast: existing declaration of another type
                void *index = api.constantIntGet(i32, c, false);
                void *value = api.userNew(96, 2), *merged = api.userNew(96, 3);
                void *texels = api.castCreate(kOpcodeUIToFP, createCall(size, type, args, 2, call), f32, &kNoName, call);
                void *delta = api.binaryCreate(kOpcodeFDiv, half, texels, &kNoName, call);
                api.extractElement(value, coord, index, &kNoName, call);
                api.insertElement(merged, result, api.binaryCreate(kOpcodeFSub, value, delta, &kNoName, call), index, &kNoName, call);
                result = merged;
            }
            api.replaceUsesOfWith(call, coord, result);
            shifted++;
        }
    }
    return shifted;
}

// Gather on integer cube textures: the forced nearest filtering shifts the footprint too, and no shifted coordinate
// fixes it near face edges, where integer fetch4 doesn't cross to the neighbouring face (a17). Such a gather becomes 4
// nearest samples at level 0 at the footprint's texel centres, found in face space with Metal's face selection: a
// centre past an edge moves onto the neighbouring face's edge row. Corners, where gather is undefined, give one of the
// three texels.
enum { kOpcodeAdd = 11, kOpcodeSub = 13, kOpcodeMul2 = 15, kOpcodeShl = 23, kOpcodeLShr = 24, kOpcodeOr = 27, kOpcodeTrunc = 36, kValueConstantInt = 18 };  // binary operators, a cast and a value of LLVM 5
enum { kOpcodeFAdd = 12, kCubeFMul = 16, kOpcodeAndBits = 26, kOpcodeOrBits = 27, kOpcodeXor = 28, kOpcodeFCmp = 52, kOpcodeExtractValue = 62,
       kPredicateOGT = 2, kPredicateOGE = 3, kPredicateOLT = 4 };

typedef struct { void *before, *f32, *i32, *i1; } CubeEmit;
static void *cgSelect(CubeEmit *e, void *c, void *a, void *b) {
    char *s = api.userNew(96, 3);
    api.selectInit(s, c, a, b, &kNoName, e->before);
    return s;
}
static void *cgOp(CubeEmit *e, unsigned op, void *a, void *b) { return api.binaryCreate(op, a, b, &kNoName, e->before); }
static void *cgCmp(CubeEmit *e, unsigned p, void *a, void *b) { return api.cmpCreate(kOpcodeFCmp, p, a, b, &kNoName, e->before); }
static void *cgF(CubeEmit *e, double v) { return api.constantFP(e->f32, v); }
static void *cgCall(CubeEmit *e, void *function, void *type, void **args, unsigned count) {
    return createCall(function, type, args, count, e->before);
}
static void *cgGet(CubeEmit *e, void *vector, void *index) {
    char *x = api.userNew(96, 2);
    api.extractElement(x, vector, index, &kNoName, e->before);
    return x;
}
static void *cgSet(CubeEmit *e, void *vector, void *value, unsigned index) {
    char *x = api.userNew(96, 3);
    api.insertElement(x, vector, value, api.constantIntGet(e->i32, index, false), &kNoName, e->before);
    return x;
}

static unsigned cubeIntegerGathers(void *module) {
    if (!gatherFixEnabled() || disabled("AMD_CUBE_GATHER_FIX") || !api.getFloatTy || !api.binaryCreate ||
        !api.constantFP || !api.selectInit || !api.extractValueCreate || !api.getInt1Ty)
        return 0;
    static const char *const kTypes[] = {"s.v4i32", "u.v4i32", "s.v4i16", "u.v4i16"};
    unsigned rewritten = 0;
    for (unsigned array = 0; array < 2; array++)
    for (size_t t = 0; t < sizeof kTypes / sizeof kTypes[0]; t++) {
        const char *dim = array ? "cube_array" : "cube";
        char name[64];
        snprintf(name, sizeof name, "air.gather_texture_%s.%s", dim, kTypes[t]);
        void *gather = api.getFunction(module, name, strlen(name));
        if (!gather) continue;
        void *context = api.getContext(gather);
        CubeEmit e = {NULL, api.getFloatTy(context), api.getInt32Ty(context), api.getInt1Ty(context)};
        void *next;
        for (void *use = firstUse(gather); use; use = next) {
            next = nextUse(use);
            void *call = api.getUser(use);
            if (hungOffUses(call) || numOperands(call) != 6 + array || operand(call, numOperands(call) - 1) != gather) continue;
            void *texture = operand(call, 0), *sampler = operand(call, 1), *coord = operand(call, 2);
            void *layer = array ? operand(call, 3) : NULL, *component = operand(call, 3 + array);
            // Every function it calls, before anything changes: a declaration of another type (a bitcast) stops here.
            void *fParams[1] = {e.f32}, *fType = api.functionTypeGet(e.f32, fParams, 1, false);
            void *floorF = api.getOrInsertFunction(module, "air.floor.f32", strlen("air.floor.f32"), fType);
            void *fabsF = api.getOrInsertFunction(module, "air.fabs.f32", strlen("air.fabs.f32"), fType);
            char widthName[64], sampleName[64];
            snprintf(widthName, sizeof widthName, "air.get_width_texture_%s", dim);
            snprintf(sampleName, sizeof sampleName, "air.sample_texture_%s.%s", dim, kTypes[t]);
            void *wParams[2] = {typeOf(texture), e.i32}, *wType = api.functionTypeGet(e.i32, wParams, 2, false);
            void *widthF = api.getOrInsertFunction(module, widthName, strlen(widthName), wType);
            void *sParams[8] = {typeOf(texture), typeOf(sampler), typeOf(coord), e.i32, e.i1, e.f32, e.f32, e.i32};
            if (!array) memmove(sParams + 3, sParams + 4, 4 * sizeof sParams[0]);
            void *sType = api.functionTypeGet(typeOf(call), sParams, 7 + array, false);
            void *sampleF = api.getOrInsertFunction(module, sampleName, strlen(sampleName), sType);
            if (!floorF || !fabsF || !widthF || !sampleF || subclassID(floorF) != kValueFunction || subclassID(fabsF) != kValueFunction ||
                subclassID(widthF) != kValueFunction || subclassID(sampleF) != kValueFunction)
                return rewritten;
            e.before = call;
            void *zero = api.constantIntGet(e.i32, 0, false), *yes = api.constantIntGet(e.i1, 1, false), *no = api.constantIntGet(e.i1, 0, false);
            void *wArgs[2] = {texture, zero};
            void *size = api.castCreate(kOpcodeUIToFP, cgCall(&e, widthF, wType, wArgs, 2), e.f32, &kNoName, call);
            void *d[3], *a[3];
            for (unsigned c = 0; c < 3; c++) {
                d[c] = cgGet(&e, coord, api.constantIntGet(e.i32, c, false));
                a[c] = cgCall(&e, fabsF, fType, &d[c], 1);
            }
            // Face selection: x on ties with y or z, then y on a tie with z.
            void *isX = cgOp(&e, kOpcodeAndBits, cgCmp(&e, kPredicateOGE, a[0], a[1]), cgCmp(&e, kPredicateOGE, a[0], a[2]));
            void *isY = cgSelect(&e, isX, no, cgCmp(&e, kPredicateOGE, a[1], a[2]));
            void *major = cgSelect(&e, isX, a[0], cgSelect(&e, isY, a[1], a[2]));
            void *p[3];
            for (unsigned c = 0; c < 3; c++) p[c] = cgOp(&e, kOpcodeFDiv, d[c], major);
            // On the face plane: sv, tv the coordinates along the face's s and t axes (s = sc / ma, t = tc / ma, maybe negated).
            void *sv = cgSelect(&e, isX, p[2], p[0]), *tv = cgSelect(&e, isY, p[2], p[1]);
            void *pm = cgSelect(&e, isX, p[0], cgSelect(&e, isY, p[1], p[2]));
            void *sNeg = cgSelect(&e, isX, cgCmp(&e, kPredicateOGT, d[0], cgF(&e, 0)), cgSelect(&e, isY, no, cgCmp(&e, kPredicateOLT, d[2], cgF(&e, 0))));
            void *tNeg = cgSelect(&e, isY, cgCmp(&e, kPredicateOLT, d[1], cgF(&e, 0)), yes);
            void *negZero = cgF(&e, -0.0), *halfSize = cgOp(&e, kCubeFMul, size, cgF(&e, 0.5));
            void *step = cgOp(&e, kOpcodeFDiv, cgF(&e, 2), size);
            void *lo[2], *hi[2], *axis[2] = {sv, tv}, *neg[2] = {sNeg, tNeg};
            for (unsigned c = 0; c < 2; c++) {
                void *st = cgSelect(&e, neg[c], cgOp(&e, kOpcodeFSub, negZero, axis[c]), axis[c]);
                void *texels = cgOp(&e, kOpcodeFSub, cgOp(&e, kCubeFMul, cgOp(&e, kOpcodeFAdd, st, cgF(&e, 1)), halfSize), cgF(&e, 0.5));
                void *first = cgCall(&e, floorF, fType, &texels, 1);
                void *centre0 = cgOp(&e, kOpcodeFSub, cgOp(&e, kCubeFMul, cgOp(&e, kOpcodeFAdd, first, cgF(&e, 0.5)), step), cgF(&e, 1));
                void *centre1 = cgOp(&e, kOpcodeFAdd, centre0, step);
                lo[c] = cgSelect(&e, neg[c], cgOp(&e, kOpcodeFSub, negZero, centre0), centre0);
                hi[c] = cgSelect(&e, neg[c], cgOp(&e, kOpcodeFSub, negZero, centre1), centre1);
            }
            void *inner = cgOp(&e, kCubeFMul, pm, cgOp(&e, kOpcodeFSub, cgF(&e, 1), cgOp(&e, kOpcodeFDiv, cgF(&e, 1), size)));
            // Gather order: (u0, v1), (u1, v1), (u1, v0), (u0, v0).
            void *corners[4][2] = {{lo[0], hi[1]}, {hi[0], hi[1]}, {hi[0], lo[1]}, {lo[0], lo[1]}}, *result = NULL;
            for (unsigned k = 0; k < 4; k++) {
                void *over[2], *clamped[2];
                for (unsigned c = 0; c < 2; c++) {
                    void *v = corners[k][c], *above = cgCmp(&e, kPredicateOGT, v, cgF(&e, 1)), *below = cgCmp(&e, kPredicateOLT, v, cgF(&e, -1));
                    over[c] = cgOp(&e, kOpcodeOrBits, above, below);
                    clamped[c] = cgSelect(&e, above, cgF(&e, 1), cgSelect(&e, below, cgF(&e, -1), v));
                }
                void *m = cgSelect(&e, cgOp(&e, kOpcodeOrBits, over[0], over[1]), inner, pm);
                void *qx = cgSelect(&e, isX, m, clamped[0]);
                void *qy = cgSelect(&e, isX, clamped[1], cgSelect(&e, isY, m, clamped[1]));
                void *qz = cgSelect(&e, isX, clamped[0], cgSelect(&e, isY, clamped[1], m));
                void *q = cgSet(&e, cgSet(&e, cgSet(&e, coord, qx, 0), qy, 1), qz, 2);
                void *sArgs[8] = {texture, sampler, q, layer, yes, cgF(&e, 0), cgF(&e, 0), zero};
                if (!array) memmove(sArgs + 3, sArgs + 4, 4 * sizeof sArgs[0]);
                void *sample = cgCall(&e, sampleF, sType, sArgs, 7 + array);
                unsigned first = 0;
                void *texel = api.extractValueCreate(sample, (ArrayRef){(void **)&first, 1}, &kNoName, call);
                result = cgSet(&e, result ? result : texel, cgGet(&e, texel, component), k);
            }
            // The gather's texels (extractvalue 0, the vector) come from the samples now; the call itself is left to dead
            // code elimination, or to whatever reads its residency byte.
            void *after;
            for (void *u = firstUse(call); u; u = after) {
                after = nextUse(u);
                void *user = api.getUser(u);
                if (subclassID(user) == kValueInstruction + kOpcodeExtractValue && typeOf(user) == typeOf(result))
                    api.replaceAllUsesWith(user, result);
            }
            rewritten++;
        }
    }
    return rewritten;
}

// A cube sample with gradients took its level from the change of the direction instead of the change of the place on the face, up to 4 levels off
// (i117), and libAMDIL902 has no depth comparisons with gradients at all ("There is a call to an undefined label", i115). Both become samples at the
// level the gradients select: log2 of the longer one in texels of level 0. An anisotropic sampler takes one sample there.
typedef struct {
    char type[32], plainName[64];  // "depth_cube_array", and the name of the form that takes a level
    unsigned coord, gradients;     // which arguments
    bool isCube;
} GradientSample;
static GradientSample parsedGradientSample(const char *name) {  // "air.sample_[compare_]<type>_grad.<result>"
    static const char kSample[] = "air.sample_", kCompare[] = "air.sample_compare_", kGradient[] = "_grad";
    const bool compares = !strncmp(name, kCompare, strlen(kCompare));
    const char *type = name + strlen(compares ? kCompare : kSample), *end = strstr(type, kGradient);
    GradientSample sample = {.isCube = strstr(type, "cube") != NULL};
    snprintf(sample.type, sizeof sample.type, "%.*s", (int)(end - type), type);
    snprintf(sample.plainName, sizeof sample.plainName, "%.*s%s", (int)(end - name), name, end + strlen(kGradient));
    sample.coord = strncmp(type, "depth", strlen("depth")) ? 2 : 3;
    sample.gradients = sample.coord + 1 + (strstr(sample.type, "_array") != NULL) + compares;
    return sample;
}

static void *cgLane(CubeEmit *e, void *vector, unsigned lane) { return cgGet(e, vector, api.constantIntGet(e->i32, lane, false)); }
static void *cgSquare(CubeEmit *e, void *value) { return cgOp(e, kCubeFMul, value, value); }
static void *cgLibraryCall(CubeEmit *e, void *module, const char *name, void *result, void **args, unsigned count) {
    void *params[4];
    for (unsigned k = 0; k < count; k++) params[k] = typeOf(args[k]);
    void *type = api.functionTypeGet(result, params, count, false), *function = api.getOrInsertFunction(module, name, strlen(name), type);
    return function && subclassID(function) == kValueFunction ? cgCall(e, function, type, args, count) : NULL;  // else a declaration of another type
}
static void *cgFloatCall(CubeEmit *e, void *module, const char *name, void *value) { return cgLibraryCall(e, module, name, e->f32, &value, 1); }
static void *sizeOfLevelZero(CubeEmit *e, void *module, void *texture, const char *type, const char *side) {
    char name[64];
    snprintf(name, sizeof name, "air.get_%s_%s", side, type);
    void *args[2] = {texture, api.constantIntGet(e->i32, 0, false)}, *size = cgLibraryCall(e, module, name, e->i32, args, 2);
    return size ? api.castCreate(kOpcodeUIToFP, size, e->f32, &kNoName, e->before) : NULL;
}

// The squared length of a gradient of normalized coordinates, in texels
static void *flatTexelsSquared(CubeEmit *e, void *gradient, void *width, void *height) {
    return cgOp(e, kOpcodeFAdd, cgSquare(e, cgOp(e, kCubeFMul, cgLane(e, gradient, 0), width)), cgSquare(e, cgOp(e, kCubeFMul, cgLane(e, gradient, 1), height)));
}
// The same for a gradient of a cube's direction: the place on the face is other / (2 * major), so its change is
// (other' * major - other * major') / (2 * major^2).
static void *cubeTexelsSquared(CubeEmit *e, void *module, void *direction, void *gradient, void *width) {
    void *lanes[3], *changes[3], *lengths[3];
    for (unsigned k = 0; k < 3; k++) {
        lanes[k] = cgLane(e, direction, k), changes[k] = cgLane(e, gradient, k);
        if (!(lengths[k] = cgFloatCall(e, module, "air.fabs.f32", lanes[k]))) return NULL;
    }
    void *isX = cgOp(e, kOpcodeAndBits, cgCmp(e, kPredicateOGE, lengths[0], lengths[1]), cgCmp(e, kPredicateOGE, lengths[0], lengths[2]));
    void *isYBeforeZ = cgCmp(e, kPredicateOGE, lengths[1], lengths[2]);
#define MAJOR(v) cgSelect(e, isX, v[0], cgSelect(e, isYBeforeZ, v[1], v[2]))
#define FIRST_OTHER(v) cgSelect(e, isX, v[1], v[0])
#define SECOND_OTHER(v) cgSelect(e, isX, v[2], cgSelect(e, isYBeforeZ, v[2], v[1]))
    void *major = MAJOR(lanes), *majorChange = MAJOR(changes), *twiceMajorSquared = cgOp(e, kCubeFMul, cgF(e, 2), cgSquare(e, major));
    void *others[2] = {FIRST_OTHER(lanes), SECOND_OTHER(lanes)}, *otherChanges[2] = {FIRST_OTHER(changes), SECOND_OTHER(changes)}, *squares[2];
#undef MAJOR
#undef FIRST_OTHER
#undef SECOND_OTHER
    for (unsigned k = 0; k < 2; k++) {
        void *change = cgOp(e, kOpcodeFSub, cgOp(e, kCubeFMul, otherChanges[k], major), cgOp(e, kCubeFMul, others[k], majorChange));
        squares[k] = cgSquare(e, cgOp(e, kCubeFMul, cgOp(e, kOpcodeFDiv, change, twiceMajorSquared), width));
    }
    return cgOp(e, kOpcodeFAdd, squares[0], squares[1]);
}

static void *selectedLevel(CubeEmit *e, void *module, void *call, const GradientSample *sample) {
    void *texture = operand(call, 0), *lengths[2];
    void *width = sizeOfLevelZero(e, module, texture, sample->type, "width");
    void *height = sample->isCube ? width : sizeOfLevelZero(e, module, texture, sample->type, "height");
    if (!width || !height) return NULL;
    for (unsigned k = 0; k < 2; k++) {
        void *gradient = operand(call, sample->gradients + k);
        lengths[k] = sample->isCube ? cubeTexelsSquared(e, module, operand(call, sample->coord), gradient, width) : flatTexelsSquared(e, gradient, width, height);
        if (!lengths[k]) return NULL;
    }
    void *longer = cgSelect(e, cgCmp(e, kPredicateOGT, lengths[0], lengths[1]), lengths[0], lengths[1]);
    void *log = cgFloatCall(e, module, "air.fast_log2.f32", longer), *lowest = operand(call, sample->gradients + 2);
    if (!log) return NULL;
    void *level = cgOp(e, kCubeFMul, log, cgF(e, 0.5));
    return cgSelect(e, cgCmp(e, kPredicateOGT, lowest, level), lowest, level);
}

// (<up to the gradients>, dPdx, dPdy, float lowest, [i1 has offset, int2 offset,] i32) becomes
// (<up to the gradients>, [i1 has offset, int2 offset,] i1 true, float level, float lowest, i32).
static bool sampleAtSelectedLevel(void *module, void *call, const GradientSample *sample, CubeEmit *e) {
    e->before = call;
    void *level = selectedLevel(e, module, call, sample), *args[16];
    if (!level) return false;
    unsigned count = 0;
    const unsigned lowest = sample->gradients + 2, access = numOperands(call) - 2;
    for (unsigned k = 0; k < sample->gradients; k++) args[count++] = operand(call, k);
    for (unsigned k = lowest + 1; k < access; k++) args[count++] = operand(call, k);
    args[count++] = api.constantIntGet(e->i1, 1, false), args[count++] = level, args[count++] = cgF(e, 0), args[count++] = operand(call, access);
    void *params[16];
    for (unsigned k = 0; k < count; k++) params[k] = typeOf(args[k]);
    void *type = api.functionTypeGet(typeOf(call), params, count, false);
    void *function = api.getOrInsertFunction(module, sample->plainName, strlen(sample->plainName), type);
    if (!function || subclassID(function) != kValueFunction) return false;
    api.replaceAllUsesWith(call, cgCall(e, function, type, args, count));
    api.eraseFromParent(call);
    return true;
}

static unsigned gradientSamplesAtLevel(void *module) {
    if (disabled("AMD_GRADIENT_FIX") || !api.getFloatTy || !api.getInt1Ty || !api.binaryCreate || !api.castCreate || !api.constantFP || !api.selectInit)
        return 0;
    static const char *const kForms[] = {
        "air.sample_texture_cube_grad.v4f32", "air.sample_texture_cube_array_grad.v4f32", "air.sample_texture_cube_grad.v4f16",
        "air.sample_texture_cube_array_grad.v4f16", "air.sample_texture_cube_grad.s.v4i32", "air.sample_texture_cube_array_grad.s.v4i32",
        "air.sample_texture_cube_grad.u.v4i32", "air.sample_texture_cube_array_grad.u.v4i32", "air.sample_texture_cube_grad.s.v4i16",
        "air.sample_texture_cube_array_grad.s.v4i16", "air.sample_texture_cube_grad.u.v4i16", "air.sample_texture_cube_array_grad.u.v4i16",
        "air.sample_depth_cube_grad.f32", "air.sample_depth_cube_array_grad.f32", "air.sample_compare_depth_2d_grad.f32",
        "air.sample_compare_depth_2d_array_grad.f32", "air.sample_compare_depth_cube_grad.f32", "air.sample_compare_depth_cube_array_grad.f32"};
    unsigned rewritten = 0;
    for (size_t k = 0; k < sizeof kForms / sizeof kForms[0]; k++) {
        void *function = api.getFunction(module, kForms[k], strlen(kForms[k])), *next;
        if (!function) continue;
        const GradientSample sample = parsedGradientSample(kForms[k]);
        const unsigned operands = sample.gradients + (sample.isCube ? 5 : 7);  // two gradients, the lowest level, [an offset,] access and the function
        void *context = api.getContext(function);
        CubeEmit e = {NULL, api.getFloatTy(context), api.getInt32Ty(context), api.getInt1Ty(context)};
        for (void *use = firstUse(function); use; use = next) {
            next = nextUse(use);
            void *call = api.getUser(use);
            if (isCall(call, function, operands)) rewritten += sampleAtSelectedLevel(module, call, &sample, &e);
        }
    }
    return rewritten;
}

// Reads of integers from multisampled textures at 16-bit coordinates crashed libAMDIL902, which only has the forms with 32-bit ones (n87).
static void *asWide(void *value, void *i16, void *i32, void *before) {
    if (typeOf(value) == i16) return api.castCreate(kOpcodeZExt, value, i32, &kNoName, before);
    return typeOf(value) == api.vectorTypeGet(i16, 2) ? api.castCreate(kOpcodeZExt, value, api.vectorTypeGet(i32, 2), &kNoName, before) : value;
}
static unsigned wideSampleCoordinates(void *module) {
    if (disabled("AMD_SHORT_COORDINATE_FIX")) return 0;
    static const char *const kTextures[] = {"2d_ms", "2d_ms_array"}, *const kTexels[] = {"s.v4i32", "u.v4i32", "s.v4i16", "u.v4i16"};
    unsigned widened = 0;
    for (size_t k = 0; k < 8; k++) {
        char name[64], wideName[64];
        snprintf(name, sizeof name, "air.read_texture_%s.i16.%s", kTextures[k / 4], kTexels[k % 4]);
        snprintf(wideName, sizeof wideName, "air.read_texture_%s.%s", kTextures[k / 4], kTexels[k % 4]);
        void *function = api.getFunction(module, name, strlen(name)), *next;
        if (!function) continue;
        void *context = api.getContext(function), *i16 = api.getInt16Ty(context), *i32 = api.getInt32Ty(context);
        const unsigned count = k < 4 ? 4 : 5;  // texture, coordinates, [layer,] sample, access
        for (void *use = firstUse(function); use; use = next) {
            next = nextUse(use);
            void *call = api.getUser(use), *args[5], *params[5];
            if (!isCall(call, function, count + 1)) continue;
            for (unsigned a = 0; a < count; a++) args[a] = asWide(operand(call, a), i16, i32, call), params[a] = typeOf(args[a]);
            void *type = api.functionTypeGet(typeOf(call), params, count, false), *wide = api.getOrInsertFunction(module, wideName, strlen(wideName), type);
            if (!wide || subclassID(wide) != kValueFunction) break;  // a declaration of another type
            api.replaceAllUsesWith(call, createCall(wide, type, args, count, call));
            api.eraseFromParent(call);
            widened++;
        }
    }
    return widened;
}

// Reads of depth2d_ms_array: libAMDIL902 takes the layer for the sample and reads layer 0 (a57). Read as a color texture, they're right. Depth has no
// FMASK, and BronzeCompat's item 16 gives each such texture the descriptor that tells the color form so.
static bool onlyReadForItsDepth(void *call, void *f32) {  // newer compilers return {float, i8}, with whether the texel is resident
    for (void *use = firstUse(call); use && typeOf(call) != f32; use = nextUse(use))
        if (!isInstruction(api.getUser(use), kOpcodeExtractValue) || typeOf(api.getUser(use)) != f32) return false;
    return true;
}
static void replaceDepthOfRead(void *call, void *depth, void *f32) {
    if (typeOf(call) == f32) api.replaceAllUsesWith(call, depth);
    for (void *use = firstUse(call); use; use = firstUse(call)) {
        void *member = api.getUser(use);
        api.replaceAllUsesWith(member, depth);
        api.eraseFromParent(member);
    }
    api.eraseFromParent(call);
}
static unsigned depthSamplesAsColor(void *module) {
    if (disabled("AMD_DEPTH_SAMPLE_ARRAY_FIX") || !api.getFloatTy || !api.extractValueCreate) return 0;
    static const char kColorName[] = "air.read_texture_2d_ms_array.v4f32", *const kNames[] = {"air.read_depth_2d_ms_array.f32", "air.read_depth_2d_ms_array.i16.f32"};
    enum { kTexture, kCoordinates, kLayer, kSample, kAccess, kArguments, kDepthArguments };  // the depth form has one more, in front of the coordinates
    unsigned changed = 0;
    for (size_t n = 0; n < sizeof kNames / sizeof *kNames; n++) {
        void *function = api.getFunction(module, kNames[n], strlen(kNames[n])), *next;
        if (!function) continue;
        void *context = api.getContext(function), *i16 = api.getInt16Ty(context), *i32 = api.getInt32Ty(context), *f32 = api.getFloatTy(context);
        for (void *use = firstUse(function); use; use = next) {
            next = nextUse(use);
            void *call = api.getUser(use), *args[kArguments], *params[kArguments];
            if (!isCall(call, function, kDepthArguments + 1) || typeID(typeOf(operand(call, kCoordinates + 1))) != kTypeVector || !onlyReadForItsDepth(call, f32)) continue;
            for (unsigned a = 0; a < kArguments; a++) args[a] = asWide(operand(call, a == kTexture ? a : a + 1), i16, i32, call), params[a] = typeOf(args[a]);
            void *color = api.getFunction(module, kColorName, sizeof kColorName - 1);  // there if the shader reads such a color texture, too
            void *type = color ? elementType(typeOf(color)) : api.functionTypeGet(api.vectorTypeGet(f32, 4), params, kArguments, false);
            if (!color) color = api.getOrInsertFunction(module, kColorName, sizeof kColorName - 1, type);
            if (numContainedTypes(type) != kArguments + 1) return changed;
            if (firstParameterType(type) != params[kTexture]) args[kTexture] = api.castCreate(kOpcodeBitCast, args[kTexture], firstParameterType(type), &kNoName, call);
            void *texel = createCall(color, type, args, kArguments, call), *depth = api.userNew(96, 2);
            const unsigned firstMember = 0;
            if (typeID(returnType(type)) == kTypeStruct) texel = api.extractValueCreate(texel, (ArrayRef){(void **)&firstMember, 1}, &kNoName, call);
            api.extractElement(depth, texel, api.constantIntGet(i32, 0, false), &kNoName, call);
            replaceDepthOfRead(call, depth, f32);
            changed++;
        }
    }
    return changed;
}

// Quad groups in fragment functions (n81). The prefix sums and products also counted helper threads, or took them as 0. And the driver flattens a small
// `if` that has a quad_broadcast_first or a quad_broadcast from a computed lane, so that threads that aren't in the `if` count as active; shuffles
// from a computed lane don't have that. So both are worked out here, from shuffles and the mask of the active threads.
enum { kFirstLaneOfMask = 0x12131210 };  // two bits for each mask of four lanes
static void *quadShuffle(CubeEmit *e, void *module, const char *type, void *value, void *lane) {
    char name[64];
    snprintf(name, sizeof name, "air.quad_shuffle.%s", type);
    return cgLibraryCall(e, module, name, typeOf(value), (void *[]){value, lane}, 2);
}
static void *quadActiveThreads(CubeEmit *e, void *module, void *i16) {
    void *mask = cgLibraryCall(e, module, "air.quad_active_threads_mask", i16, NULL, 0);
    return mask ? api.castCreate(kOpcodeZExt, mask, e->i32, &kNoName, e->before) : NULL;
}
static void *firstActiveLane(CubeEmit *e, void *active, void *i16) {
    void *place = cgOp(e, kOpcodeShl, active, api.constantIntGet(e->i32, 1, false));
    void *lane = cgOp(e, kOpcodeLShr, api.constantIntGet(e->i32, (unsigned)kFirstLaneOfMask, false), place);
    return api.castCreate(kOpcodeTrunc, cgOp(e, kOpcodeAndBits, lane, api.constantIntGet(e->i32, 3, false)), i16, &kNoName, e->before);
}
static void *laneOfThread(CubeEmit *e, void *module) {
    enum { kReadNone = 34 };
    static const char kBitsBelowMyLane[] = "llvm.il.mbcnt.i64";  // llvm.il.get.lane.id has no instruction
    void *all = api.constantIntGet(api.getInt64Ty(api.getContext(e->before)), ~0ull, false);
    void *lane = cgLibraryCall(e, module, kBitsBelowMyLane, e->i32, &all, 1);
    // Without the attribute instruction selection doesn't find it.
    if (lane) api.addFunctionAttribute(api.getFunction(module, kBitsBelowMyLane, sizeof kBitsBelowMyLane - 1), ~0u, kReadNone);
    return lane;
}
static void *quadPrefix(CubeEmit *e, void *module, const char *type, void *value, void *active, void *i16, bool product, bool inclusive) {
    const bool isFloat = type[0] != 's' && type[0] != 'u';
    const unsigned op = product ? isFloat ? kCubeFMul : kOpcodeMul2 : isFloat ? kOpcodeFAdd : kOpcodeAdd;
    void *neutral = isFloat ? api.constantFP(typeOf(value), product) : api.constantIntGet(typeOf(value), product, false);
    void *one = api.constantIntGet(e->i32, 1, false), *lane = laneOfThread(e, module);
    if (!lane) return NULL;
    void *place = cgOp(e, kOpcodeAndBits, lane, api.constantIntGet(e->i32, 3, false));
    void *counted = cgOp(e, kOpcodeAndBits, active, cgOp(e, kOpcodeSub, cgOp(e, kOpcodeShl, one, place), one)), *result = inclusive ? value : neutral;
    for (unsigned l = 0; l < 3; l++) {
        void *theirs = quadShuffle(e, module, type, value, api.constantIntGet(i16, l, false));
        if (!theirs) return NULL;
        void *counts = api.castCreate(kOpcodeTrunc, cgOp(e, kOpcodeLShr, counted, api.constantIntGet(e->i32, l, false)), e->i1, &kNoName, e->before);
        result = cgOp(e, op, result, cgSelect(e, counts, theirs, neutral));
    }
    return result;
}
static unsigned quadGroupsOfActiveThreads(void *module) {
    if (disabled("AMD_QUAD_GROUP_FIX") || !api.getFloatTy || !api.getInt1Ty || !api.binaryCreate || !api.constantFP || !api.selectInit || !api.getName ||
        !api.addFunctionAttribute)
        return 0;
    static const struct { const char *name; bool broadcast, first, product, inclusive; } kForms[] = {
        {"air.quad_broadcast_first.", true, true, false, false},          {"air.quad_broadcast.", true, false, false, false},
        {"air.quad_prefix_exclusive_sum.", false, false, false, false},   {"air.quad_prefix_inclusive_sum.", false, false, false, true},
        {"air.quad_prefix_exclusive_product.", false, false, true, false}, {"air.quad_prefix_inclusive_product.", false, false, true, true},
    };
    unsigned rewritten = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *node = nextNode(functions); node != functions; node = nextNode(node)) {
        void *function = node - kFunctionNode, *next;
        const StringRef name = api.getName(function);
        for (size_t f = 0; f < sizeof kForms / sizeof kForms[0]; f++) {
            const size_t length = strlen(kForms[f].name);
            char type[32] = "";
            if (name.size <= length || name.size - length >= sizeof type || strncmp(name.data, kForms[f].name, length)) continue;
            memcpy(type, name.data + length, name.size - length);
            void *context = api.getContext(function), *i16 = api.getInt16Ty(context);
            CubeEmit e = {NULL, api.getFloatTy(context), api.getInt32Ty(context), api.getInt1Ty(context)};
            const bool takesLane = kForms[f].broadcast && !kForms[f].first;
            for (void *use = firstUse(function); use; use = next) {
                next = nextUse(use);
                void *call = e.before = api.getUser(use), *result = NULL;
                if (!isCall(call, function, takesLane ? 3 : 2)) continue;
                void *value = operand(call, 0);
                if (takesLane) {
                    if (subclassID(operand(call, 1)) == kValueConstantInt) continue;
                    result = quadShuffle(&e, module, type, value, operand(call, 1));
                } else {
                    void *active = quadActiveThreads(&e, module, i16);
                    if (!active) return rewritten;
                    result = kForms[f].first ? quadShuffle(&e, module, type, value, firstActiveLane(&e, active, i16))
                                             : quadPrefix(&e, module, type, value, active, i16, kForms[f].product, kForms[f].inclusive);
                }
                if (!result) return rewritten;
                api.replaceAllUsesWith(call, result);
                api.eraseFromParent(call);
                rewritten++;
            }
            break;
        }
    }
    return rewritten;
}

// Where both sides of an `if` ask the same of their SIMD group (which threads take part, their sum), LLVM moves one question before the `if`, where
// all threads answer: LLVM 5 only looks whether two calls are the same (i112). A number on each call makes them differ.
static bool asksTheGroup(void *function) {
    const StringRef name = api.getName(function);
    return name.size > 9 && (!strncmp(name.data, "air.simd_", 9) || !strncmp(name.data, "air.quad_", 9));
}
static unsigned groupCallsApart(void *module) {
    if (disabled("AMD_GROUP_CALL_FIX") || !api.getName || !api.addCallAttribute) return 0;
    enum { kCallAttributes = 56 };
    static const char kKind[] = "asked-here";
    unsigned numbered = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *node = nextNode(functions); node != functions; node = nextNode(node)) {
        void *function = node - kFunctionNode;
        if (!asksTheGroup(function)) continue;
        for (void *use = firstUse(function); use; use = nextUse(use)) {
            char *call = api.getUser(use), number[16];
            if (hungOffUses(call) || subclassID(call) != kValueInstruction + kOpcodeCall || operand(call, numOperands(call) - 1) != function) continue;
            const int length = snprintf(number, sizeof number, "%u", ++numbered);
            void **attributes = (void **)(call + kCallAttributes);
            *attributes = api.addCallAttribute(attributes, api.getContext(call), ~0u, (StringRef){kKind, sizeof kKind - 1}, (StringRef){number, (size_t)length});
        }
    }
    return numbered;
}

// libAMDIL902 answers simd_is_helper_thread() and quad_is_helper_thread() with the thread's bit in the mask of the active ones, which helpers
// aren't in: the wrong way round (i94).
static unsigned helperThreadsTurnedRound(void *module) {
    if (disabled("AMD_HELPER_THREAD_FIX") || !api.getInt1Ty || !api.binaryCreate) return 0;
    static const char *const kNames[] = {"air.simd_is_helper_thread", "air.quad_is_helper_thread"};
    unsigned turned = 0;
    for (size_t k = 0; k < sizeof kNames / sizeof kNames[0]; k++) {
        void *function = api.getFunction(module, kNames[k], strlen(kNames[k]));
        if (!function) continue;
        void *i1 = api.getInt1Ty(api.getContext(function)), *type = api.functionTypeGet(i1, NULL, 0, false), *found[256];
        for (void **call = calls(function, found, sizeof found / sizeof found[0]); call < found + sizeof found / sizeof found[0] && *call; call++) {
            if (!isCall(*call, function, 1) || typeOf(*call) != i1) continue;
            void *isActive = createCall(function, type, NULL, 0, *call);
            api.replaceAllUsesWith(*call, api.binaryCreate(kOpcodeXor, isActive, api.constantIntGet(i1, 1, false), &kNoName, *call));
            api.eraseFromParent(*call);
            turned++;
        }
    }
    return turned;
}

// Float atomics (MSL 3.0 atomic_float) are a Mac2 feature this GPU claims, but libAMDIL902 has no float forms and stops
// with an internal error (a19). Exchange and compare-exchange become the integer calls through bitcasts; fetch_add and
// fetch_sub (GCN1 has no float atomic add) a compare-exchange loop, whose retries read the current value from L2.
static void *firstInstruction(void *block) { return (char *)nextNode((char *)block + kBlockInstructions) - kInstructionNode; }
static unsigned floatAtomicsAsInteger(void *module) {
    if (disabled("AMD_FLOAT_ATOMIC_FIX") || !api.splitBasicBlock || !api.branchInit || !api.condBranchInit || !api.allocaInit ||
        !api.binaryCreate || !api.castCreate || !api.getFloatTy || !api.getInt1Ty)
        return 0;
    static const char *const kSpaces[] = {"global", "local"};
    static const unsigned kAddressSpaces[] = {1, 3};
    static const char *const kOps[] = {"xchg", "cmpxchg.weak", "cmpxchg.strong", "add", "sub"};
    unsigned rewritten = 0;
    for (size_t sp = 0; sp < 2; sp++)
    for (size_t op = 0; op < sizeof kOps / sizeof kOps[0]; op++) {
        char name[64], intName[64];
        snprintf(name, sizeof name, "air.atomic.%s.%s.f32", kSpaces[sp], kOps[op]);
        void *atomic = api.getFunction(module, name, strlen(name));
        if (!atomic) continue;
        bool compare = op == 1 || op == 2, loop = op >= 3;
        snprintf(intName, sizeof intName, "air.atomic.%s.%s.i32", kSpaces[sp], loop ? "cmpxchg.weak" : kOps[op]);
        void *context = api.getContext(atomic);
        void *i32 = api.getInt32Ty(context), *f32 = api.getFloatTy(context), *i1 = api.getInt1Ty(context);
        void *pointer = api.pointerTypeGet(i32, kAddressSpaces[sp]), *privatePointer = api.pointerTypeGet(i32, 0);
        void *params[7] = {pointer, i32, i32, i32, i1}, *intType;
        if (compare || loop) {
            void *cp[7] = {pointer, privatePointer, i32, i32, i32, i32, i1};
            memcpy(params, cp, sizeof cp);
            intType = api.functionTypeGet(i32, params, 7, false);
        } else intType = api.functionTypeGet(i32, params, 5, false);
        void *intAtomic = api.getOrInsertFunction(module, intName, strlen(intName), intType);
        if (!intAtomic || subclassID(intAtomic) != kValueFunction) continue;  // a bitcast: another declaration
        void *next;
        for (void *use = firstUse(atomic); use; use = next) {
            next = nextUse(use);
            void *call = api.getUser(use);
            unsigned args = compare || loop ? (loop ? 5 : 7) : 5;
            if (hungOffUses(call) || numOperands(call) != args + 1 || operand(call, args) != atomic) continue;
            void *address = api.castCreate(kOpcodeBitCast, operand(call, 0), pointer, &kNoName, call);
            if (!loop) {
                void *a[7];
                for (unsigned i = 0; i < args; i++) a[i] = operand(call, i);
                a[0] = address;
                if (compare) {
                    a[1] = api.castCreate(kOpcodeBitCast, a[1], privatePointer, &kNoName, call);
                    a[2] = api.castCreate(kOpcodeBitCast, a[2], i32, &kNoName, call);
                } else a[1] = api.castCreate(kOpcodeBitCast, a[1], i32, &kNoName, call);
                void *result = createCall(intAtomic, intType, a, args, call);
                api.replaceAllUsesWith(call, api.castCreate(kOpcodeBitCast, result, f32, &kNoName, call));
                api.eraseFromParent(call);
                rewritten++;
                continue;
            }
            // add / sub: slot (private) holds the value expected in memory.
            void *block = *(void **)((char *)call + kInstructionParent), *function = *(void **)((char *)block + kBlockParent);
            void *entry = (char *)nextNode((char *)function + kFunctionBlocks) - kBlockNode;
            char *slot = api.userNew(96, 1);
            api.allocaInit(slot, i32, 0, &kNoName, firstInstruction(entry));
            char *initial = api.userNew(96, 1);
            api.loadInst(initial, i32, address, &kNoName, true, call);
            char *first = api.userNew(96, 2);
            api.storeInst(first, initial, slot, call);
            void *tail = api.splitBasicBlock(block, (char *)call + kInstructionNode, &kNoName);  // tail starts at the call
            void *jump = (char *)prevNode((char *)block + kBlockInstructions) - kInstructionNode;      // block's new branch to tail
            void *body = api.splitBasicBlock(block, (char *)jump + kInstructionNode, &kNoName); // body: just that branch
            void *bodyJump = firstInstruction(body);
            char *expected = api.userNew(96, 1);
            api.loadInst(expected, i32, slot, &kNoName, false, bodyJump);
            void *value = api.castCreate(kOpcodeBitCast, expected, f32, &kNoName, bodyJump);
            void *sum = api.binaryCreate(op == 3 ? kOpcodeFAdd : kOpcodeFSub, value, operand(call, 1), &kNoName, bodyJump);
            void *a[7] = {address, slot, api.castCreate(kOpcodeBitCast, sum, i32, &kNoName, bodyJump), operand(call, 2),
                          api.constantIntGet(i32, 0, false), operand(call, 3), operand(call, 4)};
            void *seen = createCall(intAtomic, intType, a, 7, bodyJump);
            void *same = api.cmpCreate(kOpcodeICmp, kPredicateEQ, seen, expected, &kNoName, bodyJump);
            char *branch = api.userNew(96, 3);
            api.condBranchInit(branch, tail, body, same, bodyJump);
            api.eraseFromParent(bodyJump);
            api.replaceAllUsesWith(call, api.castCreate(kOpcodeBitCast, expected, f32, &kNoName, call));
            api.eraseFromParent(call);
            rewritten++;
        }
    }
    return rewritten;
}

// A cube array index below 0 reads the wrong face: the hardware clamps the slice, 8 * index + face, so -1 reads the
// first face of the first cube. WebGPU asks for the nearest layer, so the index is raised to 0 first (a09).
static unsigned clampCubeArrayIndices(void *module) {
    if (disabled("AMD_CUBE_ARRAY_FIX")) return 0;
    static const struct { const char *name; unsigned index; } kForms[] = {
        {"air.sample_texture_cube_array", 3},
        {"air.sample_texture_cube_array_grad", 3},
        {"air.gather_texture_cube_array", 3},
        {"air.sample_depth_cube_array", 4},
        {"air.sample_compare_depth_cube_array", 4},
        {"air.gather_depth_cube_array", 4},
        {"air.gather_compare_depth_cube_array", 4},
    };
    static const char *const kTypes[] = {"f32", "f16", "v4f32", "v4f16", "s.v4i32", "u.v4i32", "s.v4i16", "u.v4i16"};
    enum { kMaxArguments = 15 };
    unsigned clamped = 0;
    for (size_t f = 0; f < sizeof kForms / sizeof kForms[0]; f++)
    for (size_t t = 0; t < sizeof kTypes / sizeof kTypes[0]; t++) {
        char name[64];
        snprintf(name, sizeof name, "%s.%s", kForms[f].name, kTypes[t]);
        void *sample = api.getFunction(module, name, strlen(name));
        if (!sample) continue;
        void *i32 = api.getInt32Ty(api.getContext(sample)), *maxParams[2] = {i32, i32};
        void *maxType = api.functionTypeGet(i32, maxParams, 2, false);
        void *max = api.getOrInsertFunction(module, "air.max.s.i32", strlen("air.max.s.i32"), maxType);
        if (!max || subclassID(max) != subclassID(sample)) return clamped;  // a bitcast: existing declaration of another type
        void *sampleType = *(void **)((char *)sample + kFunctionValueType);
        for (void *use = firstUse(sample); use;) {
            void *call = api.getUser(use);
            use = nextUse(use);
            if (hungOffUses(call) || numOperands(call) <= kForms[f].index + 1 || numOperands(call) > kMaxArguments + 1 ||
                operand(call, numOperands(call) - 1) != sample || typeOf(operand(call, kForms[f].index)) != i32)
                continue;
            // A new call rather than replaceUsesOfWith: a constant index is the same value as other constant operands.
            void *args[kMaxArguments], *maxArgs[2] = {operand(call, kForms[f].index), api.constantIntGet(i32, 0, false)};
            unsigned count = numOperands(call) - 1;
            for (unsigned a = 0; a < count; a++) args[a] = operand(call, a);
            args[kForms[f].index] = createCall(max, maxType, maxArgs, 2, call);
            api.replaceAllUsesWith(call, createCall(sample, sampleType, args, count, call));
            api.eraseFromParent(call);
            clamped++;
        }
    }
    return clamped;
}

// LLVM shrinks a two-valued threadgroup variable to an i1 global, and libAMDIL902 miscompiles zext of its load, so it
// always reads false (a10). Its stores write 0 / 0xFF, so the byte is loaded and compared with 0; and every load of a
// scalar threadgroup variable is made volatile, which keeps libAMDIL902's own later shrinking off it.
static unsigned loadThreadgroupBoolsAsBytes(void *module) {
    if (disabled("AMD_LDS_BOOL_FIX") || !api.getInt1Ty || !api.getInt8Ty) return 0;
    enum { kAddressSpaceThreadgroup = 3, kMaxLoads = 256 };
    void *loads[kMaxLoads];
    unsigned numLoads = 0;
    void *i1 = NULL, *i8 = NULL, *boolPointer = NULL, *bytePointer = NULL, *zero = NULL;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        if (nextNode(blocks) == blocks) continue;  // a declaration
        if (!i1) {
            void *context = api.getContext(function);
            i1 = api.getInt1Ty(context);
            i8 = api.getInt8Ty(context);
            boolPointer = api.pointerTypeGet(i1, kAddressSpaceThreadgroup);
            bytePointer = api.pointerTypeGet(i8, kAddressSpaceThreadgroup);
            zero = api.constantIntGet(i8, 0, false);
        }
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
            if (*(void **)(block + kBlockParent) != function) return 0;
            for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                if (*(void **)(inst + kInstructionParent) != block) return 0;
                if (!isInstruction(inst, kOpcodeLoad) || hungOffUses(inst) || numOperands(inst) != 1 || numLoads == kMaxLoads) continue;
                void *pointer = operand(inst, 0), *type = typeOf(inst);
                if (type == i1 && typeOf(pointer) == boolPointer) {
                    loads[numLoads++] = inst;
                } else if (subclassID(pointer) == kValueGlobalVariable && typeID(type) != kTypeStruct && typeID(type) != kTypeArray &&
                           typeOf(pointer) == api.pointerTypeGet(type, kAddressSpaceThreadgroup) && !isVolatileLoad(inst)) {
                    loads[numLoads++] = inst;  // a scalar threadgroup variable, loaded straight from the global
                }
            }
        }
    }
    for (unsigned l = 0; l < numLoads; l++) {
        void *load = loads[l], *value;
        if (typeOf(load) == i1) {
            void *pointer = api.castCreate(kOpcodeBitCast, operand(load, 0), bytePointer, &kNoName, load);
            void *byte = api.userNew(96, 1);  // sizeof(LoadInst) is 56 in LLVM 5; extra room is harmless
            api.loadInst(byte, i8, pointer, &kNoName, false, load);
            value = api.cmpCreate(kOpcodeICmp, kPredicateNE, byte, zero, &kNoName, load);
        } else {
            value = api.userNew(96, 1);
            api.loadInst(value, typeOf(load), operand(load, 0), &kNoName, true, load);
        }
        api.replaceAllUsesWith(load, value);
        api.eraseFromParent(load);
    }
    return numLoads;
}

// libAMDIL902's air.unpack.snorm2x16 / unorm2x16 are up to 6 / 2 ulp off; GLSL ES 3.0 allows 1 (a12). Each call
// becomes the specification's arithmetic: each half extended, converted and multiplied by 1 / 32767 (1 / 65535), the
// signed one clamped by raising -32768 to -32767 first. The 4x8 forms are within 1 ulp already.
enum { kOpcodeFMul = 16, kOpcodeAShr = 25, kOpcodeAnd = 26, kOpcodeSIToFP = 42 };
static unsigned exactUnpackNorm(void *module) {
    if (disabled("AMD_UNPACK_FIX") || !api.getFloatTy || !api.binaryCreate || !api.constantFP) return 0;
    static const struct { const char *name; unsigned fields, bits; bool isSigned; } kForms[] = {
        {"air.unpack.snorm2x16.v2f32", 2, 16, true},
        {"air.unpack.unorm2x16.v2f32", 2, 16, false},
    };
    unsigned rewritten = 0;
    for (size_t f = 0; f < sizeof kForms / sizeof kForms[0]; f++) {
        void *unpack = api.getFunction(module, kForms[f].name, strlen(kForms[f].name));
        if (!unpack) continue;
        void *context = api.getContext(unpack);
        void *i32 = api.getInt32Ty(context), *f32 = api.getFloatTy(context), *maxParams[2] = {i32, i32};
        void *maxType = api.functionTypeGet(i32, maxParams, 2, false);
        void *max = kForms[f].isSigned ? api.getOrInsertFunction(module, "air.max.s.i32", strlen("air.max.s.i32"), maxType) : NULL;
        if (kForms[f].isSigned && (!max || subclassID(max) != subclassID(unpack))) continue;  // a bitcast: another declaration
        unsigned largest = kForms[f].isSigned ? (1u << (kForms[f].bits - 1)) - 1 : (1u << kForms[f].bits) - 1;
        void *scale = api.constantFP(f32, (double)(1.0f / (float)largest));
        void *lowest = api.constantIntGet(i32, (uint64_t)-(int64_t)largest, true);
        void *mask = api.constantIntGet(i32, (1u << kForms[f].bits) - 1, false);
        for (void *use = firstUse(unpack); use;) {
            void *call = api.getUser(use);
            use = nextUse(use);
            if (!isCall(call, unpack, 2) || typeOf(operand(call, 0)) != i32) continue;
            void *packed = operand(call, 0), *result = api.splat(kForms[f].fields, api.constantFP(f32, 0.0));
            for (unsigned c = 0; c < kForms[f].fields; c++) {
                void *field;
                if (kForms[f].isSigned) {  // the field's top bit to bit 31, then an arithmetic shift down: sign-extended
                    void *up = api.constantIntGet(i32, 32 - kForms[f].bits * (c + 1), false);
                    void *down = api.constantIntGet(i32, 32 - kForms[f].bits, false);
                    field = api.binaryCreate(kOpcodeAShr, api.binaryCreate(kOpcodeShl, packed, up, &kNoName, call), down, &kNoName, call);
                    void *args[2] = {field, lowest};
                    field = api.castCreate(kOpcodeSIToFP, createCall(max, maxType, args, 2, call), f32, &kNoName, call);
                } else {
                    void *shift = api.constantIntGet(i32, kForms[f].bits * c, false);
                    field = api.binaryCreate(kOpcodeAnd, api.binaryCreate(kOpcodeLShr, packed, shift, &kNoName, call), mask, &kNoName, call);
                    field = api.castCreate(kOpcodeUIToFP, field, f32, &kNoName, call);
                }
                void *merged = api.userNew(96, 3);
                api.insertElement(merged, result, api.binaryCreate(kOpcodeFMul, field, scale, &kNoName, call),
                                  api.constantIntGet(i32, c, false), &kNoName, call);
                result = merged;
            }
            api.replaceAllUsesWith(call, result);
            api.eraseFromParent(call);
            rewritten++;
        }
        if (!firstUse(unpack) && api.eraseFunction) api.eraseFunction(unpack);
    }
    return rewritten;
}

// SC keeps small private arrays in VGPRs and loses updates in the M0-relative writes it uses for variable indexes,
// across branches and loop iterations (a13; the IL is right). In arrays of up to 32 scalars or vectors (metal::array's
// too, as ANGLE writes them) each variable-index store becomes one conditional store per element,
// `p[k] = i == k ? v : p[k]`, and each variable-index load a chain of selects (left indexed, SC merged them across the
// constant-index stores). A select between element pointers counts as a variable index. Read-only arrays stay.
enum { kMaxArrayLength = 32, kMaxIndexed = 64, kAllocaAllocatedType = 0x38, kGEPSourceType = 0x38 };
typedef struct { void *access, *array; } IndexedAccess;

static bool isAllocaInstruction(void *v) { return isInstruction(v, kOpcodeAlloca); }

// The [N x T] an array alloca holds: its own type, or the one field of a struct around it (metal::array; *wrapped).
static void *privateArrayType(void *alloca, bool *wrapped) {
    void *type = *(void **)((char *)alloca + kAllocaAllocatedType);
    *wrapped = false;
    if (typeID(type) == kTypeArray) return type;
    if (typeID(type) == kTypeStruct && numContainedTypes(type) == 1 && typeID(elementType(type)) == kTypeArray) {
        *wrapped = true;
        return elementType(type);
    }
    return NULL;
}

// The element pointer &p[k]: (p, 0, k), or (p, 0, 0, k) for a struct around the array.
static void *privateArraySlot(void *array, void *indexType, unsigned k, void *before) {
    bool wrapped;
    privateArrayType(array, &wrapped);
    void *allocated = *(void **)((char *)array + kAllocaAllocatedType), *zero = api.constantIntGet(indexType, 0, false);
    void *element = api.constantIntGet(indexType, k, false);
    void *field = wrapped ? api.constantIntGet(api.getInt32Ty(api.getContext(before)), 0, false) : NULL;
    void *indices[3] = {zero, wrapped ? field : element, element};
    return api.gepCreate(allocated, array, (ArrayRef){indices, wrapped ? 3 : 2}, &kNoName, before);
}

// The array alloca a store's pointer addresses, and the element index: a constant (*constant) or a value (*index).
static void *storedArrayElement(void *pointer, void *i64, void **index, int *constant, void *before) {
    *index = NULL;
    *constant = -1;
    if (isInstruction(pointer, kOpcodeGEP) && !hungOffUses(pointer) && (numOperands(pointer) == 3 || numOperands(pointer) == 4)) {
        unsigned n = numOperands(pointer);
        void *array = operand(pointer, 0), *zero = operand(pointer, 1), *element = operand(pointer, n - 1);
        if (!isAllocaInstruction(array) || zero != api.constantIntGet(typeOf(zero), 0, false)) return NULL;
        bool wrapped;
        void *type = privateArrayType(array, &wrapped);
        if (!type || wrapped != (n == 4) || arrayLength(type) > kMaxArrayLength ||
            *(void **)((char *)pointer + kGEPSourceType) != *(void **)((char *)array + kAllocaAllocatedType))
            return NULL;
        if (wrapped && operand(pointer, 2) != api.constantIntGet(typeOf(operand(pointer, 2)), 0, false)) return NULL;
        unsigned elementKind = typeID(elementType(type));  // Type::TypeID: half 1, float 2, double 3, integer 11, vector 16
        if (elementKind != 1 && elementKind != 2 && elementKind != 3 && elementKind != 11 && elementKind != 16) return NULL;
        for (unsigned k = 0; k < arrayLength(type); k++)
            if (element == api.constantIntGet(typeOf(element), k, false)) { *constant = (int)k; return array; }
        *index = element;
        return array;
    }
    if (isInstruction(pointer, kOpcodeSelect) && !hungOffUses(pointer) && numOperands(pointer) == 3 && i64) {
        void *a, *b;
        int ka, kb;
        void *arrayA = storedArrayElement(operand(pointer, 1), i64, &a, &ka, NULL);
        void *arrayB = storedArrayElement(operand(pointer, 2), i64, &b, &kb, NULL);
        if (!arrayA || arrayA != arrayB || ka < 0 || kb < 0) return NULL;
        if (before) {  // the index the select picks
            char *pick = api.userNew(96, 3);
            api.selectInit(pick, operand(pointer, 0), api.constantIntGet(i64, ka, false), api.constantIntGet(i64, kb, false), &kNoName,
                           before);
            *index = pick;
        } else {
            *index = pointer;  // just classifying
        }
        return arrayA;
    }
    return NULL;
}

// libAMDIL902 follows each 64-bit number to all its uses, since it could be an address, along every path again: 8 stores and 32 loads at variable indexes
// of a `ulong t[20]`, each with the 20 accesses below, kept it busy forever (a46). Numbers in pairs of words it leaves alone.
typedef struct { void *type, *slotType; } SlotAccess;  // slotType: NULL if the elements are read and written as what they are
static bool makesPointersOfNumbers(char *function) {
    char *blocks = function + kFunctionBlocks;
    for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
        char *insts = bn - kBlockNode + kBlockInstructions;
        for (char *in = nextNode(insts); in != insts; in = nextNode(in)) if (isInstruction(in - kInstructionNode, kOpcodeIntToPtr)) return true;
    }
    return false;
}
static SlotAccess slotAccessFor(void *element, void *context, bool keepsNumbersWhole) {
    if (element != api.getInt64Ty(context) || keepsNumbersWhole || !api.vectorTypeGet || !api.castCreate) return (SlotAccess){element, NULL};
    void *pair = api.vectorTypeGet(api.getInt32Ty(context), 2);
    return (SlotAccess){pair, api.pointerTypeGet(pair, 0)};
}
static void *as(void *type, void *value, void *before) {
    return type && typeOf(value) != type ? api.castCreate(kOpcodeBitCast, value, type, &kNoName, before) : value;
}

static void *wideLane(void *vector, void *index, void *before);
static void *elementRead(void *value, void *element, void *before) {  // put together from its words: cast back whole, `& 255` of it crashed libAMDIL902
    enum { kLow, kHigh, kWordBits = 32 };
    if (typeOf(value) == element) return value;
    void *i32 = api.getInt32Ty(api.getContext(before));
    void *low = api.castCreate(kOpcodeZExt, wideLane(value, api.constantIntGet(i32, kLow, false), before), element, &kNoName, before);
    void *high = api.castCreate(kOpcodeZExt, wideLane(value, api.constantIntGet(i32, kHigh, false), before), element, &kNoName, before);
    void *raised = api.binaryCreate(kOpcodeShl, high, api.constantIntGet(element, kWordBits, false), &kNoName, before);
    return api.binaryCreate(kOpcodeOr, raised, low, &kNoName, before);
}

static unsigned privateArrayIndexedStores(void *module) {
    if (disabled("AMD_PRIVATE_STORE_FIX") || !api.gepCreate || !api.selectInit) return 0;
    unsigned rewritten = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return rewritten;  // layout mismatch: leave the module alone
        if (nextNode(blocks) == blocks) continue;
        void *context = api.getContext(function), *i64 = api.getInt64Ty(context);
        IndexedAccess stores[kMaxIndexed], loads[kMaxIndexed];
        unsigned numStores = 0, numLoads = 0;
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
            if (*(void **)(block + kBlockParent) != function) return rewritten;
            for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                if (*(void **)(inst + kInstructionParent) != block) return rewritten;
                bool store = isInstruction(inst, kOpcodeStore) && !hungOffUses(inst) && numOperands(inst) == 2;
                bool load = isInstruction(inst, kOpcodeLoad) && !hungOffUses(inst) && numOperands(inst) == 1 && !isVolatileLoad(inst);
                if (!store && !load) continue;
                void *index;
                int constant;
                void *array = storedArrayElement(operand(inst, store ? 1 : 0), i64, &index, &constant, NULL);
                if (!array || !index) continue;
                if (store && numStores < kMaxIndexed) stores[numStores++] = (IndexedAccess){inst, array};
                if (load && numLoads < kMaxIndexed) loads[numLoads++] = (IndexedAccess){inst, array};
            }
        }
        const bool keepsNumbersWhole = makesPointersOfNumbers(function);
        // The arrays written at a variable index: all their variable-index accesses become constant-index ones.
        void *arrays[kMaxIndexed];
        unsigned numArrays = 0;
        for (unsigned s = 0; s < numStores; s++) {
            unsigned a = 0;
            while (a < numArrays && arrays[a] != stores[s].array) a++;
            if (a == numArrays) arrays[numArrays++] = stores[s].array;
        }
        for (unsigned s = 0; s < numStores; s++) {
            void *store = stores[s].access, *array = stores[s].array, *value = operand(store, 0);
            bool wrapped;
            void *type = privateArrayType(array, &wrapped), *element = elementType(type);
            void *index;
            int constant;
            storedArrayElement(operand(store, 1), i64, &index, &constant, store);  // builds the select of indexes if needed
            if (!index) continue;
            void *indexType = typeOf(index);
            const SlotAccess access = slotAccessFor(element, context, keepsNumbersWhole);
            value = as(access.type, value, store);
            for (unsigned k = 0; k < arrayLength(type); k++) {  // p[k] = i == k ? v : p[k]
                void *slot = as(access.slotType, privateArraySlot(array, indexType, k, store), store);
                char *old = api.userNew(96, 1);
                api.loadInst(old, access.type, slot, &kNoName, false, store);
                void *hit = api.cmpCreate(kOpcodeICmp, kPredicateEQ, index, api.constantIntGet(indexType, k, false), &kNoName, store);
                char *merged = api.userNew(96, 3);
                api.selectInit(merged, hit, value, old, &kNoName, store);
                char *write = api.userNew(96, 2);
                api.storeInst(write, merged, slot, store);
            }
            api.eraseFromParent(store);
            rewritten++;
        }
        for (unsigned l = 0; l < numLoads; l++) {
            void *load = loads[l].access, *array = loads[l].array;
            unsigned a = 0;
            while (a < numArrays && arrays[a] != array) a++;
            if (a == numArrays) continue;  // only read at variable indexes: SC handles that
            bool wrapped;
            void *type = privateArrayType(array, &wrapped), *element = elementType(type);
            if (typeOf(load) != element) continue;
            void *index;
            int constant;
            storedArrayElement(operand(load, 0), i64, &index, &constant, load);
            if (!index) continue;
            void *indexType = typeOf(index), *value = NULL;
            const SlotAccess access = slotAccessFor(element, context, keepsNumbersWhole);
            for (unsigned k = 0; k < arrayLength(type); k++) {  // v = p[0]; v = i == k ? p[k] : v
                void *slot = as(access.slotType, privateArraySlot(array, indexType, k, load), load);
                char *read = api.userNew(96, 1);
                api.loadInst(read, access.type, slot, &kNoName, false, load);
                if (!value) {
                    value = read;
                    continue;
                }
                void *hit = api.cmpCreate(kOpcodeICmp, kPredicateEQ, index, api.constantIntGet(indexType, k, false), &kNoName, load);
                char *merged = api.userNew(96, 3);
                api.selectInit(merged, hit, read, value, &kNoName, load);
                value = merged;
            }
            api.replaceAllUsesWith(load, elementRead(value, element, load));
            api.eraseFromParent(load);
            rewritten++;
        }
    }
    return rewritten;
}

// SC lowers usub_sat / uadd_sat whose second operand it knows is 0 to a float clamp, `v_max_f32 x, x clamp` (a14).
// Every air.add_sat.u / sub_sat.u call becomes arithmetic with nothing for SC to fold:
//   add_sat(a, b) = a + b < a ? ~0 : a + b        sub_sat(a, b) = a < b ? 0 : a - b
enum { kPredicateULT = 36, kTypeInteger = 11 };
static unsigned plainSaturatingAddSub(void *module) {
    if (disabled("AMD_SATURATE_FIX") || !api.binaryCreate || !api.selectInit || !api.splat) return 0;
    static const char *const kOps[] = {"add", "sub"}, *const kTypes[] = {"i8", "i16", "i32", "i64"}, *const kWidths[] = {"", "v2", "v3", "v4"};
    unsigned rewritten = 0;
    for (int o = 0; o < 2; o++)
        for (int w = 0; w < 4; w++)
            for (int t = 0; t < 4; t++) {
                char name[48];
                snprintf(name, sizeof name, "air.%s_sat.u.%s%s", kOps[o], kWidths[w], kTypes[t]);
                void *function = api.getFunction(module, name, strlen(name));
                if (!function) continue;
                for (void *use = firstUse(function); use;) {
                    void *call = api.getUser(use);
                    use = nextUse(use);
                    if (!isCall(call, function, 3)) continue;
                    void *a = operand(call, 0), *b = operand(call, 1), *type = typeOf(a);
                    if (typeOf(b) != type || typeOf(call) != type) continue;
                    bool vector = typeID(type) == kTypeVector;
                    void *element = vector ? elementType(type) : type;
                    if (typeID(element) != kTypeInteger) continue;
                    void *limit = api.constantIntGet(element, o == 0 ? ~0ull : 0, false);  // ~0 is truncated to the width
                    if (vector) limit = api.splat((unsigned)arrayLength(type), limit);
                    void *value = api.binaryCreate(o == 0 ? kOpcodeAdd : kOpcodeSub, a, b, &kNoName, call);
                    void *clamped = o == 0 ? api.cmpCreate(kOpcodeICmp, kPredicateULT, value, a, &kNoName, call)
                                           : api.cmpCreate(kOpcodeICmp, kPredicateULT, a, b, &kNoName, call);
                    char *result = api.userNew(96, 3);
                    api.selectInit(result, clamped, limit, value, &kNoName, call);
                    api.replaceAllUsesWith(call, result);
                    api.eraseFromParent(call);
                    rewritten++;
                }
            }
    return rewritten;
}

// SC widens a signed 8- or 16-bit add_sat / sub_sat to 64 bits with zeros above bit 31: long(addsat(char(-28), char(0))) came out
// 0xffffffe4 (i108). The sum is made without it, and where it overflows the limit on a's side is taken, SMAX ^ (a >> (width - 1)).
enum { kPredicateSLT = 40 };
static unsigned plainSignedSaturation(void *module) {
    if (disabled("AMD_SIGNED_SATURATE_FIX") || !api.binaryCreate || !api.selectInit || !api.splat) return 0;
    static const char *const kOps[] = {"add", "sub"}, *const kWidths[] = {"", "v2", "v3", "v4"};
    unsigned rewritten = 0;
    for (int subtracts = 0; subtracts < 2; subtracts++)
        for (int w = 0; w < 4; w++)
            for (unsigned bits = 8; bits <= 16; bits += 8) {
                char name[48];
                snprintf(name, sizeof name, "air.%s_sat.s.%si%u", kOps[subtracts], kWidths[w], bits);
                void *function = api.getFunction(module, name, strlen(name));
                if (!function) continue;
                for (void *use = firstUse(function); use;) {
                    void *call = api.getUser(use);
                    use = nextUse(use);
                    if (!isCall(call, function, 3)) continue;
                    void *a = operand(call, 0), *b = operand(call, 1), *type = typeOf(a);
                    if (typeOf(b) != type || typeOf(call) != type) continue;
                    bool vector = typeID(type) == kTypeVector;
                    void *element = vector ? elementType(type) : type;
                    if (typeID(element) != kTypeInteger) continue;
                    unsigned lanes = vector ? (unsigned)arrayLength(type) : 1;
                    void *zero = api.constantIntGet(element, 0, false), *highest = api.constantIntGet(element, (1ull << (bits - 1)) - 1, false),
                         *signBit = api.constantIntGet(element, bits - 1, false);
                    if (vector) zero = api.splat(lanes, zero), highest = api.splat(lanes, highest), signBit = api.splat(lanes, signBit);
                    void *plain = api.binaryCreate(subtracts ? kOpcodeSub : kOpcodeAdd, a, b, &kNoName, call);
                    // An overflow: the result's sign isn't a's, though b pulls the other way (a sum of equal signs, a difference of unequal ones)
                    void *changed = api.binaryCreate(kOpcodeXor, a, plain, &kNoName, call);
                    void *other = api.binaryCreate(kOpcodeXor, b, subtracts ? a : plain, &kNoName, call);
                    void *overflow = api.cmpCreate(kOpcodeICmp, kPredicateSLT, api.binaryCreate(kOpcodeAnd, changed, other, &kNoName, call), zero, &kNoName, call);
                    void *limit = api.binaryCreate(kOpcodeXor, api.binaryCreate(kOpcodeAShr, a, signBit, &kNoName, call), highest, &kNoName, call);
                    char *result = api.userNew(96, 3);
                    api.selectInit(result, overflow, limit, plain, &kNoName, call);
                    api.replaceAllUsesWith(call, result);
                    api.eraseFromParent(call);
                    rewritten++;
                }
            }
    return rewritten;
}

// The library's pack_float_to_snorm10a2 and its half version put a negative value's sign bits over the fields above it (i111). Each field
// is packed on its own, and only its bits are kept.
static unsigned packSignedFields(void *module) {
    if (disabled("AMD_SNORM_PACK_FIX") || !api.binaryCreate || !api.constantFP || !api.splat) return 0;
    static const char *const kNames[] = {"air.pack.snorm.rgb10a2.v4f32", "air.pack.snorm.rgb10a2.v4f16"};
    static const uint32_t kFieldBits[4] = {0x3ff, 0x3ffu << 10, 0x3ffu << 20, 3u << 30};
    enum { kMaxPacks = 256, kCombine = 27 };
    unsigned rewritten = 0;
    for (int n = 0; n < 2; n++) {
        void *function = api.getFunction(module, kNames[n], strlen(kNames[n])), *packs[kMaxPacks];
        if (!function) continue;
        calls(function, packs, kMaxPacks);  // all of them first: the new calls use the function too
        for (int i = 0; i < kMaxPacks && packs[i]; i++) {
            void *call = packs[i];
            if (!isCall(call, function, 2)) continue;
            void *colour = operand(call, 0), *type = typeOf(colour), *packed = typeOf(call), *functionType = api.functionTypeGet(packed, &type, 1, false);
            void *nothing = api.splat(4, api.constantFP(elementType(type), 0)), *result = NULL;
            for (int k = 0; k < 4; k++) {
                void *index = api.constantIntGet(packed, k, false);
                char *channel = api.userNew(96, 2), *alone = api.userNew(96, 3);
                api.extractElement(channel, colour, index, &kNoName, call);
                api.insertElement(alone, nothing, channel, index, &kNoName, call);
                void *argument = alone;
                void *field = api.binaryCreate(kOpcodeAnd, createCall(function, functionType, &argument, 1, call),
                                               api.constantIntGet(packed, kFieldBits[k], false), &kNoName, call);
                result = result ? api.binaryCreate(kCombine, result, field, &kNoName, call) : field;
            }
            api.replaceAllUsesWith(call, result);
            api.eraseFromParent(call);
            rewritten++;
        }
    }
    return rewritten;
}

// libAMDIL902 computes the tanh of a half in a way that overflows from |x| = 44 on: NaN instead of 1 (a41). In halves tanh is 1
// from 5 on, so the argument is kept within a limit well between the two.
static const double kTanhLimit = 10;
static void *keptWithin(double limit, void *value, void *before) {  // vectors lane by lane; NaN stays NaN
    void *type = typeOf(value), *most = api.constantFP(type, limit), *least = api.constantFP(type, -limit);
    char *notAbove = api.userNew(96, 3), *notBelow = api.userNew(96, 3);
    api.selectInit(notAbove, api.cmpCreate(kOpcodeFCmp, kPredicateOGT, value, most, &kNoName, before), most, value, &kNoName, before);
    api.selectInit(notBelow, api.cmpCreate(kOpcodeFCmp, kPredicateOLT, notAbove, least, &kNoName, before), least, notAbove, &kNoName, before);
    return notBelow;
}
static unsigned halfTanhsInRange(void *module) {
    if (disabled("AMD_HALF_TANH_FIX") || !api.constantFP || !api.selectInit) return 0;
    static const char *const kNames[] = {"air.tanh.f16", "air.tanh.v2f16", "air.tanh.v3f16", "air.tanh.v4f16"};
    unsigned rewritten = 0;
    for (int n = 0; n < 4; n++) {
        void *function = api.getFunction(module, kNames[n], strlen(kNames[n]));
        if (!function) continue;
        for (void *use = firstUse(function); use;) {
            void *call = api.getUser(use);
            use = nextUse(use);
            if (!isCall(call, function, 2)) continue;
            void *argument = operand(call, 0);
            api.replaceUsesOfWith(call, argument, keptWithin(kTanhLimit, argument, call));
            rewritten++;
        }
    }
    return rewritten;
}

// SC folds bitalign by a multiple of 8 the wrong way when it knows both operands: rotate(37u, 24u) came out 0x2500
// (a14). air.rotate becomes (x << m) | (x >> ((width - m) & (width - 1))), m = n & (width - 1). Rotates that can't meet
// the bug stay calls (of 0 or ~0, or by a constant that isn't a nonzero multiple of 8): as shifts folded to constants
// they could leave an i64 setcc that no select pattern takes.
static bool constantIntValue(void *v, uint64_t *value);
static unsigned rotatesAsShifts(void *module) {
    if (disabled("AMD_ROTATE_FIX") || !api.binaryCreate || !api.splat) return 0;
    static const char *const kTypes[] = {"i8", "i16", "i32", "i64"}, *const kWidths[] = {"", "v2", "v3", "v4"};
    static const unsigned kBits[] = {8, 16, 32, 64};
    unsigned rewritten = 0;
    for (int w = 0; w < 4; w++)
        for (int t = 0; t < 4; t++) {
            char name[48];
            snprintf(name, sizeof name, "air.rotate.%s%s", kWidths[w], kTypes[t]);
            void *function = api.getFunction(module, name, strlen(name));
            if (!function) continue;
            for (void *use = firstUse(function); use;) {
                void *call = api.getUser(use);
                use = nextUse(use);
                if (!isCall(call, function, 3)) continue;
                void *x = operand(call, 0), *n = operand(call, 1), *type = typeOf(x);
                if (typeOf(n) != type || typeOf(call) != type) continue;
                uint64_t cx, cn, all = kBits[t] == 64 ? ~0ull : (1ull << kBits[t]) - 1;
                if (constantIntValue(x, &cx) && ((cx & all) == 0 || (cx & all) == all)) continue;  // the same whatever n is
                if (constantIntValue(n, &cn) && ((cn & (kBits[t] - 1)) == 0 || (cn & (kBits[t] - 1)) % 8)) continue;
                bool vector = typeID(type) == kTypeVector;
                void *element = vector ? elementType(type) : type;
                if (typeID(element) != kTypeInteger) continue;
                void *mask = api.constantIntGet(element, kBits[t] - 1, false), *width = api.constantIntGet(element, kBits[t], false);
                if (vector) {
                    mask = api.splat((unsigned)arrayLength(type), mask);
                    width = api.splat((unsigned)arrayLength(type), width);
                }
                void *m = api.binaryCreate(kOpcodeAnd, n, mask, &kNoName, call);
                void *back = api.binaryCreate(kOpcodeAnd, api.binaryCreate(kOpcodeSub, width, m, &kNoName, call), mask, &kNoName, call);
                void *left = api.binaryCreate(kOpcodeShl, x, m, &kNoName, call);
                void *right = api.binaryCreate(kOpcodeLShr, x, back, &kNoName, call);
                api.replaceAllUsesWith(call, api.binaryCreate(kOpcodeOr, left, right, &kNoName, call));
                api.eraseFromParent(call);
                rewritten++;
            }
        }
    return rewritten;
}

// libAMDIL902 treats booleans as 0 / 1 when it simplifies (`(x & 1) != 0` becomes `x & 1`, whose `& 1` it then drops
// where only bit 0 is said to matter), but its branches test the whole register: `odd(x) || c` branched on `x | c`
// (a15, a25, a31). Its optimizer doesn't look into air.extract_bits, so single-bit tests go through it: `(x & 2^k)`
// against 0; `((x & 1) & y) != 0`; masks from a loop counter, which become one bit once a loop is unrolled (as two
// 16-bit halves); phis of such ands; 8- and 16-bit single-bit ands (zero-extended); switches on low bits
// (`extract_bits(x, 0, w)`); and a single bit compared with a bool. The constant mask may be either operand.
enum { kOpcodeICmpPredicateMask = 0x3f };
static bool containsCounter(void *v, int depth);  // below, with the opcodes it needs
static bool singleBitPhi(void *v, void *i32, unsigned *bit);
static void *narrowSingleBit(void *masked, void *i32, void *extract, void *extractType, void *before);
static bool maskedSwitch(void *term, void *i32, void **x, unsigned *bits);
static bool bitAgainstBool(void *cmp, void *i32, void **user, void **bitAnd);
static void *anyOperand(void *user, unsigned i);
// ConstantInt's APInt: BitWidth @0x20, the value @0x18 (inline up to 64 bits)
static unsigned apIntBitWidth(void *constantInt) { return *(uint32_t *)((char *)constantInt + 0x20); }
static uint64_t apIntInlineValue(void *constantInt) { return *(uint64_t *)((char *)constantInt + 0x18); }
static unsigned icmpPredicate(void *icmp) { return subclassData(icmp) & kOpcodeICmpPredicateMask; }
static bool constantIntValue(void *v, uint64_t *value) {
    if (subclassID(v) != kValueConstantInt || typeID(typeOf(v)) != kTypeInteger) return false;
    if (apIntBitWidth(v) > 64) return false;
    *value = apIntInlineValue(v);
    return true;
}
static unsigned singleBitTestsAsExtracts(void *module, void *function, void *i32) {
    unsigned rewritten = 0;
    void *extract = NULL, *extractType = NULL;
    char *blocks = (char *)function + kFunctionBlocks;
    for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
        char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
        for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
            char *inst = in - kInstructionNode;
            if (!isInstruction(inst, kOpcodeICmp) || hungOffUses(inst) || numOperands(inst) != 2) continue;
            unsigned predicate = icmpPredicate(inst);
            uint64_t zero, mask;
            void *masked = operand(inst, 0);
            unsigned bit;
            void *bitUser, *bitAnd;
            if ((predicate == kPredicateEQ || predicate == kPredicateNE) && typeOf(masked) == i32 &&
                bitAgainstBool(inst, i32, &bitUser, &bitAnd)) {  // a single bit against a bool: protect its `y & 1`
                if (!extract) {
                    void *params[3] = {i32, i32, i32};
                    extractType = api.functionTypeGet(i32, params, 3, false);
                    extract = api.getOrInsertFunction(module, "air.extract_bits.u.i32", strlen("air.extract_bits.u.i32"), extractType);
                    if (!extract || subclassID(extract) != kValueFunction) return rewritten;  // a bitcast: another declaration
                }
                uint64_t one;
                unsigned k1 = constantIntValue(operand(bitAnd, 1), &one) && one == 1 ? 1 : 0;
                void *args[3] = {operand(bitAnd, 1 - k1), api.constantIntGet(i32, 0, false), api.constantIntGet(i32, 1, false)};
                api.replaceUsesOfWith(bitUser, bitAnd, createCall(extract, extractType, args, 3, bitUser));
                rewritten++;
                continue;
            }
            if ((predicate == kPredicateEQ || predicate == kPredicateNE) && constantIntValue(operand(inst, 1), &zero) && !zero &&
                singleBitPhi(masked, i32, &bit)) {
                if (!extract) {
                    void *params[3] = {i32, i32, i32};
                    extractType = api.functionTypeGet(i32, params, 3, false);
                    extract = api.getOrInsertFunction(module, "air.extract_bits.u.i32", strlen("air.extract_bits.u.i32"), extractType);
                    if (!extract || subclassID(extract) != kValueFunction) return rewritten;  // a bitcast: another declaration
                }
                for (unsigned i = 0; i < numOperands(masked); i++) {
                    void *x = anyOperand(masked, i);
                    if (!isInstruction(x, kOpcodeAnd)) continue;  // the same and on two edges: replaced already
                    void *after = (char *)nextNode((char *)x + kInstructionNode) - kInstructionNode;
                    void *args[3] = {operand(x, 0), api.constantIntGet(i32, bit, false), api.constantIntGet(i32, 1, false)};
                    api.replaceUsesOfWith(masked, x, createCall(extract, extractType, args, 3, after));
                }
                rewritten++;
                continue;
            }
            if ((predicate != kPredicateEQ && predicate != kPredicateNE) || !constantIntValue(operand(inst, 1), &zero) || zero ||
                !isInstruction(masked, kOpcodeAnd) || hungOffUses(masked) || numOperands(masked) != 2)
                continue;
            if (typeOf(masked) != i32) {  // `(x & 2^k) != 0` on 8 or 16 bits
                if (!narrowSingleBit(masked, i32, NULL, NULL, NULL)) continue;
                if (!extract) {
                    void *params[3] = {i32, i32, i32};
                    extractType = api.functionTypeGet(i32, params, 3, false);
                    extract = api.getOrInsertFunction(module, "air.extract_bits.u.i32", strlen("air.extract_bits.u.i32"), extractType);
                    if (!extract || subclassID(extract) != kValueFunction) return rewritten;  // a bitcast: another declaration
                }
                api.replaceUsesOfWith(inst, masked, narrowSingleBit(masked, i32, extract, extractType, inst));
                rewritten++;
                continue;
            }
            unsigned maskOperand = constantIntValue(operand(masked, 1), &mask) ? 1 : constantIntValue(operand(masked, 0), &mask) ? 0 : 2;
            bool constantMask = maskOperand != 2;
            if ((!constantMask || !mask || (mask & (mask - 1))) && containsCounter(masked, 0)) {
                // a loop counter in the and: the whole value through extract_bits, so no single bit of it is taken
                // for a boolean once the loop is unrolled and the counter is a constant
                if (!extract) {
                    void *params[3] = {i32, i32, i32};
                    extractType = api.functionTypeGet(i32, params, 3, false);
                    extract = api.getOrInsertFunction(module, "air.extract_bits.u.i32", strlen("air.extract_bits.u.i32"), extractType);
                    if (!extract || subclassID(extract) != kValueFunction) return rewritten;  // a bitcast: another declaration
                }
                void *lo[3] = {masked, api.constantIntGet(i32, 0, false), api.constantIntGet(i32, 16, false)};
                void *hi[3] = {masked, api.constantIntGet(i32, 16, false), api.constantIntGet(i32, 16, false)};
                void *whole = api.binaryCreate(kOpcodeOrBits, createCall(extract, extractType, lo, 3, inst),
                                               createCall(extract, extractType, hi, 3, inst), &kNoName, inst);
                api.replaceUsesOfWith(inst, masked, whole);
                rewritten++;
                continue;
            }
            if (!constantMask) {
                // `((x & 1) & y) != 0` with y not a constant (the front end makes `((x * x) << s) & 3` that): the bit of
                // x & 1 goes through extract_bits too, so the `& 1` can't be dropped (a loop exit came out wrong).
                for (unsigned k = 0; k < 2; k++) {
                    void *bit = operand(masked, k);
                    uint64_t one;
                    if (!isInstruction(bit, kOpcodeAnd) || hungOffUses(bit) || numOperands(bit) != 2 || typeOf(bit) != i32 ||
                        !constantIntValue(operand(bit, 1), &one) || one != 1)
                        continue;
                    if (!extract) {
                        void *params[3] = {i32, i32, i32};
                        extractType = api.functionTypeGet(i32, params, 3, false);
                        extract = api.getOrInsertFunction(module, "air.extract_bits.u.i32", strlen("air.extract_bits.u.i32"), extractType);
                        if (!extract || subclassID(extract) != kValueFunction) return rewritten;  // a bitcast: another declaration
                    }
                    void *args[3] = {operand(bit, 0), api.constantIntGet(i32, 0, false), api.constantIntGet(i32, 1, false)};
                    api.replaceUsesOfWith(masked, bit, createCall(extract, extractType, args, 3, masked));
                    rewritten++;
                    break;
                }
                continue;
            }
            if (!mask || (mask & (mask - 1)) || mask > 0xffffffffu) continue;
            if (!extract) {
                void *params[3] = {i32, i32, i32};
                extractType = api.functionTypeGet(i32, params, 3, false);
                extract = api.getOrInsertFunction(module, "air.extract_bits.u.i32", strlen("air.extract_bits.u.i32"), extractType);
                if (!extract || subclassID(extract) != kValueFunction) return rewritten;  // a bitcast: another declaration
            }
            void *args[3] = {operand(masked, 1 - maskOperand), api.constantIntGet(i32, (uint64_t)__builtin_ctzll(mask), false), api.constantIntGet(i32, 1, false)};
            api.replaceUsesOfWith(inst, masked, createCall(extract, extractType, args, 3, inst));
            rewritten++;
        }
        char *lastNode = prevNode(insts);  // the block's terminator: a switch on low bits of a value
        void *x;
        unsigned bits;
        if (lastNode != insts && maskedSwitch(lastNode - kInstructionNode, i32, &x, &bits)) {
            char *term = lastNode - kInstructionNode;
            if (!extract) {
                void *params[3] = {i32, i32, i32};
                extractType = api.functionTypeGet(i32, params, 3, false);
                extract = api.getOrInsertFunction(module, "air.extract_bits.u.i32", strlen("air.extract_bits.u.i32"), extractType);
                if (!extract || subclassID(extract) != kValueFunction) return rewritten;  // a bitcast: another declaration
            }
            void *args[3] = {typeOf(x) == i32 ? x : api.castCreate(kOpcodeZExt, x, i32, &kNoName, term), api.constantIntGet(i32, 0, false),
                             api.constantIntGet(i32, bits, false)};
            api.replaceUsesOfWith(term, anyOperand(term, 0), createCall(extract, extractType, args, 3, term));
            rewritten++;
        }
    }
    return rewritten;
}

// libAMDIL902 doesn't shift and mask the lanes of a vector bitcast to narrower integer lanes (`as_type<uchar4>(ushort2)`)
// into place, so lane 1's other byte leaked into neighbouring elements (a18); such bitcasts are built lane by lane. Its
// DAG combiner also makes that bitcast out of `trunc (extractelement v, k)` with k >= 1 and reads the wrong bits (a29),
// so lanes of wide lane 1 and up go through air.extract_bits, which the combiner doesn't look into.
enum { kOpcodeExtractElement = 59, kLaneOpTrunc = 36 };
static unsigned intBits(void *type) { return typeSubclassData(type); }
static unsigned pointerAddressSpace(void *pointerType) { return typeSubclassData(pointerType); }
// `trunc (extractelement v, k)` to a narrower integer (not a bool), k a constant >= 1, v a vector of integers up to 32 bits.
static bool laneTrunc(void *cut) {
    void *lane = operand(cut, 0), *narrow = typeOf(cut);
    uint64_t k;
    if (!isInstruction(lane, kOpcodeExtractElement) || hungOffUses(lane) || numOperands(lane) != 2) return false;
    void *vector = typeOf(operand(lane, 0)), *wide = typeOf(lane);
    if (typeID(vector) != kTypeVector || typeID(wide) != kTypeInteger || typeID(narrow) != kTypeInteger) return false;
    if (!constantIntValue(operand(lane, 1), &k) || k == 0) return false;
    return intBits(wide) <= 32 && intBits(narrow) > 1 && intBits(narrow) < intBits(wide);
}
// bits [offset, offset + count) of an integer lane up to 32 bits, as an i32 the DAG combiner can't see through.
static void *laneBits(void *extract, void *extractType, void *lane, unsigned offset, unsigned count, void *i32, void *before) {
    void *wide = intBits(typeOf(lane)) < 32 ? api.castCreate(kOpcodeZExt, lane, i32, &kNoName, before) : lane;
    void *args[3] = {wide, api.constantIntGet(i32, offset, false), api.constantIntGet(i32, count, false)};
    return createCall(extract, extractType, args, 3, before);
}
static unsigned bitcastLaneExtracts(void *module) {
    if (disabled("AMD_BITCAST_LANE_FIX") || !api.binaryCreate || !api.castCreate || !api.undefGet) return 0;
    enum { kMax = 512 };
    void *found[kMax], *truncs[kMax];
    unsigned count = 0, numTruncs = 0, rewritten = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
            if (*(void **)(block + kBlockParent) != function) return 0;
            for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                if (*(void **)(inst + kInstructionParent) != block) return 0;
                if (isInstruction(inst, kLaneOpTrunc) && !hungOffUses(inst) && numOperands(inst) == 1 && numTruncs < kMax &&
                    laneTrunc(inst)) {
                    truncs[numTruncs++] = inst;
                    continue;
                }
                if (!isInstruction(inst, kOpcodeBitCast) || hungOffUses(inst) || numOperands(inst) != 1 || count == kMax) continue;
                void *to = typeOf(inst), *from = typeOf(operand(inst, 0));
                if (typeID(to) != kTypeVector || typeID(from) != kTypeVector) continue;
                void *narrow = elementType(to), *wide = elementType(from);
                if (typeID(narrow) != kTypeInteger || typeID(wide) != kTypeInteger) continue;
                unsigned narrowBits = intBits(narrow), wideBits = intBits(wide);
                if (wideBits <= narrowBits || wideBits > 32 || wideBits % narrowBits || arrayLength(to) > 16) continue;
                found[count++] = inst;
            }
        }
    }
    if (!count && !numTruncs) return 0;
    void *i32 = api.getInt32Ty(api.getContext(count ? found[0] : truncs[0]));
    void *params[3] = {i32, i32, i32};
    void *extractType = api.functionTypeGet(i32, params, 3, false);
    void *extract = api.getOrInsertFunction(module, "air.extract_bits.u.i32", strlen("air.extract_bits.u.i32"), extractType);
    if (extract && subclassID(extract) != kValueFunction) extract = NULL;  // a bitcast: another declaration
    for (unsigned c = 0; c < count; c++) {
        void *cast = found[c], *source = operand(cast, 0), *to = typeOf(cast), *narrow = elementType(to);
        void *wide = elementType(typeOf(source));
        unsigned narrowBits = intBits(narrow), ratio = intBits(wide) / narrowBits, lanes = (unsigned)arrayLength(to);
        void *vector = api.undefGet(to);
        for (unsigned k = 0; k < lanes; k++) {
            char *lane = api.userNew(96, 2);
            api.extractElement(lane, source, api.constantIntGet(i32, k / ratio, false), &kNoName, cast);
            void *value = lane;
            if (k / ratio && extract) {
                value = laneBits(extract, extractType, lane, (k % ratio) * narrowBits, narrowBits, i32, cast);
            } else if (k % ratio) {
                value = api.binaryCreate(kOpcodeLShr, value, api.constantIntGet(wide, (k % ratio) * narrowBits, false), &kNoName, cast);
            }
            value = api.castCreate(kLaneOpTrunc, value, narrow, &kNoName, cast);
            char *merged = api.userNew(96, 3);
            api.insertElement(merged, vector, value, api.constantIntGet(i32, k, false), &kNoName, cast);
            vector = merged;
        }
        api.replaceAllUsesWith(cast, vector);
        rewritten++;
    }
    for (unsigned c = 0; c < numTruncs && extract; c++) {
        void *cut = truncs[c], *lane = operand(cut, 0), *narrow = typeOf(cut);
        void *bits = laneBits(extract, extractType, lane, 0, intBits(narrow), i32, cut);
        api.replaceAllUsesWith(cut, api.castCreate(kLaneOpTrunc, bits, narrow, &kNoName, cut));
        api.eraseFromParent(cut);
        rewritten++;
    }
    return rewritten;
}

// The front end narrows 32-bit integer code to i8 / i16, and libAMDIL902 keeps such values in 32-bit registers without
// clearing or extending their upper bits (it sign-extends narrow constants), so divisions, shifts and comparisons that
// depend on them came out wrong (a16). Each udiv / urem / sdiv / srem / lshr / ashr and comparison on i8 / i16 scalars
// and 2- to 4-lane vectors is done in i32: constants extended, other operands through air.extract_bits (which the
// optimizer can't narrow back), the result truncated.
enum { kOpcodeUDiv = 17, kOpcodeSDiv = 18, kOpcodeURem = 20, kOpcodeSRem = 21, kPredicateUGT = 34,
       kPredicateULE = 37, kPredicateSGT = 38, kPredicateSLE = 41 };
// A narrow (i8 / i16) value the back end holds exactly, nothing above its width: constants below the top bit,
// arguments, loads (not from private arrays), lanes of such vectors, zext, nuw add / mul / shl, lshr / udiv / urem of
// an exact value, and / or / xor of exact values (and: either), phis and selects of exact values. Those compare and
// divide right natively; rewriting them anyway hid loop trip counts (Apple's MPS kernels came out wrong and slower).
enum { kOpcodeExtractElementValue = 59, kOpcodeOr2 = 27, kOpcodeXor2 = 28 };
static void *anyOperand(void *user, unsigned i) {  // fixed or hung-off (phi) operands
    if (!hungOffUses(user)) return operand(user, i);
    char *uses = *(char **)((char *)user - sizeof(void *));
    return *(void **)(uses + i * kUseSize);
}
// singleBitTests: for `x & 2^k` on 8 or 16 bits, trunc(extract_bits(zext x, k, 1)) before `before`; with no extract
// function, only whether the and is one
static void *narrowSingleBit(void *masked, void *i32, void *extract, void *extractType, void *before) {
    void *type = typeOf(masked);
    uint64_t m;
    unsigned k = constantIntValue(operand(masked, 1), &m) ? 1 : constantIntValue(operand(masked, 0), &m) ? 0 : 2;
    if (typeID(type) != kTypeInteger || (intBits(type) != 8 && intBits(type) != 16) || k == 2 || !m || (m & (m - 1)) ||
        (m >> intBits(type)))
        return NULL;
    if (!extract) return masked;
    void *args[3] = {api.castCreate(kOpcodeZExt, operand(masked, 1 - k), i32, &kNoName, before),
                     api.constantIntGet(i32, (uint64_t)__builtin_ctzll(m), false), api.constantIntGet(i32, 1, false)};
    return api.castCreate(kOpcodeTrunc, createCall(extract, extractType, args, 3, before), type, &kNoName, before);
}
// singleBitTests: `x == b` / `x != b` with b a zero-extended bool and x a `y & 1`, or an unsigned division, remainder or
// right shift of one (up to three deep); gives the and and the instruction that uses it
static bool bitAgainstBool(void *cmp, void *i32, void **user, void **bitAnd) {
    for (unsigned side = 0; side < 2; side++) {
        void *other = operand(cmp, 1 - side), *u = cmp, *v = operand(cmp, side);
        if (!isInstruction(other, kOpcodeZExt) || hungOffUses(other) || numOperands(other) != 1 || intBits(typeOf(operand(other, 0))) != 1)
            continue;
        for (int depth = 0; depth < 3 && (isInstruction(v, kOpcodeUDiv) || isInstruction(v, kOpcodeURem) || isInstruction(v, kOpcodeLShr)) &&
                            !hungOffUses(v) && numOperands(v) == 2; depth++) {
            u = v;
            v = operand(v, 0);
        }
        uint64_t one;
        if (!isInstruction(v, kOpcodeAnd) || hungOffUses(v) || numOperands(v) != 2 || typeOf(v) != i32) continue;
        if (!(constantIntValue(operand(v, 1), &one) && one == 1) && !(constantIntValue(operand(v, 0), &one) && one == 1)) continue;
        *user = u;
        *bitAnd = v;
        return true;
    }
    return false;
}
static bool singleBitPhi(void *v, void *i32, unsigned *bit) {  // singleBitTests: phi [x & 2^k], [y & 2^k], ...
    if (!isInstruction(v, kOpcodePHI) || typeOf(v) != i32 || !numOperands(v)) return false;
    unsigned k = 64;
    for (unsigned i = 0; i < numOperands(v); i++) {
        void *x = anyOperand(v, i);
        uint64_t m;
        if (!isInstruction(x, kOpcodeAnd) || hungOffUses(x) || numOperands(x) != 2 || !constantIntValue(operand(x, 1), &m) ||
            !m || (m & (m - 1)) || m > 0xffffffffu || (k != 64 && k != (unsigned)__builtin_ctzll(m)))
            return false;
        k = (unsigned)__builtin_ctzll(m);
    }
    if (k)  // extract_bits gives 0 / 1, not 0 / 2^k: then only comparisons with 0 may use the phi
        for (void *use = firstUse(v); use; use = nextUse(use)) {
            void *user = api.getUser(use);
            uint64_t zero;
            unsigned predicate = isInstruction(user, kOpcodeICmp) ? icmpPredicate(user) : 0;
            if ((predicate != kPredicateEQ && predicate != kPredicateNE) || operand(user, 0) != v ||
                !constantIntValue(operand(user, 1), &zero) || zero)
                return false;
        }
    *bit = k;
    return true;
}
static bool exactNarrow(void *v, void **stack, int depth) {
    if (depth >= 12) return false;
    unsigned char id = subclassID(v);
    uint64_t value;
    if (constantIntValue(v, &value)) return !((value >> (intBits(typeOf(v)) - 1)) & 1);  // immediates with the top bit set come out sign-extended
    if (id == kValueArgument) return true;
    if (isInstruction(v, kOpcodeZExt)) return true;
    if (isInstruction(v, kOpcodeLoad))  // memory loads zero-extend; private arrays live in registers, garbage included
        return pointerAddressSpace(typeOf(operand(v, 0))) != 0;
    for (int d = 0; d < depth; d++) if (stack[d] == v) return true;  // a cycle through phis: the other inputs decide
    stack[depth] = v;
    unsigned n = numOperands(v);
    bool nuw = hasNoUnsignedWrap(v);
    if (isInstruction(v, kOpcodeExtractElementValue)) return exactNarrow(operand(v, 0), stack, depth + 1);
    if ((isInstruction(v, kOpcodeAdd) || isInstruction(v, kOpcodeMul2) || isInstruction(v, kOpcodeShl)) && nuw)
        return exactNarrow(operand(v, 0), stack, depth + 1) && exactNarrow(operand(v, 1), stack, depth + 1);
    if (isInstruction(v, kOpcodeLShr) || isInstruction(v, kOpcodeUDiv) || isInstruction(v, kOpcodeURem))
        return exactNarrow(operand(v, 0), stack, depth + 1);
    if (isInstruction(v, kOpcodeAnd))
        return exactNarrow(operand(v, 0), stack, depth + 1) || exactNarrow(operand(v, 1), stack, depth + 1);
    if (isInstruction(v, kOpcodeOr2) || (isInstruction(v, kOpcodeXor2) && subclassID(operand(v, 1)) != kValueConstantInt))
        return exactNarrow(operand(v, 0), stack, depth + 1) && exactNarrow(operand(v, 1), stack, depth + 1);
    if (isInstruction(v, kOpcodeSelect)) return exactNarrow(operand(v, 1), stack, depth + 1) && exactNarrow(operand(v, 2), stack, depth + 1);
    if (isInstruction(v, kOpcodePHI)) {
        for (unsigned i = 0; i < n; i++) if (!exactNarrow(anyOperand(v, i), stack, depth + 1)) return false;
        return n > 0;
    }
    return false;
}


static unsigned narrowUnsignedConstants(void *module) {
    if (disabled("AMD_NARROW_CONSTANT_FIX") || !api.binaryCreate || !api.castCreate || !api.functionTypeGet || !api.getOrInsertFunction ||
        !api.vectorTypeGet)
        return 0;
    enum { kMax = 512 };
    static const unsigned kBinary[] = {kOpcodeUDiv, kOpcodeSDiv, kOpcodeURem, kOpcodeSRem, kOpcodeLShr, kOpcodeAShr};
    void *found[kMax];
    unsigned count = 0, rewritten = 0;
    void *i32 = NULL, *extract[2][5] = {{NULL}}, *extractType[5] = {NULL};  // [signed][lanes: 1 scalar, 2-4 vectors]
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        if (nextNode(blocks) == blocks) continue;
        if (!i32) i32 = api.getInt32Ty(api.getContext(function));
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
            if (*(void **)(block + kBlockParent) != function) return 0;
            for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                if (*(void **)(inst + kInstructionParent) != block) return 0;
                bool candidate = isInstruction(inst, kOpcodeICmp);
                for (size_t k = 0; k < sizeof kBinary / sizeof *kBinary && !candidate; k++) candidate = isInstruction(inst, kBinary[k]);
                if (!candidate || hungOffUses(inst) || numOperands(inst) != 2 || count == kMax) continue;
                void *type = typeOf(operand(inst, 0)), *element = type;
                if (typeID(type) == kTypeVector) {
                    if (arrayLength(type) < 2 || arrayLength(type) > 4) continue;
                    element = elementType(type);
                }
                if (typeID(element) != kTypeInteger) continue;
                unsigned width = intBits(element);
                if (width != 8 && width != 16) continue;
                bool isSignedOp = isInstruction(inst, kOpcodeSDiv) || isInstruction(inst, kOpcodeSRem) || isInstruction(inst, kOpcodeAShr);
                if (isInstruction(inst, kOpcodeICmp)) {
                    unsigned p = icmpPredicate(inst);
                    isSignedOp = p >= kPredicateSGT && p <= kPredicateSLE;
                }
                void *stack[12];
                if (!isSignedOp && exactNarrow(operand(inst, 0), stack, 0) && exactNarrow(operand(inst, 1), stack, 0)) continue;
                found[count++] = inst;
            }
        }
    }
    for (unsigned c = 0; c < count; c++) {
        void *inst = found[c], *type = typeOf(operand(inst, 0)), *element = type, *wide[2];
        unsigned lanes = 1;
        if (typeID(type) == kTypeVector) {
            lanes = (unsigned)arrayLength(type);
            element = elementType(type);
        }
        void *wideType = lanes > 1 ? api.vectorTypeGet(i32, lanes) : i32;
        unsigned width = intBits(element), predicate = 0, opcode = 0;
        bool compare = isInstruction(inst, kOpcodeICmp), isSigned;
        if (compare) {
            predicate = icmpPredicate(inst);
            isSigned = predicate >= kPredicateSGT && predicate <= kPredicateSLE;
        } else {
            for (size_t k = 0; k < sizeof kBinary / sizeof *kBinary; k++)
                if (isInstruction(inst, kBinary[k])) opcode = kBinary[k];
            isSigned = opcode == kOpcodeSDiv || opcode == kOpcodeSRem || opcode == kOpcodeAShr;
        }
        for (int k = 0; k < 2; k++) {
            bool extendSigned = isSigned && !(opcode == kOpcodeAShr && k == 1);  // a shift amount is unsigned
            uint64_t value;
            void *v = operand(inst, k);
            if (lanes == 1 && constantIntValue(v, &value)) {
                value &= (1ull << width) - 1;
                if (extendSigned && (value >> (width - 1)) & 1) value |= ~((1ull << width) - 1);
                wide[k] = api.constantIntGet(i32, value & 0xffffffffu, false);
                continue;
            }
            unsigned packedBits = lanes * width;
            if (lanes == 3 && isInstruction(v, kOpcodeLoad) && api.extractElement && api.insertElement && api.undefGet && api.userNew &&
                !disabled("AMD_NARROW_LOAD3_FIX")) {
                // A loaded 3-lane vector zero-extended whole: libAMDIL902 folds the extension into a <3 x i32> load and fetches
                // lane 2 at byte 8, past a short3 (MPS's image kernels read leftover padding as their depth: r02). Each lane is
                // extended on its own (AMD_NARROW_LOAD3_FIX=0 leaves the whole-vector extension).
                int s1 = extendSigned ? 1 : 0;
                if (!extract[s1][1]) {
                    if (!extractType[1]) {
                        void *params[3] = {i32, i32, i32};
                        extractType[1] = api.functionTypeGet(i32, params, 3, false);
                    }
                    const char *name = s1 ? "air.extract_bits.s.i32" : "air.extract_bits.u.i32";
                    extract[s1][1] = api.getOrInsertFunction(module, name, strlen(name), extractType[1]);
                    if (!extract[s1][1] || subclassID(extract[s1][1]) != kValueFunction) return rewritten;
                }
                void *vector = api.undefGet(wideType);
                for (unsigned lane = 0; lane < lanes; lane++) {
                    void *narrowLane = api.userNew(96, 2);
                    api.extractElement(narrowLane, v, api.constantIntGet(i32, lane, false), &kNoName, inst);
                    void *args[3] = {api.castCreate(kOpcodeZExt, narrowLane, i32, &kNoName, inst), api.constantIntGet(i32, 0, false),
                                     api.constantIntGet(i32, width, false)};
                    void *element = createCall(extract[s1][1], extractType[1], args, 3, inst);
                    void *next = api.userNew(96, 3);
                    api.insertElement(next, vector, element, api.constantIntGet(i32, lane, false), &kNoName, inst);
                    vector = next;
                }
                wide[k] = vector;
                continue;
            }
            if (lanes > 1 && isInstruction(v, kOpcodeLoad) && nextUse(firstUse(v)) && (packedBits == 16 || packedBits == 32) &&
                api.insertElement && api.undefGet && api.userNew && api.getInt16Ty) {
                // A loaded narrow vector with other users: zero-extended, libAMDIL902's combiner made an extending load and left
                // the other user's bitcast on it ("Cannot select: i32 = bitcast"), so each lane is an extract_bits of the
                // vector's bits instead.
                int s1 = extendSigned ? 1 : 0;
                if (!extract[s1][1]) {
                    if (!extractType[1]) {
                        void *params[3] = {i32, i32, i32};
                        extractType[1] = api.functionTypeGet(i32, params, 3, false);
                    }
                    const char *name = s1 ? "air.extract_bits.s.i32" : "air.extract_bits.u.i32";
                    extract[s1][1] = api.getOrInsertFunction(module, name, strlen(name), extractType[1]);
                    if (!extract[s1][1] || subclassID(extract[s1][1]) != kValueFunction) return rewritten;
                }
                void *packed = api.castCreate(kOpcodeBitCast, v, packedBits == 32 ? i32 : api.getInt16Ty(api.getContext(inst)), &kNoName, inst);
                if (packedBits == 16) packed = api.castCreate(kOpcodeZExt, packed, i32, &kNoName, inst);
                void *vector = api.undefGet(wideType);
                for (unsigned lane = 0; lane < lanes; lane++) {
                    void *args[3] = {packed, api.constantIntGet(i32, lane * width, false), api.constantIntGet(i32, width, false)};
                    void *element = createCall(extract[s1][1], extractType[1], args, 3, inst);
                    void *next = api.userNew(96, 3);
                    api.insertElement(next, vector, element, api.constantIntGet(i32, lane, false), &kNoName, inst);
                    vector = next;
                }
                wide[k] = vector;
                continue;
            }
            int s = extendSigned ? 1 : 0;
            if (!extract[s][lanes]) {
                if (!extractType[lanes]) {
                    void *params[3] = {wideType, i32, i32};
                    extractType[lanes] = api.functionTypeGet(wideType, params, 3, false);
                }
                char name[40];
                if (lanes > 1) snprintf(name, sizeof name, "air.extract_bits.%c.v%ui32", s ? 's' : 'u', lanes);
                else snprintf(name, sizeof name, "air.extract_bits.%c.i32", s ? 's' : 'u');
                extract[s][lanes] = api.getOrInsertFunction(module, name, strlen(name), extractType[lanes]);
                if (!extract[s][lanes] || subclassID(extract[s][lanes]) != kValueFunction) return rewritten;  // a bitcast: another declaration
            }
            void *args[3] = {api.castCreate(kOpcodeZExt, v, wideType, &kNoName, inst), api.constantIntGet(i32, 0, false), api.constantIntGet(i32, width, false)};
            wide[k] = createCall(extract[s][lanes], extractType[lanes], args, 3, inst);
        }
        void *result = compare ? api.cmpCreate(kOpcodeICmp, predicate, wide[0], wide[1], &kNoName, inst)
                               : api.castCreate(kOpcodeTrunc, api.binaryCreate(opcode, wide[0], wide[1], &kNoName, inst), type, &kNoName, inst);
        api.replaceAllUsesWith(inst, result);
        api.eraseFromParent(inst);
        rewritten++;
    }
    return rewritten;
}

// libAMDIL902 crashes on a lane of a 64-bit vector whose number is only known at run time (`wide[i] = x`, and `x = wide[i]` for a vector that
// isn't read from a buffer just then). Each lane is compared with the number instead. (a43, i122, i127)
enum { kOpcodeInsertElement = 60, kMostWideLanes = 4 };
static unsigned pointerAddressSpace(void *pointerType);
static bool isReadFromBuffer(void *v) {
    enum { kDevice = 1, kConstant = 2 };
    const unsigned space = isInstruction(v, kOpcodeLoad) ? pointerAddressSpace(typeOf(operand(v, 0))) : 0;
    return space == kDevice || space == kConstant;
}
static bool pickedAtRunTime(void *inst) {
    const bool puts = isInstruction(inst, kOpcodeInsertElement);
    uint64_t constant;
    if ((!puts && !isInstruction(inst, kOpcodeExtractElement)) || hungOffUses(inst) || numOperands(inst) != (puts ? 3 : 2)) return false;
    void *vector = operand(inst, 0), *lane = elementType(typeOf(vector));
    return typeID(lane) == kTypeInteger && intBits(lane) == 64 && arrayLength(typeOf(vector)) <= kMostWideLanes &&
           !constantIntValue(operand(inst, puts ? 2 : 1), &constant) && (puts || !isReadFromBuffer(vector));
}
static void *wideLane(void *vector, void *index, void *before) {
    void *lane = api.userNew(96, 2);
    api.extractElement(lane, vector, index, &kNoName, before);
    return lane;
}
static void *eitherOf(void *condition, void *yes, void *no, void *before) {
    void *select = api.userNew(96, 3);
    api.selectInit(select, condition, yes, no, &kNoName, before);
    return select;
}
static unsigned wideLanesByIndex(void *module) {
    if (disabled("AMD_WIDE_LANE_FIX") || !api.cmpCreate || !api.extractElement || !api.insertElement || !api.selectInit || !api.userNew) return 0;
    enum { kMax = 256 };
    void *found[kMax];
    unsigned count = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
            if (*(void **)(block + kBlockParent) != function) return 0;
            for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                if (*(void **)(inst + kInstructionParent) != block) return 0;
                if (count < kMax && pickedAtRunTime(inst)) found[count++] = inst;
            }
        }
    }
    for (unsigned c = 0; c < count; c++) {
        void *inst = found[c], *vector = operand(inst, 0);
        const bool puts = isInstruction(inst, kOpcodeInsertElement);
        void *picked = operand(inst, puts ? 2 : 1), *i32 = api.getInt32Ty(api.getContext(inst)), *result = puts ? vector : NULL;
        for (unsigned k = 0; k < arrayLength(typeOf(vector)); k++) {
            void *index = api.constantIntGet(i32, k, false), *lane = wideLane(vector, index, inst);
            void *isPicked = api.cmpCreate(kOpcodeICmp, kPredicateEQ, picked, api.constantIntGet(typeOf(picked), k, false), &kNoName, inst);
            if (puts) {
                void *merged = api.userNew(96, 3);
                api.insertElement(merged, result, eitherOf(isPicked, operand(inst, 1), lane, inst), index, &kNoName, inst);
                result = merged;
            } else {
                result = result ? eitherOf(isPicked, lane, result, inst) : lane;
            }
        }
        api.replaceAllUsesWith(inst, result);
        api.eraseFromParent(inst);
    }
    return count;
}

// libAMDIL902 makes a char or short 64 bits wide without its sign, and keeps only 8 bits of a short, when it came out of a 32-bit number (a45). Such a
// number, also when it is written as a shift up and down again, is extended to 32 bits, and the upper half is made of copies of its sign.
// The same goes for the lower half of a 64-bit number (`long(int(z)) - y`).
enum { kOpcodeWidenSign = 38, kNarrowByte = 8, kNarrowHalfword = 16, kWordBits = 32 };
static bool shiftedByConstant(void *v, unsigned opcode, uint64_t *by) {
    return isInstruction(v, opcode) && !hungOffUses(v) && numOperands(v) == 2 && constantIntValue(operand(v, 1), by);
}
static void *laneOrSelf(void *type) { return typeID(type) == kTypeVector ? elementType(type) : type; }
static bool losesItsSign(void *source, unsigned bits) {
    if (bits == kNarrowByte || bits == kNarrowHalfword) return true;
    enum { kOpcodeProduct = 15 };  // LLVM makes a 64-bit one 32 bits wide if only its lower half is used
    return bits == kWordBits && (intBits(laneOrSelf(typeOf(source))) == 64 || isInstruction(source, kOpcodeTrunc) || isInstruction(source, kOpcodeProduct));
}
static void *narrowSignedSource(void *inst, unsigned *bits) {  // what `inst` extends from its lowest *bits bits to 64, or NULL
    void *lane = laneOrSelf(typeOf(inst));
    if (typeID(lane) != kTypeInteger || intBits(lane) != 64) return NULL;
    if (isInstruction(inst, kOpcodeWidenSign) && !hungOffUses(inst) && numOperands(inst) == 1) {
        *bits = intBits(laneOrSelf(typeOf(operand(inst, 0))));
        return losesItsSign(operand(inst, 0), *bits) ? operand(inst, 0) : NULL;
    }
    uint64_t down, up;
    if (!shiftedByConstant(inst, kOpcodeAShr, &down) || !shiftedByConstant(operand(inst, 0), kOpcodeShl, &up) || down != up) return NULL;
    *bits = (unsigned)(64 - down);
    return losesItsSign(operand(operand(inst, 0), 0), *bits) ? operand(operand(inst, 0), 0) : NULL;
}
static void *sameInEveryLane(void *type, uint64_t value) {
    void *constant = api.constantIntGet(laneOrSelf(type), value, false);
    return typeID(type) == kTypeVector ? api.splat((unsigned)arrayLength(type), constant) : constant;
}
static unsigned signsOfWidenedNumbers(void *module) {
    if (disabled("AMD_WIDE_SIGN_FIX") || !api.binaryCreate || !api.castCreate || !api.splat || !api.vectorTypeGet || !api.getInt8Ty) return 0;
    enum { kMax = 1024 };
    void *found[kMax];
    unsigned count = 0, bits;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
            if (*(void **)(block + kBlockParent) != function) return 0;
            for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                if (*(void **)(inst + kInstructionParent) != block) return 0;
                if (count < kMax && narrowSignedSource(inst, &bits)) found[count++] = inst;
            }
        }
    }
    for (unsigned c = 0; c < count; c++) {
        void *inst = found[c], *wide = typeOf(inst), *source = narrowSignedSource(inst, &bits), *context = api.getContext(inst);
        void *word = api.getInt32Ty(context), *narrow = bits == kNarrowByte ? api.getInt8Ty(context) : bits == kNarrowHalfword ? api.getInt16Ty(context) : word;
        if (typeID(wide) == kTypeVector) narrow = api.vectorTypeGet(narrow, (unsigned)arrayLength(wide)), word = api.vectorTypeGet(word, (unsigned)arrayLength(wide));
        if (typeOf(source) != narrow) source = api.castCreate(kOpcodeTrunc, source, narrow, &kNoName, inst);
        void *low = narrow == word ? source : api.castCreate(kOpcodeWidenSign, source, word, &kNoName, inst);
        void *high = api.binaryCreate(kOpcodeAShr, low, sameInEveryLane(word, kWordBits - 1), &kNoName, inst);
        void *upper = api.binaryCreate(kOpcodeShl, api.castCreate(kOpcodeZExt, high, wide, &kNoName, inst), sameInEveryLane(wide, kWordBits), &kNoName, inst);
        api.replaceAllUsesWith(inst, api.binaryCreate(kOpcodeOrBits, upper, api.castCreate(kOpcodeZExt, low, wide, &kNoName, inst), &kNoName, inst));
        api.eraseFromParent(inst);
    }
    return count;
}

// libAMDIL902's setcc on i64 operands has an i64 result, which no select or brcond pattern takes ("Cannot select")
// when the result is sign-extended or branched on (a20). Every i64 comparison is done on the 32-bit halves.
enum { kWideXor = 28, kPredicateUGE = 35, kPredicateSGE = 39 };
static unsigned wideCompares(void *module) {
    if (disabled("AMD_WIDE_COMPARE_FIX") || !api.binaryCreate || !api.castCreate || !api.getInt64Ty) return 0;
    enum { kMax = 512 };
    void *found[kMax];
    unsigned count = 0, rewritten = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
            if (*(void **)(block + kBlockParent) != function) return 0;
            for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                if (*(void **)(inst + kInstructionParent) != block) return 0;
                if (!isInstruction(inst, kOpcodeICmp) || hungOffUses(inst) || numOperands(inst) != 2 || count == kMax) continue;
                void *type = typeOf(operand(inst, 0));
                if (typeID(type) == kTypeInteger && intBits(type) == 64) found[count++] = inst;
            }
        }
    }
    for (unsigned c = 0; c < count; c++) {
        void *inst = found[c], *i64 = typeOf(operand(inst, 0)), *i32 = api.getInt32Ty(api.getContext(inst));
        unsigned predicate = icmpPredicate(inst);
        void *lo[2], *hi[2];
        for (unsigned k = 0; k < 2; k++) {
            void *v = operand(inst, k);
            lo[k] = api.castCreate(kOpcodeTrunc, v, i32, &kNoName, inst);
            hi[k] = api.castCreate(kOpcodeTrunc, api.binaryCreate(kOpcodeLShr, v, api.constantIntGet(i64, 32, false), &kNoName, inst), i32, &kNoName, inst);
        }
        void *result;
        if (predicate == kPredicateEQ || predicate == kPredicateNE) {
            void *diff = api.binaryCreate(kOpcodeOrBits, api.binaryCreate(kWideXor, lo[0], lo[1], &kNoName, inst),
                                          api.binaryCreate(kWideXor, hi[0], hi[1], &kNoName, inst), &kNoName, inst);
            result = api.cmpCreate(kOpcodeICmp, predicate, diff, api.constantIntGet(i32, 0, false), &kNoName, inst);
        } else if (predicate >= kPredicateUGT && predicate <= kPredicateSLE) {
            bool isSigned = predicate >= kPredicateSGT;
            unsigned unsignedForm = isSigned ? predicate - 4 : predicate;              // SGT..SLE -> UGT..ULE
            unsigned strict = (unsignedForm == kPredicateUGE) ? kPredicateUGT : (unsignedForm == kPredicateULE) ? kPredicateULT : unsignedForm;
            unsigned highStrict = isSigned ? strict + 4 : strict;
            void *higher = api.cmpCreate(kOpcodeICmp, highStrict, hi[0], hi[1], &kNoName, inst);
            void *same = api.cmpCreate(kOpcodeICmp, kPredicateEQ, hi[0], hi[1], &kNoName, inst);
            void *low = api.cmpCreate(kOpcodeICmp, unsignedForm, lo[0], lo[1], &kNoName, inst);
            result = api.binaryCreate(kOpcodeOrBits, higher, api.binaryCreate(kOpcodeAndBits, same, low, &kNoName, inst), &kNoName, inst);
        } else continue;
        api.replaceAllUsesWith(inst, result);
        api.eraseFromParent(inst);
        rewritten++;
    }
    return rewritten;
}

// libAMDIL902's DAG combiner turns a branch on one bit of a 64-bit value into a compare of the 64-bit `and` with 0,
// whose i64 result no brcond pattern takes ("Cannot select: brcond (i64 setcc ...)") (a21). The DAG is built per
// block, so in code with 64-bit integers every conditional branch tests `extract_bits(zext c, 0, 1) != 0` and 32-bit
// switch values go through extract_bits, which the combiner doesn't look into.
enum { kOpcodeBr = 2, kOpcodeSwitch = 3, kOpcodeSExtWide = 38 };
static bool maskedSwitch(void *term, void *i32, void **x, unsigned *bits) {  // singleBitTests: switch (x & (2^w - 1))
    if (!isInstruction(term, kOpcodeSwitch) || !hungOffUses(term)) return false;
    void *cond = anyOperand(term, 0), *a = cond;
    if (typeOf(cond) != i32) return false;
    if (isInstruction(a, kOpcodeZExt) && !hungOffUses(a) && numOperands(a) == 1) a = operand(a, 0);
    if (!isInstruction(a, kOpcodeAnd) || hungOffUses(a) || numOperands(a) != 2) return false;
    void *type = typeOf(a);
    uint64_t m;
    unsigned k = constantIntValue(operand(a, 1), &m) ? 1 : constantIntValue(operand(a, 0), &m) ? 0 : 2;
    if (k == 2 || typeID(type) != kTypeInteger || (intBits(type) != 8 && intBits(type) != 16 && intBits(type) != 32) ||
        !m || (m & (m + 1)) || m >= (1ull << (intBits(type) - 1)))
        return false;
    *x = operand(a, 1 - k);
    *bits = (unsigned)__builtin_popcountll(m);
    return true;
}
static bool fromWide(void *v, void *block, int depth) {  // a 64-bit instruction or argument (not a constant) feeds v
    void *type = typeOf(v);
    unsigned char id = subclassID(v);
    if (typeID(type) == kTypeInteger && intBits(type) == 64) return id >= kValueInstruction || id == kValueArgument;
    if (depth >= 8 || id < kValueInstruction || *(void **)((char *)v + kInstructionParent) != block) return false;
    if (isInstruction(v, kOpcodePHI) || isInstruction(v, kOpcodeCall) || isInstruction(v, kOpcodeLoad) || hungOffUses(v)) return false;
    unsigned n = numOperands(v);
    if (isInstruction(v, kOpcodeExtractElement) || isInstruction(v, kOpcodeInsertElement)) n--;  // not the lane index
    for (unsigned i = 0; i < n; i++)
        if (fromWide(operand(v, i), block, depth + 1)) return true;
    return false;
}
static bool wideCondition(void *cond, void *block) {  // worked out from a 64-bit value, here or in an earlier block
    if (subclassID(cond) < kValueInstruction) return false;
    void *home = *(void **)((char *)cond + kInstructionParent);
    return fromWide(cond, block, 0) || (home != block && fromWide(cond, home, 0));
}
static unsigned wideBitBranches(void *module) {
    if (disabled("AMD_WIDE_BRANCH_FIX") || !api.binaryCreate || !api.castCreate || !api.cmpCreate || !api.functionTypeGet ||
        !api.getOrInsertFunction || !api.replaceUsesOfWith)
        return 0;
    enum { kMax = 512 };
    void *found[kMax];
    unsigned count = 0, rewritten = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
            if (*(void **)(block + kBlockParent) != function) return 0;
            char *last = prevNode(insts);  // the sentinel's Prev: the block's last instruction
            if (last == insts || count == kMax) continue;
            char *term = last - kInstructionNode;
            if (*(void **)(term + kInstructionParent) != block) return 0;
            // A bool from such a test that a select chooses on or that is extended (sext gives the select -1 / 0 of
            // `x - (y & mask) != 0`) meets the same i64 setcc in the DAG: select patterns don't take it either.
            for (char *in = nextNode(insts); in != insts && count < kMax; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                bool ext = (isInstruction(inst, kOpcodeSExtWide) || isInstruction(inst, kOpcodeZExt)) && !hungOffUses(inst) && numOperands(inst) == 1;
                bool select = isInstruction(inst, kOpcodeSelect) && !hungOffUses(inst) && numOperands(inst) == 3;
                if (!ext && !select) continue;
                void *cond = operand(inst, 0), *type = typeOf(cond);
                if (typeID(type) != kTypeInteger || intBits(type) != 1 || !wideCondition(cond, block)) continue;
                found[count++] = inst;
            }
            bool branch = isInstruction(term, kOpcodeBr) && !hungOffUses(term) && numOperands(term) == 3;
            bool sw = isInstruction(term, kOpcodeSwitch) && hungOffUses(term);
            if ((!branch && !sw) || count == kMax) continue;
            void *cond = anyOperand(term, 0), *type = typeOf(cond);
            if (sw && (typeID(type) != kTypeInteger || intBits(type) != 32)) continue;  // i64 switches: not seen, not handled
            if (!wideCondition(cond, block)) continue;
            found[count++] = term;
        }
    }
    if (!count) return 0;
    void *i32 = api.getInt32Ty(api.getContext(found[0]));
    void *params[3] = {i32, i32, i32};
    void *extractType = api.functionTypeGet(i32, params, 3, false);
    void *extract = api.getOrInsertFunction(module, "air.extract_bits.u.i32", strlen("air.extract_bits.u.i32"), extractType);
    if (!extract || subclassID(extract) != kValueFunction) return 0;  // a bitcast: another declaration
    for (unsigned c = 0; c < count; c++) {
        void *term = found[c], *cond = anyOperand(term, 0), *replacement;
        if (!isInstruction(term, kOpcodeSwitch)) {  // a branch, select or extension: the bool through extract_bits
            void *args[3] = {api.castCreate(kOpcodeZExt, cond, i32, &kNoName, term), api.constantIntGet(i32, 0, false),
                             api.constantIntGet(i32, 1, false)};
            replacement = api.cmpCreate(kOpcodeICmp, kPredicateNE, createCall(extract, extractType, args, 3, term),
                                        api.constantIntGet(i32, 0, false), &kNoName, term);
        } else {
            uint64_t mask = 0;
            if (isInstruction(cond, kOpcodeAnd) && !hungOffUses(cond) && numOperands(cond) == 2 && constantIntValue(operand(cond, 1), &mask) &&
                mask && mask < 0xffffffffu && !(mask & (mask + 1))) {
                void *args[3] = {operand(cond, 0), api.constantIntGet(i32, 0, false), api.constantIntGet(i32, (uint64_t)__builtin_popcountll(mask), false)};
                replacement = createCall(extract, extractType, args, 3, term);
            } else {  // the whole value, as two 16-bit halves
                void *lo[3] = {cond, api.constantIntGet(i32, 0, false), api.constantIntGet(i32, 16, false)};
                void *hi[3] = {cond, api.constantIntGet(i32, 16, false), api.constantIntGet(i32, 16, false)};
                void *high = api.binaryCreate(kOpcodeShl, createCall(extract, extractType, hi, 3, term), api.constantIntGet(i32, 16, false), &kNoName, term);
                replacement = api.binaryCreate(kOpcodeOrBits, createCall(extract, extractType, lo, 3, term), high, &kNoName, term);
            }
        }
        api.replaceUsesOfWith(term, cond, replacement);
        rewritten++;
    }
    return rewritten;
}

// A signed division whose dividend is 32 bits cut from the middle of a 64-bit value (`(int)uint(x >> k) / c`) came
// out unsigned, as did cuts of 64-bit values whose top bits are known zeros (a22, a27): libAMDIL902 seems to take those
// for bit 31 of the cut. Such dividends are built from the halves, `(uint(x) >> k) | (uint(x >> 32) << (32 - k))`,
// also through 64-bit selects of cuts and up to two unsigned division / remainder / shift steps; the others, and cuts
// of 64-bit products, through two 16-bit extract_bits.
static bool cutShift(void *v, uint64_t *k) {  // lshr/ashr i64 by a constant 1..31
    return (isInstruction(v, kOpcodeLShr) || isInstruction(v, kOpcodeAShr)) && !hungOffUses(v) && numOperands(v) == 2 &&
           intBits(typeOf(v)) == 64 && constantIntValue(operand(v, 1), k) && *k > 0 && *k < 32;
}
static void *cutFromHalves(void *v, void *i32, void *before) {  // the low 32 bits of v, a cut shift built from the halves
    uint64_t k;
    if (!cutShift(v, &k)) return api.castCreate(kOpcodeTrunc, v, i32, &kNoName, before);
    void *x = operand(v, 0), *i64 = typeOf(x);
    void *lo = api.castCreate(kOpcodeTrunc, x, i32, &kNoName, before);
    void *hi = api.castCreate(kOpcodeTrunc, api.binaryCreate(kOpcodeLShr, x, api.constantIntGet(i64, 32, false), &kNoName, before), i32, &kNoName, before);
    return api.binaryCreate(kOpcodeOrBits, api.binaryCreate(kOpcodeLShr, lo, api.constantIntGet(i32, k, false), &kNoName, before),
                            api.binaryCreate(kOpcodeShl, hi, api.constantIntGet(i32, 32 - k, false), &kNoName, before), &kNoName, before);
}
static bool dividendCut(void *cut) {  // a 32-bit cut of a 64-bit value that divides wrong as a signed dividend
    if (!isInstruction(cut, kOpcodeTrunc) || hungOffUses(cut) || numOperands(cut) != 1 || typeID(typeOf(cut)) != kTypeInteger ||
        intBits(typeOf(cut)) != 32)
        return false;
    void *src = operand(cut, 0);
    uint64_t k;
    // the cut shift itself, or a select between values one of which is a cut shift (`(c ? x >> 7 : y >> 11)`)
    bool select = isInstruction(src, kOpcodeSelect) && !hungOffUses(src) && numOperands(src) == 3 && api.userNew && api.selectInit &&
                  (cutShift(operand(src, 1), &k) || cutShift(operand(src, 2), &k));
    // or any other 64-bit instruction cut to 32 bits (`(int)uint(x % y) / c`: the known-zero top bits of the
    // remainder are taken for bit 31 just the same), not a mere extension. Any divisor: one that is a call here
    // (a rotate of constants) can still fold to a constant in libAMDIL902.
    bool other = subclassID(src) >= kValueInstruction && intBits(typeOf(src)) == 64 && !isInstruction(src, kOpcodeZExt) &&
                 !isInstruction(src, kOpcodeSExtWide) && api.functionTypeGet && api.getOrInsertFunction;
    return cutShift(src, &k) || select || other;
}
// A loop variable that starts as such a cut and is divided in the loop reaches the division through a phi, and the
// first division of the unrolled loop came out wrong (a27): cuts coming into such phis are built the same way, right
// where they are cut.
static void addPhiCuts(void *phi, void **users, void **cuts, unsigned *count, unsigned max, int depth) {
    for (unsigned i = 0; i < numOperands(phi) && *count < max; i++) {
        void *v = anyOperand(phi, i);
        if (dividendCut(v)) {
            bool seen = false;
            for (unsigned c = 0; c < *count; c++) seen |= users[c] == phi && cuts[c] == v;
            if (!seen) { users[*count] = phi; cuts[(*count)++] = v; }
        } else if (isInstruction(v, kOpcodePHI) && v != phi && depth < 2)
            addPhiCuts(v, users, cuts, count, max, depth + 1);
    }
}
static unsigned shiftedDividends(void *module) {
    if (disabled("AMD_SHIFTED_DIVIDEND_FIX") || !api.binaryCreate || !api.castCreate || !api.replaceUsesOfWith) return 0;
    enum { kMax = 512 };
    void *found[kMax], *cuts[kMax];  // the division (or phi) and the cut it takes
    unsigned count = 0, rewritten = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
            if (*(void **)(block + kBlockParent) != function) return 0;
            for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                if (*(void **)(inst + kInstructionParent) != block) return 0;
                if ((!isInstruction(inst, kOpcodeSDiv) && !isInstruction(inst, kOpcodeSRem)) || hungOffUses(inst) || numOperands(inst) != 2 ||
                    count == kMax)
                    continue;
                void *dividend = operand(inst, 0), *type = typeOf(inst);
                if (typeID(type) != kTypeInteger || intBits(type) != 32) continue;
                if (dividendCut(dividend)) { found[count] = inst; cuts[count++] = dividend; }
                else if (isInstruction(dividend, kOpcodePHI)) addPhiCuts(dividend, found, cuts, &count, kMax, 0);
                else
                    for (void *v = dividend; ; ) {  // through udiv / urem / lshr (first operand), up to two steps
                        if ((!isInstruction(v, kOpcodeUDiv) && !isInstruction(v, kOpcodeURem) && !isInstruction(v, kOpcodeLShr)) ||
                            hungOffUses(v) || numOperands(v) != 2 || count == kMax)
                            break;
                        void *a = operand(v, 0);
                        if (dividendCut(a)) { found[count] = v; cuts[count++] = a; break; }
                        if (v != dividend) break;
                        v = a;
                    }
            }
        }
    }
    void *extract = NULL, *extractType = NULL;
    for (unsigned c = 0; c < count; c++) {
        // into a phi: built where the value is cut, which dominates wherever the cut did
        void *user = found[c], *cut = cuts[c], *src = operand(cut, 0), *i32 = typeOf(cut), *value;
        void *inst = isInstruction(user, kOpcodePHI) ? cut : user;  // the insertion point
        uint64_t k;
        bool selectOfCuts = isInstruction(src, kOpcodeSelect) && (cutShift(operand(src, 1), &k) || cutShift(operand(src, 2), &k));
        // a cut of a 64-bit product goes through the extracts: built from its halves, libAMDIL902 took the product's
        // high half wrong
        bool ofProduct = cutShift(src, &k) && isInstruction(operand(src, 0), kOpcodeMul2);
        if ((!cutShift(src, &k) && !selectOfCuts) || ofProduct) {  // the low half through two 16-bit extract_bits, which the DAG can't see into
            if (!extract) {
                void *params[3] = {i32, i32, i32};
                extractType = api.functionTypeGet(i32, params, 3, false);
                extract = api.getOrInsertFunction(module, "air.extract_bits.u.i32", strlen("air.extract_bits.u.i32"), extractType);
                if (!extract || subclassID(extract) != kValueFunction) return rewritten;  // a bitcast: another declaration
            }
            void *low = api.castCreate(kOpcodeTrunc, src, i32, &kNoName, inst);
            void *lo[3] = {low, api.constantIntGet(i32, 0, false), api.constantIntGet(i32, 16, false)};
            void *hi[3] = {low, api.constantIntGet(i32, 16, false), api.constantIntGet(i32, 16, false)};
            value = api.binaryCreate(kOpcodeOrBits, createCall(extract, extractType, lo, 3, inst),
                                     api.binaryCreate(kOpcodeShl, createCall(extract, extractType, hi, 3, inst), api.constantIntGet(i32, 16, false), &kNoName, inst),
                                     &kNoName, inst);
            api.replaceUsesOfWith(user, cut, value);
            rewritten++;
            continue;
        }
        if (isInstruction(src, kOpcodeSelect)) {
            char *select = api.userNew(96, 3);
            api.selectInit(select, operand(src, 0), cutFromHalves(operand(src, 1), i32, inst), cutFromHalves(operand(src, 2), i32, inst), &kNoName, inst);
            value = select;
        } else
            value = cutFromHalves(src, i32, inst);
        api.replaceUsesOfWith(user, cut, value);
        rewritten++;
    }
    return rewritten;
}

// air.min / max / clamp with constant arguments only fold in libAMDIL902's DAG, where an and with the folded 1 is taken
// for a 0 / -1 boolean: `z + uint(bool(x & min(1u, 145u)))` came out as z minus the bool (a23). So they are folded
// here: all-constant calls to the constant, unsigned min(x, 0) / max(x, 0) to 0 / x, `min(x, 1u) | odd` and
// `min(bool, y) | odd` to the odd constant (both crashed its bit-field-extract combine). 32-bit calls of constants and
// loop values become a compare and a select, which fold after unrolling (a28); clamp(x, c, c) becomes c (a30).
static bool unrollsToConstant(void *v, int depth) {  // a constant, or what can become one when a loop is unrolled
    uint64_t c;
    if (constantIntValue(v, &c) || isInstruction(v, kOpcodePHI)) return true;
    unsigned char id = subclassID(v);
    if (depth >= 4 || id < kValueInstruction || hungOffUses(v)) return false;
    unsigned opcode = id - kValueInstruction;
    if (opcode >= kOpcodeAdd && opcode <= kWideXor && numOperands(v) == 2)  // the binary operators
        return unrollsToConstant(operand(v, 0), depth + 1) && unrollsToConstant(operand(v, 1), depth + 1);
    if ((opcode == kOpcodeTrunc || opcode == kOpcodeZExt || opcode == kOpcodeSExtWide) && numOperands(v) == 1)
        return unrollsToConstant(operand(v, 0), depth + 1);
    return false;
}
static bool isCounter(void *phi) {  // a loop's induction variable: phi [a constant], [phi op a constant]
    if (!isInstruction(phi, kOpcodePHI) || numOperands(phi) != 2) return false;
    uint64_t c;
    for (unsigned i = 0; i < 2; i++) {
        void *start = anyOperand(phi, i), *step = anyOperand(phi, 1 - i);
        unsigned char id = subclassID(step);
        if (!constantIntValue(start, &c) || id < kValueInstruction || hungOffUses(step) || numOperands(step) != 2) continue;
        unsigned opcode = id - kValueInstruction;
        if (opcode < kOpcodeAdd || opcode > kWideXor) continue;
        if ((operand(step, 0) == phi && constantIntValue(operand(step, 1), &c)) || (operand(step, 1) == phi && constantIntValue(operand(step, 0), &c)))
            return true;
    }
    return false;
}
static bool containsCounter(void *v, int depth) {  // a loop counter somewhere in v's arithmetic (singleBitTests)
    if (isCounter(v)) return true;
    if (isInstruction(v, kOpcodePHI) && depth < 4) {
        // a merge of values (the front end makes `c ? 4u : i % m` branches when the remainder could trap), not a
        // loop-carried value: none of its incoming values is the phi itself or uses it directly
        unsigned n = numOperands(v);
        for (unsigned i = 0; i < n; i++) {
            void *x = anyOperand(v, i);
            if (x == v) return false;
            if (subclassID(x) >= kValueInstruction && !hungOffUses(x))
                for (unsigned j = 0; j < numOperands(x); j++) if (operand(x, j) == v) return false;
        }
        for (unsigned i = 0; i < n; i++) if (containsCounter(anyOperand(v, i), depth + 1)) return true;
        return false;
    }
    unsigned char id = subclassID(v);
    if (depth >= 4 || id < kValueInstruction || hungOffUses(v)) return false;
    unsigned opcode = id - kValueInstruction;
    if (opcode >= kOpcodeAdd && opcode <= kWideXor && numOperands(v) == 2)
        return containsCounter(operand(v, 0), depth + 1) || containsCounter(operand(v, 1), depth + 1);
    if ((opcode == kOpcodeTrunc || opcode == kOpcodeZExt || opcode == kOpcodeSExtWide) && numOperands(v) == 1)
        return containsCounter(operand(v, 0), depth + 1);
    // selects and their compares: `(i <= v ? 4u : i % m) & 3` is a 0 / 1 value under a select once i is a constant
    if ((opcode == kOpcodeSelect && numOperands(v) == 3) || (opcode == kOpcodeICmp && numOperands(v) == 2)) {
        for (unsigned i = 0; i < numOperands(v); i++) if (containsCounter(operand(v, i), depth + 1)) return true;
    }
    return false;
}
// In an outer loop that libAMDIL902 unrolls fully, lanes that had left a divergent inner loop still took the values of
// its later passes (a33; right with the outer loop rolled). An outer loop with a fixed trip count holding a loop whose
// exit isn't a fixed trip count and depends on the outer counter gets llvm.loop.unroll.disable (looser conditions kept
// half of Apple's MPS kernels rolled, and Geekbench 7 failed its validation). Loops are found by back edges in block
// order, which the front end keeps for structured code.
static bool counterCompare(void *condition) {  // `counter (or counter op constant) <cmp> constant`: a fixed trip count
    if (!isInstruction(condition, kOpcodeICmp) || hungOffUses(condition) || numOperands(condition) != 2) return false;
    uint64_t c;
    for (unsigned i = 0; i < 2; i++) {
        void *v = operand(condition, i);
        if (!constantIntValue(operand(condition, 1 - i), &c)) continue;
        if (isCounter(v)) return true;
        if (subclassID(v) >= kValueInstruction && !hungOffUses(v) && numOperands(v) == 2)
            for (unsigned j = 0; j < 2; j++)
                if (isCounter(operand(v, j)) && constantIntValue(operand(v, 1 - j), &c)) return true;
    }
    return false;
}
static void *fixedCounter(void *condition) {  // the counter of a counterCompare test, or NULL
    if (!counterCompare(condition)) return NULL;
    for (unsigned i = 0; i < 2; i++) {
        void *v = operand(condition, i);
        if (isCounter(v)) return v;
        if (subclassID(v) >= kValueInstruction && !hungOffUses(v) && numOperands(v) == 2)
            for (unsigned j = 0; j < 2; j++) if (isCounter(operand(v, j))) return operand(v, j);
    }
    return NULL;
}
static bool usesValue(void *v, void *target, int depth) {  // target somewhere in v's arithmetic (not through phis)
    if (v == target) return true;
    if (depth >= 6 || subclassID(v) < kValueInstruction || hungOffUses(v) || isInstruction(v, kOpcodePHI)) return false;
    for (unsigned i = 0; i < numOperands(v); i++) if (usesValue(operand(v, i), target, depth + 1)) return true;
    return false;
}
static bool canKeepRolled(void) {
    return api.mdStringGet && api.mdTupleGet && api.mdTupleGetDistinct && api.mdReplaceOperandWith && api.setMetadataNamed && api.getContext;
}
static bool keepRolled(void *context, void **lastBranches, unsigned count) {  // the branches back to the loop's start
    void *disable = api.mdStringGet(context, "llvm.loop.unroll.disable", strlen("llvm.loop.unroll.disable"));
    void *operands[2] = {NULL, api.mdTupleGet(context, &disable, 1)};
    void *id = api.mdTupleGetDistinct(context, operands, 2);  // a loop ID names itself first
    if (!id) return false;
    api.mdReplaceOperandWith(id, 0, id);
    for (unsigned i = 0; i < count; i++) api.setMetadataNamed(lastBranches[i], "llvm.loop", strlen("llvm.loop"), id);
    return true;
}
static unsigned rolledOuterLoops(void *module) {
    if (disabled("AMD_DIVERGENT_LOOP_FIX") || !canKeepRolled()) return 0;
    unsigned marked = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return marked;  // layout mismatch: leave the module alone
        unsigned count = 0;
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) count++;
        if (count < 3) continue;
        void **block = calloc(count, sizeof *block), **last = calloc(count, sizeof *last);  // per call: compiles run in parallel
        struct Loop { unsigned header, latch; void *branch; bool fixed, divergent, mark; } *loops = calloc(count, sizeof *loops);
        unsigned n = 0, nloops = 0;
        if (!block || !last || !loops) { free(block); free(last); free(loops); return marked; }
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *b = bn - kBlockNode, *insts = b + kBlockInstructions;
            block[n] = b;
            last[n] = nextNode(insts) != insts ? (char *)prevNode(insts) - kInstructionNode : NULL;
            n++;
        }
        #define INDEX(value) ({ unsigned _k = n; for (unsigned _j = 0; _j < n; _j++) if (block[_j] == (value)) { _k = _j; break; } _k; })
        for (unsigned b = 0; b < n && nloops < count; b++) {  // back edges: a branch to this block or an earlier one
            void *term = last[b];
            if (!term || !isInstruction(term, kOpcodeBr) || hungOffUses(term)) continue;
            unsigned ops = numOperands(term);
            for (unsigned o = ops == 3 ? 1 : 0; o < ops; o++) {
                unsigned h = INDEX(operand(term, o));
                if (h <= b) {
                    loops[nloops++] = (struct Loop){h, b, term, ops == 3 && counterCompare(operand(term, 0)), false, false};
                    break;
                }
            }
        }
        for (unsigned l = 0; l < nloops; l++) {  // a loop is divergent unless its only exit is a fixed-count latch test
            struct Loop *m = &loops[l];
            m->divergent = !m->fixed;
            for (unsigned b = m->header; b < m->latch && !m->divergent; b++) {
                void *term = last[b];
                if (!term || !isInstruction(term, kOpcodeBr) || hungOffUses(term)) continue;
                for (unsigned o = numOperands(term) == 3 ? 1 : 0; o < numOperands(term); o++) {
                    unsigned s = INDEX(operand(term, o));
                    if (s < m->header || s > m->latch) m->divergent = true;  // a break out of the loop
                }
            }
        }
        // Only an outer loop with a fixed trip count (the ones libAMDIL902 unrolls fully) around an inner loop whose exit
        // depends on the outer loop's counter: Apple's MPS kernels (Geekbench 7's Background Blur, Face Tracking, Super
        // Resolution) hold many loops around loops with exits on loaded bounds, and kept rolled they came out wrong.
        for (unsigned l = 0; l < nloops; l++) {
            void *counter = loops[l].fixed ? fixedCounter(operand(loops[l].branch, 0)) : NULL;
            if (!counter) continue;
            for (unsigned k = 0; k < nloops && !loops[l].mark; k++) {
                if (k == l || loops[k].header <= loops[l].header || loops[k].latch >= loops[l].latch || !loops[k].divergent) continue;
                for (unsigned b = loops[k].header; b <= loops[k].latch && !loops[l].mark; b++) {  // the inner loop's exits
                    void *term = last[b];
                    if (!term || !isInstruction(term, kOpcodeBr) || hungOffUses(term) || numOperands(term) != 3) continue;
                    bool exits = b == loops[k].latch && !loops[k].fixed;
                    for (unsigned o = 1; o < 3; o++) {
                        unsigned s = INDEX(operand(term, o));
                        if (s < loops[k].header || s > loops[k].latch) exits = true;
                    }
                    if (exits && usesValue(operand(term, 0), counter, 0)) loops[l].mark = true;
                }
            }
        }
        #undef INDEX
        void *context = api.getContext(function);
        for (unsigned l = 0; l < nloops; l++) {
            if (!loops[l].mark) continue;
            marked += keepRolled(context, &loops[l].branch, 1);
        }
        free(block); free(last); free(loops);
    }
    return marked;
}
static void *minMaxSelect(bool max, bool sign, void *a, void *b, void *before) {  // min(a, b) or max(a, b) as icmp + select
    unsigned predicate = max ? (sign ? kPredicateSGT : kPredicateUGT) : (sign ? kPredicateSLT : kPredicateULT);
    char *select = api.userNew(96, 3);
    api.selectInit(select, api.cmpCreate(kOpcodeICmp, predicate, a, b, &kNoName, before), a, b, &kNoName, before);
    return select;
}
static bool zeroOrOne(void *v, int depth) {  // constantMinMax: a zero-extended bool, `x & 1`, or 0 / 1 values divided etc.
    uint64_t c;
    if (isInstruction(v, kOpcodeZExt) && !hungOffUses(v) && numOperands(v) == 1)
        return typeID(typeOf(operand(v, 0))) == kTypeInteger && intBits(typeOf(operand(v, 0))) == 1;
    if (hungOffUses(v) || numOperands(v) != 2 || depth >= 3) return false;
    if (isInstruction(v, kOpcodeAnd))
        return (constantIntValue(operand(v, 1), &c) && c == 1) || (constantIntValue(operand(v, 0), &c) && c == 1) ||
               zeroOrOne(operand(v, 0), depth + 1) || zeroOrOne(operand(v, 1), depth + 1);
    // an unsigned division, remainder or right shift of a 0 / 1 value is 0 or 1 too (the front end makes
    // `uint(int(bool(..)) / int(d | 1))` a udiv)
    if (isInstruction(v, kOpcodeUDiv) || isInstruction(v, kOpcodeURem) || isInstruction(v, kOpcodeLShr))
        return zeroOrOne(operand(v, 0), depth + 1);
    return false;
}
static unsigned foldMinOrOdd(void *call) {  // `min(..) | odd` -> odd and `min(..) & even` -> 0, for a min that is 0 or 1
    unsigned n = 0;
    for (void *u = firstUse(call); u;) {
        void *user = api.getUser(u);
        u = nextUse(u);
        uint64_t k;
        bool orBits = isInstruction(user, kOpcodeOrBits), andBits = isInstruction(user, kOpcodeAnd);
        if ((!orBits && !andBits) || hungOffUses(user) || numOperands(user) != 2) continue;
        void *other = operand(user, 0) == call ? operand(user, 1) : operand(user, 0);
        if (!constantIntValue(other, &k)) continue;
        // the front end writes `(min | 1) & 0x7fffffff` as `(min & 0x7ffffffe) | 1`: the and is 0 then
        if (orBits && (k & 1)) { api.replaceAllUsesWith(user, other); n++; }
        else if (andBits && !(k & 1)) { api.replaceAllUsesWith(user, api.constantIntGet(typeOf(user), 0, false)); n++; }
    }
    return n;
}
static unsigned constantMinMax(void *module) {
    if (disabled("AMD_CONSTANT_MINMAX_FIX") || !api.getFunction) return 0;
    static const char *const kOps[] = {"min", "max", "clamp"};
    static const unsigned kBits[] = {8, 16, 32, 64};
    unsigned folded = 0;
    for (unsigned o = 0; o < 3; o++)
        for (unsigned sign = 0; sign < 2; sign++)
            for (unsigned b = 0; b < 4; b++) {
                char name[32];
                snprintf(name, sizeof name, "air.%s.%c.i%u", kOps[o], sign ? 's' : 'u', kBits[b]);
                void *function = api.getFunction(module, name, strlen(name));
                if (!function) continue;
                unsigned args = o == 2 ? 3 : 2, bits = kBits[b];
                uint64_t mask = bits == 64 ? ~0ull : (1ull << bits) - 1;
                for (void *use = firstUse(function); use;) {
                    void *call = api.getUser(use);
                    use = nextUse(use);
                    if (!isCall(call, function, args + 1)) continue;
                    uint64_t v[3];
                    int64_t sv[3];
                    bool constant = true;
                    for (unsigned a = 0; a < args && constant; a++) {
                        constant = constantIntValue(operand(call, a), &v[a]);
                        v[a] &= mask;
                        sv[a] = bits == 64 ? (int64_t)v[a] : (int64_t)(v[a] << (64 - bits)) >> (64 - bits);  // sign-extended
                    }
                    if (!constant) {
                        // One constant: unsigned min(x, 1) is the bool x != 0, min(x, 0) is 0, max(x, 0) is x. Left as the call,
                        // `y % (min(x, 1u) | 1u)` crashed libAMDIL902's bit-field-extract combine (AnalyzeBFECombine).
                        void *type = typeOf(call), *value = NULL;
                        uint64_t c;
                        if (!sign && o == 0 && (zeroOrOne(operand(call, 0), 0) || zeroOrOne(operand(call, 1), 0)) && foldMinOrOdd(call)) {
                            folded++;  // min(bool, y) | odd: see above
                            continue;
                        }
                        unsigned which = constantIntValue(operand(call, 1), &c) ? 1 : constantIntValue(operand(call, 0), &c) ? 0 : 2;
                        if (!sign && o != 2 && which != 2) {
                            void *x = operand(call, 1 - which);
                            c &= mask;
                            if (o == 0 && c == 0) value = api.constantIntGet(type, 0, false);
                            else if (o == 1 && c == 0) value = x;
                            else if (o == 0 && c == 1) {
                                // Only `min(x, 1u) | odd` (the crashing divisor) is folded: that or is the constant.
                                // As x != 0 everywhere, min(x, 1)'s 0 / 1 values met a15's bug; the call compiles right.
                                if (foldMinOrOdd(call)) folded++;
                                continue;
                            }
                        }
                        // clamp(x, c, c) is c, signed or not. Left as the call, its DAG folds it through the known bits of x
                        // (`clamp(y | 1u, 1u, 1u)`, the 1 and'ed with x and added as a bool, was a minus the bool: a30).
                        // lo > hi is undefined in MSL and stays as it is.
                        uint64_t lo, hi;
                        if (!value && o == 2 && constantIntValue(operand(call, 1), &lo) && constantIntValue(operand(call, 2), &hi) &&
                            (lo & mask) == (hi & mask))
                            value = operand(call, 2);
                        // loop values against constants: a compare and a select, which fold once the loop is unrolled
                        bool loop = !value && bits == 32 && api.cmpCreate && api.userNew && api.selectInit;
                        for (unsigned a = 0; a < args && loop; a++) loop = unrollsToConstant(operand(call, a), 0);
                        if (loop) {
                            void *x = operand(call, 0), *y = operand(call, 1);
                            value = o == 2 ? minMaxSelect(false, sign, minMaxSelect(true, sign, x, y, call), operand(call, 2), call)
                                           : minMaxSelect(o == 1, sign, x, y, call);
                        }
                        if (!value) continue;
                        api.replaceAllUsesWith(call, value);
                        api.eraseFromParent(call);
                        folded++;
                        continue;
                    }
                    uint64_t r;
                    if (sign) {
                        int64_t x = sv[0];
                        if (o == 0) x = sv[1] < x ? sv[1] : x;
                        else if (o == 1) x = sv[1] > x ? sv[1] : x;
                        else { x = x > sv[1] ? x : sv[1]; x = x < sv[2] ? x : sv[2]; }  // clamp(x, lo, hi) = min(max(x, lo), hi)
                        r = (uint64_t)x & mask;
                    } else {
                        uint64_t x = v[0];
                        if (o == 0) x = v[1] < x ? v[1] : x;
                        else if (o == 1) x = v[1] > x ? v[1] : x;
                        else { x = x > v[1] ? x : v[1]; x = x < v[2] ? x : v[2]; }
                        r = x;
                    }
                    api.replaceAllUsesWith(call, api.constantIntGet(typeOf(call), r, false));
                    api.eraseFromParent(call);
                    folded++;
                }
            }
    return folded;
}

// `ulong(y) << k` (0 < k < 32) lost the bits moving into the high half when y is an hadd / rhadd (a24; libAMDIL902
// seems to take their top bits as known zeros). Every such shift is built from the halves,
// `ulong(y << k) | ulong(y >> (32 - k)) << 32`, which is what the hardware runs anyway.
static unsigned zextShiftHalves(void *module) {
    if (disabled("AMD_ZEXT_SHIFT_FIX") || !api.binaryCreate || !api.castCreate) return 0;
    enum { kMax = 1024 };
    void *found[kMax];
    unsigned count = 0, rewritten = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
            if (*(void **)(block + kBlockParent) != function) return 0;
            for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                if (*(void **)(inst + kInstructionParent) != block) return 0;
                if (!isInstruction(inst, kOpcodeShl) || hungOffUses(inst) || numOperands(inst) != 2 || count == kMax) continue;
                void *type = typeOf(inst), *ext = operand(inst, 0);
                uint64_t k;
                if (typeID(type) != kTypeInteger || intBits(type) != 64 || !isInstruction(ext, kOpcodeZExt) || hungOffUses(ext) ||
                    numOperands(ext) != 1 || intBits(typeOf(operand(ext, 0))) != 32 || !constantIntValue(operand(inst, 1), &k) || k == 0 || k >= 32)
                    continue;
                found[count++] = inst;
            }
        }
    }
    for (unsigned c = 0; c < count; c++) {
        void *inst = found[c], *y = operand(operand(inst, 0), 0), *i32 = typeOf(y), *i64 = typeOf(inst);
        uint64_t k;
        constantIntValue(operand(inst, 1), &k);
        void *low = api.castCreate(kOpcodeZExt, api.binaryCreate(kOpcodeShl, y, api.constantIntGet(i32, k, false), &kNoName, inst), i64, &kNoName, inst);
        void *carry = api.castCreate(kOpcodeZExt, api.binaryCreate(kOpcodeLShr, y, api.constantIntGet(i32, 32 - k, false), &kNoName, inst), i64, &kNoName, inst);
        void *value = api.binaryCreate(kOpcodeOrBits, low, api.binaryCreate(kOpcodeShl, carry, api.constantIntGet(i64, 32, false), &kNoName, inst), &kNoName, inst);
        api.replaceAllUsesWith(inst, value);
        api.eraseFromParent(inst);
        rewritten++;
    }
    return rewritten;
}

// An or using `zext(a != 0) & ~b` crashed libAMDIL902's bit-field-insert combine (AnalyzeBFICombine reads operands of
// an operand that has none) (a26). Such an and is built as `select (a != 0), (~b & 1), 0`, one v_cndmask.
enum { kOpcodeXorNot = 28 };
static unsigned boolAndNotSelects(void *module) {
    if (disabled("AMD_BOOL_AND_NOT_FIX") || !api.binaryCreate || !api.userNew || !api.selectInit) return 0;
    enum { kMax = 256 };
    void *found[kMax];
    unsigned count = 0, rewritten = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *block = bn - kBlockNode, *insts = block + kBlockInstructions;
            if (*(void **)(block + kBlockParent) != function) return 0;
            for (char *in = nextNode(insts); in != insts; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                if (*(void **)(inst + kInstructionParent) != block) return 0;
                if (!isInstruction(inst, kOpcodeAnd) || hungOffUses(inst) || numOperands(inst) != 2 || typeID(typeOf(inst)) != kTypeInteger ||
                    count == kMax)
                    continue;
                bool shape = false;
                for (unsigned k = 0; k < 2 && !shape; k++) {
                    void *ext = operand(inst, k), *other = operand(inst, 1 - k);
                    uint64_t ones;
                    shape = isInstruction(ext, kOpcodeZExt) && !hungOffUses(ext) && numOperands(ext) == 1 && intBits(typeOf(operand(ext, 0))) == 1 &&
                            isInstruction(other, kOpcodeXorNot) && !hungOffUses(other) && numOperands(other) == 2 &&
                            constantIntValue(operand(other, 1), &ones) && ((ones + 1) & ((intBits(typeOf(inst)) == 64 ? 0 : (1ull << intBits(typeOf(inst)))) - 1)) == 0;
                }
                bool orUser = false;
                for (void *use = firstUse(inst); use && shape && !orUser; use = nextUse(use)) orUser = isInstruction(api.getUser(use), kOpcodeOrBits);
                if (shape && orUser) found[count++] = inst;
            }
        }
    }
    for (unsigned c = 0; c < count; c++) {
        void *inst = found[c], *type = typeOf(inst);
        unsigned k = isInstruction(operand(inst, 0), kOpcodeZExt) && intBits(typeOf(operand(operand(inst, 0), 0))) == 1 ? 0 : 1;
        void *condition = operand(operand(inst, k), 0);
        void *bit = api.binaryCreate(kOpcodeAnd, operand(inst, 1 - k), api.constantIntGet(type, 1, false), &kNoName, inst);
        char *select = api.userNew(96, 3);
        api.selectInit(select, condition, bit, api.constantIntGet(type, 0, false), &kNoName, inst);
        api.replaceAllUsesWith(inst, select);
        api.eraseFromParent(inst);
        rewritten++;
    }
    return rewritten;
}

static unsigned singleBitTests(void *module) {
    if (disabled("AMD_BIT_TEST_FIX") || !api.functionTypeGet || !api.getOrInsertFunction) return 0;
    unsigned rewritten = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return rewritten;  // layout mismatch: leave the module alone
        if (nextNode(blocks) == blocks) continue;
        rewritten += singleBitTestsAsExtracts(module, function, api.getInt32Ty(api.getContext(function)));
    }
    return rewritten;
}

// Xcode 26's front end writes a constexpr sampler (!air.sampler_states) as a [2 x i64] constant (the word with bit 63
// clear, then 0); libAMDIL902's ILSetupConstantSampler only reads the older one-word form (bit 63 set), so the sampler
// read as 0 (i05). Each such global gets the one-word initializer and keeps its declared type (it's read, then erased).
// Metadata (LLVM 5): kind u8 @0; MDNode: NumOperands u32 @8, operands (Metadata *) right before the node;
// ConstantAsMetadata (kind 1): Value * @0x80, after Metadata (8 bytes) and its ReplaceableMetadataImpl base (Context,
// NextIndex, a SmallDenseMap with 4 inline buckets: 120 bytes). The global found there must name this module as its
// parent. ConstantDataSequential: DataElements @24.
enum { kMDNodeNumOperands = 8, kMDTupleKind = 4, kConstantAsMetadataKind = 1, kValueAsMetadataValue = 0x80, kConstantDataElements = 24 };
static unsigned twoWordSamplerStates(void *module) {
    if (disabled("AMD_SAMPLER_STATE_FIX") || !api.getNamedMetadata || !api.namedMDNumOperands || !api.namedMDGetOperand ||
        !api.setInitializer)
        return 0;
    Twine name = {"air.sampler_states", NULL, kTwineCString, kTwineEmpty};
    void *states = api.getNamedMetadata(module, &name);
    if (!states) return 0;
    unsigned fixed = 0;
    void *i64 = NULL;
    for (unsigned i = 0, n = api.namedMDNumOperands(states); i < n; i++) {
        char *node = api.namedMDGetOperand(states, i);  // !{!"air.sampler_state", [2 x i64] addrspace(2)* @sampler}
        if (!node || *(uint32_t *)(node + kMDNodeNumOperands) != 2) continue;
        char *global = ((char **)node)[-1];
        if (!global || *(unsigned char *)global != kConstantAsMetadataKind) continue;
        global = *(char **)(global + kValueAsMetadataValue);
        if (!global || *(void **)(global + kFunctionParent) != module) continue;  // GlobalValue::Parent, as for functions
        if (hungOffUses(global) || numOperands(global) != 1) continue;  // a global with an initializer
        char *words = operand(global, 0);
        void *type = words ? typeOf(words) : NULL;
        if (!i64 && type) i64 = api.getInt64Ty(api.getContext(global));
        if (!type || typeID(type) != kTypeArray || arrayLength(type) != 2 || elementType(type) != i64) continue;
        const uint64_t *data = *(const uint64_t **)(words + kConstantDataElements);
        if (!data || (data[0] >> 63) || data[1]) continue;  // not the two-word form described above
        api.setInitializer(global, api.constantIntGet(i64, data[0] | 1ull << 63, false));
        fixed++;
    }
    return fixed;
}

// A pixel function's input that it interpolates itself, `interpolant<float3, interpolation::perspective>` (Vulkan's interpolateAtOffset and the
// like through MoltenVK), ends the compiler: ILAsmPrinter::EmitInputDeclarations looks the type's name up in a table that has float, float2, float4
// and the same of half, but none of three numbers, and aborts (a68). Such an input is declared with four; the shader still takes three of them. The names
// are copied out of the metadata in ILEntryFunc::initialize, which the driver calls before compileShader. The functions that interpolate have no form for
// three either (the type legalizer jumps into nowhere), so they are asked for four, too.
static void *metadataOperand(char *node, unsigned index) { return ((void **)node)[(int)index - (int)*(uint32_t *)(node + kMDNodeNumOperands)]; }
static unsigned declaredWithFour(void *context, char *input) {
    void *interpolated = api.mdStringGet(context, "air.interpolation_function", strlen("air.interpolation_function"));
    void *three[] = {api.mdStringGet(context, "float3", 6), api.mdStringGet(context, "half3", 5)};
    void *four[] = {api.mdStringGet(context, "float4", 6), api.mdStringGet(context, "half4", 5)};
    const unsigned count = *(uint32_t *)(input + kMDNodeNumOperands);
    unsigned typeIndex = count, kind = 0;
    bool isInterpolated = false;
    for (unsigned n = 0; n < count; n++) {
        void *word = metadataOperand(input, n);
        isInterpolated |= word == interpolated;
        for (unsigned k = 0; k < 2; k++) if (word == three[k]) typeIndex = n, kind = k;
    }
    if (!isInterpolated || typeIndex == count) return 0;
    api.mdReplaceOperandWith(input, typeIndex, four[kind]);
    return 1;
}
static unsigned threeInterpolatedNumbers(void *module) {
    if (disabled("AMD_INTERPOLATED_THREE_FIX") || !api.getNamedMetadata || !api.namedMDNumOperands || !api.namedMDGetOperand || !api.mdStringGet ||
        !api.mdReplaceOperandWith)
        return 0;
    Twine name = {"air.fragment", NULL, kTwineCString, kTwineEmpty};
    void *functions = api.getNamedMetadata(module, &name);
    unsigned fixed = 0;
    for (unsigned i = 0, n = functions ? api.namedMDNumOperands(functions) : 0; i < n; i++) {
        char *node = api.namedMDGetOperand(functions, i);  // !{the function, !{its outputs}, !{its inputs}}
        if (!node || *(uint32_t *)(node + kMDNodeNumOperands) < 3) continue;
        char *function = metadataOperand(node, 0), *inputs = metadataOperand(node, 2);
        if (!function || *(unsigned char *)function != kConstantAsMetadataKind || !inputs || *(unsigned char *)inputs != kMDTupleKind) continue;
        void *context = api.getContext(*(void **)(function + kValueAsMetadataValue));
        for (unsigned k = 0; k < *(uint32_t *)(inputs + kMDNodeNumOperands); k++) {
            char *input = metadataOperand(inputs, k);
            if (input && *(unsigned char *)input == kMDTupleKind) fixed += declaredWithFour(context, input);
        }
    }
    return fixed;
}

static unsigned threeOfFourInterpolated(void *module) {
    static const char kInterpolates[] = "air.interpolate_", *const kThree[] = {".v3f32", ".v3f16"}, *const kFour[] = {".v4f32", ".v4f16"};
    if (disabled("AMD_INTERPOLATED_THREE_FIX") || !api.undefGet) return 0;
    unsigned rewritten = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *node = nextNode(functions); node != functions; node = nextNode(node)) {
        void *function = node - kFunctionNode, *next;
        const StringRef name = api.getName(function);
        char fourName[64];
        const size_t suffix = strlen(kThree[0]);
        if (name.size < strlen(kInterpolates) + suffix || name.size >= sizeof fourName || strncmp(name.data, kInterpolates, strlen(kInterpolates))) continue;
        const char *type = name.data + name.size - suffix;
        const int kind = !strncmp(type, kThree[0], suffix) ? 0 : !strncmp(type, kThree[1], suffix) ? 1 : -1;
        if (kind < 0) continue;
        snprintf(fourName, sizeof fourName, "%.*s%s", (int)(name.size - suffix), name.data, kFour[kind]);
        for (void *use = firstUse(function); use; use = next) {
            next = nextUse(use);
            void *call = api.getUser(use), *args[2];
            const unsigned count = isInstruction(call, kOpcodeCall) && !hungOffUses(call) ? numOperands(call) - 1 : 0;  // the input, and an offset or a sample
            if (!count || count > 2 || operand(call, count) != function) continue;
            for (unsigned a = 0; a < count; a++) args[a] = operand(call, a);
            void *context = api.getContext(function);
            CubeEmit e = {call, api.getFloatTy(context), api.getInt32Ty(context), api.getInt1Ty(context)};
            void *four = cgLibraryCall(&e, module, fourName, api.vectorTypeGet(elementType(typeOf(call)), 4), args, count);
            if (!four) break;
            void *three = api.undefGet(typeOf(call));
            for (unsigned lane = 0; lane < 3; lane++) three = cgSet(&e, three, cgLane(&e, four, lane), lane);
            api.replaceAllUsesWith(call, three);
            api.eraseFromParent(call);
            rewritten++;
        }
    }
    return rewritten;
}

// The high half of a 64-bit product whose operand has an unsigned average (hadd / rhadd) in its low half came out too
// low (a32; libAMDIL902 seems to drop the average's carries). Unsigned 32-bit hadd / rhadd zero-extended to 64 bits are
// built from bitwise arithmetic: hadd = (a & b) + ((a ^ b) >> 1), rhadd = (a | b) - ((a ^ b) >> 1).
static unsigned plainUnsignedAverages(void *module) {
    if (disabled("AMD_AVERAGE_FIX") || !api.binaryCreate) return 0;
    unsigned rewritten = 0;
    for (unsigned rounded = 0; rounded < 2; rounded++) {
        const char *name = rounded ? "air.rhadd.u.i32" : "air.hadd.u.i32";
        void *function = api.getFunction(module, name, strlen(name));
        if (!function) continue;
        for (void *use = firstUse(function); use;) {
            void *call = api.getUser(use);
            use = nextUse(use);
            if (!isCall(call, function, 3)) continue;
            void *a = operand(call, 0), *b = operand(call, 1), *type = typeOf(a);
            if (typeOf(b) != type || typeOf(call) != type || typeID(type) != kTypeInteger || intBits(type) != 32) continue;
            bool widened = false;
            for (void *u = firstUse(call); u; u = nextUse(u)) {
                void *user = api.getUser(u);
                if (isInstruction(user, kOpcodeZExt) && typeID(typeOf(user)) == kTypeInteger && intBits(typeOf(user)) == 64)
                    widened = true;
            }
            if (!widened) continue;
            void *different = api.binaryCreate(kOpcodeXorNot, a, b, &kNoName, call);
            void *half = api.binaryCreate(kOpcodeLShr, different, api.constantIntGet(type, 1, false), &kNoName, call);
            void *common = api.binaryCreate(rounded ? kOpcodeOrBits : kOpcodeAndBits, a, b, &kNoName, call);
            void *value = api.binaryCreate(rounded ? kOpcodeSub : kOpcodeAdd, common, half, &kNoName, call);
            api.replaceAllUsesWith(call, value);
            api.eraseFromParent(call);
            rewritten++;
        }
    }
    return rewritten;
}

// libAMDIL902's 64-bit multiply drops the high half of one factor from mul_hi when the other's high half is a large
// power of two (a34). Every scalar unsigned 64-bit mul_hi is built from the four 32 x 32-bit products of the halves,
// summed with the middle terms' carries in 64 bits.
static unsigned wideMulHi(void *module) {
    if (disabled("AMD_WIDE_MULHI_FIX") || !api.binaryCreate || !api.castCreate || !api.getFunction || !api.functionTypeGet ||
        !api.getOrInsertFunction)
        return 0;
    void *function = api.getFunction(module, "air.mul_hi.u.i64", strlen("air.mul_hi.u.i64"));
    if (!function) return 0;
    unsigned rewritten = 0;
    void *mulHi32 = NULL, *mulHi32Type = NULL;
    for (void *use = firstUse(function); use;) {
        void *call = api.getUser(use);
        use = nextUse(use);
        if (!isCall(call, function, 3)) continue;
        void *a = operand(call, 0), *b = operand(call, 1), *i64 = typeOf(call);
        if (typeOf(a) != i64 || typeOf(b) != i64 || typeID(i64) != kTypeInteger || intBits(i64) != 64) continue;
        void *i32 = api.getInt32Ty(api.getContext(call));
        if (!mulHi32) {
            void *params[2] = {i32, i32};
            mulHi32Type = api.functionTypeGet(i32, params, 2, false);
            mulHi32 = api.getOrInsertFunction(module, "air.mul_hi.u.i32", strlen("air.mul_hi.u.i32"), mulHi32Type);
            if (!mulHi32 || subclassID(mulHi32) != kValueFunction) return rewritten;  // a bitcast: another declaration
        }
        void *k32 = api.constantIntGet(i64, 32, false);
        #define OP(o, x, y) api.binaryCreate(o, x, y, &kNoName, call)
        #define CAST(o, x, t) api.castCreate(o, x, t, &kNoName, call)
        #define HI(x, y) ({ void *_args[2] = {x, y}; createCall(mulHi32, mulHi32Type, _args, 2, call); })
        // the halves, and each 32 x 32 bit product as a 32-bit mul (low) and mul_hi (high): no 64-bit multiply
        void *aL = CAST(kOpcodeTrunc, a, i32), *aH = CAST(kOpcodeTrunc, OP(kOpcodeLShr, a, k32), i32);
        void *bL = CAST(kOpcodeTrunc, b, i32), *bH = CAST(kOpcodeTrunc, OP(kOpcodeLShr, b, k32), i32);
        void *p0h = HI(aL, bL), *p1l = OP(kOpcodeMul2, aL, bH), *p1h = HI(aL, bH), *p2l = OP(kOpcodeMul2, aH, bL), *p2h = HI(aH, bL);
        void *p3l = OP(kOpcodeMul2, aH, bH), *p3h = HI(aH, bH);
        void *mid = OP(kOpcodeAdd, OP(kOpcodeAdd, CAST(kOpcodeZExt, p0h, i64), CAST(kOpcodeZExt, p1l, i64)), CAST(kOpcodeZExt, p2l, i64));
        void *p3 = OP(kOpcodeOrBits, OP(kOpcodeShl, CAST(kOpcodeZExt, p3h, i64), k32), CAST(kOpcodeZExt, p3l, i64));
        void *high = OP(kOpcodeAdd, OP(kOpcodeAdd, OP(kOpcodeAdd, p3, CAST(kOpcodeZExt, p1h, i64)), CAST(kOpcodeZExt, p2h, i64)),
                        OP(kOpcodeLShr, mid, k32));
        #undef OP
        #undef CAST
        #undef HI
        api.replaceAllUsesWith(call, high);
        api.eraseFromParent(call);
        rewritten++;
    }
    return rewritten;
}

// TEXATOMIC_DUMP_DIR=<dir> (debugging): each module as libAMDIL902 receives it and after this library's jobs, as
// <dir>/module-<pid>-<n>-{in,out}.ll (llvm::Module::dump writes to stderr, which is pointed at the file meanwhile).
static void dumpModuleToFile(void *module, const char *tag, int serial) {
    const char *dir = getenv("TEXATOMIC_DUMP_DIR");
    if (!dir || !api.moduleDump) return;
    char path[1024];
    snprintf(path, sizeof path, "%s/module-%d-%d-%s.ll", dir, getpid(), serial, tag);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    fflush(stderr);
    int saved = dup(2);
    dup2(fd, 2);
    close(fd);
    api.moduleDump(module);
    fflush(stderr);
    dup2(saved, 2);
    close(saved);
}

typedef struct {
    unsigned (*apply)(void *module);
    const char *logFormat;  // with %u for the count; NULL: the fix logs for itself
} ModuleFix;
// IL has no jumps, so code that is reached from both sides of an `if` without the sides having met is written twice. A round of
// "if (a) { ...; if (b) break; continue; } ...; if (c) break; ..." goes on from both sides: in a loop that libAMDIL902 unrolls, each round
// doubled the code (i114: 120,853 lines of IL for 12 rounds, 41 s). Such loops stay loops. Only loops small enough to be unrolled count.
enum { kMaxLoopBlocks = 64 };
typedef struct {
    unsigned count, next[kMaxLoopBlocks][2];  // the places of a block's successors in the loop, or kOutside
    void *block[kMaxLoopBlocks], *last[kMaxLoopBlocks];
} SmallLoop;
enum { kOutside = kMaxLoopBlocks };
static void *lastInstruction(void *block) { return (char *)prevNode((char *)block + kBlockInstructions) - kInstructionNode; }
static unsigned placeInLoop(const SmallLoop *loop, void *block) {
    for (unsigned k = 0; k < loop->count; k++) if (loop->block[k] == block) return k;
    return kOutside;
}
static unsigned successors(void *last, void *out[2]) {  // 0 for anything but a plain or a conditional branch
    if (!isInstruction(last, kOpcodeBr) || hungOffUses(last)) return 0;
    const unsigned operands = numOperands(last);
    if (operands != 1 && operands != 3) return 0;
    out[0] = operand(last, operands - 1);
    if (operands == 3) out[1] = operand(last, 1);
    return operands == 3 ? 2 : 1;
}
// The loop that starts with blocks[0] and whose last way back is in blocks[count - 1]: the blocks between them that lead back to the start.
static bool collectLoop(void **blocks, unsigned count, SmallLoop *loop) {
    if (count > kMaxLoopBlocks) return false;
    bool has[kMaxLoopBlocks] = {false}, grows = true;
    has[0] = true;
    while (grows) {
        grows = false;
        for (unsigned b = count; b-- > 1;) {
            void *to[2];
            for (unsigned n = has[b] ? 0 : successors(lastInstruction(blocks[b]), to); n-- > 0;)
                for (unsigned k = 0; k < count && !has[b]; k++) if (has[k] && blocks[k] == to[n]) has[b] = grows = true;
        }
    }
    loop->count = 0;
    for (unsigned b = 0; b < count; b++) if (has[b]) loop->block[loop->count++] = blocks[b];
    for (unsigned k = 0; k < loop->count; k++) {
        void *to[2], *last = loop->last[k] = lastInstruction(loop->block[k]);
        const unsigned ways = successors(last, to);
        if (!ways) return false;
        for (unsigned n = 0; n < 2; n++) loop->next[k][n] = placeInLoop(loop, to[n < ways ? n : 0]);
    }
    return true;
}
static bool leavesWithout(const SmallLoop *loop, unsigned from, unsigned avoided) {  // a way out of the loop that doesn't pass `avoided`
    bool seen[kMaxLoopBlocks] = {false};
    unsigned open[kMaxLoopBlocks], count = 0;
    for (open[count++] = from, seen[from] = true; count;) {
        const unsigned k = open[--count];
        for (unsigned n = 0; n < 2; n++) {
            const unsigned to = loop->next[k][n];
            if (to == kOutside) return true;
            if (to != avoided && !seen[to]) seen[to] = true, open[count++] = to;
        }
    }
    return false;
}
static bool roundsFork(const SmallLoop *loop) {  // the sides of a branch both go on in the loop, and don't always meet there
    for (unsigned k = 0; k < loop->count; k++) {
        if (loop->next[k][0] == loop->next[k][1] || loop->next[k][0] == kOutside || loop->next[k][1] == kOutside) continue;
        bool meet = false;
        for (unsigned at = 0; at < loop->count && !meet; at++) meet = at != k && !leavesWithout(loop, k, at);
        if (!meet) return true;
    }
    return false;
}
static bool hasFixedCount(const SmallLoop *loop) {
    for (unsigned k = 0; k < loop->count; k++)
        if ((loop->next[k][0] == kOutside) != (loop->next[k][1] == kOutside) && counterCompare(operand(loop->last[k], 0))) return true;
    return false;
}
static unsigned rolledForkingLoops(void *module) {
    if (disabled("AMD_FORKING_LOOP_FIX") || !canKeepRolled()) return 0;
    unsigned kept = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return kept;  // layout mismatch: leave the module alone
        for (char *start = nextNode(blocks); start != blocks; start = nextNode(start)) {
            void *between[kMaxLoopBlocks], *backwards[kMaxLoopBlocks];
            unsigned count = 0, ways = 0, upToLast = 0;
            for (char *bn = start; bn != blocks && count < kMaxLoopBlocks; bn = nextNode(bn)) {
                void *to[2], *block = between[count++] = bn - kBlockNode;
                for (unsigned n = successors(lastInstruction(block), to); n-- > 0;)
                    if (to[n] == start - kBlockNode) { backwards[ways++] = lastInstruction(block), upToLast = count; break; }
            }
            SmallLoop loop;
            if (ways && collectLoop(between, upToLast, &loop) && hasFixedCount(&loop) && roundsFork(&loop))
                kept += keepRolled(api.getContext(function), backwards, ways);
        }
    }
    return kept;
}

enum { kTypeHalf = 1, kTypeFloat = 2, kTypeDouble = 3 };
static uint64_t allocatedSize(void *type) {  // or 0 if it isn't a type of a table
    switch (typeID(type)) {
        case kTypeHalf: return 2;
        case kTypeFloat: return 4;
        case kTypeDouble: return 8;
        case kTypeInteger: return typeSubclassData(type) / 8;
        case kTypeArray: return allocatedSize(elementType(type)) * arrayLength(type);
        case kTypeStruct: return numContainedTypes(type) == 1 ? allocatedSize(elementType(type)) : 0;
        case kTypeVector: {
            const uint64_t used = allocatedSize(elementType(type)) * arrayLength(type);
            uint64_t aligned = 1;
            while (aligned < used) aligned *= 2;
            return used ? aligned : 0;
        }
        default: return 0;
    }
}

// Copies and clears of structs of bytes or half-words, as in `struct Normal { packed_half3 n; }; out[i] = in[i];`. libAMDIL902 does them number by number
// and then joins neighbours into words that it takes for aligned, so that the words next to them were copied or cleared (a66). It leaves volatile ones
// alone. Those at a multiple of four bytes stay as they are.
typedef struct { uint64_t size, alignment; } TypeLayout;
static uint64_t roundedUp(uint64_t bytes, uint64_t alignment) { return (bytes + alignment - 1) / alignment * alignment; }
static TypeLayout layoutOf(void *type) {  // of a type of numbers; alignment 0: none of those
    enum { kPackedStruct = 2 };
    const TypeLayout none = {0, 0};
    switch (typeID(type)) {
        case kTypeStruct: {
            TypeLayout whole = {0, 1};
            for (unsigned k = 0; k < numContainedTypes(type); k++) {
                TypeLayout member = layoutOf((*(void ***)((char *)type + 16))[k]);
                if (!member.alignment) return none;
                if (typeSubclassData(type) & kPackedStruct) member.alignment = 1;
                whole.size = roundedUp(whole.size, member.alignment) + member.size;
                if (member.alignment > whole.alignment) whole.alignment = member.alignment;
            }
            whole.size = roundedUp(whole.size, whole.alignment);
            return whole;
        }
        case kTypeArray: {
            const TypeLayout element = layoutOf(elementType(type));
            return (TypeLayout){element.size * arrayLength(type), element.alignment};
        }
        default: {
            const uint64_t size = allocatedSize(type);
            return (TypeLayout){size, size};
        }
    }
}
static uint64_t memberPlace(void *structure, uint64_t member) {
    uint64_t place = 0;
    for (uint64_t k = 0; k <= member; k++) {
        const TypeLayout layout = layoutOf((*(void ***)((char *)structure + 16))[k]);
        if (!layout.alignment) return 1;  // not known
        if (!(typeSubclassData(structure) & 2)) place = roundedUp(place, layout.alignment);
        if (k < member) place += layout.size;
    }
    return place;
}
static bool isMultipleOfFour(void *pointer, int steps) {  // the distance from the start of the buffer
    enum { kWord = 4 };
    if (isInstruction(pointer, kOpcodeBitCast)) return steps && isMultipleOfFour(operand(pointer, 0), steps - 1);
    if (!isInstruction(pointer, kOpcodeGEP) || hungOffUses(pointer)) return subclassID(pointer) == kValueArgument || isInstruction(pointer, kOpcodeLoad);
    void *type = *(void **)((char *)pointer + kGEPSourceType);
    uint64_t fixed = 0;
    for (unsigned k = 1; k < numOperands(pointer); k++) {
        uint64_t index;
        const bool isFixed = subclassID(operand(pointer, k)) == kValueConstantInt && constantIntValue(operand(pointer, k), &index);
        if (k > 1 && typeID(type) == kTypeStruct) {
            if (!isFixed) return false;
            fixed += memberPlace(type, index);
            type = (*(void ***)((char *)type + 16))[index];
            continue;
        }
        if (k > 1) type = elementType(type);
        const TypeLayout layout = layoutOf(type);
        if (!layout.alignment || (!isFixed && layout.size % kWord)) return false;
        if (isFixed) fixed += index * layout.size;
    }
    return fixed % kWord == 0 && steps && isMultipleOfFour(operand(pointer, 0), steps - 1);
}
static bool isJoinedAtOddPlace(void *call) {
    enum { kTo = 0, kFrom = 1, kAlignment = 3, kIsVolatile = 4, kArguments = 5, kWord = 4, kFarEnough = 8 };
    if (!isInstruction(call, kOpcodeCall) || hungOffUses(call) || numOperands(call) != kArguments + 1) return false;
    void *called = operand(call, kArguments);
    const StringRef name = subclassID(called) == kValueFunction ? api.getName(called) : (StringRef){"", 0};
    uint64_t alignment, isVolatile;
    if (name.size < 9 || strncmp(name.data, "llvm.mem", 8) || !constantIntValue(operand(call, kAlignment), &alignment) || alignment >= kWord) return false;
    if (!constantIntValue(operand(call, kIsVolatile), &isVolatile) || (isVolatile & 1)) return false;
    for (unsigned k = kTo; k <= kFrom; k++) {
        void *pointer = operand(call, k);
        if (typeID(typeOf(pointer)) == kTypePointer && pointerAddressSpace(typeOf(pointer)) && !isMultipleOfFour(pointer, kFarEnough)) return true;
    }
    return false;
}
// Bytes or half-words copied one by one in a row, as in `to[0] = from[0]; to[1] = from[1]; ...`, are joined as well
static bool isFixedStep(void *pointer) {
    uint64_t index;
    return isInstruction(pointer, kOpcodeGEP) && !hungOffUses(pointer) && numOperands(pointer) == 2 && subclassID(operand(pointer, 1)) == kValueConstantInt &&
           constantIntValue(operand(pointer, 1), &index);
}
static bool isInRow(void *pointer) {
    void *start = isFixedStep(pointer) ? operand(pointer, 0) : pointer;
    unsigned steps = start != pointer;
    for (void *use = firstUse(start); use && steps < 2; use = nextUse(use)) steps += api.getUser(use) != pointer && isFixedStep(api.getUser(use));
    return steps >= 2 || (start == pointer && steps);
}
static bool isOddCopyInRow(void *store) {
    enum { kWord = 4, kFarEnough = 8 };
    if (!isInstruction(store, kOpcodeStore) || hungOffUses(store) || numOperands(store) != 2) return false;
    void *load = operand(store, 0), *to = operand(store, 1);
    if (!isInstruction(load, kOpcodeLoad) || hungOffUses(load) || numOperands(load) != 1) return false;
    void *from = operand(load, 0);
    if (!allocatedSize(typeOf(load)) || allocatedSize(typeOf(load)) >= kWord || !isInRow(to) || !isInRow(from)) return false;
    void *ends[] = {to, from};
    for (unsigned k = 0; k < 2; k++) {
        void *start = isFixedStep(ends[k]) ? operand(ends[k], 0) : ends[k];
        if (pointerAddressSpace(typeOf(start)) && !isMultipleOfFour(start, kFarEnough)) return true;
    }
    return false;
}
static void makeVolatile(void *access) { *(uint16_t *)((char *)access + 0x12) |= 1; }

// The front end makes one wide access of a small copy, such as a 32-bit one of four bytes, and says how it's aligned; libAMDIL902 doesn't look. It's done
// in volatile pieces of the size it's aligned to, each lane for itself.
typedef struct { void *pieceType, *pieces, *number, *before; unsigned pieceBits, laneBits; } PieceWise;
static unsigned statedAlignment(void *access) { return (1u << ((subclassData(access) >> 1) & 31)) >> 1; }  // 0: that of the type
static void *accessedPointer(void *access) { return operand(access, isInstruction(access, kOpcodeLoad) ? 0 : 1); }
static void *accessedType(void *access) { return isInstruction(access, kOpcodeLoad) ? typeOf(access) : typeOf(operand(access, 0)); }
static bool isWiderThanAligned(void *access) {
    enum { kWord = 4, kFarEnough = 8 };
    const bool loads = isInstruction(access, kOpcodeLoad);
    if ((!loads && !isInstruction(access, kOpcodeStore)) || hungOffUses(access) || numOperands(access) != (loads ? 1 : 2)) return false;
    void *pointer = accessedPointer(access), *lane = laneOrSelf(accessedType(access));
    const unsigned alignment = statedAlignment(access), space = pointerAddressSpace(typeOf(pointer));
    if (!space || space > 3 || !alignment || alignment >= kWord || (typeID(lane) != kTypeInteger && typeID(lane) != kTypeHalf && typeID(lane) != kTypeFloat)) return false;
    const unsigned lanes = typeID(accessedType(access)) == kTypeVector ? (unsigned)arrayLength(accessedType(access)) : 1;
    return allocatedSize(lane) && allocatedSize(lane) * lanes > alignment && !isMultipleOfFour(pointer, kFarEnough);
}
static void *pieceAt(const PieceWise *w, unsigned k) {
    void *index = api.constantIntGet(api.getInt32Ty(api.getContext(w->pieces)), k, false);
    return api.gepCreate(w->pieceType, w->pieces, (ArrayRef){&index, 1}, &kNoName, w->before);
}
static void *loadLane(const PieceWise *w, unsigned first) {
    void *lane = NULL;
    for (unsigned k = 0; k * w->pieceBits < w->laneBits; k++) {
        void *piece = api.userNew(96, 1);  // sizeof(LoadInst) is 56 in LLVM 5; extra room is harmless
        api.loadInst(piece, w->pieceType, pieceAt(w, first + k), &kNoName, true, w->before);
        if (w->laneBits > w->pieceBits) piece = api.castCreate(kOpcodeZExt, piece, w->number, &kNoName, w->before);
        if (k) piece = api.binaryCreate(kOpcodeShl, piece, api.constantIntGet(w->number, k * w->pieceBits, false), &kNoName, w->before);
        lane = lane ? api.binaryCreate(kOpcodeOrBits, lane, piece, &kNoName, w->before) : piece;
    }
    return lane;
}
static void storeLane(const PieceWise *w, unsigned first, void *lane) {
    for (unsigned k = 0; k * w->pieceBits < w->laneBits; k++) {
        void *piece = k ? api.binaryCreate(kOpcodeLShr, lane, api.constantIntGet(w->number, k * w->pieceBits, false), &kNoName, w->before) : lane;
        if (w->laneBits > w->pieceBits) piece = api.castCreate(kOpcodeTrunc, piece, w->pieceType, &kNoName, w->before);
        void *store = api.userNew(96, 2);
        api.storeInst(store, piece, pieceAt(w, first + k), w->before);
        makeVolatile(store);
    }
}
static void accessInPieces(void *access) {
    enum { kByteBits = 8 };
    void *context = api.getContext(access), *pointer = accessedPointer(access), *type = accessedType(access), *lane = laneOrSelf(type);
    void *i32 = api.getInt32Ty(context), *byte = api.getInt8Ty(context), *halfword = api.getInt16Ty(context);
    const unsigned laneBytes = (unsigned)allocatedSize(lane), alignment = statedAlignment(access), pieceBytes = alignment < laneBytes ? alignment : laneBytes;
    const bool isVector = typeID(type) == kTypeVector, loads = isInstruction(access, kOpcodeLoad), isNumber = typeID(lane) == kTypeInteger;
    PieceWise w = {.pieceType = pieceBytes == 1 ? byte : halfword, .before = access, .pieceBits = pieceBytes * kByteBits, .laneBits = laneBytes * kByteBits};
    w.number = isNumber ? lane : laneBytes == 2 ? halfword : i32;
    w.pieces = api.castCreate(kOpcodeBitCast, pointer, api.pointerTypeGet(w.pieceType, pointerAddressSpace(typeOf(pointer))), &kNoName, access);
    void *whole = loads ? isVector ? api.undefGet(type) : NULL : operand(access, 0);
    for (unsigned k = 0; k < (isVector ? arrayLength(type) : 1); k++) {
        void *index = api.constantIntGet(i32, k, false), *value = whole;
        const unsigned first = k * laneBytes / pieceBytes;
        if (loads) {
            value = loadLane(&w, first);
            if (!isNumber) value = api.castCreate(kOpcodeBitCast, value, lane, &kNoName, access);
            if (!isVector) { whole = value; continue; }
            void *insert = api.userNew(96, 3);
            api.insertElement(insert, whole, value, index, &kNoName, access);
            whole = insert;
        } else {
            if (isVector) value = api.userNew(96, 2), api.extractElement(value, whole, index, &kNoName, access);
            if (!isNumber) value = api.castCreate(kOpcodeBitCast, value, w.number, &kNoName, access);
            storeLane(&w, first, value);
        }
    }
    if (loads) api.replaceAllUsesWith(access, whole);
    api.eraseFromParent(access);
}
static unsigned smallNumbersOneByOne(void *module) {
    if (disabled("AMD_UNALIGNED_COPY_FIX")) return 0;
    enum { kMaxAccesses = 1024 };
    void *accesses[kMaxAccesses];
    unsigned changed = 0, found = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *instructions = bn - kBlockNode + kBlockInstructions;
            for (char *in = nextNode(instructions); in != instructions; in = nextNode(in)) {
                char *inst = in - kInstructionNode;
                if (found < kMaxAccesses && isWiderThanAligned(inst)) accesses[found++] = inst;
                if (isOddCopyInRow(inst)) makeVolatile(inst), makeVolatile(operand(inst, 0)), changed++;
                if (!isJoinedAtOddPlace(inst)) continue;
                void *isVolatile = operand(inst, 4);
                api.replaceUsesOfWith(inst, isVolatile, api.constantIntGet(typeOf(isVolatile), 1, false));
                changed++;
            }
        }
    }
    for (unsigned k = 0; k < found; k++) accessInPieces(accesses[k]);
    return changed + found;
}

// A walk by bytes over a function's own rows, `((thread uchar *)&s)[i]` over a uchar s[3][4], is s[0][i] by the time it gets here. libAMDIL902's SROA picks
// among the bytes of row 0 alone, so that any place behind them gave byte 0 (a67). As a step from the row's start it leaves the variable in memory. Only for
// bytes: the language doesn't allow such walks by other types, and the M3's compiler gets those wrong as well.
static bool staysBelow(void *index, uint64_t length) {
    enum { kOpcodeURemainder = 20 };
    uint64_t limit;
    while (isInstruction(index, kOpcodeZExt)) index = operand(index, 0);
    if (subclassID(index) == kValueConstantInt) return constantIntValue(index, &limit) && limit < length;
    if (isInstruction(index, kOpcodeURemainder)) return subclassID(operand(index, 1)) == kValueConstantInt && constantIntValue(operand(index, 1), &limit) && limit <= length;
    for (unsigned k = 0; isInstruction(index, kOpcodeAndBits) && k < 2; k++)
        if (subclassID(operand(index, k)) == kValueConstantInt && constantIntValue(operand(index, k), &limit) && limit < length) return true;
    return false;
}
static bool canLeaveItsRow(void *gep) {
    if (!isInstruction(gep, kOpcodeGEP) || hungOffUses(gep) || numOperands(gep) < 3 || pointerAddressSpace(typeOf(gep))) return false;
    void *type = *(void **)((char *)gep + kGEPSourceType), *variable = operand(gep, 0);
    const unsigned last = numOperands(gep) - 1;
    for (unsigned k = 2; k < last; k++) {
        uint64_t member = 0;
        if (typeID(type) == kTypeStruct && (!constantIntValue(operand(gep, k), &member) || member >= numContainedTypes(type))) return false;
        type = typeID(type) == kTypeStruct ? (*(void ***)((char *)type + 16))[member] : elementType(type);
    }
    if (typeID(type) != kTypeArray || typeID(elementType(type)) != kTypeInteger || allocatedSize(elementType(type)) != 1) return false;
    while (isInstruction(variable, kOpcodeGEP) || isInstruction(variable, kOpcodeBitCast)) variable = operand(variable, 0);
    const bool isWholeVariable = isInstruction(variable, kOpcodeAlloca) && layoutOf(elementType(typeOf(variable))).size == arrayLength(type);
    return !isWholeVariable && !staysBelow(operand(gep, last), arrayLength(type));
}
static unsigned byteWalksInMemory(void *module) {
    if (disabled("AMD_BYTE_WALK_FIX")) return 0;
    enum { kMaxWalks = 256, kMaxIndices = 8 };
    void *walks[kMaxWalks];
    unsigned found = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *fn = nextNode(functions); fn != functions; fn = nextNode(fn)) {
        char *function = fn - kFunctionNode, *blocks = function + kFunctionBlocks;
        if (*(void **)(function + kFunctionParent) != module) return 0;  // layout mismatch: leave the module alone
        for (char *bn = nextNode(blocks); bn != blocks; bn = nextNode(bn)) {
            char *instructions = bn - kBlockNode + kBlockInstructions;
            for (char *in = nextNode(instructions); in != instructions; in = nextNode(in))
                if (found < kMaxWalks && canLeaveItsRow(in - kInstructionNode) && numOperands(in - kInstructionNode) <= kMaxIndices + 1) walks[found++] = in - kInstructionNode;
        }
    }
    for (unsigned k = 0; k < found; k++) {
        void *walk = walks[k], *indices[kMaxIndices], *index = operand(walk, numOperands(walk) - 1);
        const unsigned count = numOperands(walk) - 1;
        for (unsigned n = 0; n < count; n++) indices[n] = operand(walk, n + 1);
        indices[count - 1] = api.constantIntGet(typeOf(index), 0, false);
        void *row = api.gepCreate(*(void **)((char *)walk + kGEPSourceType), operand(walk, 0), (ArrayRef){indices, count}, &kNoName, walk);
        api.replaceAllUsesWith(walk, api.gepCreate(api.getInt8Ty(api.getContext(walk)), row, (ArrayRef){&index, 1}, &kNoName, walk));
    }
    return found;
}

static const ModuleFix kModuleFixes[] = {
    {fixEscapedHandleLoads, NULL},
    {keepCompareNaNs, "%u function(s) compiled with NaN-safe compares"},
    {ldexpHalfAsFloat, "%u half ldexp call(s) computed as float"},
    {shiftIntegerGatherCoords, "%u integer gather(s): coordinates shifted half a texel"},
    {cubeIntegerGathers, "%u integer cube gather(s): 4 samples each"},
    {gradientSamplesAtLevel, "%u cube sample(s) or depth comparison(s) with gradients taken at the level they select"},
    {wideSampleCoordinates, "%u integer read(s) of multisampled textures at 32-bit coordinates"},
    {depthSamplesAsColor, "%u read(s) of multisampled depth arrays done as color"},
    {helperThreadsTurnedRound, "%u question(s) for helper threads turned round"},
    {quadGroupsOfActiveThreads, "%u quad-group function(s) worked out from the active threads"},
    {groupCallsApart, "%u question(s) to SIMD groups kept where they are"},
    {clampCubeArrayIndices, "%u cube array index(es) clamped"},
    {loadThreadgroupBoolsAsBytes, "%u threadgroup bool load(s) done as bytes"},
    {twoWordSamplerStates, "%u constexpr sampler(s) rewritten in the one-word form"},
    {exactUnpackNorm, "%u unpack call(s) computed exactly"},
    {floatAtomicsAsInteger, "%u float atomic(s) done on the integer bits"},
    {boolAndNotSelects, "%u and(s) of a bool with a not built as selects"},
    {rolledOuterLoops, "%u outer loop(s) around divergent loops kept rolled"},
    {rolledForkingLoops, "%u loop(s) that go on from both sides of a branch kept rolled"},
    {plainUnsignedAverages, "%u unsigned average(s) built with bitwise arithmetic"},
    {wideMulHi, "%u 64-bit mul_hi call(s) built from 32-bit halves"},
    {zextShiftHalves, "%u zext shift(s) built from halves"},
    {constantMinMax, "%u min/max/clamp call(s) with constant arguments folded"},
    {wideLanesByIndex, "%u lane(s) of 64-bit vectors picked with comparisons"},
    {signsOfWidenedNumbers, "%u char(s) or short(s) made 64 bits wide in halves"},
    {wideCompares, "%u 64-bit comparison(s) done on the 32-bit halves"},
    {wideBitBranches, "%u branch(es) on bits of a 64-bit value tested through extract_bits"},
    {shiftedDividends, "%u signed division(s) of a cut 64-bit value: dividend built from the halves"},
    {bitcastLaneExtracts, "%u vector bitcast(s) to narrower lanes built lane by lane"},
    {narrowUnsignedConstants, "%u narrow division(s), shift(s) or comparison(s) done in 32 bits"},
    {singleBitTests, "%u single-bit test(s) done as bit-field extracts"},
    {plainSaturatingAddSub, "%u unsigned saturating add/sub call(s) done as arithmetic"},
    {plainSignedSaturation, "%u signed 8- and 16-bit saturating add/sub call(s) done as arithmetic"},
    {packSignedFields, "%u snorm10a2 pack(s) done field by field"},
    {rotatesAsShifts, "%u rotate call(s) done as shifts"},
    {halfTanhsInRange, "%u tanh call(s) on halves kept in range"},
    {privateArrayIndexedStores, "%u variable-index private array store(s) done per element"},
    {smallNumbersOneByOne, "%u cop(ies) or clear(s) of small numbers at odd places done one by one"},
    {byteWalksInMemory, "%u walk(s) by bytes that may leave their row kept in memory"},
    {threeOfFourInterpolated, "%u interpolation(s) of three numbers taken from four"},
};

// One line per fix that changed something: "[texatomic] <format with the count>".
static void logCount(const char *format, unsigned count) {
    char message[512];
    snprintf(message, sizeof message, format, count);
    fprintf(stderr, "[texatomic] %s\n", message);
}
static void applyModuleFixes(void *module) {
    for (size_t i = 0; i < sizeof kModuleFixes / sizeof *kModuleFixes; i++) {
        unsigned changes = kModuleFixes[i].apply(module);
        if (changes && logging() && kModuleFixes[i].logFormat) logCount(kModuleFixes[i].logFormat, changes);
    }
}
// TEXATOMIC_LLVM_ARGS="-print-after-all ...": libAMDIL902's LLVM options, for diagnostics
static void parseLLVMOptionsOnce(void) {
    static bool optionsParsed;
    const char *llvmArgs = getenv("TEXATOMIC_LLVM_ARGS");
    if (!llvmArgs || !api.parseOptions || optionsParsed) return;
    optionsParsed = true;
    const char *argv[16] = {"libAMDIL902"};
    int argc = 1;
    char *copy = strdup(llvmArgs);
    for (char *save, *t = strtok_r(copy, " ", &save); t && argc < 16; t = strtok_r(NULL, " ", &save)) argv[argc++] = t;
    api.parseOptions(argc, argv, "");
}

// A call through a visible_function_table has no function to compile in, and crashes the compiler service, which macOS starts again only after 10
// seconds: each such shader kept an app waiting, and gave it no reason. It's refused before libAMDIL902 sees it, unless no path gets there. (n90)
static bool callsThroughTable(void *instruction) {
    if (!isInstruction(instruction, kOpcodeCall) || hungOffUses(instruction)) return false;
    const unsigned called = subclassID(operand(instruction, numOperands(instruction) - 1));
    return called == kValueArgument || called >= kValueInstruction;
}
static bool blockCallsThroughTable(char *block) {
    char *instructions = block + kBlockInstructions;
    for (char *node = nextNode(instructions); node != instructions; node = nextNode(node))
        if (callsThroughTable(node - kInstructionNode)) return true;
    return false;
}
static bool goesTo(void *last, void *block) {
    void *to[2];
    const unsigned ways = successors(last, to);
    uint64_t isTaken;
    if (ways == 2 && subclassID(operand(last, 0)) == kValueConstantInt && constantIntValue(operand(last, 0), &isTaken)) return to[isTaken & 1 ? 0 : 1] == block;
    for (unsigned n = 0; n < ways; n++) if (to[n] == block) return true;
    for (unsigned n = 0; !ways && n < numOperands(last); n++) if (operand(last, n) == block) return true;  // a switch
    return false;
}
static bool reachesTable(char *function) {
    char *blocks = function + kFunctionBlocks;
    size_t count = 0, open = 0, reached = 0;
    for (char *node = nextNode(blocks); node != blocks; node = nextNode(node)) count++;
    char **all = calloc(count + 1, sizeof *all);  // the reached ones first, in the order they were found
    count = 0;
    for (char *node = nextNode(blocks); all && node != blocks; node = nextNode(node)) all[count++] = node - kBlockNode;
    bool found = false;
    for (reached = count ? 1 : 0; open < reached && !found; open++) {
        found = blockCallsThroughTable(all[open]);
        for (size_t k = reached; k < count; k++) {
            if (!goesTo(lastInstruction(all[open]), all[k])) continue;
            char *block = all[k];
            all[k] = all[reached], all[reached++] = block;
        }
    }
    free(all);
    return found;
}
static bool hasTableCall(void *module) {
    if (disabled("AMD_REFUSE_TABLES_FIX")) return false;
    char *functions = (char *)module + kModuleFunctions;
    for (char *node = nextNode(functions); node != functions; node = nextNode(node)) {
        char *function = node - kFunctionNode;
        if (*(void **)(function + kFunctionParent) != module) return false;  // layout mismatch: leave the module alone
        bool calls = false;
        for (char *block = nextNode(function + kFunctionBlocks); block != function + kFunctionBlocks && !calls; block = nextNode(block))
            calls = blockCallsThroughTable(block - kBlockNode);
        if (calls && reachesTable(function)) return true;
    }
    return false;
}
// The plugin hands this string of its own to the app when the compiler says no.
typedef struct { size_t capacityAndIsLong, size; char *characters; } LongString;  // libc++'s std::string
static void setString(LongString *string, const char *text) {
    const size_t size = strlen(text), capacity = (size + 16) & ~(size_t)15;
    if (string->capacityAndIsLong & 1) operatorDeleteArray(string->characters);
    string->characters = operatorNewArray(capacity);
    memcpy(string->characters, text, size + 1);
    string->size = size;
    string->capacityAndIsLong = capacity | 1;
}

static bool hookedInitializeEntry(void *entry, void *module, bool flag) {
    const unsigned changes = module && resolveAPI() ? threeInterpolatedNumbers(module) : 0;
    if (changes && logging()) logCount("%u interpolated input(s) of three numbers declared with four", changes);
    return initializeEntry(entry, module, flag);
}
static bool hookedCompileShader(void *module, void *il, void *a, void *b, void *c, void *d, void *e) {
    static int dumpSerial;
    int serial = dumpSerial++;
    if (module && resolveAPI()) dumpModuleToFile(module, "in", serial);
    if (module && resolveAPI() && hasTableCall(module)) {
        static const char reason[] = "This GPU's compiler does not support visible_function_table";
        if (logging()) fprintf(stderr, "[texatomic] refused: %s\n", reason);
        setString(e, reason);
        return false;
    }
    if (module && resolveAPI()) {
        parseLLVMOptionsOnce();
        if (getenv("TEXATOMIC_DUMP_MODULE") && api.moduleDump) api.moduleDump(module);  // the AIR libAMDIL902 receives
        applyModuleFixes(module);
        unsigned n = lowerTextureAtomics(module);
        if (logging()) fprintf(stderr, "[texatomic] compileShader: %u texture atomic call(s) lowered\n", n);
        dumpModuleToFile(module, "out", serial);
    } else if (logging()) {
        fprintf(stderr, "[texatomic] compileShader: LLVM API unavailable\n");
    }
    return compileShader(module, il, a, b, c, d, e);
}

// ---- step 2: IL --------------------------------------------------------------------------------------------------
enum { kSrcOptions = 0xe8, kSrcTokens = 0x108, kSrcSize = 0x110 };  // _SC_SRCSHADER fields (AMDShared dumpILWithData)

typedef struct { char *buf; size_t len, cap; } Text;

static void append(Text *t, const char *s, size_t n) {
    if (t->len + n + 1 > t->cap) {
        t->cap = (t->len + n + 1) * 2;
        t->buf = realloc(t->buf, t->cap);
    }
    memcpy(t->buf + t->len, s, n);
    t->len += n;
    t->buf[t->len] = 0;
}

static void appendFormatted(void *userData, char *unused, char *format, va_list args) {
    char small[512];
    va_list copy;
    va_copy(copy, args);
    int n = vsnprintf(small, sizeof small, format, copy);
    va_end(copy);
    if (n < 0) return;
    if ((size_t)n < sizeof small) { append(userData, small, n); return; }
    char *big = malloc(n + 1);
    vsnprintf(big, n + 1, format, args);
    append(userData, big, n);
    free(big);
}

// IL opcode stem for a tag's operation; exchange exists only in the returning (uav_read_) form.
static const char *ilOpName(unsigned tag) {
    bool isSigned = tag & kTagSigned;
    switch (tag & 0x7F) {
        case 1: return "add";
        case 2: return "sub";
        case 3: return isSigned ? "min" : "umin";
        case 4: return isSigned ? "max" : "umax";
        case 5: return "and";
        case 6: return "or";
        case 7: return "xor";
        case 8: return "xchg";
        case 9: return "cmp_xchg";
    }
    return NULL;
}

enum { kResultRegister = 7900 };  // r7900 + id holds the old value of returning atomic <id>; r7900 is a scratch dst

// The constant last written to component `comp` of register `reg` before line `before`: a mov_lit, possibly reached
// through plain register copies (mov rD.mask, rS.swizzle).
static bool findLiteral(char **lines, int before, const char *reg, char comp, uint32_t *value) {
    for (int depth = 0; depth < 8; depth++) {
        size_t regLen = strlen(reg);
        int index = comp == 'x' ? 0 : comp == 'y' ? 1 : comp == 'z' ? 2 : 3, i;
        const char *l = NULL, *dst = NULL;
        for (i = before - 1; i >= 0; i--) {
            l = lines[i];
            while (*l == ' ') l++;
            const char *space = strchr(l, ' ');
            if (!space) continue;
            dst = space + 1;
            if (strncmp(dst, reg, regLen) || (dst[regLen] != '.' && dst[regLen] != ',' && dst[regLen] != ' ')) continue;
            if (dst[regLen] == '.' && dst[regLen + 1 + index] != comp) continue;  // writes other components only
            break;
        }
        if (i < 0) return false;
        const char *src = strchr(dst, ',');
        if (!src) return false;
        if (!strncmp(l, "mov_lit ", 8)) {
            for (int k = 0; src && k < index; k++) src = strchr(src + 1, ',');
            if (!src) return false;
            *value = (uint32_t)strtoul(src + 1, NULL, 0);
            return true;
        }
        if (strncmp(l, "mov ", 4)) return false;  // computed, not a constant
        // mov rD.mask, rS[.swizzle]: follow component `comp` to its source component.
        char source[32], swizzle[8] = "xyzw";
        if (sscanf(src + 1, " %31[^.\n ].%4s", source, swizzle) < 1) return false;
        size_t sl = strlen(swizzle);
        comp = swizzle[index < (int)sl ? index : (int)sl - 1];
        static char follow[32];
        snprintf(follow, sizeof follow, "%s", source);
        reg = follow;
        before = i;
    }
    return false;
}

// Rewrites tagged stores into atomics and result placeholder loads into copies of the atomic's return register.
// Returns the number of atomics rewritten, or -1 if any tag or placeholder was left (the shader must then not run:
// a leftover placeholder loads from a bogus address).
static int rewriteIL(const char *in, Text *out) {
    char *copy = strdup(in);
    int lineCount = 0, cap = 1024, rewritten = 0, failed = 0;
    unsigned pendingLoad = 0;  // id whose placeholder address was just loaded, waiting for its raw load
    int pendingSince = 0;
    char **lines = malloc(cap * sizeof *lines);
    for (char *save, *l = strtok_r(copy, "\n", &save); l; l = strtok_r(NULL, "\n", &save)) {
        if (lineCount == cap) lines = realloc(lines, (cap *= 2) * sizeof *lines);
        lines[lineCount++] = l;
    }
    for (int i = 0; i < lineCount; i++) {
        const char *l = lines[i];
        char dim[32], fmt[32], coords[64], value[64], reg[32], desc[64], line[320];
        char comp;
        uint32_t lo, hi;
        if (sscanf(l, " uav_store_mip_ext_direct_type(%31[^)])_fmt(%31[^)]) mem0, %63[^,], %63[^,], %31[^.].%c, %63s",
                   dim, fmt, coords, value, reg, &comp, desc) == 7) {
            uint32_t tag;
            if (findLiteral(lines, i, reg, comp, &tag) && (tag & 0xFFFF0000) == kTagBase) {
                const char *op = ilOpName(tag & 0xFF);
                unsigned id = (tag >> 8) & 0xFF;
                if (!op) { failed++; continue; }
                int n;
                if (!strcmp(op, "cmp_xchg")) {  // value.x = new value, value.y = compare value
                    char base[64];
                    snprintf(base, sizeof base, "%.*s", (int)strcspn(value, "."), value);
                    n = snprintf(line, sizeof line, "uav_read_cmp_xchg_ext_direct_view(typed)_type(%s)_fmt(%s) r%u, %s, %s.x, %s.y, %s\n",
                                 dim, fmt, kResultRegister + id, coords, base, base, desc);
                } else if (id || !strcmp(op, "xchg"))  // returning form; an unused exchange result goes to the scratch dst
                    n = snprintf(line, sizeof line, "uav_read_%s_ext_direct_view(typed)_type(%s)_fmt(%s) r%u, %s, %s, %s\n",
                                 op, dim, fmt, kResultRegister + id, coords, value, desc);
                else
                    n = snprintf(line, sizeof line, "uav_%s_ext_direct_view(typed)_type(%s)_fmt(%s) %s, %s, %s\n",
                                 op, dim, fmt, coords, value, desc);
                append(out, line, n);
                rewritten++;
                continue;
            }
        }
        if (sscanf(l, " uav_store_mask_ext_direct_type(%31[^)])_fmt(%31[^)]) mem0, %63[^,], %63[^,], %63s",
                   dim, fmt, coords, value, desc) == 5 && !strcmp(dim, "buffer")) {
            uint32_t tag;
            char base[64];
            snprintf(base, sizeof base, "%.*s", (int)strcspn(value, "."), value);
            if (findLiteral(lines, i, base, 'w', &tag) && (tag & 0xFFFF0000) == kTagBase) {
                const char *op = ilOpName(tag & 0xFF);
                unsigned id = (tag >> 8) & 0xFF;
                if (!op) { failed++; continue; }
                int n;
                if (!strcmp(op, "cmp_xchg"))
                    n = snprintf(line, sizeof line, "uav_read_cmp_xchg_ext_direct_view(typed)_type(%s)_fmt(%s) r%u, %s, %s.x, %s.y, %s\n",
                                 dim, fmt, kResultRegister + id, coords, base, base, desc);
                else if (id || !strcmp(op, "xchg"))
                    n = snprintf(line, sizeof line, "uav_read_%s_ext_direct_view(typed)_type(%s)_fmt(%s) r%u, %s, %s, %s\n",
                                 op, dim, fmt, kResultRegister + id, coords, value, desc);
                else
                    n = snprintf(line, sizeof line, "uav_%s_ext_direct_view(typed)_type(%s)_fmt(%s) %s, %s, %s\n",
                                 op, dim, fmt, coords, value, desc);
                append(out, line, n);
                rewritten++;
                continue;
            }
        }
        // Placeholder address: mov_lit rN.xy__, <id>, 0x7A710000, ...
        if (sscanf(l, " mov_lit %31[^,], %x, %x", reg, &lo, &hi) == 3 && hi == (uint32_t)(kResultAddressBase >> 32) && lo &&
            lo <= kMaxResults) {
            if (pendingLoad) failed++;
            pendingLoad = lo;
            pendingSince = i;
        }
        // ...followed by the raw load whose destination is the atomic's result.
        if (pendingLoad && sscanf(l, " uav_raw_load_ext_direct_access(%*[^)]) %31[^,],", reg) == 1) {
            int n = snprintf(line, sizeof line, "mov %s, r%u.xxxx\n", reg, kResultRegister + pendingLoad);
            append(out, line, n);
            pendingLoad = 0;
            continue;
        }
        if (pendingLoad && i - pendingSince > 64) { failed++; pendingLoad = 0; }
        append(out, l, strlen(l));
        append(out, "\n", 1);
    }
    if (pendingLoad) failed++;
    free(lines);
    free(copy);
    return failed ? -1 : rewritten;
}

// ---- Southern Islands wait states ----------------------------------------------------------------------------------
// The GPU family AMDShared creates its SC instance for (AMDMTLCompilerPluginSCBase constructor).
static int scFamily;

static int hookedSCGetInstructionSet(int family, int revision, int deviceID) {
    scFamily = family;
    return SCGetInstructionSet(family, revision, deviceID);
}

// _SC_SI_HWSHADER_COMMON (AMDBronzeMTLCompilerPluginSC::compile*Shader, setupRelocationInfo): the caller's {code, size}
// pair that SC fills (the field then holds the code pointer), and the relocation count. Relocations point into the
// code; shaders that have any (none of the tested ones do) are left alone rather than guessing their offset units.
enum { kHwIsa = 0x1710, kHwIsaSize = 0x171c, kHwRelocCount = 0x1854, kFamilySI = 110 };

static void fixSIHazards(void *out, void **pair) {
    if (scFamily != kFamilySI || !pair || !pair[0] || pair[0] != *(void **)((char *)out + kHwIsa)) return;
    if (disabled("AMD_SI_HAZARD_FIX")) return;
    uint32_t bytes = *(uint32_t *)&pair[1], newBytes = 0, relocCount = *(uint32_t *)((char *)out + kHwRelocCount);
    unsigned inserted = 0;
    const char *unsupported = relocCount ? "relocations" : NULL, *l1Unsupported = NULL;
    // In place (no size change): loads from memory this shader also writes bypass the vector L1 (stale reads).
    unsigned glc = relocCount || disabled("AMD_SI_L1_FIX") ? 0 : siBypassL1ForWrittenResources(pair[0], bytes, &l1Unsupported);
    if (logging() && (glc || l1Unsupported)) fprintf(stderr, "[texatomic] SI: %u load(s) bypass L1%s%s\n", glc,
                                                     l1Unsupported ? ", L1 pass skipped: " : "", l1Unsupported ? l1Unsupported : "");
    uint32_t *fixed = relocCount ? NULL : siFixBufferLoadHazards(pair[0], bytes, &newBytes, &inserted, &unsupported);
    if (unsupported && logging()) fprintf(stderr, "[texatomic] SI: left unchanged (%s)\n", unsupported);
    if (!fixed) return;
    void *code = operatorNewArray(newBytes);
    memcpy(code, fixed, newBytes);
    free(fixed);
    operatorDeleteArray(pair[0]);
    pair[0] = code;
    *(uint32_t *)&pair[1] = newBytes;
    *(void **)((char *)out + kHwIsa) = code;
    *(uint32_t *)((char *)out + kHwIsaSize) = newBytes;
    if (logging()) fprintf(stderr, "[texatomic] SI: %u s_nop inserted (%u -> %u bytes)\n", inserted, bytes, newBytes);
}

// User data API slot 8 is the constant data segment, but libAMDIL902 also adds it to the address of a threadgroup
// variable materialized as a value (`i64add rX, <slot 8>, <LDS offset>`), so loads through such a pointer missed the
// variable (Blender EEVEE's depth of field; a04). In compute shaders that declare LDS those adds become
// `mov rX, <LDS offset>`; the slot-8 read stays for the constant-data loads. Not handled: a pointer to a program-scope
// constant formed in such a shader (its add looks the same). Returns the count.
static const char kThreadgroupBaseSlot[] = "dcl_user_data_api_slot(8) r8197.xy__\n";

// The register an IL line writes, if it writes one ("mov r12.xy__, ..." -> 12); -1 for lines without a destination
// (control flow, stores, descriptor setup).
static int writtenRegister(const char *line) {
    static const char *const kNoDest[] = {"if_", "else", "endif", "whileloop", "endloop", "break", "continue", "ret",
                                          "set_descriptor", "uav_raw_store", "uav_store", "uav_byte_store", "uav_short_store",
                                          "lds_store", "dcl_", "fence", "switch", "case", "default", "endswitch", "discard"};
    while (*line == ' ' || *line == '\t') line++;
    for (size_t i = 0; i < sizeof kNoDest / sizeof *kNoDest; i++) if (!strncmp(line, kNoDest[i], strlen(kNoDest[i]))) return -1;
    const char *space = strchr(line, ' ');
    unsigned reg;
    return space && sscanf(space + 1, "r%u", &reg) == 1 ? (int)reg : -1;
}

static int dropThreadgroupBase(const char *in, Text *out) {
    int n = 0, base = -1;  // base: the register holding the slot-8 value, while it holds it
    bool afterSlot8 = false;
    char *copy = strdup(in);
    for (char *save, *line = strtok_r(copy, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        unsigned reg, x, a, b;
        char rewritten[96];
        const char *emit = line;
        const char *text = line + strspn(line, " \t");
        if (!strcmp(text, "dcl_user_data_api_slot(8) r8197.xy__")) {
            afterSlot8 = true;
        } else if (afterSlot8 && sscanf(text, "mov r%u.xy__, r8197.xyyy", &reg) == 1) {
            base = (int)reg;
            afterSlot8 = false;
        } else {
            afterSlot8 = false;
            if (base >= 0 && sscanf(text, "i64add r%u.xy__, r%u.xyyy, r%u.xyyy", &x, &a, &b) == 3 && ((int)a == base) != ((int)b == base)) {
                snprintf(rewritten, sizeof rewritten, "%.*smov r%u.xy__, r%u.xyyy", (int)(text - line), line, x, (int)a == base ? b : a);
                emit = rewritten;
                n++;
                if ((int)x == base) base = -1;
            } else if (base >= 0 && writtenRegister(text) == base) {
                base = -1;  // overwritten: no longer the slot-8 value
            }
        }
        append(out, emit, strlen(emit));
        append(out, "\n", 1);
    }
    free(copy);
    return n;
}

// See shiftIntegerGatherCoords: fetch4 on integer textures takes the normalized coordinates the shader computed.
static int normalizeFetch4(char *il) {
    static const char kFetch4[] = "fetch4", kUnnormalized[] = "coordtype(unnormalized)";
    int n = 0;
    for (char *p = il; (p = strstr(p, kFetch4)); p += sizeof kFetch4 - 1) {
        char *eol = strchr(p, '\n'), *c = strstr(p, kUnnormalized);
        if (!c || (eol && c > eol)) continue;
        c += strlen("coordtype(");
        memmove(c, c + 2, strlen(c + 2) + 1);  // "unnormalized" -> "normalized"
        if (eol) eol -= 2;
        n++;
    }
    return n;
}

// The 12.5-24 Bronze driver, which OCLP installs on Sequoia with impostor.dylib beside it, leaves the FMASK descriptor table (API slot
// 13) unset for render stages: a fragment shader's texture2d_ms read loaded its FMASK descriptor from address 0 and reset the GPU
// (a11). Both encoders expand compressed MSAA textures when bound, so the identity sample map is right there. Where the table is set
// (12.7.6-GCN-Extended-25, and the 12.5 sets of Tahoe) the identity map reads the wrong samples. AMD_FMASK_FIX=1 or 0 decides instead.
static bool sequoiaDriverWithImpostor(void) {
    static int found = -1;
    if (found < 0) {
        char release[32] = "";
        size_t size = sizeof release;
        found = sysctlbyname("kern.osrelease", release, &size, NULL, 0) == 0 && atoi(release) == 24 &&
                !access("/System/Library/Extensions/AMDMTLBronzeDriver.bundle/Contents/MacOS/impostor.dylib", F_OK);
    }
    return found;
}
static bool fmaskFixEnabled(void) {
    const char *value = getenv("AMD_FMASK_FIX");
    return value ? !strcmp(value, "1") : sequoiaDriverWithImpostor();
}

// Each FMASK lookup (`load_fptr... rD.mask, coords, imgDescN, samDescN`) becomes the identity map, which SC folds into
// the sample index, so the shader no longer loads the FMASK descriptor.
static int identityFmaskLookups(const char *in, Text *out) {
    static const char kIdentity[] = ", 0x76543210, 0x76543210, 0x76543210, 0x76543210\n";
    int n = 0;
    for (const char *p = in; *p;) {
        const char *eol = strchr(p, '\n');
        size_t length = eol ? (size_t)(eol - p + 1) : strlen(p);
        const char *op = p + strspn(p, " \t");  // indented inside loops and branches
        const char *space = strchr(op, ' '), *comma = space ? strchr(space, ',') : NULL;
        if (!strncmp(op, "load_fptr", 9) && comma && comma < p + length) {
            append(out, p, op - p);
            append(out, "mov_lit", 7);
            append(out, space, comma - space);
            append(out, kIdentity, sizeof kIdentity - 1);
            n++;
        } else {
            append(out, p, length);
        }
        p += length;
    }
    return n;
}

// SC's code for an if/else in a loop that can be left on both sides is wrong once threads diverge: the else side's mask is computed
// from the threads still in the loop, so that side can run for none of them that round (a15, a42). In such a loop no exit stays inside
// an `if`: it sets a flag, which skips what follows, and the loop's own block has the only exits:
//     if_logicalnz c  ...  break_logicalnz a  <more>       else  ...  break_logicalnz b     endif
//  -> if_logicalnz c  ...  ior f, f, a  if_logicalz f  <more>  endif  else  ...  ior f, f, b  endif  break_logicalnz f
static int ilIndent(const char *line) { return (int)strspn(line, " "); }
static bool ilIs(const char *line, const char *word) {
    const char *t = line + ilIndent(line);
    size_t n = strlen(word);
    return !strncmp(t, word, n) && (t[n] == 0 || t[n] == ' ');
}
typedef struct {
    char **lines;
    size_t count;
    unsigned nextFlag;
    int rewritten;
    bool unknown;  // a structure this doesn't follow
    Text *out;
} LoopText;
static bool ilOpensIf(const char *line) { return ilIs(line, "if_logicalnz") || ilIs(line, "if_logicalz"); }
static bool ilLeaves(const char *line) { return ilIs(line, "break") || ilIs(line, "break_logicalnz") || ilIs(line, "break_logicalz"); }
static size_t ilNext(LoopText *t, size_t from, const char *word) {  // the line with this word that belongs to the one at `from`
    const int indent = ilIndent(t->lines[from]);
    for (size_t i = from + 1; i < t->count && ilIndent(t->lines[i]) >= indent; i++)
        if (ilIndent(t->lines[i]) == indent && ilIs(t->lines[i], word)) return i;
    return 0;
}
typedef struct { size_t elseLine, end; } IfLines;  // elseLine: the endif if there is no else
static IfLines ilIfLines(LoopText *t, size_t at) {
    const size_t end = ilNext(t, at, "endif"), elseLine = ilNext(t, at, "else");
    if (!end) t->unknown = true;
    return (IfLines){elseLine && elseLine < end ? elseLine : end, end};
}
static size_t ilLoopEnd(LoopText *t, size_t at) {
    const size_t end = ilNext(t, at, "endloop");
    if (!end) t->unknown = true;
    return end;
}
static bool ilCanLeave(LoopText *t, size_t from, size_t to) {  // the loop these lines are in, not one inside them
    for (size_t i = from; i < to && !t->unknown; i++) {
        if (ilIs(t->lines[i], "whileloop")) i = ilLoopEnd(t, i);
        else if (ilLeaves(t->lines[i])) return true;
    }
    return false;
}
static bool ilEndsRound(LoopText *t, size_t at) {  // a `continue` with nothing left to skip
    for (size_t i = at + 1; i < t->count; i++) {
        if (ilIs(t->lines[i], "endloop")) return true;
        if (ilIs(t->lines[i], "else")) {
            if (!(i = ilNext(t, i, "endif"))) return false;
        } else if (!ilIs(t->lines[i], "endif")) return false;
    }
    return false;
}
static bool ilNeedsOneExit(LoopText *t, size_t from, size_t end) {
    bool needs = false;
    for (size_t i = from; i < end && !t->unknown; i++) {
        const char *line = t->lines[i];
        if (ilIs(line, "whileloop")) {
            i = ilLoopEnd(t, i);
        } else if (ilIs(line, "switch") || ilIs(line, "continue_logicalnz") || ilIs(line, "continue_logicalz") ||
                   (ilIs(line, "continue") && !ilEndsRound(t, i))) {
            return false;
        } else if (ilOpensIf(line)) {
            const IfLines at = ilIfLines(t, i);
            if (t->unknown || at.elseLine == at.end) continue;
            const bool roundsEnd = at.end + 1 == end && ilIs(t->lines[at.elseLine - 1], "continue") && ilIs(t->lines[at.end - 1], "continue");
            needs |= roundsEnd || (ilCanLeave(t, i + 1, at.elseLine) && ilCanLeave(t, at.elseLine + 1, at.end));
        }
    }
    return needs;
}
__attribute__((format(printf, 3, 4))) static void ilPut(LoopText *t, int indent, const char *format, ...) {
    char line[256];
    va_list args;
    va_start(args, format);
    const int length = vsnprintf(line, sizeof line, format, args);
    va_end(args);
    for (int i = 0; i < indent; i++) append(t->out, " ", 1);
    append(t->out, line, length < (int)sizeof line ? (size_t)length : sizeof line - 1);
    append(t->out, "\n", 1);
}
static void ilCopy(LoopText *t, size_t at, int deeper) {
    for (int i = 0; i < deeper; i++) append(t->out, " ", 1);
    append(t->out, t->lines[at], strlen(t->lines[at]));
    append(t->out, "\n", 1);
}
static void ilSetFlag(LoopText *t, const char *exit, unsigned flag, int indent) {
    const char *condition = strchr(exit + ilIndent(exit), ' ');
    if (ilIs(exit, "break")) {
        ilPut(t, indent, "mov_lit r%u.x___, 0xFFFFFFFF, 0x00000000, 0x00000000, 0x00000000", flag);
    } else if (ilIs(exit, "break_logicalnz")) {
        ilPut(t, indent, "ior r%u.x___, r%u.x,%s", flag, flag, condition);
    } else {
        ilPut(t, indent, "mov_lit r%u._yz_, 0x00000000, 0x00000000, 0xFFFFFFFF, 0x00000000", flag);
        ilPut(t, indent, "cmov_logical r%u._y__,%s, r%u.y, r%u.z", flag, condition, flag, flag);
        ilPut(t, indent, "ior r%u.x___, r%u.x, r%u.y", flag, flag, flag);
    }
}
// Writes the lines of one block. flag: the register that says a thread leaves the loop around it, 0 where exits stay as they are.
// Returns whether the flag can be set in it.
static bool ilWriteBlock(LoopText *t, size_t from, size_t to, unsigned flag, bool isLoopsOwn, int deeper) {
    bool canLeave = false;
    int skips = 0;
    if (flag && to > from && ilIs(t->lines[to - 1], "continue")) to--;
    for (size_t i = from; i < to && !t->unknown; i++) {
        const char *line = t->lines[i];
        const int indent = ilIndent(line) + deeper;
        bool leaves = false;
        if (ilIs(line, "whileloop")) {
            const size_t end = ilLoopEnd(t, i);
            const unsigned inner = !t->unknown && ilNeedsOneExit(t, i + 1, end) ? t->nextFlag++ : 0;
            if (t->unknown) break;
            if (inner) ilPut(t, indent, "mov_lit r%u.x___, 0x00000000, 0x00000000, 0x00000000, 0x00000000", inner), t->rewritten++;
            ilCopy(t, i, deeper);
            ilWriteBlock(t, i + 1, end, inner, true, deeper);
            ilCopy(t, i = end, deeper);
        } else if (ilOpensIf(line)) {
            const IfLines at = ilIfLines(t, i);
            if (t->unknown) break;
            ilCopy(t, i, deeper);
            leaves = ilWriteBlock(t, i + 1, at.elseLine, flag, false, deeper);
            if (at.elseLine != at.end) {
                ilCopy(t, at.elseLine, deeper);
                leaves |= ilWriteBlock(t, at.elseLine + 1, at.end, flag, false, deeper);
            }
            ilCopy(t, i = at.end, deeper);
            if (leaves && isLoopsOwn) ilPut(t, indent, "break_logicalnz r%u.x", flag);
        } else if (flag && !isLoopsOwn && ilLeaves(line)) {
            ilSetFlag(t, line, flag, indent);
            leaves = true;
        } else {
            ilCopy(t, i, deeper);
        }
        if (!leaves || isLoopsOwn) continue;
        canLeave = true;
        if (i + 1 < to) ilPut(t, indent, "if_logicalz r%u.x", flag), skips++, deeper += 4;
    }
    for (const int indent = from < t->count ? ilIndent(t->lines[from]) : 0; skips > 0; skips--) ilPut(t, indent + (deeper -= 4), "endif");
    return canLeave;
}
enum { kFirstSpecialRegister = 8192 };
static LoopText ilLines(char *text, Text *out) {  // cuts the text up
    size_t capacity = 1024;
    LoopText t = {.lines = malloc(capacity * sizeof(char *)), .out = out};
    for (char *save, *line = strtok_r(text, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        if (t.count == capacity) t.lines = realloc(t.lines, (capacity *= 2) * sizeof(char *));
        t.lines[t.count++] = line;
    }
    return t;
}
static unsigned ilFreeRegister(const char *text) {  // above every r<n> under the special ones
    unsigned highest = 0;
    for (const char *p = text; (p = strchr(p, 'r'));) {
        p++;
        if (p[-2] != ' ' && p[-2] != ',' && p[-2] != '(') continue;
        const unsigned r = (unsigned)strtoul(p, NULL, 10);
        if (r < kFirstSpecialRegister && r > highest) highest = r;
    }
    return highest + 1;
}
static int singleLoopExits(const char *in, Text *out) {
    if (disabled("AMD_LOOP_EXIT_FIX") || !strstr(in, "break")) return 0;
    char *copy = strdup(in);
    LoopText text = ilLines(copy, out);
    text.nextFlag = ilFreeRegister(in);
    ilWriteBlock(&text, 0, text.count, 0, false, 0);
    const bool usable = text.rewritten && !text.unknown && text.nextFlag <= kFirstSpecialRegister;
    if (!usable) {
        free(out->buf);
        *out = (Text){0};
    }
    free(text.lines);
    free(copy);
    return usable ? text.rewritten : 0;
}

// SC turns the helper pixels off for a store, and doesn't turn them on again once the function goes on in another block: after an `if`, a loop or
// a switch that takes all pixels of a group the same way, with the store in it or before it. Derivatives from there on, and the level that a
// sample picks by them, are wrong along every edge of a triangle, and next to all discarded pixels (a51, n78). After an `if` on something that
// differs per pixel they are on again. So in functions with branches each store gets such an `if`, which is always true, but SC can't tell: bit 1
// of a square is 0.
static bool ilNeedsHelperPixels(const char *instruction) {
    if (!strncmp(instruction, "dsx", 3) || !strncmp(instruction, "dsy", 3) || !strncmp(instruction, "getlod", 6)) return true;
    if (strncmp(instruction, "sample_", 7)) return false;
    const char *kind = instruction + 7 + (!strncmp(instruction + 7, "c_", 2) ? 2 : 0);
    return strncmp(kind, "l_", 2) && strncmp(kind, "lz_", 3) && strncmp(kind, "g_", 2);
}
static bool ilStoresForOthers(const char *text, const char *instruction) {  // not into the function's own private memory
    const size_t name = strcspn(instruction, " ");
    if (strncmp(instruction, "uav_", 4) || strnstr(instruction, "_load", name)) return false;
    const char *id = strnstr(instruction, "_id(", name);
    char declaration[64];
    if (id) snprintf(declaration, sizeof declaration, "dcl_typeless_uav%.*s_access(private)", (int)(strcspn(id, ")") + 1), id);
    return !id || !strstr(text, declaration);
}
static int storesThatKeepHelperPixels(const char *in, Text *out) {
    if (disabled("AMD_HELPER_PIXEL_FIX") || strncmp(in, "il_ps", 5)) return 0;
    char *copy = strdup(in);
    LoopText t = ilLines(copy, out);
    bool needsHelpers = false, hasBranches = false;
    for (size_t i = 0; i < t.count; i++) {
        needsHelpers |= ilNeedsHelperPixels(t.lines[i] + ilIndent(t.lines[i]));
        hasBranches |= ilOpensIf(t.lines[i]) || ilIs(t.lines[i], "whileloop") || ilIs(t.lines[i], "switch");
    }
    const unsigned flag = ilFreeRegister(in);
    bool hasFlag = false;
    int stores = 0;
    for (size_t i = 0; i < t.count && needsHelpers && hasBranches && flag < kFirstSpecialRegister; i++) {
        const char *line = t.lines[i], *instruction = line + ilIndent(line), *input;
        const bool isApart = hasFlag && ilStoresForOthers(in, instruction);
        if (isApart) ilPut(&t, ilIndent(line), "if_logicalz r%u.x", flag), stores++;
        ilCopy(&t, i, isApart ? 4 : 0);
        if (isApart) ilPut(&t, ilIndent(line), "endif");
        if (!hasFlag && !strncmp(instruction, "dcl_input_", 10) && strstr(instruction, "_interp(") && (input = strstr(instruction, ") v"))) {
            char *parts;  // "v1._yz_": the ones it has
            const unsigned v = (unsigned)strtoul(input + 3, &parts, 10);
            const char part = *parts == '.' ? parts[1 + strspn(parts + 1, "_")] : 'x';
            ilPut(&t, 0, "umul r%u.x___, v%u.%c, v%u.%c", flag, v, part, v, part);
            ilPut(&t, 0, "mov_lit r%u._y__, 0x00000000, 0x00000002, 0x00000000, 0x00000000", flag);
            ilPut(&t, 0, "iand r%u.x___, r%u.x, r%u.y", flag, flag, flag);
            hasFlag = true;
        }
    }
    if (!stores) {
        free(out->buf);
        *out = (Text){0};
    }
    free(t.lines);
    free(copy);
    return stores;
}

// The driver reads a vertex function's inputs in the function itself, as its vertex descriptor says. Inputs that the function doesn't use stay as they are
// where the app passes an empty descriptor, and for those SC looks for the address of a fetch function that nobody passes: it crashes (a63). They are 0.
static const char kFetchedInput[] = "dcl_input_generic v";
static bool ilReadsInput(const char *operand, unsigned input) {
    char *end;
    return operand[0] == 'v' && (operand[-1] == ' ' || operand[-1] == ',') && operand[1] >= '0' && operand[1] <= '9' &&
           strtoul(operand + 1, &end, 10) == input && (*end == '.' || *end == ',' || *end == 0);
}
static void ilPutWithRegister(LoopText *t, const char *line, unsigned input, unsigned reg) {  // the line, with v<input> read from r<reg>
    const char *from = line;
    for (const char *p = line + 1; *line && *p; p++) {
        if (!ilReadsInput(p, input)) continue;
        append(t->out, from, (size_t)(p - from));
        append(t->out, "r", 1);
        char number[16];
        append(t->out, number, (size_t)snprintf(number, sizeof number, "%u", reg));
        from = p + 1 + strspn(p + 1, "0123456789");
    }
    append(t->out, from, strlen(from));
    append(t->out, "\n", 1);
}
static int zeroUnfetchedInputs(const char *in, Text *out) {
    const char *declaration = strstr(in, kFetchedInput);
    if (disabled("AMD_UNFETCHED_INPUT_FIX") || strncmp(in, "il_vs", 5) || !declaration) return 0;
    const unsigned input = (unsigned)strtoul(declaration + strlen(kFetchedInput), NULL, 10), reg = ilFreeRegister(in);
    if (reg >= kFirstSpecialRegister) return 0;
    char *copy = strdup(in);
    LoopText t = ilLines(copy, out);
    for (size_t i = 0; i < t.count; i++) {
        const char *instruction = t.lines[i] + ilIndent(t.lines[i]);
        if (!strncmp(instruction, kFetchedInput, strlen(kFetchedInput)) && ilReadsInput(strrchr(instruction, 'v'), input))
            ilPut(&t, ilIndent(t.lines[i]), "mov_lit r%u, 0x00000000, 0x00000000, 0x00000000, 0x00000000", reg);
        else ilPutWithRegister(&t, t.lines[i], input, reg);
    }
    free(t.lines);
    free(copy);
    Text rest = {0};
    const int others = zeroUnfetchedInputs(out->buf, &rest);
    if (others) {
        free(out->buf);
        *out = rest;
    }
    return others + 1;
}

// Threads that pick different textures or buffers take turns in a loop. Apple's driver lets SC add that loop after it has
// given out the registers, so the thread mask that the loop saves can be overwritten by a value from outside of the loop,
// and the threads that it loses skip the rest of the function (a50). This is SC's own option for adding it before.
static void addChoiceLoopsBeforeRegisters(void *src) {
    enum { kChoiceLoopsBeforeRegisters = 221 };
    uint32_t *options = (uint32_t *)((char *)src + kSrcOptions);
    options[kChoiceLoopsBeforeRegisters / 32] |= 1u << (kChoiceLoopsBeforeRegisters % 32);
}

static int hookedSCCompileShader(void *sc, void *src, void *out) {
    void **tokens = (void **)((char *)src + kSrcTokens);
    uint32_t *size = (uint32_t *)((char *)src + kSrcSize);
    Text il = {0};
    SCDumpILShader(&il, *tokens, *size, appendFormatted);
    if (getenv("TEXATOMIC_DUMP_DIR") && il.buf) {  // debugging: the IL SC receives (before this step's rewrites)
        static int serial;
        char path[1024];
        snprintf(path, sizeof path, "%s/il-%d-%d.txt", getenv("TEXATOMIC_DUMP_DIR"), getpid(), serial++);
        FILE *f = fopen(path, "w");
        if (f) fputs(il.buf, f), fclose(f);
    }
    int fmasks = 0;
    if (il.buf && strstr(il.buf, "load_fptr") && fmaskFixEnabled()) {
        Text identity = {0};
        fmasks = identityFmaskLookups(il.buf, &identity);
        free(il.buf);
        il = identity;
    }
    bool atomics = il.buf && (strstr(il.buf, "0x7A70") || strstr(il.buf, "0x7A71"));
    bool ldsBase = scFamily == kFamilySI && il.buf && !strncmp(il.buf, "il_cs", 5) && strstr(il.buf, "dcl_lds_id(") &&
                   strstr(il.buf, kThreadgroupBaseSlot) && !disabled("AMD_LDS_BASE_FIX");
    int gathers = il.buf && gatherFixEnabled() ? normalizeFetch4(il.buf) : 0;
    Text exits = {0};
    int loops = il.buf ? singleLoopExits(il.buf, &exits) : 0;
    if (loops) {
        free(il.buf);
        il = exits;
    }
    Text apart = {0};
    const int storesApart = il.buf ? storesThatKeepHelperPixels(il.buf, &apart) : 0;
    if (storesApart) {
        free(il.buf);
        il = apart;
    }
    Text fetched = {0};
    const int unfetchedInputs = il.buf ? zeroUnfetchedInputs(il.buf, &fetched) : 0;
    if (unfetchedInputs) {
        free(il.buf);
        il = fetched;
    }
    if (atomics || ldsBase || gathers || fmasks || loops || storesApart || unfetchedInputs) {
        Text edited = {0}, based = {0};
        int n = atomics ? rewriteIL(il.buf, &edited) : 0;
        if (atomics && n == 0) atomics = false;  // "0x7A70" / "0x7A71" in an unrelated constant (0x7A71AD9B): no tags
        int k = ldsBase && (!atomics || n > 0) ? dropThreadgroupBase(atomics ? edited.buf : il.buf, &based) : 0;
        const char *text = k > 0 ? based.buf : atomics && n > 0 ? edited.buf : gathers || fmasks || loops || storesApart || unfetchedInputs ? il.buf : NULL;
        void *binary = NULL;
        unsigned dwords = 0;
        int ok = text ? ilXltTextToBinary(text, &binary, &dwords) : 0;
        if (logging()) {
            if (atomics) fprintf(stderr, "[texatomic] IL: %d texture atomic(s) rewritten\n", n);
            if (k) fprintf(stderr, "[texatomic] IL: %d threadgroup address(es): data-segment base (API slot 8) dropped\n", k);
            if (gathers) fprintf(stderr, "[texatomic] IL: %d integer gather(s) use normalized coordinates\n", gathers);
            if (fmasks) fprintf(stderr, "[texatomic] IL: %d multisample read(s) without FMASK\n", fmasks);
            if (loops) fprintf(stderr, "[texatomic] IL: %d loop(s) given a single exit\n", loops);
            if (storesApart) fprintf(stderr, "[texatomic] IL: %d store(s) that keep the helper pixels\n", storesApart);
            if (unfetchedInputs) fprintf(stderr, "[texatomic] IL: %d unused vertex input(s) set to 0\n", unfetchedInputs);
            if (text) fprintf(stderr, "[texatomic] IL: assembled %s\n", ok == 1 ? "ok" : "FAILED");
            if (getenv("TEXATOMIC_DUMP")) fprintf(stderr, "%s\n", text ? text : "");
        }
        free(edited.buf);
        free(based.buf);
        free(il.buf);
        if (atomics && ok != 1) return 1;  // fail the pipeline rather than run tagged placeholders
        if (ok == 1) {
            *tokens = binary;
            *size = dwords * 4;
        }
    } else {
        free(il.buf);
    }
    void **pair = *(void ***)((char *)out + kHwIsa);
    if (!disabled("AMD_CHOICE_LOOP_FIX")) addChoiceLoopsBeforeRegisters(src);
    int r = SCCompileShader(sc, src, out);
    if (r == 0) fixSIHazards(out, pair);
    return r;
}

static void replacePointer(void **slot, void *replacement) {
    vm_protect(mach_task_self(), (vm_address_t)slot & ~(vm_address_t)(vm_page_size - 1), vm_page_size, false, VM_PROT_READ | VM_PROT_WRITE);
    *slot = replacement;
}

// ---- loops that lost their exit --------------------------------------------------------------------------------------
// libAMDIL902's loop structurizer ends with a clean-up that takes "a constant other than 0, leave the loop if 0" for the
// test of a while (true) and removes both, without checking that they use the same register. A loop that sets a flag for
// its next pass right before its test (naga writes every `for` that way) lost its exit and the flag, and hung the GPU
// (a40). A KILL between the two, which prints nothing, keeps them apart.
enum { kMachineKill = 0x5, kMachineBranchIf = 0xa1, kMachineMoveConstant = 0x474 };
enum { kOperandImmediate = 1 };
typedef struct {
    uint32_t kind : 8, subRegister : 12, tiedTo : 4, isDefinition : 1, isImplicit : 1, isLastUse : 1, otherFlags : 5;
    uint32_t reg;
    void *parent;
    int64_t immediate;
    void *unused;
} MachineOperand;
typedef struct MachineInstruction {
    uintptr_t previousAndFlags;
    struct MachineInstruction *next;
    const uint16_t *description;  // starts with the opcode
    void *block;
    MachineOperand *operands;
    uint32_t operandCount;
} MachineInstruction;
typedef struct {
    void *previous, *next, *instructionTraits;
    struct { uintptr_t lastAndFlags; MachineInstruction *first; } instructions;
    void *irBlock;
    uint64_t number;
    void *function;
} MachineBlock;
typedef struct {
    void *function, *target, *subtarget, *context, *moduleInfo, *registers, *functionInfo, *frame, *constants, *jumps, *exceptions;
    MachineBlock **blocks, **blocksEnd;
} MachineFunction;

static bool looksLikeEndlessLoopTest(const MachineInstruction *before, const MachineInstruction *branch) {
    if (!before) return true;  // alone in its block: a constant can end the one it gets joined to
    if (*before->description != kMachineMoveConstant || before->operandCount < 2 || branch->operandCount < 2) return false;
    const MachineOperand *constant = &before->operands[1], *condition = &branch->operands[1];
    if (constant->kind != kOperandImmediate || !constant->immediate) return false;
    bool isEndlessLoopTest = before->operands[0].reg == condition->reg && condition->isLastUse;
    return !isEndlessLoopTest;
}
static void insertKillBefore(MachineInstruction *branch, MachineBlock *block, MachineFunction *function) {
    size_t descriptionSize = ((const char *)branch->description - api.instructionDescriptions) / kMachineBranchIf;
    const void *kill = api.instructionDescriptions + kMachineKill * descriptionSize;
    void *noDebugLocation = NULL;
    api.insertMachineInstruction(block, branch, api.createMachineInstruction(function, kill, &noDebugLocation, false));
}
static unsigned keepLoopExits(MachineFunction *function) {
    unsigned kept = 0;
    for (MachineBlock **slot = function->blocks; slot < function->blocksEnd; slot++) {
        MachineBlock *block = *slot;
        if (!block) continue;
        if (block->function != function) return kept;  // layout mismatch: leave the function alone
        MachineInstruction *end = (MachineInstruction *)&block->instructions, *before = NULL;
        for (MachineInstruction *each = block->instructions.first; each != end; before = each, each = each->next) {
            if (*each->description != kMachineBranchIf || !looksLikeEndlessLoopTest(before, each)) continue;
            insertKillBefore(each, block, function);
            kept++;
        }
    }
    return kept;
}
static bool hookedStructurizeLoops(void *pass, void *function) {
    unsigned kept = keepLoopExits(function);
    if (kept && logging()) logCount("%u branch(es) kept apart from a constant", kept);
    return api.structurizeLoops(pass, function);
}
static void redirectPass(void **vtable, void *run, void *replacement) {
    enum { kVtableSlots = 24 };
    for (void **slot = vtable; slot < vtable + kVtableSlots; slot++) if (*slot == run) replacePointer(slot, replacement);
}
static void hookLoopStructurizer(void) {
    if (disabled("AMD_LOOP_TEST_FIX") || !api.structurizerVtable || !api.structurizeLoops || !api.instructionDescriptions ||
        !api.createMachineInstruction || !api.insertMachineInstruction)
        return;
    redirectPass(api.structurizerVtable, (void *)api.structurizeLoops, (void *)hookedStructurizeLoops);
}

// libAMDIL902 turns a variable that only gets constants into a table of constants. It goes by the last constant of each entry, so an entry that was changed
// later had its new value from the start. And its list has 48 places, but it didn't count the entries inside a struct, and wrote behind the list's end (a64).
// And it mixed up rows, zeros in structs and structs of several members, or crashed on them. Here it only gets to see what it can do: up to 48 entries in
// an array, in a struct with an array or in an array of those, each entry written by one instruction.
enum { kMaxTableEntries = 48, kLastConstantValue = 21 };
typedef struct { void *entryType; uint64_t entries, entrySize; bool mayBeCleared, isWritten[kMaxTableEntries]; } ConstantTable;

static bool isConstantValue(void *value) { return subclassID(value) >= kValueFunction && subclassID(value) <= kLastConstantValue; }
static bool constantDistance(void *gep, uint64_t *bytes) {
    void *type = *(void **)((char *)gep + kGEPSourceType);
    *bytes = 0;
    for (unsigned i = 1; i < numOperands(gep); i++) {
        uint64_t index;
        if (subclassID(operand(gep, i)) != kValueConstantInt || !constantIntValue(operand(gep, i), &index)) return false;
        if (i > 1) type = elementType(type);
        *bytes += index * allocatedSize(type);
    }
    return true;
}
static bool isOnlyRead(void *pointer, int steps) {
    for (void *use = firstUse(pointer); use; use = nextUse(use)) {
        void *user = api.getUser(use);
        const bool leadsOn = isInstruction(user, kOpcodeGEP) || isInstruction(user, kOpcodeBitCast);
        if (!isInstruction(user, kOpcodeLoad) && !(leadsOn && steps && isOnlyRead(user, steps - 1))) return false;
    }
    return true;
}
static bool writesFirst(ConstantTable *table, uint64_t place, uint64_t size) {
    const uint64_t first = place / table->entrySize, count = size / table->entrySize;
    if (place % table->entrySize || size % table->entrySize || first > table->entries || count > table->entries - first) return false;
    for (uint64_t k = first; k < first + count; k++) {
        if (table->isWritten[k]) return false;
        table->isWritten[k] = true;
    }
    return true;
}
static bool callWritesOnce(ConstantTable *table, void *call, uint64_t place) {
    enum { kSetValue = 1, kSetSize = 2 };
    void *called = operand(call, numOperands(call) - 1);
    const StringRef name = subclassID(called) == kValueFunction ? api.getName(called) : (StringRef){"", 0};
    uint64_t size;
    if (name.size > 14 && !strncmp(name.data, "llvm.lifetime.", 14)) return true;
    return table->mayBeCleared && name.size > 12 && !strncmp(name.data, "llvm.memset.", 12) && isConstantValue(operand(call, kSetValue)) &&
           subclassID(operand(call, kSetSize)) == kValueConstantInt && constantIntValue(operand(call, kSetSize), &size) && writesFirst(table, place, size);
}
static bool isWrittenOnce(ConstantTable *table, void *pointer, uint64_t place, int steps) {
    for (void *use = firstUse(pointer); use; use = nextUse(use)) {
        void *user = api.getUser(use);
        uint64_t further = 0;
        if (isInstruction(user, kOpcodeLoad)) continue;
        if (isInstruction(user, kOpcodeStore)) {
            void *value = operand(user, 0);
            if (!isConstantValue(value) || typeOf(value) != table->entryType || !writesFirst(table, place, table->entrySize)) return false;
        } else if (isInstruction(user, kOpcodeCall)) {
            if (!callWritesOnce(table, user, place)) return false;
        } else if (isInstruction(user, kOpcodeBitCast) || (isInstruction(user, kOpcodeGEP) && constantDistance(user, &further))) {
            if (!steps || !isWrittenOnce(table, user, place + further, steps - 1)) return false;
        } else if (!isInstruction(user, kOpcodeGEP) || !isOnlyRead(user, steps)) {
            return false;
        }
    }
    return true;
}
static bool isSafeTable(void *variable) {
    void *type = elementType(typeOf(variable));
    ConstantTable table = {.mayBeCleared = true};
    for (bool isInArray = false; typeID(type) == kTypeArray || typeID(type) == kTypeStruct; type = elementType(type)) {
        const bool isArray = typeID(type) == kTypeArray;
        if (isArray && isInArray) return false;
        table.mayBeCleared &= isArray;
        isInArray = isArray;
    }
    table.entryType = type;
    table.entrySize = allocatedSize(type);
    if (!table.entrySize) return false;
    table.entries = allocatedSize(elementType(typeOf(variable))) / table.entrySize;
    return table.entries && table.entries <= kMaxTableEntries && isWrittenOnce(&table, variable, 0, kMaxPointerSteps);
}
// The pass leaves variables with a count alone.
typedef struct { void *variable, *one, *two; } HiddenVariable;
static unsigned hideUnsafeTables(void *module, HiddenVariable *hidden, unsigned max) {
    unsigned count = 0;
    char *functions = (char *)module + kModuleFunctions;
    for (char *node = nextNode(functions); node != functions; node = nextNode(node)) {
        char *blocks = node - kFunctionNode + kFunctionBlocks;
        for (char *block = nextNode(blocks); block != blocks; block = nextNode(block)) {
            char *instructions = block - kBlockNode + kBlockInstructions;
            for (char *each = nextNode(instructions); each != instructions && count < max; each = nextNode(each)) {
                void *variable = each - kInstructionNode, *one = isInstruction(variable, kOpcodeAlloca) ? operand(variable, 0) : NULL;
                const unsigned type = one ? typeID(elementType(typeOf(variable))) : 0;
                if ((type != kTypeArray && type != kTypeStruct) || isSafeTable(variable)) continue;
                hidden[count] = (HiddenVariable){variable, one, api.constantIntGet(typeOf(one), 2, false)};
                api.replaceUsesOfWith(variable, one, hidden[count++].two);
            }
        }
    }
    return count;
}
static bool hookedMakeConstantTables(void *pass, void *module) {
    enum { kMaxHidden = 256 };
    HiddenVariable hidden[kMaxHidden];
    const unsigned count = hideUnsafeTables(module, hidden, kMaxHidden);
    const bool changed = count < kMaxHidden && api.makeConstantTables(pass, module);
    for (unsigned k = 0; k < count; k++) api.replaceUsesOfWith(hidden[k].variable, hidden[k].two, hidden[k].one);
    if (count && logging()) logCount("%u variable(s) kept from becoming a table of constants", count);
    return changed;
}
static void hookConstantTables(void) {
    if (!disabled("AMD_CONSTANT_TABLES_FIX") && api.constantTablesVtable && api.makeConstantTables)
        redirectPass(api.constantTablesVtable, (void *)api.makeConstantTables, (void *)hookedMakeConstantTables);
}

// ---- SC and stores (libSC) --------------------------------------------------------------------------------------------
// A function or table that libSC doesn't export, by its name in the library's list of symbols. It ends where the next one starts.
typedef struct { unsigned char *start, *end; } SCSymbol;
typedef struct { const struct nlist_64 *list; const char *names; uint32_t count; uint64_t slide; } SCSymbols;
static SCSymbols symbolsOfSC(void) {
    Dl_info sc;
    if (!dladdr((void *)SCCompileShader, &sc)) return (SCSymbols){0};
    const struct mach_header_64 *const header = sc.dli_fbase;
    const struct symtab_command *symbols = NULL;
    uint64_t textAddress = 0, linkedit = 0;  // linkedit: the address that the file's first byte would have
    const char *p = (const char *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++, p += ((const struct load_command *)p)->cmdsize) {
        const struct segment_command_64 *const segment = (const struct segment_command_64 *)p;
        if (segment->cmd == LC_SYMTAB) symbols = (const struct symtab_command *)p;
        if (segment->cmd != LC_SEGMENT_64) continue;
        if (!strcmp(segment->segname, "__TEXT")) textAddress = segment->vmaddr;
        if (!strcmp(segment->segname, "__LINKEDIT")) linkedit = segment->vmaddr - segment->fileoff;
    }
    if (!symbols || !linkedit) return (SCSymbols){0};
    const uint64_t slide = (uint64_t)header - textAddress;
    return (SCSymbols){(const struct nlist_64 *)(linkedit + slide + symbols->symoff), (const char *)(linkedit + slide + symbols->stroff), symbols->nsyms, slide};
}
static SCSymbol findInSC(const char *name) {
    const SCSymbols symbols = symbolsOfSC();
    uint64_t start = 0, end = UINT64_MAX;
    for (uint32_t k = 0; k < symbols.count && !start; k++)
        if (!(symbols.list[k].n_type & N_STAB) && !strcmp(symbols.names + symbols.list[k].n_un.n_strx, name)) start = symbols.list[k].n_value;
    if (!start) return (SCSymbol){0};
    for (uint32_t k = 0; k < symbols.count; k++)
        if (!(symbols.list[k].n_type & N_STAB) && symbols.list[k].n_value > start && symbols.list[k].n_value < end) end = symbols.list[k].n_value;
    return (SCSymbol){(unsigned char *)(start + symbols.slide), (unsigned char *)(end + symbols.slide)};
}

// SC numbers the values of a function, and takes instructions with equal inputs for one value. Of one that writes memory it leaves out the input
// that stands for the memory as it was. So two stores of the same value to the same address count as one state of memory, whatever was stored
// elsewhere between them, and a load after the second gets what a load after the first got: `d[5] = 7; x = d[a]; d[a] = y; d[5] = 7; z = d[a];`
// gave x for z (a35), also across blocks (a69). Six functions of the numbering ask for `writes memory && functional inputs ? functional inputs
// : all inputs`. Where the first jump is always taken all inputs count, as they do for loads.
static const char *const kCountInputs[] = {"__Z15HashSCOperationPv", "__Z21BinderHashSCOperationPv", "__ZN8SC_SCCVN9NumInputsEP6SCInst", "__ZN8SC_SCCVN9MakeNewCVEP6SCInstj",
                                           "__ZN8SC_SCCVN20FindOrCreateShadowCVEP15SC_CurrentValue", "__ZN8SC_SCCVN6IsCopyEP6SCInst"};
enum { kInputCounts = sizeof kCountInputs / sizeof *kCountInputs, kJumpIfZero = 0x74, kJumpAlways = 0xeb };
static unsigned char *jumpWhereItCounts(SCSymbol function) {
    static const unsigned char kAsksWhetherItWrites[] = {0xff, 0x90, 0x18, 0x01, 0x00, 0x00, 0x84, 0xc0, kJumpIfZero};  // call *0x118(%rax); test al, al; je
    // and then: mov rdi, <instruction>; call NumFunctionalInputs; test eax, eax; je to the same place
    enum { kCall = 5, kTest = 10, kSecondJump = 12 };
    unsigned char *const at = function.start ? memmem(function.start, function.end - function.start, kAsksWhetherItWrites, sizeof kAsksWhetherItWrites) : NULL;
    unsigned char *const jump = at ? at + sizeof kAsksWhetherItWrites - 1 : NULL;
    const bool isKnown = jump && jump[kCall] == 0xe8 && jump[kTest] == 0x85 && jump[kTest + 1] == 0xc0 && jump[kSecondJump] == kJumpIfZero && jump[1] == jump[kSecondJump + 1] + kSecondJump;
    return isKnown ? jump : NULL;
}
static bool overwriteCode(void *code, const void *bytes, size_t size) {
    const vm_address_t page = (vm_address_t)code & ~(vm_address_t)(vm_page_size - 1);
    const vm_size_t length = (vm_address_t)code + size - page;
    if (vm_protect(mach_task_self(), page, length, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY)) return false;
    memcpy(code, bytes, size);
    return !vm_protect(mach_task_self(), page, length, false, VM_PROT_READ | VM_PROT_EXECUTE);
}
// Puts another function into a class's table of virtual functions, if the one expected is there. entry: as the class counts them.
static bool replaceInTable(const char *tableName, unsigned entry, const void *expected, void *replacement) {
    enum { kWordsBeforeFirst = 2 };
    void **const table = (void **)findInSC(tableName).start;
    const bool isKnown = table && expected && table[kWordsBeforeFirst + entry] == expected;
    if (isKnown) replacePointer(&table[kWordsBeforeFirst + entry], replacement);
    return isKnown;
}

// Shaders pass through an older numbering first. There every operation that writes memory is a value of its own, but for one: a store to a function's
// own array is looked up among the ones before it, by address and value, and filed for the ones after it (a69). Without these two jumps it
// is a value of its own, too.
static bool numberEachOwnArrayStore(void) {
    static const unsigned char kIsOwnArrayStore[] = {0x81, 0x78, 0x08, 0xfe, 0x00, 0x00, 0x00, 0x0f, 0x84};  // cmp dword [rax+8], 0xfe; je (to a place 32 bits away)
    static const unsigned char kNothing[] = {0x66, 0x0f, 0x1f, 0x44, 0x00, 0x00};
    enum { kPlaces = 2, kJump = 7 };
    const SCSymbol function = findInSC("__ZN12CurrentValue21FindOrCreateOperationEP3CFGb");
    unsigned char *places[kPlaces] = {NULL}, *at = function.start;
    unsigned found = 0;
    while (at && (at = memmem(at, function.end - at, kIsOwnArrayStore, sizeof kIsOwnArrayStore))) {
        if (found < kPlaces) places[found] = at + kJump;
        found++, at += sizeof kIsOwnArrayStore;
    }
    for (unsigned k = 0; found == kPlaces && k < kPlaces; k++) overwriteCode(places[k], kNothing, sizeof kNothing);
    return found == kPlaces;
}
static void countMemoryAsInputOfStores(void) {
    static const unsigned char always = kJumpAlways;
    unsigned char *jumps[kInputCounts];
    unsigned found = 0;
    for (unsigned k = 0; k < kInputCounts; k++) found += (jumps[k] = jumpWhereItCounts(findInSC(kCountInputs[k]))) != NULL;
    const bool isKnown = found == kInputCounts, isOlderKnown = numberEachOwnArrayStore();
    for (unsigned k = 0; isKnown && k < kInputCounts; k++) overwriteCode(jumps[k], &always, sizeof always);
    if (logging()) fprintf(stderr, "[texatomic] SC: %u of %u counts of inputs found%s, older numbering %s\n", found, kInputCounts, isKnown ? ", stores depend on memory" : "",
                           isOlderKnown ? "too" : "NOT as expected");
}

// SC joins stores to neighbouring places into one, where the last of them was. It keeps groups of stores that may be joined and writes them out
// at each load, but not at a store to another place, though that may be the same as one of the group's: `d[0] = 1; d[q] = 7; d[1] = 2;` lost the 7
// where q is 0 (a70). It does compare which kind of memory the stores write to (by the number of the "token" that they take in), so that is
// known here, too: a store only joins a group that has the last store before it to the same memory, not counting those that can't hit its place.
typedef struct SCInst SCInst;
typedef struct { uint32_t kind, number; uint64_t unused; union { const SCInst *definition; uint32_t immediate; }; } SCOperand;
typedef struct { const SCOperand *operand; uint16_t size, unused[3]; } SCInput;
struct SCInst {
    bool (*const *functions)(const SCInst *);
    const SCInst *previous, *next;
    uint32_t unused, operation;
    void *results;
    uint64_t unused2;
    const SCInput *inputs;
    uint32_t inputCount, unused3[27];
    uint32_t offset;
};
_Static_assert(offsetof(SCInst, inputCount) == 0x38 && offsetof(SCInst, offset) == 0xa8, "SC's layout");
typedef struct { void *functions; const SCInst *store; } SCGroupMember;
typedef struct { void *functions; const SCInst *first; uint64_t unused[2]; uint32_t capacity, count; SCGroupMember *const *members; } SCGroup;
enum { kGivenToShader = 2, kImmediate = 0x21 };                // kinds of operands
enum { kAddress, kBase, kStored, kDescriptor, kStoreInputs };  // a store's inputs; then comes its token
enum { kAdd = 0x26d, kMakeDescriptor = 0x148, kTypedStore = 0x257 };
// SC has a table with the GPU's own number for each of its operations. These numbers are those of the libraries with this one:
static bool knowsOperations(void) {
    static int known = -1;
    enum { kNoneOfTheGPU = 0xfffd, kTypedStoreOfTheGPU = 4, kAfterAdd = 0x270, kAfterAddOfTheGPU = 0x14e };
    if (known < 0) {
        const uint16_t *const numbers = (const uint16_t *)findInSC("__ZN17SCOpcodeInfoTable15_hw_opcode_gfx6E").start;
        known = numbers && numbers[kAdd] == kNoneOfTheGPU && numbers[kAfterAdd] == kAfterAddOfTheGPU && numbers[kTypedStore] == kTypedStoreOfTheGPU;
    }
    return known;
}
static const SCOperand *memoryBefore(const SCInst *inst) {
    const uint64_t kIsToken = 0x4001ff00000;  // as HaveMergableTokens has it
    for (uint32_t k = 0; k < inst->inputCount; k++) {
        const SCOperand *const operand = inst->inputs[k].operand;
        if (operand && operand->kind < 64 && kIsToken >> operand->kind & 1) return operand;
    }
    return NULL;
}
static bool writesMemory(const SCInst *inst) { return inst->functions[0x118 / sizeof(void *)](inst); }
static bool isImmediate(const SCOperand *operand) { return operand && operand->kind == kImmediate; }
static bool areEqual(const SCOperand *a, const SCOperand *b) { return a == b || (isImmediate(a) && isImmediate(b) && a->immediate == b->immediate); }
// A buffer whose address was given to the shader directly. Metal declares those as separate; what comes out of an argument buffer or a choice isn't.
static const SCOperand *argumentBuffer(const SCInst *store) {
    const SCOperand *const descriptor = store->inputs[kDescriptor].operand;
    const SCInst *const make = descriptor && !isImmediate(descriptor) ? descriptor->definition : NULL;
    const SCOperand *const address = make && make->operation == kMakeDescriptor ? make->inputs[0].operand : NULL;
    return address && address->kind == kGivenToShader ? address : NULL;
}
typedef struct { const SCOperand *start; uint32_t offset; } SCPlace;
static SCPlace placeOfStore(const SCInst *store) {
    SCPlace place = {store->inputs[kAddress].operand, store->offset};
    for (;;) {
        const SCInst *const add = place.start && !isImmediate(place.start) ? place.start->definition : NULL;
        if (!add || add->operation != kAdd || add->inputCount != 2 || !isImmediate(add->inputs[1].operand)) return place;
        place = (SCPlace){add->inputs[0].operand, place.offset + add->inputs[1].operand->immediate};
    }
}
static bool mayHitSamePlace(const SCInst *a, const SCInst *b) {
    if (!knowsOperations() || a->functions != b->functions || a->inputCount <= kStoreInputs || b->inputCount <= kStoreInputs) return true;
    const SCOperand *const bufferOfA = argumentBuffer(a), *const bufferOfB = argumentBuffer(b);
    if (bufferOfA && bufferOfB && bufferOfA->number != bufferOfB->number) return false;
    if (a->inputs[kDescriptor].operand != b->inputs[kDescriptor].operand || !areEqual(a->inputs[kBase].operand, b->inputs[kBase].operand)) return true;
    const SCPlace placeOfA = placeOfStore(a), placeOfB = placeOfStore(b);
    if (!areEqual(placeOfA.start, placeOfB.start)) return true;
    return placeOfB.offset - placeOfA.offset < a->inputs[kStored].size || placeOfA.offset - placeOfB.offset < b->inputs[kStored].size;
}
static bool isMember(const SCGroup *group, const SCInst *inst) {
    for (uint32_t k = 0; k < group->count; k++) if (group->members[k]->store == inst) return true;
    return false;
}
static bool hasLastStoreBefore(const SCGroup *group, const SCInst *store) {
    const SCOperand *const memory = memoryBefore(store);
    for (const SCInst *inst = store->previous; memory && inst && inst->previous; inst = inst->previous) {
        if (isMember(group, inst)) return true;
        const SCOperand *const other = writesMemory(inst) ? memoryBefore(inst) : NULL;
        if (other && other->kind == memory->kind && other->number == memory->number && mayHitSamePlace(store, inst)) return false;
    }
    return true;
}
typedef bool (*IsInGroup)(const SCGroup *, const SCInst *);
static IsInGroup storeIsInGroup, typedStoreIsInGroup;
static bool hookedStoreIsInGroup(const SCGroup *group, const SCInst *store) { return storeIsInGroup(group, store) && hasLastStoreBefore(group, store); }
static bool hookedTypedStoreIsInGroup(const SCGroup *group, const SCInst *store) { return typedStoreIsInGroup(group, store) && hasLastStoreBefore(group, store); }
static void keepStoresInOrder(void) {
    enum { kIsInGroup = 2 };
    const struct { const char *table, *function; IsInGroup *original, hooked; } kinds[] = {
        {"__ZTV25SCMergeMemOp_BUFFER_STORE", "__ZN25SCMergeMemOp_BUFFER_STORE9IsInGroupEP6SCInst", &storeIsInGroup, hookedStoreIsInGroup},
        {"__ZTV26SCMergeMemOp_TBUFFER_STORE", "__ZN26SCMergeMemOp_TBUFFER_STORE9IsInGroupEP6SCInst", &typedStoreIsInGroup, hookedTypedStoreIsInGroup}};
    for (size_t k = 0; k < sizeof kinds / sizeof *kinds; k++) {
        void *const function = findInSC(kinds[k].function).start;
        *kinds[k].original = (IsInGroup)function;
        const bool isKnown = replaceInTable(kinds[k].table, kIsInGroup, function, (void *)kinds[k].hooked);
        if (logging()) fprintf(stderr, "[texatomic] SC: %s %s\n", kinds[k].table, isKnown ? "keeps stores in order" : "NOT as expected");
    }
}

// A pass of SC's ("refine memory") splits the state of the memory for a function's own arrays: each place with a fixed number gets a state of its
// own. A load from a computed place then depends on the stores before it, but a later store to a fixed place no longer knows about that load, and
// may move before it: `v[p] = 7; v[1] = 4; x = v[q]; v[2] = 8;` gave 8 for x where q is 2 (a71). Without the pass loads and stores stay in order; its
// function says itself whether it changed anything, and `no` skips all that follows from it.
static void keepOwnArraysInOneState(void) {
    static const unsigned char kReturnFalse[] = {0x31, 0xc0, 0xc3};  // xor eax, eax; ret
    void *const analyzeMemory = findInSC("__ZN14SCRefineMemory15SCAnalyzeMemoryEv").start;
    const bool isOff = analyzeMemory && overwriteCode(analyzeMemory, kReturnFalse, sizeof kReturnFalse);
    if (logging()) fprintf(stderr, "[texatomic] SC: %s\n", isOff ? "own arrays have one state" : "memory refinement NOT found");
}
static void fixSC(void) {
    if (!disabled("AMD_REPEATED_STORE_FIX")) countMemoryAsInputOfStores();
    if (!disabled("AMD_JOINED_STORES_FIX")) keepStoresInOrder();
    if (!disabled("AMD_OWN_ARRAY_STATES_FIX")) keepOwnArraysInOneState();
}

// ---- installation ---------------------------------------------------------------------------------------------------
// System-wide, this library is a weak dependency of AMDShared (the compiler plugin MTLCompilerService dlopens). dyld has
// bound AMDShared's imports before our initializer runs, so redirect the imported pointers there (found by value in
// AMDShared's data segments). In a test process, DYLD_INSERT_LIBRARIES + the __interpose table below do the same.
static unsigned redirectImports(const struct mach_header_64 *header, intptr_t slide) {
    struct { void *original, *replacement; } targets[] = {
        {(void *)initializeEntry, (void *)hookedInitializeEntry},
        {(void *)compileShader, (void *)hookedCompileShader},
        {(void *)SCCompileShader, (void *)hookedSCCompileShader},
        {(void *)SCGetInstructionSet, (void *)hookedSCGetInstructionSet},
    };
    unsigned patched = 0;
    const char *p = (const char *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++, p += ((const struct load_command *)p)->cmdsize) {
        const struct segment_command_64 *seg = (const struct segment_command_64 *)p;
        if (seg->cmd != LC_SEGMENT_64 || strncmp(seg->segname, "__DATA", 6)) continue;
        void **start = (void **)(seg->vmaddr + slide), **end = (void **)(seg->vmaddr + slide + seg->vmsize);
        for (void **slot = start; slot < end; slot++)
            for (size_t t = 0; t < sizeof targets / sizeof targets[0]; t++) {
                if (*slot != targets[t].original) continue;
                replacePointer(slot, targets[t].replacement);
                patched++;
            }
    }
    return patched;
}

// OCLP 3.0.0 renames the plugin to AMDSharedOriginal.dylib and puts a wrapper under the old name.
static bool isCompilerPlugin(const char *path) {
    const char *slash = path ? strrchr(path, '/') : NULL;
    return slash && (!strcmp(slash, "/AMDSharedOriginal.dylib") || !strcmp(slash, "/AMDShared"));
}

__attribute__((constructor)) static void installIntoAMDShared(void) {
    watchMemoryLimit();
    fixSC();
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i);
        if (!isCompilerPlugin(name)) continue;
        unsigned n = redirectImports((const struct mach_header_64 *)_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i));
        if (logging()) fprintf(stderr, "[texatomic] %s: %u import(s) redirected\n", name, n);
    }
}

#ifdef TEXATOMIC_INTERPOSE  // test build for DYLD_INSERT_LIBRARIES (see build.sh)
__attribute__((used, section("__DATA,__interpose"))) static struct { void *replacement, *original; } interposers[] = {
    {(void *)hookedInitializeEntry, (void *)initializeEntry},
    {(void *)hookedCompileShader, (void *)compileShader},
    {(void *)hookedSCCompileShader, (void *)SCCompileShader},
    {(void *)hookedSCGetInstructionSet, (void *)SCGetInstructionSet},
};
#endif
