// coreimage-fuzz <first seed> <last seed> [filter,filter...] [--gpu name]: Core Image's built-in filters with random settings, image sizes and kinds of source
// textures, on the GPU against Core Image's software renderer. Prints a line per rendering that differs, then one per filter. Some filters compute something
// else on the CPU, so a second GPU decides: MEANS=<file> writes the GPU's results (the means of 4 x 4 parts), which coreimage-fuzz-compare.py compares
// with those of another Mac or build. BITMAPS=1 compares with the same GPU, given bitmaps instead of textures. Seeds always give the same settings.
// Build: clang -fobjc-arc -framework Foundation -framework CoreGraphics -framework CoreImage -framework Metal coreimage-fuzz.m
#import <CoreImage/CoreImage.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

typedef enum { kBitmap, kTexture, kMipmapped, kLevelView, kSliceView, kHalf, kSources } Source;
static const char *const kSourceNames[] = {"bitmap", "texture", "mipmapped texture", "view of level 1", "view of slice 1", "half-float texture"};
static id<MTLDevice> gpu;
static id<MTLCommandQueue> queue;

// These need a model or a font, or give random values.
static NSSet<NSString *> *leftOut(void) {
    return [NSSet setWithArray:@[@"CIRandomGenerator", @"CITextImageGenerator", @"CIAttributedTextImageGenerator", @"CIDocumentEnhancer", @"CIPersonSegmentation", @"CIDepthBlurEffect",
                                 @"CIDepthToDisparity", @"CIDisparityToDepth", @"CIFaceBalance", @"CICoreMLModelFilter", @"CIKMeans", @"CISaliencyMapFilter", @"CIMeshGenerator"]];
}
static double unit(void) { return (random() % 100001) / 100000.0; }

// Premultiplied: a ramp, a wave, a checkerboard and an edge in alpha
static NSMutableData *pixels(int width, int height, int seed) {
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)width * height * 16];
    float *p = data.mutableBytes;
    for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++, p += 4) {
            const float u = (float)x / width, v = (float)y / height, alpha = x < width / 2 + seed % 7 ? 1 : 0.6f;
            p[0] = fmodf(u + 0.13f * seed, 1) * alpha;
            p[1] = (0.5f + 0.45f * sinf(6.2831853f * (v + 0.07f * seed))) * alpha;
            p[2] = ((x / 8 + y / 8 + seed) & 1 ? 0.85f : 0.15f) * alpha;
            p[3] = alpha;
        }
    return data;
}
static NSData *toHalf(NSData *data) {
    NSMutableData *half = [NSMutableData dataWithLength:data.length / 2];
    for (NSUInteger i = 0; i < data.length / 4; i++) ((__fp16 *)half.mutableBytes)[i] = ((const float *)data.bytes)[i];
    return half;
}
static CIImage *bitmap(NSData *data, int width, int height) {
    return [CIImage imageWithBitmapData:data bytesPerRow:width * 16 size:CGSizeMake(width, height) format:kCIFormatRGBAf colorSpace:nil];
}
// The pixels in a texture of that kind, whose other levels and slices are 0.77 everywhere
static CIImage *fromTexture(NSData *data, Source source, int width, int height) {
    const int up = source == kLevelView ? 2 : 1, slices = source == kSliceView ? 3 : 1, levels = source == kMipmapped || source == kLevelView ? 3 : 1;
    const int texel = source == kHalf ? 8 : 16;
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.textureType = slices > 1 ? MTLTextureType2DArray : MTLTextureType2D;
    d.pixelFormat = source == kHalf ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA32Float;
    d.width = width * up, d.height = height * up, d.arrayLength = slices, d.mipmapLevelCount = levels;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [gpu newTextureWithDescriptor:d];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    for (int level = 0; level < levels; level++)
        for (int slice = 0; slice < slices; slice++) {
            const int w = MAX(width * up >> level, 1), h = MAX(height * up >> level, 1);
            NSData *content = data;
            if (level != (source == kLevelView) || slice != (source == kSliceView)) {
                NSMutableData *other = [NSMutableData dataWithLength:(NSUInteger)w * h * 16];
                for (int i = 0; i < w * h * 4; i++) ((float *)other.mutableBytes)[i] = 0.77f;
                content = other;
            }
            if (source == kHalf) content = toHalf(content);
            id<MTLBuffer> rows = [gpu newBufferWithBytes:content.bytes length:content.length options:0];
            [blit copyFromBuffer:rows sourceOffset:0 sourceBytesPerRow:w * texel sourceBytesPerImage:(NSUInteger)w * h * texel sourceSize:MTLSizeMake(w, h, 1)
                       toTexture:texture destinationSlice:slice destinationLevel:level destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    if (source == kLevelView || source == kSliceView)
        texture = [texture newTextureViewWithPixelFormat:d.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(source == kLevelView, 1) slices:NSMakeRange(source == kSliceView, 1)];
    // Core Image takes a texture's first row for the bottom one, a bitmap's for the top one.
    return [[CIImage imageWithMTLTexture:texture options:@{kCIImageColorSpace: [NSNull null]}] imageByApplyingTransform:CGAffineTransformMake(1, 0, 0, -1, 0, height)];
}

static id randomValue(NSDictionary *about, id now, int width, int height) {
    NSString *type = about[kCIAttributeType];
    Class class = NSClassFromString(about[kCIAttributeClass]);
    if (class == [NSNumber class]) {
        if ([type isEqual:kCIAttributeTypeBoolean]) return @(random() % 2);
        const double low = [about[kCIAttributeSliderMin] ?: about[kCIAttributeMin] doubleValue], high = [about[kCIAttributeSliderMax] ?: about[kCIAttributeMax] doubleValue];
        if (!(high > low)) return now;
        const double value = low + (high - low) * unit();
        return [type isEqual:kCIAttributeTypeInteger] || [type isEqual:kCIAttributeTypeCount] ? @(round(value)) : @(value);
    }
    if (class == [CIColor class]) {
        const double red = unit(), green = unit(), blue = unit();
        return [CIColor colorWithRed:red green:green blue:blue alpha:random() % 3 ? 1 : unit()];
    }
    if (class != [CIVector class]) return now;
    CGFloat v[64] = {unit(), unit(), unit(), unit()};
    if ([type isEqual:kCIAttributeTypePosition]) return [CIVector vectorWithX:v[0] * width Y:v[1] * height];
    if ([type isEqual:kCIAttributeTypeRectangle]) return [CIVector vectorWithX:v[0] * width / 2 Y:v[1] * height / 2 Z:1 + v[2] * width / 2 W:1 + v[3] * height / 2];
    if (![now isKindOfClass:class]) return now;
    const size_t count = MIN([(CIVector *)now count], 64);
    for (size_t i = 0; i < count; i++) v[i] = [(CIVector *)now valueAtIndex:i] * (0.5 + unit());
    return [CIVector vectorWithValues:v count:count];
}

static NSData *render(CIContext *context, CIImage *image, CGRect area) {
    NSMutableData *out = [NSMutableData dataWithLength:(NSUInteger)(area.size.width * area.size.height) * 16];
    [context render:image toBitmap:out.mutableBytes rowBytes:(ptrdiff_t)area.size.width * 16 bounds:area format:kCIFormatRGBAf colorSpace:nil];
    return out;
}
static double bounded(float value) { return isfinite(value) ? value : 1e6; }
static void writeMeans(FILE *file, NSString *name, int seed, NSData *image, int width, int height) {
    double sums[16] = {0};
    int counts[16] = {0};
    const float *p = image.bytes;
    for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++)
            for (int c = 0; c < 4; c++) {
                const int part = y * 4 / height * 4 + x * 4 / width;
                sums[part] += fmax(-10, fmin(10, bounded(p[(y * width + x) * 4 + c]))) * (c + 1);
                counts[part]++;
            }
    fprintf(file, "%s %d", name.UTF8String, seed);
    for (int i = 0; i < 16; i++) fprintf(file, " %.4f", counts[i] ? sums[i] / counts[i] : 0);
    fprintf(file, "\n");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) return puts("coreimage-fuzz <first seed> <last seed> [filter,filter...] [--gpu name]"), 2;
        NSArray<NSString *> *only = nil;
        const char *gpuName = "";
        for (int i = 3; i < argc; i++)
            if (!strcmp(argv[i], "--gpu") && i + 1 < argc) gpuName = argv[++i];
            else only = [@(argv[i]) componentsSeparatedByString:@","];
        for (id<MTLDevice> d in MTLCopyAllDevices())
            if (!gpu && (!*gpuName || [d.name rangeOfString:@(gpuName) options:NSCaseInsensitiveSearch].location != NSNotFound)) gpu = d;
        if (!gpu) return puts("no such GPU"), 2;
        queue = [gpu newCommandQueue];
        const bool againstBitmaps = getenv("BITMAPS");
        FILE *means = getenv("MEANS") ? fopen(getenv("MEANS"), "w") : NULL;
        NSMutableDictionary *options = [@{kCIContextWorkingColorSpace: [NSNull null], kCIContextOutputColorSpace: [NSNull null],
                                          kCIContextWorkingFormat: @(kCIFormatRGBAf), kCIContextCacheIntermediates: @NO} mutableCopy];
        CIContext *first = [CIContext contextWithMTLDevice:gpu options:options];
        if (!againstBitmaps) options[kCIContextUseSoftwareRenderer] = @YES;  // a boolean: with the number 1 it takes the GPU
        CIContext *second = againstBitmaps ? [CIContext contextWithMTLDevice:gpu options:options] : [CIContext contextWithOptions:options];
        int filters = 0, badFilters = 0, renderings = 0;
        for (NSString *name in [[CIFilter filterNamesInCategory:kCICategoryBuiltIn] sortedArrayUsingSelector:@selector(compare:)]) {
            if (only ? ![only containsObject:name] : [leftOut() containsObject:name]) continue;
            unsigned nameSeed = 0;
            for (const char *c = name.UTF8String; *c; c++) nameSeed = nameSeed * 31 + (unsigned char)*c;
            int bad = 0, done = 0;
            double worst = 0;
            for (int seed = atoi(argv[1]); seed <= atoi(argv[2]); seed++) @autoreleasepool {
                srandom(nameSeed + (unsigned)seed * 7919);
                const int width = 16 + (int)(random() % 150), height = 16 + (int)(random() % 150);
                const Source source = seed % kSources;
                CIFilter *filterA = [CIFilter filterWithName:name], *filterB = [CIFilter filterWithName:name];
                [filterA setDefaults], [filterB setDefaults];
                NSMutableString *settings = [NSMutableString string];
                int images = 0;
                for (NSString *key in [filterA.inputKeys sortedArrayUsingSelector:@selector(compare:)]) {
                    NSDictionary *about = filterA.attributes[key];
                    @try {
                        if ([about[kCIAttributeClass] isEqual:@"CIImage"]) {
                            NSData *data = pixels(width, height, seed + images++);
                            [filterB setValue:bitmap(data, width, height) forKey:key];
                            [filterA setValue:source == kBitmap ? bitmap(data, width, height) : fromTexture(data, source, width, height) forKey:key];
                        } else {
                            id value = randomValue(about, [filterA valueForKey:key], width, height);
                            if (!value || seed < kSources) continue;  // the first seeds keep the defaults
                            [filterA setValue:value forKey:key], [filterB setValue:value forKey:key];
                            [settings appendFormat:@" %@=%@", [key stringByReplacingOccurrencesOfString:@"input" withString:@""], value];
                        }
                    } @catch (NSException *e) {}
                }
                NSData *a = nil, *b = nil;
                CGRect area = CGRectNull;
                @try {
                    CIImage *imageA = filterA.outputImage, *imageB = filterB.outputImage;
                    if (!imageA || !imageB) continue;
                    area = CGRectIntegral(CGRectIntersection(CGRectIntersection(imageA.extent, imageB.extent), CGRectMake(0, 0, width, height)));
                    if (CGRectIsEmpty(area)) continue;
                    a = render(first, imageA, area), b = render(second, imageB, area);
                } @catch (NSException *e) {
                    continue;
                }
                const NSUInteger count = a.length / 4;
                NSUInteger far = 0;
                for (NSUInteger i = 0; i < count; i++) {
                    const double x = bounded(((const float *)a.bytes)[i]), y = bounded(((const float *)b.bytes)[i]);
                    far += fabs(x - y) > 0.02 * fmax(1, fabs(y));
                }
                if (means) writeMeans(means, name, seed, a, (int)area.size.width, (int)area.size.height);
                done++, renderings++;
                const double share = (double)far / count;
                if (share <= 0.02) continue;
                bad++;
                worst = fmax(worst, share);
                printf("%s %d: %.1f %% of the values differ; %d x %d, %s;%s\n", name.UTF8String, seed, share * 100, width, height, kSourceNames[source],
                       [settings stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String);
            }
            filters++;
            if (bad) badFilters++, printf("== %s: %d of %d renderings differ, up to %.0f %%\n", name.UTF8String, bad, done, worst * 100);
            fflush(stdout);
        }
        if (means) fclose(means);
        printf("%s: %d filters, %d renderings; %d filters differ from %s\n", gpu.name.UTF8String, filters, renderings, badFilters, againstBitmaps ? "the same with bitmaps" : "the software renderer");
        return badFilters > 0;
    }
}
