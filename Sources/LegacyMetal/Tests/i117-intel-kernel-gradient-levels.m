// i117-intel-kernel-gradient-levels: in a compute kernel, gradient samples rounded the level to a whole one, so the blend of two mip levels was
// lost, and on cubes of integers they crashed the compiler service. Fix: IntelTextureAtomics INTEL_KERNEL_GRADIENT_FIX.
// Checks: every mip level holds its own number, so a sample gives the level it was taken at. Integers can't be blended: Intel takes the nearest
// level, NVIDIA the lower one, for level() too. Argument: GPU name.
#import "repro.h"
#include <math.h>

enum { kSide = 64, kLevels = 7, kSampleCount = 10 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Gradients { float3 x, y; };\n"
    "kernel void k(texture2d<float> flat [[texture(0)]], texture2d_array<float> layered [[texture(1)]], texture3d<float> volume [[texture(2)]],\n"
    "              texturecube<float> cube [[texture(3)]], texturecube_array<float> cubes [[texture(4)]], depth2d<float> depth [[texture(5)]],\n"
    "              depthcube<float> depthCube [[texture(6)]], texturecube<int> intCube [[texture(7)]], texturecube_array<int> intCubes [[texture(8)]],\n"
    "              sampler s [[sampler(0)]], constant Gradients &g [[buffer(1)]], device float *out [[buffer(0)]]) {\n"
    "    const float3 middle = 0.5, ahead = float3(1, 0.1, 0.1);\n"
    "    const auto flatGradient = gradient2d(g.x.xy, g.y.xy); const auto cubeGradient = gradientcube(g.x.zxy * 2, g.y.zxy * 2);\n"
    "    out[0] = flat.sample(s, middle.xy, flatGradient).x;\n"
    "    out[1] = flat.sample(s, middle.xy, flatGradient, int2(1, 2)).x;\n"
    "    out[2] = layered.sample(s, middle.xy, 1, flatGradient).x;\n"
    "    out[3] = volume.sample(s, middle, gradient3d(g.x, g.y)).x;\n"
    "    out[4] = cube.sample(s, ahead, cubeGradient).x;\n"
    "    out[5] = cubes.sample(s, ahead, 1, cubeGradient).x;\n"
    "    out[6] = depth.sample(s, middle.xy, flatGradient) * 8;\n"
    "    out[7] = depthCube.sample(s, ahead, cubeGradient) * 8;\n"
    "    out[8] = intCube.sample(s, ahead, cubeGradient).x;\n"
    "    out[9] = intCubes.sample(s, ahead, 1, cubeGradient).x;\n"
    "}\n";
static const char *const kNames[kSampleCount] = {"2D", "2D with an offset", "2D array", "3D", "cube", "cube array", "depth 2D", "depth cube", "int cube", "int cube array"};
static bool isInteger(int sample) { return sample >= 8; }

static id<MTLTexture> texturePerLevel(id<MTLDevice> device, id<MTLCommandBuffer> commands, MTLTextureType type, MTLPixelFormat format) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:kSide height:kSide mipmapped:YES];
    const bool isDepth = format == MTLPixelFormatDepth32Float, isCube = type == MTLTextureTypeCube || type == MTLTextureTypeCubeArray;
    const NSUInteger layers = type == MTLTextureType2DArray || type == MTLTextureTypeCubeArray ? 2 : 1;
    descriptor.textureType = type;
    descriptor.arrayLength = layers;
    descriptor.depth = type == MTLTextureType3D ? kSide : 1;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    descriptor.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
    for (NSUInteger level = 0; level < kLevels; level++)
        for (NSUInteger slice = 0; slice < layers * (isCube ? 6 : 1); slice++)
            for (NSUInteger plane = 0; plane < MAX(1, descriptor.depth >> level); plane++) {
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                MTLRenderPassAttachmentDescriptor *target = isDepth ? (id)pass.depthAttachment : (id)pass.colorAttachments[0];
                target.texture = texture, target.level = level, target.slice = slice, target.depthPlane = plane;
                target.loadAction = MTLLoadActionClear, target.storeAction = MTLStoreActionStore;
                if (isDepth) pass.depthAttachment.clearDepth = level / 8.0;
                else pass.colorAttachments[0].clearColor = MTLClearColorMake(level, 0, 0, 0);
                [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
            }
    return texture;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "i117-intel-kernel-gradient-levels";
        id<MTLDevice> device = reproDevice(argc, argv, "Intel");
        if (!device) return SKIP(bug, "no such GPU");
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[kSource stringByAppendingString:reproUniqueComment()] options:nil error:&error];
        id<MTLComputePipelineState> pipeline = library ? [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"k"] error:&error] : nil;
        if (!pipeline) return FAIL(bug, "%s: no pipeline: %s", device.name.UTF8String, error.localizedDescription.UTF8String);

        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLCommandBuffer> clears = [queue commandBuffer];
        const MTLPixelFormat floats = MTLPixelFormatR16Float, depths = MTLPixelFormatDepth32Float, ints = MTLPixelFormatR32Sint;
        id<MTLTexture> textures[9] = {
            texturePerLevel(device, clears, MTLTextureType2D, floats),   texturePerLevel(device, clears, MTLTextureType2DArray, floats),
            texturePerLevel(device, clears, MTLTextureType3D, floats),   texturePerLevel(device, clears, MTLTextureTypeCube, floats),
            texturePerLevel(device, clears, MTLTextureTypeCubeArray, floats), texturePerLevel(device, clears, MTLTextureType2D, depths),
            texturePerLevel(device, clears, MTLTextureTypeCube, depths), texturePerLevel(device, clears, MTLTextureTypeCube, ints),
            texturePerLevel(device, clears, MTLTextureTypeCubeArray, ints)};
        if (!reproRun(clears)) return FAIL(bug, "%s: the clears failed", device.name.UTF8String);
        MTLSamplerDescriptor *blending = [MTLSamplerDescriptor new];  // nearest texels: a level has one value only
        blending.mipFilter = MTLSamplerMipFilterLinear;
        id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:blending];

        const float kWanted[] = {0, 0.75, 1.5, 2.25, 3.4, 4.6};
        for (size_t i = 0; i < sizeof kWanted / sizeof *kWanted; i++) {
            const float texels = i ? exp2f(kWanted[i]) / kSide : 0;  // the longer gradient; the other one is half as long
            const float gradients[8] = {texels, 0, 0, 0, 0, texels / 2, 0, 0};
            id<MTLBuffer> out = [device newBufferWithLength:kSampleCount * sizeof(float) options:MTLResourceStorageModeShared];
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
            [encoder setComputePipelineState:pipeline];
            [encoder setTextures:textures withRange:NSMakeRange(0, 9)];
            [encoder setSamplerState:sampler atIndex:0];
            [encoder setBuffer:out offset:0 atIndex:0];
            [encoder setBytes:gradients length:sizeof gradients atIndex:1];
            [encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            [encoder endEncoding];
            if (!reproRun(commands)) return FAIL(bug, "%s: command buffer failed", device.name.UTF8String);
            const float *levels = out.contents;
            for (int k = 0; k < kSampleCount; k++) {
                const bool isNVIDIA = [device.name containsString:@"NVIDIA"];
                const float want = !isInteger(k) ? kWanted[i] : isNVIDIA ? floorf(kWanted[i]) : roundf(kWanted[i]), room = isInteger(k) ? 0 : 0.1f;
                const bool isRight = isInteger(k) && kWanted[i] == 1.5f ? levels[k] == 1 || levels[k] == 2 : fabsf(levels[k] - want) <= room;
                if (!isRight) return FAIL(bug, "%s: %s: sampled at level %g, want %g", device.name.UTF8String, kNames[k], levels[k], want);
            }
        }
        return PASS(bug, "%s: gradient samples in a kernel blend the right two mip levels on 10 kinds of texture", device.name.UTF8String);
    }
}
