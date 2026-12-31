// At the end of a pass Ivy Bridge's driver tells the kernel driver how to bring its depth and stencil to where shaders read them, but always
// for one sample (IGRenderPass::generateResolveOptions): of a multisampled texture a clear reached only the first quarter, and what was drawn
// over loaded depth nothing. The right number is put in before the driver sends it. (s66, s108, s121)
#import "IntelDrivers.h"

// In the C++ encoder behind an MTLIGAccelRenderCommandEncoder, read in the disassembly of the 11.7.10 driver
enum { kPass = 0x990, kState = kPass + 0x4bc, kDepthOptions = kPass + 0xd30, kStencilOptions = kPass + 0xde0 };
enum { kHasResolveOptions = 1u << 26, kSamplesShift = 28 };
static const uint64_t kSamplesMask = 0x1fULL << kSamplesShift;
typedef struct { uint64_t place, resource; } ResolveOptions;  // place: slice, level, samples; the rest isn't used here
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

uint32_t samplesOfPass(const char *driverEncoder) {
    enum { kOnIvyBridge = 0xe3c, kOnHaswell = 0xedc };
    return *(const uint32_t *)(driverEncoder + (isIvyBridgeDriver() ? kOnIvyBridge : kOnHaswell));
}

static BOOL setSamples(ResolveOptions *options, uint32_t samples) {
    const BOOL isFilled = options->resource && options->resource != UINT64_MAX && (options->place & kSamplesMask) >> kSamplesShift == 1;
    if (isFilled) options->place = (options->place & ~kSamplesMask) | (uint64_t)samples << kSamplesShift;
    return isFilled;
}
static BOOL isOn;
void resolveAllSamples(id<MTLRenderCommandEncoder> encoder) {
    char *driverEncoder = isOn ? driverEncoderOf(encoder) : NULL;
    if (!driverEncoder) return;
    const uint32_t samples = samplesOfPass(driverEncoder);
    if ((samples != 4 && samples != 8) || !(*(uint32_t *)(driverEncoder + kState) & kHasResolveOptions)) return;
    const BOOL depth = setSamples((ResolveOptions *)(driverEncoder + kDepthOptions), samples), stencil = setSamples((ResolveOptions *)(driverEncoder + kStencilOptions), samples);
    if (depth || stencil) report("multisampled depth or stencil resolved with all samples");
}

void installIntelResolves(void) {
    isOn = isIvyBridgeDriver() && !switchedOff("LEGACY_METAL_INTEL_RESOLVES");
}
