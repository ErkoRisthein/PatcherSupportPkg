// Tells shaders which read_write textures the GPU's data port can read, on the Haswell and Ivy Bridge drivers.
//
// The port knows few formats: of others Haswell reads 0 0 0 1, and Ivy Bridge hangs. The compiler adapter makes a shader read those through
// the sampler, which doesn't see what the same dispatch or draw wrote before. A shader that also writes to the texture asks which way to
// take: if the port knows the format, a marker is bound kMarkerDistance further on, a texture of a size of its own
// (IntelAdapter/intelatomics.cpp, readsOfWritableTextures; n91). LEGACY_METAL_INTEL_READ_WRITE_FORMATS=0 turns it off.
#import "IntelDrivers.h"
#import "LegacyMetalCompat.h"

enum { kMarkerDistance = 64, kMarkerWidth = 13, kMarkerHeight = 7 };  // as in intelatomics.cpp
enum { kVertex, kFragment, kKernel, kStages };

// Not retained for the length of a call, which would take longer than the rest of it
typedef __unsafe_unretained id Encoder;
typedef __unsafe_unretained id<MTLTexture> Texture;
typedef void (*SetTexture)(id, SEL, id<MTLTexture>, NSUInteger);
typedef void (*SetTextures)(id, SEL, const id<MTLTexture> *, NSRange);
static SetTexture originalSetTexture[kStages];
static SetTextures originalSetTextures[kStages];
static SEL setTextureSelectors[kStages];

typedef struct {  // of one stage of an encoder, a bit for each index from kMarkerDistance on
    uint64_t markers, ofApp;
} UpperTextures;
static const void *const kUpperTexturesKey = &kUpperTexturesKey;
static _Atomic BOOL anyUpperTextures;  // in the process

static UpperTextures *upperTextures(Encoder encoder, int stage) {
    NSMutableData *ofStages = objc_getAssociatedObject(encoder, kUpperTexturesKey);
    if (!ofStages) {
        ofStages = [NSMutableData dataWithLength:kStages * sizeof(UpperTextures)];
        objc_setAssociatedObject(encoder, kUpperTexturesKey, ofStages, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        anyUpperTextures = YES;
    }
    return (UpperTextures *)ofStages.mutableBytes + stage;
}

static BOOL portReads(Texture texture) {
    if (!(texture.usage & MTLTextureUsageShaderWrite)) return NO;
    switch (texture.pixelFormat) {
    case MTLPixelFormatR32Float: case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint:
        return YES;
    case MTLPixelFormatR8Uint: case MTLPixelFormatR16Uint: case MTLPixelFormatRG8Uint: case MTLPixelFormatRG16Uint:
    case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA16Uint:
        return isHaswellDriver();
    default:
        return NO;
    }
}

static id<MTLTexture> marker(id<MTLDevice> device) {
    return madeOnce(@"marker of read_write textures", ^id {
        MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:kMarkerWidth height:kMarkerHeight mipmapped:NO];
        descriptor.storageMode = MTLStorageModePrivate;
        return [device newTextureWithDescriptor:descriptor];
    });
}

static void noteTexture(Encoder encoder, int stage, Texture texture, NSUInteger index) {
    if (index >= kMarkerDistance) {
        if (!texture && !anyUpperTextures) return;
        UpperTextures *upper = upperTextures(encoder, stage);
        const uint64_t bit = 1ull << (index - kMarkerDistance);
        upper->markers &= ~bit;
        upper->ofApp = texture ? upper->ofApp | bit : upper->ofApp & ~bit;
        return;
    }
    const BOOL isPortRead = texture && portReads(texture);
    if (!isPortRead && !anyUpperTextures) return;
    UpperTextures *upper = upperTextures(encoder, stage);
    const uint64_t bit = 1ull << index;
    if (upper->ofApp & bit || isPortRead == !!(upper->markers & bit)) return;
    upper->markers ^= bit;
    originalSetTexture[stage](encoder, setTextureSelectors[stage], isPortRead ? marker([encoder device]) : nil, index + kMarkerDistance);
}

static void setTexture(int stage, Encoder self, SEL _cmd, Texture texture, NSUInteger index) {
    originalSetTexture[stage](self, _cmd, texture, index);
    noteTexture(self, stage, texture, index);
}
static void setTextures(int stage, Encoder self, SEL _cmd, const id<MTLTexture> *textures, NSRange range) {
    originalSetTextures[stage](self, _cmd, textures, range);
    for (NSUInteger i = 0; i < range.length; i++) noteTexture(self, stage, textures ? textures[i] : nil, range.location + i);
}
#define HOOKS_OF(stage) \
    static void setTexture_##stage(Encoder self, SEL _cmd, Texture texture, NSUInteger index) { setTexture(stage, self, _cmd, texture, index); } \
    static void setTextures_##stage(Encoder self, SEL _cmd, const id<MTLTexture> *textures, NSRange range) { setTextures(stage, self, _cmd, textures, range); }
HOOKS_OF(kVertex)
HOOKS_OF(kFragment)
HOOKS_OF(kKernel)

void installIntelReadWriteTextures(void) {
    static const char kRender[] = "MTLIGAccelRenderCommandEncoder", kCompute[] = "MTLIGAccelComputeCommandEncoder";
    static const struct { const char *encoder, *one, *several; IMP setOne, setSeveral; } kHooks[kStages] = {
        [kVertex] = {kRender, "setVertexTexture:atIndex:", "setVertexTextures:withRange:", (IMP)setTexture_kVertex, (IMP)setTextures_kVertex},
        [kFragment] = {kRender, "setFragmentTexture:atIndex:", "setFragmentTextures:withRange:", (IMP)setTexture_kFragment, (IMP)setTextures_kFragment},
        [kKernel] = {kCompute, "setTexture:atIndex:", "setTextures:withRange:", (IMP)setTexture_kKernel, (IMP)setTextures_kKernel},
    };
    if (originalSetTexture[kKernel] || !objc_getClass(kCompute) || switchedOff("LEGACY_METAL_INTEL_READ_WRITE_FORMATS")) return;
    for (int stage = 0; stage < kStages; stage++)
        if (!definesMethod(kHooks[stage].encoder, kHooks[stage].one) || !definesMethod(kHooks[stage].encoder, kHooks[stage].several))
            return report("the Intel driver's encoders don't have the known methods for textures");
    for (int stage = 0; stage < kStages; stage++) {
        setTextureSelectors[stage] = sel_registerName(kHooks[stage].one);
        originalSetTexture[stage] = (SetTexture)replaceMethod(kHooks[stage].encoder, kHooks[stage].one, kHooks[stage].setOne);
        originalSetTextures[stage] = (SetTextures)replaceMethod(kHooks[stage].encoder, kHooks[stage].several, kHooks[stage].setSeveral);
    }
}
