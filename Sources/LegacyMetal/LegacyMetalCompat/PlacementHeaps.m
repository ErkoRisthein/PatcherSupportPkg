// MoltenVK 1.4 (Godot, RetroArch, PPSSPP and most apps with Vulkan) puts private Vulkan memory in placement heaps on every GPU but
// AMD's. GPUs of family 1 have none: Metal ended the app at its first allocation ("Placement heap type is not supported"). Here such
// a heap is a stand-in: each buffer and texture placed in it is a resource of its own, so the offsets mean nothing and resources placed
// over each other don't share their contents, which MoltenVK needs only for 2D views of 3D images and block texel views. (s98)
// LEGACY_METAL_PLACEMENT_HEAPS=0 turns it off.
#import "LegacyMetalCompat.h"

NAMED_FOR_DRIVER("LegacyPlacementHeap")
@interface LegacyPlacementHeap : NSObject
@property(readonly) id<MTLDevice> device;
@property(copy) NSString *label;
@property(readonly) NSUInteger size;
@property(readonly) MTLStorageMode storageMode;
@property(readonly) MTLCPUCacheMode cpuCacheMode;
@property(readonly) MTLHazardTrackingMode hazardTrackingMode;
@end

@implementation LegacyPlacementHeap
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLHeapDescriptor *)descriptor {
    if ((self = [super init])) {
        _device = device;
        _size = descriptor.size;
        _storageMode = descriptor.storageMode;
        _cpuCacheMode = descriptor.cpuCacheMode;
        _hazardTrackingMode = descriptor.hazardTrackingMode;
    }
    return self;
}
- (MTLHeapType)type { return MTLHeapTypePlacement; }
- (MTLResourceOptions)resourceOptions {
    return (MTLResourceOptions)_cpuCacheMode << MTLResourceCPUCacheModeShift | (MTLResourceOptions)_storageMode << MTLResourceStorageModeShift |
           (MTLResourceOptions)_hazardTrackingMode << MTLResourceHazardTrackingModeShift;
}
- (NSUInteger)usedSize { return 0; }
- (NSUInteger)currentAllocatedSize { return 0; }
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment { return _size; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { return MTLPurgeableStateNonVolatile; }

- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(NSUInteger)offset {
    return [_device newBufferWithLength:length options:options];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor offset:(NSUInteger)offset {
    return [_device newTextureWithDescriptor:descriptor];
}
// for heaps of the automatic type only, as in Metal
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options { return nil; }
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor { return nil; }
@end

static void placeHeaps(const char *device) {
    static const char kNewHeap[] = "newHeapWithDescriptor:";
    if (!definesMethod(device, kNewHeap)) return;
    id (*original)(id, SEL, id) NS_RETURNS_RETAINED = (void *)method_getImplementation(class_getInstanceMethod(objc_getClass(device), sel_registerName(kNewHeap)));
    id (^newHeap)(id, MTLHeapDescriptor *) NS_RETURNS_RETAINED = ^id(id<MTLDevice> self, MTLHeapDescriptor *descriptor) NS_RETURNS_RETAINED {
        if (descriptor.type != MTLHeapTypePlacement || [self supportsFamily:MTLGPUFamilyMac2]) return original(self, sel_registerName(kNewHeap), descriptor);
        report("placement heap of %lu bytes: its resources are made separately", (unsigned long)descriptor.size);
        return [[LegacyPlacementHeap alloc] initWithDevice:self descriptor:descriptor];
    };
    replaceMethod(device, kNewHeap, imp_implementationWithBlock(newHeap));
}

void installPlacementHeaps(void) {
    static const char *const kDevices[] = {"NVMTLDevice", "MTLIGAccelDevice"};
    static BOOL done[sizeof kDevices / sizeof *kDevices];
    if (switchedOff("LEGACY_METAL_PLACEMENT_HEAPS")) return;
    for (size_t i = 0; i < sizeof kDevices / sizeof *kDevices; i++) {
        if (done[i] || !objc_getClass(kDevices[i])) continue;
        done[i] = YES;
        placeHeaps(kDevices[i]);
    }
}
