// Texture views with a swizzle, which the Haswell and Ivy Bridge drivers don't make: they return nil.
#import "IntelDrivers.h"

static const char kTexture[] = "MTLIGAccelTexture";
typedef struct { MTLPixelFormat format; MTLTextureType type; NSRange levels, slices; MTLTextureSwizzleChannels swizzle; } View;
static id<MTLTexture> plainView(id<MTLTexture> texture, View view) {
    return [texture newTextureViewWithPixelFormat:view.format textureType:view.type levels:view.levels slices:view.slices];
}
static void setReportedSwizzle(id<MTLTexture> texture, MTLTextureSwizzleChannels swizzle) {  // what -swizzle returns
    Ivar reported = class_getInstanceVariable(object_getClass(texture), "_swizzle");
    if (reported && !strcmp(ivar_getTypeEncoding(reported), "I"))
        memcpy((char *)(__bridge void *)texture + ivar_getOffset(reported), &swizzle, sizeof swizzle);
}

// Dawn gives every depth and stencil view the swizzle R001, which changes nothing: such a view is made without it. (s36)
static int channelCount(MTLPixelFormat format) {
    switch (format) {
        case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Unorm_sRGB: case MTLPixelFormatR8Snorm: case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint:
        case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Snorm: case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint: case MTLPixelFormatR16Float:
        case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: case MTLPixelFormatR32Float:
        case MTLPixelFormatDepth16Unorm: case MTLPixelFormatDepth32Float: case MTLPixelFormatStencil8: case MTLPixelFormatDepth24Unorm_Stencil8:
        case MTLPixelFormatDepth32Float_Stencil8: case MTLPixelFormatX32_Stencil8: case MTLPixelFormatX24_Stencil8:
            return 1;
        case MTLPixelFormatRG8Unorm: case MTLPixelFormatRG8Unorm_sRGB: case MTLPixelFormatRG8Snorm: case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint:
        case MTLPixelFormatRG16Unorm: case MTLPixelFormatRG16Snorm: case MTLPixelFormatRG16Uint: case MTLPixelFormatRG16Sint: case MTLPixelFormatRG16Float:
        case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRG32Float:
            return 2;
        default:
            return 4;
    }
}
static MTLTextureSwizzle whatIsRead(MTLTextureSwizzle channel, int channels) {  // a channel the format doesn't have reads as 0, alpha as 1
    if (channel < MTLTextureSwizzleRed || channel < MTLTextureSwizzleRed + channels) return channel;
    return channel == MTLTextureSwizzleAlpha ? MTLTextureSwizzleOne : MTLTextureSwizzleZero;
}
static BOOL changesNothing(View view) {
    const MTLTextureSwizzle swizzle[] = {view.swizzle.red, view.swizzle.green, view.swizzle.blue, view.swizzle.alpha};
    int channels = channelCount(view.format);
    for (int i = 0; i < 4; i++)
        if (whatIsRead(swizzle[i], channels) != whatIsRead(MTLTextureSwizzleRed + i, channels)) return NO;
    return YES;
}

// Haswell's sampler swizzles: the last dword of a texture's surface state selects what each channel reads (0 zero, 1 one, 4-7 the texel's
// red to alpha). The driver always writes the identity there, with alpha one where the format has none. (s96)
static id<MTLTexture> viewWithChannelSelects(id<MTLTexture> texture, View wanted) {
    static const char kStart[] = "{MTLIGAccelTextureInfo=\"hwSurfaceState\"{SGfxSurfaceState=";
    static const char kLastDword[] = "\"ShaderChannelSelectA\"b3\"ShaderChannelSelectB\"b3\"ShaderChannelSelectG\"b3\"ShaderChannelSelectR\"b3"
                                     "\"AlphaClearColor\"b1\"BlueClearColor\"b1\"GreenClearColor\"b1\"RedClearColor\"b1}\"hwSurfaceStateTarget\"";
    Ivar info = class_getInstanceVariable(objc_getClass(kTexture), "m_Info");
    const char *layout = info ? ivar_getTypeEncoding(info) : "";
    if (strncmp(layout, kStart, sizeof kStart - 1) || !strstr(layout, kLastDword)) return nil;  // Ivy Bridge's has none
    id<MTLTexture> view = plainView(texture, wanted);
    if (!view) return nil;
    enum { kDword = 7, kShift = 16, kMask = 0xfff, kRGBA = 0x977, kRGB1 = 0x971 };
    uint32_t *dword = (uint32_t *)((char *)(__bridge void *)view + ivar_getOffset(info)) + kDword, identity = *dword >> kShift & kMask, selects = 0;
    if (identity != kRGBA && identity != kRGB1) return nil;
    const MTLTextureSwizzle swizzle[] = {wanted.swizzle.red, wanted.swizzle.green, wanted.swizzle.blue, wanted.swizzle.alpha};
    for (int i = 0; i < 4; i++) {
        uint32_t select = swizzle[i] < MTLTextureSwizzleRed ? swizzle[i] : identity >> 3 * (MTLTextureSwizzleAlpha - swizzle[i]) & 7;
        selects = selects << 3 | select;
    }
    *dword = (*dword & ~(uint32_t)(kMask << kShift)) | selects << kShift;
    setReportedSwizzle(view, wanted.swizzle);
    report("swizzled view: channel selects %03x", selects);
    return view;
}

// Ivy Bridge has nothing like that: the view is a copy of the texture with the swizzled texels, made again after every upload, copy and
// render pass that writes the texture. Only for 2D textures of 8-bit channels that shaders don't write. A command buffer of another queue
// may still see the old copy. (s91, s93)
static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "template <typename T> T pick(vec<T, 4> c, uint channel) { return channel < 2 ? T(channel) : c[channel - 2]; }\n"  // MTLTextureSwizzle
    "#define SWIZZLE(T) kernel void swizzle_##T(texture2d_array<T, access::read> from [[texture(0)]], \\\n"
    "    texture2d_array<T, access::write> to [[texture(1)]], constant uchar4 &s [[buffer(0)]], uint3 at [[thread_position_in_grid]]) { \\\n"
    "    vec<T, 4> c = from.read(at.xy, at.z); \\\n"
    "    to.write(vec<T, 4>(pick(c, s.x), pick(c, s.y), pick(c, s.z), pick(c, s.w)), at.xy, at.z); \\\n"
    "}\n"
    "SWIZZLE(float)\nSWIZZLE(uint)\nSWIZZLE(int)\n";
typedef struct { MTLPixelFormat stored, read, written; const char *type; } CopyFormats;  // written and read without sRGB
static CopyFormats copyFormats(MTLPixelFormat format) {
    const MTLPixelFormat unorm = MTLPixelFormatRGBA8Unorm, srgb = MTLPixelFormatRGBA8Unorm_sRGB;
    switch (format) {
        case MTLPixelFormatR8Unorm: case MTLPixelFormatRG8Unorm: case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatBGRA8Unorm:
            return (CopyFormats){unorm, format, unorm, "float"};
        case MTLPixelFormatR8Unorm_sRGB: return (CopyFormats){srgb, MTLPixelFormatR8Unorm, unorm, "float"};
        case MTLPixelFormatRG8Unorm_sRGB: return (CopyFormats){srgb, MTLPixelFormatRG8Unorm, unorm, "float"};
        case MTLPixelFormatRGBA8Unorm_sRGB: return (CopyFormats){srgb, MTLPixelFormatRGBA8Unorm, unorm, "float"};
        case MTLPixelFormatBGRA8Unorm_sRGB: return (CopyFormats){srgb, MTLPixelFormatBGRA8Unorm, unorm, "float"};
        case MTLPixelFormatR8Uint: case MTLPixelFormatRG8Uint: case MTLPixelFormatRGBA8Uint:
            return (CopyFormats){MTLPixelFormatRGBA8Uint, format, MTLPixelFormatRGBA8Uint, "uint"};
        case MTLPixelFormatR8Sint: case MTLPixelFormatRG8Sint: case MTLPixelFormatRGBA8Sint:
            return (CopyFormats){MTLPixelFormatRGBA8Sint, format, MTLPixelFormatRGBA8Sint, "int"};
        default: return (CopyFormats){MTLPixelFormatInvalid, MTLPixelFormatInvalid, MTLPixelFormatInvalid, NULL};
    }
}
static id<MTLComputePipelineState> swizzler(id<MTLDevice> device, const char *type) {
    return madeOnce([NSString stringWithFormat:@"swizzle %s", type], ^id {
        id<MTLLibrary> library = madeOnce(@"swizzles", ^id { return [device newLibraryWithSource:kSource options:nil error:nil]; });
        return [device newComputePipelineStateWithFunction:[library newFunctionWithName:[NSString stringWithFormat:@"swizzle_%s", type]] error:nil];
    });
}

static const void *kCopiesKey = &kCopiesKey, *kViewKey = &kViewKey, *kRefreshedKey = &kRefreshedKey;
static BOOL anyCopies;  // until then a write costs nothing more
static id<MTLTexture> storage(id<MTLTexture> texture) {
    while (texture.parentTexture) texture = texture.parentTexture;
    return texture;
}
static NSArray<id<MTLTexture>> *copiesOf(id<MTLTexture> root) {
    @synchronized(root) { return [objc_getAssociatedObject(root, kCopiesKey) allObjects]; }
}
static void makeCopiesAgain(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> root) {
    for (id<MTLTexture> copy in copiesOf(root)) {
        View view;
        [objc_getAssociatedObject(copy, kViewKey) getValue:&view size:sizeof view];
        CopyFormats formats = copyFormats(view.format);
        id<MTLComputePipelineState> pipeline = swizzler(commandBuffer.device, formats.type);
        if (!pipeline) continue;
        const uint8_t swizzle[] = {view.swizzle.red, view.swizzle.green, view.swizzle.blue, view.swizzle.alpha};
        id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        [encoder setBytes:swizzle length:sizeof swizzle atIndex:0];
        for (NSUInteger level = 0; level < view.levels.length; level++) {
            [encoder setTexture:[root newTextureViewWithPixelFormat:formats.read textureType:MTLTextureType2DArray
                                                             levels:NSMakeRange(view.levels.location + level, 1) slices:view.slices] atIndex:0];
            [encoder setTexture:[copy newTextureViewWithPixelFormat:formats.written textureType:MTLTextureType2DArray
                                                             levels:NSMakeRange(level, 1) slices:NSMakeRange(0, view.slices.length)] atIndex:1];
            [encoder dispatchThreads:MTLSizeMake(widthAt(copy, level), heightAt(copy, level), view.slices.length) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        }
        [encoder endEncoding];
    }
}
static void makeCopiesAgainNow(id<MTLTexture> root) {
    id<MTLDevice> device = root.device;
    id<MTLCommandQueue> queue = madeOnce(@"swizzle queue", ^id { return [device newCommandQueue]; });
    id<MTLCommandBuffer> commandBuffer = [queue commandBuffer];
    makeCopiesAgain(commandBuffer, root);
    [commandBuffer commit];
    [commandBuffer waitUntilCompleted];
}
static id<MTLTexture> swizzledCopy(id<MTLTexture> texture, View view) {
    CopyFormats formats = copyFormats(view.format);
    BOOL is2D = (texture.textureType == MTLTextureType2D || texture.textureType == MTLTextureType2DArray) &&
                (view.type == MTLTextureType2D || view.type == MTLTextureType2DArray);
    if (!formats.type || !is2D || !view.levels.length || (texture.usage & MTLTextureUsageShaderWrite)) return nil;
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats.stored width:widthAt(texture, view.levels.location)
                                                                                        height:heightAt(texture, view.levels.location) mipmapped:NO];
    descriptor.textureType = view.type;
    descriptor.mipmapLevelCount = view.levels.length;
    descriptor.arrayLength = view.type == MTLTextureType2DArray ? view.slices.length : 1;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
    descriptor.storageMode = MTLStorageModePrivate;
    id<MTLTexture> copy = [texture.device newTextureWithDescriptor:descriptor], root = texture;
    if (!copy) return nil;
    for (; root.parentTexture; root = root.parentTexture) {
        view.levels.location += root.parentRelativeLevel;
        view.slices.location += root.parentRelativeSlice;
    }
    objc_setAssociatedObject(copy, kViewKey, [NSValue valueWithBytes:&view objCType:@encode(View)], OBJC_ASSOCIATION_RETAIN);
    @synchronized(root) {
        NSHashTable *copies = objc_getAssociatedObject(root, kCopiesKey) ?: [NSHashTable weakObjectsHashTable];
        [copies addObject:copy];
        objc_setAssociatedObject(root, kCopiesKey, copies, OBJC_ASSOCIATION_RETAIN);
    }
    anyCopies = YES;
    makeCopiesAgainNow(root);
    setReportedSwizzle(copy, view.swizzle);
    report("swizzled view: a copy of the texture");
    return copy;
}

void textureWrittenByBlit(id<MTLBlitCommandEncoder> blit, id<MTLTexture> texture) {
    if (!anyCopies || !copiesOf(storage(texture)).count) return;
    id<MTLTexture> root = storage(texture);
    NSMutableSet *written = objc_getAssociatedObject(blit, kRefreshedKey);
    if ([written containsObject:root]) return;
    if (!written) objc_setAssociatedObject(blit, kRefreshedKey, written = [NSMutableSet set], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [written addObject:root];
    afterBlit(blit, NO, ^(id<MTLCommandBuffer> commandBuffer) { makeCopiesAgain(commandBuffer, root); });
}
void texturesWrittenByPass(IntelPass *pass) {
    if (!anyCopies) return;
    NSMutableSet *written = [NSMutableSet set];
    for (NSUInteger i = 0; i < kColorAttachments; i++) {
        MTLRenderPassColorAttachmentDescriptor *color = pass->asked.colorAttachments[i];
        if (color.texture) [written addObject:storage(color.texture)];
        if (color.resolveTexture) [written addObject:storage(color.resolveTexture)];
    }
    id<MTLCommandBuffer> commandBuffer = pass->commandBuffer;
    for (id<MTLTexture> root in written)
        if (copiesOf(root).count) afterPass(pass, ^{ makeCopiesAgain(commandBuffer, root); });
}
static void (*originalUpload)(id, SEL, MTLRegion, NSUInteger, const void *, NSUInteger);
static void upload(id self, SEL _cmd, MTLRegion region, NSUInteger level, const void *bytes, NSUInteger bytesPerRow) {
    originalUpload(self, _cmd, region, level, bytes, bytesPerRow);
    if (anyCopies && copiesOf(storage(self)).count) makeCopiesAgainNow(storage(self));
}
static void (*originalSliceUpload)(id, SEL, MTLRegion, NSUInteger, NSUInteger, const void *, NSUInteger, NSUInteger);
static void uploadSlice(id self, SEL _cmd, MTLRegion region, NSUInteger level, NSUInteger slice, const void *bytes, NSUInteger bytesPerRow, NSUInteger bytesPerImage) {
    originalSliceUpload(self, _cmd, region, level, slice, bytes, bytesPerRow, bytesPerImage);
    if (anyCopies && copiesOf(storage(self)).count) makeCopiesAgainNow(storage(self));
}

static id (*originalSwizzledView)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange, MTLTextureSwizzleChannels) NS_RETURNS_RETAINED;
static id swizzledView(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices,
                       MTLTextureSwizzleChannels swizzle) NS_RETURNS_RETAINED;
static id swizzledView(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices, MTLTextureSwizzleChannels swizzle) {
    id made = originalSwizzledView(self, _cmd, format, type, levels, slices, swizzle);
    View view = {format, type, levels, slices, swizzle};
    if (made) return made;
    return changesNothing(view) ? plainView(self, view) : viewWithChannelSelects(self, view) ?: swizzledCopy(self, view);
}

void installIntelSwizzledViews(void) {
    if (originalSwizzledView || !objc_getClass(kTexture) || switchedOff("LEGACY_METAL_SWIZZLED_VIEWS")) return;
    originalSwizzledView = (void *)replaceMethod(kTexture, "newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:", (IMP)swizzledView);
    originalUpload = (void *)replaceMethod(kTexture, "replaceRegion:mipmapLevel:withBytes:bytesPerRow:", (IMP)upload);
    originalSliceUpload = (void *)replaceMethod(kTexture, "replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:", (IMP)uploadSlice);
}
