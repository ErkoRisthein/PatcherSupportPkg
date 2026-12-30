// depthcube <GPU name>: depthcube.read() in a kernel and in a fragment function, and sample(), of cube faces that were drawn one at a time.
// Every texel holds its own depth, so a wrong face or a wrong texel shows. "alone": only that face was ever drawn; "all": all six were.
#import "../../repro.h"
#include <math.h>
enum { kSize = 16, kFaces = 6 };
static NSString *const src = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Whole { float4 position [[position]]; }; struct Depth { float depth [[depth(any)]]; };\n"
    "vertex Whole whole(uint v [[vertex_id]]) { return { float4(float2(v & 1, v >> 1) * 4 - 1, 0, 1) }; }\n"
    "static float depthOf(uint2 p, uint face, uint level) { return (1 + p.x + p.y * 16 + face * 256 + level * 1536) / 8192.0; }\n"
    "fragment Depth fill(Whole in [[stage_in]], constant uint2 &part [[buffer(0)]]) { return { depthOf(uint2(in.position.xy), part.x, part.y) }; }\n"
    "kernel void readInKernel(depthcube<float> d [[texture(0)]], constant uint2 &part [[buffer(0)]], device float *o [[buffer(1)]], uint2 p [[thread_position_in_grid]]) { o[p.y * 16 + p.x] = d.read(p, part.x, part.y); }\n"
    "fragment float4 readInFragment(Whole in [[stage_in]], depthcube<float> d [[texture(0)]], constant uint2 &part [[buffer(0)]]) { return d.read(uint2(in.position.xy), part.x, part.y); }\n"
    "fragment float4 sampleInFragment(Whole in [[stage_in]], depthcube<float> d [[texture(0)]], constant uint2 &part [[buffer(0)]]) {\n"
    "  constexpr sampler s(filter::nearest, mip_filter::nearest); float2 q = in.position.xy / float(16 >> part.y) * 2 - 1; float3 r;\n"
    "  switch (part.x) { case 0: r = float3(1, -q.y, -q.x); break; case 1: r = float3(-1, -q.y, q.x); break; case 2: r = float3(q.x, 1, q.y); break; case 3: r = float3(q.x, -1, -q.y); break; case 4: r = float3(q.x, -q.y, 1); break; default: r = float3(-q.x, -q.y, -1); }\n"
    "  return d.sample(s, r, level(part.y)); }\n";
static float depthOf(int x, int y, int face, int level) { return (1 + x + y * 16 + face * 256 + level * 1536) / 8192.0f; }

int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel"); if (!dev) return SKIP("depthcube", "no such GPU");
    NSError *error = nil; id<MTLLibrary> library = [dev newLibraryWithSource:src options:nil error:&error]; if (!library) return FAIL("depthcube", "%s", error.description.UTF8String);
    id<MTLCommandQueue> queue = [dev newCommandQueue]; int failures = 0;
    const struct { MTLPixelFormat format; const char *name; float tolerance; } formats[] = { { MTLPixelFormatDepth32Float, "D32F", 1e-6f }, { MTLPixelFormatDepth16Unorm, "D16", 1e-5f } };
    for (int f = 0; f < 2; f++) for (int levels = 1; levels <= 3; levels += 2) for (int all = 0; all < 2; all++) {
        MTLPixelFormat depthFormat = formats[f].format;
        id<MTLRenderPipelineState> (^pipeline)(NSString *, BOOL) = ^(NSString *name, BOOL depth) {
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new]; d.vertexFunction = [library newFunctionWithName:@"whole"]; d.fragmentFunction = [library newFunctionWithName:name];
            if (depth) d.depthAttachmentPixelFormat = depthFormat; else d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
            return [dev newRenderPipelineStateWithDescriptor:d error:NULL]; };
        id<MTLRenderPipelineState> fill = pipeline(@"fill", YES), readers[] = { pipeline(@"readInFragment", NO), pipeline(@"sampleInFragment", NO) };
        id<MTLComputePipelineState> kernel = [dev newComputePipelineStateWithFunction:[library newFunctionWithName:@"readInKernel"] error:NULL];
        MTLDepthStencilDescriptor *always = [MTLDepthStencilDescriptor new]; always.depthWriteEnabled = YES; id<MTLDepthStencilState> writes = [dev newDepthStencilStateWithDescriptor:always];
        for (int level = 0; level < levels; level++) for (int face = 0; face < kFaces; face++) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:formats[f].format size:kSize mipmapped:NO]; td.mipmapLevelCount = levels;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModePrivate; id<MTLTexture> cube = [dev newTextureWithDescriptor:td];
            id<MTLCommandBuffer> commands = [queue commandBuffer]; int size = kSize >> level;
            for (int drawn = 0; drawn < kFaces; drawn++) if (all || drawn == face) {
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new]; pass.depthAttachment.texture = cube; pass.depthAttachment.slice = drawn; pass.depthAttachment.level = level;
                pass.depthAttachment.loadAction = MTLLoadActionClear; pass.depthAttachment.storeAction = MTLStoreActionStore; pass.depthAttachment.clearDepth = 1;
                id<MTLRenderCommandEncoder> draw = [commands renderCommandEncoderWithDescriptor:pass]; uint32_t part[2] = { drawn, level };
                [draw setRenderPipelineState:fill]; [draw setDepthStencilState:writes]; [draw setFragmentBytes:part length:8 atIndex:0]; [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [draw endEncoding];
            }
            uint32_t part[2] = { face, level }; id<MTLBuffer> results[3]; for (int i = 0; i < 3; i++) results[i] = [dev newBufferWithLength:kSize * kSize * 4 options:MTLResourceStorageModeShared];
            id<MTLComputeCommandEncoder> compute = [commands computeCommandEncoder]; [compute setComputePipelineState:kernel]; [compute setTexture:cube atIndex:0]; [compute setBytes:part length:8 atIndex:0]; [compute setBuffer:results[0] offset:0 atIndex:1];
            [compute dispatchThreadgroups:MTLSizeMake(size, size, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)]; [compute endEncoding];
            for (int reader = 0; reader < 2; reader++) {
                MTLTextureDescriptor *target = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:kSize height:kSize mipmapped:NO]; target.usage = MTLTextureUsageRenderTarget; target.storageMode = MTLStorageModePrivate;
                id<MTLTexture> colors = [dev newTextureWithDescriptor:target]; MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new]; pass.colorAttachments[0].texture = colors; pass.colorAttachments[0].loadAction = MTLLoadActionClear; pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> draw = [commands renderCommandEncoderWithDescriptor:pass]; [draw setRenderPipelineState:readers[reader]]; [draw setViewport:(MTLViewport){ 0, 0, size, size, 0, 1 }]; [draw setFragmentTexture:cube atIndex:0]; [draw setFragmentBytes:part length:8 atIndex:0];
                [draw drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [draw endEncoding];
                id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder]; [blit copyFromTexture:colors sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(kSize, kSize, 1) toBuffer:results[1 + reader] destinationOffset:0 destinationBytesPerRow:kSize * 4 destinationBytesPerImage:0]; [blit endEncoding];
            }
            [commands commit]; [commands waitUntilCompleted]; const char *names[] = { "read in a kernel", "read in a fragment function", "sample in a fragment function" };
            for (int i = 0; i < 3; i++) { int wrong = 0; float *values = results[i].contents, first = 0; for (int y = 0; y < size; y++) for (int x = 0; x < size; x++) if (fabsf(values[y * kSize + x] - depthOf(x, y, face, level)) > formats[f].tolerance && !wrong++) first = values[y * kSize + x] * 8192 - 1;
                if (wrong) { failures++; printf("  %s, %d levels, %s faces drawn, face %d level %d, %s: %d of %d texels wrong, the first holds %.1f, not %.1f\n", formats[f].name, levels, all ? "all" : "one", face, level, names[i], wrong, size * size, first, depthOf(0, 0, face, level) * 8192 - 1); } }
        }
    }
    return failures ? FAIL("depthcube", "%s: %d reads wrong", dev.name.UTF8String, failures) : PASS("depthcube", "%s: every face and level reads back right", dev.name.UTF8String);
} }
