// s103-angle-depth-texture-channels: a depth texture read in WebGL must give (d, 0, 0, 1); AMD cards gave (d, d, d, d), because ANGLE's
// texture swizzles were switched off for every GPU instead of only those without them. Fix: LegacyMetalCompat/ANGLE.m. (Khronos
// webgl-stencil-texturing.) On a Mac with two of these GPUs it then depended on which one ANGLE had started on before: it reads what to
// leave out before it asks for the GPU's family. SKIP without WebKit's ANGLE.
// Checks, after a start on every other GPU of the Mac: ANGLE uses swizzles only if the driver has them (family 2), and a depth texture
// cleared to 0.5 and drawn as a color.
#import "repro.h"
#include <dlfcn.h>

typedef void *P;
typedef int32_t I;
typedef uint32_t U;
#define FUNCTIONS(F) \
    F(P, EGL_GetPlatformDisplayEXT, U, P, const I *) F(U, EGL_Initialize, P, I *, I *) F(U, EGL_ChooseConfig, P, const I *, P *, I, I *) \
    F(P, EGL_CreatePbufferSurface, P, P, const I *) F(P, EGL_CreateContext, P, P, P, const I *) F(U, EGL_MakeCurrent, P, P, P, P) \
    F(const char *, EGL_QueryStringiANGLE, P, I, I) F(U, EGL_QueryDisplayAttribANGLE, P, I, intptr_t *) F(U, EGL_BindAPI, U) F(const char *, GL_GetString, U) F(U, GL_GetError, void) F(U, GL_CreateShader, U) \
    F(void, GL_ShaderSource, U, I, const char *const *, const I *) F(void, GL_CompileShader, U) F(U, GL_CreateProgram, void) \
    F(void, GL_AttachShader, U, U) F(void, GL_LinkProgram, U) F(void, GL_UseProgram, U) F(void, GL_GenTextures, I, U *) \
    F(void, GL_BindTexture, U, U) F(void, GL_TexStorage2D, U, I, U, I, I) F(void, GL_TexParameteri, U, U, I) F(void, GL_GenFramebuffers, I, U *) \
    F(void, GL_BindFramebuffer, U, U) F(void, GL_FramebufferTexture2D, U, U, U, U, I) F(void, GL_ClearDepthf, float) F(void, GL_Clear, U) \
    F(void, GL_Viewport, I, I, I, I) F(void, GL_DrawArrays, U, I, I) F(void, GL_ReadPixels, I, I, I, I, U, U, void *)
#define DECLARE(result, name, ...) static result (*name)(__VA_ARGS__);
#define LOAD(result, name, ...) if (!(name = dlsym(angle, #name))) return SKIP(bug, "WebKit's ANGLE has no " #name);
FUNCTIONS(DECLARE)

enum { kSize = 16, kTexture2D = 0x0DE1, kFramebuffer = 0x8D40, kDepthAttachment = 0x8D00, kDepthBit = 0x100, kDepth24 = 0x81A6, kNearest = 0x2600 };

static P startOn(id<MTLDevice> device) {
    const uint64_t gpu = device.registryID;
    const I onThisGPU[] = {0x3203, 0x3489, 0x34D6, (I)(gpu >> 32), 0x34D7, (I)gpu, 0x3038};  // ANGLE's Metal back end; the device id's halves
    P display = EGL_GetPlatformDisplayEXT(0x3202, 0, onThisGPU);
    I major, minor;
    return display && EGL_Initialize(display, &major, &minor) ? display : NULL;
}

static BOOL usesSwizzles(P display) {
    enum { kFeatureName = 0x3460, kFeatureStatus = 0x3464, kFeatureCount = 0x3465 };
    intptr_t count = 0;
    EGL_QueryDisplayAttribANGLE(display, kFeatureCount, &count);
    for (I i = 0; i < count; i++)
        if (!strcmp(EGL_QueryStringiANGLE(display, kFeatureName, i), "hasTextureSwizzle")) return !strcmp(EGL_QueryStringiANGLE(display, kFeatureStatus, i), "enabled");
    return NO;
}

static P makeContext(P display) {
    P config = NULL;
    I configs;
    const I colors[] = {0x3033, 1, 0x3040, 0x40, 0x3024, 8, 0x3023, 8, 0x3022, 8, 0x3021, 8, 0x3038}, size[] = {0x3057, kSize, 0x3056, kSize, 0x3038};
    EGL_ChooseConfig(display, colors, &config, 1, &configs);
    EGL_BindAPI(0x30A0);
    P surface = EGL_CreatePbufferSurface(display, config, size);
    const I webGL2[] = {0x3098, 3, 0x33AC, 1, 0x3038};
    P context = EGL_CreateContext(display, config, 0, webGL2);
    return context && EGL_MakeCurrent(display, surface, surface, context) ? context : NULL;
}

static void clearDepthTexture(float depth) {
    U texture, framebuffer;
    GL_GenTextures(1, &texture);
    GL_BindTexture(kTexture2D, texture);
    GL_TexStorage2D(kTexture2D, 1, kDepth24, kSize, kSize);
    GL_TexParameteri(kTexture2D, 0x2801, kNearest);
    GL_TexParameteri(kTexture2D, 0x2800, kNearest);
    GL_GenFramebuffers(1, &framebuffer);
    GL_BindFramebuffer(kFramebuffer, framebuffer);
    GL_FramebufferTexture2D(kFramebuffer, kDepthAttachment, kTexture2D, texture, 0);
    GL_ClearDepthf(depth);
    GL_Clear(kDepthBit);
    GL_BindFramebuffer(kFramebuffer, 0);
}

static void drawBoundTexture(void) {
    const char *corners = "#version 300 es\nvoid main() { gl_Position = vec4(gl_VertexID == 1 ? 3 : -1, gl_VertexID == 2 ? 3 : -1, 0, 1); }";
    const char *read = "#version 300 es\nprecision highp float; uniform highp sampler2D depth; out vec4 color; void main() { color = texture(depth, vec2(0.5)); }";
    U program = GL_CreateProgram(), vertexShader = GL_CreateShader(0x8B31), fragmentShader = GL_CreateShader(0x8B30);
    GL_ShaderSource(vertexShader, 1, &corners, 0);
    GL_ShaderSource(fragmentShader, 1, &read, 0);
    GL_CompileShader(vertexShader);
    GL_CompileShader(fragmentShader);
    GL_AttachShader(program, vertexShader);
    GL_AttachShader(program, fragmentShader);
    GL_LinkProgram(program);
    GL_UseProgram(program);
    GL_Viewport(0, 0, kSize, kSize);
    GL_DrawArrays(4, 0, 3);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "s103-angle-depth-texture-channels";
        id<MTLDevice> device = argc > 1 ? reproDevice(argc, argv, "") : MTLCreateSystemDefaultDevice();
        if (!device) return SKIP(bug, "no such GPU");
        void *angle = dlopen("/System/Library/Frameworks/WebKit.framework/Versions/A/Frameworks/WebCore.framework/Versions/A/Frameworks/"
                             "libANGLE-shared.dylib", RTLD_NOW);
        if (!angle) return SKIP(bug, "no WebKit ANGLE (libANGLE-shared.dylib)");
        FUNCTIONS(LOAD)
        for (id<MTLDevice> other in MTLCopyAllDevices()) if (other.registryID != device.registryID) startOn(other);
        P display = startOn(device);
        const BOOL driverHasSwizzles = [device supportsFamily:MTLGPUFamilyMac2];
        if (display && usesSwizzles(display) != driverHasSwizzles)
            return FAIL(bug, "%s: ANGLE %s texture swizzles, the driver %s them", device.name.UTF8String, driverHasSwizzles ? "leaves out" : "uses", driverHasSwizzles ? "has" : "lacks");
        if (!display || !makeContext(display)) return FAIL(bug, "%s: no ANGLE ES 3 context", device.name.UTF8String);
        clearDepthTexture(0.5f);
        drawBoundTexture();
        const U error = GL_GetError();
        const char *renderer = GL_GetString(0x1F01);
        uint8_t color[4];
        GL_ReadPixels(kSize / 2, kSize / 2, 1, 1, 0x1908, 0x1401, color);
        const BOOL right = !error && abs(color[0] - 128) <= 1 && color[1] == 0 && color[2] == 0 && color[3] == 255;
        return (right ? PASS : FAIL)(bug, "%s: a depth texture of 0.5 reads as %u %u %u %u, want 128 0 0 255 (GL error %#x)", renderer, color[0], color[1], color[2], color[3], error);
    }
}
