// parallel-probe.m <GPU name> [all]: what a clear and a drawn left half leave behind, by an ordinary pass (o) or a parallel one with 0 to 3 sub-encoders (p0 to p3),
// in new and used depth, depth-stencil and stencil textures with one level, 3 levels or 3 slices; read back by copies. d and s: wrong texels.
// clang -w -fobjc-arc -O1 -framework Metal -framework Foundation parallel-probe.m -o parallel-probe
#import <Metal/Metal.h>
static id<MTLDevice> dev; static id<MTLCommandQueue> q; static id<MTLRenderPipelineState> pipes[3]; static id<MTLDepthStencilState> draw;
enum { N = 32 };
static MTLRenderPassDescriptor *pass(id<MTLTexture> t, int level, int slice, float d, int s, BOOL load) {
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor]; BOOL hasDepth = t.pixelFormat != MTLPixelFormatStencil8, hasStencil = t.pixelFormat != MTLPixelFormatDepth32Float;
    if (hasDepth) { p.depthAttachment.texture = t; p.depthAttachment.level = level; p.depthAttachment.slice = slice; p.depthAttachment.loadAction = load ? MTLLoadActionLoad : MTLLoadActionClear; p.depthAttachment.clearDepth = d; p.depthAttachment.storeAction = MTLStoreActionStore; }
    if (hasStencil) { p.stencilAttachment.texture = t; p.stencilAttachment.level = level; p.stencilAttachment.slice = slice; p.stencilAttachment.loadAction = load ? MTLLoadActionLoad : MTLLoadActionClear; p.stencilAttachment.clearStencil = s; p.stencilAttachment.storeAction = MTLStoreActionStore; }
    return p;
}
static void half(id<MTLRenderCommandEncoder> e, int pipe, int size) { [e setRenderPipelineState:pipes[pipe]]; [e setDepthStencilState:draw]; [e setStencilReferenceValue:77]; [e setScissorRect:(MTLScissorRect){0, 0, size / 2, size}]; [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; }
static void encode(id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *p, BOOL parallel, int subs, int pipe, int size) {
    if (!parallel) { id e = [cb renderCommandEncoderWithDescriptor:p]; if (subs > 1) half(e, pipe, size); [e endEncoding]; return; }
    id<MTLParallelRenderCommandEncoder> e = [cb parallelRenderCommandEncoderWithDescriptor:p];
    for (int i = 0; i < subs; i++) { id r = [e renderCommandEncoder]; if (i == 1) half(r, pipe, size); [r endEncoding]; }
    [e endEncoding];
}
int main(int argc, char **argv) { @autoreleasepool {
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name containsString:@(argv[1])]) dev = d; q = [dev newCommandQueue];
    id<MTLLibrary> lib = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal; vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.25, 1); }" options:nil error:nil];
    MTLPixelFormat formats[] = {MTLPixelFormatDepth32Float, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatStencil8}; const char *names[] = {"D32F", "D32FS8", "S8"};
    for (int i = 0; i < 3; i++) { MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new]; pd.vertexFunction = [lib newFunctionWithName:@"v"]; pd.rasterizationEnabled = YES;
        if (i != 2) pd.depthAttachmentPixelFormat = formats[i]; if (i) pd.stencilAttachmentPixelFormat = formats[i]; NSError *err; pipes[i] = [dev newRenderPipelineStateWithDescriptor:pd error:&err]; if (!pipes[i]) printf("pipe %d %s\n", i, err.description.UTF8String); }
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new]; dd.depthWriteEnabled = YES; MTLStencilDescriptor *sd = [MTLStencilDescriptor new]; sd.depthStencilPassOperation = MTLStencilOperationReplace; dd.frontFaceStencil = dd.backFaceStencil = sd; draw = [dev newDepthStencilStateWithDescriptor:dd];
    int wrongAll = 0, all = 0;
    for (int f = 0; f < 3; f++) for (int shape = 0; shape < 3; shape++) for (int place = 0; place < (shape ? 2 : 1); place++) for (int used = 0; used < 2; used++) {
        char line[400] = ""; int bad = 0;
        for (int subs = 0; subs < 4; subs++) for (int par = 0; par < 2; par++) { if (!par && subs != 2) continue;
            int level = shape == 1 ? place : 0, slice = shape == 2 ? place : 0, size = N >> level;
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:formats[f] width:N height:N mipmapped:NO]; td.usage = 5; td.storageMode = MTLStorageModePrivate;
            if (shape == 1) td.mipmapLevelCount = 3; if (shape == 2) td.textureType = MTLTextureType2DArray, td.arrayLength = 3;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td]; id<MTLCommandBuffer> cb = [q commandBuffer];
            if (used) for (int l = 0; l < td.mipmapLevelCount; l++) for (int s = 0; s < td.arrayLength; s++) encode(cb, pass(t, l, s, 0.9, 9, NO), NO, 2, f, N >> l);
            encode(cb, pass(t, level, slice, 0.5, 5, NO), par, subs, f, size);
            id<MTLBuffer> db = [dev newBufferWithLength:N * 256 options:0], sb = [dev newBufferWithLength:N * 256 options:0]; memset(db.contents, 0xee, N * 256); memset(sb.contents, 0xee, N * 256);
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            if (f != 2) [b copyFromTexture:t sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(size,size,1) toBuffer:db destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256 * size options:f == 1 ? MTLBlitOptionDepthFromDepthStencil : 0];
            if (f) [b copyFromTexture:t sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(size,size,1) toBuffer:sb destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256 * size options:f == 1 ? MTLBlitOptionStencilFromDepthStencil : 0];
            [b endEncoding]; [cb commit]; [cb waitUntilCompleted];
            int dw = 0, sw = 0; for (int y = 0; y < size; y++) for (int x = 0; x < size; x++) { BOOL drawn = subs > 1 && x < size / 2; float d = ((float *)((char *)db.contents + y * 256))[x]; int s = ((uint8_t *)sb.contents)[y * 256 + x];
                dw += f != 2 && d != (drawn ? 0.25f : 0.5f); sw += f != 0 && s != (drawn ? 77 : 5); }
            all++; if (dw || sw || cb.error) { bad = 1; wrongAll++; snprintf(line + strlen(line), sizeof line - strlen(line), " %s%d:d%d,s%d", par ? "p" : "o", subs, dw, sw); }
        }
        if (bad || argc > 2) printf("%s %s place %d %s:%s\n", names[f], (const char *[]){"one level", "3 levels", "3 slices"}[shape], place, used ? "used" : "new", bad ? line : " right");
    }
    printf("%s: %d of %d wrong\n", dev.name.UTF8String, wrongAll, all);
} }
