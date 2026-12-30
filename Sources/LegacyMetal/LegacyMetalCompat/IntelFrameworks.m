// What MPS gets wrong about the Haswell and Ivy Bridge GPUs.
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

static void fixMatricesOnce(void) {
    @synchronized(objc_getClass("MTLIGComputePipelineState")) {
        fixMatrices();
    }
}
// MPS loaded later: its classes are there only after this call.
static void imageAdded(const struct mach_header *image, intptr_t slide) {
    Dl_info info;
    if (inheritedEncode || !dladdr(image, &info) || !info.dli_fname) return;
    const char *name = fileName(info.dli_fname);
    if (!strcmp(name, "MPSNDArray")) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{ fixMatricesOnce(); });
}

void installIntelFrameworks(void) {
    if (originalWidth || !objc_getClass("MTLIGComputePipelineState") || switchedOff("LEGACY_METAL_INTEL_FRAMEWORKS")) return;
    originalWidth = (void *)replaceMethod("MTLIGComputePipelineState", "threadExecutionWidth", (IMP)threadExecutionWidth);
    fixMatricesOnce();
    _dyld_register_func_for_add_image(imageAdded);
}
