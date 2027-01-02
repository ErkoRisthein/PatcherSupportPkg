// Kernels on Haswell read and write a cube as a flat 2D array, which the driver makes of the cube's description for each dispatch. It left out the view's
// first layer, so reads and writes of a view that starts after a texture's first cube went to that one. ../tools/redirect_calls.py makes the driver call
// its function through a pointer. (s139)
#import "IntelDrivers.h"
#include "RedirectedCall.h"

enum { kFlatArray = 5 };                     // how the kernel sees the texture
enum { kFirstLayerOfView = 0xfc };           // in MTLIGAccelTextureInfo, 16 bits
enum { kLayerWord = 4, kLayerShift = 18 };   // MinimumArrayElement, 11 bits of the hardware's surface description
static const uint32_t kLayerMask = 0x7ffu << kLayerShift;
static ptrdiff_t infoOffset;

typedef void (*DescribeTexture)(void *context, const char *texture, uint32_t *surface, void *dispatch, bool isRead, uint32_t shape, uint32_t firstLayer, uint32_t level);
static DescribeTexture originalDescribeTexture;
static void describeTexture(void *context, const char *texture, uint32_t *surface, void *dispatch, bool isRead, uint32_t shape, uint32_t firstLayer, uint32_t level) {
    originalDescribeTexture(context, texture, surface, dispatch, isRead, shape, firstLayer, level);
    if (!texture || shape != kFlatArray || !isCube((__bridge id<MTLTexture>)(const void *)texture)) return;
    const uint32_t first = firstLayer + *(const uint16_t *)(texture + infoOffset + kFirstLayerOfView);
    surface[kLayerWord] = (surface[kLayerWord] & ~kLayerMask) | (first << kLayerShift & kLayerMask);
}

void installHaswellCubeViews(void) {
    if (!isHaswellDriver() || switchedOff("LEGACY_METAL_HASWELL_CUBE_VIEWS")) return;
    void *function = dlsym(RTLD_DEFAULT, "_ZN10CHAL_INTEL11ChalContext22PatchImageSurfaceStateEP17MTLIGAccelTexturePNS_34_CHAL_SURFACE_STATE_DESCRIPTOR_G75E"
                                         "PNS_20tagCHALCommandPacketEbjjj");
    void **pointer = function ? redirectedCallPointer(function) : NULL;
    Ivar info = class_getInstanceVariable(objc_getClass("MTLIGAccelTexture"), "m_Info");
    if (!pointer || !info) return report("the driver's calls that describe kernels' textures aren't redirected");
    infoOffset = ivar_getOffset(info);
    originalDescribeTexture = (DescribeTexture)function;
    __atomic_store_n(pointer, (void *)describeTexture, __ATOMIC_RELEASE);
}
