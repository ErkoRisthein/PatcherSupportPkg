// The kernels' compiler splits a cube in two: samples and sizes take it as a cube, reads and writes as a flat 2D array, which the driver makes of the
// cube for each dispatch. That array always starts at the first layer, so reads and writes of a view that starts after a texture's first cube went to
// that one. The driver takes a 2D-array view as it is: the flat half of such a cube gets one, at a texture index of its own. (s139)
#import "IntelDrivers.h"

typedef struct {
    uint32_t number, kind, isLocal, stateOffset, reserved, index, element, isDriversOwn, unused, isRead, shape, rest[3];
    void *resource;
    void *object;
} KernelArgument;  // tagArgumentPatchInfo
enum { kArguments = 0x298, kArgumentCount = 0x4a98, kMostArguments = 256, kImage = 0x11, kFlatArray = 5, kTextures = 31 };
_Static_assert(sizeof(KernelArgument) == 72 && kArguments + kMostArguments * sizeof(KernelArgument) == kArgumentCount, "the driver's layout");
typedef struct { KernelArgument *first; uint32_t count; } KernelArguments;

static KernelArguments argumentsOf(id<MTLComputePipelineState> pipeline) {  // none if the layout isn't the known one
    static ptrdiff_t offset;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static const char kLayout[] = "^{tagDecodedBinaryInfo={tagKernelInfo=*IIIIII****[512c]{_chal_memory_info_t=@^vQQIIIBI}}"
                                      "{tagWorkGrpInfo=I[3I]BBBBBBBBBBB}[256{tagArgumentPatchInfo=IIBIIIIBIBIII^{__IOAccelResource}@}]I";
        Ivar binary = class_getInstanceVariable(objc_getClass("MTLIGComputePipelineState"), "chalDecodedKernelBinary");
        if (binary && !strncmp(ivar_getTypeEncoding(binary), kLayout, sizeof kLayout - 1)) offset = ivar_getOffset(binary);
        else report("the Ivy Bridge driver's kernels aren't laid out as we know them");
    });
    char *binary = pipeline && offset ? *(char **)((char *)(__bridge void *)pipeline + offset) : NULL;
    if (!binary) return (KernelArguments){NULL, 0};
    return (KernelArguments){(KernelArgument *)(binary + kArguments), MIN(*(const uint32_t *)(binary + kArgumentCount), (uint32_t)kMostArguments)};
}
static BOOL isAppsTexture(const KernelArgument *a) { return a->kind == kImage && !(a->isDriversOwn & 1); }
static uint32_t textureIndex(const KernelArgument *a) { return a->index + a->element; }

NSData *splitCubes(id<MTLComputePipelineState> pipeline) {
    const KernelArguments all = argumentsOf(pipeline);
    const KernelArgument *const end = all.first + all.count;
    uint32_t taken = 0, sampled = 0;  // a bit for each texture index
    for (const KernelArgument *a = all.first; a < end; a++) {
        if (!isAppsTexture(a) || textureIndex(a) >= kTextures) continue;
        taken |= 1u << textureIndex(a);
        if (a->shape != kFlatArray) sampled |= 1u << textureIndex(a);
    }
    NSMutableData *splits = nil;
    for (KernelArgument *a = all.first; a < end; a++) {
        if (!isAppsTexture(a) || a->shape != kFlatArray || textureIndex(a) >= kTextures) continue;
        CubeSplit split = {(uint8_t)textureIndex(a), (uint8_t)textureIndex(a)};
        if (sampled & 1u << split.cube) {
            const uint32_t isFree = ~taken & ((1u << kTextures) - 1);
            if (!isFree) continue;
            split.flat = (uint8_t)(31 - __builtin_clz(isFree));
            taken |= 1u << split.flat;
            a->index = split.flat, a->element = 0;
        }
        if (!splits) splits = [NSMutableData data];
        [splits appendBytes:&split length:sizeof split];
    }
    return splits;
}

static id<MTLTexture> flatView(id<MTLTexture> cube, NSUInteger level, NSUInteger slice, id<MTLTexture> root) {
    static const void *kFlatViewKey = &kFlatViewKey;
    @synchronized(cube) {
        id<MTLTexture> view = objc_getAssociatedObject(cube, kFlatViewKey);
        if (view) return view;
        enum { kFaces = 6 };
        view = [root newTextureViewWithPixelFormat:cube.pixelFormat textureType:MTLTextureType2DArray  // a view of the cube would keep it forever
                                            levels:NSMakeRange(level, cube.mipmapLevelCount) slices:NSMakeRange(slice, cube.arrayLength * kFaces)];
        objc_setAssociatedObject(cube, kFlatViewKey, view, OBJC_ASSOCIATION_RETAIN);
        report("cube view from slice %lu: a flat view for kernels", (unsigned long)slice);
        return view;
    }
}
id<MTLTexture> flatHalf(id<MTLTexture> texture) {
    NSUInteger level = 0, slice = 0;
    if (!texture || !isCube(texture)) return texture;
    id<MTLTexture> root = viewedTexture(texture, &level, &slice);
    return slice ? flatView(texture, level, slice, root) : texture;
}
