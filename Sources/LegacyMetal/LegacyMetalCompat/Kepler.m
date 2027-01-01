// Fixes for Apple's Kepler driver (GeForceMTLDriver "12.0 Beta 6-3802" and its -24 / -25 builds), made at the Metal API: methods it
// lacks, features it reports but gets wrong, and results that come out wrong. The compiler's own bugs are GeForceAIRCompat.dylib's
// (NVIDIAAdapter/); items 58 and 62 need both. Methods are found by name and patched code by its bytes; what isn't recognised is left
// alone. The item numbers are the ones in FIXES.md. LEGACY_METAL_KEPLER_<name>=0 turns one off.
//
//  44. MetalFX's temporal scaler, which needs quad-group functions: reported unsupported if the adapter's are switched off
//  53. small stencil uploads not ordered before the blit encoder's next command: ordered
//  54. methods the driver lacks (swizzled views, indirect command buffers): a plain view where that's the same, no ICB
//  55. MSAA resolves into level 1+ never arrived after a pass that draws: through a temporary texture
//  56. views of texture views lost the first view's offset: made from the root texture
//  57. MPSGraph's softmax over an axis but the last came out wrong: over the last axis between transposes
//  58. texture atomics: such textures made linear in a buffer bound at the Kepler adapter's hidden index
//  59. visibility results kept only the last draw's count: a slot per draw, summed when the encoder ends
//  60. new private and managed buffers and counter sample buffers held a freed buffer's contents: zero-filled
//  61. counter resolves read a result buffer nothing made resident (device lost): made resident first
//  62. depth / stencil read through texture2d gave (d, d, d, d): a binding mask at the adapter's hidden index
//  65. buffer / 3D texture copies over several slices with a padded bytesPerImage: a slice at a time
//  67. uploads into a BC texture's last, partial row of blocks wrote nothing: height rounded up to the block
//  69. triangles across the viewport edge drawn as fans, wide points outside it culled: guard bands 256x
//  70. reversed viewport depth ranges mapped as if in order: z scale and translate set to zfar - znear, znear
//  71. 2x and 8x sample positions reported in another order than the hardware's: reported in its order
//  80. depth-only buffer/texture copies with DepthFromDepthStencil moved 32-bit floats: the option dropped
//  82. managed buffers / textures freed before the commit that uploads them crashed it: kept until then
//  88. swizzled texture views were nil (MoltenVK: Godot's L8 / LA8 and font textures): swizzled in the header
//  89. argument encoders said 8-byte alignment, constant buffers bind in 256-byte steps (Godot's glow): 256
// 103. samplers with pixel coordinates read textures with mip levels at normalized ones (Apple's image filters): a view of one level
#import "Descriptors.h"
#import "KeepUntilCompleted.h"
#import <IOKit/IOKitLib.h>
#import <objc/message.h>
#include <ctype.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <os/lock.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/ucontext.h>

enum { kUsageShaderAtomic = 0x20 };  // MTLTextureUsageShaderAtomic, macOS 14's

// Replacements for new / copy / init family methods return an owned (+1) object, and init replacements consume self:
// without these annotations ARC retains and autoreleases what they return, which then lives until a pool drains (never,
// in processes that drain none, such as dawn.node).
#define RETURNS_RETAINED __attribute__((ns_returns_retained))

typedef struct { const char *sel; IMP imp; const char *types; } MethodEntry;

static void addMethods(Class c, const char *what, const MethodEntry *methods, size_t count) {
    if (!c) return;
    for (size_t i = 0; i < count; i++) {
        BOOL added = class_addMethod(c, sel_registerName(methods[i].sel), methods[i].imp, methods[i].types);
        report("%s %s: %s", what, methods[i].sel, added ? "added" : "already present");
    }
}

// The Kepler driver has each encoder class twice, with the same code: _KEPLER_A (GK104 / 106 / 107: most 600 / 700
// cards) and _KEPLER_B (GK110, GK208), and _KEPLER_COMPUTE_A / _B. keplerSwizzle hooks an _A selector and its _B twin
// with the same hook and returns the _A original. A hook calls its original through NVO(orig) (NVOR(orig, receiver) for
// another receiver), which is the _B twin's for a _B encoder.
typedef struct { IMP a, b; } NVTwin;
enum { kNVTwins = 128 };  // 80 used
static NVTwin nvTwins[kNVTwins];
static int nvTwinCount;
static Class nvTwinClasses[8];
static int nvTwinClassCount;
static Class nvLastA;  // the last class found not to be one of them: every hooked call asks
static IMP keplerSwizzle(const char *cls, const char *sel, IMP imp) {
    IMP a = replaceMethod(cls, sel, imp);
    size_t length = strlen(cls);
    char twin[128];
    if (!a || length < 2 || length >= sizeof twin || strcmp(cls + length - 2, "_A")) return a;
    if (nvTwinCount == kNVTwins) {
        report("no room for the _B twin of -[%s %s]: not hooked on GK110 and GK208", cls, sel);
        return a;
    }
    memcpy(twin, cls, length + 1);
    twin[length - 1] = 'B';
    if (!definesMethod(twin, sel)) return a;
    IMP b = replaceMethod(twin, sel, imp);
    if (!b) return a;
    nvTwins[nvTwinCount++] = (NVTwin){a, b};
    Class c = objc_getClass(twin);
    int known = 0;
    for (int i = 0; i < nvTwinClassCount; i++) known |= nvTwinClasses[i] == c;
    if (!known && nvTwinClassCount < 8) nvTwinClasses[nvTwinClassCount++] = c;
    nvLastA = Nil;
    return a;
}
static BOOL nvIsKeplerB(__unsafe_unretained id object) {
    const Class class = object ? object_getClass(object) : Nil;
    if (class == nvLastA) return NO;
    Class c = class;
    for (int depth = 0; c && depth < 3; depth++, c = class_getSuperclass(c))  // the driver's _Statistics etc. subclasses too
        for (int i = 0; i < nvTwinClassCount; i++)
            if (c == nvTwinClasses[i]) return YES;
    nvLastA = class;
    return NO;
}
static IMP nvOriginal(__unsafe_unretained id receiver, IMP a) {
    if (!nvTwinCount || !nvIsKeplerB(receiver)) return a;
    for (int i = 0; i < nvTwinCount; i++)
        if (nvTwins[i].a == a) return nvTwins[i].b;
    return a;
}
static const unsigned char *driverCode(const struct mach_header_64 *driver, const char *bytes, size_t length) {  // where it first is, or NULL
    unsigned long size = 0;
    const unsigned char *text = getsectiondata(driver, "__TEXT", "__text", &size);
    return text ? memmem(text, size, bytes, length) : NULL;
}
#define NVOR(orig, receiver) ((__typeof__(orig))nvOriginal((receiver), (IMP)(orig)))
#define NVO(orig) NVOR(orig, self)

// What this library keeps about a Kepler encoder: viewports and scissors (item 69), hidden bindings (58, 62), visibility results (59).
// Every setter and draw asks for it, and an associated object takes longer to find than the driver needs for a draw: each thread
// remembers its last encoder's. When one goes away all threads forget theirs, since a new encoder can get its address. Every encoder gets one
// of these objects, so it's small, and the tables few need are made when something is first written to them.
enum { kNVClips = 16, kNVConstants = 32 };
typedef struct {
    MTLViewport viewport;
    MTLScissorRect scissor;
    struct { MTLViewport viewports[kNVClips]; MTLScissorRect scissors[kNVClips]; } *several;  // in place of these, for a count above 1
    NSUInteger viewportCount, scissorCount;  // 0: not set by the app
    BOOL clampsDepth;                        // MTLDepthClipModeClamp (item 95)
} NVClipState;
static inline const MTLViewport *nvViewports(const NVClipState *st) { return st->viewportCount > 1 ? st->several->viewports : &st->viewport; }
static inline const MTLScissorRect *nvScissors(const NVClipState *st) { return st->scissorCount > 1 ? st->several->scissors : &st->scissor; }
typedef struct {
    uint64_t at[4];  // two addresses, the size, the offset
    uint32_t more;
} NVConstants;  // a constant buffer as the driver binds it (item 118)
@class KeplerBindingState, KeplerVisibilityState;
static _Atomic uint64_t nvEncodersGone;
NAMED_FOR_DRIVER("KeplerEncoderState")
@interface KeplerEncoderState : NSObject {
  @public
    NVClipState clip;
    KeplerBindingState *bindings;
    const void *pipeline;             // the one set last, not kept (item 103)
    KeplerVisibilityState *visibility;
    BOOL tessellates;                 // the pipeline set last (item 114)
    BOOL waited;                      // for the passes before, since a function of this one writes (item 121)
    BOOL hadBarrier;                  // and no indirect draw since (item 124)
    uint32_t share;                   // of the scratch memory, for the last pipeline that needs some (item 123)
    uint32_t slots, kinds;            // of its vertex function (item 118)
    uint32_t constantsKnown[2];       // which of these the GPU has:
    NVConstants *constants[2];        // kNVConstants by the GPU's slot, without and with tessellation, which is for another stage
}
@end
@implementation KeplerEncoderState
- (void)dealloc {  // when its encoder goes, before the encoder's memory is free
    atomic_fetch_add(&nvEncodersGone, 1);
    free(clip.several);
    free(constants[0]);
    free(constants[1]);
}
@end
static __thread struct { const void *encoder, *state; uint64_t gone; } nvLast;
static __attribute__((noinline)) void nvFindState(__unsafe_unretained id encoder, uint64_t gone) {
    static const void *const kKey = &kKey;
    KeplerEncoderState *state = objc_getAssociatedObject(encoder, kKey);
    if (!state) {
        state = [KeplerEncoderState new];
        objc_setAssociatedObject(encoder, kKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    nvLast.encoder = (__bridge const void *)encoder;
    nvLast.state = (__bridge const void *)state;
    nvLast.gone = gone;
}
typedef __unsafe_unretained KeplerEncoderState *NVEncoderState;
static inline NVEncoderState nvState(__unsafe_unretained id encoder) {
    const uint64_t gone = atomic_load(&nvEncodersGone);
    if (nvLast.encoder != (__bridge const void *)encoder || nvLast.gone != gone) nvFindState(encoder, gone);
    return (__bridge NVEncoderState)nvLast.state;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"  // the reflection API macOS 12 has too (MTLArgument)

typedef id (*ABReflMsgIMP)(id, SEL, id, MTLPipelineOption, id *, NSError **) RETURNS_RETAINED;  // the reflection variants, by message
typedef id (*ABRenderReflIMP)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, MTLAutoreleasedRenderPipelineReflection *, NSError **) RETURNS_RETAINED;
typedef void (*ABRenderOptAsyncIMP)(id, SEL, MTLRenderPipelineDescriptor *, MTLPipelineOption, MTLNewRenderPipelineStateWithReflectionCompletionHandler);
typedef id (*ABComputeFnReflIMP)(id, SEL, id<MTLFunction>, MTLPipelineOption, MTLAutoreleasedComputePipelineReflection *, NSError **) RETURNS_RETAINED;
typedef id (*ABComputeDescReflIMP)(id, SEL, MTLComputePipelineDescriptor *, MTLPipelineOption, MTLAutoreleasedComputePipelineReflection *, NSError **) RETURNS_RETAINED;
typedef void (*ABComputeFnOptAsyncIMP)(id, SEL, id<MTLFunction>, MTLPipelineOption, MTLNewComputePipelineStateWithReflectionCompletionHandler);
typedef void (*ABComputeDescOptAsyncIMP)(id, SEL, MTLComputePipelineDescriptor *, MTLPipelineOption, MTLNewComputePipelineStateWithReflectionCompletionHandler);

static id abRender(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, NSError **error) __attribute__((ns_returns_retained));
static id abRender(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, NSError **error) {
    return ((ABReflMsgIMP)objc_msgSend)(
        self, sel_registerName("newRenderPipelineStateWithDescriptor:options:reflection:error:"), d, MTLPipelineOptionNone, NULL, error);
}
static void abRenderAsync(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, MTLNewRenderPipelineStateCompletionHandler handler) {
    ((void (*)(id, SEL, id, MTLPipelineOption, id))objc_msgSend)(
        self, sel_registerName("newRenderPipelineStateWithDescriptor:options:completionHandler:"), d, MTLPipelineOptionNone,
        ^(id<MTLRenderPipelineState> p, MTLRenderPipelineReflection *r, NSError *e) { handler(p, e); });
}
static id abComputeFn(id self, SEL _cmd, id<MTLFunction> f, NSError **error) __attribute__((ns_returns_retained));
static id abComputeFn(id self, SEL _cmd, id<MTLFunction> f, NSError **error) {
    return ((ABReflMsgIMP)objc_msgSend)(
        self, sel_registerName("newComputePipelineStateWithFunction:options:reflection:error:"), f, MTLPipelineOptionNone, NULL, error);
}
static void abComputeFnAsync(id self, SEL _cmd, id<MTLFunction> f, MTLNewComputePipelineStateCompletionHandler handler) {
    ((void (*)(id, SEL, id, MTLPipelineOption, id))objc_msgSend)(
        self, sel_registerName("newComputePipelineStateWithFunction:options:completionHandler:"), f, MTLPipelineOptionNone,
        ^(id<MTLComputePipelineState> p, MTLComputePipelineReflection *r, NSError *e) { handler(p, e); });
}

typedef void (*ABSetBufferIMP)(id, SEL, id, NSUInteger, NSUInteger);
typedef void (*ABSetOffsetIMP)(id, SEL, NSUInteger, NSUInteger);
typedef void (*ABSetBuffersIMP)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange);
typedef void (*ABSetBytesIMP)(id, SEL, const void *, NSUInteger, NSUInteger);
typedef void (*ABSetPipelineIMP)(id, SEL, id);

#pragma clang diagnostic pop

typedef void (*EndEncodingIMP)(id, SEL);

static const void *kPendingResolveCopies = &kPendingResolveCopies;

typedef id (*RenderEncoderIMP)(id, SEL, MTLRenderPassDescriptor *);

// What of a pass the hooks on making its encoder have to do something about; nearly every pass has none of it. The outermost hook (nvSeenEncoder) looks
// once, and what it saw holds for that call and descriptor only: apps change their descriptors and use them again, and a hook that changes the
// pass hands on a copy, which is looked at again.
enum { kPassHasRows = 1, kPassHasLevelResolve = 2, kPassHasDepthLevels = 4, kPassHasCounts = 8, kPassHasReadDepth = 16 };
typedef const void *NVRaw;  // an object without ARC's retains
static __thread struct { NVRaw pass; uint32_t has; } nvSeen;
static inline NVRaw nvGet(NVRaw object, SEL selector) { return ((NVRaw (*)(NVRaw, SEL))objc_msgSend)(object, selector); }
static inline NSUInteger nvNumber(NVRaw object, SEL selector) { return ((NSUInteger (*)(NVRaw, SEL))objc_msgSend)(object, selector); }
static inline NVRaw nvRootTexture(NVRaw texture) {
    for (NVRaw parent; (parent = nvGet(texture, @selector(parentTexture))); ) texture = parent;
    return texture;
}
static BOOL nvHasLevelsOrLayers(NVRaw texture) {
    const NVRaw root = nvRootTexture(texture);
    const NSUInteger type = nvNumber(root, @selector(textureType));
    return type == MTLTextureTypeCube || type == MTLTextureTypeCubeArray || nvNumber(root, @selector(mipmapLevelCount)) > 1 || nvNumber(root, @selector(arrayLength)) > 1;
}
static BOOL nvIsReadByFunctions(NVRaw texture) {  // or may be, if the app doesn't say
    const NSUInteger usage = nvNumber(texture, @selector(usage));
    return usage == MTLTextureUsageUnknown || usage & MTLTextureUsageShaderRead;
}
static uint32_t nvLookAtPass(NVRaw pass) {
    NVRaw all[kPassAttachments];
    uint32_t has = 0;
    if (!pass) return 0;
    passAttachments(pass, all);
    for (int i = 0; i < kColorAttachments; i++) {
        const NVRaw texture = all[i] ? nvGet(all[i], @selector(texture)) : NULL, resolve = texture ? nvGet(all[i], @selector(resolveTexture)) : NULL;
        if (texture && nvGet(nvRootTexture(texture), @selector(buffer))) has |= kPassHasRows;
        if (resolve && (nvNumber(all[i], @selector(resolveLevel)) || nvGet(resolve, @selector(parentTexture)))) has |= kPassHasLevelResolve;
    }
    const NVRaw depth = all[kPassDepth] ? nvGet(all[kPassDepth], @selector(texture)) : NULL, stencil = all[kPassStencil] ? nvGet(all[kPassStencil], @selector(texture)) : NULL;
    if ((depth && nvHasLevelsOrLayers(depth)) || (stencil && stencil != depth && nvHasLevelsOrLayers(stencil))) has |= kPassHasDepthLevels;
    if ((depth && nvIsReadByFunctions(depth)) || (stencil && stencil != depth && nvIsReadByFunctions(stencil))) has |= kPassHasReadDepth;
    return nvGet(pass, @selector(visibilityResultBuffer)) ? has | kPassHasCounts : has;
}
static inline uint32_t nvPassHas(__unsafe_unretained MTLRenderPassDescriptor *pass) {
    return nvSeen.pass == (__bridge NVRaw)pass ? nvSeen.has : nvLookAtPass((__bridge NVRaw)pass);
}
static RenderEncoderIMP origNVSeenEncoder, origNVSeenParallelEncoder;
static void nvWaitForPasses(NVRaw commandBuffer);  // item 121
typedef NVRaw (*NVRawEncoderIMP)(NVRaw, SEL, NVRaw);  // hands the autoreleased encoder on as it is
static inline NVRaw nvSeenWith(RenderEncoderIMP make, NVRaw self, SEL _cmd, NVRaw pass) {
    nvSeen.has = nvLookAtPass(pass);
    nvSeen.pass = pass;
    if (nvSeen.has & kPassHasReadDepth) nvWaitForPasses(self);
    const NVRaw encoder = ((NVRawEncoderIMP)(void *)make)(self, _cmd, pass);
    nvSeen.pass = NULL;
    return encoder;
}
static NVRaw nvSeenEncoder(NVRaw self, SEL _cmd, NVRaw pass) { return nvSeenWith(origNVSeenEncoder, self, _cmd, pass); }
static NVRaw nvSeenParallelEncoder(NVRaw self, SEL _cmd, NVRaw pass) { return nvSeenWith(origNVSeenParallelEncoder, self, _cmd, pass); }
static void keplerSeenPasses(void) {  // after the hooks that ask, so that it's outside of them; without it each of them looks for itself
    static const char *const kBuffer = "NVMTLCommandBuffer", *const kOne = "renderCommandEncoderWithDescriptor:", *const kParallel = "parallelRenderCommandEncoderWithDescriptor:";
    if (origNVSeenEncoder || !definesMethod(kBuffer, kOne)) return;
    origNVSeenEncoder = (RenderEncoderIMP)replaceMethod(kBuffer, kOne, (IMP)nvSeenEncoder);
    if (definesMethod(kBuffer, kParallel)) origNVSeenParallelEncoder = (RenderEncoderIMP)replaceMethod(kBuffer, kParallel, (IMP)nvSeenParallelEncoder);
}

// Copies each {temporary, destination, level, slice, depth plane, attachment, view of the temporary} of an encoder's pending list to its destination, but for
// the attachments in its third part, which don't resolve (item 55) or store (item 105).
static void copyOutOfTemporaries(NSArray *pending) {
    id<MTLBlitCommandEncoder> blit = [(id<MTLCommandBuffer>)pending[0] blitCommandEncoder];
    for (NSArray *copy in pending[1]) {
        if ([(NSIndexSet *)pending[2] containsIndex:[copy[5] unsignedIntegerValue]]) continue;
        id<MTLTexture> temporary = copy[0], target = copy[1];
        NSUInteger level = [copy[2] unsignedIntegerValue], slice = [copy[3] unsignedIntegerValue], plane = [copy[4] unsignedIntegerValue];
        [blit copyFromTexture:temporary sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(temporary.width, temporary.height, 1) toTexture:target destinationSlice:slice
             destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, plane)];
    }
    [blit endEncoding];
}

// 55. On the Kepler driver an MSAA resolve into mip level 1+ takes one sample instead of their average after a pass that draws
// (clear-only passes and level 0 are right). It resolves into a temporary 2D texture that a blit copies to the level when the encoder
// ends; with a store action that comes later (MTLStoreActionUnknown), only if that one resolves. One layer is enough: this GPU has no
// multisampled arrays. Test: s25, n61 on the GTX 770.
static RenderEncoderIMP origNVRenderEncoder, origNVParallelEncoder;
static EndEncodingIMP origNVRenderEndEncoding, origNVParallelEndEncoding;
typedef void (*NVColorStoreIMP)(id, SEL, MTLStoreAction, NSUInteger);
static NVColorStoreIMP origNVColorStore, origNVParallelColorStore;
static BOOL nvResolveLevels, nvLinearTargets;  // items 55 and 105 on
static BOOL nvResolves(MTLStoreAction action) {
    return action == MTLStoreActionMultisampleResolve || action == MTLStoreActionStoreAndMultisampleResolve;
}
static BOOL nvStores(MTLStoreAction action) {
    return action == MTLStoreActionStore || action == MTLStoreActionStoreAndMultisampleResolve;
}

// 105. Kepler can't draw with a color target in rows (a texture on a buffer) next to one in tiles, or next to depth or stencil: the draw ends in a GPU error,
// and so does all later work of the process. In such passes, targets in rows are drawn as temporary textures: filled before a pass that loads them, and copied
// back when the encoder ends, if they are stored. Test: n99.
static id<MTLTexture> nvLinearTarget(id<MTLTexture> texture) {
    while (texture.parentTexture) texture = texture.parentTexture;
    return texture.buffer ? texture : nil;
}
static NSIndexSet *nvLinearAmongTiled(MTLRenderPassDescriptor *pass) {
    NSMutableIndexSet *linear = nil;
    BOOL tiled = pass.depthAttachment.texture || pass.stencilAttachment.texture;
    for (NSUInteger i = 0; i < 8; i++) {
        id<MTLTexture> texture = pass.colorAttachments[i].texture;
        if (!texture) continue;
        if (!nvLinearTarget(texture)) tiled = YES;
        else [linear ?: (linear = [NSMutableIndexSet indexSet]) addIndex:i];
    }
    return tiled ? linear : nil;
}

// `encode` makes the encoder with the descriptor it's given
static id nvEncoderWithTemporaries(id<MTLCommandBuffer> commandBuffer, MTLRenderPassDescriptor *descriptor, id (^encode)(MTLRenderPassDescriptor *)) {
    MTLRenderPassDescriptor *redirected = nil;
    NSMutableArray *copies = nil;  // {temporary, destination, level, slice, depth plane, attachment, view of the temporary}
    NSMutableIndexSet *dropped = nil;  // attachments without a resolving (item 55) or storing (item 105) store action so far
    NSIndexSet *linear = nvLinearTargets ? nvLinearAmongTiled(descriptor) : nil;
    id<MTLBlitCommandEncoder> fill = nil;
    for (NSUInteger i = linear ? linear.firstIndex : NSNotFound; i != NSNotFound; i = [linear indexGreaterThanIndex:i]) {
        MTLRenderPassColorAttachmentDescriptor *a = descriptor.colorAttachments[i];
        id<MTLTexture> target = nvLinearTarget(a.texture);
        BOOL otherFormat = target.pixelFormat != a.texture.pixelFormat;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat width:target.width height:target.height mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | (otherFormat ? MTLTextureUsagePixelFormatView : 0);
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> temporary = [commandBuffer.device newTextureWithDescriptor:td];
        id<MTLTexture> drawn = otherFormat ? [temporary newTextureViewWithPixelFormat:a.texture.pixelFormat] : temporary;
        if (!drawn) continue;
        if (!redirected) redirected = [descriptor copy], copies = [NSMutableArray array], dropped = [NSMutableIndexSet indexSet];
        redirected.colorAttachments[i].texture = drawn;
        if (a.loadAction == MTLLoadActionLoad) {
            if (!fill) fill = [commandBuffer blitCommandEncoder];
            [fill copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(target.width, target.height, 1)
                        toTexture:temporary destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        if (!nvStores(a.storeAction)) [dropped addIndex:i];
        [copies addObject:@[temporary, target, @0, @0, @0, @(i), drawn]];
        report("target %lu is on a buffer: drawn as a temporary texture", (unsigned long)i);
    }
    [fill endEncoding];
    MTLRenderPassColorAttachmentDescriptorArray *attachments = nvResolveLevels ? descriptor.colorAttachments : nil;
    for (NSUInteger i = 0; attachments && i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *a = attachments[i];
        id<MTLTexture> resolve = a.resolveTexture;
        if (!resolve || (!nvResolves(a.storeAction) && a.storeAction != MTLStoreActionUnknown)) continue;
        NSUInteger level = a.resolveLevel, slice = a.resolveSlice;
        id<MTLTexture> target = viewedTexture(resolve, &level, &slice);
        if (!level) continue;
        BOOL otherFormat = target.pixelFormat != resolve.pixelFormat;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat
            width:MAX(target.width >> level, 1) height:MAX(target.height >> level, 1) mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | (otherFormat ? MTLTextureUsagePixelFormatView : 0);
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> temporary = [commandBuffer.device newTextureWithDescriptor:td];
        id<MTLTexture> resolved = otherFormat ? [temporary newTextureViewWithPixelFormat:resolve.pixelFormat] : temporary;
        if (!resolved) continue;
        if (!redirected) {
            redirected = [descriptor copy];
            copies = [NSMutableArray array];
            dropped = [NSMutableIndexSet indexSet];
        }
        MTLRenderPassColorAttachmentDescriptor *r = redirected.colorAttachments[i];
        r.resolveTexture = resolved;
        r.resolveLevel = r.resolveSlice = r.resolveDepthPlane = 0;
        if (!nvResolves(a.storeAction)) [dropped addIndex:i];
        [copies addObject:@[temporary, target, @(level), @(slice), @(a.resolveDepthPlane), @(i), resolved]];
        report("resolve into level %lu slice %lu through a temporary texture", (unsigned long)level, (unsigned long)slice);
    }
    id encoder = encode(redirected ?: descriptor);
    if (encoder && copies.count) {
        objc_setAssociatedObject(encoder, kPendingResolveCopies, @[commandBuffer, copies, dropped, linear ?: [NSIndexSet indexSet]], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        keepUntilCompleted(commandBuffer, copies);
    }
    return encoder;
}
static id nvRenderEncoder(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained MTLRenderPassDescriptor *descriptor) {
    if (!(nvPassHas(descriptor) & (kPassHasRows | kPassHasLevelResolve))) return origNVRenderEncoder(self, _cmd, descriptor);
    return nvEncoderWithTemporaries(self, descriptor, ^id(MTLRenderPassDescriptor *d) { return origNVRenderEncoder(self, _cmd, d); });
}
static id nvParallelEncoder(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained MTLRenderPassDescriptor *descriptor) {
    if (!(nvPassHas(descriptor) & (kPassHasRows | kPassHasLevelResolve))) return origNVParallelEncoder(self, _cmd, descriptor);
    return nvEncoderWithTemporaries(self, descriptor, ^id(MTLRenderPassDescriptor *d) { return origNVParallelEncoder(self, _cmd, d); });
}
static void nvStoreActionSet(id encoder, MTLStoreAction action, NSUInteger index) {
    NSArray *pending = objc_getAssociatedObject(encoder, kPendingResolveCopies);
    NSMutableIndexSet *dropped = pending[2];
    if ([(NSIndexSet *)pending[3] containsIndex:index] ? nvStores(action) : nvResolves(action)) [dropped removeIndex:index];
    else [dropped addIndex:index];
}
static void nvColorStore(id self, SEL _cmd, MTLStoreAction action, NSUInteger index) {
    NVO(origNVColorStore)(self, _cmd, action, index);
    nvStoreActionSet(self, action, index);
}
static void nvParallelColorStore(id self, SEL _cmd, MTLStoreAction action, NSUInteger index) {
    NVO(origNVParallelColorStore)(self, _cmd, action, index);
    nvStoreActionSet(self, action, index);
}
static void nvCopyResolves(__unsafe_unretained id encoder) {  // after its endEncoding
    NSArray *pending = objc_getAssociatedObject(encoder, kPendingResolveCopies);
    if (!pending) return;
    objc_setAssociatedObject(encoder, kPendingResolveCopies, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    copyOutOfTemporaries(pending);
}
static void nvRenderEndEncoding(id self, SEL _cmd) {
    NVO(origNVRenderEndEncoding)(self, _cmd);
    nvCopyResolves(self);
}
static void nvParallelEndEncoding(id self, SEL _cmd) {
    NVO(origNVParallelEndEncoding)(self, _cmd);
    nvCopyResolves(self);
}
static void keplerTemporaryTargets(void) {
    static const char *const kBuffer = "NVMTLCommandBuffer", *const kEncoder = "NVMTLRenderCommandEncoder_KEPLER_A",
                      *const kParallel = "NVMTLParallelRenderCommandEncoder_KEPLER_A", *const kStore = "setColorStoreAction:atIndex:";
    if (origNVRenderEncoder || !definesMethod(kBuffer, "renderCommandEncoderWithDescriptor:") || !definesMethod(kEncoder, "endEncoding"))
        return;
    nvResolveLevels = !switchedOff("LEGACY_METAL_KEPLER_RESOLVE_LEVEL");  // when both are off, the hooks below only pass through
    nvLinearTargets = !switchedOff("LEGACY_METAL_KEPLER_LINEAR_TARGETS");
    if (definesMethod(kEncoder, kStore)) origNVColorStore = (NVColorStoreIMP)keplerSwizzle(kEncoder, kStore, (IMP)nvColorStore);
    origNVRenderEndEncoding = (EndEncodingIMP)keplerSwizzle(kEncoder, "endEncoding", (IMP)nvRenderEndEncoding);
    origNVRenderEncoder = (RenderEncoderIMP)replaceMethod(kBuffer, "renderCommandEncoderWithDescriptor:", (IMP)nvRenderEncoder);
    if (!definesMethod(kBuffer, "parallelRenderCommandEncoderWithDescriptor:") || !definesMethod(kParallel, "endEncoding") ||
        !definesMethod(kParallel, kStore))
        return;
    origNVParallelColorStore = (NVColorStoreIMP)keplerSwizzle(kParallel, kStore, (IMP)nvParallelColorStore);
    origNVParallelEndEncoding = (EndEncodingIMP)keplerSwizzle(kParallel, "endEncoding", (IMP)nvParallelEndEncoding);
    origNVParallelEncoder = (RenderEncoderIMP)replaceMethod(kBuffer, "parallelRenderCommandEncoderWithDescriptor:", (IMP)nvParallelEncoder);
}

typedef void (^BlitCommand)(id<MTLBlitCommandEncoder>);

typedef id (*NewViewRangeIMP)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange) RETURNS_RETAINED;

typedef void (*BufferToTextureIMP)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin);
typedef void (*BufferToTextureOptionsIMP)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin,
                                          MTLBlitOption);

typedef void (*TextureToBufferIMP)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, NSUInteger);
typedef void (*TextureToBufferOptionsIMP)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, NSUInteger,
                                          MTLBlitOption);

// 53. On the Kepler driver a small upload into a stencil texture, or into either part of a combined depth and stencil
// texture, isn't ordered before the blit encoder's next command, so a copy out right after can read the old contents
// (sizes 4x3 to 128x128 failed in 10-83% of runs on a GTX 770). Any command in between orders it: a 4-byte fillBuffer
// into a scratch buffer follows every such upload. Tests: s62, n68 on the GTX 770.
static BufferToTextureIMP origNVBufferToTexture;
static BufferToTextureOptionsIMP origNVBufferToTextureOptions;
static const void *kNVOrderScratch = &kNVOrderScratch;
static BOOL nvStencilOrderOn;
static void nvOrderStencilUpload(id encoder, id<MTLTexture> t, MTLBlitOption options) {
    MTLPixelFormat f = t.pixelFormat;
    BOOL onePart = (options & (MTLBlitOptionDepthFromDepthStencil | MTLBlitOptionStencilFromDepthStencil)) &&
                   (f == MTLPixelFormatDepth32Float_Stencil8 || f == MTLPixelFormatDepth24Unorm_Stencil8 ||
                    f == MTLPixelFormatX32_Stencil8 || f == MTLPixelFormatX24_Stencil8);
    if (!nvStencilOrderOn || (f != MTLPixelFormatStencil8 && !onePart)) return;
    id<MTLDevice> device = t.device;
    id<MTLBuffer> scratch = objc_getAssociatedObject(device, kNVOrderScratch);
    if (!scratch) {
        scratch = [device newBufferWithLength:4 options:MTLResourceStorageModePrivate];
        if (!scratch) return;
        objc_setAssociatedObject(device, kNVOrderScratch, scratch, OBJC_ASSOCIATION_RETAIN);
    }
    [(id<MTLBlitCommandEncoder>)encoder fillBuffer:scratch range:NSMakeRange(0, 4) value:0];
    report("depth or stencil upload ordered (format %lu)", (unsigned long)f);
}
// 94. For a stencil upload of odd height the Kepler driver reads one row more than it was given. Where the buffer ends with
// its mapped memory that read faults: the upload itself reports success, and the kernel refuses the next command buffer
// ("Invalid Resource"). The last row then goes through a scratch buffer with room for another one. Test: n69.
static BOOL nvLastStencilRowOn;
static BOOL nvReadsPastEnd(id<MTLBuffer> buffer, NSUInteger offset, NSUInteger row, MTLSize size, id<MTLTexture> t, MTLBlitOption options) {
    BOOL stencil = t.pixelFormat == MTLPixelFormatStencil8 || (options & MTLBlitOptionStencilFromDepthStencil);
    return nvLastStencilRowOn && stencil && size.height % 2 && size.depth == 1 && offset + row * (size.height + 1) > buffer.length;
}
static void *nvUnretainedCommandBuffer(id encoder);
static id<MTLBuffer> nvLastRowWithRoom(id encoder, id<MTLBuffer> buffer, NSUInteger offset, NSUInteger row, NSUInteger width) {
    const NSUInteger skipped = offset % 4, bytes = (skipped + width + 3) & ~3ul;  // buffer copies take multiples of 4 bytes
    id<MTLBuffer> scratch = [buffer.device newBufferWithLength:4 + 2 * MAX(row, bytes) options:MTLResourceStorageModePrivate];
    if (!scratch) return nil;
    [(id<MTLBlitCommandEncoder>)encoder copyFromBuffer:buffer sourceOffset:offset - skipped toBuffer:scratch destinationOffset:0 size:bytes];
    void *commandBuffer = nvUnretainedCommandBuffer(encoder);
    if (commandBuffer) keepUntilCompleted((__bridge id<MTLCommandBuffer>)commandBuffer, scratch);
    report("odd stencil upload at a buffer's end: last row through a scratch buffer");
    return scratch;
}
static void nvBufferToTexture(id self, SEL _cmd, id buffer, NSUInteger offset, NSUInteger row, NSUInteger image, MTLSize size, id t,
                              NSUInteger slice, NSUInteger level, MTLOrigin origin) {
    if (nvReadsPastEnd(buffer, offset, row, size, t, MTLBlitOptionNone)) {
        const NSUInteger rows = size.height - 1, last = offset + row * rows;
        id<MTLBuffer> scratch = nvLastRowWithRoom(self, buffer, last, row, size.width);
        if (scratch) {
            if (rows) nvBufferToTexture(self, _cmd, buffer, offset, row, image, MTLSizeMake(size.width, rows, 1), t, slice, level, origin);
            buffer = scratch, offset = last % 4, size.height = 1, origin.y += rows;
        }
    }
    NVO(origNVBufferToTexture)(self, _cmd, buffer, offset, row, image, size, t, slice, level, origin);
    nvOrderStencilUpload(self, t, MTLBlitOptionNone);
}
static void nvBufferToTextureOptions(id self, SEL _cmd, id buffer, NSUInteger offset, NSUInteger row, NSUInteger image, MTLSize size, id t,
                                     NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLBlitOption options) {
    if (nvReadsPastEnd(buffer, offset, row, size, t, options)) {
        const NSUInteger rows = size.height - 1, last = offset + row * rows;
        id<MTLBuffer> scratch = nvLastRowWithRoom(self, buffer, last, row, size.width);
        if (scratch) {
            if (rows) nvBufferToTextureOptions(self, _cmd, buffer, offset, row, image, MTLSizeMake(size.width, rows, 1), t, slice, level, origin, options);
            buffer = scratch, offset = last % 4, size.height = 1, origin.y += rows;
        }
    }
    NVO(origNVBufferToTextureOptions)(self, _cmd, buffer, offset, row, image, size, t, slice, level, origin, options);
    nvOrderStencilUpload(self, t, options);
}
static void nvStencilUploads(void) {
    static const char *const kEncoder = "NVMTLBlitCommandEncoder_KEPLER_A", *const kBufferToTexture =
        "copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:";
    char withOptions[256];
    if (origNVBufferToTexture || !definesMethod(kEncoder, kBufferToTexture)) return;
    nvStencilOrderOn = !switchedOff("LEGACY_METAL_KEPLER_STENCIL_ORDER");
    nvLastStencilRowOn = !switchedOff("LEGACY_METAL_KEPLER_LAST_STENCIL_ROW");
    if (!nvStencilOrderOn && !nvLastStencilRowOn) return;
    origNVBufferToTexture = (BufferToTextureIMP)keplerSwizzle(kEncoder, kBufferToTexture, (IMP)nvBufferToTexture);
    snprintf(withOptions, sizeof withOptions, "%soptions:", kBufferToTexture);
    if (definesMethod(kEncoder, withOptions))
        origNVBufferToTextureOptions = (BufferToTextureOptionsIMP)keplerSwizzle(kEncoder, withOptions, (IMP)nvBufferToTextureOptions);
}
// 65. On the Kepler driver a buffer / 3D texture copy over several slices with bytesPerImage above bytesPerRow x height
// put slice n in the padding (at n x bytesPerRow x height): done a slice at a time. Test: n15 on the GTX 770.
// 67. An upload into a BC texture that ends at the level's bottom edge with a height short of a whole block wrote
// nothing: the height is rounded up to the block (the level's memory holds whole blocks). Test: n17 on the GTX 770.
static BOOL nvVolumeOn, nvBlockEdgeOn;

// 80. Kepler copies between a buffer and a Depth16Unorm texture wrong with MTLBlitOptionDepthFromDepthStencil (as
// 32-bit floats), which Safari's WebGPU passes for every depth copy; it only matters for combined formats, so it's
// dropped for Depth16Unorm and Depth32Float. Test: n48.
static BOOL nvDepthCopyOn;
static MTLBlitOption nvDepthOnlyOption(id<MTLTexture> t, MTLBlitOption options) {
    if (!nvDepthCopyOn || !(options & MTLBlitOptionDepthFromDepthStencil)) return options;
    MTLPixelFormat f = t.pixelFormat;
    return f == MTLPixelFormatDepth16Unorm || f == MTLPixelFormatDepth32Float ? options & ~MTLBlitOptionDepthFromDepthStencil : options;
}
static BufferToTextureIMP origNVVolumeB2T;
static BufferToTextureOptionsIMP origNVVolumeB2TOptions;
static TextureToBufferIMP origNVVolumeT2B;
static TextureToBufferOptionsIMP origNVVolumeT2BOptions;
static BOOL nvVolumeSplit(id<MTLTexture> t, MTLSize size, NSUInteger row, NSUInteger image) {
    return nvVolumeOn && t.textureType == MTLTextureType3D && size.depth > 1 && image != row * size.height;
}
static MTLSize nvBlockEdge(id<MTLTexture> t, NSUInteger level, MTLOrigin origin, MTLSize size) {  // item 67
    if (!nvBlockEdgeOn || !(size.height & 3)) return size;
    MTLPixelFormat f = t.pixelFormat;
    BOOL bc = (f >= MTLPixelFormatBC1_RGBA && f <= MTLPixelFormatBC3_RGBA_sRGB) || (f >= MTLPixelFormatBC4_RUnorm && f <= MTLPixelFormatBC5_RGSnorm) ||
              (f >= MTLPixelFormatBC6H_RGBFloat && f <= MTLPixelFormatBC7_RGBAUnorm_sRGB);
    NSUInteger height = MAX(t.height >> level, (NSUInteger)1);
    if (bc && origin.y + size.height == height) size.height = (size.height + 3) & ~(NSUInteger)3;
    return size;
}
static void nvVolumeB2T(id self, SEL _cmd, id buffer, NSUInteger offset, NSUInteger row, NSUInteger image, MTLSize size, id t,
                        NSUInteger slice, NSUInteger level, MTLOrigin origin) {
    size = nvBlockEdge(t, level, origin, size);
    if (!nvVolumeSplit(t, size, row, image)) return NVO(origNVVolumeB2T)(self, _cmd, buffer, offset, row, image, size, t, slice, level, origin);
    for (NSUInteger z = 0; z < size.depth; z++)
        NVO(origNVVolumeB2T)(self, _cmd, buffer, offset + z * image, row, image, MTLSizeMake(size.width, size.height, 1), t, slice, level,
                        MTLOriginMake(origin.x, origin.y, origin.z + z));
}
static void nvVolumeB2TOptions(id self, SEL _cmd, id buffer, NSUInteger offset, NSUInteger row, NSUInteger image, MTLSize size, id t,
                               NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLBlitOption options) {
    options = nvDepthOnlyOption(t, options);  // item 80
    size = nvBlockEdge(t, level, origin, size);
    if (!nvVolumeSplit(t, size, row, image))
        return NVO(origNVVolumeB2TOptions)(self, _cmd, buffer, offset, row, image, size, t, slice, level, origin, options);
    for (NSUInteger z = 0; z < size.depth; z++)
        NVO(origNVVolumeB2TOptions)(self, _cmd, buffer, offset + z * image, row, image, MTLSizeMake(size.width, size.height, 1), t, slice, level,
                               MTLOriginMake(origin.x, origin.y, origin.z + z), options);
}
static void nvVolumeT2B(id self, SEL _cmd, id t, NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLSize size, id buffer,
                        NSUInteger offset, NSUInteger row, NSUInteger image) {
    if (!nvVolumeSplit(t, size, row, image)) return NVO(origNVVolumeT2B)(self, _cmd, t, slice, level, origin, size, buffer, offset, row, image);
    for (NSUInteger z = 0; z < size.depth; z++)
        NVO(origNVVolumeT2B)(self, _cmd, t, slice, level, MTLOriginMake(origin.x, origin.y, origin.z + z), MTLSizeMake(size.width, size.height, 1),
                        buffer, offset + z * image, row, image);
}
// The command buffer of the stencil copy being encoded on this thread, if it retains nothing: the driver copies stencil out of a combined
// texture through a view that it lets go of after encoding, and the copy read zeros once something else had its place. nvNewView, which
// makes the view, keeps it. Test: a38.
static __thread void *nvStencilCopy;
static void *nvUnretainedCommandBuffer(id encoder) {
    if (![encoder respondsToSelector:@selector(commandBuffer)]) return NULL;
    id<MTLCommandBuffer> commandBuffer = ((id (*)(id, SEL))objc_msgSend)(encoder, @selector(commandBuffer));
    return commandBuffer.retainedReferences ? NULL : (__bridge void *)commandBuffer;
}
static void nvVolumeT2BOptions(id self, SEL _cmd, id t, NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLSize size, id buffer,
                               NSUInteger offset, NSUInteger row, NSUInteger image, MTLBlitOption options) {
    options = nvDepthOnlyOption(t, options);  // item 80
    if (options & MTLBlitOptionStencilFromDepthStencil) {  // never a 3D texture
        nvStencilCopy = nvUnretainedCommandBuffer(self);
        NVO(origNVVolumeT2BOptions)(self, _cmd, t, slice, level, origin, size, buffer, offset, row, image, options);
        nvStencilCopy = NULL;
        return;
    }
    if (!nvVolumeSplit(t, size, row, image))
        return NVO(origNVVolumeT2BOptions)(self, _cmd, t, slice, level, origin, size, buffer, offset, row, image, options);
    for (NSUInteger z = 0; z < size.depth; z++)
        NVO(origNVVolumeT2BOptions)(self, _cmd, t, slice, level, MTLOriginMake(origin.x, origin.y, origin.z + z),
                               MTLSizeMake(size.width, size.height, 1), buffer, offset + z * image, row, image, options);
}
static void nvVolumeCopies(void) {  // items 65, 67 and 80; after item 53, whose buffer-to-texture hook it calls
    static const char *const kEncoder = "NVMTLBlitCommandEncoder_KEPLER_A", *const kBufferToTexture =
        "copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:",
                             *const kTextureToBuffer =
        "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:";
    char withOptions[256];
    nvVolumeOn = !switchedOff("LEGACY_METAL_KEPLER_VOLUME_COPY");
    nvBlockEdgeOn = !switchedOff("LEGACY_METAL_KEPLER_BLOCK_EDGE");
    nvDepthCopyOn = !switchedOff("LEGACY_METAL_KEPLER_DEPTH_COPY");
    if (origNVVolumeB2T || (!nvVolumeOn && !nvBlockEdgeOn && !nvDepthCopyOn) || !definesMethod(kEncoder, kBufferToTexture)) return;
    origNVVolumeB2T = (BufferToTextureIMP)keplerSwizzle(kEncoder, kBufferToTexture, (IMP)nvVolumeB2T);
    snprintf(withOptions, sizeof withOptions, "%soptions:", kBufferToTexture);
    if (definesMethod(kEncoder, withOptions))
        origNVVolumeB2TOptions = (BufferToTextureOptionsIMP)keplerSwizzle(kEncoder, withOptions, (IMP)nvVolumeB2TOptions);
    if (definesMethod(kEncoder, kTextureToBuffer))
        origNVVolumeT2B = (TextureToBufferIMP)keplerSwizzle(kEncoder, kTextureToBuffer, (IMP)nvVolumeT2B);
    snprintf(withOptions, sizeof withOptions, "%soptions:", kTextureToBuffer);
    if (definesMethod(kEncoder, withOptions))
        origNVVolumeT2BOptions = (TextureToBufferOptionsIMP)keplerSwizzle(kEncoder, withOptions, (IMP)nvVolumeT2BOptions);
}

static int channelCount(MTLPixelFormat f) {  // 1, 2, or 0 (other / not known)
    switch (f) {
        case MTLPixelFormatA8Unorm: return 0;
        case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Unorm_sRGB: case MTLPixelFormatR8Snorm: case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint:
        case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Snorm: case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint: case MTLPixelFormatR16Float:
        case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: case MTLPixelFormatR32Float:
            return 1;
        case MTLPixelFormatRG8Unorm: case MTLPixelFormatRG8Unorm_sRGB: case MTLPixelFormatRG8Snorm: case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint:
        case MTLPixelFormatRG16Unorm: case MTLPixelFormatRG16Snorm: case MTLPixelFormatRG16Uint: case MTLPixelFormatRG16Sint: case MTLPixelFormatRG16Float:
        case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRG32Float:
            return 2;
        default:
            return 0;
    }
}
static BOOL depthOrStencil(MTLPixelFormat f) {
    switch (f) {
        case MTLPixelFormatDepth16Unorm: case MTLPixelFormatDepth32Float: case MTLPixelFormatStencil8: case MTLPixelFormatDepth24Unorm_Stencil8:
        case MTLPixelFormatDepth32Float_Stencil8: case MTLPixelFormatX32_Stencil8: case MTLPixelFormatX24_Stencil8:
            return YES;
        default:
            return NO;
    }
}
static BOOL swizzleIs(MTLTextureSwizzleChannels s, MTLTextureSwizzle r, MTLTextureSwizzle g, MTLTextureSwizzle b, MTLTextureSwizzle a) {
    return s.red == r && s.green == g && s.blue == b && s.alpha == a;
}
static BOOL swizzleChangesNothing(MTLPixelFormat format, MTLTextureSwizzleChannels swizzle) {  // item 54
    int channels = channelCount(format);
    BOOL r001 = swizzleIs(swizzle, MTLTextureSwizzleRed, MTLTextureSwizzleZero, MTLTextureSwizzleZero, MTLTextureSwizzleOne);
    return swizzleIs(swizzle, MTLTextureSwizzleRed, MTLTextureSwizzleGreen, MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha) ||
           (r001 && (channels == 1 || depthOrStencil(format))) ||
           (channels == 2 && swizzleIs(swizzle, MTLTextureSwizzleRed, MTLTextureSwizzleGreen, MTLTextureSwizzleZero, MTLTextureSwizzleOne));
}

// 54. Methods the Kepler driver lacks, which threw "unrecognized selector":
//   - -[NVMTLTexture newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:] (Dawn's depth/stencil views on a
//     Kepler-only Mac): a view without a swizzle if the swizzle changes nothing, else nil (see item 88);
//   - -[NVMTLDevice newIndirectCommandBufferWithDescriptor:maxCount:options:]:
//     nil (Kepler has no indirect command buffers).
// Tests: s36, s42 and s54 on the GTX 770.
//
// 88. Kepler: swizzled texture views. MoltenVK 1.4 makes every VkImageView with a component swizzle through that method
// and never checks for nil: Godot's L8 / LA8 textures (its font glyphs among them) are R8 / RG8 with RRR1 / RRRG, and
// item 54's nil read as zero, so Godot drew no text. The hardware swizzles in the texture header: word 0's X/Y/Z/W
// sources at bits 18/21/24/27 (0 zero, 2-5 R/G/B/A, 6 / 7 one as integer / float). GeForceMTLDriver keeps a texture's
// header in its driver object (MTLIOAccelResource _res.vendor[0], +0x130), written from a per-format table by a C++
// virtual method when the texture is made and sent to the GPU after that method returns; editing it any later changes
// nothing. So that method's vtable slot is wrapped: while a thread makes a swizzled view (as a plain view), the new
// object's header word 0 gets the swizzled sources right after the driver wrote it. Nothing shared changes, so other
// threads' textures of the same format stay plain (an earlier version swapped the format's table entry for that moment,
// which they read too: n54). The method is found from its table read (mov 0x194(%rbx), %edi; ...; lea (%rdi,%rdi,2),
// %rax; lea table(%rip), %rcx; mov 0x10(%rcx,%rax,8), %rdx), which must be the only one, as must the vtable slot that
// points at it; anything else, depth / stencil, or a view whose header wasn't edited stays nil as before.
// LEGACY_METAL_KEPLER_SWIZZLE_VIEWS=0: nil, as item 54. Tests: s91, n54.
typedef void (*NVHeaderWriteIMP)(void *, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t);
static NVHeaderWriteIMP origNVHeaderWrite;  // item 88
static ptrdiff_t nvResourceOffset = -1;  // MTLIOAccelResource _res, whose first word is the driver's object
static __thread struct { uint32_t header, word; BOOL pending; } nvPendingSwizzle;  // this thread's swizzled view being made
static __thread struct { uint32_t header[8]; BOOL pending; } nvPendingFlat;        // and item 103's
static __thread uint32_t nvPendingRowBytes;                                         // and item 104's

// 106. Shader writes to A8Unorm textures did nothing: the driver gives the format no image store code (0x80004000), but the hardware has one (0x3b, next to
// R8's 0x37), which stores the alpha. The record that holds it is made right after the header, by the eleventh method of an object that the driver's device
// has at 0x5f8; that method is wrapped when the first header is written. LEGACY_METAL_KEPLER_ALPHA_WRITES=0 leaves the driver's. Test: n100.
typedef uintptr_t (*NVImageRecordIMP)(void *, const void *, uint32_t *, uintptr_t, uintptr_t, uintptr_t);
static NVImageRecordIMP origNVImageRecord;
static BOOL nvAlphaWrites;  // the driver's code is the one we know
static uintptr_t nvImageRecord(void *maker, const void *object, uint32_t *record, uintptr_t d, uintptr_t e, uintptr_t f) {
    const uintptr_t result = origNVImageRecord(maker, object, record, d, e, f);
    if (record[1] == 0x80004000 && ((const uint32_t *)object)[0x300 / 4] == MTLPixelFormatA8Unorm) record[1] = 0x423b;
    return result;
}
static void wrapImageRecord(const void *object) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *device = *(const char *const *)((const char *)object + 0x2c8);
        void **slot = **(void ****)(device + 0x5f8) + 10;
        origNVImageRecord = (NVImageRecordIMP)*slot;
        const BOOL wrapped = writePointer(slot, (void *)nvImageRecord);
        report("Kepler image records: %s", wrapped ? "wrapped" : "not wrapped");
    });
}
static void findImageRecords(const unsigned char *text, unsigned long size) {
    static const unsigned char kMaker[14] = {0x48, 0x8b, 0x87, 0xc8, 0x02, 0x00, 0x00, 0x4c, 0x8b, 0xb8, 0xf8, 0x05, 0x00, 0x00};  // its first use, and the call:
    static const unsigned char kCall[19] = {0x48, 0x8d, 0x93, 0x78, 0x02, 0x00, 0x00, 0x49, 0x8b, 0x07, 0x4c, 0x89, 0xff, 0x48, 0x89, 0xde, 0xff, 0x50, 0x50};
    const unsigned char *maker = memmem(text, size, kMaker, sizeof kMaker);
    nvAlphaWrites = maker && !switchedOff("LEGACY_METAL_KEPLER_ALPHA_WRITES") && memmem(maker, MIN((unsigned long)(text + size - maker), 0x200), kCall, sizeof kCall);
}

static void nvHeaderWrite(void *object, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d, uintptr_t e) {
    if (nvPendingRowBytes && ((const uint8_t *)object)[0x371] & 1) {  // stored in rows
        uint32_t *words = object;
        words[0x24 / 4] = words[0x36c / 4] = nvPendingRowBytes;
        *(uint64_t *)((uint8_t *)object + 0x198) = (uint64_t)nvPendingRowBytes * words[0x2c / 4];  // its size: by the height
        nvPendingRowBytes = 0;
    }
    origNVHeaderWrite(object, a, b, c, d, e);  // the method takes only the object; the rest passes through untouched
    if (nvAlphaWrites) wrapImageRecord(object);
    uint32_t *word0 = (uint32_t *)((uint8_t *)object + 0x130);
    if (nvPendingSwizzle.pending && *word0 == nvPendingSwizzle.header) {
        *word0 = nvPendingSwizzle.word;
        nvPendingSwizzle.pending = NO;
    }
    if (nvPendingFlat.pending) {
        memcpy(word0, nvPendingFlat.header, sizeof nvPendingFlat.header);
        nvPendingFlat.pending = NO;
    }
}
static void keplerHeaderWriter(Dl_info *driver) {
    static const unsigned char kLoadIndex[6] = {0x8b, 0xbb, 0x94, 0x01, 0x00, 0x00};  // mov 0x194(%rbx), %edi
    static const unsigned char kHead[7] = {0x48, 0x8d, 0x04, 0x7f, 0x48, 0x8d, 0x0d}, kTail[5] = {0x48, 0x8b, 0x54, 0xc1, 0x10};
    static const unsigned char kPrologue[4] = {0x55, 0x48, 0x89, 0xe5};  // push %rbp; mov %rsp, %rbp
    Ivar res = class_getInstanceVariable(objc_getClass("MTLIOAccelResource"), "_res");
    const char *resType = res ? ivar_getTypeEncoding(res) : NULL;
    static const char kResType[] = "{_MTLIOAccelResource=\"vendor\"";  // the driver's object is the vendor area's first word
    if (!resType || strncmp(resType, kResType, sizeof kResType - 1)) return;
    const struct mach_header_64 *header = (const struct mach_header_64 *)driver->dli_fbase;
    unsigned long textSize = 0, constSize = 0, dataSize = 0;
    const unsigned char *text = getsectiondata(header, "__TEXT", "__text", &textSize);
    const unsigned char *consts = getsectiondata(header, "__TEXT", "__const", &constSize);
    uintptr_t *data = (uintptr_t *)getsectiondata(header, "__DATA_CONST", "__const", &dataSize);  // the vtables
    const unsigned char *method = NULL;
    for (unsigned long i = 0x100; text && consts && data && i + 16 <= textSize; i++) {
        if (memcmp(text + i, kHead, 7) || memcmp(text + i + 11, kTail, 5)) continue;
        int32_t displacement;
        memcpy(&displacement, text + i + 7, 4);
        const unsigned char *table = text + i + 11 + displacement;
        BOOL loadsIndex = NO;
        for (unsigned long k = i - 0x80; !loadsIndex && k < i; k++) loadsIndex = !memcmp(text + k, kLoadIndex, 6);
        if (method || !loadsIndex || table < consts || table >= consts + constSize) return;  // a second site, or not the one we know
        for (unsigned long k = i - 4; !method && k > i - 0x100; k--)
            if (!memcmp(text + k, kPrologue, 4)) method = text + k;  // the nearest function start before it
        if (!method) return;
    }
    uintptr_t *slot = NULL;
    for (unsigned long k = 0; method && k < dataSize / sizeof *data; k++)
        if (data[k] == (uintptr_t)method) {
            if (slot) return;  // two slots: not the layout we know
            slot = data + k;
        }
    if (!slot) return;  // no slot (or a false function start): leave it
    origNVHeaderWrite = (NVHeaderWriteIMP)*slot;
    if (!writePointer((void **)slot, (void *)nvHeaderWrite)) {
        origNVHeaderWrite = NULL;
        return;
    }
    nvResourceOffset = ivar_getOffset(res);
    findImageRecords(text, textSize);
}
static const uint8_t *nvDriverObject(id texture) {
    return nvResourceOffset < 0 || !texture ? NULL : *(const uint8_t *const *)((const char *)(__bridge const void *)texture + nvResourceOffset);
}
static BOOL integerFormat(MTLPixelFormat f) {
    switch (f) {
        case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint: case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint: case MTLPixelFormatRG8Uint:
        case MTLPixelFormatRG8Sint: case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: case MTLPixelFormatRG16Uint: case MTLPixelFormatRG16Sint:
        case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA8Sint: case MTLPixelFormatRGB10A2Uint: case MTLPixelFormatRG32Uint:
        case MTLPixelFormatRG32Sint: case MTLPixelFormatRGBA16Uint: case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint:
            return YES;
        default:
            return NO;
    }
}
// A header word 0 whose sources are the format's own (in word0) put through a Metal swizzle
static uint32_t swizzledHeaderWord(uint32_t word0, MTLTextureSwizzleChannels swizzle, BOOL integer) {
    const uint32_t own[4] = {(word0 >> 18) & 7, (word0 >> 21) & 7, (word0 >> 24) & 7, (word0 >> 27) & 7};
    const MTLTextureSwizzle channel[4] = {swizzle.red, swizzle.green, swizzle.blue, swizzle.alpha};
    uint32_t word = word0 & ~(0xfffu << 18);
    for (int c = 0; c < 4; c++) {
        uint32_t source = channel[c] == MTLTextureSwizzleZero ? 0 : channel[c] == MTLTextureSwizzleOne ? (integer ? 6 : 7)
                        : channel[c] <= MTLTextureSwizzleAlpha ? own[channel[c] - MTLTextureSwizzleRed] : 0;
        word |= source << (18 + 3 * c);
    }
    return word;
}
static id nvSwizzledView(id self, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices, MTLTextureSwizzleChannels swizzle) RETURNS_RETAINED;
static id nvSwizzledView(id self, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices, MTLTextureSwizzleChannels swizzle) {
    SEL plain = @selector(newTextureViewWithPixelFormat:textureType:levels:slices:);
    id probe = ((NewViewRangeIMP)objc_msgSend)(self, plain, format, type, levels, slices);  // the header this format gets
    const uint8_t *object = nvDriverObject(probe);
    if (!object) return nil;
    uint32_t header = *(const uint32_t *)(object + 0x130), word = swizzledHeaderWord(header, swizzle, integerFormat(format));
    nvPendingSwizzle.header = header;
    nvPendingSwizzle.word = word;
    nvPendingSwizzle.pending = YES;
    id view = ((NewViewRangeIMP)objc_msgSend)(self, plain, format, type, levels, slices);  // nvHeaderWrite edits its header
    BOOL edited = !nvPendingSwizzle.pending;
    nvPendingSwizzle.pending = NO;
    const uint8_t *made = nvDriverObject(view);
    if (!edited || !made || *(const uint32_t *)(made + 0x130) != word) {
        report("swizzled texture view on Kepler: the header wasn't edited: nil");
        return nil;
    }
    Ivar stored = class_getInstanceVariable(objc_getClass("MTLIOAccelTexture"), "_swizzle");  // what -swizzle reports
    if (stored && !strcmp(ivar_getTypeEncoding(stored), "I")) memcpy((char *)(__bridge void *)view + ivar_getOffset(stored), &swizzle, 4);
    report("swizzled texture view on Kepler (format %lu, swizzle %d%d%d%d): header word 0 %08x -> %08x", (unsigned long)format,
                swizzle.red, swizzle.green, swizzle.blue, swizzle.alpha, header, word);
    return view;
}
static id nvSwizzleView(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices, MTLTextureSwizzleChannels swizzle) RETURNS_RETAINED;
static id nvSwizzleView(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices, MTLTextureSwizzleChannels swizzle) {
    if (!swizzleChangesNothing(format, swizzle)) {
        if (origNVHeaderWrite && !depthOrStencil(format) && !switchedOff("LEGACY_METAL_KEPLER_SWIZZLE_VIEWS"))
            return nvSwizzledView(self, format, type, levels, slices, swizzle);  // item 88
        report("swizzled texture view on Kepler: swizzle not supported, nil");
        return nil;
    }
    return ((NewViewRangeIMP)objc_msgSend)(
        self, @selector(newTextureViewWithPixelFormat:textureType:levels:slices:), format, type, levels, slices);
}
static id nvNoIndirectCommandBuffer(id self, SEL _cmd, id descriptor, NSUInteger count, MTLResourceOptions options) RETURNS_RETAINED;
static id nvNoIndirectCommandBuffer(id self, SEL _cmd, id descriptor, NSUInteger count, MTLResourceOptions options) {
    report("indirect command buffer on Kepler: not supported, nil");
    return nil;
}
static void keplerMissingMethods(void) {
    static BOOL done;
    Class texture = objc_getClass("NVMTLTexture"), device = objc_getClass("NVMTLDevice");
    if (done || switchedOff("LEGACY_METAL_KEPLER_METHODS") || !texture || !device ||
        !class_respondsToSelector(texture, @selector(newTextureViewWithPixelFormat:textureType:levels:slices:)))
        return;
    done = YES;
    struct objc_method_description view = protocol_getMethodDescription(
        @protocol(MTLTexture), @selector(newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:), YES, YES);
    MethodEntry viewMethod[] = {{"newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:", (IMP)nvSwizzleView, view.types}};
    MethodEntry icbMethod[] = {{"newIndirectCommandBufferWithDescriptor:maxCount:options:", (IMP)nvNoIndirectCommandBuffer, "@@:@QQ"}};
    if (view.types) addMethods(texture, "Kepler texture", viewMethod, 1);
    addMethods(device, "Kepler device", icbMethod, 1);
    Dl_info driver;
    if (dladdr((__bridge const void *)texture, &driver) && strstr(driver.dli_fname, "/GeForceMTLDriver.bundle/")) keplerHeaderWriter(&driver);  // item 88
    report("Kepler texture header writer (item 88): %s", origNVHeaderWrite ? "wrapped" : "not found");
}

// 56. On the Kepler driver a view of a texture view of levels or slices 1+ dropped the first view's offset (Dawn reads
// WebGPU's stencil8 through such views): a view of a view is made from the root texture with the offsets added, as
// Metal defines it. The method that takes only a format dropped the level and took the distance between slices from the
// view's levels (ANGLE's stencil view of one level: WebGL's blitFramebuffer copied the wrong stencil). Test: s46, n59.
// 104. The driver makes a view of a texture on a buffer with the width in pixels as its bytes per row: reads through it mixed up the rows, writes landed
// elsewhere, also outside the texture, and passes that draw into it ended in a GPU error, after which all GPU work of the process fails. nvHeaderWrite sets the
// buffer's bytes per row before the driver derives its records from them. LEGACY_METAL_KEPLER_BUFFER_VIEWS=0 leaves the driver's. Test: n98.
static BOOL nvBufferViews;
static void nvViewStarts(id<MTLTexture> root) { nvPendingRowBytes = nvBufferViews && root.buffer ? (uint32_t)root.bufferBytesPerRow : 0; }

static NewViewRangeIMP origNVNewViewRange;
static id nvNewViewRange(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices) RETURNS_RETAINED;
static id nvNewViewRange(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices) {
    NSUInteger level = levels.location, slice = slices.location;
    id<MTLTexture> root = viewedTexture(self, &level, &slice);
    if (root != self) report("view of a view made from the root texture (level %lu, slice %lu)", (unsigned long)level, (unsigned long)slice);
    nvViewStarts(root);
    id view = origNVNewViewRange(root, _cmd, format, type, NSMakeRange(level, levels.length), NSMakeRange(slice, slices.length));
    nvPendingRowBytes = 0;
    return view;
}
static id (*origNVNewView)(id, SEL, MTLPixelFormat) RETURNS_RETAINED;
static id nvNewView(id self, SEL _cmd, MTLPixelFormat format) RETURNS_RETAINED;
static id nvNewView(id self, SEL _cmd, MTLPixelFormat format) {
    id<MTLTexture> texture = self, view;
    BOOL cube = texture.textureType == MTLTextureTypeCube || texture.textureType == MTLTextureTypeCubeArray;
    if (!texture.parentTexture) {
        nvViewStarts(texture);
        view = origNVNewView(self, _cmd, format);
        nvPendingRowBytes = 0;
    } else view = nvNewViewRange(self, @selector(newTextureViewWithPixelFormat:textureType:levels:slices:), format, texture.textureType,
                               NSMakeRange(0, texture.mipmapLevelCount), NSMakeRange(0, texture.arrayLength * (cube ? 6 : 1)));
    if (nvStencilCopy) keepUntilCompleted((__bridge id<MTLCommandBuffer>)nvStencilCopy, view);
    return view;
}
static void keplerViewsOfViews(void) {
    static const char *const kTexture = "NVMTLTexture", *const kFormatView = "newTextureViewWithPixelFormat:",
                      *const kView = "newTextureViewWithPixelFormat:textureType:levels:slices:";
    if (origNVNewViewRange || switchedOff("LEGACY_METAL_KEPLER_VIEW_OF_VIEW") || !definesMethod(kTexture, kView)) return;
    nvBufferViews = !switchedOff("LEGACY_METAL_KEPLER_BUFFER_VIEWS");
    origNVNewViewRange = (NewViewRangeIMP)replaceMethod(kTexture, kView, (IMP)nvNewViewRange);
    if (definesMethod(kTexture, kFormatView)) origNVNewView = (void *)replaceMethod(kTexture, kFormatView, (IMP)nvNewView);
}

// 58. Texture atomics on Kepler, which GeForceAIRPlugin can't compile (a01; Blender assumes them on macOS 14+), are
// done as global atomics on texels in a buffer: each one-level, single-sample R32Uint / R32Sint 2D texture created with
// kUsageShaderAtomic is made linear in a buffer of its own, after a 256-byte header {magic, row pitch in words, width, height}. The Kepler adapter
// (NVAIR_TEXTURE_ATOMICS) turns each texture atomic into a global atomic on a hidden buffer parameter: each read_write
// uint or int texture argument, in index order, gets one, counted down from 30 over free buffer indices (vertex
// functions keep 0-16). Before each draw or dispatch the texture's buffer (or a header-less dummy for other textures)
// is bound there, if that changed since the last one; the app's binding is put back when another pipeline is set.
// Encoders track bindings only once such a pipeline exists. Test: a01, n04 and n58 on the GTX 770.
// 110. For textures in argument buffers there is no such parameter. A texture's handle there is its index and a word with the
// access, 1 to 3, whose upper 28 bits nothing looks at: they get the header's address / 4096, which the adapter's atomics take
// from the handle. The header starts at the first multiple of 4096 in the buffer. Test: n104.
// 111. The other textures for atomics can't be linear: 3D, arrays, 1D, more than one level, in a heap. They stay tiled, and the
// adapter works out where a texel is from a description of the tiles (kTiled...), in a small buffer that takes the linear buffer's
// place. The driver's own header of the texture has what goes into it. Views of the same layers share one. Where a texture in an
// argument buffer is declared as used, so are its descriptions. Not covered: views that start at a level above 0. Test: n105.
static BOOL ktaOn;
static volatile BOOL ktaTracking;  // a pipeline with hidden bindings exists
static volatile BOOL ktaPixelTracking;  // a sampler with pixel coordinates does (item 103)
static const uint32_t kKTAMagic = 0x4154564E;  // "NVTA", as GeForceAIRCompat's kTexAtomicMagic
static const void *kKTABufferKey = &kKTABufferKey, *kKTABindingsKey = &kKTABindingsKey,
                  *kKTADummyKey = &kKTADummyKey, *kKTAQueueKey = &kKTAQueueKey;
enum { kLevelTextures = 128, kLevelWords = 16, kTextureUnitWord = kLevelWords - 1, kLevelCountBits = 4 };  // as in the Kepler adapter (NVAIR_TEXTURE_LEVELS)
typedef struct {
    uint8_t stage, hidden;  // stage: 0 vertex, 1 fragment, 2 compute
    uint16_t texture;
    uint32_t written[kLevelTextures / 32];  // for the table of levels: the textures that the code may write, a bit each. The adapter looks up no others.
} KTABinding;
enum { kKTADepthMask = 0xFFFF,    // KTABinding.texture of item 62's depth / stencil mask
       kKTALevelTable = 0xFF00,   // of item 101's table of texture levels, + the highest texture index in it
       kKTAArray = 0x8000,        // and of item 112's table for an array of textures, + its first index + 128 * (its length - 1)
       kKTAArrayMost = 64 };
enum { kLevelRecords = 16 };  // enough for the arrays that write all levels of a texture
static BOOL ktaLevelViews;         // item 101 on
static BOOL ktaReadFormats;        // and its reads by format
static BOOL ktaDepthChannels;      // item 62 on

static BOOL ktaDevice(id device) {
    static Class nv;
    if (!nv) nv = objc_getClass("NVMTLDevice");
    return ktaOn && nv && [device isKindOfClass:nv];
}
static id ktaDeviceObject(id device, const void *key, id (^make)(void)) {  // one per device, made on first use
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&lock);
    id object = objc_getAssociatedObject(device, key);
    if (!object) {
        object = make();
        if (object) objc_setAssociatedObject(device, key, object, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    os_unfair_lock_unlock(&lock);
    return object;
}
enum { kHeaderAlignment = 4096 };
static uint64_t ktaAddress(id<MTLBuffer> buffer) {
    if (@available(macOS 13.0, *)) return buffer.gpuAddress;
    return 0;
}
static NSUInteger ktaHeaderAt(id<MTLBuffer> buffer) { return (NSUInteger)(-ktaAddress(buffer) & (kHeaderAlignment - 1)); }
static volatile BOOL ktaHasLinear;  // a linear texture exists
enum { kTiledAcross = 1, kTiledWidth, kTiledHeight, kTiledDepth, kTiledHigh, kTiledHighLog, kTiledDeepLog, kTiledLayerBytes, kTiledAddress, kTiledAddressHigh, kTiledWords };  // as in the adapter
static BOOL nvDescribeTiles(id<MTLTexture> texture, uint32_t words[kTiledWords]) {
    enum { kHeaderAt = 0x130, kLayerBytesAt = 0x198, kStoredAt = 0x371, kInRows = 1, kTexelBytes = 4 };
    NSUInteger level = 0, layer = 0;
    id<MTLTexture> root = viewedTexture(texture, &level, &layer);
    const uint8_t *object = nvDriverObject(root);
    if (!object || level || object[kStoredAt] & kInRows) return NO;
    const uint32_t *header = (const uint32_t *)(object + kHeaderAt);
    const uint32_t highLog = header[2] >> 22 & 7, deepLog = header[2] >> 25 & 7, tileRows = ((uint32_t)root.height + 7) / 8;
    const uint64_t layerBytes = *(const uint64_t *)(object + kLayerBytesAt), address = ((uint64_t)(header[2] & 0xff) << 32 | header[1]) + layer * layerBytes;
    if (layerBytes > UINT32_MAX) return NO;
    words[0] = 0x4254564E;  // "NVTB"
    words[kTiledAcross] = ((uint32_t)root.width * kTexelBytes + 63) / 64;
    words[kTiledWidth] = (uint32_t)root.width, words[kTiledHeight] = (uint32_t)root.height;
    words[kTiledDepth] = (uint32_t)(texture.textureType == MTLTextureType3D ? root.depth : texture.arrayLength);
    words[kTiledHigh] = (tileRows + (1u << highLog) - 1) >> highLog;
    words[kTiledHighLog] = highLog, words[kTiledDeepLog] = deepLog, words[kTiledLayerBytes] = (uint32_t)layerBytes;
    words[kTiledAddress] = (uint32_t)address, words[kTiledAddressHigh] = (uint32_t)(address >> 32);
    return YES;
}
// The driver's textures don't keep kUsageShaderAtomic, so those that stay tiled are marked when they are made
static const void *const kKTATiledKey = &kKTATiledKey;
static volatile BOOL ktaHasTiled;
static id ktaMarked(id texture, MTLTextureDescriptor *d) NS_RETURNS_RETAINED;
static id ktaMarked(id texture, MTLTextureDescriptor *d) {
    if (texture && d.usage & kUsageShaderAtomic && d.sampleCount == 1 && (d.pixelFormat == MTLPixelFormatR32Uint || d.pixelFormat == MTLPixelFormatR32Sint)) {
        objc_setAssociatedObject(texture, kKTATiledKey, @YES, OBJC_ASSOCIATION_RETAIN);
        ktaHasTiled = YES;
    }
    return texture;
}
static BOOL ktaIsTiledAtomic(id<MTLTexture> texture) {
    NSUInteger level = 0, layer = 0;
    return ktaHasTiled && objc_getAssociatedObject(viewedTexture(texture, &level, &layer), kKTATiledKey);
}
static id (*ktaOrigHeapTexture)(id, SEL, MTLTextureDescriptor *) NS_RETURNS_RETAINED;
static id (*ktaOrigHeapTextureAt)(id, SEL, MTLTextureDescriptor *, NSUInteger) NS_RETURNS_RETAINED;
static id ktaHeapTexture(id self, SEL _cmd, MTLTextureDescriptor *d) NS_RETURNS_RETAINED;
static id ktaHeapTexture(id self, SEL _cmd, MTLTextureDescriptor *d) { return ktaMarked(ktaOrigHeapTexture(self, _cmd, d), d); }
static id ktaHeapTextureAt(id self, SEL _cmd, MTLTextureDescriptor *d, NSUInteger offset) NS_RETURNS_RETAINED;
static id ktaHeapTextureAt(id self, SEL _cmd, MTLTextureDescriptor *d, NSUInteger offset) { return ktaMarked(ktaOrigHeapTextureAt(self, _cmd, d, offset), d); }
static NSDictionary<NSNumber *, id> *ktaDescriptions(id<MTLTexture> texture, id<MTLBuffer> *own) {  // its root's by layers, and its own
    static const void *const kKey = &kKey;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    NSUInteger level = 0, layer = 0;
    id<MTLTexture> root = viewedTexture(texture, &level, &layer);
    NSNumber *key = @((uint64_t)level << 48 | (uint64_t)layer << 32 | texture.arrayLength);
    os_unfair_lock_lock(&lock);
    NSDictionary<NSNumber *, id> *all = objc_getAssociatedObject(root, kKey);
    id description = all[key];
    if (!description) {
        uint32_t words[kTiledWords];
        id<MTLBuffer> buffer = nvDescribeTiles(texture, words) ? [root.device newBufferWithLength:kHeaderAlignment + sizeof words options:MTLResourceStorageModeManaged] : nil;
        if (buffer) {
            const NSUInteger at = ktaHeaderAt(buffer);
            memcpy((char *)buffer.contents + at, words, sizeof words);
            [buffer didModifyRange:NSMakeRange(at, sizeof words)];
        }
        report("texture atomics: a texture of type %lu, %lux%lux%lu, %s", (unsigned long)texture.textureType, (unsigned long)texture.width, (unsigned long)texture.height,
               (unsigned long)MAX(texture.depth, texture.arrayLength), buffer ? "has its tiles described" : "can't have them, they do nothing");
        NSMutableDictionary<NSNumber *, id> *more = [NSMutableDictionary dictionaryWithDictionary:all ?: @{}];
        more[key] = description = buffer ?: (id)NSNull.null;
        objc_setAssociatedObject(root, kKey, all = more, OBJC_ASSOCIATION_RETAIN);
    }
    os_unfair_lock_unlock(&lock);
    if (own) *own = description == (id)NSNull.null ? nil : description;
    return all;
}
static id<MTLBuffer> ktaBacking(id<MTLTexture> texture) {  // the buffer item 58 made for it or for the texture it views, or item 111's
    for (id<MTLTexture> t = ktaHasLinear ? texture : nil; t; t = t.parentTexture) {
        id<MTLBuffer> buffer = objc_getAssociatedObject(t, kKTABufferKey);
        if (buffer) return buffer;
    }
    id<MTLBuffer> description = nil;
    if (texture && ktaIsTiledAtomic(texture)) ktaDescriptions(texture, &description);
    return description;
}
static void (*ktaOrigUse[2])(id, SEL, id, MTLResourceUsage);  // the render encoder's and the compute encoder's
static void (*ktaOrigUseMany[2])(id, SEL, const id __unsafe_unretained *, NSUInteger, MTLResourceUsage);
static void (*ktaOrigUseIn)(id, SEL, id, MTLResourceUsage, MTLRenderStages);
static void (*ktaOrigUseManyIn)(id, SEL, const id __unsafe_unretained *, NSUInteger, MTLResourceUsage, MTLRenderStages);
static void ktaEachDescription(__unsafe_unretained id resource, void (NS_NOESCAPE ^use)(id<MTLBuffer>)) {  // the app may name a texture and have used a view of it
    static Class textures;
    if (!textures) textures = objc_getClass("NVMTLTexture");
    if (!ktaHasTiled || ![resource isKindOfClass:textures] || !ktaIsTiledAtomic(resource)) return;
    for (id description in ktaDescriptions(resource, NULL).objectEnumerator)
        if (description != (id)NSNull.null) use(description);
}
#define KTA_USE(name, kind)                                                                                                              \
    static void ktaUse##name(id self, SEL _cmd, id resource, MTLResourceUsage usage) {                                                   \
        NVO(ktaOrigUse[kind])(self, _cmd, resource, usage);                                                                              \
        ktaEachDescription(resource, ^(id<MTLBuffer> d) { NVO(ktaOrigUse[kind])(self, _cmd, d, MTLResourceUsageRead); });                \
    }                                                                                                                                    \
    static void ktaUseMany##name(id self, SEL _cmd, const id __unsafe_unretained *resources, NSUInteger count, MTLResourceUsage usage) { \
        NVO(ktaOrigUseMany[kind])(self, _cmd, resources, count, usage);                                                                  \
        const SEL one = @selector(useResource:usage:);                                                                                   \
        for (NSUInteger i = 0; i < count; i++)                                                                                           \
            ktaEachDescription(resources[i], ^(id<MTLBuffer> d) { NVO(ktaOrigUse[kind])(self, one, d, MTLResourceUsageRead); });         \
    }
KTA_USE(Render, 0)
KTA_USE(Compute, 1)
static void ktaUseIn(id self, SEL _cmd, id resource, MTLResourceUsage usage, MTLRenderStages stages) {
    NVO(ktaOrigUseIn)(self, _cmd, resource, usage, stages);
    ktaEachDescription(resource, ^(id<MTLBuffer> d) { NVO(ktaOrigUseIn)(self, _cmd, d, MTLResourceUsageRead, stages); });
}
static void ktaUseManyIn(id self, SEL _cmd, const id __unsafe_unretained *resources, NSUInteger count, MTLResourceUsage usage, MTLRenderStages stages) {
    NVO(ktaOrigUseManyIn)(self, _cmd, resources, count, usage, stages);
    const SEL one = @selector(useResource:usage:stages:);
    for (NSUInteger i = 0; i < count; i++) ktaEachDescription(resources[i], ^(id<MTLBuffer> d) { NVO(ktaOrigUseIn)(self, one, d, MTLResourceUsageRead, stages); });
}
static void keplerDescriptionsUsed(const char *render, const char *compute) {
    static const char *const kOne = "useResource:usage:", *const kMany = "useResources:count:usage:", *const kOneIn = "useResource:usage:stages:", *const kManyIn = "useResources:count:usage:stages:";
    if (!definesMethod(render, kOne) || !definesMethod(render, kMany) || !definesMethod(render, kOneIn) || !definesMethod(render, kManyIn) || !definesMethod(compute, kOne) ||
        !definesMethod(compute, kMany))
        return;
    ktaOrigUse[0] = (void *)keplerSwizzle(render, kOne, (IMP)ktaUseRender), ktaOrigUseMany[0] = (void *)keplerSwizzle(render, kMany, (IMP)ktaUseManyRender);
    ktaOrigUse[1] = (void *)keplerSwizzle(compute, kOne, (IMP)ktaUseCompute), ktaOrigUseMany[1] = (void *)keplerSwizzle(compute, kMany, (IMP)ktaUseManyCompute);
    ktaOrigUseIn = (void *)keplerSwizzle(render, kOneIn, (IMP)ktaUseIn), ktaOrigUseManyIn = (void *)keplerSwizzle(render, kManyIn, (IMP)ktaUseManyIn);
}

typedef id (*KTANewTextureIMP)(id, SEL, MTLTextureDescriptor *) RETURNS_RETAINED;  // a new-family method: +1, as s42 checks
static KTANewTextureIMP ktaOrigNewTexture;
static id ktaNewTexture(id self, SEL _cmd, MTLTextureDescriptor *d) RETURNS_RETAINED;
static id ktaNewTexture(id self, SEL _cmd, MTLTextureDescriptor *d) {
    if (!ktaOn || !(d.usage & kUsageShaderAtomic)) return ktaOrigNewTexture(self, _cmd, d);
    if (d.textureType != MTLTextureType2D || d.mipmapLevelCount != 1 || d.sampleCount != 1 || !d.width || !d.height ||
        ((d.usage & MTLTextureUsageRenderTarget) && !nvLinearTargets) ||  // item 105 has passes draw into it
        (d.pixelFormat != MTLPixelFormatR32Uint && d.pixelFormat != MTLPixelFormatR32Sint))
        return ktaMarked(ktaOrigNewTexture(self, _cmd, d), d);
    id<MTLDevice> device = self;
    NSUInteger align = MAX([device minimumLinearTextureAlignmentForPixelFormat:d.pixelFormat], (NSUInteger)4);
    NSUInteger row = (d.width * 4 + align - 1) / align * align, header = MAX(align, (NSUInteger)256);
    MTLStorageMode mode = d.storageMode == MTLStorageModeMemoryless ? MTLStorageModePrivate : d.storageMode;
    MTLResourceOptions options = (d.resourceOptions & ~MTLResourceStorageModeMask) | (mode << MTLResourceStorageModeShift);
    id<MTLBuffer> buffer = [device newBufferWithLength:header + row * d.height options:options];
    if (buffer && ktaHeaderAt(buffer)) buffer = [device newBufferWithLength:kHeaderAlignment + header + row * d.height options:options];
    const NSUInteger at = buffer ? ktaHeaderAt(buffer) : 0;
    MTLTextureDescriptor *linear = [d copy];
    linear.usage = (d.usage & ~kUsageShaderAtomic) | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    linear.storageMode = mode;
    id<MTLTexture> texture = buffer ? [buffer newTextureWithDescriptor:linear offset:at + header bytesPerRow:row] : nil;
    const uint32_t words[4] = {kKTAMagic, (uint32_t)(row / 4), (uint32_t)d.width, (uint32_t)d.height};
    BOOL written = NO;
    if (texture && mode != MTLStorageModePrivate) {
        memcpy((char *)buffer.contents + at, words, sizeof words);
        if (mode == MTLStorageModeManaged) [buffer didModifyRange:NSMakeRange(at, sizeof words)];
        written = YES;
    } else if (texture) {  // private: a blit from a shared copy, finished before the app can use the texture
        id<MTLCommandQueue> queue = ktaDeviceObject(device, kKTAQueueKey, ^id { return [device newCommandQueue]; });
        id<MTLBuffer> staging = [device newBufferWithBytes:words length:sizeof words options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromBuffer:staging sourceOffset:0 toBuffer:buffer destinationOffset:at size:sizeof words];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        written = cb.status == MTLCommandBufferStatusCompleted;
    }
    if (!written) {
        report("texture atomics: no linear texture for %lux%lu, a tiled one instead",
                                               (unsigned long)d.width, (unsigned long)d.height);
        return ktaOrigNewTexture(self, _cmd, d);
    }
    objc_setAssociatedObject(texture, kKTABufferKey, buffer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ktaHasLinear = YES;
    report("texture atomics: %lux%lu texture made linear (%lu bytes a row)",
                                           (unsigned long)d.width, (unsigned long)d.height, (unsigned long)row);
    return texture;
}

// 101. A shader's write (or read of a read_write texture) at a level above 0 goes to level 0 on Kepler: the plugin goes
// through a surface bound to the texture's first level and drops the level. The Kepler adapter (NVAIR_TEXTURE_LEVELS) sends
// it to a view of the level instead, whose handle it takes from a table at the hidden buffer index after item 62's: 16 words
// per texture index, {levels, handle of level 1, 2, ...}. The table is filled here before a draw or dispatch, for pipelines
// whose code has the adapter's store to it, which never runs; the driver lists the buffers a function's code writes. The views
// live until the command buffer is done (a view keeps its texture, so the texture can't keep them). Elements of arrays and
// textures that a condition picks too (item 116). Not covered: textures in argument buffers, or in arrays that are in
// a struct of the shader or passed to a function that isn't inlined. The table has up to 8 KB, for Metal's 128 indices: more than an app may give setBytes, but the
// driver's own takes it. With LEGACY_METAL_KEPLER_TEXTURE_LEVELS=0 the table has no levels above 0, so nothing is written there. Tests: n89, n108.
// Reads of a read_write texture load the texel's first 32 bits as they are, which is only right for R32Float, R32Uint and
// R32Sint. The last word of a texture's 16 is 1 for the other formats (and the first word has these bits of this and the next
// 27 textures above the number of levels, so that one look is enough for an array): the adapter then reads through the texture unit
// (NVAIR_READ_WRITE_FORMATS; here LEGACY_METAL_KEPLER_READ_WRITE_FORMATS=0). In an argument buffer a texture is its handle and
// a word with the access (1 read, 2 write, 3 read_write), which the encoder writes and the shader's reads look at: 1 has the
// same effect, and writes don't look at it. Test: n91.
static BOOL ktaReadsRaw(id<MTLTexture> texture) {
    const MTLPixelFormat format = texture.pixelFormat;
    return format == MTLPixelFormatR32Float || format == MTLPixelFormatR32Uint || format == MTLPixelFormatR32Sint;
}
static void (*origNVArgumentTexture)(id, SEL, id, NSUInteger);
static void (*origNVArgumentTextures)(id, SEL, const id __unsafe_unretained *, NSRange);
static BOOL nvReadsByFormat;
static uint32_t nvHandleWord(id<MTLTexture> texture, uint32_t word) {  // the second word of a texture's handle: the access, and item 110's address
    if (nvReadsByFormat && word == 3 && !ktaReadsRaw(texture)) word = 1;
    id<MTLBuffer> buffer = ktaBacking(texture);
    return buffer ? (word & 15) | (uint32_t)((ktaAddress(buffer) + ktaHeaderAt(buffer)) / kHeaderAlignment) << 4 : word;
}
// Apps may also store a texture's gpuResourceID themselves, which is just the index.
static uint64_t (*origNVResourceID)(id, SEL);  // an MTLResourceID, macOS 13's
static uint64_t nvResourceID(id self, SEL _cmd) {
    const uint64_t handle = origNVResourceID(self, _cmd);
    return (uint32_t)handle | (uint64_t)nvHandleWord(self, (uint32_t)(handle >> 32)) << 32;
}
// The driver has just written the entry's second word, by the access in its layout. It isn't read back: one read of this memory takes 70 ns,
// nearly as long as the driver needs for ten entries. Most textures are only sampled, and theirs stays.
static ptrdiff_t nvArgumentEncoder = -1;  // where the driver's own object is in its encoder; -1: its code isn't what we know
static uint32_t nvAccessWord(__unsafe_unretained id encoder, NSUInteger index) {
    enum { kLayout = 0x20, kAccesses = 0x20 };  // in that object; in the layout: an MTLArgumentAccess for each index
    static const uint32_t kWords[] = {1, 3, 2};
    if (nvArgumentEncoder < 0) return ((const uint32_t *)[(id<MTLArgumentEncoder>)encoder constantDataAtIndex:index])[1];
    const char *object = *(const char *const *)((const char *)(__bridge const void *)encoder + nvArgumentEncoder);
    const uint64_t access = (*(const uint64_t *const *)(*(const char *const *)(object + kLayout) + kAccesses))[index];
    return access < sizeof kWords / sizeof *kWords ? kWords[access] : 0;
}
static void nvArgumentWord(__unsafe_unretained id encoder, __unsafe_unretained id<MTLTexture> texture, NSUInteger index, uint32_t word) {
    BOOL mayHaveAtomics = NO;
    if (ktaHasLinear || ktaHasTiled) {
        const MTLPixelFormat format = texture.pixelFormat;
        mayHaveAtomics = format == MTLPixelFormatR32Uint || format == MTLPixelFormatR32Sint;
    }
    if (!mayHaveAtomics && word != 3) return;
    const uint32_t changed = nvHandleWord(texture, word);
    if (changed != word) ((uint32_t *)[(id<MTLArgumentEncoder>)encoder constantDataAtIndex:index])[1] = changed;
}
static void nvArgumentTexture(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id texture, NSUInteger index) {
    origNVArgumentTexture(self, _cmd, texture, index);
    if (texture) nvArgumentWord(self, texture, index, nvAccessWord(self, index));
}
static void nvArgumentTextures(__unsafe_unretained id self, SEL _cmd, const id __unsafe_unretained *textures, NSRange range) {
    origNVArgumentTextures(self, _cmd, textures, range);
    const uint32_t word = range.length && nvArgumentEncoder >= 0 ? nvAccessWord(self, range.location) : 0;  // the driver takes the first one's for all
    for (NSUInteger i = 0; i < range.length; i++)
        if (textures[i]) nvArgumentWord(self, textures[i], range.location + i, word ?: nvAccessWord(self, range.location + i));
}
static void keplerArgumentReadFormats(void) {
    static const char *const kEncoder = "NVMTLIndirectArgumentEncoder", *const kOne = "setTexture:atIndex:", *const kSeveral = "setTextures:withRange:";
    nvReadsByFormat = !switchedOff("LEGACY_METAL_KEPLER_READ_WRITE_FORMATS");
    Class texture = objc_getClass("NVMTLTexture");
    Method inherited = class_getInstanceMethod(texture, sel_registerName("gpuResourceID"));  // MTLIOAccelTexture's, which other GPUs' textures have too
    if (ktaOn && inherited && !origNVResourceID) {
        origNVResourceID = (uint64_t (*)(id, SEL))method_getImplementation(inherited);
        class_addMethod(texture, method_getName(inherited), (IMP)nvResourceID, method_getTypeEncoding(inherited));
    }
    if (origNVArgumentTexture || !(nvReadsByFormat || ktaOn) || !definesMethod(kEncoder, kOne) || !definesMethod(kEncoder, kSeveral) ||
        !definesMethod(kEncoder, "constantDataAtIndex:"))
        return;
    // movq 0x20(%rdi), %r8; movl %edx, %r9d; movq 0x20(%r8), %rax; movq (%rax,%r9,8), %rax; xorl %r11d, %r11d; cmpq $2, %rax: the access by the index
    static const char kAccess[] = "\x4c\x8b\x47\x20\x41\x89\xd1\x49\x8b\x40\x20\x4a\x8b\x04\xc8\x45\x31\xdb\x48\x83\xf8\x02";
    Ivar object = class_getInstanceVariable(objc_getClass(kEncoder), "_internalEncoder");
    Dl_info info;
    if (object && dladdr((__bridge const void *)objc_getClass(kEncoder), &info) &&
        driverCode((const struct mach_header_64 *)info.dli_fbase, kAccess, sizeof kAccess - 1))
        nvArgumentEncoder = ivar_getOffset(object);
    origNVArgumentTexture = (void (*)(id, SEL, id, NSUInteger))replaceMethod(kEncoder, kOne, (IMP)nvArgumentTexture);
    origNVArgumentTextures = (void (*)(id, SEL, const id __unsafe_unretained *, NSRange))replaceMethod(kEncoder, kSeveral, (IMP)nvArgumentTextures);
}
static const uint8_t *ktaCode(id pipeline, uint8_t stage, size_t length) {  // the driver's object for a stage's code, if it's as long as that
    static ptrdiff_t compute = -1, render = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Ivar c = class_getInstanceVariable(objc_getClass("NVMTLComputePipelineState"), "_computePipeline");
        Ivar r = class_getInstanceVariable(objc_getClass("NVMTLRenderPipelineState"), "_renderPipeline");
        if (c) compute = ivar_getOffset(c);
        if (r) render = ivar_getOffset(r);
    });
    const ptrdiff_t at = stage == 2 ? compute : render;
    if (at < 0 || ![pipeline isKindOfClass:objc_getClass(stage == 2 ? "NVMTLComputePipelineState" : "NVMTLRenderPipelineState")]) return NULL;
    const uint8_t *state = *(const uint8_t *const *)((const uint8_t *)(__bridge const void *)pipeline + at);
    const size_t codeAt = stage == 2 ? 0x18 : stage == 0 ? 0x38 : 0x40;
    if (!state || malloc_size(state) < codeAt + 8) return NULL;
    const uint8_t *code = *(const uint8_t *const *)(state + codeAt);
    return code && malloc_size(code) >= length ? code : NULL;
}
static BOOL ktaCodeWrites(id pipeline, uint8_t stage, int index) {  // the driver's list of the buffers the code writes
    enum { kWrittenAt = 0x8d0 };
    const uint8_t *code = ktaCode(pipeline, stage, kWrittenAt + 4);
    return code && *(const uint32_t *)(code + kWrittenAt) >> index & 1;
}
// 103. A sampler with pixel coordinates (coord::pixel, normalizedCoordinates = NO) read a texture with mip levels as if the
// coordinates were normalized. The GPU follows the sampler's setting only if the texture's header has no levels (word 5's upper
// 4 bits), and a view's header has the whole texture's, also when it shows one. Apple's image filters (MPS) use such
// samplers: a blur, a Sobel filter or a scaled copy of a texture with levels came out wrong. So before a draw or dispatch, such
// samplers get a view of the texture's first level, with a header of a texture that has no other: at that level's address (levels lie
// one after the other, in blocks that get lower as they do), with its size. The driver lists which texture goes with which sampler. The
// shader's own samplers are moved in that list to an index the shader doesn't use, where the view is bound; for the app's, which can
// change with every draw, the view is bound in the texture's place, if the code doesn't read it in another way too. Textures stay as
// they are when they are arrays (the GPU works out where a slice starts from the levels) or in argument buffers.
// LEGACY_METAL_KEPLER_PIXEL_COORDINATES=0. Test: n97.
static BOOL ktaPixelsOn;
static ptrdiff_t ktaSamplerAt = -1;  // NVMTLSamplerState's driver object, whose sampler record starts at 0x10
static const void *kKTAPixelPairsKey = &kKTAPixelPairsKey;
enum { kPixelCoordinates = 1 << 25 };  // in word 1 of a sampler's record
enum { kCompares = 1 << 9, kSwitchedHighest = 0xEFE };  // in word 0, and the highest level in word 2 that asks for it (item 117)
typedef struct {
    uint8_t stage, ownAt;            // ownAt: the index that the shader's own samplers with pixel coordinates now read it at, 0: there are none
    BOOL others;                     // it's also read at its own index without a sampler, or through one of the shader's with normalized coordinates
    uint16_t texture, samplers;      // samplers: the app's that it's read through, a bit each
} KTAPixelPairs;
enum { kKTATextures = 128, kKTAOwnPixels = 64 };  // ownAt is the texture's index + 64
static os_unfair_lock ktaPairsLock = OS_UNFAIR_LOCK_INIT;
static BOOL ktaIsPixelSampler(__unsafe_unretained id sampler) {
    if (!sampler || ktaSamplerAt < 0) return NO;
    const uint32_t *object = *(const uint32_t *const *)((const uint8_t *)(__bridge const void *)sampler + ktaSamplerAt);
    return object && object[5] & kPixelCoordinates;
}
// The adapter's hidden indices for one stage, from its reflection arguments.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"  // the reflection API macOS 12 has too (MTLArgument)
static BOOL ktaAtomicType(MTLTextureType type) {
    return type == MTLTextureType1D || type == MTLTextureType1DArray || type == MTLTextureType2D || type == MTLTextureType2DArray || type == MTLTextureType3D;
}
static void ktaStageBindings(id pipeline, NSArray<MTLArgument *> *arguments, uint8_t stage, NSMutableData *out) {
    BOOL used[31] = {NO};
    NSMutableArray<MTLArgument *> *textures = [NSMutableArray array];
    for (MTLArgument *a in arguments) {
        if (a.type == MTLArgumentTypeBuffer) {
            if (stage == 0 && [a.name hasPrefix:@"vertexBuffer."]) continue;  // the vertex descriptor's: not arguments to the adapter
            for (NSUInteger k = 0; k < MAX(a.arrayLength, (NSUInteger)1); k++)
                if (a.index + k < 31) used[a.index + k] = YES;
        } else if (a.type == MTLArgumentTypeTexture && ktaAtomicType(a.textureType) && a.access == MTLArgumentAccessReadWrite &&
                   (a.textureDataType == MTLDataTypeUInt || a.textureDataType == MTLDataTypeInt) && a.index < kKTAArray) {
            [textures addObject:a];
        }
    }
    [textures sortUsingComparator:^NSComparisonResult(MTLArgument *x, MTLArgument *y) {
        return x.index < y.index ? NSOrderedAscending : x.index > y.index ? NSOrderedDescending : NSOrderedSame;
    }];
    NSMutableData *bindings = [NSMutableData data];
    int next = 30, lowest = stage == 0 ? 17 : 0;
    for (MTLArgument *t in textures) {
        while (next >= lowest && used[next]) next--;
        if (next < lowest) return;  // the adapter left this function alone
        const BOOL isArray = t.arrayLength > 1 && t.index < 128;
        KTABinding b = {stage, (uint8_t)next--, (uint16_t)(isArray ? kKTAArray + t.index + 128 * (MIN(t.arrayLength, (NSUInteger)kKTAArrayMost) - 1) : t.index), {0}};
        [bindings appendBytes:&b length:sizeof b];
    }
    // item 62: an ANGLE function (its ANGLE_angleUniforms argument) with a texture argument that isn't a depth texture
    // gets the depth / stencil mask at the next index, as the adapter (NVAIR_DEPTH_CHANNELS) works it out
    if (ktaDepthChannels && stage < 2) {
        BOOL angle = NO, texture = NO;
        for (MTLArgument *a in arguments) {
            angle |= a.type == MTLArgumentTypeBuffer && [a.name isEqualToString:@"ANGLE_angleUniforms"];
            texture |= a.type == MTLArgumentTypeTexture && !a.isDepthTexture;
        }
        while (angle && texture && next >= lowest && used[next]) next--;
        if (angle && texture && next >= lowest) {
            KTABinding b = {stage, (uint8_t)next--, kKTADepthMask, {0}};
            [bindings appendBytes:&b length:sizeof b];
        }
    }
    NSInteger highest = -1;  // item 101, at the next index
    KTABinding table = {stage, 0, 0, {0}};
    for (MTLArgument *a in arguments) {
        const NSUInteger end = a.index + MAX(a.arrayLength, (NSUInteger)1);
        if (a.type != MTLArgumentTypeTexture || a.access == MTLArgumentAccessReadOnly || end > kLevelTextures) continue;
        highest = MAX(highest, (NSInteger)end - 1);
        for (NSUInteger n = a.index; n < end; n++) table.written[n / 32] |= 1u << (n % 32);
    }
    while (highest >= 0 && next >= lowest && used[next]) next--;
    if (highest >= 0 && next >= lowest && ktaCodeWrites(pipeline, stage, next)) {
        table.hidden = (uint8_t)next, table.texture = (uint16_t)(kKTALevelTable + highest);
        [bindings appendBytes:&table length:sizeof table];
        report("texture levels: pipeline with a table at hidden buffer index %d", next);
    }
    [out appendData:bindings];
}
static BOOL ktaDeclares(NSArray<MTLArgument *> *arguments, NSUInteger texture) {
    for (MTLArgument *a in arguments)
        if (a.type == MTLArgumentTypeTexture && a.active && texture >= a.index && texture < a.index + MAX(a.arrayLength, (NSUInteger)1)) return YES;
    return NO;
}
enum { kKTASamplers = 16 };
// For each texture the code samples: through which samplers. The shader's own with pixel coordinates get an index of their own to read it at (*own: there
// are some). arguments: of each stage; without them (nil) it only looks for the app's samplers.
static NSData *ktaPixelPairs(id pipeline, NSArray *const __strong *arguments, BOOL *own) {
    enum { kOwnAt = 0x8b0, kOwnSize = 0x28, kPairsAt = 0x930, kPairSize = 12, kBySamplerAt = 0x1150, kCountAt = 0x12e0 };
    NSMutableData *all = [NSMutableData data];
    os_unfair_lock_lock(&ktaPairsLock);  // pipelines with the same code share these lists
    for (uint8_t stage = 0; stage < 3; stage++) {
        const uint8_t *code = ktaCode(pipeline, stage, kCountAt + 2);
        if (!code) continue;
        KTAPixelPairs found[kKTATextures] = {{0}};
        if (*(const uint16_t *)(code + kCountAt))
            for (int sampler = 0; sampler < kKTASamplers; sampler++) {
                const uint32_t *const *range = (const uint32_t *const *)(code + kBySamplerAt + 24 * sampler);
                for (const uint32_t *pair = range[0]; pair < range[1]; pair += 2)
                    if (pair[0] < kKTATextures) found[pair[0]].samplers |= 1 << sampler;
            }
        const uint8_t *const *range = (const uint8_t *const *)(code + kOwnAt);
        uint8_t *pairs = *(uint8_t *const *)(code + kPairsAt);
        const size_t count = pairs ? malloc_size(pairs) / kPairSize : 0;
        for (const uint8_t *record = range[0]; record < range[1]; record += kOwnSize) {
            const uint32_t *words = (const uint32_t *)record;
            if ((words[2] >> 12 & 0xfff) == kSwitchedHighest) *(uint32_t *)record |= kCompares;  // item 117
            const uint16_t *at = (const uint16_t *)(record + 0x20);  // a place of its own, or the pair it belongs to
            if (at[0] || at[1] >= count) continue;
            uint32_t *texture = (uint32_t *)(pairs + at[1] * kPairSize + 4);
            if (*texture >= kKTATextures) continue;
            // Reads without a sampler have such a record too, with 0 as the highest level.
            if (!(words[1] & kPixelCoordinates) || !words[2] || !arguments) {
                found[*texture].others = YES;
                continue;
            }
            const BOOL isMoved = *texture >= kKTAOwnPixels && !ktaDeclares(arguments[stage], *texture);  // for another pipeline with this code
            const uint32_t from = isMoved ? *texture - kKTAOwnPixels : *texture, to = from + kKTAOwnPixels;
            if (from >= kKTAOwnPixels || ktaDeclares(arguments[stage], to)) {
                found[from].others = YES;
                continue;
            }
            *texture = to;
            found[from].ownAt = (uint8_t)to;
            *own = YES;
        }
        for (uint16_t texture = 0; texture < kKTATextures; texture++) {
            if (!found[texture].samplers && !found[texture].ownAt) continue;
            found[texture].stage = stage;
            found[texture].texture = texture;
            [all appendBytes:&found[texture] length:sizeof found[texture]];
        }
    }
    os_unfair_lock_unlock(&ktaPairsLock);
    return all;
}
// 117. A depth comparison at a level gave the depth instead: the driver's sampler records name the comparison, but don't have the GPU's switch for
// it, which only lookups at a level need. With the switch, plain samples compare too, so only those comparisons get a sampler that has it. For the
// shader's own, the adapter makes a copy whose highest level says so (ktaPixelPairs sets the switch). For the app's sampler at index n, below 8, the
// shader has a hidden one at n + 8, where the same sampler with the switch is bound before a draw. Test: n109.
enum { kHiddenSampler = 8 };
static volatile BOOL ktaTwinTracking;  // a pipeline has hidden samplers
static const void *kKTATwinKey = &kKTATwinKey, *kKTAHiddenSamplersKey = &kKTAHiddenSamplersKey;
static uint32_t ktaHiddenSamplers(id pipeline, NSArray<MTLArgument *> *arguments, uint8_t stage) {  // a bit for each index: those the code uses without the app's knowledge
    enum { kSamplersAt = 0x928 };  // the driver's list of the samplers the code uses
    const uint8_t *code = ktaCode(pipeline, stage, kSamplersAt + 4);
    uint32_t hidden = code ? *(const uint32_t *)(code + kSamplersAt) & 0xffff & ~0u << kHiddenSampler : 0;
    for (MTLArgument *a in hidden ? arguments : nil)
        if (a.type == MTLArgumentTypeSampler)
            for (NSUInteger k = a.index; k < a.index + MAX(a.arrayLength, (NSUInteger)1) && k < kKTASamplers; k++) hidden &= ~(1u << k);
    return hidden;
}
static void ktaAttach(id pipeline, NSArray *vertex, NSArray *fragment, NSArray *compute) {
    if (!pipeline) return;
    const uint64_t hiddenSamplers = !ktaPixelsOn ? 0 : ktaHiddenSamplers(pipeline, vertex, 0) | (uint64_t)ktaHiddenSamplers(pipeline, fragment, 1) << 16 |
                                                       (uint64_t)ktaHiddenSamplers(pipeline, compute, 2) << 32;
    if (hiddenSamplers) {
        objc_setAssociatedObject(pipeline, kKTAHiddenSamplersKey, @(hiddenSamplers), OBJC_ASSOCIATION_RETAIN);
        ktaPixelTracking = ktaTwinTracking = YES;
        report("comparisons at a level: pipeline with hidden samplers %llx", hiddenSamplers);
    }
    NSMutableData *bindings = [NSMutableData data];
    ktaStageBindings(pipeline, vertex, 0, bindings);
    ktaStageBindings(pipeline, fragment, 1, bindings);
    ktaStageBindings(pipeline, compute, 2, bindings);
    if (ktaPixelsOn) {
        BOOL own = NO;
        NSArray *const arguments[3] = {vertex, fragment, compute};
        NSData *pairs = ktaPixelPairs(pipeline, arguments, &own);
        if (own) {
            objc_setAssociatedObject(pipeline, kKTAPixelPairsKey, pairs, OBJC_ASSOCIATION_RETAIN);
            ktaPixelTracking = YES;
            report("pixel coordinates: pipeline with such samplers of its own");
        }
    }
    if (!bindings.length) return;
    objc_setAssociatedObject(pipeline, kKTABindingsKey, bindings, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ktaTracking = YES;
    report("texture atomics: pipeline with %lu hidden buffer indices",
                                           (unsigned long)(bindings.length / sizeof(KTABinding)));
}

static const MTLPipelineOption kKTAReflection = MTLPipelineOptionArgumentInfo;
static ABRenderReflIMP ktaOrigRenderRefl;
static ABRenderOptAsyncIMP ktaOrigRenderOptAsync;
static ABComputeFnReflIMP ktaOrigComputeFnRefl;
static ABComputeDescReflIMP ktaOrigComputeDescRefl;
static ABComputeFnOptAsyncIMP ktaOrigComputeFnOptAsync;
static ABComputeDescOptAsyncIMP ktaOrigComputeDescOptAsync;
static id ktaRenderRefl(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, MTLPipelineOption options,
                        MTLAutoreleasedRenderPipelineReflection *reflection, NSError **error) RETURNS_RETAINED;
static id ktaRenderRefl(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, MTLPipelineOption options,
                        MTLAutoreleasedRenderPipelineReflection *reflection, NSError **error) {
    if (!ktaDevice(self)) return ktaOrigRenderRefl(self, _cmd, d, options, reflection, error);
    MTLAutoreleasedRenderPipelineReflection r = nil;
    id pipeline = ktaOrigRenderRefl(self, _cmd, d, options | kKTAReflection, &r, error);
    ktaAttach(pipeline, r.vertexArguments, r.fragmentArguments, nil);
    if (reflection) *reflection = r;
    return pipeline;
}
static void ktaRenderOptAsync(id self, SEL _cmd, MTLRenderPipelineDescriptor *d, MTLPipelineOption options,
                              MTLNewRenderPipelineStateWithReflectionCompletionHandler handler) {
    if (!ktaDevice(self)) return ktaOrigRenderOptAsync(self, _cmd, d, options, handler);
    ktaOrigRenderOptAsync(self, _cmd, d, options | kKTAReflection, ^(id<MTLRenderPipelineState> p, MTLRenderPipelineReflection *r, NSError *e) {
        ktaAttach(p, r.vertexArguments, r.fragmentArguments, nil);
        handler(p, r, e);
    });
}
static id ktaComputeFnRefl(id self, SEL _cmd, id<MTLFunction> f, MTLPipelineOption options,
                           MTLAutoreleasedComputePipelineReflection *reflection, NSError **error) RETURNS_RETAINED;
static id ktaComputeFnRefl(id self, SEL _cmd, id<MTLFunction> f, MTLPipelineOption options,
                           MTLAutoreleasedComputePipelineReflection *reflection, NSError **error) {
    if (!ktaDevice(self)) return ktaOrigComputeFnRefl(self, _cmd, f, options, reflection, error);
    MTLAutoreleasedComputePipelineReflection r = nil;
    id pipeline = ktaOrigComputeFnRefl(self, _cmd, f, options | kKTAReflection, &r, error);
    ktaAttach(pipeline, nil, nil, r.arguments);
    if (reflection) *reflection = r;
    return pipeline;
}
static id ktaComputeDescRefl(id self, SEL _cmd, MTLComputePipelineDescriptor *d, MTLPipelineOption options,
                             MTLAutoreleasedComputePipelineReflection *reflection, NSError **error) RETURNS_RETAINED;
static id ktaComputeDescRefl(id self, SEL _cmd, MTLComputePipelineDescriptor *d, MTLPipelineOption options,
                             MTLAutoreleasedComputePipelineReflection *reflection, NSError **error) {
    if (!ktaDevice(self)) return ktaOrigComputeDescRefl(self, _cmd, d, options, reflection, error);
    MTLAutoreleasedComputePipelineReflection r = nil;
    id pipeline = ktaOrigComputeDescRefl(self, _cmd, d, options | kKTAReflection, &r, error);
    ktaAttach(pipeline, nil, nil, r.arguments);
    if (reflection) *reflection = r;
    return pipeline;
}
static void ktaComputeFnOptAsync(id self, SEL _cmd, id<MTLFunction> f, MTLPipelineOption options,
                                 MTLNewComputePipelineStateWithReflectionCompletionHandler handler) {
    if (!ktaDevice(self)) return ktaOrigComputeFnOptAsync(self, _cmd, f, options, handler);
    ktaOrigComputeFnOptAsync(self, _cmd, f, options | kKTAReflection, ^(id<MTLComputePipelineState> p, MTLComputePipelineReflection *r, NSError *e) {
        ktaAttach(p, nil, nil, r.arguments);
        handler(p, r, e);
    });
}
static void ktaComputeDescOptAsync(id self, SEL _cmd, MTLComputePipelineDescriptor *d, MTLPipelineOption options,
                                   MTLNewComputePipelineStateWithReflectionCompletionHandler handler) {
    if (!ktaDevice(self)) return ktaOrigComputeDescOptAsync(self, _cmd, d, options, handler);
    ktaOrigComputeDescOptAsync(self, _cmd, d, options | kKTAReflection, ^(id<MTLComputePipelineState> p, MTLComputePipelineReflection *r, NSError *e) {
        ktaAttach(p, nil, nil, r.arguments);
        handler(p, r, e);
    });
}
#pragma clang diagnostic pop

// What a Kepler encoder has bound, per stage, and its pipeline's hidden bindings.
typedef struct { void *data; NSUInteger length, room; } KTABytes;  // a copy of what setBytes got; length 0: nothing
NAMED_FOR_DRIVER("KeplerBindingState")
@interface KeplerBindingState : NSObject {
  @public
    const void *buffers[3][31], *textures[3][kKTATextures];  // kept (ktaKeep)
    NSUInteger bufferCount[3], textureCount[3];              // the slots used so far: only those are looked at when the encoder goes
    NSUInteger offsets[3][31];
    KTABytes bytes[3][31];
    uint32_t depth[3][kKTATextures / 32];  // item 62's mask: bit n set when texture n has a depth or stencil format
    __strong id pipeline;
    __strong NSData *bindings;
    uint32_t hidden[3];  // the buffer indices they use
    BOOL atomics;        // some of them are textures' buffers, not only masks
    BOOL bound;          // they are bound now, in place of what the app has there
    struct { const void *texture; uint32_t record[kLevelWords]; } levels[kLevelRecords];  // item 101: the last textures' (kept)
    unsigned nextLevels;
    // item 103
    __strong NSData *pixelPairs;             // the pipeline's, nil: not looked up, since no sampler of its own has pixel coordinates
    uint16_t pixelSamplers[3];               // the app's samplers with pixel coordinates bound now, a bit each
    uint32_t flat[3][kKTATextures / 32];     // the textures that have their view bound in their place, a bit each
    BOOL pixelsDue, pipelineChanged;         // something changed since the last draw or dispatch; the driver binds all again for a new pipeline
    struct { const void *texture, *view; } views[4];  // the last textures' (kept)
    unsigned nextView;
    // item 117
    struct KTASampler { const void *sampler; float low, high; BOOL isClamped; } *samplers;  // the app's, kept: 16 for each stage, once a pipeline needs them
    uint16_t hiddenSamplers[3], twins[3];  // the pipeline's hidden indices, and those where a sampler with the switch is bound
    BOOL twinsDue;
}
@end
static inline void ktaKeep(const void **slot, __unsafe_unretained id object) {
    __unused id old = (__bridge_transfer id)*slot;  // released here
    *slot = (__bridge_retained const void *)object;
}
@implementation KeplerBindingState
- (void)dealloc {
    for (int stage = 0; stage < 3; stage++) {
        for (NSUInteger index = 0; index < bufferCount[stage]; index++) {
            ktaKeep(&buffers[stage][index], nil);
            free(bytes[stage][index].data);
        }
        for (NSUInteger index = 0; index < textureCount[stage]; index++) ktaKeep(&textures[stage][index], nil);
    }
    for (int i = 0; i < kLevelRecords && levels[i].texture; i++) ktaKeep(&levels[i].texture, nil);
    for (int i = 0; i < 4; i++) {
        ktaKeep(&views[i].texture, nil);
        ktaKeep(&views[i].view, nil);
    }
    for (int i = 0; samplers && i < 3 * kKTASamplers; i++) ktaKeep(&samplers[i].sampler, nil);
    free(samplers);
}
@end
typedef __unsafe_unretained KeplerBindingState *KTAState;
static inline KTAState ktaState(__unsafe_unretained id encoder) {
    NVEncoderState state = nvState(encoder);
    if (!state->bindings) state->bindings = [KeplerBindingState new];
    return state->bindings;
}
typedef void (*KTASetTextureIMP)(id, SEL, id, NSUInteger);
typedef void (*KTASetTexturesIMP)(id, SEL, const id __unsafe_unretained *, NSRange);
static ABSetBufferIMP ktaOrigSetBuffer[3];
static ABSetOffsetIMP ktaOrigSetOffset[3];
static ABSetBuffersIMP ktaOrigSetBuffers[3];
static ABSetBytesIMP ktaOrigSetBytes[3];
static KTASetTextureIMP ktaOrigSetTexture[3];
static KTASetTexturesIMP ktaOrigSetTextures[3];
static ABSetPipelineIMP ktaOrigSetRenderPipeline, ktaOrigSetComputePipeline;
static SEL ktaSetBufferSel[3], ktaSetBytesSel[3], ktaSetTextureSel[3];
typedef id (*KTANewSamplerIMP)(id, SEL, MTLSamplerDescriptor *) RETURNS_RETAINED;
static KTANewSamplerIMP ktaOrigNewSampler;
static id ktaNewSampler(id self, SEL _cmd, MTLSamplerDescriptor *descriptor) RETURNS_RETAINED;
static id ktaNewTwin(id device, MTLSamplerDescriptor *descriptor, __unsafe_unretained id sampler) {  // item 117: the same sampler with the switch
    id twin = ktaOrigNewSampler(device, sel_registerName("newSamplerStateWithDescriptor:"), descriptor);
    uint32_t *object = twin && twin != sampler ? *(uint32_t *const *)((const uint8_t *)(__bridge const void *)twin + ktaSamplerAt) : NULL;
    if (!object) return nil;
    object[4] |= kCompares;
    return twin;
}
// The app's sampler with the switch; one that never passes, as most that don't compare say, has the same one as all others
static id ktaTwin(__unsafe_unretained id sampler) {
    id twin = objc_getAssociatedObject(sampler, kKTATwinKey);
    if (twin || !sampler) return twin;
    id device = [(id<MTLSamplerState>)sampler device];
    @synchronized(device) {
        twin = objc_getAssociatedObject(device, kKTATwinKey);
        if (!twin) objc_setAssociatedObject(device, kKTATwinKey, twin = ktaNewTwin(device, [MTLSamplerDescriptor new], sampler), OBJC_ASSOCIATION_RETAIN);
    }
    return twin;
}
static id ktaNewSampler(id self, SEL _cmd, MTLSamplerDescriptor *descriptor) {
    id sampler = ktaOrigNewSampler(self, _cmd, descriptor);
    if (!descriptor.normalizedCoordinates && ktaIsPixelSampler(sampler)) ktaPixelTracking = YES;
    if (sampler && descriptor.compareFunction != MTLCompareFunctionNever)
        objc_setAssociatedObject(sampler, kKTATwinKey, ktaNewTwin(self, descriptor, sampler), OBJC_ASSOCIATION_RETAIN);
    return sampler;
}
static BOOL ktaDepthOrStencil(MTLPixelFormat f) {
    switch (f) {
        case MTLPixelFormatDepth16Unorm: case MTLPixelFormatDepth32Float: case MTLPixelFormatStencil8:
        case MTLPixelFormatDepth24Unorm_Stencil8: case MTLPixelFormatDepth32Float_Stencil8:
        case MTLPixelFormatX32_Stencil8: case MTLPixelFormatX24_Stencil8: return YES;
        default: return NO;
    }
}
static inline BOOL ktaIsHidden(KTAState s, int stage, NSUInteger index) { return s->hidden[stage] >> index & 1; }
static void ktaRecordBuffer(__unsafe_unretained id encoder, int stage, __unsafe_unretained id buffer, NSUInteger offset, NSUInteger index) {
    if (index >= 31) return;
    KTAState s = ktaState(encoder);
    if (s->buffers[stage][index] != (__bridge const void *)buffer) ktaKeep(&s->buffers[stage][index], buffer);
    s->bufferCount[stage] = MAX(s->bufferCount[stage], index + 1);
    s->offsets[stage][index] = offset;
    s->bytes[stage][index].length = 0;
    if (ktaIsHidden(s, stage, index)) s->bound = NO;
}
static BOOL ktaRecordOffset(__unsafe_unretained id encoder, int stage, NSUInteger offset, NSUInteger index) {  // NO: not for the driver
    if (index >= 31) return YES;
    KTAState s = ktaState(encoder);
    s->offsets[stage][index] = offset;
    return !(s->bound && ktaIsHidden(s, stage, index));  // the driver has ours there now; the app's goes back with this offset
}
static void ktaRecordBytes(__unsafe_unretained id encoder, int stage, const void *data, NSUInteger length, NSUInteger index) {
    if (index >= 31) return;
    KTAState s = ktaState(encoder);
    KTABytes *bytes = &s->bytes[stage][index];
    if (s->buffers[stage][index]) ktaKeep(&s->buffers[stage][index], nil);
    s->bufferCount[stage] = MAX(s->bufferCount[stage], index + 1);
    if (ktaIsHidden(s, stage, index)) s->bound = NO;
    bytes->length = 0;
    if (!data || length > 4096) return;  // Metal's limit
    if (length > bytes->room) {
        free(bytes->data);
        bytes->data = malloc(length);
        bytes->room = bytes->data ? length : 0;
        if (!bytes->data) return;
    }
    memcpy(bytes->data, data, length);
    bytes->length = length;
}
static void ktaRecordTexture(__unsafe_unretained id encoder, int stage, __unsafe_unretained id texture, NSUInteger index) {
    if (index >= kKTATextures) return;
    KTAState s = ktaState(encoder);
    s->flat[stage][index / 32] &= ~(1u << (index % 32));  // the driver gets the texture itself now
    s->pixelsDue = YES;
    if (s->textures[stage][index] == (__bridge const void *)texture) return;
    ktaKeep(&s->textures[stage][index], texture);
    s->textureCount[stage] = MAX(s->textureCount[stage], index + 1);
    uint32_t *word = &s->depth[stage][index / 32], bit = 1u << (index % 32);
    const uint32_t now = texture && ktaDepthOrStencil([(id<MTLTexture>)texture pixelFormat]) ? *word | bit : *word & ~bit;
    if (now != *word || s->atomics) s->bound = NO;
    *word = now;
}
// Item 103 needs less: the driver knows what is bound, so an encoder has nothing to remember until such a pipeline or sampler comes.
static void ktaPixelTexture(__unsafe_unretained id encoder, int stage, NSUInteger index) {
    KTAState s = nvState(encoder)->bindings;
    if (!s || index >= kKTATextures) return;
    s->flat[stage][index / 32] &= ~(1u << (index % 32));
    if (s->textures[stage][index]) ktaKeep(&s->textures[stage][index], nil);
    s->pixelsDue = YES;
}
static void ktaTwinPipeline(__unsafe_unretained id encoder, __unsafe_unretained id pipeline) {  // item 117
    const uint64_t hidden = [objc_getAssociatedObject(pipeline, kKTAHiddenSamplersKey) unsignedLongLongValue];
    if (!hidden && !nvState(encoder)->bindings) return;
    KTAState s = ktaState(encoder);
    for (int stage = 0; stage < 3; stage++) {
        const uint16_t now = (uint16_t)(hidden >> 16 * stage);
        if (now != s->hiddenSamplers[stage]) s->twinsDue = YES;
        s->hiddenSamplers[stage] = now;
    }
}
static void ktaPixelPipeline(__unsafe_unretained id encoder, __unsafe_unretained id pipeline) {
    NVEncoderState state = nvState(encoder);
    if (state->pipeline == (__bridge const void *)pipeline) return;
    state->pipeline = (__bridge const void *)pipeline;
    NSData *pairs = objc_getAssociatedObject(pipeline, kKTAPixelPairsKey);
    if (!pairs && !state->bindings) return;
    KTAState s = ktaState(encoder);
    s->pipeline = pipeline;
    s->pixelPairs = pairs;
    s->pixelsDue = s->pipelineChanged = YES;
}
static void ktaRecordSampler(__unsafe_unretained id encoder, int stage, __unsafe_unretained id sampler, NSUInteger index) {
    if (index >= 16) return;
    NVEncoderState state = nvState(encoder);
    const uint16_t bit = (uint16_t)(1 << index);
    const BOOL isPixel = ktaIsPixelSampler(sampler);
    if (isPixel == (state->bindings && state->bindings->pixelSamplers[stage] & bit)) return;
    KTAState s = ktaState(encoder);
    s->pixelSamplers[stage] ^= bit;
    if (!s->pipeline) s->pipeline = (__bridge id)state->pipeline;
    s->pixelsDue = YES;
}
static void ktaRecordAppSampler(__unsafe_unretained id encoder, int stage, __unsafe_unretained id sampler, float low, float high, BOOL isClamped, NSUInteger index) {  // item 117
    if (index >= kKTASamplers) return;
    KTAState s = ktaState(encoder);
    if (!s->samplers && !(s->samplers = calloc(3 * kKTASamplers, sizeof *s->samplers))) return;
    struct KTASampler *slot = &s->samplers[stage * kKTASamplers + index];
    if (slot->sampler != (__bridge const void *)sampler) ktaKeep(&slot->sampler, sampler);
    slot->low = low, slot->high = high, slot->isClamped = isClamped;
    s->twinsDue = YES;
}
typedef void (*KTASetSamplerIMP)(id, SEL, id, NSUInteger);
typedef void (*KTASetSamplersIMP)(id, SEL, const id __unsafe_unretained *, NSRange);
typedef void (*KTASetSamplerLodIMP)(id, SEL, id, float, float, NSUInteger);
typedef void (*KTASetSamplersLodIMP)(id, SEL, const id __unsafe_unretained *, const float *, const float *, NSRange);
static KTASetSamplerIMP ktaOrigSetSampler[3];
static KTASetSamplersIMP ktaOrigSetSamplers[3];
static KTASetSamplerLodIMP ktaOrigSetSamplerLod[3];
static KTASetSamplersLodIMP ktaOrigSetSamplersLod[3];
#define KTA_SAMPLER_HOOKS(name, stage)                                                                                  \
    static void ktaSetSampler##name(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id sampler, NSUInteger index) {               \
        if (ktaPixelTracking) ktaRecordSampler(self, stage, sampler, index);                                                  \
        if (ktaTwinTracking) ktaRecordAppSampler(self, stage, sampler, 0, 0, NO, index);                                 \
        NVO(ktaOrigSetSampler[stage])(self, _cmd, sampler, index);                                                       \
    }                                                                                                                    \
    static void ktaSetSamplers##name(__unsafe_unretained id self, SEL _cmd, const id __unsafe_unretained *samplers, NSRange range) {         \
        for (NSUInteger i = 0; ktaPixelTracking && i < range.length; i++) ktaRecordSampler(self, stage, samplers[i], range.location + i); \
        for (NSUInteger i = 0; ktaTwinTracking && i < range.length; i++) ktaRecordAppSampler(self, stage, samplers[i], 0, 0, NO, range.location + i); \
        NVO(ktaOrigSetSamplers[stage])(self, _cmd, samplers, range);                                                     \
    }                                                                                                                    \
    static void ktaSetSamplerLod##name(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id sampler, float low, float high,         \
                                       NSUInteger index) {                                                               \
        if (ktaPixelTracking) ktaRecordSampler(self, stage, sampler, index);                                                  \
        if (ktaTwinTracking) ktaRecordAppSampler(self, stage, sampler, low, high, YES, index);                           \
        NVO(ktaOrigSetSamplerLod[stage])(self, _cmd, sampler, low, high, index);                                         \
    }                                                                                                                    \
    static void ktaSetSamplersLod##name(__unsafe_unretained id self, SEL _cmd, const id __unsafe_unretained *samplers, const float *low,     \
                                        const float *high, NSRange range) {                                              \
        for (NSUInteger i = 0; ktaPixelTracking && i < range.length; i++) ktaRecordSampler(self, stage, samplers[i], range.location + i); \
        for (NSUInteger i = 0; ktaTwinTracking && i < range.length; i++) ktaRecordAppSampler(self, stage, samplers[i], low[i], high[i], YES, range.location + i); \
        NVO(ktaOrigSetSamplersLod[stage])(self, _cmd, samplers, low, high, range);                                       \
    }
KTA_SAMPLER_HOOKS(Vertex, 0)
KTA_SAMPLER_HOOKS(Fragment, 1)
KTA_SAMPLER_HOOKS(Compute, 2)
#define KTA_STAGE_HOOKS(name, stage)                                                                                    \
    static void ktaSetBuffer##name(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id buffer, NSUInteger offset, NSUInteger index) {                  \
        if (ktaTracking) ktaRecordBuffer(self, stage, buffer, offset, index);                                            \
        NVO(ktaOrigSetBuffer[stage])(self, _cmd, buffer, offset, index);                                                      \
    }                                                                                                                    \
    static void ktaSetOffset##name(__unsafe_unretained id self, SEL _cmd, NSUInteger offset, NSUInteger index) {                             \
        if (ktaTracking && !ktaRecordOffset(self, stage, offset, index)) return;                                         \
        NVO(ktaOrigSetOffset[stage])(self, _cmd, offset, index);                                                              \
    }                                                                                                                    \
    static void ktaSetBuffers##name(__unsafe_unretained id self, SEL _cmd, const id __unsafe_unretained *buffers, const NSUInteger *offsets, \
                                    NSRange range) {                                                                     \
        for (NSUInteger i = 0; ktaTracking && i < range.length; i++)                                                     \
            ktaRecordBuffer(self, stage, buffers[i], offsets[i], range.location + i);                                    \
        NVO(ktaOrigSetBuffers[stage])(self, _cmd, buffers, offsets, range);                                                   \
    }                                                                                                                    \
    static void ktaSetBytes##name(__unsafe_unretained id self, SEL _cmd, const void *bytes, NSUInteger length, NSUInteger index) {           \
        if (ktaTracking) ktaRecordBytes(self, stage, bytes, length, index);                                              \
        NVO(ktaOrigSetBytes[stage])(self, _cmd, bytes, length, index);                                                        \
    }                                                                                                                    \
    static void ktaSetTexture##name(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id texture, NSUInteger index) {                                   \
        if (ktaTracking) ktaRecordTexture(self, stage, texture, index);                                                  \
        else if (ktaPixelTracking) ktaPixelTexture(self, stage, index);                                                  \
        NVO(ktaOrigSetTexture[stage])(self, _cmd, texture, index);                                                            \
    }                                                                                                                    \
    static void ktaSetTextures##name(__unsafe_unretained id self, SEL _cmd, const id __unsafe_unretained *textures, NSRange range) {         \
        for (NSUInteger i = 0; ktaTracking && i < range.length; i++) ktaRecordTexture(self, stage, textures[i], range.location + i); \
        for (NSUInteger i = 0; !ktaTracking && ktaPixelTracking && i < range.length; i++) ktaPixelTexture(self, stage, range.location + i); \
        NVO(ktaOrigSetTextures[stage])(self, _cmd, textures, range);                                                          \
    }
KTA_STAGE_HOOKS(Vertex, 0)
KTA_STAGE_HOOKS(Fragment, 1)
KTA_STAGE_HOOKS(Compute, 2)
static id<MTLBuffer> ktaDummy(id<MTLDevice> device) {  // zeros: no magic
    return ktaDeviceObject(device, kKTADummyKey, ^id {
        id<MTLBuffer> d = [device newBufferWithLength:256 options:MTLResourceStorageModeManaged];
        memset(d.contents, 0, 256);
        [d didModifyRange:NSMakeRange(0, 256)];
        return d;
    });
}
// The views that items 101 and 103 need of the app's textures, made once for each texture that a command buffer's encoders need them for, until
// it's done. (A texture can't keep them itself: each view keeps its texture.)
NAMED_FOR_DRIVER("KeplerTextureViews")
@interface KeplerTextureViews : NSObject {
  @public
    os_unfair_lock lock;  // a precaution: a parallel encoder's encoders have a command buffer each, which lives until the real one is done
    NSMapTable<id<MTLTexture>, NSData *> *records;        // item 101: the handles of the views
    NSMutableArray<id<MTLTexture>> *views;
    NSMapTable<id<MTLTexture>, id<MTLTexture>> *flat;     // item 103
}
@end
@implementation KeplerTextureViews
@end
static KeplerTextureViews *ktaTextureViewsOf(id<MTLCommandBuffer> commandBuffer) {
    static const void *kKey = &kKey;
    return ktaDeviceObject(commandBuffer, kKey, ^id {
        const NSPointerFunctionsOptions byAddress = NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality;
        KeplerTextureViews *all = [KeplerTextureViews new];
        all->lock = OS_UNFAIR_LOCK_INIT;
        all->records = [NSMapTable mapTableWithKeyOptions:byAddress valueOptions:NSPointerFunctionsStrongMemory];
        all->views = [NSMutableArray array];
        all->flat = [NSMapTable mapTableWithKeyOptions:byAddress valueOptions:NSPointerFunctionsStrongMemory];
        [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {  // the app may keep the command buffer
            os_unfair_lock_lock(&all->lock);
            [all->records removeAllObjects];
            [all->views removeAllObjects];
            [all->flat removeAllObjects];
            os_unfair_lock_unlock(&all->lock);
        }];
        return all;
    });
}
// The record of a texture: how many levels it has and the handles of views of those above 0
static const uint32_t *ktaLevelRecord(__unsafe_unretained id encoder, KTAState s, __unsafe_unretained id<MTLTexture> texture) {
    for (int i = 0; i < kLevelRecords; i++)
        if (s->levels[i].texture == (__bridge const void *)texture) return s->levels[i].record;
    const unsigned slot = s->nextLevels++ % kLevelRecords;
    uint32_t *record = s->levels[slot].record;
    ktaKeep(&s->levels[slot].texture, texture);
    memset(record, 0, sizeof s->levels[slot].record);
    const NSUInteger levels = MIN(texture.mipmapLevelCount, (NSUInteger)(kLevelWords - 1));
    const MTLTextureType type = texture.textureType;
    const BOOL isCube = type == MTLTextureTypeCube || type == MTLTextureTypeCubeArray;
    record[0] = 1;
    record[kTextureUnitWord] = ktaReadFormats && !ktaReadsRaw(texture);
    if (levels < 2 || !ktaLevelViews) return record;
    if (!(type == MTLTextureType2D || type == MTLTextureType2DArray || type == MTLTextureType3D || isCube)) return record;
    KeplerTextureViews *all = ktaTextureViewsOf(((id (*)(id, SEL))objc_msgSend)(encoder, @selector(commandBuffer)));
    os_unfair_lock_lock(&all->lock);
    NSData *known = [all->records objectForKey:texture];
    if (known) memcpy(record, known.bytes, sizeof s->levels[slot].record);
    for (NSUInteger level = 1; !known && level < levels; level++) {
        id<MTLTexture> view = [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:type levels:NSMakeRange(level, 1)
                                                              slices:NSMakeRange(0, texture.arrayLength * (isCube ? 6 : 1))];
        if (!view) break;
        [all->views addObject:view];
        if (@available(macOS 13.0, *)) {
            const MTLResourceID handle = view.gpuResourceID;
            memcpy(&record[level], &handle, sizeof record[level]);  // the index, in the lower half
        }
        if (!record[level]) break;
        record[0] = (uint32_t)level + 1;
    }
    if (!known) [all->records setObject:[NSData dataWithBytes:record length:sizeof s->levels[slot].record] forKey:texture];
    os_unfair_lock_unlock(&all->lock);
    return record;
}
static void ktaBindLevels(__unsafe_unretained id encoder, KTAState s, int stage, int highest, const uint32_t *written, int hidden) {
    uint32_t table[kLevelTextures][kLevelWords];
    memset(table, 0, (size_t)(highest + 1) * sizeof table[0]);
    uint32_t units = 0;  // a bit for each texture from n on whose last word is 1, for arrays: above the number of levels
    for (int n = highest; n >= 0; n--) {
        if (s->textures[stage][n] && written[n / 32] & 1u << (n % 32)) memcpy(table[n], ktaLevelRecord(encoder, s, (__bridge id)s->textures[stage][n]), sizeof table[n]);
        units = (units << 1 | table[n][kTextureUnitWord]) & 0x7FFFFFF;  // no word is 0xFFFFFFFF, where the adapter's store would run
        table[n][0] |= units << kLevelCountBits;
    }
    NVOR(ktaOrigSetBytes[stage], encoder)(encoder, ktaSetBytesSel[stage], table, (NSUInteger)(highest + 1) * sizeof table[0], hidden);
}
// A shader's atomics on a tiled texture don't name it, so the driver has to be told that it's written: synchronizeResource: did nothing
static void ktaDeclareWritten(__unsafe_unretained id encoder, int stage, id<MTLTexture> texture) {
    const int kind = stage == 2;
    if (ktaOrigUse[kind] && ktaIsTiledAtomic(texture)) NVOR(ktaOrigUse[kind], encoder)(encoder, @selector(useResource:usage:), texture, MTLResourceUsageRead | MTLResourceUsageWrite);
}
// 112. An array of textures has a description for each element, in a table. (i130)
static void ktaBindArray(__unsafe_unretained id encoder, KTAState s, int stage, int first, int count, int hidden) {
    enum { kWords = 12 };  // as in the adapter
    uint32_t table[kKTAArrayMost][kWords] = {{0}};
    for (int n = 0; n < count && first + n < kKTATextures; n++) {
        id<MTLTexture> texture = (__bridge id)s->textures[stage][first + n];
        id<MTLBuffer> buffer = texture ? ktaBacking(texture) : nil;
        if (!buffer) continue;
        ktaDeclareWritten(encoder, stage, texture);
        if (nvDescribeTiles(texture, table[n])) continue;
        NSUInteger level = 0, layer = 0;
        id<MTLTexture> root = viewedTexture(texture, &level, &layer);
        if (@available(macOS 13.0, *)) {
            const uint64_t texels = buffer.gpuAddress + root.bufferOffset;
            table[n][0] = 0x4354564E;  // "NVTC": in rows
            table[n][1] = (uint32_t)root.bufferBytesPerRow / 4, table[n][2] = (uint32_t)root.width, table[n][3] = (uint32_t)root.height;
            table[n][kTiledAddress] = (uint32_t)texels, table[n][kTiledAddressHigh] = (uint32_t)(texels >> 32);
        }
    }
    NVOR(ktaOrigSetBytes[stage], encoder)(encoder, ktaSetBytesSel[stage], table, (NSUInteger)count * sizeof table[0], hidden);
}
// Binds the depth masks, the tables of levels, and each atomic-capable texture's buffer, at their hidden indices
static void ktaBind(__unsafe_unretained id encoder, KTAState s) {
    const KTABinding *b = s->bindings.bytes;
    for (NSUInteger k = 0; k < s->bindings.length / sizeof(KTABinding); k++) {
        const int st = b[k].stage, h = b[k].hidden;
        if (b[k].texture == kKTADepthMask) {
            NVOR(ktaOrigSetBytes[st], encoder)(encoder, ktaSetBytesSel[st], s->depth[st], sizeof s->depth[st], h);
            continue;
        }
        if (b[k].texture >= kKTALevelTable) {
            ktaBindLevels(encoder, s, st, b[k].texture - kKTALevelTable, b[k].written, h);
            continue;
        }
        if (b[k].texture >= kKTAArray) {
            const int array = b[k].texture - kKTAArray;
            ktaBindArray(encoder, s, st, array % 128, array / 128 + 1, h);
            continue;
        }
        id<MTLTexture> texture = b[k].texture < kKTATextures ? (__bridge id)s->textures[st][b[k].texture] : nil;  // (beyond: not tracked)
        id<MTLBuffer> buffer = ktaBacking(texture);
        const NSUInteger at = buffer ? ktaHeaderAt(buffer) : 0;
        if (buffer) ktaDeclareWritten(encoder, st, texture);
        else buffer = ktaDummy([encoder device]);
        if (buffer) NVOR(ktaOrigSetBuffer[st], encoder)(encoder, ktaSetBufferSel[st], buffer, at, h);
    }
    s->bound = YES;
}
// Item 103: where a level starts in a slice. Rows are whole 64 bytes, blocks are 8 << block rows high, at most as high as a level needs
static uint64_t ktaLevelStart(uint32_t width, uint32_t height, uint32_t texel, unsigned *block, unsigned level) {
    uint64_t start = 0;
    for (unsigned l = 0;; l++) {
        while (*block && (height + 7) / 8 <= 1u << (*block - 1)) --*block;
        if (l == level) return start;
        const uint64_t rows = 8ull << *block;
        start += (((uint64_t)width * texel + 63) & ~63ull) * ((height + rows - 1) & ~(rows - 1));
        width = MAX(width / 2, 1u);
        height = MAX(height / 2, 1u);
    }
}
// Its view of a texture's first level: nil where that stays the texture itself
enum { kHeaderAt = 0x130 };  // in the driver's object
static BOOL ktaHasLevels(__unsafe_unretained id texture) {  // the memory that it shows, not only itself
    const uint8_t *object = nvDriverObject(texture);
    return object && *(const uint32_t *)(object + kHeaderAt + 5 * 4) >> 28;
}
static id ktaFlatView(id<MTLTexture> texture) {
    enum { kRowBytesAt = 0x24, kSliceBytesAt = 0x198 };
    const MTLTextureType type = texture.textureType;
    if (!(type == MTLTextureType2D || type == MTLTextureType3D || (type == MTLTextureType2DArray && texture.arrayLength == 1))) return nil;
    const uint8_t *object = nvDriverObject(texture);
    if (!object || !origNVHeaderWrite) return nil;
    uint32_t header[8];
    memcpy(header, object + kHeaderAt, sizeof header);
    const unsigned levels = header[5] >> 28, first = header[7] & 15;
    if (!levels || first > levels) return nil;
    if (first) {
        NSUInteger level = 0, slice = 0;
        const uint8_t *root = nvDriverObject(viewedTexture(texture, &level, &slice));
        const uint32_t width = header[4] & 0xffff, height = header[5] & 0xffff;
        if (type == MTLTextureType3D || !root || !width || !height || level != first) return nil;
        const uint32_t row = *(const uint32_t *)(root + kRowBytesAt);
        const uint64_t whole = *(const uint64_t *)(root + kSliceBytesAt), blockBytes = 512ull << (header[2] >> 22 & 7);
        unsigned block = header[2] >> 22 & 7;
        const uint64_t end = row % width ? 0 : ktaLevelStart(width, height, row / width, &block, levels + 1);
        if (!end || (end != whole && (end + blockBytes - 1) / blockBytes * blockBytes != whole)) return nil;  // not laid out as we think (BC formats)
        block = header[2] >> 22 & 7;
        const uint64_t address = ((uint64_t)(header[2] & 0xff) << 32 | header[1]) + ktaLevelStart(width, height, row / width, &block, first);
        header[1] = (uint32_t)address;
        header[2] = (header[2] & ~(7u << 22 | 0xffu)) | block << 22 | (uint32_t)(address >> 32 & 0xff);
        header[4] = (header[4] & ~0xffffu) | MAX(width >> first, 1u);
        header[5] = (header[5] & ~0xffffu) | MAX(height >> first, 1u);
    }
    header[5] &= ~(15u << 28);
    header[7] &= ~0xffu;  // the first and last level it shows
    memcpy(nvPendingFlat.header, header, sizeof header);
    nvPendingFlat.pending = YES;
    id view = [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:type levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)];
    const BOOL isDone = !nvPendingFlat.pending;
    nvPendingFlat.pending = NO;
    const uint8_t *made = nvDriverObject(view);
    if (!isDone || !made || memcmp(made + kHeaderAt, header, sizeof header)) return nil;
    report("pixel coordinates: level %u of %lu bound without the others", first, (unsigned long)levels + 1);
    return view;
}
// What the driver has at an index: the texture, the app's samplers that go with it, and the number of the texture's record. NULL: not where we think.
typedef struct { const void *texture, *samplers; } KTABound;
static KTABound *ktaBoundAt(__unsafe_unretained id encoder, int stage, int index, uint32_t **number) {
    static const struct { uint16_t bound, number; } kAt[3] = {{0x2e80, 0x3680}, {0x38c0, 0x40c0}, {0x1000, 0x1800}};
    static ptrdiff_t render = -1, compute = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Ivar r = class_getInstanceVariable(objc_getClass("NVMTLRenderCommandEncoder_KEPLER_A"), "m_renderer");
        Ivar c = class_getInstanceVariable(objc_getClass("NVMTLComputeCommandEncoder_KEPLER_COMPUTE_A"), "m_compute");
        if (r) render = ivar_getOffset(r);
        if (c) compute = ivar_getOffset(c);
    });
    const ptrdiff_t at = stage == 2 ? compute : render;
    uint8_t *state = at < 0 ? NULL : *(uint8_t *const *)((const uint8_t *)(__bridge const void *)encoder + at);
    if (!state || malloc_size(state) < kAt[stage].number + 4 * kKTATextures) return NULL;
    *number = (uint32_t *)(state + kAt[stage].number + 4 * index);
    return (KTABound *)(state + kAt[stage].bound + 16 * index);
}
// Size queries have a number of their own for a texture, next to its samplers': that goes back to the texture itself, so they still see every level.
// Without the samplers that go with a texture, the driver writes only that one.
static void ktaKeepQueries(__unsafe_unretained id encoder, int stage, __unsafe_unretained id texture, __unsafe_unretained id view, int index) {
    enum { kNumberAt = 0x18 };  // in a texture's _res
    uint32_t *number = NULL;
    KTABound *bound = ktaBoundAt(encoder, stage, index, &number);
    const uint32_t flat = *(const uint32_t *)((const uint8_t *)(__bridge const void *)view + nvResourceOffset + kNumberAt);
    if (!bound || bound->texture != (__bridge const void *)view || *number != flat) return;
    const void *samplers = bound->samplers;
    bound->samplers = NULL;
    NVOR(ktaOrigSetTexture[stage], encoder)(encoder, ktaSetTextureSel[stage], texture, (NSUInteger)index);
    bound->samplers = samplers;
    *number = flat;
}
static id ktaFlatViewFor(__unsafe_unretained id encoder, KTAState s, __unsafe_unretained id<MTLTexture> texture) {
    int k = 0;
    while (k < 4 && s->views[k].texture != (__bridge const void *)texture) k++;
    if (k == 4) {
        k = s->nextView++ % 4;
        ktaKeep(&s->views[k].texture, texture);
        id view = nil;
        if (ktaHasLevels(texture)) {
            KeplerTextureViews *all = ktaTextureViewsOf(((id (*)(id, SEL))objc_msgSend)(encoder, @selector(commandBuffer)));
            os_unfair_lock_lock(&all->lock);
            view = [all->flat objectForKey:texture];
            if (!view && (view = ktaFlatView(texture))) [all->flat setObject:view forKey:texture];
            os_unfair_lock_unlock(&all->lock);
        }
        ktaKeep(&s->views[k].view, view);
    }
    return (__bridge id)s->views[k].view;
}
// The texture the app has at an index; bound before we kept track of them: from the driver
static id ktaAppTexture(__unsafe_unretained id encoder, KTAState s, int stage, int index) {
    if (!s->textures[stage][index] && !(s->flat[stage][index / 32] & 1u << (index % 32))) {
        uint32_t *number;
        const KTABound *bound = ktaBoundAt(encoder, stage, index, &number);
        if (bound && bound->texture) {
            ktaKeep(&s->textures[stage][index], (__bridge id)bound->texture);
            s->textureCount[stage] = MAX(s->textureCount[stage], (NSUInteger)index + 1);
        }
    }
    return (__bridge id)s->textures[stage][index];
}
static __attribute__((noinline)) void ktaBindFlat(__unsafe_unretained id encoder, KTAState s) {
    uint32_t wanted[3][kKTATextures / 32] = {{0}};
    if (s->pixelPairs || s->pixelSamplers[0] | s->pixelSamplers[1] | s->pixelSamplers[2]) {
        if (!s->pixelPairs && s->pipeline) {
            s->pixelPairs = objc_getAssociatedObject(s->pipeline, kKTAPixelPairsKey);
            if (!s->pixelPairs) {
                s->pixelPairs = ktaPixelPairs(s->pipeline, NULL, NULL);
                objc_setAssociatedObject(s->pipeline, kKTAPixelPairsKey, s->pixelPairs, OBJC_ASSOCIATION_RETAIN);
            }
        }
        const KTAPixelPairs *pairs = s->pixelPairs.bytes;
        for (NSUInteger i = 0; i < s->pixelPairs.length / sizeof *pairs; i++) {
            const int stage = pairs[i].stage, index = pairs[i].texture, own = pairs[i].ownAt;
            const uint16_t samplers = pairs[i].samplers;
            const uint16_t twins = (uint16_t)(s->pixelSamplers[stage] << kHiddenSampler) & s->hiddenSamplers[stage];  // item 117's
            const BOOL isForApp = samplers && !(samplers & ~(s->pixelSamplers[stage] | twins)) && !pairs[i].others;
            if (!own && !isForApp) continue;
            id texture = ktaAppTexture(encoder, s, stage, index);
            if (!texture) continue;
            id view = ktaFlatViewFor(encoder, s, texture);
            if (own) {
                ktaAppTexture(encoder, s, stage, own);  // to put it back
                NVOR(ktaOrigSetTexture[stage], encoder)(encoder, ktaSetTextureSel[stage], view ?: texture, (NSUInteger)own);
                wanted[stage][own / 32] |= 1u << (own % 32);
            }
            if (isForApp && view) {
                const uint32_t bit = 1u << (index % 32);
                if (!(s->flat[stage][index / 32] & bit) || s->pipelineChanged) {
                    NVOR(ktaOrigSetTexture[stage], encoder)(encoder, ktaSetTextureSel[stage], view, (NSUInteger)index);
                    ktaKeepQueries(encoder, stage, texture, view, index);
                }
                wanted[stage][index / 32] |= bit;
            }
        }
    }
    for (int stage = 0; stage < 3; stage++)
        for (int word = 0; word < kKTATextures / 32; word++) {
            for (uint32_t back = s->flat[stage][word] & ~wanted[stage][word]; back; back &= back - 1) {
                const int index = word * 32 + __builtin_ctz(back);
                NVOR(ktaOrigSetTexture[stage], encoder)(encoder, ktaSetTextureSel[stage], (__bridge id)s->textures[stage][index], (NSUInteger)index);
            }
            s->flat[stage][word] = wanted[stage][word];
        }
    s->pixelsDue = s->pipelineChanged = NO;
}
// Puts back what the app has bound at the hidden indices, for a pipeline that may use it
static void ktaRestore(__unsafe_unretained id encoder, KTAState s) {
    const KTABinding *b = s->bindings.bytes;
    for (NSUInteger k = 0; k < s->bindings.length / sizeof(KTABinding); k++) {
        const int st = b[k].stage, h = b[k].hidden;
        const KTABytes bytes = s->bytes[st][h];
        if (s->buffers[st][h]) NVOR(ktaOrigSetBuffer[st], encoder)(encoder, ktaSetBufferSel[st], (__bridge id)s->buffers[st][h], s->offsets[st][h], h);
        else if (bytes.length) NVOR(ktaOrigSetBytes[st], encoder)(encoder, ktaSetBytesSel[st], bytes.data, bytes.length, h);
    }
    s->bound = NO;
}
static void ktaRecordPipeline(__unsafe_unretained id encoder, __unsafe_unretained id pipeline) {
    KTAState s = ktaState(encoder);
    if (s->pipeline == pipeline) return;
    s->pipeline = pipeline;
    if (ktaPixelsOn) s->pixelPairs = objc_getAssociatedObject(pipeline, kKTAPixelPairsKey);
    s->pixelsDue = s->pipelineChanged = ktaPixelsOn;
    NSData *bindings = objc_getAssociatedObject(pipeline, kKTABindingsKey);
    if (bindings == s->bindings || [bindings isEqualToData:s->bindings]) return;  // the same indices: what is bound stays right
    if (s->bound) ktaRestore(encoder, s);
    s->bindings = bindings;
    s->atomics = NO;
    memset(s->hidden, 0, sizeof s->hidden);
    const KTABinding *b = bindings.bytes;
    for (NSUInteger k = 0; k < bindings.length / sizeof(KTABinding); k++) {
        s->hidden[b[k].stage] |= 1u << b[k].hidden;
        s->atomics |= b[k].texture != kKTADepthMask;
    }
}
static void ktaSetRenderPipeline(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id pipeline) {
    if (ktaTracking) ktaRecordPipeline(self, pipeline);
    else if (ktaPixelTracking) ktaPixelPipeline(self, pipeline);
    if (ktaTwinTracking) ktaTwinPipeline(self, pipeline);
    NVO(ktaOrigSetRenderPipeline)(self, _cmd, pipeline);
}
static void ktaSetComputePipeline(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id pipeline) {
    if (ktaTracking) ktaRecordPipeline(self, pipeline);
    else if (ktaPixelTracking) ktaPixelPipeline(self, pipeline);
    if (ktaTwinTracking) ktaTwinPipeline(self, pipeline);
    NVO(ktaOrigSetComputePipeline)(self, _cmd, pipeline);
}
// tessellated draws (n60)
static const char kDrawPatches[] = "drawPatches:patchStart:patchCount:patchIndexBuffer:patchIndexBufferOffset:instanceCount:baseInstance:",
    kDrawPatchesIndirect[] = "drawPatches:patchIndexBuffer:patchIndexBufferOffset:indirectBuffer:indirectBufferOffset:",
    kDrawIndexedPatches[] = "drawIndexedPatches:patchStart:patchCount:patchIndexBuffer:patchIndexBufferOffset:controlPointIndexBuffer:"
                            "controlPointIndexBufferOffset:instanceCount:baseInstance:",
    kDrawIndexedPatchesIndirect[] = "drawIndexedPatches:patchIndexBuffer:patchIndexBufferOffset:controlPointIndexBuffer:"
                                    "controlPointIndexBufferOffset:indirectBuffer:indirectBufferOffset:";
static const char *const kSetSampler[3] = {"setVertexSamplerState:atIndex:", "setFragmentSamplerState:atIndex:", "setSamplerState:atIndex:"};
static const char *const kSetSamplerLod[3] = {"setVertexSamplerState:lodMinClamp:lodMaxClamp:atIndex:", "setFragmentSamplerState:lodMinClamp:lodMaxClamp:atIndex:",
                                              "setSamplerState:lodMinClamp:lodMaxClamp:atIndex:"};
static __attribute__((noinline)) void ktaBindTwins(__unsafe_unretained id encoder, KTAState s) {  // item 117
    for (int stage = 0; s->samplers && stage < 3; stage++) {
        for (uint32_t due = s->hiddenSamplers[stage] | s->twins[stage]; due; due &= due - 1) {
            const int index = __builtin_ctz(due);
            const BOOL isHidden = s->hiddenSamplers[stage] >> index & 1;  // else what the app has there goes back
            const struct KTASampler *app = &s->samplers[stage * kKTASamplers + index - (isHidden ? kHiddenSampler : 0)];
            id sampler = (__bridge id)app->sampler;
            if (isHidden) sampler = ktaTwin(sampler) ?: sampler;
            if (!sampler) continue;
            if (app->isClamped) NVOR(ktaOrigSetSamplerLod[stage], encoder)(encoder, sel_registerName(kSetSamplerLod[stage]), sampler, app->low, app->high, (NSUInteger)index);
            else NVOR(ktaOrigSetSampler[stage], encoder)(encoder, sel_registerName(kSetSampler[stage]), sampler, (NSUInteger)index);
        }
        s->twins[stage] = s->hiddenSamplers[stage];
    }
    s->twinsDue = NO;
}
static inline void ktaBeforeDraw(__unsafe_unretained id encoder) {
    if (!ktaTracking && !ktaPixelTracking) return;
    KTAState s = nvState(encoder)->bindings;
    if (!s) return;
    if (s->bindings && !s->bound) ktaBind(encoder, s);
    if (s->pixelsDue) ktaBindFlat(encoder, s);
    if (s->twinsDue) ktaBindTwins(encoder, s);
}
#define KTA_DRAW(name, params, args)                                                                                    \
    typedef void (*KTADraw##name##IMP) params;                                                                           \
    static KTADraw##name##IMP ktaOrigDraw##name;                                                                         \
    static void ktaDraw##name params {                                                                                  \
        ktaBeforeDraw(self);                                                                                             \
        NVO(ktaOrigDraw##name) args;                                                                                     \
    }
KTA_DRAW(P, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger s, NSUInteger c), (self, _cmd, t, s, c))
KTA_DRAW(PI, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger s, NSUInteger c, NSUInteger i), (self, _cmd, t, s, c, i))
KTA_DRAW(PIB, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger s, NSUInteger c, NSUInteger i, NSUInteger b), (self, _cmd, t, s, c, i, b))
KTA_DRAW(PInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, __unsafe_unretained id ib, NSUInteger o), (self, _cmd, t, ib, o))
KTA_DRAW(X, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger c, NSUInteger it, __unsafe_unretained id ib, NSUInteger io), (self, _cmd, t, c, it, ib, io))
KTA_DRAW(XI, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger c, NSUInteger it, __unsafe_unretained id ib, NSUInteger io, NSUInteger i), (self, _cmd, t, c, it, ib, io, i))
KTA_DRAW(XIB, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger c, NSUInteger it, __unsafe_unretained id ib, NSUInteger io, NSUInteger i, NSInteger bv, NSUInteger bi),
         (self, _cmd, t, c, it, ib, io, i, bv, bi))
KTA_DRAW(XInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger it, __unsafe_unretained id ib, NSUInteger io, __unsafe_unretained id indirect, NSUInteger o), (self, _cmd, t, it, ib, io, indirect, o))
KTA_DRAW(Pa, (__unsafe_unretained id self, SEL _cmd, NSUInteger n, NSUInteger s, NSUInteger c, __unsafe_unretained id pb, NSUInteger po, NSUInteger i, NSUInteger b), (self, _cmd, n, s, c, pb, po, i, b))
KTA_DRAW(PaInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger n, __unsafe_unretained id pb, NSUInteger po, __unsafe_unretained id indirect, NSUInteger o), (self, _cmd, n, pb, po, indirect, o))
KTA_DRAW(XPa, (__unsafe_unretained id self, SEL _cmd, NSUInteger n, NSUInteger s, NSUInteger c, __unsafe_unretained id pb, NSUInteger po, __unsafe_unretained id ib, NSUInteger io, NSUInteger i, NSUInteger b),
         (self, _cmd, n, s, c, pb, po, ib, io, i, b))
KTA_DRAW(XPaInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger n, __unsafe_unretained id pb, NSUInteger po, __unsafe_unretained id ib, NSUInteger io, __unsafe_unretained id indirect, NSUInteger o),
         (self, _cmd, n, pb, po, ib, io, indirect, o))
KTA_DRAW(DG, (__unsafe_unretained id self, SEL _cmd, MTLSize g, MTLSize t), (self, _cmd, g, t))
KTA_DRAW(DT, (__unsafe_unretained id self, SEL _cmd, MTLSize g, MTLSize t), (self, _cmd, g, t))
KTA_DRAW(DInd, (__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id indirect, NSUInteger o, MTLSize t), (self, _cmd, indirect, o, t))

// 62. Kepler's sampler returns depth as (d, d, d, d) and stencil as (s, s, s, s), where OpenGL ES wants (d, 0, 0, 1);
// ANGLE fixes that with swizzled views, only on Mac2, and this driver's come out empty. In ANGLE's shaders the Kepler
// adapter (NVAIR_DEPTH_CHANNELS) makes each sample or read of texture argument n (x, 0, 0, 1) when bit n of a mask is
// set, at the hidden buffer index after item 58's (worked out here the same way); the mask a draw sees has a bit
// per depth or stencil texture bound. Test: n11 on the GTX 770.
static void keplerPixelCoordinates(const char *const stageClass[3]) {  // item 103
    static const char *const kNewSampler = "newSamplerStateWithDescriptor:", *const kStage[3] = {"Vertex", "Fragment", ""};
    static const char *const kForm[4] = {"set%sSamplerState:atIndex:", "set%sSamplerStates:withRange:", "set%sSamplerState:lodMinClamp:lodMaxClamp:atIndex:",
                                         "set%sSamplerStates:lodMinClamps:lodMaxClamps:withRange:"};
    char selector[3][4][96];
    Ivar object = class_getInstanceVariable(objc_getClass("NVMTLSamplerState"), "_sampler");
    if (switchedOff("LEGACY_METAL_KEPLER_PIXEL_COORDINATES") || !origNVHeaderWrite || !object || !definesMethod("NVMTLDevice", kNewSampler)) return;
    for (int st = 0; st < 3; st++)
        for (int form = 0; form < 4; form++) {
            snprintf(selector[st][form], sizeof selector[st][form], kForm[form], kStage[st]);
            if (!definesMethod(stageClass[st], selector[st][form])) return;
        }
    const IMP hooks[3][4] = {{(IMP)ktaSetSamplerVertex, (IMP)ktaSetSamplersVertex, (IMP)ktaSetSamplerLodVertex, (IMP)ktaSetSamplersLodVertex},
                             {(IMP)ktaSetSamplerFragment, (IMP)ktaSetSamplersFragment, (IMP)ktaSetSamplerLodFragment, (IMP)ktaSetSamplersLodFragment},
                             {(IMP)ktaSetSamplerCompute, (IMP)ktaSetSamplersCompute, (IMP)ktaSetSamplerLodCompute, (IMP)ktaSetSamplersLodCompute}};
    for (int st = 0; st < 3; st++) {
        IMP *const originals[4] = {(IMP *)&ktaOrigSetSampler[st], (IMP *)&ktaOrigSetSamplers[st], (IMP *)&ktaOrigSetSamplerLod[st], (IMP *)&ktaOrigSetSamplersLod[st]};
        for (int form = 0; form < 4; form++) *originals[form] = keplerSwizzle(stageClass[st], selector[st][form], hooks[st][form]);
    }
    ktaSamplerAt = ivar_getOffset(object);
    ktaOrigNewSampler = (KTANewSamplerIMP)replaceMethod("NVMTLDevice", kNewSampler, (IMP)ktaNewSampler);
    ktaPixelsOn = YES;
    report("samplers with pixel coordinates on textures with mip levels: installed");
}
static void keplerTextureAtomics(void) {
    static BOOL done;
    static const char *const kDevice = "NVMTLDevice", *const kRender = "NVMTLRenderCommandEncoder_KEPLER_A",
                             *const kCompute = "NVMTLComputeCommandEncoder_KEPLER_COMPUTE_A";
    if (done || switchedOff("LEGACY_METAL_KEPLER_TEXTURE_ATOMICS") || !definesMethod(kDevice, "newTextureWithDescriptor:")) return;
    const char *const stageClass[3] = {kRender, kRender, kCompute};
    const char *const setBuffer[3] = {"setVertexBuffer:offset:atIndex:", "setFragmentBuffer:offset:atIndex:", "setBuffer:offset:atIndex:"};
    const char *const setOffset[3] = {"setVertexBufferOffset:atIndex:", "setFragmentBufferOffset:atIndex:", "setBufferOffset:atIndex:"};
    const char *const setBuffers[3] = {"setVertexBuffers:offsets:withRange:", "setFragmentBuffers:offsets:withRange:", "setBuffers:offsets:withRange:"};
    const char *const setBytes[3] = {"setVertexBytes:length:atIndex:", "setFragmentBytes:length:atIndex:", "setBytes:length:atIndex:"};
    const char *const setTexture[3] = {"setVertexTexture:atIndex:", "setFragmentTexture:atIndex:", "setTexture:atIndex:"};
    const char *const setTextures[3] = {"setVertexTextures:withRange:", "setFragmentTextures:withRange:", "setTextures:withRange:"};
    for (int st = 0; st < 3; st++)
        if (!definesMethod(stageClass[st], setBuffer[st]) || !definesMethod(stageClass[st], setOffset[st]) ||
            !definesMethod(stageClass[st], setBuffers[st]) || !definesMethod(stageClass[st], setBytes[st]) ||
            !definesMethod(stageClass[st], setTexture[st]) || !definesMethod(stageClass[st], setTextures[st]))
            return;  // not the Kepler driver these hooks know
    if (!definesMethod(kRender, "setRenderPipelineState:") || !definesMethod(kCompute, "setComputePipelineState:")) return;
    done = YES;
    ktaDepthChannels = !switchedOff("LEGACY_METAL_KEPLER_DEPTH_CHANNELS");  // item 62 rides on these hooks
    const IMP bufferHooks[3] = {(IMP)ktaSetBufferVertex, (IMP)ktaSetBufferFragment, (IMP)ktaSetBufferCompute};
    const IMP offsetHooks[3] = {(IMP)ktaSetOffsetVertex, (IMP)ktaSetOffsetFragment, (IMP)ktaSetOffsetCompute};
    const IMP buffersHooks[3] = {(IMP)ktaSetBuffersVertex, (IMP)ktaSetBuffersFragment, (IMP)ktaSetBuffersCompute};
    const IMP bytesHooks[3] = {(IMP)ktaSetBytesVertex, (IMP)ktaSetBytesFragment, (IMP)ktaSetBytesCompute};
    const IMP textureHooks[3] = {(IMP)ktaSetTextureVertex, (IMP)ktaSetTextureFragment, (IMP)ktaSetTextureCompute};
    const IMP texturesHooks[3] = {(IMP)ktaSetTexturesVertex, (IMP)ktaSetTexturesFragment, (IMP)ktaSetTexturesCompute};
    for (int st = 0; st < 3; st++) {
        ktaSetBufferSel[st] = sel_registerName(setBuffer[st]);
        ktaSetBytesSel[st] = sel_registerName(setBytes[st]);
        ktaSetTextureSel[st] = sel_registerName(setTexture[st]);
        ktaOrigSetBuffer[st] = (ABSetBufferIMP)keplerSwizzle(stageClass[st], setBuffer[st], bufferHooks[st]);
        ktaOrigSetOffset[st] = (ABSetOffsetIMP)keplerSwizzle(stageClass[st], setOffset[st], offsetHooks[st]);
        ktaOrigSetBuffers[st] = (ABSetBuffersIMP)keplerSwizzle(stageClass[st], setBuffers[st], buffersHooks[st]);
        ktaOrigSetBytes[st] = (ABSetBytesIMP)keplerSwizzle(stageClass[st], setBytes[st], bytesHooks[st]);
        ktaOrigSetTexture[st] = (KTASetTextureIMP)keplerSwizzle(stageClass[st], setTexture[st], textureHooks[st]);
        ktaOrigSetTextures[st] = (KTASetTexturesIMP)keplerSwizzle(stageClass[st], setTextures[st], texturesHooks[st]);
    }
    keplerPixelCoordinates(stageClass);
    keplerDescriptionsUsed(kRender, kCompute);
    ktaOrigSetRenderPipeline = (ABSetPipelineIMP)keplerSwizzle(kRender, "setRenderPipelineState:", (IMP)ktaSetRenderPipeline);
    ktaOrigSetComputePipeline = (ABSetPipelineIMP)keplerSwizzle(kCompute, "setComputePipelineState:", (IMP)ktaSetComputePipeline);
    const struct { const char *cls, *sel; IMP imp; IMP *orig; } draws[] = {
        {kRender, "drawPrimitives:vertexStart:vertexCount:", (IMP)ktaDrawP, (IMP *)&ktaOrigDrawP},
        {kRender, "drawPrimitives:vertexStart:vertexCount:instanceCount:", (IMP)ktaDrawPI, (IMP *)&ktaOrigDrawPI},
        {kRender, "drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:", (IMP)ktaDrawPIB, (IMP *)&ktaOrigDrawPIB},
        {kRender, "drawPrimitives:indirectBuffer:indirectBufferOffset:", (IMP)ktaDrawPInd, (IMP *)&ktaOrigDrawPInd},
        {kRender, "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:", (IMP)ktaDrawX, (IMP *)&ktaOrigDrawX},
        {kRender, "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:", (IMP)ktaDrawXI, (IMP *)&ktaOrigDrawXI},
        {kRender, "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:",
         (IMP)ktaDrawXIB, (IMP *)&ktaOrigDrawXIB},
        {kRender, "drawIndexedPrimitives:indexType:indexBuffer:indexBufferOffset:indirectBuffer:indirectBufferOffset:", (IMP)ktaDrawXInd,
         (IMP *)&ktaOrigDrawXInd},
        {kRender, kDrawPatches, (IMP)ktaDrawPa, (IMP *)&ktaOrigDrawPa},
        {kRender, kDrawPatchesIndirect, (IMP)ktaDrawPaInd, (IMP *)&ktaOrigDrawPaInd},
        {kRender, kDrawIndexedPatches, (IMP)ktaDrawXPa, (IMP *)&ktaOrigDrawXPa},
        {kRender, kDrawIndexedPatchesIndirect, (IMP)ktaDrawXPaInd, (IMP *)&ktaOrigDrawXPaInd},
        {kCompute, "dispatchThreadgroups:threadsPerThreadgroup:", (IMP)ktaDrawDG, (IMP *)&ktaOrigDrawDG},
        {kCompute, "dispatchThreads:threadsPerThreadgroup:", (IMP)ktaDrawDT, (IMP *)&ktaOrigDrawDT},
        {kCompute, "dispatchThreadgroupsWithIndirectBuffer:indirectBufferOffset:threadsPerThreadgroup:", (IMP)ktaDrawDInd, (IMP *)&ktaOrigDrawDInd},
    };
    for (size_t i = 0; i < sizeof draws / sizeof *draws; i++)
        if (definesMethod(draws[i].cls, draws[i].sel)) *draws[i].orig = keplerSwizzle(draws[i].cls, draws[i].sel, draws[i].imp);
    const struct { const char *sel; IMP imp; IMP *orig; } pipelines[] = {
        {"newRenderPipelineStateWithDescriptor:options:reflection:error:", (IMP)ktaRenderRefl, (IMP *)&ktaOrigRenderRefl},
        {"newRenderPipelineStateWithDescriptor:options:completionHandler:", (IMP)ktaRenderOptAsync, (IMP *)&ktaOrigRenderOptAsync},
        {"newComputePipelineStateWithFunction:options:reflection:error:", (IMP)ktaComputeFnRefl, (IMP *)&ktaOrigComputeFnRefl},
        {"newComputePipelineStateWithDescriptor:options:reflection:error:", (IMP)ktaComputeDescRefl, (IMP *)&ktaOrigComputeDescRefl},
        {"newComputePipelineStateWithFunction:options:completionHandler:", (IMP)ktaComputeFnOptAsync, (IMP *)&ktaOrigComputeFnOptAsync},
        {"newComputePipelineStateWithDescriptor:options:completionHandler:", (IMP)ktaComputeDescOptAsync, (IMP *)&ktaOrigComputeDescOptAsync},
    };
    for (size_t i = 0; i < sizeof pipelines / sizeof *pipelines; i++)
        if (definesMethod("_MTLDevice", pipelines[i].sel)) *pipelines[i].orig = replaceMethod("_MTLDevice", pipelines[i].sel, pipelines[i].imp);
    // the variants without reflection go through the ones above
    if (ktaOrigRenderRefl) {
        replaceMethod("_MTLDevice", "newRenderPipelineStateWithDescriptor:error:", (IMP)abRender);
        if (ktaOrigRenderOptAsync) replaceMethod("_MTLDevice", "newRenderPipelineStateWithDescriptor:completionHandler:", (IMP)abRenderAsync);
    }
    if (ktaOrigComputeFnRefl) {
        replaceMethod("_MTLDevice", "newComputePipelineStateWithFunction:error:", (IMP)abComputeFn);
        if (ktaOrigComputeFnOptAsync) replaceMethod("_MTLDevice", "newComputePipelineStateWithFunction:completionHandler:", (IMP)abComputeFnAsync);
    }
    ktaOrigNewTexture = (KTANewTextureIMP)replaceMethod(kDevice, "newTextureWithDescriptor:", (IMP)ktaNewTexture);
    static const char *const kHeap = "NVMTLHeap", *const kAnywhere = "newTextureWithDescriptor:", *const kAt = "newTextureWithDescriptor:offset:";
    if (definesMethod(kHeap, kAnywhere)) ktaOrigHeapTexture = (__typeof__(ktaOrigHeapTexture))replaceMethod(kHeap, kAnywhere, (IMP)ktaHeapTexture);
    if (definesMethod(kHeap, kAt)) ktaOrigHeapTextureAt = (__typeof__(ktaOrigHeapTextureAt))replaceMethod(kHeap, kAt, (IMP)ktaHeapTextureAt);
    ktaReadFormats = !switchedOff("LEGACY_METAL_KEPLER_READ_WRITE_FORMATS");
    ktaLevelViews = !switchedOff("LEGACY_METAL_KEPLER_TEXTURE_LEVELS") && [objc_getClass("NVMTLTexture") instancesRespondToSelector:@selector(gpuResourceID)];
    ktaOn = YES;
    report("texture atomics on the Kepler GPU: linear textures and hidden bindings installed");
}

// 59. On the Kepler driver each draw under a visibility result mode overwrites the slot with its own count, so the slot
// ends with the last draw's count instead of the pass's sum, and slots set without a draw keep old values. Such passes
// get a private buffer of the library's with a slot per draw, and when the encoder ends a compute pass writes each app
// slot the sum of its draws (0 for none, as Apple's GPUs). Test: n08 on the GTX 770.
enum { kVisSlots = 16384, kVisLateSlots = 32768 };  // Metal takes offsets below 256 KB
static id (*visDriverNewBuffer)(id, SEL, NSUInteger, MTLResourceOptions) RETURNS_RETAINED;  // set by item 60
// The buffers are used again when their command buffer is done: a new one for every pass took half the time this adds to it.
enum { kVisRecordBytes = 4096, kVisKeptBuffers = 64 };
NAMED_FOR_DRIVER("KeplerVisibilityBuffers")
@interface KeplerVisibilityBuffers : NSObject {
@public
    id<MTLBuffer> slots, records;  // records: shared, for up to kVisRecordBytes
}
@end
@implementation KeplerVisibilityBuffers
@end
NAMED_FOR_DRIVER("KeplerVisibilityState")
@interface KeplerVisibilityState : NSObject {
@public
    id<MTLBuffer> app;
    KeplerVisibilityBuffers *buffers;
    id commandBuffer;
    MTLVisibilityResultMode mode;
    NSUInteger appOffset, used;
    NSMutableData *records;  // uint32_t pairs: app slot index, draw slot index (~0: no draw, the app slot just gets 0)
    NSMutableIndexSet *touched, *drawn, *late;  // app slots a mode was set on / that got a draw / one after the draw slots ran out
    KeplerVisibilityState *pass;  // of a parallel pass's part: the pass's state, whose draw slots the parts share (item 99)
}
@end
@implementation KeplerVisibilityState
@end
static volatile BOOL visTracking;  // a pass with visibility results exists
static RenderEncoderIMP visOrigEncoder;
static EndEncodingIMP visOrigEndEncoding;
typedef void (*VisModeIMP)(id, SEL, MTLVisibilityResultMode, NSUInteger);
static VisModeIMP visOrigMode;
static os_unfair_lock visLock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<KeplerVisibilityBuffers *> *visFreeBuffers(id<MTLDevice> device) {  // under visLock
    static const void *const kKey = &kKey;
    NSMutableArray *list = objc_getAssociatedObject(device, kKey);
    if (!list) objc_setAssociatedObject(device, kKey, list = [NSMutableArray array], OBJC_ASSOCIATION_RETAIN);
    return list;
}
static KeplerVisibilityBuffers *visTakeBuffers(id<MTLDevice> device, id<MTLBuffer> app) {
    NSUInteger length = (kVisSlots + MIN((app.length + 7) / 8, kVisLateSlots)) * 8;  // the draws' slots, then one for each of the app's (visBeforeDraw)
    KeplerVisibilityBuffers *buffers = nil;
    os_unfair_lock_lock(&visLock);
    NSMutableArray<KeplerVisibilityBuffers *> *list = visFreeBuffers(device);
    for (NSUInteger i = list.count; i-- > 0 && !buffers;)
        if (list[i]->slots.length >= length) {
            buffers = list[i];
            [list removeObjectAtIndex:i];
        }
    os_unfair_lock_unlock(&visLock);
    if (buffers) return buffers;
    buffers = [KeplerVisibilityBuffers new];  // the driver's own method: only slots that were written get read, no zero fill (item 60)
    buffers->slots = visDriverNewBuffer ? visDriverNewBuffer(device, @selector(newBufferWithLength:options:), length, MTLResourceStorageModePrivate)
                                        : [device newBufferWithLength:length options:MTLResourceStorageModePrivate];
    buffers->records = [device newBufferWithLength:kVisRecordBytes options:MTLResourceStorageModeShared];
    return buffers->slots && buffers->records ? buffers : nil;
}
static void visGiveBack(id<MTLDevice> device, KeplerVisibilityBuffers *buffers) {
    NS_VALID_UNTIL_END_OF_SCOPE KeplerVisibilityBuffers *oldest = nil;  // released after the lock
    os_unfair_lock_lock(&visLock);
    NSMutableArray<KeplerVisibilityBuffers *> *list = visFreeBuffers(device);
    [list addObject:buffers];
    if (list.count > kVisKeptBuffers) {
        oldest = list[0];
        [list removeObjectAtIndex:0];
    }
    os_unfair_lock_unlock(&visLock);
}
static KeplerVisibilityState *visNewState(id commandBuffer, id<MTLBuffer> app, KeplerVisibilityBuffers *buffers) {
    KeplerVisibilityState *state = [KeplerVisibilityState new];
    state->app = app;
    state->buffers = buffers;
    state->commandBuffer = commandBuffer;
    state->mode = MTLVisibilityResultModeDisabled;
    state->records = [NSMutableData data];
    state->touched = [NSMutableIndexSet indexSet];
    state->drawn = [NSMutableIndexSet indexSet];
    return state;
}
static id visRenderEncoder(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained MTLRenderPassDescriptor *descriptor) {
    if (!(nvPassHas(descriptor) & kPassHasCounts)) return visOrigEncoder(self, _cmd, descriptor);
    id<MTLBuffer> app = descriptor.visibilityResultBuffer;
    KeplerVisibilityBuffers *buffers = visTakeBuffers(((id<MTLCommandBuffer>)self).device, app);
    if (!buffers) return visOrigEncoder(self, _cmd, descriptor);
    MTLRenderPassDescriptor *redirected = [descriptor copy];
    redirected.visibilityResultBuffer = buffers->slots;
    id encoder = visOrigEncoder(self, _cmd, redirected);
    if (encoder) {
        visTracking = YES;
        nvState(encoder)->visibility = visNewState(self, app, buffers);
    }
    return encoder;
}
static void visSetMode(__unsafe_unretained id self, SEL _cmd, MTLVisibilityResultMode mode, NSUInteger offset) {
    __unsafe_unretained KeplerVisibilityState *state = visTracking ? nvState(self)->visibility : nil;
    if (!state) { NVO(visOrigMode)(self, _cmd, mode, offset); return; }
    state->mode = mode;
    state->appOffset = offset;
    if (mode == MTLVisibilityResultModeDisabled) NVO(visOrigMode)(self, _cmd, mode, 0);  // the draws set their slots
    else [state->touched addIndex:offset / 8];
}
// 114. The driver binds a pipeline's buffers again only if its slots aren't those of the one before. But one that doesn't tessellate had
// unbound them for the tessellation stages, so one that does had no constants after it. With item 113 (tools/fix_kepler_driver.py) buffers are
// bound for one stage only, another one with tessellation. When that changes, the slots the driver remembers are changed, too, and it binds them
// all. No off switch: item 113 needs it. Test: n106.
// 118. For other slots the driver binds all of the pipeline's constant buffers again, changed or not. It had to while pipelines unbound the
// others, which item 113 ended. With very many bindings, pixels that start late read constants of other draws. So this remembers what each of the
// GPU's slots has (the setters bind at once, and a pipeline says which GPU slot a buffer's slot is), has the driver find its own notes the same
// as the pipeline's, and binds what differs. When the notes aren't what this left there, a pipeline of the driver's own was set in between, and
// everything is bound again. LEGACY_METAL_KEPLER_KEEP_CONSTANTS=0: off. Tests: n106, n111.
static ABSetPipelineIMP nvOrigTessellationPipeline;
static ptrdiff_t nvTessellationRenderer, nvTessellationPipeline;
static BOOL nvKeepConstants;
enum { kNVBuffers = 31, kNVBufferSize = 0x30, kNVBuffersAt = 0x1080, kNVKindsNoted = 0x1650, kNVSlotsNoted = 0x165c };  // in the renderer
static NVConstants nvConstantsIn(const char *renderer, int slot, uint8_t *gpuSlot) {
    const char *buffer = renderer + kNVBuffersAt + slot * kNVBufferSize;
    NVConstants c = {0};
    memcpy(c.at, buffer + 8, sizeof c.at);
    memcpy(&c.more, buffer + 0x28, sizeof c.more);
    *gpuSlot = c.at[3] >> 56;  // 0xff: none
    c.at[3] &= ~0ull >> 8;
    return c;
}
static BOOL nvSameConstants(const NVConstants *a, const NVConstants *b) {
    return a->at[0] == b->at[0] && a->at[1] == b->at[1] && a->at[2] == b->at[2] && a->at[3] == b->at[3] && a->more == b->more;
}
// Notes what the GPU has, makes the driver's notes those of the next pipeline's vertex function, and returns the slots to bind after it is set
static uint32_t nvChangedConstants(NVEncoderState state, char *renderer, const char *function, BOOL tessellates) {
    enum { kKinds = 0x8c8, kSlots = 0x8d8, kGPUSlots = 0x8e0 };  // in a stage's function
    const uint32_t slots = *(const uint32_t *)(function + kSlots), kinds = *(const uint32_t *)(function + kKinds);
    uint32_t *slotsNoted = (uint32_t *)(renderer + kNVSlotsNoted), changed = 0;
    uint64_t *kindsNoted = (uint64_t *)(renderer + kNVKindsNoted);
    const BOOL ours = *slotsNoted == state->slots && *kindsNoted == state->kinds;
    uint8_t to;
    if (ours && slots == state->slots && kinds == state->kinds && tessellates == state->tessellates) return 0;  // the same GPU slots, and the setters bound
    if (!ours) state->constantsKnown[0] = state->constantsKnown[1] = 0;
    else
        for (uint32_t left = state->slots; left; left &= left - 1) {
            const NVConstants c = nvConstantsIn(renderer, __builtin_ctz(left), &to);
            if (to >= kNVConstants) continue;
            NVConstants **const table = &state->constants[state->tessellates];
            if (!*table) *table = calloc(kNVConstants, sizeof **table);
            (*table)[to] = c;
            state->constantsKnown[state->tessellates] |= 1u << to;
        }
    for (int i = 0; i < kNVBuffers; i++) renderer[kNVBuffersAt + i * kNVBufferSize + 0x27] = function[kGPUSlots + i];
    for (uint32_t left = slots; left; left &= left - 1) {
        const NVConstants c = nvConstantsIn(renderer, __builtin_ctz(left), &to);
        if (to >= kNVConstants || !(state->constantsKnown[tessellates] >> to & 1) || !nvSameConstants(&c, &state->constants[tessellates][to])) changed |= left & -left;
    }
    *slotsNoted = state->slots = slots;
    *kindsNoted = state->kinds = kinds;
    return changed;
}
// 121. The driver lets a render pass begin while the one before still runs, and its kernel part only orders reads after writes. So functions
// wrote new numbers into a buffer that functions of the pass before still read. Now a pass waits for the ones before (textureBarrier sends
// WAIT_FOR_IDLE) when the app sets its first pipeline with a function that writes. The GPU's header of each function says that (DoesGlobalStore:
// without it the GPU drops the writes), for buffers, textures and argument buffers alike. LEGACY_METAL_KEPLER_WAIT_BEFORE_WRITES=0: off. Test: a53.
static BOOL nvWaitsBeforeWrites;
static __attribute__((noinline)) void nvWaitBeforeWrites(__unsafe_unretained id encoder, NVEncoderState state, const char *const *stages) {
    enum { kStageCount = 5, kHeader = 0x8a8, kDoesGlobalStore = 1 << 16 };
    BOOL writes = NO;
    for (int i = 0; i < kStageCount; i++) {
        const uint32_t *header = stages[i] ? *(const uint32_t *const *)(stages[i] + kHeader) : NULL;
        writes |= header && header[0] & kDoesGlobalStore;
    }
    if (!writes) return;
    state->waited = YES;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [(id<MTLRenderCommandEncoder>)encoder textureBarrier];
#pragma clang diagnostic pop
}
// The GPU also writes depth and stencil before the pixels of earlier draws are done, so functions that read a depth texture got what the next pass drew into it
// or cleared it to. The driver writes that clear when the encoder is made: here the wait goes into the commands before it, for targets that functions may read.
static void (*nvMakeWaitRoom)(void *commands);
static ptrdiff_t nvCommandsOfBuffer = -1;
static void nvWaitForPasses(NVRaw commandBuffer) {
    enum { kCommands = 0x130, kRoomStart = 0x80, kRoomEnd = 0x88, kWaitForIdle = 0x80000000 | 0x110 / 4 };
    if (nvCommandsOfBuffer < 0) return;
    const char *own = *(const char *const *)((const char *)commandBuffer + nvCommandsOfBuffer);
    char *commands = own ? *(char *const *)(own + kCommands) : NULL;
    if (!commands || *(char **)commands == *(char **)(commands + kRoomStart)) return;  // its first pass: the kernel part waits
    if (*(char **)commands + 4 >= *(char **)(commands + kRoomEnd)) nvMakeWaitRoom(commands);
    *(*(uint32_t **)commands)++ = (uint32_t)kWaitForIdle;
}
// 123. Functions with more values than registers, or an array with a variable index, get a share of the scratch memory for each group of threads. The driver
// has room for all groups at 8 KB each; for a function that needs more the GPU holds groups back until a share is free. When draws with shares of
// another size follow while the older ones still run, the GPU is lost now and then, with a read at address 0: Godot 4.7.2's Forward+ in 13 of 224 starts,
// in its first scene pass. Now such a draw waits for the ones before it. The first in a pass does so, too, as the pass before may have had others, but all
// this only once the app has used a function that needs more than 8 KB. LEGACY_METAL_KEPLER_SHARE_WAIT=0: off.
enum { kNVRoomPerGroup = 0x2000 };
static BOOL nvWaitsForShares, nvHasLargeShares;
// the most that one of these functions needs for a group of threads; 0: no scratch memory
static inline uint32_t nvShareNeeded(const char *const *stages) {
    enum { kStageCount = 5, kNeed = 0x28, kHeader = 0x8a8, kBytes = 0xffffff };
    uint32_t need = 0;
    for (int i = 0; i < kStageCount; i++) {
        const uint32_t *header = stages[i] ? *(const uint32_t *const *)(stages[i] + kHeader) : NULL;
        if (header && ((header[1] | header[3]) & kBytes)) need = MAX(need, *(const uint32_t *)(stages[i] + kNeed));  // values, calls and returns
    }
    return need;
}
static __attribute__((noinline)) void nvNewShare(__unsafe_unretained id encoder, NVEncoderState state, uint32_t share) {
    if (share > kNVRoomPerGroup) nvHasLargeShares = YES;
    const BOOL waits = nvHasLargeShares && (!state->share || MAX(share, state->share) > kNVRoomPerGroup);
    state->share = share;
    if (!waits) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [(id<MTLRenderCommandEncoder>)encoder textureBarrier];
#pragma clang diagnostic pop
}
static void nvTessellationSetPipeline(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id pipeline) {
    enum { kStages = 0x38, kEvaluation = 4, kSlots = 0x8d8 };  // in the pipeline; in a stage's function
    char *renderer = *(char *const *)((const char *)(__bridge const void *)self + nvTessellationRenderer);
    uint32_t changed = 0;
    if (pipeline) {
        const char *const *stages = (const char *const *)(*(const char *const *)((const char *)(__bridge const void *)pipeline + nvTessellationPipeline) + kStages);
        const BOOL tessellates = stages[kEvaluation] != NULL;
        NVEncoderState state = nvState(self);
        if (stages[0] && nvKeepConstants) changed = nvChangedConstants(state, renderer, stages[0], tessellates);
        else if (stages[0] && tessellates != state->tessellates) *(uint32_t *)(renderer + kNVSlotsNoted) = ~*(const uint32_t *)(stages[0] + kSlots);
        state->tessellates = tessellates;
        if (nvWaitsBeforeWrites && !state->waited) nvWaitBeforeWrites(self, state, stages);
        const uint32_t share = nvWaitsForShares ? nvShareNeeded(stages) : 0;
        if (share && share != state->share) nvNewShare(self, state, share);
    }
    NVO(nvOrigTessellationPipeline)(self, _cmd, pipeline);
    for (uint8_t to; changed; changed &= changed - 1) {  // after the pipeline's own commands, which say for which stage
        const int slot = __builtin_ctz(changed);
        NVO(ktaOrigSetOffset[0])(self, @selector(setVertexBufferOffset:atIndex:), nvConstantsIn(renderer, slot, &to).at[3], slot);
    }
}
static void (*nvRoomFunction(const struct mach_header_64 *driver))(void *);
static void keplerTessellationBindings(void) {
    static const char *const kRender = "NVMTLRenderCommandEncoder_KEPLER_A", *const kSet = "setRenderPipelineState:";
    static const char kSame[] = "\x47\x3b\x94\x3d\x5c\x16\x00\x00\x75";  // cmpl 0x165c(%r13,%r15), %r10d; jne: other slots than the last pipeline's
    // addq $0x10a0, %rax; movq $-0x1f, %rcx; movb 0x8ff(%r12,%rcx), %bl: the pipeline's 31 GPU slots go into the renderer's records of buffers
    static const char kRecords[] = "\x48\x05\xa0\x10\x00\x00\x48\xc7\xc1\xe1\xff\xff\xff\x41\x8a\x9c\x0c\xff\x08\x00\x00";
    static BOOL done;
    Dl_info info;
    Ivar renderer = class_getInstanceVariable(objc_getClass(kRender), "m_renderer");
    Ivar pipeline = class_getInstanceVariable(objc_getClass("NVMTLRenderPipelineState"), "_renderPipeline");
    if (done || !renderer || !pipeline || !definesMethod(kRender, kSet) || !dladdr((__bridge const void *)objc_getClass(kRender), &info) ||
        !driverCode((const struct mach_header_64 *)info.dli_fbase, kSame, sizeof kSame - 1))
        return;
    done = YES;
    nvTessellationRenderer = ivar_getOffset(renderer);
    nvTessellationPipeline = ivar_getOffset(pipeline);
    nvKeepConstants = ktaOrigSetOffset[0] && !switchedOff("LEGACY_METAL_KEPLER_KEEP_CONSTANTS") &&
        driverCode((const struct mach_header_64 *)info.dli_fbase, kRecords, sizeof kRecords - 1);
    nvWaitsBeforeWrites = !switchedOff("LEGACY_METAL_KEPLER_WAIT_BEFORE_WRITES") && definesMethod(kRender, "textureBarrier");
    nvWaitsForShares = !switchedOff("LEGACY_METAL_KEPLER_SHARE_WAIT") && definesMethod(kRender, "textureBarrier");
    const Ivar commands = class_getInstanceVariable(objc_getClass("NVMTLCommandBuffer"), "_cmdbuf");
    if (nvWaitsBeforeWrites && commands && (nvMakeWaitRoom = nvRoomFunction((const struct mach_header_64 *)info.dli_fbase))) nvCommandsOfBuffer = ivar_getOffset(commands);
    nvOrigTessellationPipeline = (ABSetPipelineIMP)keplerSwizzle(kRender, kSet, (IMP)nvTessellationSetPipeline);
    report(nvKeepConstants ? "Kepler: a new pipeline binds only the constant buffers that changed" : "Kepler tessellation: buffers are bound again when it starts and ends");
}
// The driver's function that makes room for more commands
static void (*nvRoomFunction(const struct mach_header_64 *driver))(void *) {
    // movl $0x1000, %eax; addq (%rdi), %rax; cmpq 0x88(%rdi), %rax; jb over the call; callq: a draw's check, with the commands in %rdi
    static const char kRoom[] = "\xb8\x00\x10\x00\x00\x48\x03\x07\x48\x3b\x87\x88\x00\x00\x00\x72\x05\xe8";
    const unsigned char *call = driverCode(driver, kRoom, sizeof kRoom - 1);
    if (!call) return NULL;
    call += sizeof kRoom - 1;
    int32_t distance;
    memcpy(&distance, call, 4);
    return (void (*)(void *))(uintptr_t)(call + 4 + distance);
}
// 109. While Kepler tests after the fragment function, it doesn't count the samples of a draw that writes nothing (no color, in a pass
// without depth or stencil), except in 16x16 tiles the draw covers. A clear can switch it to that, and it switches back only after 512
// pixels of draws (SET_OPPORTUNISTIC_EARLY_Z_HYSTERESIS, method 0x204, value 6), so small draws after it counted 0. Counted draws of such
// passes get the value 0, at once. After each of them the driver sets 6 again, which is looked for in its code.
// LEGACY_METAL_KEPLER_VISIBILITY_EARLY=0 leaves the driver's. Test: n103.
static ptrdiff_t visRendererOffset = -1;
static void (*visMakeRoom)(void *commands);
static inline void visTestEarly(__unsafe_unretained id self) {
    enum { kCommands = 0x20, kDepth = 0xde0, kStencil = 0xe40, kRoomEnd = 0x88, kAtOnce = 0x80000000 | 0x204 / 4 };
    if (visRendererOffset < 0) return;
    const char *renderer = *(const char *const *)((const char *)(__bridge const void *)self + visRendererOffset);
    if (!renderer || *(const void *const *)(renderer + kDepth) || *(const void *const *)(renderer + kStencil)) return;
    char *commands = *(char *const *)(renderer + kCommands);
    if (!commands) return;
    if (*(char **)commands + 4 >= *(char **)(commands + kRoomEnd)) visMakeRoom(commands);
    *(*(uint32_t **)commands)++ = (uint32_t)kAtOnce;
}
static inline void visBeforeDraw(__unsafe_unretained id self) {
    __unsafe_unretained KeplerVisibilityState *state = visTracking ? nvState(self)->visibility : nil;
    if (!state || state->mode == MTLVisibilityResultModeDisabled) return;
    __unsafe_unretained KeplerVisibilityState *owner = state->pass ?: state;  // parts may encode on several threads
    NSUInteger appSlot = state->appOffset / 8, slot = state->pass ? __atomic_fetch_add(&owner->used, 1, __ATOMIC_RELAXED) : owner->used++;
    if (slot >= kVisSlots) slot = kVisSlots + MIN(appSlot, kVisLateSlots - 1);
    NVO(visOrigMode)(self, @selector(setVisibilityResultMode:offset:), state->mode, slot * 8);
    visTestEarly(self);
    if (slot >= kVisSlots) {  // no slots left: of the draws from here on each app slot gets the last one's count, as the driver has it (n79)
        BOOL counted;
        @synchronized(owner) {
            if (!owner->late) owner->late = [NSMutableIndexSet indexSet];
            counted = [owner->late containsIndex:appSlot];
            [owner->late addIndex:appSlot];
        }
        if (counted) return;
    }
    uint32_t record[2] = {(uint32_t)appSlot, (uint32_t)slot};
    [state->records appendBytes:record length:sizeof record];
    [state->drawn addIndex:appSlot];
}
#define VIS_DRAW(name, params, args)                                                                                    \
    typedef void (*VisDraw##name##IMP) params;                                                                           \
    static VisDraw##name##IMP visOrigDraw##name;                                                                         \
    static void visDraw##name params {                                                                                  \
        visBeforeDraw(self);                                                                                             \
        NVO(visOrigDraw##name) args;                                                                                     \
    }
VIS_DRAW(P, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger s, NSUInteger c), (self, _cmd, t, s, c))
VIS_DRAW(PI, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger s, NSUInteger c, NSUInteger i), (self, _cmd, t, s, c, i))
VIS_DRAW(PIB, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger s, NSUInteger c, NSUInteger i, NSUInteger b), (self, _cmd, t, s, c, i, b))
VIS_DRAW(PInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, __unsafe_unretained id ib, NSUInteger o), (self, _cmd, t, ib, o))
VIS_DRAW(X, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger c, NSUInteger it, __unsafe_unretained id ib, NSUInteger io), (self, _cmd, t, c, it, ib, io))
VIS_DRAW(XI, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger c, NSUInteger it, __unsafe_unretained id ib, NSUInteger io, NSUInteger i), (self, _cmd, t, c, it, ib, io, i))
VIS_DRAW(XIB, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger c, NSUInteger it, __unsafe_unretained id ib, NSUInteger io, NSUInteger i, NSInteger bv, NSUInteger bi),
         (self, _cmd, t, c, it, ib, io, i, bv, bi))
VIS_DRAW(XInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger it, __unsafe_unretained id ib, NSUInteger io, __unsafe_unretained id indirect, NSUInteger o), (self, _cmd, t, it, ib, io, indirect, o))
VIS_DRAW(Pa, (__unsafe_unretained id self, SEL _cmd, NSUInteger n, NSUInteger s, NSUInteger c, __unsafe_unretained id pb, NSUInteger po, NSUInteger i, NSUInteger b), (self, _cmd, n, s, c, pb, po, i, b))
VIS_DRAW(PaInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger n, __unsafe_unretained id pb, NSUInteger po, __unsafe_unretained id indirect, NSUInteger o), (self, _cmd, n, pb, po, indirect, o))
VIS_DRAW(XPa, (__unsafe_unretained id self, SEL _cmd, NSUInteger n, NSUInteger s, NSUInteger c, __unsafe_unretained id pb, NSUInteger po, __unsafe_unretained id ib, NSUInteger io, NSUInteger i, NSUInteger b),
         (self, _cmd, n, s, c, pb, po, ib, io, i, b))
VIS_DRAW(XPaInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger n, __unsafe_unretained id pb, NSUInteger po, __unsafe_unretained id ib, NSUInteger io, __unsafe_unretained id indirect, NSUInteger o),
         (self, _cmd, n, pb, po, ib, io, indirect, o))
static NSString *const kVisSumSource = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    // 64-bit values as uint2 (low, high): app slots first set to 0, then each draw slot added to its app slot
    "kernel void shimVisibilitySum(device const uint2 *slots [[buffer(0)]], device const uint2 *records [[buffer(1)]],\n"
    "                              device uint2 *app [[buffer(2)]], constant uint &count [[buffer(3)]], uint i [[thread_position_in_grid]]) {\n"
    "    if (i != 0) return;\n"
    "    for (uint r = 0; r < count; r++) app[records[r].x] = uint2(0);\n"
    "    for (uint r = 0; r < count; r++) {\n"
    "        if (records[r].y == 0xffffffffu) continue;\n"
    "        uint2 a = app[records[r].x], b = slots[records[r].y];\n"
    "        uint lo = a.x + b.x;\n"
    "        app[records[r].x] = uint2(lo, a.y + b.y + (lo < a.x ? 1u : 0u));\n"
    "    }\n"
    "}\n";
static id<MTLComputePipelineState> visSumPipeline(id<MTLDevice> device) {
    static const void *const kKey = &kKey;
    id<MTLComputePipelineState> pipeline = objc_getAssociatedObject(device, kKey);
    if (pipeline) return pipeline;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kVisSumSource options:nil error:&error];
    id<MTLFunction> function = [library newFunctionWithName:@"shimVisibilitySum"];
    pipeline = function ? [device newComputePipelineStateWithFunction:function error:&error] : nil;
    if (pipeline) objc_setAssociatedObject(device, kKey, pipeline, OBJC_ASSOCIATION_RETAIN);
    else report("visibility sums: no pipeline (%s)", error.localizedDescription.UTF8String);
    return pipeline;
}
static void visWriteSums(KeplerVisibilityState *state);
static void visEndEncoding(id self, SEL _cmd) {
    KeplerVisibilityState *state = visTracking ? nvState(self)->visibility : nil;
    NVO(visOrigEndEncoding)(self, _cmd);
    if (!state) return;
    nvState(self)->visibility = nil;
    if (state->pass) {  // a part: the parallel encoder writes the sums when it ends
        @synchronized(state->pass) {
            [state->pass->records appendData:state->records];
            [state->pass->touched addIndexes:state->touched];
            [state->pass->drawn addIndexes:state->drawn];
        }
        return;
    }
    visWriteSums(state);
}
static void visWriteSums(KeplerVisibilityState *state) {
    [state->touched removeIndexes:state->drawn];
    [state->touched enumerateIndexesUsingBlock:^(NSUInteger appSlot, BOOL *stop) {
        uint32_t record[2] = {(uint32_t)appSlot, 0xffffffffu};
        [state->records appendBytes:record length:sizeof record];
    }];
    uint32_t count = (uint32_t)(state->records.length / 8);
    id<MTLCommandBuffer> commandBuffer = state->commandBuffer;
    id<MTLDevice> device = commandBuffer.device;
    KeplerVisibilityBuffers *buffers = state->buffers;
    if (!count && commandBuffer.retainedReferences) {  // the GPU writes and reads nothing in them
        visGiveBack(device, buffers);
        return;
    }
    [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> completed) { visGiveBack(device, buffers); }];
    id<MTLComputePipelineState> pipeline = count ? visSumPipeline(device) : nil;
    if (!pipeline) return;
    id<MTLBuffer> records = buffers->records;
    if (state->records.length <= kVisRecordBytes) memcpy(records.contents, state->records.bytes, state->records.length);
    else keepUntilCompleted(commandBuffer, records = [device newBufferWithBytes:state->records.bytes length:state->records.length options:MTLResourceStorageModeShared]);
    id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:buffers->slots offset:0 atIndex:0];
    [encoder setBuffer:records offset:0 atIndex:1];
    [encoder setBuffer:state->app offset:0 atIndex:2];
    [encoder setBytes:&count length:sizeof count atIndex:3];
    [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [encoder endEncoding];
    report("visibility results: %u draw(s) and empty slot(s) written", count);
}
// 99. The same in a parallel pass, whose parts the driver makes itself (not through the command buffer's method above), so
// each draw of a part overwrote the app's slot and the last one's count stayed. The pass gets the private buffer, its parts
// share the draw slots, and the sums are written when the parallel encoder ends. Test: n74 on the GTX 770.
static const void *const kVisParallelKey = &kVisParallelKey;
static RenderEncoderIMP visOrigParallelEncoder;
static EndEncodingIMP visOrigParallelEnd;
static id (*visOrigPart)(id, SEL);
static id visParallelEncoder(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained MTLRenderPassDescriptor *descriptor) {
    id<MTLBuffer> app = descriptor.visibilityResultBuffer;
    if (!app) return visOrigParallelEncoder(self, _cmd, descriptor);
    KeplerVisibilityBuffers *buffers = visTakeBuffers(((id<MTLCommandBuffer>)self).device, app);
    if (!buffers) return visOrigParallelEncoder(self, _cmd, descriptor);
    MTLRenderPassDescriptor *redirected = [descriptor copy];
    redirected.visibilityResultBuffer = buffers->slots;
    id encoder = visOrigParallelEncoder(self, _cmd, redirected);
    if (encoder) objc_setAssociatedObject(encoder, kVisParallelKey, visNewState(self, app, buffers), OBJC_ASSOCIATION_RETAIN);
    return encoder;
}
static id visPart(id self, SEL _cmd) {
    id part = NVO(visOrigPart)(self, _cmd);
    KeplerVisibilityState *pass = part ? objc_getAssociatedObject(self, kVisParallelKey) : nil;
    if (pass) {
        KeplerVisibilityState *state = visNewState(nil, nil, nil);
        state->pass = pass;
        visTracking = YES;
        nvState(part)->visibility = state;
    }
    return part;
}
static void visParallelEnd(id self, SEL _cmd) {
    KeplerVisibilityState *pass = objc_getAssociatedObject(self, kVisParallelKey);
    NVO(visOrigParallelEnd)(self, _cmd);
    if (!pass) return;
    objc_setAssociatedObject(self, kVisParallelKey, nil, OBJC_ASSOCIATION_RETAIN);
    @synchronized(pass) { visWriteSums(pass); }
}
// 60. The Kepler driver doesn't zero new private buffers (a freed one's memory comes back as it was), nor the GPU copy
// of new managed ones, though Metal documents newBufferWithLength:options: as clearing and Dawn relies on it. Every
// private buffer, both copies of a managed one and a new counter sample buffer's result buffer are zero-filled by a
// blit on a queue of the library's, waited for before they are returned (0.2-0.3 ms each). Heap buffers stay undefined, as
// Metal specifies. Test: n09 on the GTX 770.
typedef id (*NVNewBufferIMP)(id, SEL, NSUInteger, MTLResourceOptions) RETURNS_RETAINED;
static NVNewBufferIMP origNVNewBuffer;
static id<MTLCommandQueue> zeroQueue(id device) {  // the library's own queue on the device, for the fills
    static const void *const kQueueKey = &kQueueKey;
    id<MTLCommandQueue> queue;
    @synchronized(device) {
        queue = objc_getAssociatedObject(device, kQueueKey);
        if (!queue) {
            queue = [(id<MTLDevice>)device newCommandQueue];
            if (queue) objc_setAssociatedObject(device, kQueueKey, queue, OBJC_ASSOCIATION_RETAIN);
        }
    }
    return queue;
}
static void zeroFill(id<MTLCommandQueue> queue, id<MTLBuffer> buffer, NSUInteger length) {  // waited for
    NSUInteger size = MIN((length + 3) & ~(NSUInteger)3, MAX(buffer.allocatedSize, length));
    id<MTLCommandBuffer> commandBuffer = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
    [blit fillBuffer:buffer range:NSMakeRange(0, size & ~(NSUInteger)3) value:0];
    [blit endEncoding];
    [commandBuffer commit];
    [commandBuffer waitUntilCompleted];
}
static id nvNewBuffer(id self, SEL _cmd, NSUInteger length, MTLResourceOptions options) RETURNS_RETAINED;
static id nvNewBuffer(id self, SEL _cmd, NSUInteger length, MTLResourceOptions options) {
    id<MTLBuffer> buffer = origNVNewBuffer(self, _cmd, length, options);
    MTLResourceOptions mode = options & MTLResourceStorageModeMask;
    if (!buffer || !length || (mode != MTLResourceStorageModePrivate && mode != MTLResourceStorageModeManaged)) return buffer;
    id<MTLCommandQueue> queue = zeroQueue(self);
    if (!queue) return buffer;
    if (mode == MTLResourceStorageModeManaged) memset(buffer.contents, 0, length);  // the CPU copy too, so both agree
    zeroFill(queue, buffer, length);
    return buffer;
}
// Counter sample buffers keep their samples in a private buffer the driver allocates itself (counterResultBuffer), and a
// freed one's samples came back in the next one: unsampled slots resolved to old timestamps (Metal: an error value;
// fresh ones here: 0), and the WebGPU CTS read them from unused timestamp query slots (unused_slots_are_zero).
typedef id (*NVNewCounterBufferIMP)(id, SEL, id, NSError **) RETURNS_RETAINED;
static NVNewCounterBufferIMP origNVNewCounterBuffer;
static id nvNewCounterBuffer(id self, SEL _cmd, id descriptor, NSError **error) RETURNS_RETAINED;
static id nvNewCounterBuffer(id self, SEL _cmd, id descriptor, NSError **error) {
    id sampleBuffer = origNVNewCounterBuffer(self, _cmd, descriptor, error);
    SEL resultSel = sel_registerName("counterResultBuffer");
    if (!sampleBuffer || ![sampleBuffer respondsToSelector:resultSel]) return sampleBuffer;
    id<MTLBuffer> results = ((id (*)(id, SEL))objc_msgSend)(sampleBuffer, resultSel);
    id<MTLCommandQueue> queue = zeroQueue(self);
    if (results && queue) zeroFill(queue, results, results.length);
    return sampleBuffer;
}
static void keplerZeroBuffers(void) {
    static BOOL done;
    if (done || switchedOff("LEGACY_METAL_KEPLER_ZERO_BUFFERS") || !definesMethod("NVMTLDevice", "newBufferWithLength:options:")) return;
    done = YES;
    origNVNewBuffer = (NVNewBufferIMP)replaceMethod("NVMTLDevice", "newBufferWithLength:options:", (IMP)nvNewBuffer);
    visDriverNewBuffer = origNVNewBuffer;
    if (definesMethod("NVMTLDevice", "newCounterSampleBufferWithDescriptor:error:"))
        origNVNewCounterBuffer = (NVNewCounterBufferIMP)replaceMethod("NVMTLDevice", "newCounterSampleBufferWithDescriptor:error:", (IMP)nvNewCounterBuffer);
    report("Kepler private buffers: zero-filled at creation");
}
// 122. A texture that isn't bound has number 0 in the driver's table of textures, and that entry is all zeros: a function that reads it reads at address 0,
// and the GPU is lost. Now entry 0 is an empty texture, as in Mesa's nvk_device.c: it has no levels (the first is 1, the last 0), so nothing is fetched and
// every read gives 0. Should the GPU fetch anyway, all channels are zero and the address is the table's own, which every command buffer has. A texture of
// 1x1 lends the rest of its entry, and the driver's own function uploads it. LEGACY_METAL_KEPLER_EMPTY_TEXTURE=0: off. Test: n121.
typedef struct { uint32_t words[8]; } NVTextureEntry;
typedef NVTextureEntry (*NVMakeEntry)(const void *texture, uint32_t kind);              // the second function in the table of the driver's textures
typedef void (*NVUploadEntry)(void *uploader, uint32_t number, const void *texture, uint32_t kind);
static NVUploadEntry nvUploadEntry;
typedef struct { const void *const *functions; NVTextureEntry entry; char zeros[0x400]; } NVEmptyTexture;  // the driver also copies 0x278 to 0x2c8
static NVTextureEntry nvEmptyEntry(const void *texture, __unused uint32_t kind) { return ((const NVEmptyTexture *)texture)->entry; }
static void nvSetEmptyTexture(id device) {
    enum { kMakeEntry = 2, kAllocator = 0x2c8, kTable = 0xa00, kAddress = 0x10, kSources = 0xfff << 18, kHighAndKind = 0x3c0ff, k2DArray = 5 << 14 };
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:1 height:1 mipmapped:NO];
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [(id<MTLDevice>)device newTextureWithDescriptor:descriptor];
    if (!texture) return;
    const ptrdiff_t driverObject = ivar_getOffset(class_getInstanceVariable(objc_getClass("MTLIOAccelResource"), "_res"));
    const char *lender = *(const char *const *)((const char *)(__bridge const void *)texture + driverObject);
    char *allocator = *(char *const *)(lender + kAllocator), *uploader = allocator ? allocator + 8 : NULL;
    const char *driverDevice = uploader ? *(const char *const *)uploader : NULL, *table = driverDevice ? *(const char *const *)(driverDevice + kTable) : NULL;
    if (!table) return;
    const uint64_t address = *(const uint64_t *)(*(const char *const *)(table + driverObject) + kAddress);
    const void *const *functions = *(const void *const *const *)lender;
    static const void *emptyFunctions[8];
    emptyFunctions[kMakeEntry] = (const void *)nvEmptyEntry;
    NVEmptyTexture empty = {.functions = emptyFunctions, .entry = ((NVMakeEntry)functions[kMakeEntry])(lender, 0)};
    uint32_t *words = empty.entry.words;
    if (!address || words[1] == 0) return;
    words[0] &= ~(uint32_t)kSources;  // every channel: zero
    words[1] = (uint32_t)address;
    words[2] = (words[2] & ~(uint32_t)kHighAndKind) | (uint32_t)(address >> 32 & 0xff) | k2DArray;
    words[7] = 1;  // the first level; the last one, 0, is in the next four bits
    nvUploadEntry(uploader, 0, &empty, 0);
}
typedef NVRaw (*NVInitQueueIMP)(NVRaw, SEL, NVRaw, NSUInteger);  // hands the object on as it is
static NVInitQueueIMP origNVInitQueue;
static NVRaw nvInitQueue(NVRaw self, SEL _cmd, NVRaw device, NSUInteger count) {  // once per device, before anything can run on it
    static const void *const kDoneKey = &kDoneKey;
    const id theDevice = (__bridge id)device;
    BOOL isFirst = NO;
    if (theDevice) @synchronized(theDevice) {
        isFirst = !objc_getAssociatedObject(theDevice, kDoneKey);
        if (isFirst) objc_setAssociatedObject(theDevice, kDoneKey, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    if (isFirst) nvSetEmptyTexture(theDevice);
    return origNVInitQueue(self, _cmd, device, count);
}
static void keplerEmptyTexture(void) {
    static const char kUpload[] = "\x55\x48\x89\xe5\x41\x57\x41\x56\x41\x55\x41\x54\x53\x48\x81\xec\x98\x00\x00\x00\x41\x89\xcd\x49\x89\xd7\x89\x75\xd4\x49\x89\xfc"
        "\x41\x8d\x45\xfe\x83\xf8\x03\x73\x15";
    static const char *const kQueue = "NVMTLCommandQueue", *const kInit = "initWithDevice:maxCommandBufferCount:";
    static BOOL done;
    Dl_info info;
    if (done || switchedOff("LEGACY_METAL_KEPLER_EMPTY_TEXTURE") || !definesMethod(kQueue, kInit) || !class_getInstanceVariable(objc_getClass("MTLIOAccelResource"), "_res") ||
        !dladdr((const void *)class_getMethodImplementation(objc_getClass(kQueue), sel_registerName(kInit)), &info))
        return;
    nvUploadEntry = (NVUploadEntry)(uintptr_t)driverCode((const struct mach_header_64 *)info.dli_fbase, kUpload, sizeof kUpload - 1);
    if (!nvUploadEntry) return;
    done = YES;
    origNVInitQueue = (NVInitQueueIMP)replaceMethod(kQueue, kInit, (IMP)nvInitQueue);
    report("Kepler: a texture that isn't bound reads as 0");
}
// 82. On the Kepler driver a managed buffer released after didModifyRange: (or a texture after replaceRegion:) and
// before a commit uploaded it was freed under that commit, which then crashed (a nil _res in -[NVMTLCommandBuffer
// commit], or an over-release in the resource list); Safari's WebGPU frees managed buffers from any thread. Each such
// buffer or texture is kept (retained in a set of its device's) until a commit that starts after the call has returned,
// then freed on the committing thread. No lock is held across a call into the driver. Test: n50 on the GTX 770.
typedef void (*NVModifyIMP)(id, SEL, NSRange);
typedef void (*NVCommitIMP)(id, SEL);
static NVModifyIMP origNVModify;
static NVCommitIMP origNVCommit;
static pthread_mutex_t nvModifiedLock = PTHREAD_MUTEX_INITIALIZER;
static struct { void *device; CFMutableSetRef buffers; } nvModified[4];  // buffers and textures  // per device (a Mac Pro can have two Kepler cards)
typedef void (*NVReplace4IMP)(id, SEL, MTLRegion, NSUInteger, const void *, NSUInteger);
typedef void (*NVReplace6IMP)(id, SEL, MTLRegion, NSUInteger, NSUInteger, const void *, NSUInteger, NSUInteger);
static NVReplace4IMP origNVReplace4;
static NVReplace6IMP origNVReplace6;
static void nvKeepModified(id resource) {  // until a commit that starts after this has returned
    void *device = (__bridge void *)((id<MTLResource>)resource).device;
    pthread_mutex_lock(&nvModifiedLock);
    for (int i = 0; i < 4; i++) {
        if (nvModified[i].device && nvModified[i].device != device) continue;
        nvModified[i].device = device;  // devices live as long as the process: the pointer is never reused for another
        if (!nvModified[i].buffers) nvModified[i].buffers = CFSetCreateMutable(NULL, 0, &kCFTypeSetCallBacks);
        CFSetAddValue(nvModified[i].buffers, (__bridge const void *)resource);
        break;
    }
    pthread_mutex_unlock(&nvModifiedLock);
}
static void nvModifyRange(id self, SEL _cmd, NSRange range) {
    origNVModify(self, _cmd, range);
    nvKeepModified(self);
}
static void nvReplace4(id self, SEL _cmd, MTLRegion region, NSUInteger level, const void *bytes, NSUInteger bytesPerRow) {
    origNVReplace4(self, _cmd, region, level, bytes, bytesPerRow);
    nvKeepModified(self);
}
static void nvReplace6(id self, SEL _cmd, MTLRegion region, NSUInteger level, NSUInteger slice, const void *bytes,
                       NSUInteger bytesPerRow, NSUInteger bytesPerImage) {
    origNVReplace6(self, _cmd, region, level, slice, bytes, bytesPerRow, bytesPerImage);
    nvKeepModified(self);
}
static void nvCommit(id self, SEL _cmd) {
    CFMutableSetRef kept = NULL;
    void *device = (__bridge void *)((id<MTLCommandBuffer>)self).device;
    pthread_mutex_lock(&nvModifiedLock);
    for (int i = 0; i < 4 && nvModified[i].device; i++)
        if (nvModified[i].device == device) {
            if (nvModified[i].buffers && CFSetGetCount(nvModified[i].buffers)) { kept = nvModified[i].buffers; nvModified[i].buffers = NULL; }
            break;
        }
    pthread_mutex_unlock(&nvModifiedLock);
    origNVCommit(self, _cmd);
    if (kept) CFRelease(kept);  // the commit has walked the list: those buffers may go now
}
static void keplerModifiedRetain(void) {
    static BOOL done;
    if (done || switchedOff("LEGACY_METAL_KEPLER_MODIFIED_RETAIN") || !definesMethod("NVMTLBuffer", "didModifyRange:") ||
        !definesMethod("NVMTLCommandBuffer", "commit")) return;
    done = YES;
    origNVModify = (NVModifyIMP)replaceMethod("NVMTLBuffer", "didModifyRange:", (IMP)nvModifyRange);
    origNVCommit = (NVCommitIMP)replaceMethod("NVMTLCommandBuffer", "commit", (IMP)nvCommit);
    if (definesMethod("NVMTLTexture", "replaceRegion:mipmapLevel:withBytes:bytesPerRow:"))
        origNVReplace4 = (NVReplace4IMP)replaceMethod("NVMTLTexture", "replaceRegion:mipmapLevel:withBytes:bytesPerRow:", (IMP)nvReplace4);
    if (definesMethod("NVMTLTexture", "replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:"))
        origNVReplace6 = (NVReplace6IMP)replaceMethod("NVMTLTexture", "replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:", (IMP)nvReplace6);
    report("Kepler managed buffers and textures: kept from didModifyRange: / replaceRegion: until the next commit");
}
// 61. The Kepler driver's resolveCounters:inRange:destinationBuffer:destinationOffset: reads the sample buffer's result
// buffer without adding it to the command buffer's resources, so nothing makes it resident (a GPU fault, the context
// killed). Each resolve first copies 4 bytes of that buffer to a small buffer of the library's in the same encoder.
typedef void (*NVResolveCountersIMP)(id, SEL, id, NSRange, id, NSUInteger);
static NVResolveCountersIMP origNVResolveCounters;
static void nvResolveCounters(id self, SEL _cmd, id sampleBuffer, NSRange range, id destination, NSUInteger offset) {
    SEL resultSel = sel_registerName("counterResultBuffer");
    if ([sampleBuffer respondsToSelector:resultSel]) {
        id<MTLBuffer> results = ((id (*)(id, SEL))objc_msgSend)(sampleBuffer, resultSel);
        id<MTLDevice> device = results.device;
        static const void *const kScratchKey = &kScratchKey;
        id<MTLBuffer> scratch = nil;
        if (device) @synchronized(device) {
            scratch = objc_getAssociatedObject(device, kScratchKey);
            if (!scratch) {
                scratch = [device newBufferWithLength:16 options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
                if (scratch) objc_setAssociatedObject(device, kScratchKey, scratch, OBJC_ASSOCIATION_RETAIN);
            }
        }
        if (results.length >= 4 && scratch)
            [(id<MTLBlitCommandEncoder>)self copyFromBuffer:results sourceOffset:0 toBuffer:scratch destinationOffset:0 size:4];
    }
    NVO(origNVResolveCounters)(self, _cmd, sampleBuffer, range, destination, offset);
}
static void keplerResolveResidency(void) {
    static BOOL done;
    static const char *const kClass = "NVMTLBlitCommandEncoder_KEPLER_A", *const kSel = "resolveCounters:inRange:destinationBuffer:destinationOffset:";
    if (done || switchedOff("LEGACY_METAL_KEPLER_RESOLVE_RESIDENCY") || !definesMethod(kClass, kSel)) return;
    done = YES;
    origNVResolveCounters = (NVResolveCountersIMP)keplerSwizzle(kClass, kSel, (IMP)nvResolveCounters);
    report("Kepler counter resolves: result buffer made resident");
}

// Item 69's other half: the driver keeps drawing inside the viewport only through that tight guard band, since the
// pixel clip rectangle it gives the GPU (VIEWPORT_HORIZ / VERT, methods 0xc00 / 0xc04) is the render target, not the
// viewport. So the scissor rectangles the driver gets are the app's (none: unbounded) intersected with the viewports'
// (pixel centers inside).
typedef void (*ClipSetViewportIMP)(id, SEL, MTLViewport);
typedef void (*ClipSetViewportsIMP)(id, SEL, const MTLViewport *, NSUInteger);
typedef void (*ClipSetScissorIMP)(id, SEL, MTLScissorRect);
typedef void (*ClipSetScissorsIMP)(id, SEL, const MTLScissorRect *, NSUInteger);
static ClipSetViewportIMP origClipSetViewport;
static ClipSetViewportsIMP origClipSetViewports;
static ClipSetScissorIMP origClipSetScissor;
static ClipSetScissorsIMP origClipSetScissors;
static void nvClipSpan(double origin, double size, NSUInteger *lo, NSUInteger *hi) {  // the pixels whose centers are inside
    double a = ceil(origin - 0.5), b = ceil(origin + size - 0.5);
    a = fmin(fmax(a, 0), 16384), b = fmin(fmax(b, a), 16384);
    *lo = (NSUInteger)a, *hi = (NSUInteger)b;
}
static void nvClipApply(__unsafe_unretained id self, const NVClipState *st) {
    MTLScissorRect out[16];
    NSUInteger n = st->viewportCount;
    const MTLViewport *viewports = nvViewports(st);
    const MTLScissorRect *scissors = nvScissors(st);
    for (NSUInteger i = 0; i < n; i++) {
        NSUInteger x0, x1, y0, y1;
        nvClipSpan(viewports[i].originX, viewports[i].width, &x0, &x1);
        nvClipSpan(viewports[i].originY, viewports[i].height, &y0, &y1);
        if (st->scissorCount) {  // a single app rectangle serves every viewport, as the driver repeats slot 0
            MTLScissorRect r = scissors[i < st->scissorCount ? i : st->scissorCount - 1];
            x0 = MAX(x0, r.x), y0 = MAX(y0, r.y), x1 = MIN(x1, r.x + r.width), y1 = MIN(y1, r.y + r.height);
        }
        out[i] = (MTLScissorRect){x0, y0, x1 > x0 ? x1 - x0 : 0, y1 > y0 ? y1 - y0 : 0};
    }
    if (n == 1) NVO(origClipSetScissor)(self, @selector(setScissorRect:), out[0]);
    else if (n > 1) NVO(origClipSetScissors)(self, @selector(setScissorRects:count:), out, n);
}
static void nvDepthRange(__unsafe_unretained id self, const NVClipState *st);
static void clipSetViewport(__unsafe_unretained id self, SEL _cmd, MTLViewport viewport) {
    NVO(origClipSetViewport)(self, _cmd, viewport);
    NVClipState *st = &nvState(self)->clip;
    st->viewport = viewport, st->viewportCount = 1;
    nvClipApply(self, st);
    if (st->clampsDepth) nvDepthRange(self, st);
}
static void clipSetViewports(__unsafe_unretained id self, SEL _cmd, const MTLViewport *viewports, NSUInteger count) {
    NVO(origClipSetViewports)(self, _cmd, viewports, count);
    if (!viewports || !count) return;
    NVClipState *st = &nvState(self)->clip;
    if (count > 1 && !st->several) st->several = calloc(1, sizeof *st->several);
    st->viewportCount = MIN(count, (NSUInteger)kNVClips);
    memcpy((MTLViewport *)nvViewports(st), viewports, st->viewportCount * sizeof *viewports);
    nvClipApply(self, st);
    if (st->clampsDepth) nvDepthRange(self, st);
}
static void clipSetScissor(__unsafe_unretained id self, SEL _cmd, MTLScissorRect rect) {
    NVClipState *st = &nvState(self)->clip;
    st->scissor = rect, st->scissorCount = 1;
    if (st->viewportCount) nvClipApply(self, st);
    else NVO(origClipSetScissor)(self, _cmd, rect);
}
static void clipSetScissors(__unsafe_unretained id self, SEL _cmd, const MTLScissorRect *rects, NSUInteger count) {
    NVClipState *st = &nvState(self)->clip;
    if (rects && count) {
        if (count > 1 && !st->several) st->several = calloc(1, sizeof *st->several);
        st->scissorCount = MIN(count, (NSUInteger)kNVClips);
        memcpy((MTLScissorRect *)nvScissors(st), rects, st->scissorCount * sizeof *rects);
    }
    if (st->viewportCount && rects && count) nvClipApply(self, st);
    else NVO(origClipSetScissors)(self, _cmd, rects, count);
}

// 69. The Kepler driver makes the viewport itself the guard band, so triangles crossing its edge are clipped and drawn as fans whose
// seams run the fragment function once per part with part of the samples, and wide points centered outside are culled whole. The driver
// file is changed to a guard band 256 times the viewport, as nouveau has it (tools/fix_kepler_driver.py). The driver kept drawing inside
// the viewport only through the tight one: the scissors above do that now, and go in only with a changed driver. (n20, n23, n24)
static BOOL hasWideGuardBands(const struct mach_header_64 *driver) {
    // movl $0x1d, %eax; orl 0xad0(%rdi), %eax, or xorl for item 95
    return driverCode(driver, "\xb8\x1d\x00\x00\x00\x0b\x87", 7) || driverCode(driver, "\xb8\x1d\x00\x00\x00\x33\x87", 7);
}
static void keplerGuardBand(void) {
    static BOOL done;
    Class device = objc_getClass("NVMTLDevice");
    Dl_info info;
    static const char *const kRender = "NVMTLRenderCommandEncoder_KEPLER_A";
    if (done || switchedOff("LEGACY_METAL_KEPLER_VIEWPORT_SCISSOR") || !device || !dladdr((__bridge const void *)device, &info)) return;
    done = YES;  // looked for once: it reads the driver's whole code
    if (!hasWideGuardBands((const struct mach_header_64 *)info.dli_fbase)) return;
    origClipSetViewport = (ClipSetViewportIMP)keplerSwizzle(kRender, "setViewport:", (IMP)clipSetViewport);
    origClipSetViewports = (ClipSetViewportsIMP)keplerSwizzle(kRender, "setViewports:count:", (IMP)clipSetViewports);
    origClipSetScissor = (ClipSetScissorIMP)keplerSwizzle(kRender, "setScissorRect:", (IMP)clipSetScissor);
    origClipSetScissors = (ClipSetScissorsIMP)keplerSwizzle(kRender, "setScissorRects:count:", (IMP)clipSetScissors);
    report("Kepler guard band: scissors keep drawing inside the viewports");
}

// 70. The Kepler driver's setViewport: / setViewports:count: store z as scale |zfar - znear| and translate min(znear,
// zfar), so reversed depth ranges (Metal allows them; MoltenVK passes them on) weren't reversed. After the driver's
// setter such a viewport's z scale becomes zfar - znear and its translate znear, in the encoder's six-float state
// (scale x y z, translate x y z, 0x18 bytes apart from 0x950), the offset its setter reads first; both setters' code is
// checked for the stores this relies on. (n21)
typedef void (*NVSetViewportIMP)(id, SEL, MTLViewport);
typedef void (*NVSetViewportsIMP)(id, SEL, const MTLViewport *, NSUInteger);
static NVSetViewportIMP origNVSetViewport;
static NVSetViewportsIMP origNVSetViewports;
static ptrdiff_t nvRenderStateOffset = -1, nvRenderStateOffsetB = -1;  // _KEPLER_A, _KEPLER_B
static void nvReverseDepth(id self, const MTLViewport *viewports, NSUInteger count) {
    ptrdiff_t offset = nvIsKeplerB(self) ? nvRenderStateOffsetB : nvRenderStateOffset;
    if (offset < 0) return;
    char *state = *(char **)((char *)(__bridge void *)self + offset);
    for (NSUInteger i = 0; state && viewports && i < count && i < 16; i++)
        if (viewports[i].znear > viewports[i].zfar) {
            float *transform = (float *)(state + 0x950 + 0x18 * i);
            transform[2] = (float)(viewports[i].zfar - viewports[i].znear);
            transform[5] = (float)viewports[i].znear;
        }
}
static void nvSetViewport(id self, SEL _cmd, MTLViewport viewport) {
    NVO(origNVSetViewport)(self, _cmd, viewport);
    nvReverseDepth(self, &viewport, 1);
}
static void nvSetViewports(id self, SEL _cmd, const MTLViewport *viewports, NSUInteger count) {
    NVO(origNVSetViewports)(self, _cmd, viewports, count);
    nvReverseDepth(self, viewports, count);
}
// The ivar offset a Kepler setter loads first (push rbp; mov rbp, rsp; mov disp(%rip), %rax; mov (%rdi,%rax), %rax), if
// its first `length` bytes also hold every one of `stores`; -1 otherwise
static ptrdiff_t nvSetterStateOffset(const char *cls, const char *sel, size_t length, const unsigned char (*stores)[9], int storeCount) {
    Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(sel));
    const unsigned char *code = m ? (const unsigned char *)method_getImplementation(m) : NULL;
    Dl_info info;
    static const unsigned char kHead[7] = {0x55, 0x48, 0x89, 0xe5, 0x48, 0x8b, 0x05}, kLoad[4] = {0x48, 0x8b, 0x04, 0x07};
    if (!code || !dladdr(code, &info) || !strstr(info.dli_fname, "/GeForceMTLDriver.bundle/") || memcmp(code, kHead, 7) ||
        memcmp(code + 11, kLoad, 4))
        return -1;
    for (int s = 0; s < storeCount; s++) {
        BOOL found = NO;
        for (size_t i = 15; !found && i + 9 <= length; i++) found = !memcmp(code + i, stores[s], 9);
        if (!found) return -1;
    }
    int32_t displacement;
    memcpy(&displacement, code + 7, 4);
    return *(const ptrdiff_t *)(code + 11 + displacement);
}
static void keplerReversedDepth(void) {
    static BOOL done;
    static const char *const kClass = "NVMTLRenderCommandEncoder_KEPLER_A";
    if (done || switchedOff("LEGACY_METAL_KEPLER_REVERSED_DEPTH") || !definesMethod(kClass, "setViewport:") || !definesMethod(kClass, "setViewports:count:"))
        return;
    done = YES;
    // movupd %xmm0, 0x950(%rax) / movss %xmm1, 0x964(%rax) (padded to 9 with the next instruction's first byte), and the
    // array forms movupd %xmm2, 0x950(%rax,%rdi) / movss %xmm0, 0x964(%rax,%rdi)
    static const unsigned char kOne[2][9] = {{0x66, 0x0f, 0x11, 0x80, 0x50, 0x09, 0x00, 0x00, 0xf3}, {0xf3, 0x0f, 0x11, 0x90, 0x64, 0x09, 0x00, 0x00, 0xc6}};
    static const unsigned char kMany[2][9] = {{0x66, 0x0f, 0x11, 0x94, 0x38, 0x50, 0x09, 0x00, 0x00}, {0xf3, 0x0f, 0x11, 0x84, 0x38, 0x64, 0x09, 0x00, 0x00}};
    ptrdiff_t one = nvSetterStateOffset(kClass, "setViewport:", 0xb7, kOne, 2), many = nvSetterStateOffset(kClass, "setViewports:count:", 0xe8, kMany, 2);
    if (one < 0 || one != many) return;
    nvRenderStateOffset = one;
    static const char *const kClassB = "NVMTLRenderCommandEncoder_KEPLER_B";  // checked the same way; its setters are left as they are if not
    ptrdiff_t oneB = nvSetterStateOffset(kClassB, "setViewport:", 0xb7, kOne, 2), manyB = nvSetterStateOffset(kClassB, "setViewports:count:", 0xe8, kMany, 2);
    if (oneB >= 0 && oneB == manyB) nvRenderStateOffsetB = oneB;
    origNVSetViewport = (NVSetViewportIMP)keplerSwizzle(kClass, "setViewport:", (IMP)nvSetViewport);
    origNVSetViewports = (NVSetViewportsIMP)keplerSwizzle(kClass, "setViewports:count:", (IMP)nvSetViewports);
    report("Kepler reversed viewport depth ranges: setters wrapped");
}

// 95. With depth clipping off, depth has to be clamped to the viewport's depth range. The driver has the GPU clamp to [0, 1] (bit 0 of
// SET_VIEWPORT_CLIP_CONTROL, method 0x193c) and never sends the ranges. The driver file is changed to XOR its clip mode bits (0xad0 in the
// encoder's state) into that value instead of ORing them (tools/fix_kepler_driver.py), which is the same until bit 0 is set there. For an
// encoder that clamps to another range, this sets it and sends the ranges: SET_VIEWPORT_CLIP_MIN_Z / MAX_Z, methods 0xc08 / 0xc0c + 16 per
// viewport, in the driver's command space, after the driver's own check that a draw's 4096 bytes fit too. (n70)
typedef void (*NVSetDepthClipModeIMP)(id, SEL, MTLDepthClipMode);
static NVSetDepthClipModeIMP origNVSetDepthClipMode;
static ptrdiff_t nvClipStateOffset = -1, nvClipStateOffsetB = -1;  // _KEPLER_A, _KEPLER_B
static void (*nvMakeRoom)(void *commands);
static void nvDepthRange(__unsafe_unretained id self, const NVClipState *st) {
    const ptrdiff_t offset = nvIsKeplerB(self) ? nvClipStateOffsetB : nvClipStateOffset;
    char *state = nvMakeRoom && offset >= 0 ? *(char **)((char *)(__bridge void *)self + offset) : NULL;
    if (!state) return;
    enum { kViewports = 16, kWords = 3 * kViewports, kDraw = 0x1000 };
    const MTLViewport *const viewports = nvViewports(st);
    BOOL whole = YES;
    for (NSUInteger i = 0; i < st->viewportCount; i++)
        whole &= fmin(viewports[i].znear, viewports[i].zfar) == 0 && fmax(viewports[i].znear, viewports[i].zfar) == 1;
    uint32_t *const mode = (uint32_t *)(state + 0xad0);
    *mode = whole ? *mode & ~1u : *mode | 1;
    state[0x940] |= 1;  // the next draw sends the clip control again
    if (whole) return;
    char *commands = *(char **)(state + 0x20);
    if (*(char **)commands + kWords * 4 + kDraw >= *(char **)(commands + 0x88)) nvMakeRoom(commands);
    uint32_t *words = *(uint32_t **)commands;
    for (uint32_t i = 0; i < kViewports; i++) {  // the driver repeats viewport 0 in the slots that aren't set
        const MTLViewport *v = &viewports[i < st->viewportCount ? i : 0];
        const float range[2] = {(float)fmin(v->znear, v->zfar), (float)fmax(v->znear, v->zfar)};
        *words++ = 0x20020000 | (0xc08 + 16 * i) / 4;
        memcpy(words, range, sizeof range);
        words += 2;
    }
    *(uint32_t **)commands = words;
}
static void nvSetDepthClipMode(__unsafe_unretained id self, SEL _cmd, MTLDepthClipMode mode) {
    NVO(origNVSetDepthClipMode)(self, _cmd, mode);
    NVClipState *st = &nvState(self)->clip;
    st->clampsDepth = mode == MTLDepthClipModeClamp;
    if (st->clampsDepth) nvDepthRange(self, st);  // clipping: the driver has just written the mode without bit 0
}
static void keplerDepthRange(void) {
    static BOOL done;
    static const char *const kClass = "NVMTLRenderCommandEncoder_KEPLER_A", *const kClassB = "NVMTLRenderCommandEncoder_KEPLER_B", *const kSet = "setDepthClipMode:";
    Dl_info info;
    Class device = objc_getClass("NVMTLDevice");
    if (done || !origClipSetViewport || !device || switchedOff("LEGACY_METAL_KEPLER_DEPTH_RANGE") || !definesMethod(kClass, kSet) ||
        !dladdr((__bridge const void *)device, &info))
        return;  // item 69 knows the viewports
    done = YES;
    const struct mach_header_64 *driver = (const struct mach_header_64 *)info.dli_fbase;
    if (!driverCode(driver, "\xb8\x1d\x00\x00\x00\x33\x87", 7)) return;
    void (*const makeRoom)(void *) = nvRoomFunction(driver);
    if (!makeRoom) return;
    // movl %esi, 0xad0(%rax), with the next instructions' first bytes
    static const unsigned char kMode[1][9] = {{0x89, 0xb0, 0xd0, 0x0a, 0x00, 0x00, 0xff, 0xc9, 0x75}};
    nvClipStateOffset = nvSetterStateOffset(kClass, kSet, 0x3e, kMode, 1);
    if (nvClipStateOffset < 0) return;
    nvClipStateOffsetB = nvSetterStateOffset(kClassB, kSet, 0x3e, kMode, 1);
    nvMakeRoom = makeRoom;
    origNVSetDepthClipMode = (NVSetDepthClipModeIMP)keplerSwizzle(kClass, kSet, (IMP)nvSetDepthClipMode);
    report("Kepler depth clamp: to the viewports' depth ranges");
}

// 71. Kepler's 2x and 8x sample patterns use the standard positions in another order than Metal reports
// (getDefaultSamplePositions:count:, only in _MTLDevice). NVMTLDevice gets its own, with the order measured
// on a GTX 770 for 2 and 8 samples (n22) and Metal's for other counts.
typedef void (*SamplePositionsIMP)(id, SEL, MTLSamplePosition *, NSUInteger);
static SamplePositionsIMP origSamplePositions;
static void nvSamplePositions(id self, SEL _cmd, MTLSamplePosition *positions, NSUInteger count) {
    static const MTLSamplePosition k2[2] = {{0.25f, 0.25f}, {0.75f, 0.75f}};
    static const MTLSamplePosition k8[8] = {{0.0625f, 0.4375f}, {0.3125f, 0.1875f}, {0.1875f, 0.8125f}, {0.4375f, 0.6875f},
                                            {0.5625f, 0.3125f}, {0.9375f, 0.0625f}, {0.6875f, 0.9375f}, {0.8125f, 0.5625f}};
    if (positions && count == 2) memcpy(positions, k2, sizeof k2);
    else if (positions && count == 8) memcpy(positions, k8, sizeof k8);
    else origSamplePositions(self, _cmd, positions, count);
}
static void keplerSamplePositions(void) {
    static BOOL done;
    Class device = objc_getClass("NVMTLDevice");
    SEL sel = sel_registerName("getDefaultSamplePositions:count:");
    Method inherited = device ? class_getInstanceMethod(device, sel) : NULL;
    if (done || switchedOff("LEGACY_METAL_KEPLER_SAMPLE_POSITIONS") || !inherited || definesMethod("NVMTLDevice", "getDefaultSamplePositions:count:") ||
        !definesMethod("NVMTLRenderCommandEncoder_KEPLER_A", "setViewport:"))
        return;
    done = YES;
    origSamplePositions = (SamplePositionsIMP)method_getImplementation(inherited);
    if (class_addMethod(device, sel, (IMP)nvSamplePositions, method_getTypeEncoding(inherited)))
        report("Kepler 2x / 8x sample positions: reported in the hardware's order");
}
static void keplerVisibilitySums(void) {
    static BOOL done;
    static const char *const kBuffer = "NVMTLCommandBuffer", *const kRender = "NVMTLRenderCommandEncoder_KEPLER_A";
    if (done || switchedOff("LEGACY_METAL_KEPLER_VISIBILITY_SUM") || !definesMethod(kBuffer, "renderCommandEncoderWithDescriptor:") ||
        !definesMethod(kRender, "endEncoding") || !definesMethod(kRender, "setVisibilityResultMode:offset:"))
        return;
    done = YES;
    struct { const char *sel; IMP hook; IMP *orig; } draws[] = {
        {"drawPrimitives:vertexStart:vertexCount:", (IMP)visDrawP, (IMP *)&visOrigDrawP},
        {"drawPrimitives:vertexStart:vertexCount:instanceCount:", (IMP)visDrawPI, (IMP *)&visOrigDrawPI},
        {"drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:", (IMP)visDrawPIB, (IMP *)&visOrigDrawPIB},
        {"drawPrimitives:indirectBuffer:indirectBufferOffset:", (IMP)visDrawPInd, (IMP *)&visOrigDrawPInd},
        {"drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:", (IMP)visDrawX, (IMP *)&visOrigDrawX},
        {"drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:", (IMP)visDrawXI, (IMP *)&visOrigDrawXI},
        {"drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:", (IMP)visDrawXIB, (IMP *)&visOrigDrawXIB},
        {"drawIndexedPrimitives:indexType:indexBuffer:indexBufferOffset:indirectBuffer:indirectBufferOffset:", (IMP)visDrawXInd, (IMP *)&visOrigDrawXInd},
        {kDrawPatches, (IMP)visDrawPa, (IMP *)&visOrigDrawPa},
        {kDrawPatchesIndirect, (IMP)visDrawPaInd, (IMP *)&visOrigDrawPaInd},
        {kDrawIndexedPatches, (IMP)visDrawXPa, (IMP *)&visOrigDrawXPa},
        {kDrawIndexedPatchesIndirect, (IMP)visDrawXPaInd, (IMP *)&visOrigDrawXPaInd},
    };
    for (unsigned i = 0; i < sizeof draws / sizeof *draws; i++)
        if (definesMethod(kRender, draws[i].sel)) *draws[i].orig = keplerSwizzle(kRender, draws[i].sel, draws[i].hook);
    visOrigMode = (VisModeIMP)keplerSwizzle(kRender, "setVisibilityResultMode:offset:", (IMP)visSetMode);
    visOrigEndEncoding = (EndEncodingIMP)keplerSwizzle(kRender, "endEncoding", (IMP)visEndEncoding);
    visOrigEncoder = (RenderEncoderIMP)replaceMethod(kBuffer, "renderCommandEncoderWithDescriptor:", (IMP)visRenderEncoder);
    report("Kepler visibility results: per-draw slots summed at the end of each pass");
    // the end of a count: movabsq $0x12001054c, %rcx (CLEAR_REPORT_VALUE); movq %rcx, 0x28(%rax); movl $0x80060081, 0x30(%rax)
    static const char kCounted[] = "\x48\xb9\x4c\x05\x01\x20\x01\x00\x00\x00\x48\x89\x48\x28\xc7\x40\x30\x81\x00\x06\x80";
    Dl_info info;
    Ivar renderer = class_getInstanceVariable(objc_getClass(kRender), "m_renderer");
    if (renderer && !switchedOff("LEGACY_METAL_KEPLER_VISIBILITY_EARLY") && dladdr((__bridge const void *)objc_getClass(kRender), &info) &&
        driverCode((const struct mach_header_64 *)info.dli_fbase, kCounted, sizeof kCounted - 1) &&
        (visMakeRoom = nvRoomFunction((const struct mach_header_64 *)info.dli_fbase))) {
        visRendererOffset = ivar_getOffset(renderer);
        report("Kepler visibility results: draws that write nothing are counted before the fragment function");
    }
    static const char *const kParallel = "NVMTLParallelRenderCommandEncoder_KEPLER_A", *const kMake = "parallelRenderCommandEncoderWithDescriptor:";
    if (switchedOff("LEGACY_METAL_KEPLER_PARALLEL_VISIBILITY") || !definesMethod(kBuffer, kMake) || !definesMethod(kParallel, "renderCommandEncoder") ||
        !definesMethod(kParallel, "endEncoding"))
        return;
    visOrigPart = (id (*)(id, SEL))keplerSwizzle(kParallel, "renderCommandEncoder", (IMP)visPart);
    visOrigParallelEnd = (EndEncodingIMP)keplerSwizzle(kParallel, "endEncoding", (IMP)visParallelEnd);
    visOrigParallelEncoder = (RenderEncoderIMP)replaceMethod(kBuffer, kMake, (IMP)visParallelEncoder);
}

// 124. The GPU's front end reads the command stream ahead of the draws, and the driver puts the arguments of an indirect draw into the stream as an entry that points into the
// app's buffer. So after a memory barrier inside a render pass, a draw still got the arguments from before an earlier draw had written them. Now the first indirect
// draw after a barrier sends SET_REFERENCE, which makes the front end wait until the GPU is idle, and sets the sync bit in the entry for its arguments: they
// are fetched once all before them is done. NVIDIA's kernel part does the same between passes (nvFermiHAL::GpCallSync), and Mesa with NO_PREFETCH.
// LEGACY_METAL_KEPLER_LATE_ARGUMENTS=0: off. Tests: a54, n123.
static ptrdiff_t nvLateRenderer, nvLateResource;
static void (*nvLateRoom)(void *commands);
static inline char *nvCommandsOf(__unsafe_unretained id encoder) {
    enum { kCommands = 0x20 };
    const char *renderer = *(const char *const *)((const char *)(__bridge const void *)encoder + nvLateRenderer);
    return renderer ? *(char *const *)(renderer + kCommands) : NULL;
}
static inline char *nvWaitForArguments(__unsafe_unretained id encoder) {  // the commands, if the next arguments have to be fetched late
    enum { kRoomEnd = 0x88, kSetReference = 0x20010000 | 0x50 / 4 };
    NVEncoderState state = nvState(encoder);
    if (!state->hadBarrier) return NULL;
    state->hadBarrier = NO;
    char *commands = nvCommandsOf(encoder);
    if (!commands) return NULL;
    if (*(char **)commands + 8 >= *(char **)(commands + kRoomEnd)) nvLateRoom(commands);
    uint32_t **at = (uint32_t **)commands;
    *(*at)++ = kSetReference;
    *(*at)++ = 0;
    return commands;
}
static void nvFetchLate(const char *commands, __unsafe_unretained id<MTLBuffer> arguments, NSUInteger offset) {  // the entry written last is the arguments'
    enum { kEntriesEnd = 0x60, kAddress = 8, kSync = 1u << 31 };
    const uint64_t address = *(const uint64_t *)((const char *)(__bridge const void *)arguments + nvLateResource + kAddress) + offset;
    uint32_t *entry = *(uint32_t *const *)(commands + kEntriesEnd) - 2;
    if (entry[0] == ((uint32_t)address & ~3u) && (entry[1] & 0xff) == (address >> 32 & 0xff)) entry[1] |= kSync;
}
#define NV_INDIRECT_DRAW(name, params, args)                                                                             \
    static VisDraw##name##IMP nvOrigLate##name;                                                                          \
    static void nvLate##name params {                                                                                    \
        const char *commands = nvWaitForArguments(self);                                                                 \
        NVO(nvOrigLate##name) args;                                                                                      \
        if (commands) nvFetchLate(commands, NV_INDIRECT_BUFFER, o);                                                      \
    }
#define NV_INDIRECT_BUFFER ib
NV_INDIRECT_DRAW(PInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, __unsafe_unretained id ib, NSUInteger o), (self, _cmd, t, ib, o))
#undef NV_INDIRECT_BUFFER
#define NV_INDIRECT_BUFFER indirect
NV_INDIRECT_DRAW(XInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger t, NSUInteger it, __unsafe_unretained id ib, NSUInteger io, __unsafe_unretained id indirect, NSUInteger o), (self, _cmd, t, it, ib, io, indirect, o))
NV_INDIRECT_DRAW(PaInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger n, __unsafe_unretained id pb, NSUInteger po, __unsafe_unretained id indirect, NSUInteger o), (self, _cmd, n, pb, po, indirect, o))
NV_INDIRECT_DRAW(XPaInd, (__unsafe_unretained id self, SEL _cmd, NSUInteger n, __unsafe_unretained id pb, NSUInteger po, __unsafe_unretained id ib, NSUInteger io, __unsafe_unretained id indirect, NSUInteger o),
                 (self, _cmd, n, pb, po, ib, io, indirect, o))
#undef NV_INDIRECT_BUFFER
typedef void (*NVScopeBarrierIMP)(id, SEL, MTLBarrierScope, MTLRenderStages, MTLRenderStages);
typedef void (*NVResourceBarrierIMP)(id, SEL, const id<MTLResource> *, NSUInteger, MTLRenderStages, MTLRenderStages);
static NVScopeBarrierIMP nvOrigScopeBarrier;
static NVResourceBarrierIMP nvOrigResourceBarrier;
static void nvScopeBarrier(__unsafe_unretained id self, SEL _cmd, MTLBarrierScope scope, MTLRenderStages after, MTLRenderStages before) {
    NVO(nvOrigScopeBarrier)(self, _cmd, scope, after, before);
    if (scope & MTLBarrierScopeBuffers) nvState(self)->hadBarrier = YES;
}
static void nvResourceBarrier(__unsafe_unretained id self, SEL _cmd, const id<MTLResource> *resources, NSUInteger count, MTLRenderStages after, MTLRenderStages before) {
    NVO(nvOrigResourceBarrier)(self, _cmd, resources, count, after, before);
    nvState(self)->hadBarrier = YES;
}
static void keplerLateArguments(void) {
    static const char *const kRender = "NVMTLRenderCommandEncoder_KEPLER_A", *const kScope = "memoryBarrierWithScope:afterStages:beforeStages:",
                      *const kResources = "memoryBarrierWithResources:count:afterStages:beforeStages:";
    // an entry as the driver writes it: movzbl %r14b, %esi; shll $8, %r13d; andl $0x7ffffc00, %r13d; addl %r13d, %esi; addl $0x200, %esi; movl %esi, 4(%rax)
    static const char kEntry[] = "\x41\x0f\xb6\xf6\x41\xc1\xe5\x08\x41\x81\xe5\x00\xfc\xff\x7f\x44\x01\xee\x81\xc6\x00\x02\x00\x00\x89\x70\x04";
    Dl_info info;
    const Ivar renderer = class_getInstanceVariable(objc_getClass(kRender), "m_renderer"), resource = class_getInstanceVariable(objc_getClass("MTLIOAccelResource"), "_res");
    if (nvOrigScopeBarrier || !renderer || !resource || switchedOff("LEGACY_METAL_KEPLER_LATE_ARGUMENTS") || !definesMethod(kRender, kScope) || !definesMethod(kRender, kResources) ||
        !dladdr((__bridge const void *)objc_getClass(kRender), &info))
        return;
    const struct mach_header_64 *driver = (const struct mach_header_64 *)info.dli_fbase;
    if (!driverCode(driver, kEntry, sizeof kEntry - 1) || !(nvLateRoom = nvRoomFunction(driver))) return;
    nvLateRenderer = ivar_getOffset(renderer);
    nvLateResource = ivar_getOffset(resource);
    nvOrigLatePInd = (VisDrawPIndIMP)keplerSwizzle(kRender, "drawPrimitives:indirectBuffer:indirectBufferOffset:", (IMP)nvLatePInd);
    nvOrigLateXInd = (VisDrawXIndIMP)keplerSwizzle(kRender, "drawIndexedPrimitives:indexType:indexBuffer:indexBufferOffset:indirectBuffer:indirectBufferOffset:", (IMP)nvLateXInd);
    nvOrigLatePaInd = (VisDrawPaIndIMP)keplerSwizzle(kRender, kDrawPatchesIndirect, (IMP)nvLatePaInd);
    nvOrigLateXPaInd = (VisDrawXPaIndIMP)keplerSwizzle(kRender, kDrawIndexedPatchesIndirect, (IMP)nvLateXPaInd);
    nvOrigResourceBarrier = (NVResourceBarrierIMP)keplerSwizzle(kRender, kResources, (IMP)nvResourceBarrier);
    nvOrigScopeBarrier = (NVScopeBarrierIMP)keplerSwizzle(kRender, kScope, (IMP)nvScopeBarrier);
    report("Kepler: draws after a barrier get the arguments written before it");
}

// 90. Kepler's driver keeps one ZCULL region (the GPU's coarse depth test) for a depth texture with all its levels and
// views, so a pass that loads a level depth was drawn into before another level, or a layer before another one through a
// view, is tested against the other's values: pixels drawn or missing where they shouldn't be. The driver's texture object
// has a flag to start each pass with an empty region, set only for views of cube faces. A pass sets it for its depth
// texture if that, or the texture it's a view of, has levels, layers or faces, after finding the driver's test of the flag
// (testb $4, 0x371(%rax); je; mov 0x2d8(%rax), %r15). LEGACY_METAL_KEPLER_DEPTH_LEVELS=0 leaves the driver's. Tests: s105, n63.
static RenderEncoderIMP origNVDepthEncoder, origNVDepthParallelEncoder;
static void nvEmptyDepthRegion(id<MTLTexture> texture) {
    id<MTLTexture> root = texture;
    while (root.parentTexture) root = root.parentTexture;
    if (root.mipmapLevelCount < 2 && root.arrayLength < 2 && root.textureType != MTLTextureTypeCube && root.textureType != MTLTextureTypeCubeArray) return;
    uint8_t *object = [texture isKindOfClass:objc_getClass("NVMTLTexture")] ? (uint8_t *)nvDriverObject(texture) : NULL;
    if (object && !(__atomic_load_n(object + 0x371, __ATOMIC_RELAXED) & 4)) __atomic_fetch_or(object + 0x371, 4, __ATOMIC_RELAXED);
}
static void nvEmptyDepthRegions(__unsafe_unretained MTLRenderPassDescriptor *pass) {
    if (!(nvPassHas(pass) & kPassHasDepthLevels)) return;
    nvEmptyDepthRegion(pass.depthAttachment.texture);
    nvEmptyDepthRegion(pass.stencilAttachment.texture);
}
static id nvDepthEncoder(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained MTLRenderPassDescriptor *pass) {
    nvEmptyDepthRegions(pass);
    return origNVDepthEncoder(self, _cmd, pass);
}
static id nvDepthParallelEncoder(id self, SEL _cmd, MTLRenderPassDescriptor *pass) {
    nvEmptyDepthRegions(pass);
    return origNVDepthParallelEncoder(self, _cmd, pass);
}
static void keplerDepthLevels(void) {
    static const char *const kBuffer = "NVMTLCommandBuffer", *const kOne = "renderCommandEncoderWithDescriptor:",
                      *const kParallel = "parallelRenderCommandEncoderWithDescriptor:";
    static const unsigned char kTest[8] = {0xf6, 0x80, 0x71, 0x03, 0x00, 0x00, 0x04, 0x74}, kRegion[7] = {0x4c, 0x8b, 0xb8, 0xd8, 0x02, 0x00, 0x00};
    Dl_info driver;
    if (origNVDepthEncoder || nvResourceOffset < 0 || switchedOff("LEGACY_METAL_KEPLER_DEPTH_LEVELS") || !definesMethod(kBuffer, kOne) ||
        !dladdr((__bridge const void *)objc_getClass("NVMTLTexture"), &driver))
        return;
    unsigned long size = 0;
    const unsigned char *text = getsectiondata((const struct mach_header_64 *)driver.dli_fbase, "__TEXT", "__text", &size), *at = text;
    while (at && (at = memmem(at, (size_t)(text + size - at), kTest, sizeof kTest)) && (text + size - at < 16 || memcmp(at + 9, kRegion, sizeof kRegion))) at++;
    if (!at) return;
    origNVDepthEncoder = (RenderEncoderIMP)replaceMethod(kBuffer, kOne, (IMP)nvDepthEncoder);
    if (definesMethod(kBuffer, kParallel)) origNVDepthParallelEncoder = (RenderEncoderIMP)replaceMethod(kBuffer, kParallel, (IMP)nvDepthParallelEncoder);
    report("Kepler depth textures with levels or layers: passes start with an empty ZCULL region");
}

// 108. An encoder with depth or stencil stores its texture's ZCULL region when it ends, and the next one loads it. The driver leaves that
// out for the parts of a parallel pass, so each part, and every pass after it, was tested against the region as it was before the pass:
// farther objects covered nearer ones, or nearer ones were missing. Parts store it too, in the same way (STORE_ZCULL, method 0x1464, and
// PIPE_NOP), once the driver's code that leaves it out has been found. LEGACY_METAL_KEPLER_PARALLEL_DEPTH=0 leaves it. Test: n102.
static EndEncodingIMP origNVDepthPartEnd;
static ptrdiff_t nvDepthRendererOffset = -1;
static void (*nvDepthMakeRoom)(void *commands);
static void nvDepthPartEnd(__unsafe_unretained id self, SEL _cmd) {
    enum { kObject = 0x18, kCommands = 0x20, kDepth = 0xde0, kStencil = 0xe40, kIsPart = 0xa61, kRegion = 0x2d8, kStored = 4, kRoomEnd = 0x88 };
    const char *renderer = *(const char *const *)((const char *)(__bridge const void *)self + nvDepthRendererOffset);
    const char *object = renderer ? *(const char *const *)(renderer + kObject) : NULL;
    if (object && object[kIsPart]) {
        static const uint32_t kStore[4] = {0x20010000 | 0x1464 / 4, 0, 0x20010000 | 0x1a2c / 4, 0};
        const char *texture = *(const char *const *)(renderer + kDepth) ?: *(const char *const *)(renderer + kStencil);
        char *region = texture ? *(char *const *)(texture + kRegion) : NULL, *commands = *(char *const *)(renderer + kCommands);
        if (region && commands) {
            if (*(char **)commands + sizeof kStore >= *(char **)(commands + kRoomEnd)) nvDepthMakeRoom(commands);
            memcpy(*(char **)commands, kStore, sizeof kStore);
            *(char **)commands += sizeof kStore;
            __atomic_store_n(region + kStored, 1, __ATOMIC_RELAXED);
        }
    }
    NVO(origNVDepthPartEnd)(self, _cmd);
}
static void keplerParallelDepth(void) {
    static const char *const kRender = "NVMTLRenderCommandEncoder_KEPLER_A";
    // the end of an encoder: movq 0x18(%r12), %rax; cmpb $0, 0xa61(%rax); jne; then from kStoreAt the depth texture (0xde0) or the stencil's
    // (0xe40), its region (0x2d8), the commands (0x20(%r12)) and their room; callq at kCallAt; movb $1, 4(%rbx) at kStoredAt
    static const char kPart[] = "\x49\x8b\x44\x24\x18\x80\xb8\x61\x0a\x00\x00\x00\x0f\x85",
                      kStore[] = "\x49\x8b\x84\x24\xe0\x0d\x00\x00\x48\x85\xc0\x74\x0a\x4d\x8d\xbc\x24\xe0\x0d\x00\x00\xeb\x14\x4d\x8d\xbc\x24\x40\x0e\x00\x00"
                                 "\x49\x8b\x07\x48\x85\xc0\x0f\x84\x94\x00\x00\x00\x48\x8b\x98\xd8\x02\x00\x00\x48\x85\xdb\x74\x37\x49\x8b\x7c\x24\x20"
                                 "\x48\x8b\x07\x48\x8d\x48\x10\x48\x3b\x8f\x88\x00\x00\x00\x72\x0d\xe8",
                      kStored[] = "\x48\x83\xc0\x10\x48\x89\x07\xc6\x43\x04\x01";
    enum { kStoreAt = 18, kCallAt = kStoreAt + sizeof kStore - 1, kStoredAt = kCallAt + 4 + 18 };
    Dl_info info;
    Ivar renderer = class_getInstanceVariable(objc_getClass(kRender), "m_renderer");
    if (origNVDepthPartEnd || !renderer || switchedOff("LEGACY_METAL_KEPLER_PARALLEL_DEPTH") || !definesMethod(kRender, "endEncoding") ||
        !dladdr((__bridge const void *)objc_getClass(kRender), &info))
        return;
    const unsigned char *code = driverCode((const struct mach_header_64 *)info.dli_fbase, kPart, sizeof kPart - 1);
    if (!code || memcmp(code + kStoreAt, kStore, sizeof kStore - 1) || memcmp(code + kStoredAt, kStored, sizeof kStored - 1)) return;
    int32_t distance;
    memcpy(&distance, code + kCallAt, 4);
    nvDepthMakeRoom = (void (*)(void *))(uintptr_t)(code + kCallAt + 4 + distance);
    nvDepthRendererOffset = ivar_getOffset(renderer);
    origNVDepthPartEnd = (EndEncodingIMP)keplerSwizzle(kRender, "endEncoding", (IMP)nvDepthPartEnd);
    report("Kepler parallel passes with depth: parts store their ZCULL region");
}

// 91. Kepler's driver clears a pass's attachments only in the pass's first part, which it knows by the number of sub-encoders
// made before it. But that counts all parallel encoders of the command buffer, so after a parallel pass with a sub-encoder
// every later pass, parallel or not, keeps what its attachments held where it should clear them. While an encoder is made, the
// driver's object gets the number within the encoder's own pass. The driver's code that picks the number, counts and marks the
// counted ones must be found first. LEGACY_METAL_KEPLER_PARALLEL_CLEARS=0 leaves the driver's. Test: n64.
enum { kNVParts = 0xa50, kNVPartsJoined = 0xa58, kNVPartNumber = 0xa5c, kNVIsPart = 0xa61 };  // in the driver's command buffer object
typedef void *(*NVPassInitIMP)(void *, SEL, void *, void *);  // no ARC: an init takes over self and returns it retained
typedef id (*NVPartIMP)(id, SEL);
static NVPassInitIMP origNVPassInit;
static NVPartIMP origNVPart;
static EndEncodingIMP origNVParallelEnd;
static ptrdiff_t nvBufferObjectOffset = -1, nvParallelBufferOffset = -1;
static __thread uint32_t nvPartsBefore, nvPartsInPass;  // of the parallel pass whose part or end this thread is encoding
static uint32_t nvParallelCount(__unsafe_unretained id encoder, int field) {
    const char *buffer = *(const char *const *)((const char *)(__bridge const void *)encoder + nvParallelBufferOffset);
    const char *object = buffer ? *(const char *const *)(buffer + nvBufferObjectOffset) : NULL;
    return object ? *(const uint32_t *)(object + field) : 0;
}
static void *nvPassInit(void *self, SEL _cmd, void *buffer, void *pass) {
    const NVPassInitIMP orig = NVOR(origNVPassInit, (__bridge id)self);
    char *object = buffer ? *(char **)((char *)buffer + nvBufferObjectOffset) : NULL;
    if (!object) return orig(self, _cmd, buffer, pass);
    const BOOL part = object[kNVIsPart];
    uint32_t *number = (uint32_t *)(object + (part ? kNVPartNumber : kNVParts)), all = *number;
    *number = part ? all - nvPartsBefore : nvPartsInPass;
    void *encoder = orig(self, _cmd, buffer, pass);
    *number = all;
    return encoder;
}
static id nvPart(id self, SEL _cmd) {
    nvPartsBefore = nvParallelCount(self, kNVPartsJoined);
    id part = NVO(origNVPart)(self, _cmd);
    nvPartsBefore = 0;
    return part;
}
static void nvParallelEnd(id self, SEL _cmd) {  // makes one more encoder, on the command buffer itself, that ends the pass
    nvPartsInPass = nvParallelCount(self, kNVParts) - nvParallelCount(self, kNVPartsJoined);
    NVO(origNVParallelEnd)(self, _cmd);
    nvPartsInPass = 0;
}
static void keplerParallelClears(void) {
    static const char *const kRender = "NVMTLRenderCommandEncoder_KEPLER_A", *const kParallel = "NVMTLParallelRenderCommandEncoder_KEPLER_A",
                      *const kInit = "initWithCommandBuffer:descriptor:", *const kPart = "renderCommandEncoder";
    static const unsigned char kPick[] = {0x80, 0xb8, 0x61, 0x0a, 0, 0, 0, 0xb9, 0x50, 0x0a, 0, 0, 0xba, 0x5c, 0x0a, 0, 0, 0x48, 0x0f, 0x44, 0xd1},
                               kCount[] = {0x8b, 0x83, 0x50, 0x0a, 0, 0, 0x89, 0x81, 0x5c, 0x0a, 0, 0},
                               kJoin[] = {0x41, 0x8b, 0x85, 0x50, 0x0a, 0, 0, 0x41, 0x89, 0x85, 0x58, 0x0a, 0, 0};
    Dl_info driver;
    Ivar object = class_getInstanceVariable(objc_getClass("NVMTLCommandBuffer"), "_cmdbuf"),
         buffer = class_getInstanceVariable(objc_getClass(kParallel), "_commandBuffer");
    if (origNVPassInit || !object || !buffer || switchedOff("LEGACY_METAL_KEPLER_PARALLEL_CLEARS") || !definesMethod(kRender, kInit) ||
        !definesMethod(kParallel, kPart) || !definesMethod(kParallel, "endEncoding") ||
        !dladdr((__bridge const void *)objc_getClass(kParallel), &driver))
        return;
    unsigned long size = 0;
    const unsigned char *text = getsectiondata((const struct mach_header_64 *)driver.dli_fbase, "__TEXT", "__text", &size);
    if (!text || !memmem(text, size, kPick, sizeof kPick) || !memmem(text, size, kCount, sizeof kCount) || !memmem(text, size, kJoin, sizeof kJoin)) return;
    nvBufferObjectOffset = ivar_getOffset(object);
    nvParallelBufferOffset = ivar_getOffset(buffer);
    origNVPart = (NVPartIMP)keplerSwizzle(kParallel, kPart, (IMP)nvPart);
    origNVParallelEnd = (EndEncodingIMP)keplerSwizzle(kParallel, "endEncoding", (IMP)nvParallelEnd);
    origNVPassInit = (NVPassInitIMP)keplerSwizzle(kRender, kInit, (IMP)nvPassInit);
    report("Kepler passes after a parallel one clear their attachments");
}

// 100. Each part of a parallel pass is encoded into a command buffer of its own, which Metal counts against the queue's
// limit (64 by default, one of them the pass's own) until the pass's command buffer is gone: the 64th part in one command buffer waited for ever, in
// the process, for a place only its own command buffer could free. A part's command buffer is never committed by itself,
// so its place is given back as soon as it is made (Metal's own flag says whether it holds one, and is cleared so that it
// isn't given back twice). LEGACY_METAL_KEPLER_PARALLEL_PARTS=0 leaves it. Test: n75.
static id (*origNVPartSlot)(id, SEL);
static ptrdiff_t nvHoldsSlotOffset = -1, nvQueueSemaphoreOffset = -1;
static id nvPartSlot(id self, SEL _cmd) {
    id part = NVO(origNVPartSlot)(self, _cmd);
    static SEL sel;
    if (!sel) sel = @selector(commandBuffer);
    id buffer = [part respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(part, sel) : nil;  // the part's own one
    if (!buffer || ![self respondsToSelector:sel] || buffer == ((id (*)(id, SEL))objc_msgSend)(self, sel) ||
        ![buffer isKindOfClass:objc_getClass("_MTLCommandBuffer")])
        return part;
    id queue = [(id<MTLCommandBuffer>)buffer commandQueue];
    char *holds = (char *)(__bridge void *)buffer + nvHoldsSlotOffset;
    if (![queue isKindOfClass:objc_getClass("_MTLCommandQueue")] || !__atomic_exchange_n(holds, 0, __ATOMIC_RELAXED)) return part;
    dispatch_semaphore_t places = (__bridge dispatch_semaphore_t)*(void **)((char *)(__bridge void *)queue + nvQueueSemaphoreOffset);
    if (places) dispatch_semaphore_signal(places);
    else *holds = 1;
    return part;
}
static void keplerParallelParts(void) {
    static const char *const kParallel = "NVMTLParallelRenderCommandEncoder_KEPLER_A", *const kPart = "renderCommandEncoder";
    Ivar holds = class_getInstanceVariable(objc_getClass("_MTLCommandBuffer"), "_needsCommandBufferSemaphoreSignal"),
         places = class_getInstanceVariable(objc_getClass("_MTLCommandQueue"), "_commandBufferSemaphore");
    if (origNVPartSlot || !holds || !places || strcmp(ivar_getTypeEncoding(holds), "c") || ivar_getTypeEncoding(places)[0] != '@' ||
        switchedOff("LEGACY_METAL_KEPLER_PARALLEL_PARTS") || !definesMethod(kParallel, kPart))
        return;
    nvHoldsSlotOffset = ivar_getOffset(holds);
    nvQueueSemaphoreOffset = ivar_getOffset(places);
    origNVPartSlot = (id (*)(id, SEL))keplerSwizzle(kParallel, kPart, (IMP)nvPartSlot);
    report("Kepler parallel passes: parts don't count as the queue's command buffers");
}

// 107. The samplers written in a shader are put into a store of the command buffer's when it is used, behind a copy of all the app's,
// and the GPU is told a store's address when one is started. The parts of a parallel pass have stores of their own, so whatever came
// after such a pass in the command buffer read its own samplers from the last part's: textures lost their mip levels, for one. The app's
// samplers have the same places in every store. A command buffer starts a new store when the app has made samplers since, which the
// driver sees by their number: with an impossible one, the encoder that ends the pass starts one and tells the GPU.
// LEGACY_METAL_KEPLER_PARALLEL_SAMPLERS=0 leaves it. Test: n101.
enum { kNVCommands = 0x130, kNVSamplersCopied = 0x294 };  // in the driver's command buffer object; in the object with its commands
static EndEncodingIMP origNVParallelSamplersEnd;
static void nvParallelSamplersEnd(id self, SEL _cmd) {
    const char *buffer = *(const char *const *)((const char *)(__bridge const void *)self + nvParallelBufferOffset);
    const char *object = buffer ? *(const char *const *)(buffer + nvBufferObjectOffset) : NULL;
    char *commands = object ? *(char *const *)(object + kNVCommands) : NULL;
    if (commands) *(uint32_t *)(commands + kNVSamplersCopied) = UINT32_MAX;
    NVO(origNVParallelSamplersEnd)(self, _cmd);
}
static void keplerParallelSamplers(void) {
    static const char *const kParallel = "NVMTLParallelRenderCommandEncoder_KEPLER_A";
    // an encoder takes the command buffer's object and its commands (movq %r14, 0x18(%rbx); movq 0x130(%r14), %rax; movq %rax, 0x20(%rbx)),
    // and the numbers are compared (movl 0x294(%rbx), %eax; movq 0x10(%rbx), %rcx; cmpl 0xaf8(%rcx), %eax)
    static const char kTake[] = "\x4c\x89\x73\x18\x49\x8b\x86\x30\x01\x00\x00\x48\x89\x43\x20",
                      kCompare[] = "\x8b\x83\x94\x02\x00\x00\x48\x8b\x4b\x10\x3b\x81\xf8\x0a\x00\x00";
    Dl_info info;
    Ivar object = class_getInstanceVariable(objc_getClass("NVMTLCommandBuffer"), "_cmdbuf"),
         buffer = class_getInstanceVariable(objc_getClass(kParallel), "_commandBuffer");
    if (origNVParallelSamplersEnd || !object || !buffer || switchedOff("LEGACY_METAL_KEPLER_PARALLEL_SAMPLERS") || !definesMethod(kParallel, "endEncoding") ||
        !dladdr((__bridge const void *)objc_getClass(kParallel), &info))
        return;
    const struct mach_header_64 *driver = (const struct mach_header_64 *)info.dli_fbase;
    if (!driverCode(driver, kTake, sizeof kTake - 1) || !driverCode(driver, kCompare, sizeof kCompare - 1)) return;
    nvBufferObjectOffset = ivar_getOffset(object);
    nvParallelBufferOffset = ivar_getOffset(buffer);
    origNVParallelSamplersEnd = (EndEncodingIMP)keplerSwizzle(kParallel, "endEncoding", (IMP)nvParallelSamplersEnd);
    report("Kepler parallel passes: the shaders' own samplers after them");
}

// 89. Kepler binds a buffer in the constant address space at offsets in 256-byte steps (the driver rounds an offset
// down), as Metal's macOS rule allows, but its argument encoder reported 8-byte alignment. MoltenVK 1.4 packs its
// descriptor sets (Metal argument buffers, its default) at that alignment in one buffer and binds each at its offset, so
// every set but the first read another's bytes: wrong textures and, in a render pass, texture handle 0, a GPU fault at
// address 0 that the driver reports on the next command buffer (Invalid Resource: Godot lost the device with glow or
// auto exposure on, as in its editor). The encoder's alignment is at least 256. LEGACY_METAL_KEPLER_ARGUMENT_ALIGNMENT=0 leaves
// the driver's. Test: s92.
static NSUInteger (*origNVArgumentAlignment)(id, SEL);
static NSUInteger nvArgumentAlignment(id self, SEL _cmd) {
    NSUInteger alignment = origNVArgumentAlignment(self, _cmd);
    return alignment < 256 ? 256 : alignment;
}
static void keplerArgumentAlignment(void) {
    static const char *const kEncoder = "NVMTLIndirectArgumentEncoder";
    if (origNVArgumentAlignment || switchedOff("LEGACY_METAL_KEPLER_ARGUMENT_ALIGNMENT") || !definesMethod(kEncoder, "alignment")) return;
    origNVArgumentAlignment = (NSUInteger (*)(id, SEL))replaceMethod(kEncoder, "alignment", (IMP)nvArgumentAlignment);
}

// ---- 57. MPSGraph's softmax on Kepler --------------------------------------------------------------------------------
// -[MPSGraph softMaxWithTensor:axis:name:] over any axis but the last comes out wrong on Kepler (the last axis, and
// each operation it's made of, are right; MPSGraph fuses them back). With the Kepler driver loaded, a softmax over
// another axis of a tensor of static shape is done over the last axis between two transposes. Test: i71 on the GTX 770.
typedef id (*SoftMaxIMP)(id, SEL, id, NSInteger, id);
static SoftMaxIMP origSoftMax;
static id compositeSoftMax(id self, SEL _cmd, id tensor, NSInteger axis, id name) {
    // the rank, from a static shape only
    NSArray *shape = ((NSArray *(*)(id, SEL))objc_msgSend)(tensor, @selector(shape));
    NSInteger rank = shape ? (NSInteger)shape.count : 0, last = rank - 1, a = axis < 0 ? axis + rank : axis;
    if (rank < 2 || a < 0 || a >= last) return origSoftMax(self, _cmd, tensor, axis, name);
    typedef id (*Transpose)(id, SEL, id, NSUInteger, NSUInteger, id);
    SEL transpose = @selector(transposeTensor:dimension:withDimension:name:);
    id moved = ((Transpose)objc_msgSend)(self, transpose, tensor, (NSUInteger)a, (NSUInteger)last, nil);
    id soft = moved ? origSoftMax(self, _cmd, moved, last, nil) : nil;
    if (!soft) return origSoftMax(self, _cmd, tensor, axis, name);
    report("MPSGraph softmax over axis %ld of %ld done over the last axis", (long)a, (long)rank);
    return ((Transpose)objc_msgSend)(self, transpose, soft, (NSUInteger)a, (NSUInteger)last, name);
}
static void installMPSGraphSoftMax(void) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static BOOL done;
    if (done) return;
    os_unfair_lock_lock(&lock);
    Class graph = objc_getClass("MPSGraph");
    if (done || switchedOff("LEGACY_METAL_KEPLER_SOFTMAX")) done = YES;
    else if (graph) {
        done = YES;  // one try once the class is there
        Method m = class_getInstanceMethod(graph, @selector(softMaxWithTensor:axis:name:));
        if (m && !strcmp(method_getTypeEncoding(m), "@40@0:8@16q24@32") &&
            class_getInstanceMethod(graph, @selector(reductionMaximumWithTensor:axis:name:)) &&
            class_getInstanceMethod(graph, @selector(reductionSumWithTensor:axis:name:))) {
            origSoftMax = (SoftMaxIMP)method_setImplementation(m, (IMP)compositeSoftMax);
            report("MPSGraph softmax hook installed");
        }
    }
    os_unfair_lock_unlock(&lock);
}

// ---- 44. MetalFX's temporal scaler -----------------------------------------------------------------------------------
// +[MTLFXTemporalScalerDescriptor supportsDevice:] says yes for Kepler, but its compiler can't build the quad_shuffle_xor,
// quad_sum and simd_sum the temporal pass uses, and the first encode crashed in the driver. The compiler adapter has them now
// (NVAIR_SIMD_GROUPS, NVAIR_ROTATE_FIX, NVAIR_QUAD_ARGUMENTS; n81), with which the scaler encodes and upscales: only with one
// of those switched off is it reported unsupported and not created. Tests: s58, n82.
typedef BOOL (*SupportsDeviceIMP)(id, SEL, id);
typedef id (*NewTemporalIMP)(id, SEL, id) RETURNS_RETAINED;
typedef id (*NewTemporalCompilerIMP)(id, SEL, id, id) RETURNS_RETAINED;
static SupportsDeviceIMP origTemporalSupportsDevice;
static NewTemporalIMP origNewTemporalScaler;
static NewTemporalCompilerIMP origNewTemporalScalerCompiler;

static BOOL noQuadGroupDevice(id device) {
    if (!device || strncmp(object_getClassName(device), "NVMTL", 5)) return NO;
    return switchedOff("NVAIR_SIMD_GROUPS") || switchedOff("NVAIR_ROTATE_FIX") || switchedOff("NVAIR_QUAD_ARGUMENTS");
}

static BOOL temporalSupportsDevice(id self, SEL _cmd, id device) {
    return noQuadGroupDevice(device) ? NO : origTemporalSupportsDevice(self, _cmd, device);
}
static id newTemporalScaler(id self, SEL _cmd, id device) RETURNS_RETAINED;
static id newTemporalScaler(id self, SEL _cmd, id device) {
    if (!noQuadGroupDevice(device)) return origNewTemporalScaler(self, _cmd, device);
    report("MetalFX temporal scaler: not on this GPU (no quad-group functions)");
    return nil;
}
static id newTemporalScalerCompiler(id self, SEL _cmd, id device, id compiler) RETURNS_RETAINED;
static id newTemporalScalerCompiler(id self, SEL _cmd, id device, id compiler) {
    return noQuadGroupDevice(device) ? nil : origNewTemporalScalerCompiler(self, _cmd, device, compiler);
}

static void installMetalFXTemporalLimit(void) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static BOOL done;
    if (done) return;
    os_unfair_lock_lock(&lock);
    Class descriptor = objc_getClass("MTLFXTemporalScalerDescriptor");
    if (done || switchedOff("LEGACY_METAL_METALFX_TEMPORAL")) done = YES;
    else if (descriptor) {
        done = YES;
        Method supports = class_getClassMethod(descriptor, @selector(supportsDevice:));
        Method create = class_getInstanceMethod(descriptor, @selector(newTemporalScalerWithDevice:));
        Method createCompiler = class_getInstanceMethod(descriptor, sel_registerName("newTemporalScalerWithDevice:compiler:"));
        if (supports && !strcmp(method_getTypeEncoding(supports), "c24@0:8@16"))
            origTemporalSupportsDevice = (SupportsDeviceIMP)method_setImplementation(supports, (IMP)temporalSupportsDevice);
        if (create && !strcmp(method_getTypeEncoding(create), "@24@0:8@16"))
            origNewTemporalScaler = (NewTemporalIMP)method_setImplementation(create, (IMP)newTemporalScaler);
        if (createCompiler && !strcmp(method_getTypeEncoding(createCompiler), "@32@0:8@16@24"))
            origNewTemporalScalerCompiler = (NewTemporalCompilerIMP)method_setImplementation(createCompiler, (IMP)newTemporalScalerCompiler);
        report("MetalFX temporal scaler limit installed");
    }
    os_unfair_lock_unlock(&lock);
}

// MPSGraph and MetalFX can load after the driver, and this library with it: their fixes go in then. The Objective-C
// runtime holds its lock while it calls this, also for the images already loaded, so classes are looked up afterwards.
static void *installFrameworkFixes(void *unused) {
    installMPSGraphSoftMax();
    installMetalFXTemporalLimit();
    return NULL;
}
extern const char *dyld_image_path_containing_address(const void *address);  // mach-o/dyld_priv.h
static void imageLoaded(const struct mach_header *header) {
    const char *path = dyld_image_path_containing_address(header);
    pthread_t thread;  // a dispatch queue would do, but ARC retains it, which needs the same lock
    if (path && (strstr(path, "/MetalPerformanceShadersGraph.framework/") || strstr(path, "/MetalFX.framework/")) &&
        !pthread_create(&thread, NULL, installFrameworkFixes, NULL))
        pthread_detach(thread);
}

void installKeplerFixes(void) {
    static BOOL done;
    if (done || !objc_getClass("NVMTLDevice")) return;
    done = YES;
    @autoreleasepool {
        keplerMissingMethods();
        keplerTemporaryTargets();
        keplerViewsOfViews();
        keplerTextureAtomics();
        keplerVisibilitySums();
        keplerTessellationBindings();
        keplerDepthLevels();
        keplerSeenPasses();
        keplerParallelDepth();
        keplerParallelClears();
        keplerParallelParts();
        keplerParallelSamplers();
        keplerZeroBuffers();
        keplerEmptyTexture();
        keplerLateArguments();
        keplerModifiedRetain();
        keplerArgumentAlignment();
    keplerArgumentReadFormats();
        keplerResolveResidency();
        keplerReversedDepth();
        keplerGuardBand();
        keplerDepthRange();
        keplerSamplePositions();
        nvStencilUploads();
        nvVolumeCopies();
        installFrameworkFixes(NULL);
        objc_addLoadImageFunc(imageLoaded);
    }
}
