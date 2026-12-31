// Tessellated draws with argument buffers crashed on Haswell. Before each draw the driver binds what the argument buffers refer to, and takes the list of
// it from the vertex program. In a tessellated pipeline the app's vertex function is the domain program: that one's list is used for such draws. And the
// driver never told the domain stage where the argument buffers' samplers are. (s138; the compiler's part is in ../IntelAdapter, compileDomainKeepingMembers)
#import "IntelDrivers.h"
#import <dlfcn.h>

// In the C++ encoder behind an MTLIGAccelRenderCommandEncoder
enum { kVertexProgram = 0x13530, kDomainProgram = 0x13610, kHasDomainProgram = 0x13640 };
enum { kVertexSamplers = 0x115c0, kDomainSamplers = kVertexSamplers + 0x500, kReferredSamplers = 0x20, kReferredLevelLimits = 0x238 };  // SamplerStages, pointers in them
static const uint8_t kLoadsVertexProgram[] = {0x48, 0x8b, 0xb0, 0x30, 0x35, 0x01, 0x00};                                              // in bindEmulationArguments
static const uint8_t kChecksDomainProgram[] = {0x80, 0xbf, 0x40, 0x36, 0x01, 0x00, 0x00}, kLoadsDomainProgram[] = {0x48, 0x8b, 0x83, 0x10, 0x36, 0x01, 0x00};  // in writeDSState
enum { kStartOfFunction = 128 };
static ptrdiff_t driverEncoderOffset;

static void shareWithDomainStage(char *driverEncoder, ptrdiff_t pointer) {
    *(void **)(driverEncoder + kDomainSamplers + pointer) = *(void **)(driverEncoder + kVertexSamplers + pointer);
}
static void (*originalBindArguments)(id encoder, SEL selector);
static void bindArguments(__unsafe_unretained id encoder, SEL selector) {
    char *driverEncoder = *(char **)((char *)(__bridge void *)encoder + driverEncoderOffset);
    if (!driverEncoder[kHasDomainProgram]) return originalBindArguments(encoder, selector);
    shareWithDomainStage(driverEncoder, kReferredSamplers);
    shareWithDomainStage(driverEncoder, kReferredLevelLimits);
    void **vertexProgram = (void **)(driverEncoder + kVertexProgram), *itself = *vertexProgram;
    *vertexProgram = *(void **)(driverEncoder + kDomainProgram);
    originalBindArguments(encoder, selector);
    *vertexProgram = itself;
}

static BOOL startsWithCode(const void *function, const uint8_t *code, size_t length) { return function && memmem(function, kStartOfFunction, code, length); }

void installHaswellPatchArguments(void) {
    if (!isHaswellDriver() || switchedOff("LEGACY_METAL_HASWELL_PATCH_ARGUMENTS")) return;
    static const char kEncoder[] = "MTLIGAccelRenderCommandEncoder", kBindArguments[] = "bindEmulationArguments";
    Ivar driverEncoder = class_getInstanceVariable(objc_getClass(kEncoder), "_pIGRenderEncoder");
    const void *writeDomainState = dlsym(RTLD_DEFAULT, "_ZN27IGAccelRenderCommandEncoder12writeDSStateEv");
    const void *bind = (const void *)class_getMethodImplementation(objc_getClass(kEncoder), sel_registerName(kBindArguments));
    if (!driverEncoder || !startsWithCode(bind, kLoadsVertexProgram, sizeof kLoadsVertexProgram) || !startsWithCode(writeDomainState, kChecksDomainProgram, sizeof kChecksDomainProgram) ||
        !startsWithCode(writeDomainState, kLoadsDomainProgram, sizeof kLoadsDomainProgram))
        return report("the driver's tessellated draws aren't the known ones");
    driverEncoderOffset = ivar_getOffset(driverEncoder);
    originalBindArguments = (void (*)(id, SEL))replaceMethod(kEncoder, kBindArguments, (IMP)bindArguments);
}
