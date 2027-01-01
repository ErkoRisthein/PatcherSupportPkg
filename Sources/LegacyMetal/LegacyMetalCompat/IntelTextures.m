// Textures and views the Haswell and Ivy Bridge drivers describe wrong to the GPU.
#import "IntelDrivers.h"
#include <objc/message.h>
#include <IOSurface/IOSurfaceObjC.h>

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
           strstr(encoding, "\"resourceOffset\"Q\"\"{?=\"mcsValid\"b1\"hasHiZ\"b1") && strstr(encoding, "\"isTexView\"b1\"isStencilTexView\"b1") &&
           !strcmp(ivar_getTypeEncoding(arrayLength), "Q");
}

// Copies don't keep the driver's HiZ up to date with the depth of levels and slices above 0. Haswell's driver makes a texture without
// HiZ while its device's bHizDisable is set, so depth textures that have such levels or slices are made that way. (s22, s42)
static ptrdiff_t hizDisableOffset;  // 0: no such switch
static BOOL hasMoreThanOnePlane(MTLTextureType type, NSUInteger levels, NSUInteger slices) {
    return levels > 1 || slices > 1 || (type != MTLTextureType2D && type != MTLTextureType2DMultisample);
}

// Ivy Bridge's driver has no such switch, but flags in each texture. With HiZ it loses clears, draws and copies in levels above 0, and
// level 0 after a pass on another. It writes depth out of the HiZ at the end of each pass, so a texture can lose its HiZ at any time: it
// keeps it, for drawing up to 4 times faster, until a level above 0 is first used. (s70, s71, s72, s105) For slices see IntelDepthCopies.m.
static BOOL hasHiZFlags;
enum { kDepthState = 0x44, kClearRequirements = 0x5c, kFlags = 0x118 };                       // in m_Info
enum { kEnablesHiZ = 1 << 22, kClearsHiZ = 1 << 6, kHasHiZ = 1 << 1, kNeedsHiZInit = 1 << 18 };  // in these
enum { kIsStencilView = 1 << 14, kHasValidDepth = 1 << 11 };                                     // in kFlags, too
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
    report("depth texture goes on without HiZ");
}
BOOL losesHiZ(id<MTLTexture> texture, NSUInteger level) {
    return hasHiZFlags && level && texture.mipmapLevelCount > 1 && isDepth(texture.pixelFormat) && hasHiZ(texture);
}
// The driver prepares a texture's HiZ in the first pass encoded on it. Passes encoded later but run before that one lost their depth, and
// writing the HiZ out put old depth over theirs. So both run now, before everything that isn't committed yet. (s107)
// Metal hands each queue's buffers to the GPU in the background, where the app's next one could overtake ours: its commit waits for them. And
// ours could overtake the app's last ones: writing out waits for those.
static void (*originalCommit)(id, SEL);
static dispatch_group_t oursNotScheduled, appsNotScheduled;
static _Atomic BOOL anyDepthLevels;  // most apps never have any: their commits aren't counted
static void commitCounted(id<MTLCommandBuffer> commandBuffer, dispatch_group_t notScheduled) {
    dispatch_group_enter(notScheduled);
    [commandBuffer addScheduledHandler:^(id<MTLCommandBuffer> scheduled) { dispatch_group_leave(notScheduled); }];
    originalCommit(commandBuffer, @selector(commit));
}
static void waitForAll(dispatch_group_t notScheduled) {
    if (dispatch_group_wait(notScheduled, DISPATCH_TIME_NOW))
        dispatch_group_wait(notScheduled, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC));  // a limit, so that it can never hang an app
}
static void commitAfterHiZ(id self, SEL _cmd) {
    waitForAll(oursNotScheduled);
    if (anyDepthLevels) return commitCounted(self, appsNotScheduled);
    originalCommit(self, _cmd);
}
// Not for textures in heaps: another texture may still use their memory.
static void runNow(id<MTLTexture> texture, id<MTLCommandBuffer> before, void (^encode)(id<MTLCommandBuffer>)) {
    id<MTLCommandQueue> queue = madeOnce(@"HiZ queue", ^id { return [texture.device newCommandQueueWithMaxCommandBufferCount:512]; });
    if (texture.heap || before.commandQueue == queue) return;
    id<MTLCommandBuffer> commandBuffer = [queue commandBuffer];
    encode(commandBuffer);
    commitCounted(commandBuffer, oursNotScheduled);
    report("HiZ of a depth texture prepared or written out ahead of the passes not committed yet");
}
// Ivy Bridge GPUs write a HiZ block of 8x4 texels only when a draw covers more than its first two rows: always with 16-bit depth, with 32-bit
// depth where the block holds the byte 0xfe. A texture whose height leaves one or two rows over had those tested against what the memory held
// before. So the HiZ of a new one is cleared through a view that says it has whole blocks, for which there is room. (s126) Antialiased textures
// store each sample as a texel of its own, 4 as 2x2 and 8 as 4x2, so their blocks have fewer pixels.
// LEGACY_METAL_INTEL_LAST_DEPTH_ROWS=0 turns it off for 32-bit depth.
static BOOL clears32BitBlocks;
enum { kDepthSize = 0x4c };  // in m_Info: from bit 4 on the width - 1, from bit 18 on the height - 1
static NSUInteger blockWidth(id<MTLTexture> texture) { return texture.sampleCount > 4 ? 2 : texture.sampleCount > 1 ? 4 : 8; }
static NSUInteger blockHeight(id<MTLTexture> texture) { return texture.sampleCount > 2 ? 2 : 4; }
static BOOL endsInHalfBlock(id<MTLTexture> texture) {
    const NSUInteger rowsLeft = texture.height % blockHeight(texture);
    if (!hasHiZFlags || !rowsLeft || rowsLeft > blockHeight(texture) / 2) return NO;
    return (texture.pixelFormat == MTLPixelFormatDepth16Unorm || (clears32BitBlocks && isDepth(texture.pixelFormat))) && hasHiZ(texture);
}
static NSUInteger *side(id<MTLTexture> texture, const char *name) {
    return (NSUInteger *)((char *)(__bridge void *)texture + ivar_getOffset(class_getInstanceVariable(object_getClass(texture), name)));
}
static NSUInteger roundedUp(NSUInteger side, NSUInteger block) { return (side + block - 1) / block * block; }
static id<MTLTexture> viewOfWholeBlocks(id<MTLTexture> texture) {
    const NSUInteger width = roundedUp(texture.width, blockWidth(texture)), height = roundedUp(texture.height, blockHeight(texture));
    id<MTLTexture> view = [texture newTextureViewWithPixelFormat:texture.pixelFormat];
    *side(view, "_width") = width;
    *side(view, "_height") = height;
    *infoBits(view, kDepthSize) = (uint32_t)((height - 1) << 18 | (width - 1) << 4);
    return view;
}
static void clearWholeBlocks(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture) {
    MTLRenderPassDescriptor *clear = [MTLRenderPassDescriptor renderPassDescriptor];
    clear.depthAttachment.texture = viewOfWholeBlocks(texture);
    clear.depthAttachment.loadAction = MTLLoadActionClear;
    clear.depthAttachment.storeAction = MTLStoreActionStore;
    for (NSUInteger slice = 0; slice < texture.arrayLength * (isCube(texture) ? 6 : 1); slice++) {
        clear.depthAttachment.slice = slice;
        [driverEncoder(commandBuffer, clear) endEncoding];
    }
    report("HiZ of a depth texture cleared in whole blocks");
}
static void clearNewTexture(id<MTLTexture> texture) {
    if (endsInHalfBlock(texture)) runNow(texture, nil, ^(id<MTLCommandBuffer> now) { clearWholeBlocks(now, texture); });
}
// Others may use the memory of a texture from a heap, before its first pass and between any two: so its blocks are cleared right before each
// pass that needs nothing of what is in the texture. It goes without HiZ if its first pass does. After that one, the driver's clears leave out
// all blocks that a side cuts off, with 16-bit depth.
static BOOL cutsBlocks(id<MTLTexture> texture) {
    return hasHiZFlags && (texture.width % blockWidth(texture) || texture.height % blockHeight(texture)) &&
           texture.pixelFormat == MTLPixelFormatDepth16Unorm && hasHiZ(texture);
}
static void clearTextureInHeap(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture, MTLLoadAction loadAction) {
    if (!texture.heap) return;
    const BOOL isNew = (*infoBits(texture, kFlags) & kNeedsHiZInit) != 0;
    if (!endsInHalfBlock(texture) && (isNew || !cutsBlocks(texture))) return;
    const BOOL isUnused = loadAction != MTLLoadActionLoad && !hasMoreThanOnePlane(texture.textureType, texture.mipmapLevelCount, texture.arrayLength);
    if (isUnused) clearWholeBlocks(commandBuffer, texture);
    else if (isNew) dropHiZ(texture);
}
// A view has the flags its texture had when it was made. A pass over several slices of one made before the texture's first pass prepared the HiZ
// again, and all depth in it was lost.
static void prepareOnce(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> view, id<MTLTexture> root) {
    if (view == root || !(*infoBits(view, kFlags) & kNeedsHiZInit)) return;
    if (*infoBits(root, kFlags) & kNeedsHiZInit) emptyPassOnFirstSlice(commandBuffer, root);  // in a heap: not prepared ahead
    *infoBits(view, kFlags) &= ~(uint32_t)kNeedsHiZInit;
    report("depth isn't prepared again for a view");
}
void prepareDepthLevel(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture, NSUInteger level, MTLLoadAction loadAction) {
    if (!hasHiZFlags || !isDepth(texture.pixelFormat)) return;
    NSUInteger slice = 0;
    id<MTLTexture> root = rootTexture(texture, &level, &slice);
    clearTextureInHeap(commandBuffer, root, loadAction);
    if (*infoBits(root, kFlags) & kNeedsHiZInit) {
        runNow(root, commandBuffer, ^(id<MTLCommandBuffer> now) { emptyPassOnFirstSlice(now, root); });
    }
    if (losesHiZ(root, level)) {
        waitForAll(appsNotScheduled);
        runNow(root, commandBuffer, ^(id<MTLCommandBuffer> now) { settleDepth(now, root); });
        settleDepth(commandBuffer, root);
        dropHiZ(root);
    }
    prepareOnce(commandBuffer, texture, root);
    if (!hasHiZ(root)) dropHiZ(texture);
}
// On Haswell only textures with one plane have HiZ, and the driver looks at the flag of what is attached, a view or its texture. Whichever came
// second was prepared again, and all depth was lost: so a view has its texture's flag during the pass, and the texture gets it back. (i159)
static BOOL viewsBorrowFlag;
static void copyNeedForHiZ(id<MTLTexture> from, id<MTLTexture> to) {
    if (*infoBits(from, kFlags) & kNeedsHiZInit) *infoBits(to, kFlags) |= kNeedsHiZInit;
    else *infoBits(to, kFlags) &= ~(uint32_t)kNeedsHiZInit;
}
void lendNeedForHiZ(id<MTLTexture> attached, BOOL isEncoded) {
    if (!viewsBorrowFlag || !attached.parentTexture || !isDepth(attached.pixelFormat)) return;
    NSUInteger level = 0, slice = 0;
    id<MTLTexture> root = rootTexture(attached, &level, &slice);
    if (isEncoded) copyNeedForHiZ(attached, root);
    else copyNeedForHiZ(root, attached);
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
// Shaders read multisampled Stencil8 wrong past the largest power of two below the width, but Depth32Float_Stencil8's stencil right:
// such textures are made as that, and their Stencil8 views as X32_Stencil8. Shaders given the texture itself would read its depth, so it
// says that it is such a view, and has no valid depth: the kernel driver brings only that up to date where there is any. In heaps, too: apps that
// ask for the size of such a texture get the one it takes, and where a heap has no room for it, it stays Stencil8. (s40, s67, s113, s121)
static BOOL isMultisampledStencil(MTLTextureDescriptor *descriptor) { return descriptor.pixelFormat == MTLPixelFormatStencil8 && descriptor.sampleCount > 1; }
static MTLTextureDescriptor *withDepth(MTLTextureDescriptor *stencil) {
    MTLTextureDescriptor *changed = [stencil copy];
    changed.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    changed.usage |= MTLTextureUsagePixelFormatView;
    return changed;
}
static void showStencilToShaders(id<MTLTexture> texture) {
    id<MTLTexture> stencil = infoOffset ? [texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8] : nil;
    if (!stencil) return;
    memcpy(samplerState((__bridge void *)texture), samplerState((__bridge void *)stencil), kSurfaceDwords * sizeof(uint32_t));
    *infoBits(texture, kFlags) = (*infoBits(texture, kFlags) & ~(uint32_t)kHasValidDepth) | kIsStencilView;
}
static MTLSizeAndAlign (*originalHeapSize)(id, SEL, MTLTextureDescriptor *);
static MTLSizeAndAlign heapSize(id self, SEL _cmd, MTLTextureDescriptor *descriptor) {
    return originalHeapSize(self, _cmd, isMultisampledStencil(descriptor) ? withDepth(descriptor) : descriptor);
}
static id (*originalHeapNewTexture)(id, SEL, MTLTextureDescriptor *) NS_RETURNS_RETAINED;
static id newFlatInHeap(id self, SEL _cmd, MTLTextureDescriptor *descriptor) NS_RETURNS_RETAINED;
static id newFlatInHeap(id self, SEL _cmd, MTLTextureDescriptor *descriptor) {
    id<MTLTexture> stencil = originalHeapSize && isMultisampledStencil(descriptor) ? originalHeapNewTexture(self, _cmd, withDepth(descriptor)) : nil;
    if (stencil) {
        showStencilToShaders(stencil);
        report("multisampled Stencil8 texture in a heap made as Depth32Float_Stencil8");
        return stencil;
    }
    return makingWithoutHiZ([(id<MTLHeap>)self device], descriptor, ^{ return originalHeapNewTexture(self, _cmd, descriptor); });
}

// The kernel driver takes a heap for a texture with one face. Kernels that reach faces 1 to 5 of a cube from a heap through a flat
// view, and all work on those faces with depth or stencil, end in a GPU error, but none on the slices of an array, which takes the same
// memory. So such a cube is a view of an array, which makeAliasable is for. (s111, s127)
static Class cubeInHeap;  // a view, until its dealloc: that calls makeAliasable, but others may still use the array
static void makeAliasable(id self, SEL _cmd) { [((id<MTLTexture>)self).parentTexture makeAliasable]; }
static BOOL isAliasable(id self, SEL _cmd) { return ((id<MTLTexture>)self).parentTexture.isAliasable; }
static void deallocCube(void *self, SEL _cmd) {
    object_setClass((__bridge id)self, class_getSuperclass(cubeInHeap));
    ((void (*)(void *, SEL))objc_msgSend)(self, _cmd);
}
static Class makeCubeInHeap(void) {
    Class cube = objc_allocateClassPair(objc_getClass(kTexture), "LegacyCubeInHeap", 0);
    if (!cube) return Nil;
    class_addMethod(cube, @selector(makeAliasable), (IMP)makeAliasable, "v@:");
    class_addMethod(cube, @selector(isAliasable), (IMP)isAliasable, "B@:");
    class_addMethod(cube, sel_registerName("dealloc"), (IMP)deallocCube, "v@:");
    objc_registerClassPair(cube);
    return cube;
}
static id newInHeap(id self, SEL _cmd, MTLTextureDescriptor *descriptor) NS_RETURNS_RETAINED;
static id newInHeap(id self, SEL _cmd, MTLTextureDescriptor *descriptor) {
    const BOOL cube = descriptor.textureType == MTLTextureTypeCube || descriptor.textureType == MTLTextureTypeCubeArray;
    if (!cube || !cubeInHeap) return newFlatInHeap(self, _cmd, descriptor);
    MTLTextureDescriptor *faces = [descriptor copy];
    faces.textureType = MTLTextureType2DArray;
    faces.arrayLength = 6 * MAX(descriptor.arrayLength, (NSUInteger)1);
    id<MTLTexture> array = newFlatInHeap(self, _cmd, faces);
    id<MTLTexture> view = [array newTextureViewWithPixelFormat:descriptor.pixelFormat
                                                   textureType:descriptor.textureType
                                                        levels:NSMakeRange(0, descriptor.mipmapLevelCount)
                                                        slices:NSMakeRange(0, faces.arrayLength)];
    if (view) object_setClass(view, cubeInHeap);
    report("cube in a heap made as an array");
    return view;
}

static id (*originalNewTexture)(id, SEL, MTLTextureDescriptor *) NS_RETURNS_RETAINED;
static id newTexture(id self, SEL _cmd, MTLTextureDescriptor *descriptor) NS_RETURNS_RETAINED;
static id newTexture(id self, SEL _cmd, MTLTextureDescriptor *descriptor) {
    if (isDepth(descriptor.pixelFormat) && descriptor.mipmapLevelCount > 1) anyDepthLevels = YES;
    if (!isMultisampledStencil(descriptor)) {
        id<MTLTexture> texture = makingWithoutHiZ(self, descriptor, ^{ return originalNewTexture(self, _cmd, descriptor); });
        clearNewTexture(texture);
        return texture;
    }
    report("multisampled Stencil8 texture made as Depth32Float_Stencil8");
    id<MTLTexture> texture = originalNewTexture(self, _cmd, withDepth(descriptor));
    if (texture) showStencilToShaders(texture);
    return texture;
}
static BOOL showsStencil(id<MTLTexture> texture) { return infoOffset && (*infoBits(texture, kFlags) & kIsStencilView); }
static MTLPixelFormat viewFormat(id<MTLTexture> texture, MTLPixelFormat format) {
    if (texture.sampleCount < 2 || texture.pixelFormat != MTLPixelFormatDepth32Float_Stencil8) return format;
    BOOL wantsStencil = format == MTLPixelFormatStencil8 || (format == texture.pixelFormat && showsStencil(texture));
    return wantsStencil ? MTLPixelFormatX32_Stencil8 : format;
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
// The samples of a color texture lie one after the other in memory, each in the texture's height rounded up to 4 rows. Copies divide the rows
// that the driver notes for the whole texture by the samples, but it rounds those up to 32, which moves the samples of 4x textures apart. (s128)
void correctRowsOfSamples(id<MTLTexture> texture) {
    enum { kRows = 0x6c, kBlock = 4 };  // kRows: in m_Info
    const uint32_t rows = (uint32_t)(texture.sampleCount * ((texture.height + kBlock - 1) / kBlock * kBlock));
    if (infoOffset && isIvyBridgeDriver() && *infoBits(texture, kRows) > rows) *infoBits(texture, kRows) = rows;
}

// The kernel driver finds what a pass has left to write out for shaders by the id of a texture from a heap. A view gets an id of
// its own, by which there was nothing to find: it shares the texture's. (Ids are only counted up, so no other texture gets it.) (s112, s115)
enum { kTopLevelResourceID = 0xf0, kResourceID = 0x108, kIsFromHeap = 1 << 20 };  // in m_Info
static uint64_t *resourceID(void *texture, ptrdiff_t field) { return (uint64_t *)((char *)texture + infoOffset + field); }
static BOOL hasIDInHeap(void *texture) {
    const uint64_t resource = *resourceID(texture, kResourceID);
    return (*infoBits((__bridge id)texture, kFlags) & kIsFromHeap) && resource && resource == *resourceID(texture, kTopLevelResourceID);
}
static void shareIDInHeap(void *view, void *parent) {
    const BOOL hasKnownLayout = isIvyBridgeDriver() || isHaswellDriver();
    if (!hasKnownLayout || !hasIDInHeap(view) || !hasIDInHeap(parent) || !holdsDepthOrStencil(((__bridge id<MTLTexture>)parent).pixelFormat)) return;
    *resourceID(view, kTopLevelResourceID) = *resourceID(view, kResourceID) = *resourceID(parent, kResourceID);
    report("view of a depth or stencil texture in a heap shares its id");
}
static void *(*originalInitView)(void *, SEL, void *, MTLPixelFormat, MTLTextureType, NSRange, NSRange);  // an init: no ARC
static void *initView(void *self, SEL _cmd, void *parent, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices) {
    void *view = originalInitView(self, _cmd, parent, format, type, levels, slices);
    if (view && parent) shareIDInHeap(view, parent);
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
id<MTLTexture> stencilOf(id<MTLTexture> texture, NSUInteger level, NSUInteger slice) {  // the framework refuses without the usage for views
    const MTLPixelFormat format = texture.pixelFormat == MTLPixelFormatStencil8 ? MTLPixelFormatStencil8 : MTLPixelFormatX32_Stencil8;
    void *(*init)(void *, SEL, void *, MTLPixelFormat, MTLTextureType, NSRange, NSRange) = (void *)objc_msgSend;
    void *view = (__bridge_retained void *)[objc_getClass(kTexture) alloc];
    view = init(view, sel_registerName("initWithTexture:pixelFormat:textureType:levels:slices:"), (__bridge void *)texture, format,
                MTLTextureType2D, NSMakeRange(level, 1), NSMakeRange(slice, 1));
    return (__bridge_transfer id)view;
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
// Vertex and fragment functions write to textures, and read read_write ones, through the state for targets. It says that there is one
// level, so all others were out of reach. It gets the levels of the state for the sampler: the first one and how many follow. (i118)
static void reachAllLevels(const uint32_t *sampler, uint32_t *target, id<MTLTexture> texture) {
    enum { kLevels = 0xff };
    if (texture.mipmapLevelCount < 2 || !(texture.usage & MTLTextureUsageShaderWrite) || switchedOff("LEGACY_METAL_INTEL_WRITABLE_LEVELS")) return;
    target[5] = (target[5] & ~(uint32_t)kLevels) | (sampler[5] & kLevels);
}
// Stencil views get the depth plane's horizontal mip alignment of 4, but the stencil plane is laid out with 8. (s43)
static void alignStencil(uint32_t *sampler, MTLPixelFormat format) {
    if (format == MTLPixelFormatX32_Stencil8 || format == MTLPixelFormatX24_Stencil8) sampler[0] |= 1u << 15;
}
// The kernel driver returns plane 0's row length for all planes of an IOSurface. Theirs get what it does to plane 0's: whole tiles. (s117)
enum { kRowLength = 0x64, kTiling = 0x70 };  // in m_Info
enum { kTiledY = 3, kTileRowLength = 128 };
static void useRowLengthOfPlane(id<MTLTexture> texture) {
    if (!texture.iosurface || !texture.iosurfacePlane || *infoBits(texture, kTiling) != kTiledY) return;
    NSUInteger length = [(__bridge IOSurface *)texture.iosurface bytesPerRowOfPlaneAtIndex:texture.iosurfacePlane];
    *infoBits(texture, kRowLength) = (uint32_t)((length + kTileRowLength - 1) / kTileRowLength * kTileRowLength);
}
static void (*originalSurfaceState)(id, SEL);
static void surfaceState(id self, SEL _cmd) {
    useRowLengthOfPlane(self);
    originalSurfaceState(self, _cmd);
    void *texture = (__bridge void *)self;
    fixQueries(samplerState(texture), targetState(texture));
    reachAllLevels(samplerState(texture), targetState(texture), self);
    alignStencil(samplerState(texture), ((id<MTLTexture>)self).pixelFormat);
}

void installIntelTextures(void) {
    Class texture = objc_getClass(kTexture);
    if (originalNewTexture || !texture || switchedOff("LEGACY_METAL_INTEL_TEXTURES")) return;
    originalNewTexture = (void *)replaceMethod("MTLIGAccelDevice", "newTextureWithDescriptor:", (IMP)newTexture);
    Ivar hizDisable = class_getInstanceVariable(objc_getClass("MTLIGAccelDevice"), "bHizDisable");
    if (hizDisable && !strcmp(ivar_getTypeEncoding(hizDisable), "B")) hizDisableOffset = ivar_getOffset(hizDisable);
    cubeInHeap = makeCubeInHeap();
    if (!switchedOff("LEGACY_METAL_INTEL_STENCIL_IN_HEAPS"))
        originalHeapSize = (void *)replaceMethod("MTLIGAccelDevice", "heapTextureSizeAndAlignWithDescriptor:", (IMP)heapSize);
    originalHeapNewTexture = (void *)replaceMethod("MTLIGAccelHeap", "newTextureWithDescriptor:", (IMP)newInHeap);
    originalNewView = (void *)replaceMethod(kTexture, "newTextureViewWithPixelFormat:", (IMP)newView);
    originalNewRangeView = (void *)replaceMethod(kTexture, "newTextureViewWithPixelFormat:textureType:levels:slices:", (IMP)newRangeView);
    Ivar info = class_getInstanceVariable(texture, "m_Info"), arrayLength = class_getInstanceVariable(texture, "_arrayLength");
    if (!knowsLayout(info, arrayLength)) return report("the Intel driver's texture layout isn't the known one");
    infoOffset = ivar_getOffset(info);
    arrayLengthOffset = ivar_getOffset(arrayLength);
    originalInitView = (void *)replaceMethod(kTexture, "initWithTexture:pixelFormat:textureType:levels:slices:", (IMP)initView);
    originalSurfaceState = (void *)replaceMethod(kTexture, "initializeHWSurfaceState", (IMP)surfaceState);
    if (switchedOff("LEGACY_METAL_INTEL_DEPTH_LEVELS")) return;
    viewsBorrowFlag = isHaswellDriver() && strstr(ivar_getTypeEncoding(info), "\"canSampleHiZ\"b1\"needsHiZInit\"b1\"isSeparateStencil\"b1");
    if (!isIvyBridgeDriver()) return;
    oursNotScheduled = dispatch_group_create();
    appsNotScheduled = dispatch_group_create();
    originalCommit = (void *)replaceMethod("MTLIGAccelCommandBuffer", "commit", (IMP)commitAfterHiZ);
    hasHiZFlags = originalCommit != NULL;
    clears32BitBlocks = !switchedOff("LEGACY_METAL_INTEL_LAST_DEPTH_ROWS");
}
