// n100-kepler-alpha-writes: shader writes to A8Unorm textures did nothing on Kepler: its driver gives the format no image store code, though the
// hardware has one. Checks writes from kernels and fragment functions to 2D, array, cube and 3D textures, their levels, views as A8Unorm and textures
// on a buffer: the alpha of the written color must arrive, and nothing outside the written part may change. Fix: LegacyMetalCompat, item 106,
// LEGACY_METAL_KEPLER_ALPHA_WRITES. Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kSide = 24, kRow = 256, kX = 5, kY = 3, kWide = 11, kHigh = 13 };
static uint8_t alphaAt(uint32_t x, uint32_t y) { return (uint8_t)(x * 7 + y * 13 + 40); }

int main(int argc, char **argv) { @autoreleasepool {
    const char *const bug = "n100-kepler-alpha-writes";
    id<MTLDevice> device = reproDevice(argc, argv, "NVIDIA");
    if (!device) return SKIP(bug, "no such GPU");
    static const struct { MTLTextureType type; const char *name, *shader, *place; } kKinds[] = {
        {MTLTextureType2D, "2D", "texture2d", "p"}, {MTLTextureType2DArray, "array", "texture2d_array", "p, 2"}, {MTLTextureTypeCube, "cube", "texturecube", "p, 4"},
        {MTLTextureType3D, "3D", "texture3d", "uint3(p, 2)"}, {MTLTextureType2D, "view", "texture2d", "p"}, {MTLTextureType2D, "on a buffer", "texture2d", "p"}};
    id<MTLCommandQueue> queue = [device newCommandQueue];
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (int k = 0; k < 6; k++) for (int level = 0; level < 2; level++) for (int fragment = 0; fragment < 2; fragment++) @autoreleasepool {
        const BOOL isBuffer = k == 5;
        if (isBuffer && level) continue;
        NSString *write = [NSString stringWithFormat:@"t.write(float4(0.1, 0.9, 0.3, float((p.x * 7 + p.y * 13 + 40) & 255) / 255), %s%s)", kKinds[k].place, level ? ", 1" : ""];
        NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal; typedef %s<float, access::write> T;\n"
            "kernel void compute(T t [[texture(0)]], uint2 i [[thread_position_in_grid]]) { const uint2 p = i + uint2(%d, %d); if (i.x < %d && i.y < %d) %@; }\n"
            "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
            "fragment void draw(float4 at [[position]], T t [[texture(0)]]) { const uint2 p = uint2(at.xy); %@; }\n", kKinds[k].shader, kX, kY, kWide, kHigh, write, write];
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
        if (!library) return FAIL(bug, "%s", error.localizedDescription.UTF8String);
        MTLTextureDescriptor *d = [MTLTextureDescriptor new];
        d.textureType = kKinds[k].type, d.pixelFormat = MTLPixelFormatA8Unorm, d.width = d.height = kSide << level, d.mipmapLevelCount = level + 1;
        if (d.textureType == MTLTextureType2DArray) d.arrayLength = 4;
        if (d.textureType == MTLTextureType3D) d.depth = 4 << level;
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        id<MTLTexture> texture = isBuffer ? [[device newBufferWithLength:kRow * kSide options:MTLResourceStorageModePrivate] newTextureWithDescriptor:d offset:0 bytesPerRow:kRow]
                                          : [device newTextureWithDescriptor:d];
        id<MTLTexture> written = k == 4 ? [texture newTextureViewWithPixelFormat:MTLPixelFormatA8Unorm] : texture;
        const NSUInteger slice = d.textureType == MTLTextureType2DArray ? 2 : d.textureType == MTLTextureTypeCube ? 4 : 0;
        const MTLOrigin origin = MTLOriginMake(0, 0, d.textureType == MTLTextureType3D ? 2 : 0);
        id<MTLBuffer> old = [device newBufferWithLength:kRow * kSide options:MTLResourceStorageModeShared], found = [device newBufferWithLength:kRow * kSide options:MTLResourceStorageModeShared];
        memset(old.contents, 0x21, old.length);
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromBuffer:old sourceOffset:0 sourceBytesPerRow:kRow sourceBytesPerImage:kRow * kSide sourceSize:MTLSizeMake(kSide, kSide, 1) toTexture:texture destinationSlice:slice
            destinationLevel:level destinationOrigin:origin];
        [blit endEncoding];
        if (fragment) {
            MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
            p.vertexFunction = [library newFunctionWithName:@"full"], p.fragmentFunction = [library newFunctionWithName:@"draw"];
            p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            MTLTextureDescriptor *side = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
            side.storageMode = MTLStorageModePrivate, side.usage = MTLTextureUsageRenderTarget;
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = [device newTextureWithDescriptor:side];
            id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
            [encoder setRenderPipelineState:[device newRenderPipelineStateWithDescriptor:p error:&error]];
            [encoder setFragmentTexture:written atIndex:0];
            [encoder setScissorRect:(MTLScissorRect){kX, kY, kWide, kHigh}];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [encoder endEncoding];
        } else {
            id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
            [encoder setComputePipelineState:[device newComputePipelineStateWithFunction:[library newFunctionWithName:@"compute"] error:&error]];
            [encoder setTexture:written atIndex:0];
            [encoder dispatchThreadgroups:MTLSizeMake(2, 2, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [encoder endEncoding];
        }
        blit = [commands blitCommandEncoder];
        [blit copyFromTexture:texture sourceSlice:slice sourceLevel:level sourceOrigin:origin sourceSize:MTLSizeMake(kSide, kSide, 1) toBuffer:found destinationOffset:0
            destinationBytesPerRow:kRow destinationBytesPerImage:kRow * kSide];
        [blit endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        NSString *fault = commands.error.localizedDescription;
        for (uint32_t y = 0; y < kSide && !fault; y++) for (uint32_t x = 0; x < kSide && !fault; x++) {
            const uint8_t want = x >= kX && x < kX + kWide && y >= kY && y < kY + kHigh ? alphaAt(x, y) : 0x21, got = ((const uint8_t *)found.contents)[y * kRow + x];
            if (got != want) fault = [NSString stringWithFormat:@"%u,%u: %02x instead of %02x", x, y, got, want];
        }
        checks++;
        if (!fault) continue;
        fault = [NSString stringWithFormat:@"%s, level %d, %s: %@", kKinds[k].name, level, fragment ? "fragment function" : "kernel", fault];
        if (!failures++) first = fault;
        if (getenv("SHOW")) printf("%s\n", fault.UTF8String);
    }
    if (failures) return FAIL(bug, "%s: %d of %d writes to A8Unorm textures wrong, e.g. %s", device.name.UTF8String, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d writes to A8Unorm textures", device.name.UTF8String, checks);
}}
