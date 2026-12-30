// passlist.dylib (DYLD_INSERT_LIBRARIES into Godot): the passes of each command buffer in order, with the shaders of every pipeline used and how often it draws
// or dispatches. PASS_MSL: a folder of MoltenVK's dumps (shader-<stage>-<hash>.metal), which give the functions their names; PASS_OUT: the list.
//   clang -fobjc-arc -dynamiclib -framework Foundation -framework Metal passlist.m -o passlist.dylib
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
@interface Pass : NSObject @property (copy) NSString *what, *now; @property (strong) NSMutableArray *order; @property (strong) NSCountedSet *uses; @end
@implementation Pass @end
static NSMutableDictionary *names; static FILE *out; static char key; static NSLock *lock; static int unknown;
static NSString *core(NSString *s) { NSRange a = [s rangeOfString:@"#include <metal_stdlib>"], e = [s rangeOfString:@"\n}\n" options:NSBackwardsSearch]; return a.location == NSNotFound || e.location == NSNotFound ? s : [s substringWithRange:NSMakeRange(a.location, NSMaxRange(e) - a.location)]; }
static NSString *nameOf(NSString *s) { [lock lock]; NSString *k = core(s), *n = names[k]; if (!n) { n = names[k] = [NSString stringWithFormat:@"unknown-%d", ++unknown]; [s writeToFile:[NSString stringWithFormat:@"%s-%@.metal", getenv("PASS_OUT"), n] atomically:NO encoding:NSUTF8StringEncoding error:nil]; } [lock unlock]; return n; }
static NSString *get(id o) { return o ? objc_getAssociatedObject(o, &key) ?: @"?" : @"-"; }
static NSString *function(id l, NSString *n) { return [n isEqual:@"main0"] ? get(l) : [NSString stringWithFormat:@"%@:%@", get(l), n]; }
static id put(id o, id v) { if (o) objc_setAssociatedObject(o, &key, v, OBJC_ASSOCIATION_RETAIN); return o; }
static NSString *both(MTLRenderPipelineDescriptor *q) { return [NSString stringWithFormat:@"%@ + %@", get(q.vertexFunction), get(q.fragmentFunction)]; }
#define NEW __attribute__((ns_returns_retained))
static NEW id (*oLib)(id, SEL, NSString *, id, NSError **); static NEW id lib(id d, SEL c, NSString *s, id o, NSError **e) { return put(oLib(d, c, s, o, e), nameOf(s)); }
static void (*oLibA)(id, SEL, NSString *, id, id); static void libA(id d, SEL c, NSString *s, id o, void (^h)(id, NSError *)) { NSString *n = nameOf(s); oLibA(d, c, s, o, ^(id l, NSError *e) { h(put(l, n), e); }); }
static NEW id (*oFun)(id, SEL, NSString *); static NEW id fun(id l, SEL c, NSString *n) { return put(oFun(l, c, n), function(l, n)); }
static NEW id (*oFunC)(id, SEL, NSString *, id, NSError **); static NEW id funC(id l, SEL c, NSString *n, id v, NSError **e) { return put(oFunC(l, c, n, v, e), function(l, n)); }
static void (*oFunA)(id, SEL, NSString *, id, id); static void funA(id l, SEL c, NSString *n, id v, void (^h)(id, NSError *)) { NSString *m = function(l, n); oFunA(l, c, n, v, ^(id f, NSError *e) { h(put(f, m), e); }); }
static NEW id (*oPipe)(id, SEL, id, NSError **); static NEW id pipe1(id d, SEL c, id q, NSError **e) { return put(oPipe(d, c, q, e), both(q)); }
static NEW id (*oPipeR)(id, SEL, id, NSUInteger, void *, NSError **); static NEW id pipeR(id d, SEL c, id q, NSUInteger o, void *r, NSError **e) { return put(oPipeR(d, c, q, o, r, e), both(q)); }
static void (*oPipeA)(id, SEL, id, id); static void pipeA(id d, SEL c, id q, void (^h)(id, NSError *)) { NSString *n = both(q); oPipeA(d, c, q, ^(id p, NSError *e) { h(put(p, n), e); }); }
static void (*oPipeRA)(id, SEL, id, NSUInteger, id); static void pipeRA(id d, SEL c, id q, NSUInteger o, void (^h)(id, id, NSError *)) { NSString *n = both(q); oPipeRA(d, c, q, o, ^(id p, id r, NSError *e) { h(put(p, n), r, e); }); }
static NEW id (*oComp)(id, SEL, id, NSError **); static NEW id comp(id d, SEL c, id f, NSError **e) { return put(oComp(d, c, f, e), get(f)); }
static void (*oCompA)(id, SEL, id, id); static void compA(id d, SEL c, id f, void (^h)(id, NSError *)) { NSString *n = get(f); oCompA(d, c, f, ^(id p, NSError *e) { h(put(p, n), e); }); }
static NEW id (*oCompD)(id, SEL, id, NSUInteger, void *, NSError **); static NEW id compD(id d, SEL c, MTLComputePipelineDescriptor *q, NSUInteger o, void *r, NSError **e) { return put(oCompD(d, c, q, o, r, e), get(q.computeFunction)); }
static void (*oCompDA)(id, SEL, id, NSUInteger, id); static void compDA(id d, SEL c, MTLComputePipelineDescriptor *q, NSUInteger o, void (^h)(id, id, NSError *)) { NSString *n = get(q.computeFunction); oCompDA(d, c, q, o, ^(id p, id r, NSError *e) { h(put(p, n), r, e); }); }

static id begin(id e, id commands, NSString *what) { Pass *p = [Pass new]; p.what = [NSString stringWithFormat:@"commands %p | %@", commands, what]; p.order = [NSMutableArray new]; p.uses = [NSCountedSet new]; return put(e, p); }
static NSString *target(id<MTLTexture> t) { return t ? [NSString stringWithFormat:@"%lux%lu format %lu samples %lu", t.width, t.height, (unsigned long)t.pixelFormat, t.sampleCount] : @"none"; }
static id (*oRender)(id, SEL, id); static id render(id b, SEL c, MTLRenderPassDescriptor *d) { NSMutableString *s = [NSMutableString stringWithString:@"render"]; for (int i = 0; i < 8; i++) if (d.colorAttachments[i].texture) [s appendFormat:@" | color %d: %@", i, target(d.colorAttachments[i].texture)]; if (d.depthAttachment.texture) [s appendFormat:@" | depth: %@", target(d.depthAttachment.texture)]; return begin(oRender(b, c, d), b, s); }
static id (*oCompute)(id, SEL); static id compute(id b, SEL c) { return begin(oCompute(b, c), b, @"compute"); }
static id (*oComputeT)(id, SEL, NSUInteger); static id computeT(id b, SEL c, NSUInteger t) { id e = oComputeT(b, c, t); return begin(e, b, @"compute"); }
static id (*oBlit)(id, SEL); static id blit(id b, SEL c) { return begin(oBlit(b, c), b, @"blit"); }
static void end(id e) { Pass *p = objc_getAssociatedObject(e, &key); if (![p isKindOfClass:Pass.class]) return; [lock lock]; fprintf(out, "%s\n", p.what.UTF8String); for (NSString *u in p.order) fprintf(out, "    %4lu x %s\n", [p.uses countForObject:u], u.UTF8String); fflush(out); [lock unlock]; objc_setAssociatedObject(e, &key, nil, OBJC_ASSOCIATION_RETAIN); }
static void (*oEndR)(id, SEL), (*oEndC)(id, SEL), (*oEndB)(id, SEL); static void endR(id e, SEL c) { end(e); oEndR(e, c); } static void endC(id e, SEL c) { end(e); oEndC(e, c); } static void endB(id e, SEL c) { end(e); oEndB(e, c); }
static void state(id e, id p) { Pass *s = objc_getAssociatedObject(e, &key); if ([s isKindOfClass:Pass.class]) s.now = get(p); }
static void (*oStateR)(id, SEL, id), (*oStateC)(id, SEL, id); static void stateR(id e, SEL c, id p) { state(e, p); oStateR(e, c, p); } static void stateC(id e, SEL c, id p) { state(e, p); oStateC(e, c, p); }
static void use(id e, NSString *how) { Pass *s = objc_getAssociatedObject(e, &key); if (![s isKindOfClass:Pass.class]) return; NSString *u = [NSString stringWithFormat:@"%@ | %@", how, s.now ?: @"-"]; if (![s.uses countForObject:u]) [s.order addObject:u]; [s.uses addObject:u]; }
static void (*oD1)(id, SEL, NSUInteger, NSUInteger, NSUInteger, id, NSUInteger, NSUInteger, NSInteger, NSUInteger); static void d1(id e, SEL c, NSUInteger p, NSUInteger n, NSUInteger t, id b, NSUInteger o, NSUInteger i, NSInteger v, NSUInteger f) { use(e, [NSString stringWithFormat:@"%lu indexes, %lu instances", n, i]); oD1(e, c, p, n, t, b, o, i, v, f); }
static void (*oD2)(id, SEL, NSUInteger, NSUInteger, NSUInteger, id, NSUInteger, NSUInteger); static void d2(id e, SEL c, NSUInteger p, NSUInteger n, NSUInteger t, id b, NSUInteger o, NSUInteger i) { use(e, [NSString stringWithFormat:@"%lu indexes, %lu instances", n, i]); oD2(e, c, p, n, t, b, o, i); }
static void (*oD3)(id, SEL, NSUInteger, NSUInteger, NSUInteger, NSUInteger, NSUInteger); static void d3(id e, SEL c, NSUInteger p, NSUInteger s, NSUInteger n, NSUInteger i, NSUInteger f) { use(e, [NSString stringWithFormat:@"%lu vertices, %lu instances", n, i]); oD3(e, c, p, s, n, i, f); }
static void (*oD4)(id, SEL, NSUInteger, NSUInteger, NSUInteger, NSUInteger); static void d4(id e, SEL c, NSUInteger p, NSUInteger s, NSUInteger n, NSUInteger i) { use(e, [NSString stringWithFormat:@"%lu vertices, %lu instances", n, i]); oD4(e, c, p, s, n, i); }
static void (*oG)(id, SEL, MTLSize, MTLSize); static void groups(id e, SEL c, MTLSize g, MTLSize t) { use(e, [NSString stringWithFormat:@"%lux%lux%lu groups of %lux%lux%lu", g.width, g.height, g.depth, t.width, t.height, t.depth]); oG(e, c, g, t); }
static void (*oGI)(id, SEL, id, NSUInteger, MTLSize); static void groupsI(id e, SEL c, id b, NSUInteger o, MTLSize t) { use(e, [NSString stringWithFormat:@"indirect groups of %lux%lux%lu", t.width, t.height, t.depth]); oGI(e, c, b, o, t); }
static void (*oPresent)(id, SEL, id); static void present(id b, SEL c, id d) { [lock lock]; fprintf(out, "==== present in commands %p\n", b); [lock unlock]; oPresent(b, c, d); }
__attribute__((constructor)) static void start(void) { @autoreleasepool {
    if (!getenv("PASS_MSL") || !getenv("PASS_OUT") || !(out = fopen(getenv("PASS_OUT"), "w"))) return;
    lock = [NSLock new]; names = [NSMutableDictionary new]; NSString *f = @(getenv("PASS_MSL"));
    for (NSString *n in [NSFileManager.defaultManager contentsOfDirectoryAtPath:f error:nil]) if ([n hasSuffix:@".metal"]) { NSString *s = [NSString stringWithContentsOfFile:[f stringByAppendingPathComponent:n] encoding:NSUTF8StringEncoding error:nil]; if (s) names[core(s)] = n.stringByDeletingPathExtension; }
    id<MTLDevice> gpu = MTLCopyAllDevices().firstObject; MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO]; t.usage = MTLTextureUsageRenderTarget; t.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *r = [MTLRenderPassDescriptor new]; r.colorAttachments[0].texture = [gpu newTextureWithDescriptor:t]; id<MTLCommandBuffer> b = [[gpu newCommandQueue] commandBuffer]; id<MTLLibrary> l = [gpu newLibraryWithSource:@"kernel void k() {}" options:nil error:nil]; Class k;
    id<MTLRenderCommandEncoder> er = [b renderCommandEncoderWithDescriptor:r]; [er endEncoding]; id<MTLComputeCommandEncoder> ec = [b computeCommandEncoder]; [ec endEncoding]; id<MTLBlitCommandEncoder> eb = [b blitCommandEncoder]; [eb endEncoding];
    #define HOOK(sel, new, old) { Method m = class_getInstanceMethod(k, @selector(sel)); if (!m) fprintf(stderr, "[passes] no %s\n", #sel); else { old = (void *)method_getImplementation(m); class_replaceMethod(k, @selector(sel), (IMP)new, method_getTypeEncoding(m)); } }
    k = object_getClass(gpu); HOOK(newLibraryWithSource:options:error:, lib, oLib) HOOK(newLibraryWithSource:options:completionHandler:, libA, oLibA) HOOK(newRenderPipelineStateWithDescriptor:error:, pipe1, oPipe) HOOK(newRenderPipelineStateWithDescriptor:options:reflection:error:, pipeR, oPipeR)
    HOOK(newRenderPipelineStateWithDescriptor:completionHandler:, pipeA, oPipeA) HOOK(newRenderPipelineStateWithDescriptor:options:completionHandler:, pipeRA, oPipeRA) HOOK(newComputePipelineStateWithFunction:error:, comp, oComp) HOOK(newComputePipelineStateWithFunction:completionHandler:, compA, oCompA)
    HOOK(newComputePipelineStateWithDescriptor:options:reflection:error:, compD, oCompD) HOOK(newComputePipelineStateWithDescriptor:options:completionHandler:, compDA, oCompDA)
    k = object_getClass(l); HOOK(newFunctionWithName:, fun, oFun) HOOK(newFunctionWithName:constantValues:error:, funC, oFunC) HOOK(newFunctionWithName:constantValues:completionHandler:, funA, oFunA)
    k = object_getClass(b); HOOK(renderCommandEncoderWithDescriptor:, render, oRender) HOOK(computeCommandEncoder, compute, oCompute) HOOK(computeCommandEncoderWithDispatchType:, computeT, oComputeT) HOOK(blitCommandEncoder, blit, oBlit) HOOK(presentDrawable:, present, oPresent)
    k = object_getClass(er); HOOK(endEncoding, endR, oEndR) HOOK(setRenderPipelineState:, stateR, oStateR) HOOK(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:, d1, oD1) HOOK(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:, d2, oD2)
    HOOK(drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:, d3, oD3) HOOK(drawPrimitives:vertexStart:vertexCount:instanceCount:, d4, oD4)
    k = object_getClass(ec); HOOK(endEncoding, endC, oEndC) HOOK(setComputePipelineState:, stateC, oStateC) HOOK(dispatchThreadgroups:threadsPerThreadgroup:, groups, oG) HOOK(dispatchThreadgroupsWithIndirectBuffer:indirectBufferOffset:threadsPerThreadgroup:, groupsI, oGI)
    k = object_getClass(eb); HOOK(endEncoding, endB, oEndB) } }
