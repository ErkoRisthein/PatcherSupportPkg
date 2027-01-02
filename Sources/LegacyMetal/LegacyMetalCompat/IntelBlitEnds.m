// Work that has to wait for the end of a blit encoder of the Haswell and Ivy Bridge drivers, since it needs encoders of its own.
#import "IntelDrivers.h"
#include <objc/message.h>

static const char kEncoder[] = "MTLIGAccelBlitCommandEncoder";
typedef void (^Work)(id<MTLCommandBuffer>);
static const void *kCommandBufferKey = &kCommandBufferKey, *kWorkKey = &kWorkKey;  // the work: Works, and NSInvocations of commands that wait

// An encoder whose commands wait gets a subclass of its class whose copies, fills and other commands are only recorded.
static void recordCommand(id self, SEL _cmd, NSInvocation *command) {
    command.target = nil;  // the encoder would keep itself alive
    [command retainArguments];
    [objc_getAssociatedObject(self, kWorkKey) addObject:command];
}
static void recordCommandsOf(Class recorder, Protocol *protocol, BOOL required) {
    unsigned count = 0;
    struct objc_method_description *commands = protocol_copyMethodDescriptionList(protocol, required, YES, &count);
    for (unsigned i = 0; i < count; i++) {
        Method method = class_getInstanceMethod(recorder, commands[i].name);
        const char *types = method ? method_getTypeEncoding(method) : "";
        if (*types == 'v') class_addMethod(recorder, commands[i].name, _objc_msgForward, types);
    }
    free(commands);
}
static Class recordingClass(void) {
    static Class recorder;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        recorder = objc_allocateClassPair(objc_getClass(kEncoder), "LegacyMetalWaitingBlitCommandEncoder", 0);
        for (Protocol *protocol in @[@protocol(MTLBlitCommandEncoder), NSProtocolFromString(@"MTLBlitCommandEncoderSPI") ?: @protocol(MTLBlitCommandEncoder)]) {
            recordCommandsOf(recorder, protocol, YES);
            recordCommandsOf(recorder, protocol, NO);
        }
        class_addMethod(recorder, @selector(forwardInvocation:), (IMP)recordCommand, "v@:@");
        objc_registerClassPair(recorder);
    });
    return recorder;
}

void afterBlit(id<MTLBlitCommandEncoder> blit, BOOL wait, Work work) {
    NSMutableArray *waiting = objc_getAssociatedObject(blit, kWorkKey);
    if (!waiting) objc_setAssociatedObject(blit, kWorkKey, waiting = [NSMutableArray array], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [waiting addObject:work];
    if (wait) object_setClass(blit, recordingClass());
}
BOOL commandsWait(id<MTLBlitCommandEncoder> blit) { return [blit isKindOfClass:recordingClass()]; }

static void run(NSArray *waiting, id<MTLCommandBuffer> commandBuffer) {
    id<MTLBlitCommandEncoder> blit;  // for commands that waited, one encoder for as many as follow each other
    for (id work in waiting) {
        if ([work isKindOfClass:NSInvocation.class]) {
            if (!blit) blit = [commandBuffer blitCommandEncoder];
            [work invokeWithTarget:blit];
            continue;
        }
        [blit endEncoding];
        blit = nil;
        ((Work)work)(commandBuffer);
    }
    [blit endEncoding];
}

static void (*originalEndEncoding)(id, SEL);
static void endEncoding(id self, SEL _cmd) {
    object_setClass(self, objc_getClass(kEncoder));
    NSArray *waiting = objc_getAssociatedObject(self, kWorkKey);
    id<MTLCommandBuffer> commandBuffer = objc_getAssociatedObject(self, kCommandBufferKey);
    originalEndEncoding(self, _cmd);
    objc_setAssociatedObject(self, kCommandBufferKey, nil, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(self, kWorkKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (commandBuffer) run(waiting, commandBuffer);
}

static void hookEncoder(const char *selector) {
    Method method = class_getInstanceMethod(objc_getClass("MTLIGAccelCommandBuffer"), sel_registerName(selector));
    if (!method) return;
    SEL _cmd = method_getName(method);
    id (*original)(id, SEL, id) = (void *)method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(id self, id descriptor) {
        id encoder = original(self, _cmd, descriptor);
        if (encoder) objc_setAssociatedObject(encoder, kCommandBufferKey, self, OBJC_ASSOCIATION_ASSIGN);  // ends before its command buffer
        return encoder;
    }));
}
void installIntelBlitEnds(void) {
    hookEncoder("blitCommandEncoder");
    hookEncoder("blitCommandEncoderWithDescriptor:");
    originalEndEncoding = (void *)replaceMethod(kEncoder, "endEncoding", (IMP)endEncoding);
}
