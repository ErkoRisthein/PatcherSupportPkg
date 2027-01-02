// A render pass descriptor makes its attachments when they are asked for, 8 color ones for a loop over them, which takes longer than a driver needs for a
// small pass. Hooks that look at every pass read them where Metal keeps them, and those nobody asked for stay unmade: they have no texture. Where
// Metal's variables aren't as expected, they are asked for.
#import "Descriptors.h"
#import <objc/message.h>

static Class arrayClass;
static ptrdiff_t firstAttachment = -1;  // in the object with the color attachments: these, depth and stencil in a row

static void findAttachments(void) {
    Class array = objc_getClass("MTLRenderPassColorAttachmentDescriptorArrayInternal");
    Ivar colors = class_getInstanceVariable(array, "_color_descriptors"), depth = class_getInstanceVariable(array, "_depth_descriptor");
    Ivar stencil = class_getInstanceVariable(array, "_stencil_descriptor");
    const ptrdiff_t first = colors ? ivar_getOffset(colors) : 0;
    if (first && depth && stencil && !strncmp(ivar_getTypeEncoding(colors), "[8@", 3) && ivar_getTypeEncoding(depth)[0] == '@' && ivar_getTypeEncoding(stencil)[0] == '@' &&
        ivar_getOffset(depth) == first + kPassDepth * (ptrdiff_t)sizeof(void *) && ivar_getOffset(stencil) == first + kPassStencil * (ptrdiff_t)sizeof(void *))
        arrayClass = array, firstAttachment = first;
    report("pass attachments: %s", firstAttachment >= 0 ? "read where Metal keeps them" : "asked for");
}

void passAttachments(const void *pass, const void *attachments[kPassAttachments]) {
    typedef const void *(*Get)(const void *, SEL);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ findAttachments(); });
    const void *colors = pass ? ((Get)objc_msgSend)(pass, @selector(colorAttachments)) : NULL;
    if (colors && firstAttachment >= 0 && object_getClass((__bridge id)colors) == arrayClass) {
        memcpy(attachments, (const char *)colors + firstAttachment, kPassAttachments * sizeof *attachments);
        return;
    }
    for (NSUInteger i = 0; i < kColorAttachments; i++)
        attachments[i] = colors ? ((const void *(*)(const void *, SEL, NSUInteger))objc_msgSend)(colors, @selector(objectAtIndexedSubscript:), i) : NULL;
    attachments[kPassDepth] = pass ? ((Get)objc_msgSend)(pass, @selector(depthAttachment)) : NULL;
    attachments[kPassStencil] = pass ? ((Get)objc_msgSend)(pass, @selector(stencilAttachment)) : NULL;
}
