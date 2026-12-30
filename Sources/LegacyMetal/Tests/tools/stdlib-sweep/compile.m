// compile.m <GPU name> <file.metal> <first line> [only]: makes a pipeline state of every shader function in a file by gen.py from that line
// on, or of the one there. "BEGIN <line>
// <function>" comes before each one, so run.sh can go on after one that ends the process; then "OK <function>" or "BAD <function> <error>".
// With values.py's or texture_values.py's <file>.in it also runs each one on its arguments there, writes the results into <file>.out and says "RAN <function>".
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static NSString *functionName(NSString *line) {  // "kernel void f12(...": f12; nil for another line
    NSArray<NSString *> *words = [[line componentsSeparatedByString:@"("][0] componentsSeparatedByString:@" "];
    return words.count == 3 && [words[1] isEqualToString:@"void"] ? words[2] : nil;
}
enum { kItems = 64, kSpan = 4 * 2048, kFirstLine = 3, kTogether = 64 };  // as in values.py; the lines before the first shader function
// ---- textures for texture_values.py: 8 texels a side, 8 layers, cubes or slices, 4 levels (one-dimensional ones: 1), texture buffers of 64 ----
static uint32_t texel(NSUInteger x, NSUInteger y, NSUInteger z, NSUInteger level, NSUInteger lane) {  // as in texture_values.py; z: slice or layer
    return (uint32_t)((x * 7 + y * 13 + z * 29 + level * 53 + lane * 71) % 251);
}
static void store(uint8_t *at, uint32_t v, MTLPixelFormat format, NSUInteger lane) {
    const float f = format == MTLPixelFormatDepth32Float ? (float)v / 256 : (float)v;
    uint16_t h = 0;
    if (v) { const int e = 31 - __builtin_clz(v); h = (uint16_t)((e + 15) << 10 | ((v << (10 - e)) & 0x3ff)); }  // v < 1024 as half
    switch (format) {
        case MTLPixelFormatRGBA16Float: memcpy(at + lane * 2, &h, 2); break;
        case MTLPixelFormatRGBA16Uint: case MTLPixelFormatRGBA16Sint: memcpy(at + lane * 2, &v, 2); break;
        case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: memcpy(at + lane * 4, &v, 4); break;
        default: memcpy(at + lane * 4, &f, 4);
    }
}
static float load(const uint8_t *at, MTLPixelFormat format, NSUInteger lane) {  // the other way
    float f; uint16_t h; int16_t i; int32_t w;
    switch (format) {
        case MTLPixelFormatRGBA16Float: memcpy(&h, at + lane * 2, 2); return h ? ldexpf((float)((h & 0x3ff) | 0x400), (h >> 10 & 31) - 25) * (h & 0x8000 ? -1 : 1) : 0;
        case MTLPixelFormatRGBA16Uint: case MTLPixelFormatRGBA16Sint: memcpy(&i, at + lane * 2, 2); return i;
        case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: memcpy(&w, at + lane * 4, 4); return (float)w;
        default: memcpy(&f, at + lane * 4, 4); return f;
    }
}
// Fills a multisampled texture by drawing: sample s of a pixel gets texel(x, y, s, 0, lane)
static id<MTLTexture> drawn(id<MTLCommandQueue> queue, MTLTextureDescriptor *td, NSString *component) {
    const bool isDepth = td.pixelFormat == MTLPixelFormatDepth32Float;
    NSString *source = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\ntypedef %@ T;\nstruct Out { %@; };\n"
        "vertex float4 v(uint i [[vertex_id]]) { return float4(float2((i << 1) & 2, i & 2) * 2 - 1, 0, 1); }\n"
        "fragment Out f(float4 at [[position]], uint s [[sample_id]]) { uint4 t = (uint(at.x) * 7 + uint(at.y) * 13 + s * 29 + uint4(0, 71, 142, 213)) %% 251; Out o; %@; return o; }\n",
        component, isDepth ? @"float d [[depth(any)]]" : @"vec<T, 4> c [[color(0)]]", isDepth ? @"o.d = float(t.x) / 256" : @"o.c = vec<T, 4>(t)"];
    NSError *error = nil;
    id<MTLLibrary> library = [queue.device newLibraryWithSource:source options:nil error:&error];
    MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
    rd.vertexFunction = [library newFunctionWithName:@"v"], rd.fragmentFunction = [library newFunctionWithName:@"f"], rd.rasterSampleCount = td.sampleCount;
    if (isDepth) rd.depthAttachmentPixelFormat = td.pixelFormat; else rd.colorAttachments[0].pixelFormat = td.pixelFormat;
    id<MTLRenderPipelineState> state = library ? [queue.device newRenderPipelineStateWithDescriptor:rd error:&error] : nil;
    if (!state) return fprintf(stderr, "no multisampled texture of %s: %s\n", component.UTF8String, error.localizedDescription.UTF8String), nil;
    id<MTLTexture> texture = [queue.device newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassAttachmentDescriptor *target = isDepth ? (MTLRenderPassAttachmentDescriptor *)rp.depthAttachment : rp.colorAttachments[0];
    target.texture = texture, target.loadAction = MTLLoadActionClear, target.storeAction = MTLStoreActionStore;
    MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
    dd.depthCompareFunction = MTLCompareFunctionAlways, dd.depthWriteEnabled = isDepth;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    [re setRenderPipelineState:state];
    [re setDepthStencilState:[queue.device newDepthStencilStateWithDescriptor:dd]];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];
    [cb commit];
    return texture;
}
// "texture2d_array<half, access::sample>"; the same one again unless the shader writes it
static bool isAtomic(NSString *call) { return [call containsString:@" atomic_"]; }
static id<MTLTexture> textureFor(id<MTLCommandQueue> queue, NSString *type, bool isWritten, bool isAtomic) {
    static NSMutableDictionary<NSString *, id<MTLTexture>> *made;
    if (!made) made = [NSMutableDictionary new];
    NSString *key = isAtomic ? [type stringByAppendingString:@" for atomics"] : type;
    if (isWritten) [made removeObjectForKey:key];
    if (made[key]) return made[key];
    NSArray<NSString *> *parts = [[type stringByReplacingOccurrencesOfString:@">" withString:@""] componentsSeparatedByString:@"<"];
    NSString *kind = [parts[0] stringByReplacingOccurrencesOfString:@"depth" withString:@"texture"], *component = [parts[1] componentsSeparatedByString:@","][0];
    if ([kind containsString:@"_ms_array"]) return nil;
    const bool isMultisampled = [kind hasSuffix:@"_ms"];
    const bool isDepth = [type hasPrefix:@"depth"], isWritable = [type hasSuffix:@"read_write>"], isBuffer = [kind isEqualToString:@"texture_buffer"];
    const bool isArray = [kind hasSuffix:@"_array"], isCube = [kind containsString:@"cube"], isOne = [kind containsString:@"1d"], isVolume = [kind containsString:@"3d"];
    NSDictionary *types = @{@"texture2d_ms": @(MTLTextureType2DMultisample), @"texture1d": @(MTLTextureType1D), @"texture1d_array": @(MTLTextureType1DArray), @"texture2d": @(MTLTextureType2D), @"texture2d_array": @(MTLTextureType2DArray),
                            @"texture3d": @(MTLTextureType3D), @"texturecube": @(MTLTextureTypeCube), @"texturecube_array": @(MTLTextureTypeCubeArray), @"texture_buffer": @(MTLTextureTypeTextureBuffer)};
    const bool isFloat = [component isEqualToString:@"float"] || [component isEqualToString:@"half"], isShort = [@[@"half", @"short", @"ushort"] containsObject:component], isUnsigned = [component hasPrefix:@"u"];
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = [types[kind] unsignedIntegerValue];
    td.pixelFormat = isDepth ? MTLPixelFormatDepth32Float
                     : isWritable ? (isFloat ? MTLPixelFormatR32Float : isUnsigned ? MTLPixelFormatR32Uint : MTLPixelFormatR32Sint)  // the ones a shader can read and write
                     : isShort    ? (isFloat ? MTLPixelFormatRGBA16Float : isUnsigned ? MTLPixelFormatRGBA16Uint : MTLPixelFormatRGBA16Sint)
                                  : (isFloat ? MTLPixelFormatRGBA32Float : isUnsigned ? MTLPixelFormatRGBA32Uint : MTLPixelFormatRGBA32Sint);
    const NSUInteger lanes = isDepth || isWritable ? 1 : 4, bytes = lanes * (isShort && !isWritable && !isDepth ? 2 : 4);
    td.width = isBuffer ? 64 : 8, td.height = isOne || isBuffer ? 1 : 8, td.depth = isVolume ? 8 : 1, td.arrayLength = isArray ? 8 : 1;
    td.mipmapLevelCount = isOne || isBuffer || isAtomic || isMultisampled ? 1 : 4;  // Kepler has atomics on textures of one level only (FIXES.md, limits)
    td.usage = MTLTextureUsageShaderRead | ([type hasSuffix:@"write>"] ? MTLTextureUsageShaderWrite : 0);
    if (@available(macOS 14, *)) if (isAtomic) td.usage |= MTLTextureUsageShaderAtomic;
    td.storageMode = isBuffer ? MTLStorageModeShared : MTLStorageModePrivate;
    if (isMultisampled) {
        td.sampleCount = 4, td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        id<MTLTexture> texture = drawn(queue, td, component);
        if (texture) made[key] = texture;
        return texture;
    }
    const NSUInteger slices = td.arrayLength * (isCube ? 6 : 1);
    id<MTLBuffer> data = [queue.device newBufferWithLength:td.width * td.height * bytes * (isBuffer ? 1 : 8 * slices * 8) options:MTLResourceStorageModeShared];
    if (isBuffer) {
        for (NSUInteger x = 0; x < 64; x++) for (NSUInteger c = 0; c < lanes; c++) store((uint8_t *)data.contents + x * bytes, texel(x, 0, 0, 0, c), td.pixelFormat, c);
        return made[key] = [data newTextureWithDescriptor:td offset:0 bytesPerRow:64 * bytes];
    }
    id<MTLTexture> texture = [queue.device newTextureWithDescriptor:td];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    NSUInteger offset = 0;
    for (NSUInteger level = 0; level < td.mipmapLevelCount; level++)
        for (NSUInteger slice = 0; slice < slices; slice++) {
            const NSUInteger w = MAX(td.width >> level, 1u), h = MAX(td.height >> level, 1u), d = MAX(td.depth >> level, 1u), begin = offset;
            for (NSUInteger z = 0; z < d; z++) for (NSUInteger y = 0; y < h; y++) for (NSUInteger x = 0; x < w; x++, offset += bytes)
                for (NSUInteger c = 0; c < lanes; c++) store((uint8_t *)data.contents + offset, texel(x, y, slice + z, level, c), td.pixelFormat, c);
            [blit copyFromBuffer:data sourceOffset:begin sourceBytesPerRow:w * bytes sourceBytesPerImage:w * h * bytes sourceSize:MTLSizeMake(w, h, d) toTexture:texture destinationSlice:slice
                destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
    [blit endEncoding];
    [cb commit];
    return made[key] = texture;
}
// The texels at the integer coordinates n of the arguments, as float4s: what a write should have changed
static void readBack(id<MTLCommandQueue> queue, id<MTLTexture> t, NSString *call, const float (*n)[4], float (*out)[4]) {
    const bool isDeep = t.textureType == MTLTextureType3D, isCube = t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray, isFlat = t.height == 1;
    id<MTLBuffer> data = [queue.device newBufferWithLength:kItems * 256 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    for (NSUInteger i = 0; i < kItems; i++) {
        const NSUInteger x = (NSUInteger)n[i][0], y = (NSUInteger)n[i][1], z = (NSUInteger)n[i][2], cube = t.textureType == MTLTextureTypeCubeArray ? z * 6 : 0;
        const NSUInteger slice = isCube ? cube + (x + y) % 6 : t.arrayLength > 1 ? z : 0, level = [call containsString:@"n.w"] ? (NSUInteger)n[i][3] : 0;
        [blit copyFromTexture:t sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(x, isFlat ? 0 : y, isDeep ? z : 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:data
            destinationOffset:i * 256 destinationBytesPerRow:256 destinationBytesPerImage:256];
    }
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    const bool isRed = t.pixelFormat == MTLPixelFormatR32Float || t.pixelFormat == MTLPixelFormatR32Uint || t.pixelFormat == MTLPixelFormatR32Sint;
    for (NSUInteger i = 0; i < kItems; i++) for (NSUInteger c = 0; c < 4; c++) out[i][c] = isRed && c ? 0 : load((const uint8_t *)data.contents + i * 256, t.pixelFormat, c);
}
static id<MTLSamplerState> samplerFor(id<MTLDevice> dev, NSString *call) {  // what the shader's own sampler c is
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    const bool isLinear = [call containsString:@"<float"] || [call containsString:@"<half"];
    sd.minFilter = sd.magFilter = isLinear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    sd.mipFilter = isLinear ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
    sd.sAddressMode = sd.tAddressMode = sd.rAddressMode = MTLSamplerAddressModeRepeat;
    if ([call containsString:@"_compare("]) sd.compareFunction = MTLCompareFunctionLess;
    return [dev newSamplerStateWithDescriptor:sd];
}
// call: for a texture function its texture's type and the call, else nil
static bool run(id<MTLCommandQueue> queue, id state, MTLFunctionType type, NSString *call, const void *in, void *out) {
    id<MTLTexture> texture = call ? textureFor(queue, [call substringToIndex:[call rangeOfString:@">"].location + 1], [call containsString:@" write("] || isAtomic(call), isAtomic(call)) : nil;
    id<MTLSamplerState> sampler = call ? samplerFor(queue.device, call) : nil;
    if (call && !texture) return false;
    id<MTLBuffer> arguments = [queue.device newBufferWithBytes:in length:kSpan options:MTLResourceStorageModeShared];
    id<MTLBuffer> results = [queue.device newBufferWithBytes:out length:kSpan options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    if (type == MTLFunctionTypeKernel) {
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:state];
        [ce setBuffer:arguments offset:0 atIndex:0];
        [ce setBuffer:results offset:0 atIndex:1];
        if (call) [ce setTexture:texture atIndex:0], [ce setSamplerState:sampler atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(kItems, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [ce endEncoding];
    } else {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kItems height:1 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = [queue.device newTextureWithDescriptor:td];
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:state];
        if (type == MTLFunctionTypeVertex) {
            [re setVertexBuffer:arguments offset:0 atIndex:0];
            [re setVertexBuffer:results offset:0 atIndex:1];
            if (call) [re setVertexTexture:texture atIndex:0], [re setVertexSamplerState:sampler atIndex:0];
            [re drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:kItems];
        } else {
            [re setFragmentBuffer:arguments offset:0 atIndex:0];
            [re setFragmentBuffer:results offset:0 atIndex:1];
            if (call) [re setFragmentTexture:texture atIndex:0], [re setFragmentSamplerState:sampler atIndex:0];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        [re endEncoding];
    }
    [cb commit];
    [cb waitUntilCompleted];
    memcpy(out, results.contents, kSpan);
    if ([call containsString:@" write("] || (isAtomic(call) && ![call containsString:@" atomic_load("])) readBack(queue, texture, call, (const float (*)[4])in + kItems, (float (*)[4])out);
    return !cb.error;
}
int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 4) return fprintf(stderr, "usage: %s <GPU name> <file.metal> <first line> [only]\n", argv[0]), 2;
    setvbuf(stdout, NULL, _IONBF, 0);
    const unsigned limit = getenv("LIMIT") ? (unsigned)atoi(getenv("LIMIT")) : 0;  // seconds for a function, after which SIGALRM ends the process; 0: none
    id<MTLDevice> dev = nil;
    for (id<MTLDevice> d in MTLCopyAllDevices()) if ([d.name rangeOfString:@(argv[1]) options:NSCaseInsensitiveSearch].length) dev = d;
    NSError *err = nil;
    NSString *text = [NSString stringWithContentsOfFile:@(argv[2]) encoding:NSUTF8StringEncoding error:&err];
    if (!dev || !text) return printf("NOLIB %s\n", dev ? err.localizedDescription.UTF8String : "no such GPU"), 2;
    NSMutableArray<NSString *> *lines = [[text componentsSeparatedByString:@"\n"] mutableCopy];
    const int start = atoi(argv[3]);
    NSString *base = [@(argv[2]) stringByDeletingPathExtension];
    NSData *in = [NSData dataWithContentsOfFile:[base stringByAppendingString:@".in"]];
    const int out = in ? open([base stringByAppendingString:@".out"].fileSystemRepresentation, O_WRONLY) : -1;
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    NSMutableDictionary<NSString *, NSString *> *calls = [NSMutableDictionary new];  // the texture functions' third column in <file>.tsv
    if (in) for (NSString *row in [[NSString stringWithContentsOfFile:[base stringByAppendingString:@".tsv"] encoding:NSUTF8StringEncoding error:nil] componentsSeparatedByString:@"\n"]) {
        NSArray<NSString *> *columns = [row componentsSeparatedByString:@"\t"];
        if (columns.count == 3 && [columns[2] containsString:@", access::"]) calls[columns[0]] = columns[2];
    }
    // (an error in the compiler's own headers is followed by a note with the line that led there)
    NSRegularExpression *place = [NSRegularExpression regularExpressionWithPattern:@"program_source:(\\d+):\\d+: (?:error|note): ([^\n]*)" options:0 error:nil];
    const NSUInteger first = MAX((NSUInteger)start, (NSUInteger)kFirstLine), last = argc > 4 ? first + 1 : lines.count;
    id<MTLLibrary> lib = nil;
    for (NSUInteger line = first, end = first; line < last; line++) @autoreleasepool {
        if (line == end) {  // a library for the next kTogether functions, without those the front end refuses
            end = MIN(line + kTogether, last);
            NSMutableArray<NSString *> *these = [[lines subarrayWithRange:NSMakeRange(0, kFirstLine)] mutableCopy];
            [these addObjectsFromArray:[lines subarrayWithRange:NSMakeRange(line, end - line)]];
            while (!(lib = [dev newLibraryWithSource:[these componentsJoinedByString:@"\n"] options:nil error:&err])) {
                NSString *errors = err.localizedDescription;
                int removed = 0;
                for (NSTextCheckingResult *m in [place matchesInString:errors options:0 range:NSMakeRange(0, errors.length)]) {
                    const NSUInteger at = (NSUInteger)[errors substringWithRange:[m rangeAtIndex:1]].integerValue - 1;
                    NSString *name = at >= kFirstLine && at < these.count ? functionName(these[at]) : nil;
                    if (!name) continue;  // among others a line taken out already
                    printf("FRONTEND %s %s\n", name.UTF8String, [errors substringWithRange:[m rangeAtIndex:2]].UTF8String);
                    these[at] = lines[line + at - kFirstLine] = @"", removed++;
                }
                if (!removed) return printf("NOLIB %s\n", errors.UTF8String), 2;
            }
        }
        NSString *name = functionName(lines[line]);
        if (!name) continue;
        printf("BEGIN %lu %s\n", (unsigned long)line, name.UTF8String);
        alarm(limit);
        id<MTLFunction> function = [lib newFunctionWithName:name];
        id state = nil;
        if (function.functionType == MTLFunctionTypeKernel) state = [dev newComputePipelineStateWithFunction:function error:&err];
        else {
            const bool isVertex = function.functionType == MTLFunctionTypeVertex;
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = isVertex ? function : [lib newFunctionWithName:@"wholeTarget"];
            pd.fragmentFunction = isVertex ? nil : function;
            pd.rasterizationEnabled = !isVertex;
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            state = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        }
        const NSUInteger offset = (line - kFirstLine) * kSpan;
        if (state && out >= 0 && offset + kSpan <= in.length) {
            static uint8_t results[kSpan];
            memset(results, 0xa5, sizeof results);
            const bool ran = run(queue, state, function.functionType, calls[name], (const uint8_t *)in.bytes + offset, results);
            if (ran && pwrite(out, results, sizeof results, (off_t)offset) == kSpan) printf("RAN %s\n", name.UTF8String);
        }
        if (state) printf("OK %s\n", name.UTF8String);
        else printf("BAD %s %s\n", name.UTF8String, [err.localizedDescription componentsSeparatedByString:@"\n"][0].UTF8String);
    }
    alarm(0);
    printf("END\n");
}}
