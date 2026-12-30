// Textures and views the Haswell and Ivy Bridge drivers describe wrong to the GPU.
#import "IntelDrivers.h"
#include <objc/message.h>

static const char kTexture[] = "MTLIGAccelTexture";
static ptrdiff_t infoOffset, arrayLengthOffset;  // of the ivars m_Info and _arrayLength

// m_Info starts with the texture's SURFACE_STATE for the sampler, then the one for render targets (Gen7: 8 dwords each).
enum { kSurfaceDwords = 8 };
static uint32_t *samplerState(void *texture) { return (uint32_t *)((char *)texture + infoOffset); }
static uint32_t *targetState(void *texture) { return samplerState(texture) + kSurfaceDwords; }
static BOOL knowsLayout(Ivar info, Ivar arrayLength) {
    const char *encoding = info ? ivar_getTypeEncoding(info) : "";
    BOOL sizes = strstr(encoding, "{MTLIGAccelTextureInfo=\"hwSurfaceState\"{SGfxSurfaceState") == encoding &&
                 strstr(encoding, "}\"hwSurfaceStateTarget\"{SGfxSurfaceState") && strstr(encoding, "\"SurfaceHorizontalAlignment\"b1");
    return sizes && strstr(encoding, "\"relativeLevel\"S\"relativeLevelRange\"S\"relativeSlice\"S") && arrayLength &&
           strstr(encoding, "\"resourceOffset\"Q\"\"{?=\"mcsValid\"b1\"hasHiZ\"b1") &&
           !strcmp(ivar_getTypeEncoding(arrayLength), "Q");
}

// Copies don't keep the driver's HiZ up to date with the depth of levels and slices above 0. Haswell's driver makes a texture without
// HiZ while its device's bHizDisable is set, so depth textures that have such levels or slices are made that way. (s22, s42)
static ptrdiff_t hizDisableOffset;  // 0: no such switch
static BOOL isDepth(MTLPixelFormat format) {
    return format == MTLPixelFormatDepth16Unorm || format == MTLPixelFormatDepth32Float || format == MTLPixelFormatDepth24Unorm_Stencil8 ||
           format == MTLPixelFormatDepth32Float_Stencil8;
}
static BOOL hasMoreThanOnePlane(MTLTextureType type, NSUInteger levels, NSUInteger slices) {
    return levels > 1 || slices > 1 || (type != MTLTextureType2D && type != MTLTextureType2DMultisample);
}

// Ivy Bridge's driver has no such switch, but flags in each texture. With HiZ it loses clears, draws and copies in levels above 0, and
// level 0 after a pass on another. It writes depth out of the HiZ at the end of each pass, so a texture can lose its HiZ at any time: it
// keeps it, for drawing up to 4 times faster, until a level above 0 is first used. (s70, s71, s72, s105) For slices see IntelDepthCopies.m.
static BOOL hasHiZFlags;
enum { kDepthState = 0x44, kClearRequirements = 0x5c, kFlags = 0x118 };                       // in m_Info
enum { kEnablesHiZ = 1 << 22, kClearsHiZ = 1 << 6, kHasHiZ = 1 << 1, kNeedsHiZInit = 1 << 18 };  // in these
static _Atomic uint32_t *infoBits(id<MTLTexture> texture, ptrdiff_t field) {
    return (_Atomic uint32_t *)((char *)(__bridge void *)texture + infoOffset + field);
}
BOOL hasHiZ(id<MTLTexture> texture) {
    if (hasHiZFlags) return (*infoBits(texture, kFlags) & kHasHiZ) != 0;
    return !hizDisableOffset || !hasMoreThanOnePlane(texture.textureType, texture.mipmapLevelCount, texture.arrayLength);
}
static void dropHiZ(id<MTLTexture> texture) {
    if (!hasHiZ(texture)) return;
    *infoBits(texture, kFlags) &= ~(uint32_t)(kHasHiZ | kNeedsHiZInit);
    *infoBits(texture, kDepthState) &= ~(uint32_t)kEnablesHiZ;
    *infoBits(texture, kClearRequirements) &= ~(uint32_t)kClearsHiZ;
    report("depth texture with several levels goes on without HiZ");
}
BOOL losesHiZ(id<MTLTexture> texture, NSUInteger level) {
    return hasHiZFlags && level && texture.mipmapLevelCount > 1 && isDepth(texture.pixelFormat) && hasHiZ(texture);
}
// The driver prepares a texture's HiZ in the first pass encoded on it. Passes encoded later but run before that one lost their depth, and
// writing the HiZ out put old depth over theirs. So both run now, before everything that isn't committed yet. (s107)
// Metal hands each queue's buffers to the GPU in the background, where the app's next one could overtake ours: its commit waits for them.
static void (*originalCommit)(id, SEL);
static dispatch_group_t notScheduled;
static void commitAfterHiZ(id self, SEL _cmd) {
    resolveMultisampledDepth(self, nil);
    if (dispatch_group_wait(notScheduled, DISPATCH_TIME_NOW))
        dispatch_group_wait(notScheduled, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC));  // a limit, so that it can never hang an app
    originalCommit(self, _cmd);
}
// Not for textures in heaps: another texture may still use their memory.
static void runNow(id<MTLTexture> texture, id<MTLCommandBuffer> before, void (^encode)(id<MTLCommandBuffer>)) {
    id<MTLCommandQueue> queue = madeOnce(@"HiZ queue", ^id { return [texture.device newCommandQueueWithMaxCommandBufferCount:512]; });
    if (texture.heap || before.commandQueue == queue) return;
    id<MTLCommandBuffer> commandBuffer = [queue commandBuffer];
    encode(commandBuffer);
    dispatch_group_enter(notScheduled);
    [commandBuffer addScheduledHandler:^(id<MTLCommandBuffer> scheduled) { dispatch_group_leave(notScheduled); }];
    originalCommit(commandBuffer, @selector(commit));
    report("HiZ of a depth texture prepared or written out ahead of the passes not committed yet");
}
void prepareDepthLevel(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture, NSUInteger level) {
    if (!hasHiZFlags || !isDepth(texture.pixelFormat)) return;
    NSUInteger slice = 0;
    id<MTLTexture> root = rootTexture(texture, &level, &slice);
    if (*infoBits(root, kFlags) & kNeedsHiZInit) runNow(root, commandBuffer, ^(id<MTLCommandBuffer> now) { emptyPassOnFirstSlice(now, root); });
    if (losesHiZ(root, level)) {
        runNow(root, commandBuffer, ^(id<MTLCommandBuffer> now) { settleDepth(now, root); });
        settleDepth(commandBuffer, root);
        dropHiZ(root);
    }
    if (!hasHiZ(root)) dropHiZ(texture);  // a view has the flags its texture had when it was made
}
static id makingWithoutHiZ(id<MTLDevice> device, MTLTextureDescriptor *descriptor, id (^make)(void)) NS_RETURNS_RETAINED;
static id makingWithoutHiZ(id<MTLDevice> device, MTLTextureDescriptor *descriptor, id (^make)(void)) {
    if (!hizDisableOffset || !isDepth(descriptor.pixelFormat) || descriptor.sampleCount > 1 ||
        !hasMoreThanOnePlane(descriptor.textureType, descriptor.mipmapLevelCount, descriptor.arrayLength))
        return make();
    @synchronized(device) {
        bool *hizDisable = (bool *)((char *)(__bridge void *)device + hizDisableOffset), before = *hizDisable;
        *hizDisable = true;
        id texture = make();
        *hizDisable = before;
        report("depth texture with several levels or slices made without HiZ");
        return texture;
    }
}
static id (*originalHeapNewTexture)(id, SEL, MTLTextureDescriptor *) NS_RETURNS_RETAINED;
static id heapNewTexture(id self, SEL _cmd, MTLTextureDescriptor *descriptor) NS_RETURNS_RETAINED;
static id heapNewTexture(id self, SEL _cmd, MTLTextureDescriptor *descriptor) {
    return makingWithoutHiZ([(id<MTLHeap>)self device], descriptor, ^{ return originalHeapNewTexture(self, _cmd, descriptor); });
}

// On Ivy Bridge all work on faces 1 to 5 of a depth or stencil cube from a heap ends in a GPU error, but none on the slices of an array,
// which takes the same memory. So such a cube is a view of an array, which makeAliasable is for. (s111)
static Class cubeInHeap;  // a view, until its dealloc: that calls makeAliasable, but others may still use the array
static void makeAliasable(id self, SEL _cmd) { [((id<MTLTexture>)self).parentTexture makeAliasable]; }
static BOOL isAliasable(id self, SEL _cmd) { return ((id<MTLTexture>)self).parentTexture.isAliasable; }
static void deallocCube(void *self, SEL _cmd) {
    object_setClass((__bridge id)self, class_getSuperclass(cubeInHeap));
    ((void (*)(void *, SEL))objc_msgSend)(self, _cmd);
}
static Class makeCubeInHeap(void) {
    Class cube = objc_allocateClassPair(objc_getClass(kTexture), "LegacyDepthCubeInHeap", 0);
    if (!cube) return Nil;
    class_addMethod(cube, @selector(makeAliasable), (IMP)makeAliasable, "v@:");
    class_addMethod(cube, @selector(isAliasable), (IMP)isAliasable, "B@:");
    class_addMethod(cube, sel_registerName("dealloc"), (IMP)deallocCube, "v@:");
    objc_registerClassPair(cube);
    return cube;
}
static id newCubeInHeap(id self, SEL _cmd, MTLTextureDescriptor *descriptor) NS_RETURNS_RETAINED;
static id newCubeInHeap(id self, SEL _cmd, MTLTextureDescriptor *descriptor) {
    const BOOL cube = descriptor.textureType == MTLTextureTypeCube || descriptor.textureType == MTLTextureTypeCubeArray;
    if (!cube || !holdsDepthOrStencil(descriptor.pixelFormat)) return originalHeapNewTexture(self, _cmd, descriptor);
    MTLTextureDescriptor *faces = [descriptor copy];
    faces.textureType = MTLTextureType2DArray;
    faces.arrayLength = 6 * MAX(descriptor.arrayLength, (NSUInteger)1);
    id<MTLTexture> array = originalHeapNewTexture(self, _cmd, faces);
    id<MTLTexture> view = [array newTextureViewWithPixelFormat:descriptor.pixelFormat
                                                   textureType:descriptor.textureType
                                                        levels:NSMakeRange(0, descriptor.mipmapLevelCount)
                                                        slices:NSMakeRange(0, faces.arrayLength)];
    if (view) object_setClass(view, cubeInHeap);
    report("depth or stencil cube in a heap made as an array");
    return view;
}

// Shaders read multisampled Stencil8 wrong past the largest power of two below the width, but Depth32Float_Stencil8's stencil right:
// such textures are made as that, and their Stencil8 views as X32_Stencil8. Not in heaps, which were sized for Stencil8. (s40, s67)
static id (*originalNewTexture)(id, SEL, MTLTextureDescriptor *) NS_RETURNS_RETAINED;
static id newTexture(id self, SEL _cmd, MTLTextureDescriptor *descriptor) NS_RETURNS_RETAINED;
static id newTexture(id self, SEL _cmd, MTLTextureDescriptor *descriptor) {
    if (descriptor.pixelFormat != MTLPixelFormatStencil8 || descriptor.sampleCount <= 1)
        return makingWithoutHiZ(self, descriptor, ^{ return originalNewTexture(self, _cmd, descriptor); });
    MTLTextureDescriptor *changed = [descriptor copy];
    changed.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    changed.usage |= MTLTextureUsagePixelFormatView;
    report("multisampled Stencil8 texture made as Depth32Float_Stencil8");
    return originalNewTexture(self, _cmd, changed);
}
static MTLPixelFormat viewFormat(id<MTLTexture> texture, MTLPixelFormat format) {
    BOOL standIn = format == MTLPixelFormatStencil8 && texture.sampleCount > 1 && texture.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
    return standIn ? MTLPixelFormatX32_Stencil8 : format;
}
static id (*originalNewView)(id, SEL, MTLPixelFormat) NS_RETURNS_RETAINED;
static id newView(id self, SEL _cmd, MTLPixelFormat format) NS_RETURNS_RETAINED;
static id newView(id self, SEL _cmd, MTLPixelFormat format) { return originalNewView(self, _cmd, viewFormat(self, format)); }
static id (*originalNewRangeView)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange) NS_RETURNS_RETAINED;
static id newRangeView(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices) NS_RETURNS_RETAINED;
static id newRangeView(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices) {
    return originalNewRangeView(self, _cmd, viewFormat(self, format), type, levels, slices);
}

// A 2D-array view that doesn't start at slice 0 reaches only the slices below its own count: the limit leaves the start out. The
// view's surface state is built again with start + count as the array length. (s16)
enum { kRelativeLevel = 0xf8, kRelativeSlice = 0xfc };  // in m_Info; checked against the parent's before use
static uint16_t infoField(const void *texture, ptrdiff_t field) { return *(const uint16_t *)((const char *)texture + infoOffset + field); }
static void *(*originalInitView)(void *, SEL, void *, MTLPixelFormat, MTLTextureType, NSRange, NSRange);  // an init: no ARC
static void *initView(void *self, SEL _cmd, void *parent, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices) {
    void *view = originalInitView(self, _cmd, parent, format, type, levels, slices);
    if (!view || !parent || type != MTLTextureType2DArray) return view;
    uint16_t slice = infoField(view, kRelativeSlice);
    NSUInteger *arrayLength = (NSUInteger *)((char *)view + arrayLengthOffset), count = *arrayLength;
    if (!slice || count != slices.length || slice != infoField(parent, kRelativeSlice) + slices.location ||
        infoField(view, kRelativeLevel) != infoField(parent, kRelativeLevel) + levels.location)
        return view;
    *arrayLength = slice + count;
    ((void (*)(void *, SEL))objc_msgSend)(view, sel_registerName("initializeHWSurfaceState"));
    *arrayLength = count;
    report("2D-array view from slice %u: surface state built again", slice);
    return view;
}

// In the state for writable 2D-array views in fragment functions, the min LOD is 0 and Depth the whole texture's, so size queries
// returned level 0's size and the texture's layer count. Only queries read either field. (s45, s49)
static void fixQueries(uint32_t *sampler, uint32_t *target) {
    uint32_t lod = target[5] & 0xf, minLod = target[5] >> 4 & 0xf;
    if (lod && !minLod) target[5] |= lod << 4;
    uint32_t depth = sampler[3] >> 21, firstLayer = sampler[4] >> 18 & 0x7ff;
    BOOL is2D = sampler[0] >> 29 == 1;
    if (firstLayer && is2D && target[3] >> 21 > depth) target[3] = (target[3] & 0x1fffff) | depth << 21;
}
// Stencil views get the depth plane's horizontal mip alignment of 4, but the stencil plane is laid out with 8. (s43)
static void alignStencil(uint32_t *sampler, MTLPixelFormat format) {
    if (format == MTLPixelFormatX32_Stencil8 || format == MTLPixelFormatX24_Stencil8) sampler[0] |= 1u << 15;
}
static void (*originalSurfaceState)(id, SEL);
static void surfaceState(id self, SEL _cmd) {
    originalSurfaceState(self, _cmd);
    void *texture = (__bridge void *)self;
    fixQueries(samplerState(texture), targetState(texture));
    alignStencil(samplerState(texture), ((id<MTLTexture>)self).pixelFormat);
}

void installIntelTextures(void) {
    Class texture = objc_getClass(kTexture);
    if (originalNewTexture || !texture || switchedOff("LEGACY_METAL_INTEL_TEXTURES")) return;
    originalNewTexture = (void *)replaceMethod("MTLIGAccelDevice", "newTextureWithDescriptor:", (IMP)newTexture);
    Ivar hizDisable = class_getInstanceVariable(objc_getClass("MTLIGAccelDevice"), "bHizDisable");
    if (hizDisable && !strcmp(ivar_getTypeEncoding(hizDisable), "B")) {
        hizDisableOffset = ivar_getOffset(hizDisable);
        originalHeapNewTexture = (void *)replaceMethod("MTLIGAccelHeap", "newTextureWithDescriptor:", (IMP)heapNewTexture);
    }
    originalNewView = (void *)replaceMethod(kTexture, "newTextureViewWithPixelFormat:", (IMP)newView);
    originalNewRangeView = (void *)replaceMethod(kTexture, "newTextureViewWithPixelFormat:textureType:levels:slices:", (IMP)newRangeView);
    Ivar info = class_getInstanceVariable(texture, "m_Info"), arrayLength = class_getInstanceVariable(texture, "_arrayLength");
    if (!knowsLayout(info, arrayLength)) return report("the Intel driver's texture layout isn't the known one");
    infoOffset = ivar_getOffset(info);
    arrayLengthOffset = ivar_getOffset(arrayLength);
    originalInitView = (void *)replaceMethod(kTexture, "initWithTexture:pixelFormat:textureType:levels:slices:", (IMP)initView);
    originalSurfaceState = (void *)replaceMethod(kTexture, "initializeHWSurfaceState", (IMP)surfaceState);
    if (!isIvyBridgeDriver() || switchedOff("LEGACY_METAL_INTEL_DEPTH_LEVELS")) return;
    notScheduled = dispatch_group_create();
    originalCommit = (void *)replaceMethod("MTLIGAccelCommandBuffer", "commit", (IMP)commitAfterHiZ);
    hasHiZFlags = originalCommit != NULL;
    cubeInHeap = makeCubeInHeap();
    if (cubeInHeap) originalHeapNewTexture = (void *)replaceMethod("MTLIGAccelHeap", "newTextureWithDescriptor:", (IMP)newCubeInHeap);
}
