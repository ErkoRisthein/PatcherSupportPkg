// a37-amd-descriptor-bounds: the logic operation fix read past the end of OCLP's copies of color and compute pipeline descriptors, which
// crashed Chrome, whose allocator leaves unreadable pages between blocks. Fix: BronzeCompat item 15.
// Checks: a render and a compute pipeline, in a child with macOS's guard allocator, which ends each block at an unreadable page.
#import "repro.h"

static NSString *const kShaders = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 corner(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
    "fragment float4 green() { return float4(0, 1, 0, 1); }\n"
    "kernel void one(device uint *out [[buffer(0)]]) { out[0] = 1; }\n";

static int makePipelines(id<MTLDevice> device) {
    id<MTLLibrary> library = [device newLibraryWithSource:kShaders options:nil error:nil];
    MTLRenderPipelineDescriptor *render = [MTLRenderPipelineDescriptor new];
    render.vertexFunction = [library newFunctionWithName:@"corner"];
    render.fragmentFunction = [library newFunctionWithName:@"green"];
    render.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    BOOL made = [device newRenderPipelineStateWithDescriptor:render error:nil] &&
                [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"one"] error:nil];
    return made ? 0 : 3;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "a37-amd-descriptor-bounds", *guard = "/usr/lib/libgmalloc.dylib";
        id<MTLDevice> device = reproDevice(argc, argv, "AMD");
        if (!device) return SKIP(bug, "no such GPU");
        if (reproChildMode(argc, argv)) return makePipelines(device);
        setenv("DYLD_INSERT_LIBRARIES", guard, 1);
        const int status = reproRunChild(argc, argv, "guarded");
        if (status) return FAIL(bug, "%s: making pipelines under the guard allocator: %s", device.name.UTF8String, reproChildStatus(status));
        return PASS(bug, "%s: a render and a compute pipeline touch nothing past their descriptors", device.name.UTF8String);
    }
}
