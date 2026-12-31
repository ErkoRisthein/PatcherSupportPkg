// n94-kepler-cube-array-end: the Kepler driver gives a cube array six times its layers as the last one shaders may use, so a write with an
// index past the end changed the memory behind the texture, and a read returned it or lost the GPU to an MMU fault. That needs no wrong index
// in the shader: a fragment function's helper threads don't fetch what only its visible pixels need, and use what is left in a register.
// Fix: tools/fix_kepler_driver.py, in the driver file. Checks: 2 cubes that are a view of layers 12 to 23 of a texture with 48, so what's
// behind them is known; reads and writes of cubes 0 to 7 in a kernel and in a fragment function. Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kSide = 8, kLayer = kSide * kSide, kLayers = 48, kFirst = 12, kCubes = 2, kItems = kLayer * 6, kTried = (kLayers - kFirst) / 6 };
static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "typedef texturecube_array<float, access::read_write> Readable; typedef texturecube_array<float, access::write> Writable;\n"
    "void readOne(Readable t, uint cube, device float *out, uint i) { out[i] = t.read(uint2(i % 8, i / 8 % 8), i / 64, cube).x; }\n"
    "void writeOne(Writable t, uint cube, uint i) { t.write(float4(1000 + i), uint2(i % 8, i / 8 % 8), i / 64, cube); }\n"
    "kernel void kr(Readable t [[texture(0)]], constant uint &cube [[buffer(0)]], device float *out [[buffer(1)]], uint i [[thread_position_in_grid]]) { readOne(t, cube, out, i); }\n"
    "kernel void kw(Writable t [[texture(0)]], constant uint &cube [[buffer(0)]], uint i [[thread_position_in_grid]]) { writeOne(t, cube, i); }\n"
    "vertex float4 whole(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n"
    "fragment void fr(Readable t [[texture(0)]], constant uint &cube [[buffer(0)]], device float *out [[buffer(1)]], float4 at [[position]]) { readOne(t, cube, out, uint(at.y) * 64 + uint(at.x)); }\n"
    "fragment void fw(Writable t [[texture(0)]], constant uint &cube [[buffer(0)]], float4 at [[position]]) { writeOne(t, cube, uint(at.y) * 64 + uint(at.x)); }\n";

static void encode(id<MTLCommandBuffer> cb, id<MTLLibrary> lib, NSString *name, id<MTLTexture> texture, uint32_t cube, id<MTLBuffer> out) {
    id<MTLFunction> function = [lib newFunctionWithName:name];
    id<MTLDevice> dev = lib.device;
    NSError *err = nil;
    if (function.functionType == MTLFunctionTypeKernel) {
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:[dev newComputePipelineStateWithFunction:function error:&err]];
        [ce setTexture:texture atIndex:0];
        [ce setBytes:&cube length:sizeof cube atIndex:0];
        [ce setBuffer:out offset:0 atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(kItems / 32, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [ce endEncoding];
        return;
    }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"whole"];
    pd.fragmentFunction = function;
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:kItems / 64 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    [re setRenderPipelineState:[dev newRenderPipelineStateWithDescriptor:pd error:&err]];
    [re setFragmentTexture:texture atIndex:0];
    [re setFragmentBytes:&cube length:sizeof cube atIndex:0];
    [re setFragmentBuffer:out offset:0 atIndex:1];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *bug = "n94-kepler-cube-array-end";
        id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
        if (!dev) return SKIP(bug, "no such GPU");
        const char *name = dev.name.UTF8String;
        if (dev.readWriteTextureSupport == MTLReadWriteTextureTierNone) return SKIP(bug, "%s has no read_write textures", name);
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:nil error:&err];
        if (!lib) return FAIL(bug, "%s: %s", name, err.localizedDescription.UTF8String);
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        int badReads = 0, badWrites = 0, behind = 0;
        for (int stage = 0; stage < 2; stage++)
            for (uint32_t cube = 0; cube < kTried; cube++) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor new];
                td.textureType = MTLTextureType2DArray;
                td.pixelFormat = MTLPixelFormatR32Float;
                td.width = td.height = kSide;
                td.arrayLength = kLayers;
                td.storageMode = MTLStorageModePrivate;
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
                id<MTLTexture> whole = [dev newTextureWithDescriptor:td];
                id<MTLTexture> cubes = [whole newTextureViewWithPixelFormat:td.pixelFormat textureType:MTLTextureTypeCubeArray levels:NSMakeRange(0, 1) slices:NSMakeRange(kFirst, kCubes * 6)];
                if (!cubes) return SKIP(bug, "%s has no cube arrays", name);
                id<MTLBuffer> before = [dev newBufferWithLength:kLayers * kLayer * 4 options:MTLResourceStorageModeShared];
                id<MTLBuffer> after = [dev newBufferWithLength:kLayers * kLayer * 4 options:MTLResourceStorageModeShared];
                id<MTLBuffer> out = [dev newBufferWithLength:kItems * 4 options:MTLResourceStorageModeShared];
                for (int i = 0; i < kLayers * kLayer; i++) ((float *)before.contents)[i] = i + 1;
                memset(out.contents, 0xa5, out.length);
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                for (NSUInteger s = 0; s < kLayers; s++)
                    [blit copyFromBuffer:before sourceOffset:s * kLayer * 4 sourceBytesPerRow:kSide * 4 sourceBytesPerImage:kLayer * 4 sourceSize:MTLSizeMake(kSide, kSide, 1)
                               toTexture:whole destinationSlice:s destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [blit endEncoding];
                encode(cb, lib, stage ? @"fr" : @"kr", cubes, cube, out);
                encode(cb, lib, stage ? @"fw" : @"kw", cubes, cube, out);
                blit = [cb blitCommandEncoder];
                for (NSUInteger s = 0; s < kLayers; s++)
                    [blit copyFromTexture:whole sourceSlice:s sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSide, kSide, 1)
                                 toBuffer:after destinationOffset:s * kLayer * 4 destinationBytesPerRow:kSide * 4 destinationBytesPerImage:kLayer * 4];
                [blit endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.error) return FAIL(bug, "%s: %s", name, cb.error.localizedDescription.UTF8String);
                const int begin = (kFirst + (int)cube * 6) * kLayer;  // the cube's texels, were there one
                for (int i = 0; i < kItems; i++) badReads += ((float *)out.contents)[i] != (cube < kCubes ? begin + i + 1 : 0);
                for (int i = 0; i < kLayers * kLayer; i++) {
                    const bool written = cube < kCubes && i >= begin && i < begin + kItems;
                    if (((float *)after.contents)[i] == (written ? 1000 + i - begin : i + 1)) continue;
                    badWrites++, behind += i >= (kFirst + kCubes * 6) * kLayer;
                }
            }
        if (badReads || badWrites) return FAIL(bug, "%s: %d of %d reads wrong; writes: %d texels wrong, %d of them behind the texture", name, badReads, 2 * kTried * kItems, badWrites, behind);
        return PASS(bug, "%s: %d reads and as many writes, %d of 6 past the end", name, 2 * kTried * kItems, kTried - kCubes);
    }
}
