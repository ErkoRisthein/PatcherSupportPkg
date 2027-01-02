// Copies between multisampled color textures on Haswell. A table beside the texture says where in a pixel each of its samples lies, which depends on the order
// they were drawn in. The driver's copy moves the samples but not the table, so some pixels had theirs mixed up, at random. They are drawn instead. (s128)
#import "IntelDrivers.h"

static NSString *const kSource =
    @"#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 coverTarget(uint id [[vertex_id]]) { float2 p = float2((id << 1) & 2, id & 2); return float4(p * 2 - 1, 0, 1); }\n"
    "#define COPY(type) fragment type##4 copy_##type(float4 at [[position]], uint sample [[sample_id]], constant int2 &toSource [[buffer(0)]], \\\n"
    "                                                texture2d_ms<type> source [[texture(0)]]) { return source.read(uint2(int2(at.xy) + toSource), sample); }\n"
    "COPY(float) COPY(int) COPY(uint)\n";
static BOOL holdsSignedIntegers(MTLPixelFormat format) {
    switch (format) {
    case MTLPixelFormatR8Sint: case MTLPixelFormatR16Sint: case MTLPixelFormatRG8Sint: case MTLPixelFormatR32Sint: case MTLPixelFormatRG16Sint:
    case MTLPixelFormatRGBA8Sint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA32Sint:
        return YES;
    default:
        return NO;
    }
}
static id<MTLRenderPipelineState> copier(id<MTLTexture> target) {
    const MTLPixelFormat format = target.pixelFormat;
    return madeOnce([NSString stringWithFormat:@"copies of %lu samples %lu", (unsigned long)target.sampleCount, (unsigned long)format], ^id {
        id<MTLLibrary> library = madeOnce(@"copies of samples", ^id { return [target.device newLibraryWithSource:kSource options:nil error:nil]; });
        MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.vertexFunction = [library newFunctionWithName:@"coverTarget"];
        descriptor.fragmentFunction = [library newFunctionWithName:holdsSignedIntegers(format) ? @"copy_int" : holdsIntegers(format) ? @"copy_uint" : @"copy_float"];
        descriptor.colorAttachments[0].pixelFormat = format;
        descriptor.rasterSampleCount = target.sampleCount;
        return [target.device newRenderPipelineStateWithDescriptor:descriptor error:nil];
    });
}

static BOOL isOn;
BOOL copySamplesByDrawing(id<MTLBlitCommandEncoder> blit, Place from, MTLSize size, Place to) {
    const BOOL canBeDrawn = to.texture.sampleCount > 1 && from.texture != to.texture && from.texture.pixelFormat == to.texture.pixelFormat && size.width && size.height;
    if (!isOn || !canBeDrawn || !copier(to.texture)) return NO;
    afterBlit(blit, YES, ^(id<MTLCommandBuffer> commandBuffer) {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = to.texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        const int32_t toSource[] = {(int32_t)from.origin.x - (int32_t)to.origin.x, (int32_t)from.origin.y - (int32_t)to.origin.y};
        id<MTLRenderCommandEncoder> encoder = driverEncoder(commandBuffer, pass);
        [encoder setRenderPipelineState:copier(to.texture)];
        [encoder setScissorRect:(MTLScissorRect){to.origin.x, to.origin.y, size.width, size.height}];
        [encoder setFragmentTexture:from.texture atIndex:0];
        [encoder setFragmentBytes:toSource length:sizeof toSource atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [encoder endEncoding];
    });
    report("copy between multisampled textures drawn sample by sample");
    return YES;
}
void installIntelSampleCopies(void) {
    isOn = !isIvyBridgeDriver() && !switchedOff("LEGACY_METAL_INTEL_SAMPLE_COPIES");
}
