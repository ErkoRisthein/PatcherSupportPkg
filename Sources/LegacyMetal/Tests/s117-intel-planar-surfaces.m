// s117-intel-planar-surfaces: textures of a plane of an IOSurface, as video players use them, must show that plane. The Intel drivers used the
// row length of plane 0 for all planes, so every other plane with another row length came out as noise.
// Checks: surfaces with two and three planes, 8 and 16 bits, of three sizes and with extra bytes at the end of the rows of either plane, made
// for the display and not; each plane written by the CPU, then read by a kernel, by a copy and by a copy from a view; and written by a pass
// and by a kernel, then read by the CPU. Argument: GPU name.
#import "repro.h"
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurfaceObjC.h>

typedef struct { const char *name; OSType format; int planes; int channels[3], half[3], channelBytes; } Kind;
static const Kind kKinds[] = {
    {"8-bit with two planes", kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 2, {1, 2}, {0, 1}, 1},
    {"10-bit with two planes", kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 2, {1, 2}, {0, 1}, 2},
    {"8-bit with three planes", kCVPixelFormatType_420YpCbCr8Planar, 3, {1, 1, 1}, {0, 1, 1}, 1},
};
static const int kSizes[][2] = {{640, 480}, {854, 480}, {100, 60}};
static const int kExtras[][2] = {{0, 0}, {0, 64}, {64, 0}, {128, 0}, {0, 192}, {64, 64}, {0, 512}};  // bytes per row of plane 0, of the others
enum { kExtraCount = sizeof kExtras / sizeof *kExtras };

typedef enum { kReadByKernel, kCopied, kCopiedFromView, kDrawn, kWrittenByKernel, kWays } Way;
static const char *const kWayNames[] = {"read by a kernel", "copied", "copied from a view", "drawn", "written by a kernel"};

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;

typedef struct { int width, height, texelBytes; MTLPixelFormat format; } Plane;
static Plane planeOf(const Kind *k, const int *size, int plane) {
    int texelBytes = k->channels[plane] * k->channelBytes;
    MTLPixelFormat format = texelBytes == 1 ? MTLPixelFormatR8Unorm : texelBytes == 4 ? MTLPixelFormatRG16Unorm
                            : k->channels[plane] == 2 ? MTLPixelFormatRG8Unorm : MTLPixelFormatR16Unorm;
    return (Plane){size[0] >> k->half[plane], size[1] >> k->half[plane], texelBytes, format};
}
static size_t align(size_t bytes, size_t unit) { return (bytes + unit - 1) / unit * unit; }

static IOSurface *newSurface(const Kind *k, const int *size, const int *extras, BOOL forDisplay) {
    NSMutableArray *planes = [NSMutableArray array];
    size_t end = 0;
    for (int i = 0; i < k->planes; i++) {
        Plane p = planeOf(k, size, i);
        size_t row = align(p.width * p.texelBytes, 64) + extras[i > 0];
        [planes addObject:@{(id)kIOSurfacePlaneWidth: @(p.width), (id)kIOSurfacePlaneHeight: @(p.height), (id)kIOSurfacePlaneBytesPerRow: @(row),
                            (id)kIOSurfacePlaneBytesPerElement: @(p.texelBytes), (id)kIOSurfacePlaneOffset: @(end), (id)kIOSurfacePlaneSize: @(row * p.height)}];
        end = align(end + row * p.height, 4096);
    }
    NSMutableDictionary *properties = [@{(id)kIOSurfaceWidth: @(size[0]), (id)kIOSurfaceHeight: @(size[1]), (id)kIOSurfacePixelFormat: @(k->format),
                                         (id)kIOSurfaceAllocSize: @(end), (id)kIOSurfacePlaneInfo: planes} mutableCopy];
    if (forDisplay) properties[@"IOSurfaceIsDisplayable"] = @YES;
    return CFBridgingRelease(IOSurfaceCreate((__bridge CFDictionaryRef)properties));
}

static uint8_t byteAt(int x, int y, int plane, int way) { return (uint8_t)(x * 7 + y * 13 + (x >> 8) * 31 + plane * 91 + way * 57 + 5); }
static void fillPlane(IOSurface *s, Plane p, int plane, int way) {
    [s lockWithOptions:0 seed:NULL];
    uint8_t *base = [s baseAddressOfPlaneAtIndex:plane];
    for (int y = 0; y < p.height; y++)
        for (int x = 0; x < p.width * p.texelBytes; x++) base[y * [s bytesPerRowOfPlaneAtIndex:plane] + x] = byteAt(x, y, plane, way);
    [s unlockWithOptions:0 seed:NULL];
}
static int wrongBytes(const uint8_t *base, size_t row, Plane p, int plane, int way) {
    int wrong = 0;
    for (int y = 0; y < p.height; y++)
        for (int x = 0; x < p.width * p.texelBytes; x++) wrong += base[y * row + x] != byteAt(x, y, plane, way);
    return wrong;
}

static id<MTLTexture> newPlaneTexture(IOSurface *s, Plane p, int plane) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:p.format width:p.width height:p.height mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
    return [dev newTextureWithDescriptor:d iosurface:(__bridge IOSurfaceRef)s plane:plane];
}
static id<MTLBuffer> newPattern(Plane p, size_t row, int plane, int way) {
    id<MTLBuffer> bytes = [dev newBufferWithLength:row * p.height options:MTLResourceStorageModeShared];
    for (int y = 0; y < p.height; y++)
        for (int x = 0; x < p.width * p.texelBytes; x++) ((uint8_t *)bytes.contents)[y * row + x] = byteAt(x, y, plane, way);
    return bytes;
}
static void encodeKernel(id<MTLCommandBuffer> commands, NSString *name, id<MTLTexture> texture, id<MTLBuffer> bytes, Plane p, uint32_t row) {
    id<MTLComputePipelineState> pipeline = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:NULL];
    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
    const uint32_t facts[] = {row, (uint32_t)p.texelBytes, p.format == MTLPixelFormatR8Unorm || p.format == MTLPixelFormatRG8Unorm ? 1 : 2};
    [e setComputePipelineState:pipeline];
    [e setTexture:texture atIndex:0];
    [e setBuffer:bytes offset:0 atIndex:0];
    [e setBytes:facts length:sizeof facts atIndex:1];
    [e dispatchThreads:MTLSizeMake(p.width, p.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e endEncoding];
}
static void encodeCopy(id<MTLCommandBuffer> commands, id<MTLTexture> texture, id<MTLBuffer> bytes, Plane p, size_t row) {
    id<MTLBlitCommandEncoder> e = [commands blitCommandEncoder];
    [e copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(p.width, p.height, 1)
                 toBuffer:bytes destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * p.height];
    [e endEncoding];
}
static void encodeDrawing(id<MTLCommandBuffer> commands, id<MTLTexture> texture, id<MTLBuffer> bytes, Plane p, uint32_t row) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"corner"];
    d.fragmentFunction = [library newFunctionWithName:@"pattern"];
    d.colorAttachments[0].pixelFormat = texture.pixelFormat;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    const uint32_t facts[] = {row, (uint32_t)p.texelBytes, p.format == MTLPixelFormatR8Unorm || p.format == MTLPixelFormatRG8Unorm ? 1 : 2};
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:[dev newRenderPipelineStateWithDescriptor:d error:NULL]];
    [e setFragmentBuffer:bytes offset:0 atIndex:0];
    [e setFragmentBytes:facts length:sizeof facts atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

static int wrongAfter(Way way, IOSurface *s, Plane p, int plane) {  // bytes, or -1 if the GPU failed
    BOOL reads = way < kDrawn;
    size_t row = align(p.width * p.texelBytes, 256);
    fillPlane(s, p, plane, reads ? way : kWays);
    id<MTLTexture> texture = newPlaneTexture(s, p, plane);
    id<MTLBuffer> bytes = reads ? [dev newBufferWithLength:row * p.height options:MTLResourceStorageModeShared] : newPattern(p, row, plane, way);
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    if (way == kReadByKernel) encodeKernel(commands, @"readPlane", texture, bytes, p, (uint32_t)row);
    if (way == kCopied) encodeCopy(commands, texture, bytes, p, row);
    if (way == kCopiedFromView) {
        MTLPixelFormat other = p.texelBytes == 1 ? MTLPixelFormatR8Uint : p.texelBytes == 2 ? MTLPixelFormatR16Uint : MTLPixelFormatR32Uint;
        encodeCopy(commands, [texture newTextureViewWithPixelFormat:other], bytes, p, row);
    }
    if (way == kDrawn) encodeDrawing(commands, texture, bytes, p, (uint32_t)row);
    if (way == kWrittenByKernel) encodeKernel(commands, @"writePlane", texture, bytes, p, (uint32_t)row);
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.error) return -1;
    if (reads) return wrongBytes(bytes.contents, row, p, plane, way);
    [s lockWithOptions:kIOSurfaceLockReadOnly seed:NULL];
    int wrong = wrongBytes([s baseAddressOfPlaneAtIndex:plane], [s bytesPerRowOfPlaneAtIndex:plane], p, plane, way);
    [s unlockWithOptions:kIOSurfaceLockReadOnly seed:NULL];
    return wrong;
}

static NSString *const source =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
     "struct Facts { uint row, texelBytes, channelBytes; };\n"
     "static uint channel(const device uchar *b, uint at, uint bytes) { return bytes == 1 ? b[at] : b[at] | uint(b[at + 1]) << 8; }\n"
     "static float4 texel(const device uchar *b, uint2 at, constant Facts &f) {\n"
     "    uint start = at.y * f.row + at.x * f.texelBytes; float top = f.channelBytes == 1 ? 255 : 65535;\n"
     "    float r = channel(b, start, f.channelBytes) / top;\n"
     "    return float4(r, f.texelBytes > f.channelBytes ? channel(b, start + f.channelBytes, f.channelBytes) / top : 0, 0, 1);\n"
     "}\n"
     "kernel void readPlane(texture2d<float, access::read> t [[texture(0)]], device uchar *b [[buffer(0)]], constant Facts &f [[buffer(1)]],\n"
     "                      uint2 at [[thread_position_in_grid]]) {\n"
     "    float2 v = t.read(at).rg; uint start = at.y * f.row + at.x * f.texelBytes;\n"
     "    for (uint c = 0; c * f.channelBytes < f.texelBytes; c++) {\n"
     "        uint value = uint(round(v[c] * (f.channelBytes == 1 ? 255 : 65535)));\n"
     "        for (uint i = 0; i < f.channelBytes; i++) b[start + c * f.channelBytes + i] = uchar(value >> (8 * i));\n"
     "    }\n"
     "}\n"
     "kernel void writePlane(texture2d<float, access::write> t [[texture(0)]], const device uchar *b [[buffer(0)]],\n"
     "                       constant Facts &f [[buffer(1)]], uint2 at [[thread_position_in_grid]]) { t.write(texel(b, at, f), at); }\n"
     "vertex float4 corner(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
     "fragment float4 pattern(float4 at [[position]], const device uchar *b [[buffer(0)]], constant Facts &f [[buffer(1)]]) {\n"
     "    return texel(b, uint2(at.xy), f);\n"
     "}\n";

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *const bug = "s117-intel-planar-surfaces";
        dev = reproDevice(argc, argv, "Intel");
        if (!dev) return SKIP(bug, "no such GPU");
        queue = [dev newCommandQueue];
        library = [dev newLibraryWithSource:source options:nil error:NULL];
        NSString *first = nil;
        int wrong = 0, checks = 0;
        for (int kind = 0; kind < 3; kind++) for (int size = 0; size < 3; size++) for (int extra = 0; extra < kExtraCount; extra++)
            for (int forDisplay = 0; forDisplay < 2; forDisplay++) @autoreleasepool {
                const Kind *k = &kKinds[kind];
                IOSurface *s = newSurface(k, kSizes[size], kExtras[extra], forDisplay);
                if (!s) return FAIL(bug, "%s: no surface", dev.name.UTF8String);
                for (int plane = 0; plane < k->planes; plane++) for (Way way = 0; way < kWays; way++) {
                    Plane p = planeOf(k, kSizes[size], plane);
                    int bytes = wrongAfter(way, s, p, plane);
                    checks++;
                    if (!bytes) continue;
                    wrong++;
                    NSString *what = [NSString stringWithFormat:@"%s, %dx%d, rows of %ld and %ld bytes%s, plane %d %s: %d of %d bytes wrong", k->name,
                                      kSizes[size][0], kSizes[size][1], (long)[s bytesPerRowOfPlaneAtIndex:0], (long)[s bytesPerRowOfPlaneAtIndex:1],
                                      forDisplay ? ", for the display" : "", plane, kWayNames[way], bytes, p.width * p.texelBytes * p.height];
                    if (getenv("SHOW")) printf("%s\n", what.UTF8String);
                    if (!first) first = what;
                }
            }
        if (wrong) return FAIL(bug, "%s: %d of %d planes wrong, first %s", dev.name.UTF8String, wrong, checks, first.UTF8String);
        return PASS(bug, "%s: all %d planes right", dev.name.UTF8String, checks);
    }
}
