// n69-kepler-odd-stencil-upload: for a stencil upload of odd height the Kepler driver reads one row more than it was given. Where the buffer ends
// with its mapped memory that read faults: the upload reports success, and the kernel refuses the next command buffer ("Invalid Resource"). Fix:
// LegacyMetalCompat/Kepler.m, item 94. The first small buffer of a process ends that way, so each case runs in a process of its own. Checks: no
// command buffer fails, and the texture holds every row, also from an odd offset, without the last row's padding, and
// with a command buffer that doesn't keep its resources (then nothing of the fix may land in a buffer made in between). Argument: GPU name.
#import "repro.h"

static const char *const bug = "n69-kepler-odd-stencil-upload";
typedef struct { MTLPixelFormat format; MTLBlitOption option; NSUInteger w, h, offset; BOOL unpadded, unretained; } Case;
static const Case kCases[] = {
    {MTLPixelFormatStencil8, MTLBlitOptionNone, 393, 109, 0, NO}, {MTLPixelFormatStencil8, MTLBlitOptionNone, 257, 1, 0, NO},
    {MTLPixelFormatStencil8, MTLBlitOptionNone, 1001, 31, 0, NO}, {MTLPixelFormatStencil8, MTLBlitOptionNone, 393, 33, 3, YES},
    {MTLPixelFormatStencil8, MTLBlitOptionNone, 393, 108, 0, NO}, {MTLPixelFormatDepth32Float_Stencil8, MTLBlitOptionStencilFromDepthStencil, 393, 51, 0, NO},
    {MTLPixelFormatDepth32Float_Stencil8, MTLBlitOptionStencilFromDepthStencil, 300, 7, 1, YES},
    {MTLPixelFormatStencil8, MTLBlitOptionNone, 2000, 63, 0, NO, YES}};
enum { kCaseCount = sizeof kCases / sizeof *kCases, kOthers = 8 };
static uint8_t texel(NSUInteger x, NSUInteger y) { return x * 7 + y * 31 + 1; }

static NSString *fault(id<MTLDevice> dev, Case c) {
    id<MTLCommandQueue> queue = [dev newCommandQueue];  // first, or its memory lies behind the buffer and nothing faults
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:c.format width:c.w height:c.h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate, d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> texture = [dev newTextureWithDescriptor:d];
    const NSUInteger row = (c.w + 255) & ~255ul, used = c.offset + (c.unpadded ? row * (c.h - 1) + c.w : row * c.h);
    id<MTLBuffer> in = [dev newBufferWithLength:used options:0];  // the first one
    id<MTLBuffer> out = [dev newBufferWithLength:row * c.h options:0];  // lies before it; made here, since the next command buffer has to follow at once
    memset(in.contents, 0xee, used);
    for (NSUInteger y = 0; y < c.h; y++) for (NSUInteger x = 0; x < c.w; x++) ((uint8_t *)in.contents)[c.offset + y * row + x] = texel(x, y);
    id<MTLCommandBuffer> cb = c.unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit;
    @autoreleasepool {  // so that nothing keeps what the driver or the fix made for it
        blit = [cb blitCommandEncoder];
        [blit copyFromBuffer:in sourceOffset:c.offset sourceBytesPerRow:row sourceBytesPerImage:row * c.h sourceSize:MTLSizeMake(c.w, c.h, 1)
                   toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0) options:c.option];
        [blit endEncoding];
        blit = nil;
    }
    const NSUInteger room = 2 * row + kOthers * 512;  // freed memory goes to a buffer of about the same size
    id<MTLBuffer> others[kOthers], seen = c.unretained ? [dev newBufferWithLength:kOthers * room options:0] : nil;
    if (c.unretained) {  // made and filled before the upload runs: a scratch buffer let go of too early lies in the same place
        id<MTLCommandBuffer> filling = [queue commandBuffer];
        id<MTLBlitCommandEncoder> fill = [filling blitCommandEncoder];
        for (int i = 0; i < kOthers; i++) {
            others[i] = [dev newBufferWithLength:2 * row + i * 512 options:MTLResourceStorageModePrivate];
            [fill fillBuffer:others[i] range:NSMakeRange(0, others[i].length) value:0xaa];
        }
        [fill endEncoding];
        if (!reproRun(filling)) return @"the other buffers can't be filled";
    }
    if (!reproRun(cb)) return [NSString stringWithFormat:@"the upload fails: %@", cb.error.localizedDescription];
    for (int tries = 0; tries < 2; tries++) {
        cb = [queue commandBuffer];
        blit = [cb blitCommandEncoder];
        [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(c.w, c.h, 1)
                     toBuffer:out destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * c.h options:c.option];
        [blit endEncoding];
        if (!reproRun(cb)) return [NSString stringWithFormat:@"command buffer %d after the upload fails: %@", tries + 1, cb.error.localizedDescription];
    }
    if (c.unretained) {
        cb = [queue commandBuffer];
        blit = [cb blitCommandEncoder];
        for (int i = 0; i < kOthers; i++) [blit copyFromBuffer:others[i] sourceOffset:0 toBuffer:seen destinationOffset:i * room size:others[i].length];
        [blit endEncoding];
        if (!reproRun(cb)) return @"the other buffers can't be read";
        for (int i = 0; i < kOthers; i++) for (NSUInteger at = 0; at < others[i].length; at++)
            if (((uint8_t *)seen.contents)[i * room + at] != 0xaa) return [NSString stringWithFormat:@"the upload wrote into another buffer (%d, byte %lu)", i, at];
    }
    for (NSUInteger y = 0; y < c.h; y++) for (NSUInteger x = 0; x < c.w; x++)
        if (((uint8_t *)out.contents)[y * row + x] != texel(x, y))
            return [NSString stringWithFormat:@"(%lu,%lu) is %u, want %u", x, y, ((uint8_t *)out.contents)[y * row + x], texel(x, y)];
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *one = getenv("N69_CASE");
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    if (one) {
        NSString *wrong = fault(dev, kCases[atoi(one)]);
        if (wrong) fprintf(stderr, "%s", wrong.UTF8String);
        return wrong != nil;
    }
    NSUInteger failed = 0;
    NSString *first = nil;
    for (int i = 0; i < kCaseCount; i++) {
        NSTask *task = [NSTask new];
        task.executableURL = NSBundle.mainBundle.executableURL;
        task.arguments = @[dev.name];
        NSMutableDictionary *environment = [NSProcessInfo.processInfo.environment mutableCopy];
        environment[@"N69_CASE"] = @(i).stringValue;
        task.environment = environment;
        NSPipe *pipe = [NSPipe pipe];
        task.standardError = pipe;
        if (![task launchAndReturnError:nil]) return FAIL(bug, "can't start itself again");
        NSString *said = [[NSString alloc] initWithData:[pipe.fileHandleForReading readDataToEndOfFile] encoding:NSUTF8StringEncoding];
        [task waitUntilExit];
        if (!task.terminationStatus) continue;
        failed++;
        said = [said componentsSeparatedByString:@"\n"].lastObject;
        first = first ?: [NSString stringWithFormat:@"%lux%lu, offset %lu: %@", kCases[i].w, kCases[i].h, kCases[i].offset, said];
    }
    if (failed) return FAIL(bug, "%s: %lu of %d stencil uploads go wrong, first %s", dev.name.UTF8String, failed, kCaseCount, first.UTF8String);
    return PASS(bug, "%s: %d stencil uploads from the end of a buffer's memory hold every row, and nothing fails after them", dev.name.UTF8String, kCaseCount);
}}
