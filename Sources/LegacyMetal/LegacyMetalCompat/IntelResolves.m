// At the end of a pass the driver tells the kernel driver how to bring its depth and stencil to where shaders read them, but always for one
// sample (IGRenderPass::generateResolveOptions), on Haswell only stencil: of a multisampled texture a clear reached only the first quarter, and
// what was drawn over loaded depth nothing. The right number is put in before the driver sends it. (s66, s108, s121)
#import "IntelDrivers.h"

// In the C++ encoder behind an MTLIGAccelRenderCommandEncoder, read in the disassembly of the 11.7.10 driver
typedef struct { ptrdiff_t place, resource; } ResolveOptions;  // place: slice, level, samples; resource: what is brought up to date, 0 or -1 if nothing
typedef struct { ptrdiff_t samples, state; ResolveOptions depth, stencil; } PassLayout;
static const PassLayout *passLayout(void) {
    enum { kOnIvyBridge = 0x990, kOnHaswell = 0xa30 };  // where the pass is in the encoder
    static const PassLayout ivyBridge = {kOnIvyBridge + 0x4ac, kOnIvyBridge + 0x4bc, {kOnIvyBridge + 0xd30, kOnIvyBridge + 0xd38}, {kOnIvyBridge + 0xde0, kOnIvyBridge + 0xde8}};
    static const PassLayout haswell = {kOnHaswell + 0x4ac, kOnHaswell + 0x4cc, {kOnHaswell + 0xdc0, kOnHaswell + 0xfa0}, {kOnHaswell + 0xe70, kOnHaswell + 0xfb0}};
    return isIvyBridgeDriver() ? &ivyBridge : &haswell;
}
enum { kHasResolveOptions = 1u << 26, kSamplesShift = 28 };
static const uint64_t kSamplesMask = 0x1fULL << kSamplesShift;
static BOOL knowsLayout(Ivar encoder) {
    enum { kLengthOfAllFields = 13418 };  // Ivy Bridge's type encoding lists them; Haswell's says nothing, so who uses it looks at the code instead
    return encoder && (isHaswellDriver() || strlen(ivar_getTypeEncoding(encoder)) == kLengthOfAllFields);
}
char *driverEncoderOf(id<MTLRenderCommandEncoder> encoder) {
    static ptrdiff_t offset = -1;  // of the pointer to it
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Ivar driverEncoder = class_getInstanceVariable(objc_getClass("MTLIGAccelRenderCommandEncoder"), "_pIGRenderEncoder");
        if (knowsLayout(driverEncoder)) offset = ivar_getOffset(driverEncoder);
        else report("the Intel driver's encoder layout isn't the known one");
    });
    return offset < 0 ? NULL : *(char **)((char *)(__bridge void *)encoder + offset);
}

uint32_t samplesOfPass(const char *driverEncoder) { return *(const uint32_t *)(driverEncoder + passLayout()->samples); }

static BOOL setSamples(char *driverEncoder, ResolveOptions options, uint32_t samples) {
    uint64_t *place = (uint64_t *)(driverEncoder + options.place);
    const uint64_t resource = *(uint64_t *)(driverEncoder + options.resource);
    const BOOL isForOne = resource && resource != UINT64_MAX && (*place & kSamplesMask) >> kSamplesShift == 1;
    if (isForOne) *place = (*place & ~kSamplesMask) | (uint64_t)samples << kSamplesShift;
    return isForOne;
}
static BOOL isOn;
void resolveAllSamples(id<MTLRenderCommandEncoder> encoder) {
    char *driverEncoder = isOn ? driverEncoderOf(encoder) : NULL;
    if (!driverEncoder) return;
    const PassLayout *layout = passLayout();
    const uint32_t samples = samplesOfPass(driverEncoder);
    if ((samples != 4 && samples != 8) || !(*(uint32_t *)(driverEncoder + layout->state) & kHasResolveOptions)) return;
    const BOOL depth = setSamples(driverEncoder, layout->depth, samples);
    const BOOL stencil = setSamples(driverEncoder, layout->stencil, samples);
    if (depth || stencil) report("multisampled depth or stencil resolved with all samples");
}

void installIntelResolves(void) {
    isOn = (isIvyBridgeDriver() || isHaswellDriver()) && !switchedOff("LEGACY_METAL_INTEL_RESOLVES");
}
