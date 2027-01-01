// n98-kepler-buffer-texture-views: the Kepler driver makes a view of a texture on a buffer with the width in pixels as its bytes per row: reads
// through it mix up the rows, writes land elsewhere, also outside the texture, and a pass that draws into it ends in a GPU error, after which all GPU
// work of the process fails. Views of the same format, of an sRGB one and of R32Uint, at two offsets: read, sampled, written, copied, cleared and
// drawn. Fix: LegacyMetalCompat, item 104, LEGACY_METAL_KEPLER_BUFFER_VIEWS. Argument: GPU name (default: NVIDIA).
#import "repro.h"

enum { kW = 48, kH = 20, kRow = 512, kRows = kH + 4 };
static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;
static int checks, failures;

static uint32_t pixelAt(uint32_t x, uint32_t y) { return 0xff000000 | (x * 5) | (y * 11) << 8 | ((x + y) * 3 & 0xff) << 16; }
static void finish(id<MTLCommandBuffer> commands, const char *what, BOOL (^right)(void)) {
    [commands commit];
    [commands waitUntilCompleted];
    checks++;
    const BOOL good = !commands.error && right();
    if (good) return;
    failures++;
    printf("  %s: %s\n", what, commands.error ? commands.error.localizedDescription.UTF8String : "wrong");
}
static id<MTLComputePipelineState> kernelNamed(NSString *name) { return [device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:nil]; }

int main(int argc, char **argv) { @autoreleasepool {
    device = reproDevice(argc, argv, "NVIDIA");
    const char *const bug = "n98-kepler-buffer-texture-views";
    if (!device) return SKIP(bug, "no such GPU");
    if (reproIsKeplerWithoutFixes(device)) return SKIP(bug, "%s: a GPU error without our fixes", device.name.UTF8String);
    NSError *error = nil;
    library = [device newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "constexpr sampler nearest(filter::nearest);\n"
        "kernel void readFloat(texture2d<float> t [[texture(0)]], device uint *o [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { o[p.y * 48 + p.x] = pack_float_to_unorm4x8(t.read(p)); }\n"
        "kernel void sampleFloat(texture2d<float> t [[texture(0)]], device uint *o [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
        "    o[p.y * 48 + p.x] = pack_float_to_unorm4x8(t.sample(nearest, (float2(p) + 0.5) / float2(48, 20), level(0)));\n}\n"
        "kernel void readSrgb(texture2d<float> t [[texture(0)]], device uint *o [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { o[p.y * 48 + p.x] = pack_float_to_srgb_unorm4x8(t.read(p)); }\n"
        "kernel void readUint(texture2d<uint> t [[texture(0)]], device uint *o [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { o[p.y * 48 + p.x] = t.read(p).x; }\n"
        "static uint pixelAt(uint2 p) { return 0xff000000 | (p.x * 5) | (p.y * 11) << 8 | ((p.x + p.y) * 3 & 0xff) << 16; }\n"
        "kernel void writeFloat(texture2d<float, access::write> t [[texture(0)]], uint2 p [[thread_position_in_grid]]) { t.write(unpack_unorm4x8_to_float(pixelAt(p)), p); }\n"
        "kernel void writeUint(texture2d<uint, access::write> t [[texture(0)]], uint2 p [[thread_position_in_grid]]) { t.write(uint4(pixelAt(p)), p); }\n"
        "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
        "fragment float4 drawFloat(float4 p [[position]]) { return unpack_unorm4x8_to_float(pixelAt(uint2(p.xy))); }\n"
        "fragment float4 drawSrgb(float4 p [[position]]) { return unpack_unorm4x8_srgb_to_float(pixelAt(uint2(p.xy))); }\n"
        "fragment uint4 drawUint(float4 p [[position]]) { return uint4(pixelAt(uint2(p.xy))); }\n" options:nil error:&error];
    if (!library) return FAIL(bug, "%s", error.localizedDescription.UTF8String);
    static const struct { MTLPixelFormat format; const char *name, *read, *sample, *write, *draw; } kViews[] = {
        {MTLPixelFormatRGBA8Unorm, "RGBA8Unorm", "readFloat", "sampleFloat", "writeFloat", "drawFloat"},
        {MTLPixelFormatRGBA8Unorm_sRGB, "RGBA8Unorm_sRGB", "readSrgb", NULL, NULL, "drawSrgb"},
        {MTLPixelFormatR32Uint, "R32Uint", "readUint", NULL, "writeUint", "drawUint"},
    };
    enum { kRead, kSample, kCopy, kWrite, kDraw, kClear, kUses };
    static const char *const kUseNames[] = {"read", "sampled", "copied", "written", "drawn", "cleared"};
    for (int v = 0; v < 3; v++) for (int offset = 0; offset <= 256; offset += 256) for (int use = 0; use < kUses; use++) @autoreleasepool {
        const char *function = use == kRead ? kViews[v].read : use == kSample ? kViews[v].sample : use == kWrite ? kViews[v].write : use == kDraw ? kViews[v].draw : "";
        if (!function) continue;
        queue = [device newCommandQueue];  // an error stops only its own queue's work on some drivers
        const BOOL fills = use >= kWrite;
        id<MTLBuffer> memory = [device newBufferWithLength:kRow * kRows options:MTLResourceStorageModePrivate];
        id<MTLBuffer> before = [device newBufferWithLength:memory.length options:MTLResourceStorageModeShared], after = [device newBufferWithLength:memory.length options:MTLResourceStorageModeShared];
        id<MTLBuffer> seen = [device newBufferWithLength:kRow * kH options:MTLResourceStorageModeShared];
        memset(before.contents, 0xaa, before.length);
        for (uint32_t y = 0; !fills && y < kH; y++) for (uint32_t x = 0; x < kW; x++) ((uint32_t *)((uint8_t *)before.contents + offset + y * kRow))[x] = pixelAt(x, y);
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kW height:kH mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
        id<MTLTexture> view = [[memory newTextureWithDescriptor:d offset:offset bytesPerRow:kRow] newTextureViewWithPixelFormat:kViews[v].format];
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
        [blit copyFromBuffer:before sourceOffset:0 toBuffer:memory destinationOffset:0 size:memory.length];
        [blit endEncoding];
        if (use == kDraw || use == kClear) {
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = view;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor = v == 2 ? MTLClearColorMake(0xffffffff, 0, 0, 0) : MTLClearColorMake(1, 1, 1, 1);
            id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
            if (use == kDraw) {
                MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
                p.vertexFunction = [library newFunctionWithName:@"full"], p.fragmentFunction = [library newFunctionWithName:@(function)];
                p.colorAttachments[0].pixelFormat = kViews[v].format;
                [encoder setRenderPipelineState:[device newRenderPipelineStateWithDescriptor:p error:nil]];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
            [encoder endEncoding];
        } else if (use == kCopy) {
            blit = [commands blitCommandEncoder];
            [blit copyFromTexture:view sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kW, kH, 1) toBuffer:seen destinationOffset:0
                destinationBytesPerRow:kRow destinationBytesPerImage:kRow * kH];
            [blit endEncoding];
        } else {
            id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
            [encoder setComputePipelineState:kernelNamed(@(function))];
            [encoder setTexture:view atIndex:0];
            [encoder setBuffer:seen offset:0 atIndex:0];
            [encoder dispatchThreadgroups:MTLSizeMake(kW / 4, kH / 4, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
            [encoder endEncoding];
        }
        blit = [commands blitCommandEncoder];
        [blit copyFromBuffer:memory sourceOffset:0 toBuffer:after destinationOffset:0 size:memory.length];
        [blit endEncoding];
        NSString *what = [NSString stringWithFormat:@"%s view at offset %d, %s", kViews[v].name, offset, kUseNames[use]];
        finish(commands, what.UTF8String, ^BOOL {
            for (uint32_t y = 0; y < kH; y++) for (uint32_t x = 0; x < kW; x++) {
                const uint32_t want = use == kClear ? 0xffffffff : pixelAt(x, y);
                const uint32_t got = fills ? ((const uint32_t *)((const uint8_t *)after.contents + offset + y * kRow))[x]
                                   : use == kCopy ? ((const uint32_t *)((const uint8_t *)seen.contents + y * kRow))[x] : ((const uint32_t *)seen.contents)[y * kW + x];
                for (int c = 0; c < 32; c += 8) if (abs((int)(got >> c & 0xff) - (int)(want >> c & 0xff)) > (v == 1)) return NO;
            }
            for (NSUInteger i = 0; fills && i < after.length; i++) {  // nothing outside the texture may change
                const NSUInteger row = (i - offset) / kRow, column = (i - offset) % kRow;
                if ((i < (NSUInteger)offset || row >= kH || column >= kW * 4) && ((const uint8_t *)after.contents)[i] != 0xaa) return NO;
            }
            return YES;
        });
    }
    if (failures) return FAIL(bug, "%s: %d of %d uses of views of textures on a buffer are wrong", device.name.UTF8String, failures, checks);
    return PASS(bug, "%s: %d uses of views of textures on a buffer", device.name.UTF8String, checks);
}}
