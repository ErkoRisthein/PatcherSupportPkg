// a60-textures-set-to-nothing: a texture set to nil must read 0 and be a null texture. The Bronze driver binds it as number -1, and the GPU
// counts in 32 bits from the start of the driver's table of textures, so shaders read its description from the last 32 bytes of the 4 GB
// behind that. In an app with that much memory, its own data can lie there. Fix: fix_bronze_driver.py binds number 0, an entry that the driver
// keeps empty. Checks: compute, vertex and fragment functions, setTexture, setTextures and argument buffers, with nothing in that place and
// with the description of a real texture there. Argument: GPU name (default: AMD). Runs only on AMD GCN 1-3.
#import "repro.h"
#import <objc/runtime.h>

static NSString *const kSource = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct Listed { texture2d<float> t [[id(0)]]; };\n"
"static float4 look(texture2d<float> t) { return t.read(uint2(0)) + (is_null_texture(t) ? 0 : 100); }\n"
"kernel void directly(texture2d<float> t [[texture(3)]], device float4 *out [[buffer(0)]]) { out[0] = look(t); }\n"
"kernel void listed(constant Listed &list [[buffer(1)]], device float4 *out [[buffer(0)]]) { out[0] = look(list.t); }\n"
"struct V { float4 at [[position]]; float4 seen [[flat]]; };\n"
"vertex V corner(uint i [[vertex_id]], texture2d<float> t [[texture(3)]]) { return {float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1), look(t)}; }\n"
"vertex V plainCorner(uint i [[vertex_id]]) { return {float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1), float4(0)}; }\n"
"fragment float4 passedOn(V in [[stage_in]]) { return in.seen; }\n"
"fragment float4 seenHere(V in [[stage_in]], texture2d<float> t [[texture(3)]]) { return look(t); }\n";

enum { kWays = 7 };
static const char *const kWayNames[kWays] = {"compute, setTexture", "compute, setTextures", "argument buffer, setTexture", "argument buffer, setTextures",
                                             "vertex, setVertexTexture", "fragment, setFragmentTexture", "fragment, setFragmentTextures"};

static id<MTLTexture> newColored(id<MTLDevice> device) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    uint32_t pixels[16]; for (int i = 0; i < 16; i++) pixels[i] = 0xff8040ff;
    [texture replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:pixels bytesPerRow:16];
    return texture;
}

static const char *resourceOf(id object) { return (const char *)(__bridge void *)object + ivar_getOffset(class_getInstanceVariable(objc_getClass("MTLIOAccelResource"), "_res")); }
static uint64_t addressOf(id object) { return *(const uint64_t *)(resourceOf(object) + 0x48); }

static id tableOf(id<MTLDevice> device) {
    return (__bridge id)*(void **)((char *)(__bridge void *)device + ivar_getOffset(class_getInstanceVariable(object_getClass(device), "m_members")) + 0x2660);
}

// The driver's own description of a texture, from its table
static const void *descriptionOf(id<MTLDevice> device, id<MTLTexture> texture) {
    uint64_t number = *(const uint64_t *)((const char *)(__bridge void *)texture + ivar_getOffset(class_getInstanceVariable(object_getClass(texture), "m_members")) + 0x50);
    return *(const char **)(resourceOf(tableOf(device)) + 0x88) + 32 * number;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *test = "a60-textures-set-to-nothing";
    id<MTLDevice> device = reproDevice(argc, argv, "AMD");
    if (!device) return SKIP(test, "no such GPU");
    if (strcmp(object_getClassName(device), "BronzeMtlDevice")) return SKIP(test, "only for the Bronze driver (AMD GCN 1-3)");
    const char *name = device.name.UTF8String;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:kSource options:nil error:&error];
    if (!library) return FAIL(test, "%s: %s", name, error.localizedDescription.UTF8String);
    id<MTLFunction> listed = [library newFunctionWithName:@"listed"];
    id<MTLComputePipelineState> direct = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"directly"] error:&error],
                                fromList = [device newComputePipelineStateWithFunction:listed error:&error];
    id<MTLRenderPipelineState> draws[2];
    for (int i = 0; i < 2; i++) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:i ? @"plainCorner" : @"corner"], d.fragmentFunction = [library newFunctionWithName:i ? @"seenHere" : @"passedOn"];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
        draws[i] = [device newRenderPipelineStateWithDescriptor:d error:&error];
    }
    if (!direct || !fromList || !draws[0] || !draws[1]) return FAIL(test, "%s: %s", name, error.localizedDescription.UTF8String);

    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLTexture> real = newColored(device), none[4] = {nil, nil, nil, nil};
    id<MTLBuffer> out = [device newBufferWithLength:kWays * 256 options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:1 height:1 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget, td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> target = [device newTextureWithDescriptor:td];
    NSMutableArray *kept = [NSMutableArray array];
    id<MTLBuffer> neighbor = nil;
    int wrong = 0, checks = 0; char first[200] = "";
    for (int occupied = getenv("ONLY_OCCUPIED") != NULL; occupied < 2; occupied++) {
        if (occupied) { // buffers up to that place, which take no memory as long as nothing uses them, and a real texture's description in it
            uint64_t place = addressOf(tableOf(device)) + 0xffffffe0;
            for (NSUInteger size = 256 << 20; size >= 65536 && !neighbor; size /= 2) {
                while (!neighbor) {
                    id<MTLBuffer> buffer = [device newBufferWithLength:size options:size > 65536 ? MTLResourceStorageModePrivate : MTLResourceStorageModeShared];
                    if (!buffer || addressOf(buffer) > place || (size > 65536 && addressOf(buffer) + size > place)) break;
                    [kept addObject:buffer];
                    if (addressOf(buffer) + size > place) neighbor = buffer;
                }
            }
            if (!neighbor) { printf("no buffer got to that place\n"); break; }
            for (int at = 0; at < 65536; at += 32) memcpy((char *)neighbor.contents + at, descriptionOf(device, real), 32);
        }
        memset(out.contents, 0xff, out.length);
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        for (int way = 0; way < kWays; way++) {
            if (way < 4) {
                id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
                [e setComputePipelineState:way < 2 ? direct : fromList];
                [e setBuffer:out offset:way * 256 atIndex:0];
                if (way == 0) { [e setTexture:real atIndex:3]; [e setTexture:nil atIndex:3]; }
                else if (way == 1) { [e setTexture:real atIndex:3]; [e setTextures:none withRange:NSMakeRange(0, 4)]; }
                else {
                    id<MTLArgumentEncoder> list = [listed newArgumentEncoderWithBufferIndex:1];
                    id<MTLBuffer> memory = [device newBufferWithLength:list.encodedLength options:MTLResourceStorageModeShared];
                    [list setArgumentBuffer:memory offset:0];
                    [list setTexture:real atIndex:0];
                    if (way == 2) [list setTexture:nil atIndex:0]; else [list setTextures:none withRange:NSMakeRange(0, 1)];
                    [e setBuffer:memory offset:0 atIndex:1];
                }
                [e useResource:real usage:MTLResourceUsageRead];
                if (neighbor) [e useResource:neighbor usage:MTLResourceUsageRead];
                [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                [e endEncoding];
                continue;
            }
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = target, pass.colorAttachments[0].loadAction = MTLLoadActionClear, pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
            [e setRenderPipelineState:draws[way > 4]];
            [e useResource:real usage:MTLResourceUsageRead];
            if (neighbor) [e useResource:neighbor usage:MTLResourceUsageRead];
            if (way == 4) { [e setVertexTexture:real atIndex:3]; [e setVertexTexture:nil atIndex:3]; }
            else { [e setFragmentTexture:real atIndex:3]; if (way == 5) [e setFragmentTexture:nil atIndex:3]; else [e setFragmentTextures:none withRange:NSMakeRange(0, 4)]; }
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [e endEncoding];
            id<MTLBlitCommandEncoder> copy = [commands blitCommandEncoder];
            [copy copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:out destinationOffset:way * 256 destinationBytesPerRow:256 destinationBytesPerImage:256];
            [copy endEncoding];
        }
        if (!reproRun(commands)) return FAIL(test, "%s: GPU error: %s", name, commands.error.localizedDescription.UTF8String);
        for (int way = 0; way < kWays; way++) {
            const float *seen = (const float *)((const char *)out.contents + way * 256);
            BOOL right = seen[0] == 0 && seen[1] == 0 && seen[2] == 0 && seen[3] == 0;
            checks++;
            if (getenv("SHOW")) printf("%s%s: %g %g %g %g\n", kWayNames[way], occupied ? ", place occupied" : "", seen[0], seen[1], seen[2], seen[3]);
            if (!right && !wrong++) snprintf(first, sizeof first, "%s%s: read %g %g %g %g", kWayNames[way], occupied ? ", place occupied" : "", seen[0], seen[1], seen[2], seen[3]);
        }
    }
    if (wrong) return FAIL(test, "%s: %d of %d reads of no texture wrong, first %s", name, wrong, checks, first);
    return PASS(test, "%s: %d reads of no texture give 0", name, checks);
}}
