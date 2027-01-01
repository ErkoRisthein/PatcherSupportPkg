// What MPS and MetalFX get wrong about the Haswell and Ivy Bridge GPUs.
#import "IntelDrivers.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <objc/message.h>

static BOOL isIntelDevice(id device) { return device && !strncmp(object_getClassName(device), "MTLIGAccel", 10); }

// MPS's image statistics end with a kernel that needs 32 threads, and it dispatches as many as the pipeline's thread execution width: 16
// here. (s39)
static NSUInteger (*originalWidth)(id, SEL);
static NSUInteger threadExecutionWidth(id self, SEL _cmd) {
    NSString *label = [(id<MTLComputePipelineState>)self label];
    BOOL statistics = [label hasPrefix:@"compute_final_"] && [label hasSuffix:@"_statistics"];
    return statistics ? 32 : originalWidth(self, _cmd);
}

// MPSNDArrayMatrixMultiplication, and with it MPSGraph's, takes these GPUs for ones it has kernels for, and encodes nothing. With an
// MPSMatrixMultiplication in its _mmul, as it has on AMD GPUs, it uses that. (s57)
@interface NSObject (LegacyMetalMPSMatrixMultiplication)
- (instancetype)initWithDevice:(id)device transposeLeft:(BOOL)transposeLeft transposeRight:(BOOL)transposeRight resultRows:(NSUInteger)rows
                 resultColumns:(NSUInteger)columns interiorColumns:(NSUInteger)interior alpha:(double)alpha beta:(double)beta;
@end
static const char kMatrixClass[] = "MPSNDArrayMatrixMultiplication", kEncodeTypes[] = "v64@0:8@16@24@32@40@48@56";
static void (*inheritedEncode)(id, SEL, void *, void *, void *, void *, void *, void *);
static void encodeMatrices(id self, SEL _cmd, void *encoder, void *commandBuffer, void *sources, void *state, void *destination, void *graph) {
    id device = ((id (*)(id, SEL))objc_msgSend)(self, @selector(device));
    Ivar matrices = class_getInstanceVariable(object_getClass(self), "_mmul");
    if (object_getClass(self) == objc_getClass(kMatrixClass) && isIntelDevice(device) && !object_getIvar(self, matrices)) {
        id made = [[objc_getClass("MPSMatrixMultiplication") alloc] initWithDevice:device transposeLeft:NO transposeRight:NO resultRows:1
                                                                     resultColumns:1 interiorColumns:1 alpha:1 beta:0];
        object_setIvarWithStrongDefault(self, matrices, made);
        report("MPS matrix multiplication: classic kernel used");
    }
    inheritedEncode(self, _cmd, encoder, commandBuffer, sources, state, destination, graph);
}
static void fixMatrices(void) {
    Class matrix = objc_getClass(kMatrixClass);
    if (inheritedEncode || !matrix) return;
    SEL encode = sel_registerName("encodeToMPSCommandEncoder:commandBuffer:sourceArrays:resultState:destinationArray:kernelDAGObject:");
    Method inherited = class_getInstanceMethod(class_getSuperclass(matrix), encode);
    if (!inherited || strcmp(method_getTypeEncoding(inherited), kEncodeTypes) || !class_getInstanceVariable(matrix, "_mmul")) return;
    inheritedEncode = (void *)method_getImplementation(inherited);
    class_addMethod(matrix, encode, (IMP)encodeMatrices, kEncodeTypes);
}

// MetalFX's temporal scaler needs quad-group functions. With the compiler adapter's (n81) it works on Ivy Bridge, but draws a wrong picture on
// Haswell. There it says it isn't supported and isn't made; the spatial scaler works. (s58, i123)
static BOOL (*originalSupports)(id, SEL, id);
static BOOL supportsDevice(id self, SEL _cmd, id device) { return !isIntelDevice(device) && originalSupports(self, _cmd, device); }
static id (*originalNewScaler)(id, SEL, id) NS_RETURNS_RETAINED;
static id newScaler(id self, SEL _cmd, id device) NS_RETURNS_RETAINED;
static id newScaler(id self, SEL _cmd, id device) { return isIntelDevice(device) ? nil : originalNewScaler(self, _cmd, device); }
static id (*originalNewCompilerScaler)(id, SEL, id, id) NS_RETURNS_RETAINED;
static id newCompilerScaler(id self, SEL _cmd, id device, id compiler) NS_RETURNS_RETAINED;
static id newCompilerScaler(id self, SEL _cmd, id device, id compiler) {
    return isIntelDevice(device) ? nil : originalNewCompilerScaler(self, _cmd, device, compiler);
}
// Stores the original before the replacement is in place: these run while the app's threads may already call the methods.
static void replaceLate(Method method, IMP replacement, IMP *original) {
    if (!method) return;
    *original = method_getImplementation(method);
    method_setImplementation(method, replacement);
}
static void fixTemporalScaler(void) {
    Class scaler = objc_getClass("MTLFXTemporalScalerDescriptor");
    if (originalSupports || !scaler || !isHaswellDriver()) return;
    replaceLate(class_getInstanceMethod(scaler, sel_getUid("newTemporalScalerWithDevice:")), (IMP)newScaler, (IMP *)&originalNewScaler);
    replaceLate(class_getInstanceMethod(scaler, sel_getUid("newTemporalScalerWithDevice:compiler:")), (IMP)newCompilerScaler, (IMP *)&originalNewCompilerScaler);
    replaceLate(class_getClassMethod(scaler, @selector(supportsDevice:)), (IMP)supportsDevice, (IMP *)&originalSupports);
    report("MetalFX's temporal scaler reported as not supported");
}

static void fixFrameworks(void) {
    @synchronized(objc_getClass("MTLIGComputePipelineState")) {
        fixMatrices();
        fixTemporalScaler();
    }
}
// Frameworks loaded later: their classes are there only after this call, so an app that asks MetalFX at once is still told yes.
static void imageAdded(const struct mach_header *image, intptr_t slide) {
    Dl_info info;
    if ((inheritedEncode && (originalSupports || !isHaswellDriver())) || !dladdr(image, &info) || !info.dli_fname) return;
    const char *name = fileName(info.dli_fname);
    if (!strcmp(name, "MetalFX") || !strcmp(name, "MPSNDArray")) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{ fixFrameworks(); });
}

void installIntelFrameworks(void) {
    if (originalWidth || !objc_getClass("MTLIGComputePipelineState") || switchedOff("LEGACY_METAL_INTEL_FRAMEWORKS")) return;
    originalWidth = (void *)replaceMethod("MTLIGComputePipelineState", "threadExecutionWidth", (IMP)threadExecutionWidth);
    fixFrameworks();
    _dyld_register_func_for_add_image(imageAdded);
}
