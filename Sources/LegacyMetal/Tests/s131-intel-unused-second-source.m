// s131-intel-unused-second-source: blend factors that name a fragment function's second color made Ivy Bridge's driver blend with two sources also where
// blending is off, and drawing so can hang the GPU: 3 of the 7 series of tools/drawfuzz with such pipelines did, and none of the 193 others.
// Fix: LegacyMetalCompat/IntelPipelines.m. Checks: the state that the driver prepares for such pipelines. Nothing is drawn. Argument: GPU name.
#import "repro.h"
#import <objc/runtime.h>

static NSString *const kSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Two { float4 first [[color(0), index(0)]]; float4 second [[color(0), index(1)]]; };\n"
    "vertex float4 full(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
    "fragment Two two() { return {0.25, 0.75}; }\nfragment float4 one() { return 0.25; }\n";
enum { kFactors = 4 };  // source and target, of rgb and of alpha
static const char *const kFactorNames[kFactors] = {"source rgb", "target rgb", "source alpha", "target alpha"};
static const MTLBlendFactor kSecondSources[] = {MTLBlendFactorSource1Color, MTLBlendFactorOneMinusSource1Color, MTLBlendFactorSource1Alpha, MTLBlendFactorOneMinusSource1Alpha};

// The commands that the 11.7.10 driver keeps in a pipeline: BLEND_STATE's first word, and 3DSTATE_PS's with the bit for two sources
enum { kBlendState = 0, kPixelShader = 0x70 };
static const uint32_t kBlends = 1u << 31, kTwoSources = 1u << 7;
typedef struct { BOOL blends, twoSources; } Prepared;
static Prepared prepared(id<MTLRenderPipelineState> pipeline, ptrdiff_t commands) {
    const char *at = (const char *)(__bridge const void *)pipeline + commands;
    return (Prepared){(*(const uint32_t *)(at + kBlendState) & kBlends) != 0, (*(const uint32_t *)(at + kPixelShader) & kTwoSources) != 0};
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "s131-intel-unused-second-source";
    id<MTLDevice> dev = reproDevice(argc, argv, "Intel");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    Ivar commands = class_getInstanceVariable(objc_getClass("MTLIGRenderPipelineState"), "mHWCommands");
    if (!commands || !strstr(name, "HD Graphics 4000")) return SKIP(bug, "%s: only Ivy Bridge's driver is known well enough", name);
    NSError *error = nil;
    id<MTLLibrary> library = [dev newLibraryWithSource:kSource options:nil error:&error];
    int checks = 0, failures = 0;
    NSString *first = nil;
    for (int blends = 0; blends < 2; blends++) for (int second = 0; second < 2; second++) for (int factor = 0; factor < kFactors; factor++) for (size_t k = 0; k < sizeof kSecondSources / sizeof *kSecondSources; k++) @autoreleasepool {
        if (blends && !second) continue;  // needs both colors
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = [library newFunctionWithName:@"full"], p.fragmentFunction = [library newFunctionWithName:second ? @"two" : @"one"];
        MTLRenderPipelineColorAttachmentDescriptor *color = p.colorAttachments[0];
        color.pixelFormat = MTLPixelFormatRGBA8Unorm, color.blendingEnabled = blends;
        [color setValue:@(kSecondSources[k]) forKey:@[@"sourceRGBBlendFactor", @"destinationRGBBlendFactor", @"sourceAlphaBlendFactor", @"destinationAlphaBlendFactor"][(NSUInteger)factor]];
        id<MTLRenderPipelineState> pipeline = [dev newRenderPipelineStateWithDescriptor:p error:&error];
        if (!pipeline) return FAIL(bug, "%s: %s", name, error.localizedDescription.UTF8String);
        const Prepared found = prepared(pipeline, ivar_getOffset(commands));
        checks++;
        if (found.blends == blends && found.twoSources == blends) continue;
        if (!failures++) first = [NSString stringWithFormat:@"blending %s, factor %lu for %s: the GPU is told to blend%s with %s", blends ? "on" : "off", kSecondSources[k], kFactorNames[factor],
                                                            found.blends ? "" : " nothing", found.twoSources ? "two sources" : "one source"];
    }
    if (failures) return FAIL(bug, "%s: %d of %d pipelines wrong, first %s", name, failures, checks, first.UTF8String);
    return PASS(bug, "%s: %d pipelines use a second source only where they blend", name, checks);
}}
