// AMDBronzeCompat.dylib: fixes for bugs in OCLP's 12.5 and 12.7.6 AMD Metal driver (AMDMTLBronzeDriver: GCN and Polaris; one build), in every process
// that uses the driver. It's loaded by a weak load command added to the driver itself (../build.sh). Each hook checks for what it
// relies on and stays out otherwise.
//   1. stencil through texture views of mip 1+ (written to the wrong level and slice; shaders read the wrong place)
//   2. sRGB mipmaps (the driver's blit averages the encoded bytes)
//   3. trilinear filtering (blends between mip levels only in the middle of the interval)
//   4. sRGB MSAA resolve (the hardware resolve averages the encoded bytes)
//   5. depth or stencil copied to a buffer with row pitch 0 (nothing gets written)
//   6. WebKit's one-vertex pipelines, whose stride the driver refuses (Safari's GPU process crashes on the draw)
//   7. WebKit's sample mask of 0 (the driver draws every sample)
//   8. memoryless textures (only Apple GPUs have them, and Metal's texture validation aborts the process)
//   9. MSL 3.2 device coherence on buffers (the driver's compiler fails the pipeline: MoltenVK's coherent buffers)
//  10. depth of mipmapped depth-stencil textures read by shaders (small levels come from the wrong place)
//  11. Stencil8 textures with several levels or slices (blits, the depth unit and shaders address them differently)
//  12. depth-stencil textures attached as stencil only (the depth unit misaddresses them up to 32 texels wide)
//  13. viewports 1-15 before the app sets a viewport (they cover nothing: vertex amplification views mapped to them and
//      primitives sent to them with [[viewport_array_index]] draw nothing; wgpu's multiview)
//  14. buffer copies into a texture view of slice 1+ that cover the whole slice (written nowhere)
//  15. logic operations in OCLP 3.0.0's translation of render pipeline descriptors (Safari's antialiased WebGL: black)
//  16. multisample textures without FMASK read by shaders (wrong samples, or the GPU hangs and macOS resets it)
//  17. clears of multisample color textures (one step too dark, negative values in the wrong channels, or black squares)
//  18. arrays of multisample textures read by shaders (samples of layers above the first show others')
//  19. viewports beyond the target's left or top edge (drawn into its first pixels) and with fractions (their last pixels are lost)
//  20. texels that the CPU writes into a texture on an IOSurface after the GPU has drawn into it (the GPU never gets them)
//  21. copies of multisample color textures (the next render pass reads wrong samples, unless it clears its target)
//  22. multisample color textures from heaps in passes that don't care for their contents (wrong samples where only a part is drawn)
//  23. copies of whole slices inside one texture, buffer or surface, or next to one (nothing is copied, or too much: over the memory after the target)
//  24. passes that load a multisample texture after a pass that resolved it (wrong samples next to what they draw)
//  25. copies from the layers of multisample arrays on Cape Verde (wrong samples for good)
// 1 and 2 come from riptidewave93's bronzefix, found and tested on Tahoe with a MacPro6,1's FirePro D700s.
// AMD_BRONZE_COMPAT=0 turns everything off for a process, AMD_EXACT_TRILINEAR=0 only item 3,
// AMD_BRONZE_SRGB_RESOLVE=0 only item 4, AMD_BRONZE_MEMORYLESS=0 only item 8, AMD_BRONZE_DEPTH_MIPS=0 only item 10,
// AMD_BRONZE_STENCIL_VIEW=0 only item 1's stencil view descriptors, AMD_BRONZE_STENCIL8=0 only item 11,
// AMD_BRONZE_STENCIL_DEPTH=0 only item 12 (AMD_BRONZE_STENCIL_DEPTH_STATE=0 only its depth/stencil state copies),
// AMD_BRONZE_VIEWPORTS=0 only item 13, AMD_BRONZE_VIEW_UPLOADS=0 only item 14,
// AMD_BRONZE_LOGIC_OPERATION=0 only item 15, AMD_BRONZE_FMASK=0 only item 16, AMD_BRONZE_CLEARS=0 only item 17,
// AMD_BRONZE_FMASK_LAYERS=0 only item 18, AMD_BRONZE_VIEWPORT_EDGES=0 only item 19, AMD_BRONZE_SURFACE_WRITES=0 only item 20,
// AMD_BRONZE_SAMPLE_COPIES=0 only item 21, AMD_BRONZE_HEAP_SAMPLES=0 only item 22, AMD_BRONZE_SLICE_COPIES=0 only item 23,
// AMD_BRONZE_RESOLVES=0 only item 24, AMD_BRONZE_COPIED_LAYERS=0 only item 25,
// AMD_BRONZE_PARALLEL=0 only the changes to parallel passes, AMD_BRONZE_HEAP_TEXTURES=0 only those to textures from heaps, AMD_BRONZE_HEAP_DEPTH=0 only that their depth stays uncompressed;
// AMD_BRONZE_VERBOSE=1 logs.
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <math.h>
#include <os/lock.h>
#include "RedirectedCall.h"
#import "../LegacyMetalCompat/KeepUntilCompleted.h"
#include <sys/mman.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static BOOL verbose(void) {
    static int v = -1;
    if (v < 0) {
        const char *setting = getenv("AMD_BRONZE_VERBOSE");
        v = setting && strcmp(setting, "0");
    }
    return v;
}

static BOOL disabled(const char *name) {
    const char *setting = getenv(name);
    return setting && !strcmp(setting, "0");
}

// True if the class itself (not a superclass) implements the method.
static BOOL definesMethod(Class c, SEL selector) {
    unsigned count = 0;
    Method *methods = c ? class_copyMethodList(c, &count) : NULL;
    BOOL found = NO;
    for (unsigned i = 0; i < count && !found; i++) found = method_getName(methods[i]) == selector;
    free(methods);
    return found;
}

static IMP swizzle(Class c, SEL selector, IMP replacement) {
    return definesMethod(c, selector) ? method_setImplementation(class_getInstanceMethod(c, selector), replacement) : NULL;
}

// ---- 1. Stencil through texture views ----------------------------------------------------------------------------
// -[BronzeMtlTexture initWithTexture:pixelFormat:textureType:levels:slices:swizzle:resourceIndex:] advances the view's
// mip table by levels.location and also subtracts it from the stencil-plane index (m_members+8, bits 21-25), so the view
// counts its first level twice: a stencil attachment that is a view of mip 1+ writes level 0 / slice 0, over existing
// data, or nothing where the test looks (wgpu zero_init, Dawn DepthStencilCopyTests, WebGPU CTS). After the original init,
// the parent's stencil index is put back when the field shows exactly that subtraction. Stencil8 views also ignore their
// base slice in the depth/stencil setup, so a Stencil8 attachment that is a view is attached as its parent with the
// view's level and slice added. Test: s17.
// The same init computes the image descriptor of a stencil view of a depth-stencil texture (X32_Stencil8 or
// X24_Stencil8 of Depth32Float_Stencil8 / Depth24Unorm_Stencil8) from that subtracted index and adds the first slice's
// offset as well, while the descriptor's BASE_LEVEL and BASE_ARRAY already select the view's level and slice: shaders
// reading such a view of level 1+ or slice 1+ read level 0 / slice 0 or somewhere else (Dawn backs WebGPU's stencil8 with
// Depth32Float_Stencil8 and reads it through such views). Its base address is set back to the stencil plane's start,
// which is what a view of the whole texture has, and copied to the device's descriptor table again. Test: s43.
//
// init methods consume self and return +1, so this hook stays outside ARC (void *): no retain or release gets added.
typedef void *(*ViewInitIMP)(void *, SEL, void *, MTLPixelFormat, MTLTextureType, NSRange, NSRange, MTLTextureSwizzleChannels,
                             NSUInteger);
static ViewInitIMP origViewInit;
static ptrdiff_t membersOffset, resOffset = -1;
// amdMtlBronzeDeviceSetGlobalSRD(device, table, index, dwords, descriptor, flag): the init's last step
// (amdMtlBronzeTextureCommonPostInit) copies the descriptor into the device's global table at m_members+0x50.
static void (*setGlobalSRD)(void *device, unsigned table, unsigned index, unsigned dwords, const void *descriptor, bool flag);

// A stencil view of a depth-stencil texture: point its image descriptor (MTLIOAccelResource _res, dword 0: address >> 8)
// at the start of the root texture's stencil plane, as -initWithTexture:pixelFormat:resourceIndex: does for a view of the
// whole texture: (table[stencil index].offset + resource address) >> 8 | the view's m_members+0x1c.
static void stencilViewBase(void *view, void *parent, MTLPixelFormat format) {
    if (resOffset < 0 || (format != MTLPixelFormatX32_Stencil8 && format != MTLPixelFormatX24_Stencil8 && format != MTLPixelFormatStencil8)) return;
    id root = (__bridge id)parent;
    while ([root parentTexture]) root = [root parentTexture];
    MTLPixelFormat rootFormat = [(id<MTLTexture>)root pixelFormat];
    if ((rootFormat != MTLPixelFormatDepth32Float_Stencil8 && rootFormat != MTLPixelFormatDepth24Unorm_Stencil8) ||
        object_getClass(root) != object_getClass((__bridge id)view))
        return;
    uint8_t *rootMembers = (uint8_t *)(__bridge void *)root + membersOffset, *table = *(uint8_t **)rootMembers;
    unsigned index = (*(uint64_t *)(rootMembers + 8) >> 21) & 31;
    if (!table || !index) return;
    uint64_t address = *(uint64_t *)((uint8_t *)(__bridge void *)root + resOffset + 0x48) + *(uint64_t *)(table + 64 * index + 8);
    uint32_t *descriptor = (uint32_t *)((uint8_t *)view + resOffset), base = (uint32_t)(address >> 8) | *(uint16_t *)((uint8_t *)view + membersOffset + 0x1c);
    if (descriptor[0] == base) return;
    unsigned slot = (unsigned)*(uint64_t *)((uint8_t *)view + membersOffset + 0x50);
    if (!setGlobalSRD || !slot) return;  // the copy the GPU reads couldn't be updated: leave both as they are
    if (verbose()) fprintf(stderr, "[bronzecompat] stencil view: descriptor base %08x -> %08x (slot %u)\n", descriptor[0], base, slot);
    descriptor[0] = base;
    setGlobalSRD((__bridge void *)[(__bridge id)view device], 0, slot, 8, descriptor, false);
}

static void *viewInit(void *self, SEL _cmd, void *parent, MTLPixelFormat format, MTLTextureType type, NSRange levels,
                      NSRange slices, MTLTextureSwizzleChannels swizzleChannels, NSUInteger resourceIndex) {
    void *view = origViewInit(self, _cmd, parent, format, type, levels, slices, swizzleChannels, resourceIndex);
    if (!view || !parent || object_getClass((__bridge id)parent) != object_getClass((__bridge id)view)) return view;
    if ((levels.location || slices.location || [(__bridge id)parent parentTexture]) && !disabled("AMD_BRONZE_STENCIL_VIEW"))
        stencilViewBase(view, parent, format);
    uint8_t *parentMembers = (uint8_t *)parent + membersOffset, *viewMembers = (uint8_t *)view + membersOffset;
    uint64_t parentField = *(uint64_t *)(parentMembers + 8), *viewField = (uint64_t *)(viewMembers + 8);
    unsigned parentIndex = (parentField >> 21) & 31, viewIndex = (*viewField >> 21) & 31;
    unsigned subtracted = *(uint16_t *)(parentMembers + 0x14) + (unsigned)levels.location;  // parent's relative level + first
    // The view's table starts levels.location entries into the parent's, and the index shows the subtraction
    if (!parentIndex || !subtracted || *(uint8_t **)viewMembers != *(uint8_t **)parentMembers + 64 * levels.location ||
        viewIndex != ((parentIndex - subtracted) & 31))
        return view;
    *viewField = (*viewField & ~(31ull << 21)) | ((uint64_t)parentIndex << 21);
    if (verbose()) fprintf(stderr, "[bronzecompat] view of level %lu slice %lu: stencil index %u -> %u\n",
                           (unsigned long)levels.location, (unsigned long)slices.location, viewIndex, parentIndex);
    return view;
}

// -newTextureViewWithPixelFormat: has an init of its own, which gets the stencil plane of a texture wrong that is a view itself
// (ANGLE's stencil view of one level: WebGL's blitFramebuffer copied the wrong stencil). Such a view is made with its whole range
// spelled out, by the init above. Test: n59.
static BOOL needsWholeRangeView(id<MTLTexture> texture, MTLPixelFormat format) {
    return origViewInit && texture.parentTexture && (format == MTLPixelFormatX32_Stencil8 || format == MTLPixelFormatX24_Stencil8) &&
           !disabled("AMD_BRONZE_STENCIL_VIEW");
}
static void *wholeRangeView(id<MTLTexture> texture, MTLPixelFormat format) {
    BOOL cube = texture.textureType == MTLTextureTypeCube || texture.textureType == MTLTextureTypeCubeArray;
    return (__bridge_retained void *)[texture newTextureViewWithPixelFormat:format textureType:texture.textureType
                                                                     levels:NSMakeRange(0, texture.mipmapLevelCount)
                                                                     slices:NSMakeRange(0, texture.arrayLength * (cube ? 6 : 1))];
}

static BOOL isStencil8StandIn(id texture);  // item 11
static MTLRenderPassDescriptor *stencilViewToParent(MTLRenderPassDescriptor *descriptor) {
    id<MTLTexture> view = descriptor.stencilAttachment.texture;
    BOOL standIn = view.parentTexture && isStencil8StandIn(view);  // item 11: any view of a stand-in goes to the stand-in
    if (!standIn && (!origViewInit || view.pixelFormat != MTLPixelFormatStencil8 || !view.parentTexture)) return descriptor;
    NSUInteger level = descriptor.stencilAttachment.level, slice = descriptor.stencilAttachment.slice;
    id<MTLTexture> root = view;
    while (root.parentTexture && (standIn || root.parentTexture.pixelFormat == root.pixelFormat)) {
        level += root.parentRelativeLevel;
        slice += root.parentRelativeSlice;
        root = root.parentTexture;
    }
    if (root == view || root.textureType == MTLTextureType3D) return descriptor;
    MTLRenderPassDescriptor *rewritten = [descriptor copy];
    rewritten.stencilAttachment.texture = root;
    rewritten.stencilAttachment.level = level;
    rewritten.stencilAttachment.slice = slice;
    if (verbose()) fprintf(stderr, "[bronzecompat] Stencil8 view attachment -> parent, level %lu slice %lu\n",
                           (unsigned long)level, (unsigned long)slice);
    return rewritten;
}

// The view init's `shl $0x15,%eax ; sub %eax,%edx`, at the same __TEXT offset in every copy of the driver.
static BOOL hasViewBug(const struct mach_header_64 *driver) {
    static const uint32_t kOffset = 0xa8233;
    static const uint8_t kCode[] = {0xc1, 0xe0, 0x15, 0x29, 0xc2};
    const struct load_command *command = (const struct load_command *)(driver + 1);
    for (uint32_t i = 0; i < driver->ncmds; i++, command = (const void *)((const char *)command + command->cmdsize)) {
        if (command->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
        if (strcmp(segment->segname, SEG_TEXT)) continue;
        return segment->fileoff == 0 && segment->vmsize > kOffset + sizeof kCode &&
               !memcmp((const uint8_t *)driver + kOffset, kCode, sizeof kCode);
    }
    return NO;
}

static void installViewFix(const struct mach_header_64 *driver) {
    if (!hasViewBug(driver)) return;
    Class texture = objc_getClass("BronzeMtlTexture");
    Ivar members = texture ? class_getInstanceVariable(texture, "m_members") : NULL;
    if (!members) return;
    membersOffset = ivar_getOffset(members);
    Ivar res = class_getInstanceVariable(objc_getClass("MTLIOAccelResource"), "_res");
    if (res) resOffset = ivar_getOffset(res);
    setGlobalSRD = dlsym(RTLD_DEFAULT, "_Z30amdMtlBronzeDeviceSetGlobalSRDP15BronzeMtlDevicejjjPKvb");
    origViewInit = (ViewInitIMP)swizzle(texture, sel_registerName("initWithTexture:pixelFormat:textureType:levels:slices:swizzle:resourceIndex:"),
                                        (IMP)viewInit);
}

// ---- 2. sRGB mipmaps ---------------------------------------------------------------------------------------------
// -[BronzeMtlBlitCmdEncoder generateMipmapsForTexture:] runs the driver's stretch blit per level, which reads and writes
// sRGB texels as UNORM, so every level below 0 comes out too dark (WebGL 2 conformance tex-srgb-mipmap,
// MTKTextureLoader, Blender). The driver's blit stays and, when that encoder ends, levels 1..n of those textures are done
// again with one render pass per level and slice: sampling the sRGB source decodes, the linear filter averages the 2x2
// texels, the sRGB target encodes. Textures without RenderTarget|ShaderRead usage go through a temporary texture. Views
// and 3D textures stay as the driver left them, and a later blit in the same encoder still sees the driver's levels.
// Test: s12.
typedef void (*GenerateMipmapsIMP)(id, SEL, id);
typedef void (*EndEncodingIMP)(id, SEL);
static GenerateMipmapsIMP origGenerateMipmaps;
static EndEncodingIMP origEndEncoding;
static const void *kPendingMips = &kPendingMips;

static BOOL needsMipFix(id<MTLTexture> t) {
    MTLPixelFormat f = t.pixelFormat;
    MTLTextureType type = t.textureType;
    return (f == MTLPixelFormatRGBA8Unorm_sRGB || f == MTLPixelFormatBGRA8Unorm_sRGB) && t.mipmapLevelCount > 1 &&
           !t.parentTexture && !t.buffer && t.sampleCount == 1 &&
           (type == MTLTextureType2D || type == MTLTextureType2DArray || type == MTLTextureTypeCube || type == MTLTextureTypeCubeArray);
}

static id<MTLRenderPipelineState> srgbPipeline(id<MTLDevice> device, MTLPixelFormat format, NSString *fragment) {
    static NSMutableDictionary *pipelines;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    NSString *key = [NSString stringWithFormat:@"%p-%lu-%@", device, (unsigned long)format, fragment];
    os_unfair_lock_lock(&lock);
    id<MTLRenderPipelineState> pipeline = pipelines[key];
    os_unfair_lock_unlock(&lock);
    if (pipeline) return pipeline;
    NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct V { float4 position [[position]]; float2 uv; };\n"
        "vertex V srgbMipVertex(uint id [[vertex_id]]) {\n"
        "    float2 p = float2((id << 1) & 2, id & 2);\n"
        "    return { float4(p * float2(2, -2) + float2(-1, 1), 0, 1), p };\n"
        "}\n"
        "fragment float4 srgbMipFragment(V in [[stage_in]], texture2d<float> source [[texture(0)]]) {\n"
        "    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
        "    return source.sample(s, in.uv);\n"
        "}\n"
        "fragment float4 srgbResolveFragment(float4 position [[position]], texture2d_ms<float> source [[texture(0)]]) {\n"
        "    float4 sum = 0;\n"
        "    for (uint i = 0; i < source.get_num_samples(); i++) sum += source.read(uint2(position.xy), i);\n"
        "    return sum / source.get_num_samples();\n"
        "}\n";
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:@"srgbMipVertex"];
    descriptor.fragmentFunction = [library newFunctionWithName:fragment];
    descriptor.colorAttachments[0].pixelFormat = format;
    pipeline = library ? [device newRenderPipelineStateWithDescriptor:descriptor error:&error] : nil;
    if (!pipeline) {
        if (verbose()) fprintf(stderr, "[bronzecompat] %s pipeline: %s\n", fragment.UTF8String, error.localizedDescription.UTF8String ?: "?");
        return nil;
    }
    os_unfair_lock_lock(&lock);
    if (!pipelines) pipelines = [NSMutableDictionary dictionary];
    pipelines[key] = pipeline;
    os_unfair_lock_unlock(&lock);
    return pipeline;
}

static id<MTLCommandBuffer> commandBufferOf(id encoder) {
    return [encoder respondsToSelector:@selector(commandBuffer)] ? ((id (*)(id, SEL))objc_msgSend)(encoder, @selector(commandBuffer)) : nil;
}

static void redoMips(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> texture) {
    id<MTLRenderPipelineState> pipeline = srgbPipeline(texture.device, texture.pixelFormat, @"srgbMipFragment");
    if (!pipeline) return;
    BOOL cube = texture.textureType == MTLTextureTypeCube || texture.textureType == MTLTextureTypeCubeArray;
    NSUInteger slices = texture.arrayLength * (cube ? 6 : 1), levels = texture.mipmapLevelCount;
    MTLTextureUsage needed = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> work = texture;
    NSMutableArray *temporaries = [NSMutableArray array];
    keepUntilCompleted(commandBuffer, temporaries);
    if ((texture.usage & needed) != needed) {  // work in a temporary copy, then copy levels 1..n back
        MTLTextureDescriptor *descriptor = [MTLTextureDescriptor new];
        descriptor.textureType = texture.textureType;
        descriptor.pixelFormat = texture.pixelFormat;
        descriptor.width = texture.width;
        descriptor.height = texture.height;
        descriptor.arrayLength = texture.arrayLength;
        descriptor.mipmapLevelCount = levels;
        descriptor.usage = needed;
        descriptor.storageMode = MTLStorageModePrivate;
        work = [texture.device newTextureWithDescriptor:descriptor];
        if (!work) return;
        [temporaries addObject:work];
        id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
        [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 toTexture:work destinationSlice:0 destinationLevel:0
                   sliceCount:slices levelCount:1];
        [blit endEncoding];
    }
    for (NSUInteger level = 1; level < levels; level++)
        for (NSUInteger slice = 0; slice < slices; slice++) {
            id<MTLTexture> source = [work newTextureViewWithPixelFormat:work.pixelFormat textureType:MTLTextureType2D
                                                                  levels:NSMakeRange(level - 1, 1) slices:NSMakeRange(slice, 1)];
            if (source) [temporaries addObject:source];
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = work;
            pass.colorAttachments[0].level = level;
            pass.colorAttachments[0].slice = slice;
            pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
            [encoder setRenderPipelineState:pipeline];
            [encoder setFragmentTexture:source atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [encoder endEncoding];
        }
    if (work != texture || texture.storageMode == MTLStorageModeManaged) {
        id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
        if (work != texture)
            [blit copyFromTexture:work sourceSlice:0 sourceLevel:1 toTexture:texture destinationSlice:0 destinationLevel:1
                       sliceCount:slices levelCount:levels - 1];
        if (texture.storageMode == MTLStorageModeManaged) [blit synchronizeResource:texture];  // one in the encoder saw old levels
        [blit endEncoding];
    }
}

static void generateMipmaps(id self, SEL _cmd, id<MTLTexture> texture) {
    origGenerateMipmaps(self, _cmd, texture);
    if (!needsMipFix(texture)) return;
    NSMutableArray *pending = objc_getAssociatedObject(self, kPendingMips);
    if (!pending) objc_setAssociatedObject(self, kPendingMips, pending = [NSMutableArray array], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [pending addObject:texture];
}

static void blitEndEncoding(id self, SEL _cmd) {
    NSArray *pending = objc_getAssociatedObject(self, kPendingMips);
    id<MTLCommandBuffer> commandBuffer = pending.count ? commandBufferOf(self) : nil;
    origEndEncoding(self, _cmd);
    if (!pending.count) return;
    objc_setAssociatedObject(self, kPendingMips, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!commandBuffer) return;
    if (verbose()) fprintf(stderr, "[bronzecompat] sRGB mipmaps redone for %lu texture(s)\n", (unsigned long)pending.count);
    for (id<MTLTexture> texture in pending) redoMips(commandBuffer, texture);
}

static void installMipFix(void) {
    Class blit = objc_getClass("BronzeMtlBlitCmdEncoder");
    if (!definesMethod(blit, @selector(generateMipmapsForTexture:)) || !definesMethod(blit, @selector(endEncoding))) return;
    origGenerateMipmaps = (GenerateMipmapsIMP)swizzle(blit, @selector(generateMipmapsForTexture:), (IMP)generateMipmaps);
    origEndEncoding = (EndEncodingIMP)swizzle(blit, @selector(endEncoding), (IMP)blitEndEncoding);
}

// ---- 3. Trilinear filtering --------------------------------------------------------------------------------------
// -[BronzeMtlSampler initWithDevice:samplerDescriptor:] sets SQ_IMG_SAMP_WORD1.PERF_MIP = 6 in every sampler, so with
// mipFilter Linear the GPU reads a single level near whole levels and blends only in between (a sample at level 0.25
// returns 0.19 of the way to the next level, at 0.75 0.81). Apple's GPUs blend linearly, and Blender EEVEE's horizon scan
// relies on it: it samples its depth pyramid just above a whole level, and with the sharpened blend the light of bright
// emitters went missing on nearby surfaces. PERF_MIP is cleared and the descriptor registered again in the driver's
// global table, which the GPU reads it from: samplers with a resource index (argument buffers) own their slot, the
// others share a slot per distinct descriptor. Samples near whole levels now read two levels: a kernel that does nothing
// but sample textures takes up to ~12% longer (more only if nearly every sample sits just above a whole level); Blender's
// render times didn't change. Test: s19.
//
// Outside ARC for the same reason as the view init.
typedef void *(*SamplerInitIMP)(void *, SEL, void *, void *);
static SamplerInitIMP origSamplerInit;
static uint64_t (*setSharedSamplerSRD)(void *device, unsigned kind, unsigned dwords, const unsigned *srd);
static void (*setSamplerSRD)(void *device, unsigned kind, unsigned index, unsigned dwords, const void *srd, bool unique);
static ptrdiff_t samplerConstsOffset, samplerIndexOffset;
enum { kPerfMipMask = 0x0f000000 };  // SQ_IMG_SAMP_WORD1 bits 24-27

static void *samplerInit(void *self, SEL _cmd, void *device, void *descriptor) {
    self = origSamplerInit(self, _cmd, device, descriptor);
    if (!self) return self;
    uint32_t *srd = (uint32_t *)((char *)self + samplerConstsOffset);
    if (!(srd[1] & kPerfMipMask)) return self;
    srd[1] &= ~(uint32_t)kPerfMipMask;
    id samplerDescriptor = (__bridge id)descriptor;
    SEL resourceIndexSelector = sel_registerName("resourceIndex");
    NSUInteger resourceIndex = [samplerDescriptor respondsToSelector:resourceIndexSelector]
        ? ((NSUInteger (*)(id, SEL))objc_msgSend)(samplerDescriptor, resourceIndexSelector) : 0;
    if (resourceIndex)
        setSamplerSRD(device, 1, (unsigned)resourceIndex, 4, srd, true);
    else
        *(uint64_t *)((char *)self + samplerIndexOffset) = setSharedSamplerSRD(device, 1, 4, srd);
    return self;
}

static void installTrilinearFix(const char *driverPath) {
    Class sampler = objc_getClass("BronzeMtlSampler");
    Ivar consts = sampler ? class_getInstanceVariable(sampler, "m_samplerConsts") : NULL;
    Ivar resourceIndex = sampler ? class_getInstanceVariable(sampler, "rsrcIndex") : NULL;
    void *driver = dlopen(driverPath, RTLD_NOLOAD | RTLD_LAZY);
    setSharedSamplerSRD = driver ? dlsym(driver, "_Z39amdMtlBronzeDeviceSetNonUniqueGlobalSrdP15BronzeMtlDevicejjPKj") : NULL;
    setSamplerSRD = driver ? dlsym(driver, "_Z30amdMtlBronzeDeviceSetGlobalSRDP15BronzeMtlDevicejjjPKvb") : NULL;
    if (!consts || !resourceIndex || !setSharedSamplerSRD || !setSamplerSRD || strcmp(ivar_getTypeEncoding(resourceIndex), "Q") ||
        !strstr(ivar_getTypeEncoding(consts), "\"MIN_LOD\"b12\"MAX_LOD\"b12\"PERF_MIP\"b4\"PERF_Z\"b4"))
        return;
    samplerConstsOffset = ivar_getOffset(consts);
    samplerIndexOffset = ivar_getOffset(resourceIndex);
    origSamplerInit = (SamplerInitIMP)swizzle(sampler, sel_registerName("initWithDevice:samplerDescriptor:"), (IMP)samplerInit);
}

// ---- 4. sRGB MSAA resolve ------------------------------------------------------------------------------------------
// The driver's resolve averages the encoded bytes of an sRGB attachment instead of the linear values, so antialiased
// edges come out too dark (WebGPU conformance render_pass,resolve:render_pass_resolve). The resolve is taken off the pass,
// which stores its samples instead, and when the encoder ends one render pass per attachment reads the samples (decoded),
// averages them and writes the target (encoded). Only 2D multisample attachments whose store action is known when the
// pass starts; a deferred store action keeps the driver's resolve. Test: s25.
typedef id (*RenderEncoderIMP)(id, SEL, MTLRenderPassDescriptor *);
static RenderEncoderIMP origRenderEncoder;
static EndEncodingIMP origRenderEndEncoding;
static BOOL srgbResolveFix;
static const void *kPendingResolves = &kPendingResolves, *kResolveCommandBuffer = &kResolveCommandBuffer;
static MTLRenderPassDescriptor *routeDepthMipStencil(id<MTLCommandBuffer> commandBuffer, MTLRenderPassDescriptor *descriptor,
                                                     NSArray **route);  // item 10
static void finishDepthMipRoute(id<MTLCommandBuffer> commandBuffer, NSArray *route);
static const void *kDepthMipRoute = &kDepthMipRoute;
static BOOL depthMipFixInstalled(void);  // item 10

static MTLRenderPassDescriptor *takeSrgbResolves(MTLRenderPassDescriptor *descriptor, NSMutableArray **resolves) {
    MTLRenderPassDescriptor *rewritten = nil;
    for (NSUInteger i = 0; srgbResolveFix && i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *attachment = descriptor.colorAttachments[i];
        id<MTLTexture> texture = attachment.texture;
        MTLPixelFormat f = texture.pixelFormat;
        MTLStoreAction store = attachment.storeAction;
        if (!attachment.resolveTexture || texture.textureType != MTLTextureType2DMultisample ||
            (f != MTLPixelFormatRGBA8Unorm_sRGB && f != MTLPixelFormatBGRA8Unorm_sRGB) ||
            (store != MTLStoreActionMultisampleResolve && store != MTLStoreActionStoreAndMultisampleResolve) ||
            !srgbPipeline(texture.device, f, @"srgbResolveFragment"))
            continue;
        if (!rewritten) {
            rewritten = [descriptor copy];
            *resolves = [NSMutableArray array];
        }
        [*resolves addObject:[attachment copy]];
        rewritten.colorAttachments[i].resolveTexture = nil;
        rewritten.colorAttachments[i].storeAction = MTLStoreActionStore;
    }
    return rewritten ?: descriptor;
}

// ---- 12. Depth-stencil textures attached as stencil only -------------------------------------------------------------
// A render pass whose stencil attachment is a Depth32Float_Stencil8 or Depth24Unorm_Stencil8 texture and that has no depth
// attachment gets the driver's stencil-only depth-unit setup (amdMtlBronze_SI_SetupHwStencilRegs with no depth), which
// leaves the depth surface state (DB_Z_INFO's tile mode) at what it was. The stencil plane of these formats is 1D tiled
// (tile index 4); the depth unit then addresses it wrongly on textures up to 32 texels wide: an EQUAL test against blitted
// stencil passes for a quarter to a half of a 32x16 texture's texels, some in the wrong place, and REPLACE writes half
// (a Stencil8 texture, 2D tiled like the leftover state, is right). ANGLE attaches a packed depth-stencil buffer this way
// when GL binds it as GL_STENCIL_ATTACHMENT only. The same texture, level and slice is attached as depth too, loaded
// and stored, so its depth stays what it was. The depth unit then applies the app's depth/stencil state to that depth,
// which a pass without a depth attachment doesn't (an M3 tests nothing there and writes nothing, the driver without
// this fix neither): a depth test against the old depth dropped stencil writes, and depth writes changed it. So on
// such encoders each depth/stencil state is swapped for a copy that neither tests nor writes depth, made once per
// state from the descriptor it was created with. A depth compare of Never is kept, as on the M3, where it still
// rejects every fragment. Tests: s47, r03.
static const void *kDepthAddedForStencil = &kDepthAddedForStencil, *kStateDescriptor = &kStateDescriptor, *kWithoutDepth = &kWithoutDepth;
typedef void *(*NewDepthStencilStateIMP)(id, SEL, MTLDepthStencilDescriptor *);  // +1, outside ARC as the view hooks
typedef void (*SetDepthStencilStateIMP)(id, SEL, id);
static NewDepthStencilStateIMP origNewDepthStencilState;
static SetDepthStencilStateIMP origSetDepthStencilState;

static void *newDepthStencilState(id self, SEL _cmd, MTLDepthStencilDescriptor *descriptor) {
    void *state = origNewDepthStencilState(self, _cmd, descriptor);
    if (state && descriptor) objc_setAssociatedObject((__bridge id)state, kStateDescriptor, [descriptor copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return state;
}

static void setDepthStencilState(id self, SEL _cmd, id state) {
    if (state && objc_getAssociatedObject(self, kDepthAddedForStencil)) {
        id variant = objc_getAssociatedObject(state, kWithoutDepth);
        MTLDepthStencilDescriptor *d = variant ? nil : objc_getAssociatedObject(state, kStateDescriptor);
        MTLCompareFunction compare = d.depthCompareFunction;
        if (d && ((compare != MTLCompareFunctionAlways && compare != MTLCompareFunctionNever) || d.depthWriteEnabled)) {
            MTLDepthStencilDescriptor *copy = [d copy];
            if (compare != MTLCompareFunctionNever) copy.depthCompareFunction = MTLCompareFunctionAlways;
            copy.depthWriteEnabled = NO;
            variant = [[(id<MTLRenderCommandEncoder>)self device] newDepthStencilStateWithDescriptor:copy];
            if (variant) objc_setAssociatedObject(state, kWithoutDepth, variant, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (variant) state = variant;
    }
    origSetDepthStencilState(self, _cmd, state);
}

static void installDepthStateCopies(void) {
    if (disabled("AMD_BRONZE_STENCIL_DEPTH") || disabled("AMD_BRONZE_STENCIL_DEPTH_STATE")) return;
    Class device = objc_getClass("BronzeMtlDevice"), encoder = objc_getClass("BronzeMtlRenderCmdEncoder");
    if (!definesMethod(device, @selector(newDepthStencilStateWithDescriptor:)) || !definesMethod(encoder, @selector(setDepthStencilState:))) return;
    origNewDepthStencilState = (NewDepthStencilStateIMP)swizzle(device, @selector(newDepthStencilStateWithDescriptor:), (IMP)newDepthStencilState);
    origSetDepthStencilState = (SetDepthStencilStateIMP)swizzle(encoder, @selector(setDepthStencilState:), (IMP)setDepthStencilState);
}

static MTLRenderPassDescriptor *stencilOnlyWithDepth(MTLRenderPassDescriptor *descriptor) {
    static int enabled = -1;
    if (enabled < 0) enabled = !disabled("AMD_BRONZE_STENCIL_DEPTH");
    id<MTLTexture> stencil = descriptor.stencilAttachment.texture;
    if (!enabled || !stencil || descriptor.depthAttachment.texture) return descriptor;
    MTLPixelFormat format = stencil.pixelFormat;
    if (format != MTLPixelFormatDepth32Float_Stencil8 && format != MTLPixelFormatDepth24Unorm_Stencil8) return descriptor;
    MTLRenderPassDescriptor *fixed = [descriptor copy];
    fixed.depthAttachment.texture = stencil;
    fixed.depthAttachment.level = descriptor.stencilAttachment.level;
    fixed.depthAttachment.slice = descriptor.stencilAttachment.slice;
    fixed.depthAttachment.depthPlane = descriptor.stencilAttachment.depthPlane;
    fixed.depthAttachment.loadAction = MTLLoadActionLoad;
    fixed.depthAttachment.storeAction = MTLStoreActionStore;
    if (verbose()) fprintf(stderr, "[bronzecompat] stencil-only attachment: depth attached too\n");
    return fixed;
}

// 13. Until the app sets a viewport, Metal's default viewport covers the render target, in every one of the 16 viewport
// slots on Apple GPUs. The driver sets that up only for slot 0: slots 1-15 cover nothing until setViewport: or
// setViewports:count:, so a vertex amplification view mapped to viewportArrayIndexOffset 1+ (wgpu maps view i to slot i
// and sets a viewport only when the app does: multiview::draw_multiview drew nothing into layer 1) and primitives sent
// to a slot with [[viewport_array_index]] are dropped. The driver's setViewport: fills every slot, so each encoder
// starts with the default viewport set explicitly: renderTargetWidth/Height when given, otherwise the smallest
// attachment, which is what the driver uses for slot 0. Test: s56.
static BOOL viewportFix;

static void setDefaultViewport(id<MTLRenderCommandEncoder> encoder, MTLRenderPassDescriptor *descriptor) {
    NSUInteger width = descriptor.renderTargetWidth, height = descriptor.renderTargetHeight;
    if (!width || !height) {
        width = height = NSUIntegerMax;
        MTLRenderPassAttachmentDescriptor *attachments[10] = {descriptor.depthAttachment, descriptor.stencilAttachment};
        for (NSUInteger i = 0; i < 8; i++) attachments[2 + i] = descriptor.colorAttachments[i];
        for (NSUInteger i = 0; i < 10; i++) {
            id<MTLTexture> texture = attachments[i].texture;
            if (!texture) continue;
            width = MIN(width, MAX(texture.width >> attachments[i].level, 1));
            height = MIN(height, MAX(texture.height >> attachments[i].level, 1));
        }
        if (width == NSUIntegerMax) return;
    }
    [encoder setViewport:(MTLViewport){0, 0, (double)width, (double)height, 0, 1}];
}

static id<MTLTexture> ownerOf(id<MTLTexture> texture) {  // the texture itself, or the one that a view shows
    while (texture.parentTexture) texture = texture.parentTexture;
    return texture;
}

// ---- 22. Multisample textures from heaps that a pass doesn't clear -------------------------------------------------
// macOS fills the compression tables of a new multisample texture, but not of one from a heap: they hold whatever the memory held before. A pass that
// starts without caring for the contents and draws over a part of them got wrong samples. Such a pass asks for a clear now, with a color that
// makes item 17 only mark every sample as stored, in the smallest table. The bigger one may keep its old bytes: each of them says in some order
// where a pixel's samples lie, and that's as good as any other. Passes that load keep what's there, whatever it is. Test: a58.
static BOOL heapSamplesFix;
static const uint64_t kOnlyStates = 0x7ff8a58a58a58a58;  // the bits of a NaN that no app clears with
static MTLClearColor onlyStates(void) {
    double marker;
    memcpy(&marker, &kOnlyStates, sizeof marker);
    return MTLClearColorMake(marker, 0, 0, 0);
}
static BOOL isOnlyStates(MTLClearColor color) { return !memcmp(&color.red, &kOnlyStates, sizeof kOnlyStates); }
static MTLRenderPassDescriptor *heapSamplesCleared(MTLRenderPassDescriptor *descriptor) {
    enum { kColorAttachments = 8 };
    MTLRenderPassDescriptor *changed = nil;
    for (NSUInteger i = 0; heapSamplesFix && i < kColorAttachments; i++) {
        MTLRenderPassColorAttachmentDescriptor *color = descriptor.colorAttachments[i];
        if (color.texture.sampleCount < 2 || color.loadAction != MTLLoadActionDontCare || !ownerOf(color.texture).heap) continue;
        if (!changed) changed = [descriptor copy];
        changed.colorAttachments[i].loadAction = MTLLoadActionClear;
        changed.colorAttachments[i].clearColor = onlyStates();
    }
    return changed ?: descriptor;
}

// What the items above change in a pass, and what's left to do when its encoder ends.
static MTLRenderPassDescriptor *changedPass(id commandBuffer, MTLRenderPassDescriptor *descriptor, BOOL *depthAdded, NSMutableArray **resolves, NSArray **route) {
    MTLRenderPassDescriptor *parented = stencilViewToParent(heapSamplesCleared(descriptor)), *withDepth = stencilOnlyWithDepth(parented);
    *depthAdded = withDepth != parented;
    return routeDepthMipStencil(commandBuffer, takeSrgbResolves(withDepth, resolves), route);
}
static void rememberChanges(id encoder, id commandBuffer, BOOL depthAdded, NSArray *resolves, NSArray *route) {
    if (!encoder) return;
    if (depthAdded && origSetDepthStencilState)  // item 12
        objc_setAssociatedObject(encoder, kDepthAddedForStencil, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!resolves && !route) return;
    objc_setAssociatedObject(encoder, kPendingResolves, resolves, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(encoder, kDepthMipRoute, route, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(encoder, kResolveCommandBuffer, commandBuffer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// A parallel encoder clears the attachments itself, and its parts, which come through here as passes that neither load nor clear, only draw.
// So the changes are made to the parallel pass as a whole, and its parts get none of their own. Tests: s106, s110.
static _Thread_local BOOL inParallelPart;

static const void *const kMultisampled = &kMultisampled;  // on encoders of such passes, for item 19
static BOOL isMultisampled(MTLRenderPassDescriptor *descriptor) {
    if (descriptor.depthAttachment.texture.sampleCount > 1 || descriptor.stencilAttachment.texture.sampleCount > 1 || descriptor.defaultRasterSampleCount > 1) return YES;
    for (NSUInteger i = 0; i < 8; i++) if (descriptor.colorAttachments[i].texture.sampleCount > 1) return YES;
    return NO;
}

static id renderEncoder(id self, SEL _cmd, MTLRenderPassDescriptor *descriptor) {
    NSMutableArray *resolves = nil;
    NSArray *route = nil;
    BOOL depthAdded = NO;
    MTLRenderPassDescriptor *changed = inParallelPart ? descriptor : changedPass(self, descriptor, &depthAdded, &resolves, &route);
    id encoder = origRenderEncoder(self, _cmd, changed);
    if (encoder && isMultisampled(descriptor)) objc_setAssociatedObject(encoder, kMultisampled, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (encoder && viewportFix) setDefaultViewport(encoder, descriptor);
    rememberChanges(encoder, self, depthAdded, resolves, route);
    return encoder;
}

// The driver keeps depth compressed. When a parallel pass clears the depth of an array's slice, it leaves the slice's compression table as
// it is, so of a new texture only the cleared depth was read back, not what the parts drew. Ordinary passes set the table up: one of them
// does the clear, and the parallel pass loads the result. Test: s108.
static BOOL belongsToArray(id<MTLTexture> texture) { return ownerOf(texture).arrayLength > 1; }
static MTLRenderPassDescriptor *withDepthArrayCleared(id commandBuffer, MTLRenderPassDescriptor *descriptor) {
    if (descriptor.depthAttachment.loadAction != MTLLoadActionClear || !belongsToArray(descriptor.depthAttachment.texture)) return descriptor;
    MTLRenderPassDescriptor *clearing = [MTLRenderPassDescriptor renderPassDescriptor];
    clearing.depthAttachment = descriptor.depthAttachment;
    clearing.depthAttachment.resolveTexture = nil;
    clearing.depthAttachment.storeAction = MTLStoreActionStore;
    clearing.renderTargetArrayLength = descriptor.renderTargetArrayLength;
    [origRenderEncoder(commandBuffer, @selector(renderCommandEncoderWithDescriptor:), clearing) endEncoding];
    MTLRenderPassDescriptor *loading = [descriptor copy];
    loading.depthAttachment.loadAction = MTLLoadActionLoad;
    return loading;
}

static RenderEncoderIMP origParallelEncoder;
static id parallelEncoder(id self, SEL _cmd, MTLRenderPassDescriptor *descriptor) {
    NSMutableArray *resolves = nil;
    NSArray *route = nil;
    BOOL depthAdded = NO;
    MTLRenderPassDescriptor *changed = changedPass(self, descriptor, &depthAdded, &resolves, &route);
    id encoder = origParallelEncoder(self, _cmd, withDepthArrayCleared(self, changed));
    rememberChanges(encoder, self, depthAdded, resolves, route);
    return encoder;
}

static id (*origParallelPart)(id, SEL);
static id parallelPart(id self, SEL _cmd) {
    inParallelPart = YES;
    id encoder = origParallelPart(self, _cmd);
    inParallelPart = NO;
    if (encoder && objc_getAssociatedObject(self, kDepthAddedForStencil))
        objc_setAssociatedObject(encoder, kDepthAddedForStencil, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return encoder;
}

static EndEncodingIMP origParallelEndEncoding;
static void endWithChanges(id self, SEL _cmd, EndEncodingIMP original) {
    NSArray *resolves = objc_getAssociatedObject(self, kPendingResolves);
    NSArray *route = objc_getAssociatedObject(self, kDepthMipRoute);
    id<MTLCommandBuffer> commandBuffer = objc_getAssociatedObject(self, kResolveCommandBuffer);
    original(self, _cmd);
    if (!resolves && !route) return;
    objc_setAssociatedObject(self, kPendingResolves, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, kDepthMipRoute, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, kResolveCommandBuffer, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (route) finishDepthMipRoute(commandBuffer, route);
    if (!resolves) return;
    if (verbose()) fprintf(stderr, "[bronzecompat] %lu sRGB attachment(s) resolved in a shader\n", (unsigned long)resolves.count);
    for (MTLRenderPassColorAttachmentDescriptor *attachment in resolves) {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = attachment.resolveTexture;
        pass.colorAttachments[0].level = attachment.resolveLevel;
        pass.colorAttachments[0].slice = attachment.resolveSlice;
        pass.colorAttachments[0].depthPlane = attachment.resolveDepthPlane;
        pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
        [encoder setRenderPipelineState:srgbPipeline(attachment.texture.device, attachment.texture.pixelFormat, @"srgbResolveFragment")];
        [encoder setFragmentTexture:attachment.texture atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [encoder endEncoding];
    }
}

static void renderEndEncoding(id self, SEL _cmd) { endWithChanges(self, _cmd, origRenderEndEncoding); }
static void parallelEndEncoding(id self, SEL _cmd) { endWithChanges(self, _cmd, origParallelEndEncoding); }

static void installParallelPassHooks(Class commandBuffer) {
    Class encoder = objc_getClass("BronzeMtlParallelRenderCmdEncoder");
    if (disabled("AMD_BRONZE_PARALLEL") || !definesMethod(commandBuffer, @selector(parallelRenderCommandEncoderWithDescriptor:)) ||
        !definesMethod(encoder, @selector(renderCommandEncoder)) || !definesMethod(encoder, @selector(endEncoding)))
        return;
    origParallelEndEncoding = (EndEncodingIMP)swizzle(encoder, @selector(endEncoding), (IMP)parallelEndEncoding);
    origParallelPart = (id (*)(id, SEL))swizzle(encoder, @selector(renderCommandEncoder), (IMP)parallelPart);
    origParallelEncoder = (RenderEncoderIMP)swizzle(commandBuffer, @selector(parallelRenderCommandEncoderWithDescriptor:), (IMP)parallelEncoder);
}

static void installRenderPassHooks(void) {
    Class commandBuffer = objc_getClass("BronzeMtlCmdBuffer"), encoder = objc_getClass("BronzeMtlRenderCmdEncoder");
    if (!definesMethod(commandBuffer, @selector(renderCommandEncoderWithDescriptor:))) return;
    BOOL srgbResolve = !disabled("AMD_BRONZE_SRGB_RESOLVE");
    if (definesMethod(encoder, @selector(endEncoding)) && (srgbResolve || depthMipFixInstalled()))
        origRenderEndEncoding = (EndEncodingIMP)swizzle(encoder, @selector(endEncoding), (IMP)renderEndEncoding);
    srgbResolveFix = srgbResolve && origRenderEndEncoding;
    viewportFix = !disabled("AMD_BRONZE_VIEWPORTS") && definesMethod(encoder, @selector(setViewport:));
    heapSamplesFix = !disabled("AMD_BRONZE_HEAP_SAMPLES");
    if (!origViewInit && !origRenderEndEncoding && !viewportFix && !heapSamplesFix) return;
    origRenderEncoder = (RenderEncoderIMP)swizzle(commandBuffer, @selector(renderCommandEncoderWithDescriptor:), (IMP)renderEncoder);
    if (origRenderEndEncoding) installParallelPassHooks(commandBuffer);
}

// ---- 5. Depth or stencil to a buffer with row pitch 0 --------------------------------------------------------------
// wgpu passes destinationBytesPerRow 0 when WebGPU leaves bytesPerRow out, as it may for a single row. The driver takes that
// for colour, but for one aspect of a combined depth/stencil texture it writes nothing (WebGPU conformance
// render_pass,clear_value:stencil_clear_value in Firefox). A zero pitch becomes the tightly packed one. Test: s26.
typedef void (*CopyToBufferIMP)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, NSUInteger, MTLBlitOption);
static CopyToBufferIMP origCopyToBuffer;

static BOOL isStencil8StandIn(id texture);  // item 11
static void copyToBuffer(id self, SEL _cmd, id texture, NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLSize size, id buffer,
                         NSUInteger offset, NSUInteger bytesPerRow, NSUInteger bytesPerImage, MTLBlitOption options) {
    if (!(options & (MTLBlitOptionDepthFromDepthStencil | MTLBlitOptionStencilFromDepthStencil)) && isStencil8StandIn(texture))
        options |= MTLBlitOptionStencilFromDepthStencil;  // item 11
    NSUInteger bytes = options & MTLBlitOptionStencilFromDepthStencil ? 1 : options & MTLBlitOptionDepthFromDepthStencil ? 4 : 0;
    if (bytes && !bytesPerRow) bytesPerRow = size.width * bytes;
    if (bytes && !bytesPerImage) bytesPerImage = bytesPerRow * size.height;
    origCopyToBuffer(self, _cmd, texture, slice, level, origin, size, buffer, offset, bytesPerRow, bytesPerImage, options);
}

static void installCopyFix(void) {
    Class blit = objc_getClass("BronzeMtlBlitCmdEncoder");
    SEL selector = @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:options:);
    if (definesMethod(blit, selector)) origCopyToBuffer = (CopyToBufferIMP)swizzle(blit, selector, (IMP)copyToBuffer);
}

// ---- 6. Vertex strides that aren't a multiple of 4, in WebKit -----------------------------------------------------------
// For a draw of one vertex, WebKit's WebGPU (RenderPipeline::recomputeLastStrideAsStride) copies the pipeline with the stride
// set to the end of the last attribute, which can be any size: 2 for snorm8x2. This driver refuses that ("Buffer stride is
// not a multiple of 4 bytes"), WebKit then draws with no pipeline set, and the driver crashes on a null pointer, which takes
// down Safari's GPU process (WebGPU CTS api,validation,encoding,cmds,render,draw:vertex_buffer_OOB). The next multiple of 4
// fetches the same vertex. Only in WebKit: for anyone else the error is the API's answer. Test: s29.
typedef void (*SetStrideIMP)(id, SEL, NSUInteger);
static SetStrideIMP origSetStride;

static void setStride(id self, SEL _cmd, NSUInteger stride) {
    if (stride != NSUIntegerMax) stride = (stride + 3) & ~(NSUInteger)3;  // NSUIntegerMax: MTLBufferLayoutStrideDynamic
    origSetStride(self, _cmd, stride);
}

// WebKit's WebGPU sets GPUMultisampleState.mask with the descriptor's sample mask. This driver takes 0 to mean no mask and
// draws every sample, where nothing should be drawn (WebGPU CTS occlusionQuery sample_mask, sampleMask=0). A bit past the
// last sample of any target isn't 0 to the driver and covers no sample. Only WebKit calls this. Test: s30.
typedef void (*SetSampleMaskIMP)(id, SEL, NSUInteger);
static SetSampleMaskIMP origSetSampleMask;

static void setSampleMask(id self, SEL _cmd, NSUInteger mask) {
    origSetSampleMask(self, _cmd, mask ? mask : 0x100);
}

static void installWebKitFixes(void) {
    if (strncmp(getprogname(), "com.apple.WebKit", 16)) return;
    origSetStride = (SetStrideIMP)swizzle(objc_getClass("MTLVertexBufferLayoutDescriptorInternal"), @selector(setStride:), (IMP)setStride);
    origSetSampleMask = (SetSampleMaskIMP)swizzle(objc_getClass("MTLRenderPipelineDescriptorInternal"), @selector(setSampleMask:), (IMP)setSampleMask);
}

// ---- 8. Memoryless textures ------------------------------------------------------------------------------------------
// MTLStorageModeMemoryless needs tile memory, which only Apple GPUs have, and for this driver's device macOS 26's Metal aborts
// the process on it (-[MTLTextureDescriptorInternal validateWithDevice:], called by the driver's texture init). Apps check
// supportsFamily:Apple*, which this device answers NO, but some versions of WebKit's WebGPU asked for it for every transient
// attachment (WebGPU conformance render_pass,resolve). The driver gets a copy of the descriptor with private storage,
// so the app's descriptor stays as it was; the texture then takes video memory, as it would on any GPU but Apple's. Only the
// device's own newTextureWithDescriptor: does this: heap, buffer and IOSurface textures take their storage from what backs them. Test: s27.
typedef void *(*NewTextureIMP)(void *, SEL, void *);
static NewTextureIMP origNewTexture;
static BOOL memorylessFix;
static BOOL needsDepthMipLayout(MTLTextureDescriptor *descriptor);
static __thread BOOL creatingDepthMips;  // item 10
static __thread uint32_t changedDepthLevels;  // item 10: levels whose depth plane lost the stencil padding
static void markDepthMipTexture(void *texture, uint32_t levels);
static BOOL needsStencil8StandIn(MTLTextureDescriptor *descriptor);  // item 11
static void finishStencil8StandIn(void *texture);

// Makes a texture with what items 10 and 11 change in its layout. Tests: s37, s48, s115.
static MTLTextureDescriptor *stencil8StandInDescriptor(MTLTextureDescriptor *requested) {
    MTLTextureDescriptor *standIn = [requested copy];
    standIn.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    standIn.usage |= MTLTextureUsagePixelFormatView;
    return standIn;
}
static void withChangedLayout(MTLTextureDescriptor *requested, void *(^make)(void *descriptor)) {
    BOOL standIn = needsStencil8StandIn(requested);
    if (standIn) requested = stencil8StandInDescriptor(requested);
    BOOL outer = creatingDepthMips;
    uint32_t outerLevels = changedDepthLevels;
    creatingDepthMips = !standIn && needsDepthMipLayout(requested);  // a stand-in's depth is never read, and its stencil keeps the driver's layout
    changedDepthLevels = 0;
    void *texture = make((__bridge void *)requested);
    if (texture && creatingDepthMips && changedDepthLevels) markDepthMipTexture(texture, changedDepthLevels);
    if (texture && standIn) finishStencil8StandIn(texture);
    creatingDepthMips = outer;
    changedDepthLevels = outerLevels;
}

static void *newTexture(void *self, SEL _cmd, void *descriptor) {
    MTLTextureDescriptor *requested = (__bridge MTLTextureDescriptor *)descriptor;
    if (memorylessFix && requested.storageMode == MTLStorageModeMemoryless) {
        requested = [requested copy];
        requested.storageMode = MTLStorageModePrivate;
        if (verbose()) fprintf(stderr, "[bronzecompat] memoryless texture made private\n");
    }
    __block void *texture = NULL;
    withChangedLayout(requested, ^(void *changed) { return texture = origNewTexture(self, _cmd, changed); });
    return texture;
}

// Textures from heaps get the same layouts, and apps ask first how much of the heap they take. One that didn't ask may have made its heap
// too small for the changed texture, and gets the unchanged one.
typedef void *(*NewHeapTextureIMP)(void *, SEL, void *), *(*NewHeapTextureAtIMP)(void *, SEL, void *, NSUInteger);
typedef MTLSizeAndAlign (*HeapTextureSizeIMP)(void *, SEL, void *);
static NewHeapTextureIMP origNewHeapTexture;
static NewHeapTextureAtIMP origNewHeapTextureAt;
static HeapTextureSizeIMP origHeapTextureSize;

// Their depth stays uncompressed: after hundreds of heaps in the same memory, passes, shaders and copies saw old texels in depth textures that
// had a compression table. ../tools/redirect_calls.py makes the driver ask here for the table's layout. Test: tools/depthfuzz.m, seeds 1 to 2500.
typedef int (*AddrComputeHtileInfoFn)(void *, const void *, void *);
static AddrComputeHtileInfoFn origAddrComputeHtileInfo;
static __thread BOOL creatingHeapTexture;
static int addrComputeHtileInfo(void *lib, const void *in, void *out) {
    enum { kNotSupported = 4 };
    return creatingHeapTexture ? kNotSupported : origAddrComputeHtileInfo(lib, in, out);
}
static void withHeapTextureLayout(void *descriptor, void *(^make)(void *descriptor)) {
    creatingHeapTexture = YES;
    __block BOOL made = NO;
    withChangedLayout((__bridge MTLTextureDescriptor *)descriptor, ^(void *changed) {
        void *texture = make(changed);
        made = texture != NULL;
        return texture;
    });
    if (!made) make(descriptor);
    creatingHeapTexture = NO;
}

static void *newHeapTexture(void *self, SEL _cmd, void *descriptor) {
    __block void *texture = NULL;
    withHeapTextureLayout(descriptor, ^(void *changed) { return texture = origNewHeapTexture(self, _cmd, changed); });
    return texture;
}
static void *newHeapTextureAt(void *self, SEL _cmd, void *descriptor, NSUInteger offset) {
    __block void *texture = NULL;
    withHeapTextureLayout(descriptor, ^(void *changed) { return texture = origNewHeapTextureAt(self, _cmd, changed, offset); });
    return texture;
}
static MTLSizeAndAlign heapTextureSize(void *self, SEL _cmd, void *descriptor) {
    __block MTLSizeAndAlign size;
    creatingHeapTexture = YES;
    withChangedLayout((__bridge id)descriptor, ^(void *changed) { size = origHeapTextureSize(self, _cmd, changed); return (void *)NULL; });
    creatingHeapTexture = NO;
    return size;
}

static void installNewTextureHooks(void) {
    Class device = objc_getClass("BronzeMtlDevice"), heap = objc_getClass("BronzeMtlHeap");
    origNewTexture = (NewTextureIMP)swizzle(device, @selector(newTextureWithDescriptor:), (IMP)newTexture);
    SEL size = @selector(heapTextureSizeAndAlignWithDescriptor:), make = @selector(newTextureWithDescriptor:), makeAt = sel_registerName("newTextureWithDescriptor:atOffset:");
    if (disabled("AMD_BRONZE_HEAP_TEXTURES") || !definesMethod(device, size) || !definesMethod(heap, make) || !definesMethod(heap, makeAt)) return;
    origHeapTextureSize = (HeapTextureSizeIMP)swizzle(device, size, (IMP)heapTextureSize);
    origNewHeapTexture = (NewHeapTextureIMP)swizzle(heap, make, (IMP)newHeapTexture);
    origNewHeapTextureAt = (NewHeapTextureAtIMP)swizzle(heap, makeAt, (IMP)newHeapTextureAt);
}

// ---- 11. Stencil8 textures with several levels or slices --------------------------------------------------------------
// The driver lays a Stencil8 texture out like the stencil plane of Depth32Float_Stencil8 (1D tiled) but gives its mip
// table and image descriptor tile index 0 (2D tiled), which only one level and slice survive: past that, blits, the depth
// unit and shaders address it three different ways (s37: after a pass on level 0 / slice 0, the stencil test and shader
// reads see nothing that blits put there; WebGPU stencil8 textures with mips or array layers in Safari and Firefox).
// Setting tile index 4 everywhere makes shaders and blits agree but not the depth unit, whose stencil-only setup keeps
// a leftover depth tiling (item 12). So such textures (single sample, more than one level or slice) are made as
// Depth32Float_Stencil8, which is right everywhere: their image descriptor is the stencil view's (shaders read stencil
// from the texture itself), copied into the device's descriptor table again; blits to and from buffers get
// MTLBlitOptionStencilFromDepthStencil; copies with a real Stencil8 texture go through a buffer; render passes get the
// depth attachment of item 12; Stencil8 views of them are stencil views (item 1). The texture reports
// Depth32Float_Stencil8 (5 bytes a texel instead of 1), and Stencil8 views of it are X32_Stencil8 views (Metal refuses
// Stencil8 ones). Textures from heaps too: AMD_BRONZE_HEAP_TEXTURES=0 turns that off, for item 10 as well. Tests: s37, s48, s115.
static const void *const kStencil8StandIn = &kStencil8StandIn;

static BOOL needsStencil8StandIn(MTLTextureDescriptor *descriptor) {
    static int enabled = -1;
    if (enabled < 0) enabled = !disabled("AMD_BRONZE_STENCIL8");
    return enabled && descriptor.pixelFormat == MTLPixelFormatStencil8 && descriptor.sampleCount <= 1 &&
           (descriptor.mipmapLevelCount > 1 || descriptor.arrayLength > 1 || descriptor.textureType == MTLTextureTypeCube ||
            descriptor.textureType == MTLTextureTypeCubeArray) &&
           membersOffset && resOffset >= 0 && setGlobalSRD;
}

// Metal's validation layer (Xcode turns it on) checks copies, passes and pipelines against the pixel format its own wrapper of the texture
// reports, so there a stand-in is what the app asked for.
@interface NSObject (ValidationLayerWrapper)
- (id)baseObject;
@end
static MTLPixelFormat (*origValidatedPixelFormat)(id, SEL);
static MTLPixelFormat validatedPixelFormat(id wrapper, SEL _cmd) {
    return isStencil8StandIn([wrapper baseObject]) ? MTLPixelFormatStencil8 : origValidatedPixelFormat(wrapper, _cmd);
}
static void showStandInsAsStencil8ToValidation(void) {
    Class wrapper = objc_getClass("MTLToolsTexture");
    if (wrapper) origValidatedPixelFormat = (MTLPixelFormat (*)(id, SEL))swizzle(wrapper, @selector(pixelFormat), (IMP)validatedPixelFormat);
}

static void finishStencil8StandIn(void *texture) {
    static dispatch_once_t once;  // not earlier: the layer is loaded when the app asks for a device
    dispatch_once(&once, ^{ showStandInsAsStencil8ToValidation(); });
    id<MTLTexture> t = (__bridge id)texture, view = [t newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    unsigned slot = (unsigned)*(uint64_t *)((uint8_t *)texture + membersOffset + 0x50);
    if (view && slot) {
        memcpy((uint8_t *)texture + resOffset, (uint8_t *)(__bridge void *)view + resOffset, 32);
        setGlobalSRD((__bridge void *)t.device, 0, slot, 8, (uint8_t *)texture + resOffset, false);
    }
    objc_setAssociatedObject(t, kStencil8StandIn, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (verbose()) fprintf(stderr, "[bronzecompat] Stencil8 texture (%lu levels, %lu slices) made as Depth32Float_Stencil8\n",
                           (unsigned long)t.mipmapLevelCount, (unsigned long)t.arrayLength);
}

static BOOL isStencil8StandIn(id texture) {
    if (!texture || ![texture respondsToSelector:@selector(parentTexture)]) return NO;
    while ([texture parentTexture]) texture = [texture parentTexture];
    return objc_getAssociatedObject(texture, kStencil8StandIn) != nil;
}

typedef void (*FromBufferIMP)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin);
typedef void (*FromBufferOptionsIMP)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin, MTLBlitOption);
typedef void (*ToBufferIMP)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, NSUInteger);
typedef void (*TextureToTextureIMP)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin);
typedef void (*TextureLevelsIMP)(id, SEL, id, NSUInteger, NSUInteger, id, NSUInteger, NSUInteger, NSUInteger, NSUInteger);
static FromBufferIMP origFromBuffer;
static FromBufferOptionsIMP origFromBufferOptions;
static ToBufferIMP origToBuffer;
static TextureToTextureIMP origTextureToTexture;
static TextureLevelsIMP origTextureLevels;

// ---- 14. Buffer copies into a texture view of slice 1+ -------------------------------------------------------------
// A copy from a buffer into a texture view whose first slice isn't its parent's slice 0 (a single-face 2D view of a cube,
// a view of a 2D array's slice 1+), and that covers the whole slice, is written nowhere: not to the view's slice, not
// to slice 0, not anywhere in a 128-slice array. Smaller regions, copies into views of another level only, and copies
// from a texture into the same view are right. Such copies go to the parent texture at the view's slice and level, when
// the view has the parent's pixel format. Test: s65 (on the AMD GPU).
static BOOL viewUploadFix;

static id uploadTarget(id texture, NSUInteger *slice, NSUInteger *level) {
    while (viewUploadFix && [texture respondsToSelector:@selector(parentTexture)]) {
        id<MTLTexture> view = texture, parent = view.parentTexture;
        if (!parent || !view.parentRelativeSlice || view.pixelFormat != parent.pixelFormat) break;
        *slice += view.parentRelativeSlice;
        *level += view.parentRelativeLevel;
        texture = parent;
    }
    return texture;
}

static void fromBuffer(id self, SEL _cmd, id buffer, NSUInteger offset, NSUInteger bytesPerRow, NSUInteger bytesPerImage, MTLSize size,
                       id texture, NSUInteger slice, NSUInteger level, MTLOrigin origin) {
    texture = uploadTarget(texture, &slice, &level);  // item 14
    if (!isStencil8StandIn(texture)) return origFromBuffer(self, _cmd, buffer, offset, bytesPerRow, bytesPerImage, size, texture, slice, level, origin);
    [self copyFromBuffer:buffer sourceOffset:offset sourceBytesPerRow:bytesPerRow sourceBytesPerImage:bytesPerImage sourceSize:size
               toTexture:texture destinationSlice:slice destinationLevel:level destinationOrigin:origin options:MTLBlitOptionStencilFromDepthStencil];
}

static void fromBufferOptions(id self, SEL _cmd, id buffer, NSUInteger offset, NSUInteger bytesPerRow, NSUInteger bytesPerImage, MTLSize size,
                              id texture, NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLBlitOption options) {
    texture = uploadTarget(texture, &slice, &level);  // item 14
    if (!(options & (MTLBlitOptionDepthFromDepthStencil | MTLBlitOptionStencilFromDepthStencil)) && isStencil8StandIn(texture))
        options |= MTLBlitOptionStencilFromDepthStencil;
    origFromBufferOptions(self, _cmd, buffer, offset, bytesPerRow, bytesPerImage, size, texture, slice, level, origin, options);
}

static void toBuffer(id self, SEL _cmd, id texture, NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLSize size, id buffer,
                     NSUInteger offset, NSUInteger bytesPerRow, NSUInteger bytesPerImage) {
    if (!isStencil8StandIn(texture)) return origToBuffer(self, _cmd, texture, slice, level, origin, size, buffer, offset, bytesPerRow, bytesPerImage);
    [self copyFromTexture:texture sourceSlice:slice sourceLevel:level sourceOrigin:origin sourceSize:size toBuffer:buffer destinationOffset:offset
        destinationBytesPerRow:bytesPerRow destinationBytesPerImage:bytesPerImage options:MTLBlitOptionStencilFromDepthStencil];
}

// One region between a stand-in and a real Stencil8 texture: stencil bytes through a temporary buffer.
static void stencilThroughBuffer(id<MTLBlitCommandEncoder> blit, id<MTLTexture> from, NSUInteger fromSlice, NSUInteger fromLevel, MTLOrigin fromOrigin,
                                 MTLSize size, id<MTLTexture> to, NSUInteger toSlice, NSUInteger toLevel, MTLOrigin toOrigin) {
    NSUInteger rowBytes = size.width, imageBytes = rowBytes * size.height;
    id<MTLBuffer> bounce = [from.device newBufferWithLength:MAX(imageBytes * size.depth, 1) options:MTLResourceStorageModePrivate];
    keepUntilCompleted(commandBufferOf(blit), bounce);
    [blit copyFromTexture:from sourceSlice:fromSlice sourceLevel:fromLevel sourceOrigin:fromOrigin sourceSize:size toBuffer:bounce destinationOffset:0
        destinationBytesPerRow:rowBytes destinationBytesPerImage:imageBytes
                  options:isStencil8StandIn(from) ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionNone];
    [blit copyFromBuffer:bounce sourceOffset:0 sourceBytesPerRow:rowBytes sourceBytesPerImage:imageBytes sourceSize:size toTexture:to
        destinationSlice:toSlice destinationLevel:toLevel destinationOrigin:toOrigin
                 options:isStencil8StandIn(to) ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionNone];
}

static void textureToTexture(id self, SEL _cmd, id from, NSUInteger fromSlice, NSUInteger fromLevel, MTLOrigin fromOrigin, MTLSize size, id to,
                             NSUInteger toSlice, NSUInteger toLevel, MTLOrigin toOrigin) {
    if (isStencil8StandIn(from) == isStencil8StandIn(to))
        return origTextureToTexture(self, _cmd, from, fromSlice, fromLevel, fromOrigin, size, to, toSlice, toLevel, toOrigin);
    stencilThroughBuffer(self, from, fromSlice, fromLevel, fromOrigin, size, to, toSlice, toLevel, toOrigin);
}

static void textureLevels(id self, SEL _cmd, id from, NSUInteger fromSlice, NSUInteger fromLevel, id to, NSUInteger toSlice, NSUInteger toLevel,
                          NSUInteger sliceCount, NSUInteger levelCount) {
    if (isStencil8StandIn(from) == isStencil8StandIn(to))
        return origTextureLevels(self, _cmd, from, fromSlice, fromLevel, to, toSlice, toLevel, sliceCount, levelCount);
    id<MTLTexture> source = from;
    for (NSUInteger l = 0; l < levelCount; l++)
        for (NSUInteger s = 0; s < sliceCount; s++) {
            MTLSize size = MTLSizeMake(MAX(source.width >> (fromLevel + l), 1), MAX(source.height >> (fromLevel + l), 1), 1);
            stencilThroughBuffer(self, from, fromSlice + s, fromLevel + l, MTLOriginMake(0, 0, 0), size, to, toSlice + s, toLevel + l,
                                 MTLOriginMake(0, 0, 0));
        }
}

// Metal itself refuses a Stencil8 view of a Depth32Float_Stencil8 texture (it asserts), so a Stencil8 view of a stand-in
// is made as the X32_Stencil8 view it means. As a stencil attachment, such a view becomes its stand-in (item 1). The
// hooks return the +1 view as void *, outside ARC, as the view init hook does.
typedef void *(*ViewIMP)(id, SEL, MTLPixelFormat);
typedef void *(*ViewRangeIMP)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange);
typedef void *(*ViewSwizzleIMP)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange, MTLTextureSwizzleChannels);
static ViewIMP origView;
static ViewRangeIMP origViewRange;
static ViewSwizzleIMP origViewSwizzle;
static MTLPixelFormat standInViewFormat(id texture, MTLPixelFormat format) {
    return format == MTLPixelFormatStencil8 && isStencil8StandIn(texture) ? MTLPixelFormatX32_Stencil8 : format;
}
static void *view(id self, SEL _cmd, MTLPixelFormat format);
static void *view(id self, SEL _cmd, MTLPixelFormat format) {
    format = standInViewFormat(self, format);
    return needsWholeRangeView(self, format) ? wholeRangeView(self, format) : origView(self, _cmd, format);
}
static void *viewRange(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices);
static void *viewRange(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices) {
    return origViewRange(self, _cmd, standInViewFormat(self, format), type, levels, slices);
}
static void *viewSwizzle(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices,
                         MTLTextureSwizzleChannels swizzle);
static void *viewSwizzle(id self, SEL _cmd, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices,
                         MTLTextureSwizzleChannels swizzle) {
    return origViewSwizzle(self, _cmd, standInViewFormat(self, format), type, levels, slices, swizzle);
}

static void installStencil8Fix(void) {
    Class blit = objc_getClass("BronzeMtlBlitCmdEncoder");
    BOOL stencil8 = !disabled("AMD_BRONZE_STENCIL8");
    viewUploadFix = !disabled("AMD_BRONZE_VIEW_UPLOADS");  // item 14 shares the buffer-to-texture hooks
    if (stencil8 || viewUploadFix) {
        origFromBuffer = (FromBufferIMP)swizzle(blit, @selector(copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:), (IMP)fromBuffer);
        origFromBufferOptions = (FromBufferOptionsIMP)swizzle(blit, @selector(copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:options:), (IMP)fromBufferOptions);
    }
    viewUploadFix = viewUploadFix && origFromBuffer && origFromBufferOptions;
    if (!stencil8) return;
    Class texture = objc_getClass("BronzeMtlTexture");
    origView = (ViewIMP)swizzle(texture, @selector(newTextureViewWithPixelFormat:), (IMP)view);
    origViewRange = (ViewRangeIMP)swizzle(texture, @selector(newTextureViewWithPixelFormat:textureType:levels:slices:), (IMP)viewRange);
    origViewSwizzle = (ViewSwizzleIMP)swizzle(texture, @selector(newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:), (IMP)viewSwizzle);
    origToBuffer = (ToBufferIMP)swizzle(blit, @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:), (IMP)toBuffer);
    origTextureToTexture = (TextureToTextureIMP)swizzle(blit, @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:), (IMP)textureToTexture);
    origTextureLevels = (TextureLevelsIMP)swizzle(blit, @selector(copyFromTexture:sourceSlice:sourceLevel:toTexture:destinationSlice:destinationLevel:sliceCount:levelCount:), (IMP)textureLevels);
}

// ---- 9. MSL 3.2 device coherence ----------------------------------------------------------------------------------
// MSL 3.2 (macOS 15) added memory coherence, and SPIRV-Cross (MoltenVK) uses it for every Vulkan Coherent storage buffer
// (`coherent device T *`). This driver's compiler fails any buffer with device coherence when the pipeline is made
// ("Compiler encountered an internal error"), so the Vulkan pipeline isn't created. Metal implements coherence for
// Apple silicon only, so on these GPUs it means what volatile means in 3.1. Only the failing forms are rewritten (`coherent(device)` and
// `coherent device` -> `volatile`),
// in source compiled on this driver's device as MSL 3.2 or newer. Coherent textures and threadgroup coherence compile.
// Test: s09.
typedef id (*NewLibrarySyncIMP)(id, SEL, NSString *, MTLCompileOptions *, NSError **) __attribute__((ns_returns_retained));
typedef void (*NewLibraryAsyncIMP)(id, SEL, NSString *, MTLCompileOptions *, id);

static NSString *withoutDeviceCoherence(NSString *source, MTLCompileOptions *options) {
    if (!source || [source rangeOfString:@"coherent"].location == NSNotFound) return source;
    if (options && options.languageVersion < (MTLLanguageVersion)0x30002 /* 3.2; no options = the newest */) return source;
    static NSRegularExpression *qualifier;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        qualifier = [NSRegularExpression regularExpressionWithPattern:@"\\bcoherent(?:\\s*\\(\\s*device\\s*\\)|(?=\\s+device\\b))"
                                                              options:0 error:nil];
    });
    NSString *rewritten = [qualifier stringByReplacingMatchesInString:source options:0 range:NSMakeRange(0, source.length)
                                                         withTemplate:@"volatile"];
    if (verbose() && ![rewritten isEqualToString:source]) fprintf(stderr, "[bronzecompat] MSL device coherence compiled as volatile\n");
    return rewritten;
}

// Metal's _MTLDevice implements both; the driver's device gets its own, which call the inherited one.
static IMP inherited(SEL selector) {
    return class_getMethodImplementation(class_getSuperclass(objc_getClass("BronzeMtlDevice")), selector);
}

static id newLibrarySync(id self, SEL _cmd, NSString *source, MTLCompileOptions *options, NSError **error) __attribute__((ns_returns_retained));
static id newLibrarySync(id self, SEL _cmd, NSString *source, MTLCompileOptions *options, NSError **error) {
    return ((NewLibrarySyncIMP)inherited(_cmd))(self, _cmd, withoutDeviceCoherence(source, options), options, error);
}

static void newLibraryAsync(id self, SEL _cmd, NSString *source, MTLCompileOptions *options, id handler) {
    ((NewLibraryAsyncIMP)inherited(_cmd))(self, _cmd, withoutDeviceCoherence(source, options), options, handler);
}

static BOOL installCoherenceFix(void) {
    Class device = objc_getClass("BronzeMtlDevice");
    return device &&
           class_addMethod(device, @selector(newLibraryWithSource:options:error:), (IMP)newLibrarySync, "@@:@@^@") &&
           class_addMethod(device, @selector(newLibraryWithSource:options:completionHandler:), (IMP)newLibraryAsync, "v@:@@@?");
}

// ---- 10. Depth of mipmapped depth-stencil textures read by shaders ------------------------------------------------
// For the depth plane of Depth24Unorm_Stencil8 and Depth32Float_Stencil8 the driver asks AMD's addrlib
// (AddrComputeSurfaceInfo) for a layout with a separate stencil plane (noStencil off). addrlib then pads the pitch of small
// levels to what the stencil plane needs, since the depth unit addresses both planes with one pitch, and warns in its own
// source that "this actually does not work for mipmap". The texture unit doesn't know about the padding, so shaders read
// the depth of levels 4 or fewer texels wide (and 8x1, 8x2, 8x4, 8x16) from the wrong place: in WebGL, depth24_stencil8
// shadow lookups and texture storage checks (dEQP textureshadow, texstorage*_format_depth_stencil). Render passes and
// blits agree with each other, so only shader reads show it. radeonsi does what this does: mipmapped depth-stencil
// surfaces get their depth plane without the padding ("Keep the depth mip-tail compatible with texturing", Mesa's
// ac_surface.c), here for textures made with ShaderRead usage through newTextureWithDescriptor:.
// What's left, as in radeonsi: at levels 16 tall and 8 or fewer wide the stencil plane needs a larger pitch than the depth
// plane now has, and the depth unit uses the depth plane's, so stencil written by render passes there reads back
// differently through blits and shaders (radeonsi copies stencil through the depth unit; WebGL never reads stencil back).
// The driver calls AddrComputeSurfaceInfo directly, so its entry is patched, after checking its first instructions (the
// same in every copy of the driver), to run the depth-plane call with noStencil set while such a texture is made.
// AMD_BRONZE_DEPTH_MIPS=0 turns it off. Test: s44.
typedef int (*AddrComputeSurfaceInfoFn)(void *, const void *, void *);
static AddrComputeSurfaceInfoFn origAddrComputeSurfaceInfo;  // a copy of the patched entry instructions, then a jump back

// ADDR_COMPUTE_SURFACE_INFO_INPUT (addrinterface.h): the fields used here.
enum { kAddrInputSize = 0x58, kAddrInputSamples = 0x10, kAddrInputFlags = 0x2c };
enum { kAddrFlagDepth = 1u << 1, kAddrFlagNoStencil = 1u << 10 };
enum { kAddrInputMipLevel = 0x24 };
// ADDR_COMPUTE_SURFACE_INFO_OUTPUT: size u32 @0, pitch @4, height @8.
enum { kAddrOutputPitch = 4, kAddrOutputHeight = 8, kAddrOutputMaxSize = 512 };

static BOOL needsDepthMipLayout(MTLTextureDescriptor *descriptor) {
    MTLPixelFormat format = descriptor.pixelFormat;
    return origAddrComputeSurfaceInfo && descriptor.mipmapLevelCount > 1 && descriptor.sampleCount <= 1 &&
           (descriptor.usage & MTLTextureUsageShaderRead) &&
           (format == MTLPixelFormatDepth24Unorm_Stencil8 || format == MTLPixelFormatDepth32Float_Stencil8);
}

static int addrComputeSurfaceInfo(void *lib, const void *in, void *out) {
    uint32_t size, flags, samples;
    if (creatingDepthMips && in) {
        memcpy(&size, in, 4);
        memcpy(&flags, (const char *)in + kAddrInputFlags, 4);
        memcpy(&samples, (const char *)in + kAddrInputSamples, 4);
        if (size == kAddrInputSize && (flags & kAddrFlagDepth) && !(flags & kAddrFlagNoStencil) && samples <= 1) {
            // The padded layout first, to know whether this level changes (see the routing below).
            uint32_t outSize, level, padded[2], plain[2];
            memcpy(&outSize, out, 4);
            memcpy(&level, (const char *)in + kAddrInputMipLevel, 4);
            char scratch[kAddrOutputMaxSize];
            BOOL compared = outSize >= kAddrOutputHeight + 4 && outSize <= sizeof scratch;
            if (compared) {
                memcpy(scratch, out, outSize);
                if (origAddrComputeSurfaceInfo(lib, in, scratch)) compared = NO;
                memcpy(padded, scratch + kAddrOutputPitch, 8);
            }
            char input[kAddrInputSize];
            memcpy(input, in, sizeof input);
            flags |= kAddrFlagNoStencil;
            memcpy(input + kAddrInputFlags, &flags, 4);
            int result = origAddrComputeSurfaceInfo(lib, input, out);
            memcpy(plain, (const char *)out + kAddrOutputPitch, 8);
            if (!result && level < 32 && (!compared || memcmp(padded, plain, 8))) changedDepthLevels |= 1u << level;
            return result;
        }
    }
    return origAddrComputeSurfaceInfo(lib, in, out);
}

// What the depth unit can't follow: it addresses the stencil plane with the depth plane's pitch and slice size, which
// match only while the depth plane keeps the padding. On a level that lost it, render passes would read and write
// stencil away from where blits and shaders have it (stencil tests against blitted stencil fail, from the first slice
// after 0, and at some levels already on slice 0). radeonsi works around the same thing by copying stencil through the
// depth unit; here a render pass whose stencil attachment is such a level goes through a one-level 2D texture of the same
// format: the subresource's depth and stencil are copied in (if the pass loads them), the pass renders there, and they are
// copied back when the encoder ends (if the pass stores them), each way through buffers, which use the stencil plane's own
// layout, as shaders do.
static const void *kDepthMipLevels = &kDepthMipLevels;

static BOOL depthMipFixInstalled(void) { return origAddrComputeSurfaceInfo != NULL; }

static void markDepthMipTexture(void *texture, uint32_t levels) {
    objc_setAssociatedObject((__bridge id)texture, kDepthMipLevels, @(levels), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// Depth and stencil of one subresource into another, through buffers: a texture-to-texture copy writes depth-stencil
// through the depth unit, which on such a level doesn't put stencil where blits and shaders read it. Two encoders, so the
// copies into the buffers are done before the copies out of them.
static void copyDepthStencil(id<MTLCommandBuffer> commandBuffer, id<MTLTexture> from, NSUInteger fromLevel, NSUInteger fromSlice,
                             id<MTLTexture> to, NSUInteger toLevel, NSUInteger toSlice, MTLSize size) {
    NSUInteger pixels = size.width * size.height;
    id<MTLBuffer> depth = [from.device newBufferWithLength:pixels * 4 options:MTLResourceStorageModePrivate];
    id<MTLBuffer> stencil = [from.device newBufferWithLength:pixels options:MTLResourceStorageModePrivate];
    keepUntilCompleted(commandBuffer, depth);
    keepUntilCompleted(commandBuffer, stencil);
    MTLOrigin zero = MTLOriginMake(0, 0, 0);
    id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
    [blit copyFromTexture:from sourceSlice:fromSlice sourceLevel:fromLevel sourceOrigin:zero sourceSize:size toBuffer:depth destinationOffset:0
        destinationBytesPerRow:size.width * 4 destinationBytesPerImage:pixels * 4 options:MTLBlitOptionDepthFromDepthStencil];
    [blit copyFromTexture:from sourceSlice:fromSlice sourceLevel:fromLevel sourceOrigin:zero sourceSize:size toBuffer:stencil destinationOffset:0
        destinationBytesPerRow:size.width destinationBytesPerImage:pixels options:MTLBlitOptionStencilFromDepthStencil];
    [blit endEncoding];
    blit = [commandBuffer blitCommandEncoder];
    [blit copyFromBuffer:depth sourceOffset:0 sourceBytesPerRow:size.width * 4 sourceBytesPerImage:pixels * 4 sourceSize:size toTexture:to
        destinationSlice:toSlice destinationLevel:toLevel destinationOrigin:zero options:MTLBlitOptionDepthFromDepthStencil];
    [blit copyFromBuffer:stencil sourceOffset:0 sourceBytesPerRow:size.width sourceBytesPerImage:pixels sourceSize:size toTexture:to
        destinationSlice:toSlice destinationLevel:toLevel destinationOrigin:zero options:MTLBlitOptionStencilFromDepthStencil];
    [blit endEncoding];
}

// route: @[temporary, texture, level, slice, size (NSValue of MTLSize), copy back]
static MTLRenderPassDescriptor *routeDepthMipStencil(id<MTLCommandBuffer> commandBuffer, MTLRenderPassDescriptor *descriptor,
                                                     NSArray **route) {
    MTLRenderPassStencilAttachmentDescriptor *stencil = descriptor.stencilAttachment;
    id<MTLTexture> texture = stencil.texture;
    if (!origAddrComputeSurfaceInfo || !texture) return descriptor;
    NSUInteger level = stencil.level, slice = stencil.slice;
    while (texture.parentTexture) {  // views: the texture that owns the layout
        level += texture.parentRelativeLevel;
        slice += texture.parentRelativeSlice;
        texture = texture.parentTexture;
    }
    NSNumber *levels = objc_getAssociatedObject(texture, kDepthMipLevels);
    if (!levels || level >= 32 || !(levels.unsignedIntValue & 1u << level)) return descriptor;
    MTLRenderPassDepthAttachmentDescriptor *depth = descriptor.depthAttachment;
    id<MTLTexture> depthTexture = depth.texture;
    if (depthTexture && (depthTexture != stencil.texture || depth.level != stencil.level || depth.slice != stencil.slice))
        return descriptor;  // depth from somewhere else: leave the pass as it is
    MTLSize size = MTLSizeMake(MAX(texture.width >> level, 1), MAX(texture.height >> level, 1), 1);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:texture.pixelFormat width:size.width
                                                                                height:size.height mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> temporary = [texture.device newTextureWithDescriptor:td];
    if (!temporary) return descriptor;
    keepUntilCompleted(commandBuffer, temporary);
    BOOL load = stencil.loadAction == MTLLoadActionLoad || (depthTexture && depth.loadAction == MTLLoadActionLoad);
    BOOL store = stencil.storeAction != MTLStoreActionDontCare || (depthTexture && depth.storeAction != MTLStoreActionDontCare);
    if (load) copyDepthStencil(commandBuffer, texture, level, slice, temporary, 0, 0, size);
    MTLRenderPassDescriptor *rewritten = [descriptor copy];
    rewritten.stencilAttachment.texture = temporary;
    rewritten.stencilAttachment.level = 0;
    rewritten.stencilAttachment.slice = 0;
    if (depthTexture) {
        rewritten.depthAttachment.texture = temporary;
        rewritten.depthAttachment.level = 0;
        rewritten.depthAttachment.slice = 0;
    }
    if (stencil.storeAction == MTLStoreActionUnknown) rewritten.stencilAttachment.storeAction = MTLStoreActionStore;
    if (depthTexture && depth.storeAction == MTLStoreActionUnknown) rewritten.depthAttachment.storeAction = MTLStoreActionStore;
    *route = @[temporary, texture, @(level), @(slice), [NSValue valueWithBytes:&size objCType:@encode(MTLSize)], @(store)];
    if (verbose()) fprintf(stderr, "[bronzecompat] depth-stencil level %lu slice %lu rendered through a temporary\n",
                           (unsigned long)level, (unsigned long)slice);
    return rewritten;
}

static void finishDepthMipRoute(id<MTLCommandBuffer> commandBuffer, NSArray *route) {
    if (![route[5] boolValue]) return;
    MTLSize size;
    [route[4] getValue:&size];
    copyDepthStencil(commandBuffer, route[0], 0, 0, route[1], [route[2] unsignedIntegerValue], [route[3] unsignedIntegerValue], size);
}

// ../tools/redirect_calls.py makes the driver call both functions through pointers.
static void *redirect(void *driver, const char *name, void *replacement) {
    void *function = driver ? dlsym(driver, name) : NULL;
    void **pointer = function ? redirectedCallPointer(function) : NULL;
    if (!pointer) return NULL;
    *pointer = replacement;
    return function;
}
static void installLayoutHooks(const char *driverPath) {
    void *driver = dlopen(driverPath, RTLD_NOLOAD | RTLD_LAZY);
    if (!disabled("AMD_BRONZE_DEPTH_MIPS"))
        origAddrComputeSurfaceInfo = (AddrComputeSurfaceInfoFn)redirect(driver, "AddrComputeSurfaceInfo", (void *)addrComputeSurfaceInfo);
    if (!disabled("AMD_BRONZE_HEAP_DEPTH"))
        origAddrComputeHtileInfo = (AddrComputeHtileInfoFn)redirect(driver, "AddrComputeHtileInfo", (void *)addrComputeHtileInfo);
}

// ---- 15. Logic operations ---------------------------------------------------------------------------------------------
// The driver reads a render pipeline's flags (miscHash of MTLRenderPipelineDescriptorPrivate) as Monterey packed them. Since then
// alphaToCoverageEnabled and alphaToOneEnabled have become two bits wide, and logicOp starts at bit 32, after three unused bits.
// OCLP's GCN31001Compat narrows the first two but leaves the gap, so every flag from logicOp on is three bits too high: "copy", which
// WebKit's ANGLE asks for in pipelines without a logic operation, arrives as "clear", enabled. (s63)
static NSString *const kTranslatedDescriptor = @"_metal31001BronzeDescriptorPrivate";
enum { FlagsOffset = 0xe0, TranslatedFlagsOffset = 0xd0, FlagsBeforeGap = 29, FlagsAfterGap = 32 };
static void *(*translateDescriptor)(id, SEL);
static Class renderPipelineDescriptor;
static ptrdiff_t descriptorPrivateOffset;

static uint64_t translatedByOCLP(uint64_t flags) {
    uint64_t alphaToCoverage = (flags & 0x3) != 0, alphaToOne = (flags & 0xc) != 0;
    return (flags >> 4) << 2 | alphaToOne << 1 | alphaToCoverage;
}
static uint64_t withoutGap(uint64_t flags) {
    return (flags & ((1ull << FlagsBeforeGap) - 1)) | (flags >> FlagsAfterGap) << FlagsBeforeGap;
}
// GCN31001Compat gives NSObject one method for the descriptors of render pipelines, compute pipelines and color attachments. The last
// one's translation is 8 bytes long.
static void *translatedDescriptor(id descriptor, SEL selector) {
    char *translated = translateDescriptor(descriptor, selector);
    if (!translated || ![descriptor isKindOfClass:renderPipelineDescriptor]) return translated;
    const char *current = (const char *)(__bridge void *)descriptor + descriptorPrivateOffset;
    uint64_t flags, *translatedFlags = (uint64_t *)(translated + TranslatedFlagsOffset);
    memcpy(&flags, current + FlagsOffset, sizeof flags);
    if (*translatedFlags == translatedByOCLP(flags)) *translatedFlags = translatedByOCLP(withoutGap(flags));
    return translated;
}
static BOOL installLogicOperationFix(void) {
    Class class = objc_getClass("MTLRenderPipelineDescriptorInternal");
    Ivar private = class ? class_getInstanceVariable(class, "_private") : NULL;
    Method method = class ? class_getInstanceMethod(class, NSSelectorFromString(kTranslatedDescriptor)) : NULL;
    if (!private || !method || disabled("AMD_BRONZE_LOGIC_OPERATION")) return NO;
    renderPipelineDescriptor = class;
    descriptorPrivateOffset = ivar_getOffset(private);
    translateDescriptor = (void *(*)(id, SEL))method_setImplementation(method, (IMP)translatedDescriptor);
    return YES;
}

// ---- 16. Multisample textures without FMASK -------------------------------------------------------------------------
// Before a shader reads a sample, it looks up in the texture's FMASK where that sample lies. The FMASK's descriptor is in the
// driver's global table 2, at the texture's resource index, and data format 0 there means that every sample lies in its own
// place. The driver writes a descriptor only for textures that have an FMASK, and depth and stencil never do. Shaders of the
// others see whatever is at that index; since the table is only made for its first descriptor, that can be address 0. On the
// FirePro D300 and D500 such reads reset the GPU (reported by etho-ya and turbogizzmo, whose AMDMTLFix stops it this way:
// github.com/turbogizzmo/AMDMTLFix). The R9 M370X only resets at times. So the driver's own function writes an empty
// descriptor for each of these textures. Test: a39.
static void (*setTableDescriptor)(void *device, unsigned table, unsigned index, unsigned dwords, const void *descriptor, bool locked);
static ptrdiff_t textureMembers;

static void *describeMissingFmask(void *texture) {
    enum { kFmaskTable = 2, kFmaskInfo = 0x48, kResourceIndex = 0x50 };
    static const uint32_t kEmptyDescriptor[8] = {[3] = 8u << 28 /* 1D image */ | 1u << 9 /* alpha 1 */};
    if (!texture || [(__bridge id<MTLTexture>)texture sampleCount] < 2) return texture;
    const uint8_t *members = (const uint8_t *)texture + textureMembers;
    BOOL hasFmask = *(void *const *)(members + kFmaskInfo) != NULL;
    uint64_t index = *(const uint64_t *)(members + kResourceIndex);
    if (!hasFmask && index)
        setTableDescriptor((__bridge void *)[(__bridge id<MTLTexture>)texture device], kFmaskTable, (unsigned)index, 8, kEmptyDescriptor, false);
    return texture;
}

// Outside ARC for the same reason as the view init.
static void *(*origPlainInit)(void *, SEL, void *, void *), *(*origHeapInit)(void *, SEL, void *, void *, uint64_t, uint64_t, void *, void *),
            *(*origFormatViewInit)(void *, SEL, void *, uint64_t, uint64_t), *(*origSharedInit)(void *, SEL, void *, void *, void *, uint32_t, uint32_t);
static ViewInitIMP origRangeViewInit;
static void *plainInit(void *self, SEL _cmd, void *device, void *descriptor) {
    return describeMissingFmask(origPlainInit(self, _cmd, device, descriptor));
}
static void *heapInit(void *self, SEL _cmd, void *heap, void *resource, uint64_t offset, uint64_t length, void *device, void *descriptor) {
    return describeMissingFmask(origHeapInit(self, _cmd, heap, resource, offset, length, device, descriptor));
}
static void *formatViewInit(void *self, SEL _cmd, void *parent, uint64_t format, uint64_t resourceIndex) {
    return describeMissingFmask(origFormatViewInit(self, _cmd, parent, format, resourceIndex));
}
static void *rangeViewInit(void *self, SEL _cmd, void *parent, MTLPixelFormat format, MTLTextureType type, NSRange levels, NSRange slices,
                           MTLTextureSwizzleChannels swizzleChannels, NSUInteger resourceIndex) {
    return describeMissingFmask(origRangeViewInit(self, _cmd, parent, format, type, levels, slices, swizzleChannels, resourceIndex));
}
static void *sharedInit(void *self, SEL _cmd, void *device, void *descriptor, void *surface, uint32_t plane, uint32_t field) {
    return describeMissingFmask(origSharedInit(self, _cmd, device, descriptor, surface, plane, field));
}

// All of the inits or none: a texture that slipped through would still hang the GPU, but nobody would look for it here.
static BOOL installFmaskFix(const char *driverPath) {
    const struct { const char *selector, *types; IMP hook; void *original; } inits[] = {
        {"initInternalWithDevice:descriptor:", "@32@0:8@16@24", (IMP)plainInit, &origPlainInit},
        {"initWithHeap:resource:offset:length:device:descriptor:", "@64@0:8@16@24Q32Q40@48@56", (IMP)heapInit, &origHeapInit},
        {"initWithTexture:pixelFormat:resourceIndex:", "@40@0:8@16Q24Q32", (IMP)formatViewInit, &origFormatViewInit},
        {"initWithTexture:pixelFormat:textureType:levels:slices:swizzle:resourceIndex:",
         "@84@0:8@16Q24Q32{_NSRange=QQ}40{_NSRange=QQ}56{?=CCCC}72Q76", (IMP)rangeViewInit, &origRangeViewInit},
        {"initShareableWithDevice:descriptor:iosurface:plane:field:", "@48@0:8@16@24^{__IOSurface=}32I40I44", (IMP)sharedInit, &origSharedInit},
    };
    Class texture = objc_getClass("BronzeMtlTexture");
    Ivar members = texture ? class_getInstanceVariable(texture, "m_members") : NULL;
    void *driver = dlopen(driverPath, RTLD_LAZY | RTLD_NOLOAD);
    setTableDescriptor = driver ? dlsym(driver, "_Z30amdMtlBronzeDeviceSetGlobalSRDP15BronzeMtlDevicejjjPKvb") : NULL;
    if (!members || !setTableDescriptor) return NO;
    textureMembers = ivar_getOffset(members);
    for (size_t i = 0; i < sizeof inits / sizeof *inits; i++) {
        SEL selector = sel_registerName(inits[i].selector);
        if (!definesMethod(texture, selector) || strcmp(method_getTypeEncoding(class_getInstanceMethod(texture, selector)), inits[i].types)) return NO;
    }
    for (size_t i = 0; i < sizeof inits / sizeof *inits; i++)
        *(IMP *)inits[i].original = swizzle(texture, sel_registerName(inits[i].selector), inits[i].hook);
    return YES;
}

// ---- 17. Clears of multisample color textures ---------------------------------------------------------------------------
// The driver clears these textures by marking their compression table as cleared and keeping the color in two words, packed as the
// texture's format. Its packing cuts off where Metal and the GPU round, and a negative channel overwrites the ones above it.
// Colors that don't fit in the two words are drawn instead, past the compression tables, with two faults. The tables of a texture in a heap
// still hold what was in the memory before, while macOS fills those of other textures when it allocates them. And nothing flushes the tables
// after the clear: a later pass in the same command buffer took the samples it didn't cover for cleared ones, which are 0.
// ../tools/redirect_calls.py makes the driver call both functions through pointers. (a47)
typedef enum { kUnsignedNormalized, kSignedNormalized, kUnsignedInteger, kSignedInteger } ChannelKind;
typedef struct {
    unsigned char driverFormat;
    ChannelKind kind;
    unsigned char channelBits[4], sourceChannels[4];  // from bit 0 up
} ClearLayout;
#define ONE_CHANNEL(bits) {bits}, {0}
#define TWO_CHANNELS(bits) {bits, bits}, {0, 1}
#define FOUR_CHANNELS(bits) {bits, bits, bits, bits}, {0, 1, 2, 3}
static const ClearLayout kClearLayouts[] = {  // the formats that the driver packs wrongly, by their index in its _ati_si_format_info_table
    {58, kUnsignedNormalized, ONE_CHANNEL(8)}, {59, kUnsignedNormalized, ONE_CHANNEL(16)},
    {60, kUnsignedNormalized, TWO_CHANNELS(8)}, {61, kUnsignedNormalized, TWO_CHANNELS(16)},
    {16, kUnsignedNormalized, FOUR_CHANNELS(8)}, {37, kUnsignedNormalized, FOUR_CHANNELS(16)},
    {15, kUnsignedNormalized, {8, 8, 8, 8}, {2, 1, 0, 3}},
    {48, kUnsignedNormalized, {10, 10, 10, 2}, {0, 1, 2, 3}}, {49, kUnsignedNormalized, {10, 10, 10, 2}, {2, 1, 0, 3}},
    {131, kSignedNormalized, ONE_CHANNEL(8)}, {135, kSignedNormalized, ONE_CHANNEL(16)},
    {132, kSignedNormalized, TWO_CHANNELS(8)}, {136, kSignedNormalized, TWO_CHANNELS(16)},
    {133, kSignedNormalized, FOUR_CHANNELS(8)}, {137, kSignedNormalized, FOUR_CHANNELS(16)},
    {82, kUnsignedInteger, {10, 10, 10, 2}, {0, 1, 2, 3}},
    {123, kSignedInteger, ONE_CHANNEL(8)}, {124, kSignedInteger, ONE_CHANNEL(16)},
    {126, kSignedInteger, TWO_CHANNELS(8)}, {127, kSignedInteger, TWO_CHANNELS(16)},
    {117, kSignedInteger, FOUR_CHANNELS(8)}, {111, kSignedInteger, FOUR_CHANNELS(16)},
};
static double clamped(double value, double lowest, double highest) { return fmin(fmax(value, lowest), highest); }
static double sRGBEncoded(double linear) {
    return linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055;
}
static uint64_t packedChannel(double value, ChannelKind kind, unsigned bits) {
    uint64_t mask = (1ull << bits) - 1;
    double highestSigned = mask >> 1;
    switch (kind) {
        case kUnsignedNormalized: return llrint(clamped(value, 0, 1) * mask);
        case kSignedNormalized: return llrint(clamped(value, -1, 1) * highestSigned) & mask;
        case kUnsignedInteger: return clamped(value, 0, mask);
        case kSignedInteger: return (int64_t)clamped(value, -highestSigned - 1, highestSigned) & mask;
    }
}

typedef unsigned (*PackClearColorFn)(unsigned driverFormat, bool sRGB, MTLClearColor color, uint32_t words[2]);
static PackClearColorFn origPackClearColor;
static unsigned packClearColor(unsigned driverFormat, bool sRGB, MTLClearColor color, uint32_t words[2]) {
    enum { kDoesNotFit = 0 };
    if (isOnlyStates(color)) return kDoesNotFit;
    const double channels[] = {color.red, color.green, color.blue, color.alpha};
    for (size_t i = 0; i < sizeof kClearLayouts / sizeof *kClearLayouts; i++) {
        const ClearLayout *layout = &kClearLayouts[i];
        if (layout->driverFormat != driverFormat) continue;
        uint64_t packed = 0;
        for (unsigned channel = 0, shift = 0; channel < 4 && layout->channelBits[channel]; shift += layout->channelBits[channel++]) {
            unsigned source = layout->sourceChannels[channel];
            BOOL encoded = sRGB && source != 3;
            double value = encoded ? sRGBEncoded(clamped(channels[source], 0, 1)) : channels[source];
            packed |= packedChannel(value, layout->kind, layout->channelBits[channel]) << shift;
        }
        words[0] = (uint32_t)packed, words[1] = packed >> 32;
        return 1;
    }
    return origPackClearColor(driverFormat, sRGB, color, words);
}

typedef void (*DrawClearFn)(void *device, void *commands, void *texture, unsigned level, unsigned slice, unsigned plane, MTLClearColor color,
                            const uint32_t *words, bool wordsAreValid);
static DrawClearFn origDrawClear;
static uint32_t *(*beginCommands)(void *commands, unsigned words);
static void (*endCommands)(void *commands, uint32_t *end);
static void flushCompressionTables(const void *device, void *commands) {
    // What the driver itself sends before it expands a compressed texture, after waiting for shaders: they may still be filling the table.
    // The events are CS_PARTIAL_FLUSH, PS_PARTIAL_FLUSH and CACHE_FLUSH_AND_INV; then a SURFACE_SYNC over all memory.
    enum { kChipFlags = 0xc4, kHasL2Writeback = 0x8000, kWriteBackL2 = 0x40000, kSyncEverything = 0xaee87fc3 };
    uint16_t chipFlags = *(const uint16_t *)((const char *)device + kChipFlags);
    const uint32_t flush[] = {0xc0004600, 0x407, 0xc0004600, 0x410, 0xc0004600, 0x16,
                              0xc0034300, kSyncEverything | (chipFlags & kHasL2Writeback ? kWriteBackL2 : 0), 0xffffffff, 0, 4};
    uint32_t *next = beginCommands(commands, sizeof flush / sizeof *flush);
    memcpy(next, flush, sizeof flush);
    endCommands(commands, next + sizeof flush / sizeof *flush);
}
typedef struct { uint32_t offset, size; } CompressionTable;  // the start of the driver's records of a texture's tables; all layers together
enum { kSampleStates = 0x40, kSampleIndices = 0x48 };  // where a texture keeps the records of its CMASK and its FMASK
static ptrdiff_t resourceMembers;
static const CompressionTable *compressionTable(const void *texture, ptrdiff_t table) {
    return *(const CompressionTable *const *)((const char *)texture + textureMembers + table);
}
// A view shares its texture's tables, so its own number of layers doesn't tell their size.
static uint32_t layersInTables(const void *texture) { return (uint32_t)ownerOf((__bridge id<MTLTexture>)texture).arrayLength; }
static const uint32_t *colorDescriptor(const void *texture) { return (const uint32_t *)((const char *)texture + resourceMembers); }
static uint32_t firstLayer(const void *texture) { return colorDescriptor(texture)[5] & 0x1fff; }
typedef struct {
    uint64_t flags;
    uint32_t unit, reserved0;  // 0: bytes
    void *resource;
    uint64_t address, reserved1[3];
    uint32_t size, value;
    uint64_t reserved2[2];
} MemoryFill;
enum { kBlitter = 0x100 };  // where the driver's records of a device hold what its own draws and copies use
static int (*fillMemory)(void *blitter, void *commands, MemoryFill *fill, unsigned event, unsigned reason);
static void fillCompressionTable(void *device, void *commands, void *texture, ptrdiff_t table, unsigned slice, uint8_t value) {
    enum { kGPUAddress = 0x48, kColorClearEvent = 0x17 };
    const CompressionTable *record = compressionTable(texture, table);
    const uint32_t layers = layersInTables(texture), layer = firstLayer(texture) + slice;
    if (!record || layer >= layers) return;
    uint32_t layerSize = record->size / layers;
    uint64_t address = *(const uint64_t *)((char *)texture + resourceMembers + kGPUAddress) + record->offset + (uint64_t)layerSize * layer;
    MemoryFill fill = {.resource = texture, .address = address, .size = layerSize, .value = value};
    fillMemory((char *)device + kBlitter, commands, &fill, kColorClearEvent, 0);
}
static void drawClear(void *device, void *commands, void *texture, unsigned level, unsigned slice, unsigned plane, MTLClearColor color,
                      const uint32_t *words, bool wordsAreValid) {
    // As macOS fills them for a new texture: every sample is stored, and all samples of a texel show the first one.
    enum { kEverySampleStored = 0xcc, kFirstSample = 0 };
    fillCompressionTable(device, commands, texture, kSampleStates, slice, kEverySampleStored);
    if (isOnlyStates(color)) return flushCompressionTables(device, commands);  // item 22
    fillCompressionTable(device, commands, texture, kSampleIndices, slice, kFirstSample);
    flushCompressionTables(device, commands);
    origDrawClear(device, commands, texture, level, slice, plane, color, words, wordsAreValid);
    flushCompressionTables(device, commands);
}

static BOOL installClearFix(const char *driverPath) {
    void *driver = dlopen(driverPath, RTLD_NOLOAD | RTLD_LAZY);
    if (!driver) return NO;
    beginCommands = dlsym(driver, "_Z23amdMtlBronzeBeginCmdBufP19BronzeCmdBufInfoRecj");
    endCommands = dlsym(driver, "_Z21amdMtlBronzeEndCmdBufP19BronzeCmdBufInfoRecPj");
    fillMemory = dlsym(driver, "_Z20amdMtlBronzeDoMemsetP21BronzeUBMInterfaceRecP19BronzeCmdBufInfoRecP15_UBM_MEMSETINFO22RgpSqttMarkerEventType16RgpBarrierReason");
    Class texture = objc_getClass("BronzeMtlTexture");
    Ivar members = texture ? class_getInstanceVariable(texture, "m_members") : NULL, resource = texture ? class_getInstanceVariable(texture, "_res") : NULL;
    if (!beginCommands || !endCommands || !fillMemory || !members || !resource) return NO;
    textureMembers = ivar_getOffset(members), resourceMembers = ivar_getOffset(resource);
    origPackClearColor = (PackClearColorFn)redirect(driver, "_Z32amdMtlBronzePackClearColorValuesjb13MTLClearColorPj", (void *)packClearColor);
    origDrawClear = (DrawClearFn)redirect(driver, "_Z24amdMtlBronzeDoColorClearP22BronzeDeviceMembersRecP19BronzeCmdBufInfoRecP16BronzeMtlTexturejjj13MTLClearColorPKjb", (void *)drawClear);
    return origPackClearColor && origDrawClear;
}

// ---- 18. FMASK of arrays -----------------------------------------------------------------------------------------------
// A shader finds a layer of an FMASK by the height in the FMASK's descriptor, rounded up to whole tiles. The driver writes the texture's
// own height there, but the FMASK has as many rows as the color, whose tiles can be higher: 128 rows instead of 64 for 40x40 texels with
// 8 samples of up to 2 bytes. Shaders then looked up the samples of all layers above the first in the wrong place. The descriptor gets the
// height that the layers have. Without ../tools/fix_bronze_texture_descriptor.py the driver has no FMASKs on macOS 15 and 26. (a47)
typedef const uint32_t *(*ColorDescriptorFn)(const void *texture);
static ColorDescriptorFn origColorDescriptorForFmask;
static const uint32_t *colorDescriptorForFmask(const void *texture) {  // the driver copies the size and the layers from what this returns
    enum { kDescriptorWords = 8, kHeightShift = 14, kPitchShift = 13, kSamplesShift = 16, kSizeMask = 0x3fff, kEightSamples = 3 };
    static _Thread_local uint32_t withRowsOfFmask[kDescriptorWords];
    const uint32_t *color = origColorDescriptorForFmask(texture);
    const CompressionTable *indices = compressionTable(texture, kSampleIndices);
    const uint32_t layers = layersInTables(texture);
    if (!indices || layers < 2) return color;
    const uint32_t pitch = (color[4] >> kPitchShift & kSizeMask) + 1, bytesPerTexel = (color[3] >> kSamplesShift & 0xf) == kEightSamples ? 4 : 1;
    const uint32_t height = (color[2] >> kHeightShift & kSizeMask) + 1, rows = indices->size / layers / (pitch * bytesPerTexel);
    if (rows <= height || rows > kSizeMask + 1) return color;
    memcpy(withRowsOfFmask, color, sizeof withRowsOfFmask);
    withRowsOfFmask[2] = (color[2] & ~((uint32_t)kSizeMask << kHeightShift)) | (rows - 1) << kHeightShift;
    return withRowsOfFmask;
}

// dlsym doesn't find the driver's static functions. Its symbol table lies in memory like the rest of the file.
static void *staticFunction(const struct mach_header_64 *driver, const char *symbol) {
    const struct segment_command_64 *text = NULL, *linkedit = NULL;
    const struct symtab_command *table = NULL;
    const char *at = (const char *)(driver + 1);
    for (uint32_t i = 0; i < driver->ncmds; i++, at += ((const struct load_command *)at)->cmdsize) {
        const struct load_command *command = (const struct load_command *)at;
        const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
        if (command->cmd == LC_SYMTAB) table = (const struct symtab_command *)command;
        if (command->cmd == LC_SEGMENT_64 && !strcmp(segment->segname, SEG_TEXT)) text = segment;
        if (command->cmd == LC_SEGMENT_64 && !strcmp(segment->segname, SEG_LINKEDIT)) linkedit = segment;
    }
    if (!text || !linkedit || !table) return NULL;
    const char *slide = (const char *)driver - text->vmaddr, *file = slide + linkedit->vmaddr - linkedit->fileoff;
    const struct nlist_64 *symbols = (const struct nlist_64 *)(file + table->symoff);
    for (uint32_t i = 0; i < table->nsyms; i++)
        if ((symbols[i].n_type & N_TYPE) == N_SECT && !strcmp(file + table->stroff + symbols[i].n_un.n_strx, symbol)) return (void *)(slide + symbols[i].n_value);
    return NULL;
}
static BOOL installFmaskLayersFix(const struct mach_header_64 *driver) {
    Class texture = objc_getClass("BronzeMtlTexture");
    Ivar members = texture ? class_getInstanceVariable(texture, "m_members") : NULL, resource = texture ? class_getInstanceVariable(texture, "_res") : NULL;
    void *function = staticFunction(driver, "__ZL19DerefMtlTextureRscDPK16BronzeMtlTexture");
    void **pointer = function ? redirectedCallPointer(function) : NULL;
    if (!members || !resource || !pointer) return NO;
    textureMembers = ivar_getOffset(members), resourceMembers = ivar_getOffset(resource);
    origColorDescriptorForFmask = (ColorDescriptorFn)function;
    *pointer = (void *)colorDescriptorForFmask;
    return YES;
}

// ---- 19. Edges of viewports --------------------------------------------------------------------------------------------
// The GPU draws past the edges of a viewport unless a rectangle of pixels stops it, which the driver works out from the viewport. It moved
// a left or top edge outside of the target to 0 before it added the width or height, so a viewport beyond these edges drew into the target's
// first pixels, and it cut fractions off, which lost the last pixels. The rectangles are worked out anew after each change. (s132)
enum { kMostViewports = 16, kLargestTarget = 16384 };
typedef struct { uint32_t left, right, top, bottom; } PixelRectangle;  // the pixels at right and bottom aren't in it
// Empty without ending at 0, like the driver's own for viewports beyond the right edge. A FirePro D300 is reported to hang with {0}; Mesa avoids that on GCN 1.0, too
static const PixelRectangle kNoPixels = {1, 1, 1, 1};
enum { kViewportRectangles = 0x88, kViewportCount = 0x188, kChangedState = 0x2150, kRectanglesChanged = 1 };  // in the encoder's members
static ptrdiff_t encoderMembers;

static uint32_t firstPixelFrom(double edge, BOOL isMultisampled, BOOL isEnd) {  // its middle counts, or any part of it, where a sample may be
    const double pixel = !isMultisampled ? ceil(edge - 0.5) : isEnd ? ceil(edge) : floor(edge);
    return (uint32_t)fmin(fmax(pixel, 0), kLargestTarget);
}
static PixelRectangle pixelsInViewport(const MTLViewport *v, BOOL isMultisampled) {
    const double right = v->originX + v->width, bottom = v->originY + v->height;
    const PixelRectangle pixels = {firstPixelFrom(fmin(v->originX, right), isMultisampled, NO), firstPixelFrom(fmax(v->originX, right), isMultisampled, YES),
                                   firstPixelFrom(fmin(v->originY, bottom), isMultisampled, NO), firstPixelFrom(fmax(v->originY, bottom), isMultisampled, YES)};
    const BOOL isEmpty = pixels.left >= pixels.right || pixels.top >= pixels.bottom;
    return isEmpty ? kNoPixels : pixels;
}
static void viewportsChanged(id encoder, const MTLViewport *viewports, NSUInteger count) {
    if (!viewports || !count) return;
    uint8_t *members = (uint8_t *)(__bridge void *)encoder + encoderMembers;
    PixelRectangle *rectangles = (PixelRectangle *)(members + kViewportRectangles);
    const BOOL isMultisampled = objc_getAssociatedObject(encoder, kMultisampled) != nil;
    for (NSUInteger i = 0; i < kMostViewports; i++) rectangles[i] = pixelsInViewport(&viewports[i < count ? i : 0], isMultisampled);  // the driver repeats the first, too
    *(uint32_t *)(members + kChangedState) |= kRectanglesChanged;
}
static void (*origSetViewport)(id, SEL, MTLViewport);
static void setViewport(id self, SEL _cmd, MTLViewport viewport) {
    origSetViewport(self, _cmd, viewport);
    viewportsChanged(self, &viewport, 1);
}
static void (*origSetViewports)(id, SEL, const MTLViewport *, NSUInteger);
static void setViewports(id self, SEL _cmd, const MTLViewport *viewports, NSUInteger count) {
    origSetViewports(self, _cmd, viewports, count);
    viewportsChanged(self, viewports, count);
}
static BOOL usesKnownMembers(const void *setsViewports) {
    static const uint8_t kSetsCount[] = {0x89, 0x97, 0x88, 0x01, 0, 0}, kTakesRectangles[] = {0x4c, 0x8d, 0xb3, 0x88, 0, 0, 0}, kMarksChange[] = {0x80, 0x8b, 0x50, 0x21, 0, 0, 1};
    enum { kCodeLength = 0x7fb };
    return memmem(setsViewports, kCodeLength, kSetsCount, sizeof kSetsCount) && memmem(setsViewports, kCodeLength, kTakesRectangles, sizeof kTakesRectangles) &&
           memmem(setsViewports, kCodeLength, kMarksChange, sizeof kMarksChange);
}
static BOOL installViewportEdgesFix(const struct mach_header_64 *driver) {
    Class encoder = objc_getClass("BronzeMtlRenderCmdEncoder");
    Ivar members = encoder ? class_getInstanceVariable(encoder, "m_members") : NULL;
    const void *setsViewports = staticFunction(driver, "__ZL24amdMtlBronzeSetViewportsP32BronzeRenderCmdEncoderMembersRecPK11MTLViewportj");
    if (!members || !setsViewports || !usesKnownMembers(setsViewports) || !definesMethod(encoder, @selector(setViewport:)) || !definesMethod(encoder, @selector(setViewports:count:))) return NO;
    encoderMembers = ivar_getOffset(members);
    origSetViewport = (void (*)(id, SEL, MTLViewport))swizzle(encoder, @selector(setViewport:), (IMP)setViewport);
    origSetViewports = (void (*)(id, SEL, const MTLViewport *, NSUInteger))swizzle(encoder, @selector(setViewports:count:), (IMP)setViewports);
    return YES;
}

// ---- 20. Writes by the CPU into textures on an IOSurface ---------------------------------------------------------------
// Of a texture on an IOSurface, the CPU and the GPU have a copy each. Once the GPU has drawn into its copy, that is the valid one until someone
// locks the surface, and the driver's replaceRegion: writes the CPU's copy without a lock: the GPU keeps the old texels, even if the app has
// synchronized the texture before. Intel's GPUs have one copy only, so there the same program works. Test: a55.
static void (*origReplaceRegion)(id, SEL, MTLRegion, NSUInteger, const void *, NSUInteger);
static void (*origReplaceSliceRegion)(id, SEL, MTLRegion, NSUInteger, NSUInteger, const void *, NSUInteger, NSUInteger);

static void whileLocked(IOSurfaceRef surface, void (^write)(void)) {
    const BOOL isLocked = surface && IOSurfaceLock(surface, 0, NULL) == kIOReturnSuccess;
    write();
    if (isLocked) IOSurfaceUnlock(surface, 0, NULL);
}
static void replaceRegion(id<MTLTexture> texture, SEL selector, MTLRegion region, NSUInteger level, const void *texels, NSUInteger bytesPerRow) {
    whileLocked(texture.iosurface, ^{ origReplaceRegion(texture, selector, region, level, texels, bytesPerRow); });
}
static void replaceSliceRegion(id<MTLTexture> texture, SEL selector, MTLRegion region, NSUInteger level, NSUInteger slice, const void *texels,
                               NSUInteger bytesPerRow, NSUInteger bytesPerImage) {
    whileLocked(texture.iosurface, ^{ origReplaceSliceRegion(texture, selector, region, level, slice, texels, bytesPerRow, bytesPerImage); });
}
static BOOL installSurfaceWriteFix(void) {
    Class texture = objc_getClass("BronzeMtlTexture");
    const SEL write = @selector(replaceRegion:mipmapLevel:withBytes:bytesPerRow:), writeSlice = @selector(replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:);
    if (disabled("AMD_BRONZE_SURFACE_WRITES") || !definesMethod(texture, write) || !definesMethod(texture, writeSlice)) return NO;
    origReplaceRegion = (void *)swizzle(texture, write, (IMP)replaceRegion);
    origReplaceSliceRegion = (void *)swizzle(texture, writeSlice, (IMP)replaceSliceRegion);
    return YES;
}

// This library is a dependency of the driver, so its initializer runs after the driver is mapped and its classes are
// registered with the ObjC runtime, but before any driver code runs. No driver loaded: nothing to do.
// ---- 21. Copies of multisample color textures -------------------------------------------------------------------------
// The driver draws these copies, so the GPU writes new compression tables for the target, and like after a drawn clear (item 17) nothing flushes
// them: a render pass right after the copy looked up the samples in the old tables. A pass that clears its target flushes them by chance. Test: a56.
static void (*origCopyRegion)(id, SEL, id<MTLTexture>, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id<MTLTexture>, NSUInteger, NSUInteger, MTLOrigin);
static void (*origCopySlices)(id, SEL, id<MTLTexture>, NSUInteger, NSUInteger, id<MTLTexture>, NSUInteger, NSUInteger, NSUInteger, NSUInteger);
static ptrdiff_t blitMembers, deviceMembers;

static void flushIfMultisample(id<MTLBlitCommandEncoder> blit, id<MTLTexture> target) {
    enum { kCommands = 0x20 };
    if (target.sampleCount < 2) return;
    void *commands = *(void **)((char *)(__bridge void *)blit + blitMembers + kCommands);
    flushCompressionTables((const char *)(__bridge void *)target.device + deviceMembers, commands);
}
static void copyRegion(id blit, SEL selector, id<MTLTexture> from, NSUInteger fromSlice, NSUInteger fromLevel, MTLOrigin fromOrigin, MTLSize size,
                       id<MTLTexture> to, NSUInteger toSlice, NSUInteger toLevel, MTLOrigin toOrigin) {
    origCopyRegion(blit, selector, from, fromSlice, fromLevel, fromOrigin, size, to, toSlice, toLevel, toOrigin);
    flushIfMultisample(blit, to);
}
static void copySlices(id blit, SEL selector, id<MTLTexture> from, NSUInteger fromSlice, NSUInteger fromLevel, id<MTLTexture> to, NSUInteger toSlice,
                       NSUInteger toLevel, NSUInteger slices, NSUInteger levels) {
    origCopySlices(blit, selector, from, fromSlice, fromLevel, to, toSlice, toLevel, slices, levels);
    flushIfMultisample(blit, to);
}
static BOOL installSampleCopyFix(void) {  // after item 17, whose flush it uses
    Class blit = objc_getClass("BronzeMtlBlitCmdEncoder"), device = objc_getClass("BronzeMtlDevice");
    Ivar ofBlit = blit ? class_getInstanceVariable(blit, "m_members") : NULL, ofDevice = device ? class_getInstanceVariable(device, "m_members") : NULL;
    const SEL region = @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:);
    const SEL slices = @selector(copyFromTexture:sourceSlice:sourceLevel:toTexture:destinationSlice:destinationLevel:sliceCount:levelCount:);
    if (disabled("AMD_BRONZE_SAMPLE_COPIES") || !ofBlit || !ofDevice || !beginCommands || !endCommands || !definesMethod(blit, region) || !definesMethod(blit, slices)) return NO;
    blitMembers = ivar_getOffset(ofBlit), deviceMembers = ivar_getOffset(ofDevice);
    origCopyRegion = (void *)swizzle(blit, region, (IMP)copyRegion);
    origCopySlices = (void *)swizzle(blit, slices, (IMP)copySlices);
    return YES;
}

// ---- 23. Copies of whole slices between textures that share memory -----------------------------------------------------
// The driver looks whether the two textures overlap, and takes each one's address with the size of all the memory behind it: of the whole buffer or
// surface. So two textures on one buffer seem to overlap, and one that starts late in its buffer seems to reach into the memory after it. The driver
// then moves all of that memory instead of copying, past the end of the target. And between two slices of one texture, whose addresses are
// the same, it copies nothing. Copies with a region don't look. Test: a59.
static void (*origCopyWholeSlices)(id, SEL, id<MTLTexture>, NSUInteger, NSUInteger, id<MTLTexture>, NSUInteger, NSUInteger, NSUInteger, NSUInteger);
static BOOL isOnOtherMemory(id<MTLTexture> owner) { return owner.buffer || owner.iosurface; }
static BOOL seemToOverlap(id<MTLTexture> from, id<MTLTexture> to) {
    id<MTLTexture> ownerOfSource = ownerOf(from), ownerOfTarget = ownerOf(to);
    return ownerOfSource == ownerOfTarget || isOnOtherMemory(ownerOfSource) || isOnOtherMemory(ownerOfTarget);
}
static MTLSize sizeOfLevel(id<MTLTexture> texture, NSUInteger level) {
    return MTLSizeMake(MAX(texture.width >> level, 1), MAX(texture.height >> level, 1), MAX(texture.depth >> level, 1));
}
static void copyWholeSlices(id<MTLBlitCommandEncoder> blit, SEL selector, id<MTLTexture> from, NSUInteger fromSlice, NSUInteger fromLevel,
                            id<MTLTexture> to, NSUInteger toSlice, NSUInteger toLevel, NSUInteger slices, NSUInteger levels) {
    if (!seemToOverlap(from, to)) return origCopyWholeSlices(blit, selector, from, fromSlice, fromLevel, to, toSlice, toLevel, slices, levels);
    const MTLOrigin corner = {0, 0, 0};
    for (NSUInteger level = 0; level < levels; level++) for (NSUInteger slice = 0; slice < slices; slice++)
        [blit copyFromTexture:from sourceSlice:fromSlice + slice sourceLevel:fromLevel + level sourceOrigin:corner sourceSize:sizeOfLevel(from, fromLevel + level)
                    toTexture:to destinationSlice:toSlice + slice destinationLevel:toLevel + level destinationOrigin:corner];
}
static BOOL installSharedMemoryCopyFix(void) {
    Class blit = objc_getClass("BronzeMtlBlitCmdEncoder");
    const SEL slices = @selector(copyFromTexture:sourceSlice:sourceLevel:toTexture:destinationSlice:destinationLevel:sliceCount:levelCount:);
    if (disabled("AMD_BRONZE_SLICE_COPIES") || !definesMethod(blit, slices)) return NO;
    origCopyWholeSlices = (void *)swizzle(blit, slices, (IMP)copyWholeSlices);
    return YES;
}

// ---- 24. Passes that load a multisample texture after its resolve ------------------------------------------------------
// The GPU resolves a multisample texture with the texture's compression tables in its cache, as if no sample were marked as cleared, and the
// driver then flushes only the colors. Where a later pass drew over a part of a tile, it took the tile's other samples for cleared ones: what the
// first pass had drawn there was gone. The tables are flushed after each resolve. On macOS 15 and 26, whose multisample textures the driver
// only compresses since ../tools/fix_bronze_texture_descriptor.py, OCLP 3.0.0 alone doesn't show this. Test: a61.
typedef int (*ResolveFn)(void *blitter, void *commands, void *resolve);
static ResolveFn origResolve;
static int resolveAndFlush(void *blitter, void *commands, void *resolve) {
    const int result = origResolve(blitter, commands, resolve);
    flushCompressionTables((const char *)blitter - kBlitter, commands);
    return result;
}
static BOOL installResolveFix(const char *driverPath) {  // after item 17, whose flush it uses
    void *driver = dlopen(driverPath, RTLD_NOLOAD | RTLD_LAZY);
    if (disabled("AMD_BRONZE_RESOLVES") || !driver || !beginCommands || !endCommands) return NO;
    origResolve = (ResolveFn)redirect(driver, "_Z21amdMtlBronzeDoResolveP21BronzeUBMInterfaceRecP19BronzeCmdBufInfoRecP18_UBM_AARESOLVEINFO", (void *)resolveAndFlush);
    return origResolve != NULL;
}

// ---- 25. Copies from the layers of multisample arrays -------------------------------------------------------------------
// The driver draws copies, and its library for that finds a layer of the source's FMASK by the texture's height, rounded up to whole tiles. That's
// what the driver makes the FMASK from, except on Cape Verde. There it takes the color's rows, which can be more: 128 instead of 64 for up to 64x64
// texels with 8 samples of one byte. Copies from the layers above the first then took wrong samples. The library gets the color's rows for the
// height if the FMASK has that many. Test: a56.
typedef struct {
    uint8_t before[0x60];
    uint32_t height, pitch, rows;
    uint8_t between[0xe8];
    uint32_t lastTileOfFmaskLayer;
    uint8_t after[0x170];
} CopiedSurface;
_Static_assert(offsetof(CopiedSurface, lastTileOfFmaskLayer) == 0x154 && sizeof(CopiedSurface) == 0x2c8, "the library's _UBM_SURFINFO");
typedef int (*DescribeFmaskFn)(void *manager, const CopiedSurface *source, void *fmask);
typedef uint32_t (*KeyOfFmaskFn)(void *manager, const CopiedSurface *source);  // which sizes it has worked out already
static DescribeFmaskFn origDescribeFmask;
static KeyOfFmaskFn origKeyOfFmask;

static BOOL fmaskHasRowsOfColor(const CopiedSurface *source) {
    enum { kTexelsPerTile = 64 };
    const uint16_t lastTileWithRows = source->pitch * source->rows / kTexelsPerTile - 1;  // the driver keeps 16 bits of it
    return lastTileWithRows == (uint16_t)source->lastTileOfFmaskLayer;
}
static CopiedSurface withHeightOfFmask(const CopiedSurface *source) {
    CopiedSurface surface = *source;
    if (fmaskHasRowsOfColor(source)) surface.height = source->rows;
    return surface;
}
static int describeFmask(void *manager, const CopiedSurface *source, void *fmask) {
    const CopiedSurface surface = withHeightOfFmask(source);
    return origDescribeFmask(manager, &surface, fmask);
}
static uint32_t keyOfFmask(void *manager, const CopiedSurface *source) {
    const CopiedSurface surface = withHeightOfFmask(source);
    return origKeyOfFmask(manager, &surface);
}

static void **virtualFunction(void *driver, const char *class, const void *function) {
    enum { kMostEntries = 32 };
    void **table = dlsym(driver, class);
    for (int i = 0; table && function && i < kMostEntries; i++) if (table[i] == function) return table + i;
    return NULL;
}
static BOOL installCopiedLayersFix(const char *driverPath) {
    static const char kManager[] = "_ZTV15SiBltAuxSurfMgr";
    void *driver = dlopen(driverPath, RTLD_NOLOAD | RTLD_LAZY);
    if (disabled("AMD_BRONZE_COPIED_LAYERS") || !driver) return NO;
    origDescribeFmask = (DescribeFmaskFn)dlsym(driver, "_ZN15SiBltAuxSurfMgr21HwlInitFmaskAsTexSurfEPK13_UBM_SURFINFOP13CachedAuxSurf");
    origKeyOfFmask = (KeyOfFmaskFn)dlsym(driver, "_ZN15SiBltAuxSurfMgr22HwlGenerateFmaskTexKeyEPK13_UBM_SURFINFO");
    void **describe = virtualFunction(driver, kManager, (void *)origDescribeFmask), **key = virtualFunction(driver, kManager, (void *)origKeyOfFmask);
    if (!describe || !key) return NO;
    *describe = (void *)describeFmask, *key = (void *)keyOfFmask;
    return YES;
}

__attribute__((constructor)) static void init(void) {
    if (disabled("AMD_BRONZE_COMPAT")) return;
    static const char kSuffix[] = "/AMDMTLBronzeDriver";
    for (uint32_t i = 0, n = _dyld_image_count(); i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        size_t length = name ? strlen(name) : 0;
        if (length < sizeof kSuffix - 1 || strcmp(name + length - (sizeof kSuffix - 1), kSuffix)) continue;
        installViewFix((const struct mach_header_64 *)_dyld_get_image_header(i));
        installMipFix();
        installLayoutHooks(name);  // before the render pass hooks, which route for item 10
        installRenderPassHooks();
        installDepthStateCopies();  // item 12, for the encoders installRenderPassHooks marks
        installCopyFix();
        installStencil8Fix();
        installWebKitFixes();
        memorylessFix = !disabled("AMD_BRONZE_MEMORYLESS");
        installNewTextureHooks();
        if (!disabled("AMD_EXACT_TRILINEAR")) installTrilinearFix(name);
        BOOL coherence = installCoherenceFix();
        BOOL logicOperation = installLogicOperationFix();
        BOOL fmask = !disabled("AMD_BRONZE_FMASK") && installFmaskFix(name);  // after the view fix, whose init it wraps
        BOOL clears = !disabled("AMD_BRONZE_CLEARS") && installClearFix(name);
        BOOL fmaskLayers = !disabled("AMD_BRONZE_FMASK_LAYERS") && installFmaskLayersFix((const struct mach_header_64 *)_dyld_get_image_header(i));
        BOOL viewportEdges = !disabled("AMD_BRONZE_VIEWPORT_EDGES") && installViewportEdgesFix((const struct mach_header_64 *)_dyld_get_image_header(i));
        BOOL surfaceWrites = installSurfaceWriteFix(), sampleCopies = installSampleCopyFix(), sliceCopies = installSharedMemoryCopyFix(), resolves = installResolveFix(name), copiedLayers = installCopiedLayersFix(name);
        if (verbose()) fprintf(stderr, "[bronzecompat] logic operations %s, missing FMASK %s, multisample clears %s, FMASK layers %s, viewport edges %s, surface writes %s, sample copies %s, heap samples %s, slice copies %s, resolves %s, copied layers %s\n",
                               logicOperation ? "on" : "off", fmask ? "on" : "off", clears ? "on" : "off", fmaskLayers ? "on" : "off", viewportEdges ? "on" : "off", surfaceWrites ? "on" : "off", sampleCopies ? "on" : "off", heapSamplesFix && origRenderEncoder ? "on" : "off", sliceCopies ? "on" : "off", resolves ? "on" : "off", copiedLayers ? "on" : "off");
        if (verbose()) fprintf(stderr, "[bronzecompat] view fix %s, sRGB mipmaps %s, trilinear %s, sRGB resolve %s, copy pitch %s, memoryless %s, "
                               "device coherence %s, depth mips %s, default viewports %s\n",
                               origViewInit ? "on" : "off", origGenerateMipmaps ? "on" : "off", origSamplerInit ? "on" : "off",
                               srgbResolveFix ? "on" : "off", origCopyToBuffer ? "on" : "off",
                               origNewTexture && memorylessFix ? "on" : "off", coherence ? "on" : "off",
                               origNewTexture && origAddrComputeSurfaceInfo ? "on" : "off", viewportFix && origRenderEncoder ? "on" : "off");
        return;
    }
}
