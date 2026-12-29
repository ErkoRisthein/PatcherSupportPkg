// Samplers the Haswell and Ivy Bridge drivers set up wrong.
#import "IntelDrivers.h"
#include <dlfcn.h>
#include <mach/mach.h>
#include <sys/mman.h>

static ptrdiff_t stateOffset;  // of MTLIGSampler's samplerState, a Gen7 SAMPLER_STATE
static uint32_t *samplerState(void *sampler) { return (uint32_t *)((char *)sampler + stateOffset); }

// Cube textures with 1x1 or 2x2 faces of an integer format sample as 0: the sampler can't do seamless addressing on faces that small.
// Nearest samplers, where it changes nothing, get clamped addressing. (s34, s52)
static void (*originalInitState)(id, SEL, id);
static void initState(id self, SEL _cmd, id descriptor) {
    originalInitState(self, _cmd, descriptor);
    uint32_t *state = samplerState((__bridge void *)self);
    BOOL nearest = !(state[0] >> 14 & 7) && !(state[0] >> 17 & 7);  // MinModeFilter, MagModeFilter
    if (nearest) state[1] &= ~1u;                                    // CubeSurfaceControlMode: programmed
}

// The encoders' LOD clamps are packed into 4.8 fixed point without a limit, so they wrap at 16: ANGLE's default of 1000 became 8. (s35)
static float limitedLod(float lod) { return lod > 0 ? MIN(lod, 4095.0f / 256) : 0; }  // NaN: 0
static void limitLods(const char *encoder, const char *selector) {
    if (!definesMethod(encoder, selector)) return;
    Method method = class_getInstanceMethod(objc_getClass(encoder), sel_registerName(selector));
    SEL _cmd = method_getName(method);
    void (*original)(id, SEL, id, float, float, NSUInteger) = (void *)method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(id self, id sampler, float min, float max, NSUInteger index) {
        original(self, _cmd, sampler, limitedLod(min), limitedLod(max), index);
    }));
}
static void limitLodArrays(const char *encoder, const char *selector) {
    if (!definesMethod(encoder, selector)) return;
    Method method = class_getInstanceMethod(objc_getClass(encoder), sel_registerName(selector));
    SEL _cmd = method_getName(method);
    typedef const id __unsafe_unretained *Samplers;
    void (*original)(id, SEL, Samplers, const float *, const float *, NSRange) = (void *)method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(id self, Samplers samplers, const float *mins, const float *maxs, NSRange range) {
        enum { kSamplers = 16 };
        float limitedMins[kSamplers], limitedMaxs[kSamplers];
        if (!mins || !maxs || range.length > kSamplers) return original(self, _cmd, samplers, mins, maxs, range);
        for (NSUInteger i = 0; i < range.length; i++) limitedMins[i] = limitedLod(mins[i]), limitedMaxs[i] = limitedLod(maxs[i]);
        original(self, _cmd, samplers, limitedMins, limitedMaxs, range);
    }));
}
static void limitEncoderLods(void) {
    static const char kRender[] = "MTLIGAccelRenderCommandEncoder", kCompute[] = "MTLIGAccelComputeCommandEncoder";
    limitLods(kRender, "setVertexSamplerState:lodMinClamp:lodMaxClamp:atIndex:");
    limitLods(kRender, "setFragmentSamplerState:lodMinClamp:lodMaxClamp:atIndex:");
    limitLods(kCompute, "setSamplerState:lodMinClamp:lodMaxClamp:atIndex:");
    limitLodArrays(kRender, "setVertexSamplerStates:lodMinClamps:lodMaxClamps:withRange:");
    limitLodArrays(kRender, "setFragmentSamplerStates:lodMinClamps:lodMaxClamps:withRange:");
    limitLodArrays(kCompute, "setSamplerStates:lodMinClamps:lodMaxClamps:withRange:");
}

// CHAL_INTEL::ChalContext::PatchSamplerObject copies a sampler argument into a compute kernel's sampler state, but not its compare
// function (depth compares always gave 0) nor its LOD PreClamp Enable (the filter choice ignored lodMinClamp). Both are copied after
// it. The function has no Objective-C name, so its first instructions are replaced, if they are the ones known here. (s50, s51)
typedef struct {
    size_t copied;                // whole instructions, at least the 12 bytes the jump takes
    ptrdiff_t heapOffset;         // of the state heap in tagCHALCommandPacket
    size_t length;
    unsigned char code[42];
} KnownFunction;
static const KnownFunction kHaswell = {12, 0x1d8, 42, {
    0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55, 0x41, 0x54, 0x53, 0xff, 0x87, 0x6c, 0x06, 0x00, 0x00, 0x4c, 0x8b,
    0x1a, 0x4d, 0x85, 0xdb, 0x0f, 0x84, 0x13, 0x04, 0x00, 0x00, 0x4c, 0x8b, 0x89, 0xd8, 0x01, 0x00, 0x00, 0x44, 0x8b, 0x56, 0x0c}};
static const KnownFunction kIvyBridge = {17, 0x1f0, 40, {
    0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x54, 0x53, 0xff, 0x87, 0x64, 0x06, 0x00, 0x00, 0x4c, 0x8b, 0x12,
    0x4d, 0x85, 0xd2, 0x0f, 0x84, 0xf9, 0x03, 0x00, 0x00, 0x4c, 0x8b, 0x89, 0xf0, 0x01, 0x00, 0x00, 0x44, 0x8b, 0x5e, 0x0c}};
static const KnownFunction *known;
typedef void (*PatchSampler)(void *, const void *, const void *, void *, const void *);
static PatchSampler originalPatchSampler;

static void patchSampler(void *context, const void *patchInfo, const void *argument, void *packet, const void *textures) {
    originalPatchSampler(context, patchInfo, argument, packet, textures);
    void *sampler = argument ? *(void *const *)argument : NULL;
    char *heap = packet ? *(char **)((char *)packet + known->heapOffset) : NULL;
    if (!sampler || !heap) return;
    const uint32_t *from = samplerState(sampler);
    uint32_t *to = (uint32_t *)(heap + *(const uint32_t *)((const char *)patchInfo + 0xc));
    const uint32_t kCompareFunction = 7u << 1, kLodPreClamp = 1u << 28;
    to[1] = (to[1] & ~kCompareFunction) | (from[1] & kCompareFunction);
    to[0] = (to[0] & ~kLodPreClamp) | (from[0] & kLodPreClamp);
}

enum { kJumpLength = 12 };
static unsigned char *writeJump(unsigned char *at, const void *target) {  // mov rax, target; jmp rax
    const uint64_t address = (uint64_t)target;
    *at++ = 0x48, *at++ = 0xb8;
    memcpy(at, &address, sizeof address);
    at += sizeof address;
    *at++ = 0xff, *at++ = 0xe0;
    return at;
}
// Returns a copy of the first `copied` bytes that goes on in the function after them; the function itself now jumps to `replacement`.
static void *replaceFunction(unsigned char *function, size_t copied, void *replacement) {
    unsigned char *original = mmap(NULL, vm_page_size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (original == MAP_FAILED) return NULL;
    memcpy(original, function, copied);
    writeJump(original + copied, function + copied);
    vm_address_t page = trunc_page((vm_address_t)function);
    vm_size_t size = round_page((vm_address_t)function + kJumpLength) - page;
    if (mprotect(original, vm_page_size, PROT_READ | PROT_EXEC) ||
        vm_protect(mach_task_self(), page, size, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS)
        return NULL;
    writeJump(function, replacement);
    vm_protect(mach_task_self(), page, size, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
    return original;
}
static void fixComputeSamplers(void) {
    unsigned char *function = dlsym(RTLD_DEFAULT, "_ZN10CHAL_INTEL11ChalContext18PatchSamplerObjectEPKNS_20tagArgumentPatchInfoERK16"
                                                  "sSamplerArgumentPNS_20tagCHALCommandPacketEPK16sTextureArgument");
    const KnownFunction *candidate = isIvyBridgeDriver() ? &kIvyBridge : &kHaswell;
    if (!function || memcmp(function, candidate->code, candidate->length)) return report("PatchSamplerObject isn't the known one");
    known = candidate;
    originalPatchSampler = (PatchSampler)replaceFunction(function, known->copied, (void *)patchSampler);
}

void installIntelSamplers(void) {
    Class sampler = objc_getClass("MTLIGSampler");
    if (originalInitState || !sampler || switchedOff("LEGACY_METAL_INTEL_SAMPLERS")) return;
    limitEncoderLods();
    Ivar state = class_getInstanceVariable(sampler, "samplerState");
    const char *encoding = state ? ivar_getTypeEncoding(state) : "";
    if (!strstr(encoding, "=\"AnisotropicAlgorithm\"b1\"TextureLODBias\"b13\"MinModeFilter\"b3\"MagModeFilter\"b3") ||
        !strstr(encoding, "\"LODPreClampEnable\"b1\"TextureBorderColorMode\"b1\"\"b1\"SamplerDisable\"b1\"CubeSurfaceControlMode\"b1\"ShadowFunction\"b3"))
        return report("the Intel driver's sampler layout isn't the known one");
    stateOffset = ivar_getOffset(state);
    originalInitState = (void *)replaceMethod("MTLIGSampler", "initializeSamplerState:", (IMP)initState);
    fixComputeSamplers();
}
