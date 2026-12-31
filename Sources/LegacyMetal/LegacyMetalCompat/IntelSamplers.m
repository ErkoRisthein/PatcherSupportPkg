// Samplers the Haswell and Ivy Bridge drivers set up wrong.
#import "IntelDrivers.h"
#include <dlfcn.h>
#include "RedirectedCall.h"

static ptrdiff_t stateOffset;  // of MTLIGSampler's samplerState, a Gen7 SAMPLER_STATE
static uint32_t *samplerState(void *sampler) { return (uint32_t *)((char *)sampler + stateOffset); }

// Gen7 looks up 2x2 texels even for a nearest sample. With seamless cube addressing one of them is missing at a face's corner, and an integer
// format, which can't average the rest, gives 0: the last texel of each face, and all of faces with 1x1 or 2x2. Nearest samplers, where
// it changes nothing, get addressing within the face, but not those with a border: it would show along the faces' edges. (s34, s52, s122)
static BOOL isNearest(const uint32_t *state) { return !(state[0] >> 14 & 7) && !(state[0] >> 17 & 7); }  // MinModeFilter, MagModeFilter
static void stayOnFace(uint32_t *state) { state[1] &= ~1u; }                                             // CubeSurfaceControlMode: programmed
static BOOL usesBorder(const uint32_t *state) {
    enum { kBorder = 4 };
    return (state[3] & 7) == kBorder || (state[3] >> 3 & 7) == kBorder || (state[3] >> 6 & 7) == kBorder;  // the r, t and s address modes
}

static void keepNearestOnFace(uint32_t *state) {
    if (isNearest(state) && !usesBorder(state)) stayOnFace(state);
}

static void (*originalInitState)(id, SEL, id);
static void initState(id self, SEL _cmd, id descriptor) {
    originalInitState(self, _cmd, descriptor);
    keepNearestOnFace(samplerState((__bridge void *)self));
}

// Haswell's driver sets up the samplers written in vertex and fragment functions in a function that it calls through a pointer. (i99)
typedef uint32_t *(*SetUpInlineSampler)(void *stage, uint8_t sampler, uintptr_t constant, const bool *isEmulated);
static SetUpInlineSampler originalSetUpInline;
static uint32_t *setUpInline(void *stage, uint8_t sampler, uintptr_t constant, const bool *isEmulated) {
    uint32_t *state = originalSetUpInline(stage, sampler, constant, isEmulated);
    keepNearestOnFace(state);
    return state;
}
static BOOL fixInlineSamplers(void) {
    void *function = dlsym(RTLD_DEFAULT, "_ZN12SamplerStage23setupInlineSamplerStateEh19sInlineSamplerStateRKb");
    void **pointer = function ? redirectedCallPointer(function) : NULL;
    if (!pointer) return NO;
    originalSetUpInline = (SetUpInlineSampler)function;
    __atomic_store_n(pointer, (void *)setUpInline, __ATOMIC_RELEASE);
    return YES;
}

// Ivy Bridge's driver sets up each sampler of a draw for the texture it goes with, also those written in the shader. So only the samplers of
// integer cubes change there, and they clamp: any other addressing would take the texels along a face's edge from its other side or
// the border. Its two functions for that are called through pointers. (s122)
typedef uint32_t *(*SetUpSampler)(char *stage, uint8_t texture, uint8_t sampler, uintptr_t, const bool *isEmulated, const bool *);
static SetUpSampler originalSetUpArgument, originalSetUpConstant;
static id (*currentTexture)(void *encoder, uint32_t stage, uint8_t texture, bool isEmulated);

static uint32_t *withinFace(uint32_t *state, char *stage, uint8_t index, const bool *isEmulated) {
    if (!isNearest(state)) return state;
    enum { kEncoder = 0x278, kStage = 0x240 };  // in the driver's SamplerStage, as in kTextureLookup
    id<MTLTexture> texture = currentTexture(*(void **)(stage + kEncoder), *(uint32_t *)(stage + kStage), index, *isEmulated);
    if (!texture || !isCube(texture) || !holdsIntegers(texture.pixelFormat)) return state;
    const uint32_t kClamp = 2, kAddressModes = 0x1ff;
    stayOnFace(state);
    state[3] = (state[3] & ~kAddressModes) | kClamp << 6 | kClamp << 3 | kClamp;
    return state;
}
static uint32_t *setUpArgument(char *stage, uint8_t texture, uint8_t sampler, uintptr_t depth, const bool *isEmulated, const bool *isExtra) {
    return withinFace(originalSetUpArgument(stage, texture, sampler, depth, isEmulated, isExtra), stage, texture, isEmulated);
}
static uint32_t *setUpConstant(char *stage, uint8_t texture, uint8_t sampler, uintptr_t constant, const bool *isEmulated, const bool *isExtra) {
    return withinFace(originalSetUpConstant(stage, texture, sampler, constant, isEmulated, isExtra), stage, texture, isEmulated);
}

static BOOL fixIntegerCubes(void) {
    char *argument = dlsym(RTLD_DEFAULT, "_ZN12SamplerStage20bindSamplerToTextureEhhRbRKbS2_");
    char *constant = dlsym(RTLD_DEFAULT, "_ZN12SamplerStage23setupInlineSamplerStateEhh19sInlineSamplerStateRKbS2_");
    void **argumentPointer = argument ? redirectedCallPointer(argument) : NULL, **constantPointer = constant ? redirectedCallPointer(constant) : NULL;
    // currentTexture(stage->encoder, stage->number, texture, *isEmulated)
    static const unsigned char kTextureLookup[] = {0x49, 0x8b, 0xbc, 0x24, 0x78, 0x02, 0, 0, 0x41, 0x8b, 0x84, 0x24, 0x40, 0x02,
                                                   0, 0, 0x41, 0x0f, 0xb6, 0x08, 0x40, 0x0f, 0xb6, 0xd6, 0x89, 0xc6, 0xe8};
    enum { kLookupOffset = 0xd8 };
    if (!argumentPointer || !constantPointer || memcmp(argument + kLookupOffset, kTextureLookup, sizeof kTextureLookup)) return NO;
    char *distance = argument + kLookupOffset + sizeof kTextureLookup;
    currentTexture = (void *)(distance + sizeof(int32_t) + *(int32_t *)distance);
    originalSetUpArgument = (SetUpSampler)argument;
    originalSetUpConstant = (SetUpSampler)constant;
    __atomic_store_n(argumentPointer, (void *)setUpArgument, __ATOMIC_RELEASE);
    __atomic_store_n(constantPointer, (void *)setUpConstant, __ATOMIC_RELEASE);
    return YES;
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
// it. ../tools/redirect_calls.py makes the driver call it through a pointer. (s50, s51)
// For a kernel's integer cube it makes the sampler clamp and sets its color key, but in the sampler object itself, so all later passes got that,
// too. It only reads the object's memory otherwise, so it gets a copy. (i140)
typedef struct {
    ptrdiff_t heapOffset;  // of the state heap in tagCHALCommandPacket
    size_t length;
    unsigned char code[42];
} KnownFunction;
static const KnownFunction kHaswell = {0x1d8, 42, {
    0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55, 0x41, 0x54, 0x53, 0xff, 0x87, 0x6c, 0x06, 0x00, 0x00, 0x4c, 0x8b,
    0x1a, 0x4d, 0x85, 0xdb, 0x0f, 0x84, 0x13, 0x04, 0x00, 0x00, 0x4c, 0x8b, 0x89, 0xd8, 0x01, 0x00, 0x00, 0x44, 0x8b, 0x56, 0x0c}};
static const KnownFunction kIvyBridge = {0x1f0, 40, {
    0x55, 0x48, 0x89, 0xe5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x54, 0x53, 0xff, 0x87, 0x64, 0x06, 0x00, 0x00, 0x4c, 0x8b, 0x12,
    0x4d, 0x85, 0xd2, 0x0f, 0x84, 0xf9, 0x03, 0x00, 0x00, 0x4c, 0x8b, 0x89, 0xf0, 0x01, 0x00, 0x00, 0x44, 0x8b, 0x5e, 0x0c}};
static const KnownFunction *known;
typedef struct { void *sampler; uint16_t minLod, maxLod; } SamplerArgument;
typedef void (*PatchSampler)(void *, const void *, const SamplerArgument *, void *, const void *);
static PatchSampler originalPatchSampler;
enum { kSamplerObjectSize = 72 };

static void patchSampler(void *context, const void *patchInfo, const SamplerArgument *argument, void *packet, const void *textures) {
    void *sampler = argument ? argument->sampler : NULL;
    _Alignas(16) char object[kSamplerObjectSize];
    if (sampler) memcpy(object, sampler, sizeof object);
    const SamplerArgument copy = sampler ? (SamplerArgument){object, argument->minLod, argument->maxLod} : (SamplerArgument){0};
    originalPatchSampler(context, patchInfo, &copy, packet, textures);
    char *heap = packet ? *(char **)((char *)packet + known->heapOffset) : NULL;
    if (!sampler || !heap) return;
    const uint32_t *from = samplerState(sampler);
    uint32_t *to = (uint32_t *)(heap + *(const uint32_t *)((const char *)patchInfo + 0xc));
    const uint32_t kCompareFunction = 7u << 1, kLodPreClamp = 1u << 28;
    to[1] = (to[1] & ~kCompareFunction) | (from[1] & kCompareFunction);
    to[0] = (to[0] & ~kLodPreClamp) | (from[0] & kLodPreClamp);
}

static void fixComputeSamplers(void) {
    if (class_getInstanceSize(objc_getClass("MTLIGSampler")) != kSamplerObjectSize) return report("the driver's sampler objects aren't the known ones");
    void *function = dlsym(RTLD_DEFAULT, "_ZN10CHAL_INTEL11ChalContext18PatchSamplerObjectEPKNS_20tagArgumentPatchInfoERK16"
                                         "sSamplerArgumentPNS_20tagCHALCommandPacketEPK16sTextureArgument");
    known = isIvyBridgeDriver() ? &kIvyBridge : &kHaswell;
    void **pointer = function && !memcmp(function, known->code, known->length) ? redirectedCallPointer(function) : NULL;
    if (!pointer) return report("PatchSamplerObject isn't the known one, or its call isn't redirected");
    originalPatchSampler = (PatchSampler)function;
    __atomic_store_n(pointer, (void *)patchSampler, __ATOMIC_RELEASE);
}

void installIntelSamplers(void) {
    Class sampler = objc_getClass("MTLIGSampler");
    if (stateOffset || !sampler || switchedOff("LEGACY_METAL_INTEL_SAMPLERS")) return;
    limitEncoderLods();
    Ivar state = class_getInstanceVariable(sampler, "samplerState");
    const char *encoding = state ? ivar_getTypeEncoding(state) : "";
    if (!strstr(encoding, "=\"AnisotropicAlgorithm\"b1\"TextureLODBias\"b13\"MinModeFilter\"b3\"MagModeFilter\"b3") ||
        !strstr(encoding, "\"LODPreClampEnable\"b1\"TextureBorderColorMode\"b1\"\"b1\"SamplerDisable\"b1\"CubeSurfaceControlMode\"b1\"ShadowFunction\"b3"))
        return report("the Intel driver's sampler layout isn't the known one");
    stateOffset = ivar_getOffset(state);
    if (!isIvyBridgeDriver()) originalInitState = (void *)replaceMethod("MTLIGSampler", "initializeSamplerState:", (IMP)initState);
    if (!(isIvyBridgeDriver() ? fixIntegerCubes() : fixInlineSamplers())) report("the driver's functions that set up samplers aren't the known ones, or their calls aren't redirected");
    fixComputeSamplers();
}
