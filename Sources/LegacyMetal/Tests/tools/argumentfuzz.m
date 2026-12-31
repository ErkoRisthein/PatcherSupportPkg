// argumentfuzz: random argument buffers, read by random kernels, vertex and fragment functions, compared with what the CPU put there.
// Argument buffers hold constants of several types, textures, buffers, arrays of both and pointers to (arrays of) other argument buffers, with ids in
// order or with gaps, beside textures and buffers bound directly at random places. Shaders only read, so that a fault shows as a wrong number.
// argumentfuzz <first seed> <last seed> [GPU name] [SHOW=1: print the shaders] [CHOICES=1: also choices between members, i153]
// [CHOICES=2: and what argument buffers that a variable picks refer to]
// [BUILD=1: only build them]
#import "../repro.h"

enum { kSide = 8, kThreads = kSide * kSide, kMaxTextures = 22, kMaxBuffers = 9 };  // a vertex function has 14 places for buffers here
typedef NS_ENUM(int, Kind) { kUint, kFloat, kUint3, kHalf, kFloat4, kTexture, kTextures, kBuffer, kBuffers, kSet, kSets, kKinds };
static const char *const kTypeNames[] = {"uint", "float", "uint3", "half", "float4", "texture2d<uint>", "texture2d<uint>", "constant uint *", "constant uint *"};

@interface Set : NSObject  // a struct type
@property NSString *name;
@property NSMutableArray *members;
@end
@implementation Set
@end
@interface Member : NSObject
@property Kind kind;
@property uint32_t number, count;  // its [[id]]; elements of an array
@property NSString *name;
@property Set *inner;
@end
@implementation Member
@end
@interface Content : NSObject  // an argument buffer: for each member a number, the numbers of an array, or Contents
@property Set *set;
@property NSMutableArray *values;
@end
@implementation Content
@end

static id<MTLDevice> device;
static NSMutableArray<id<MTLTexture>> *textures;  // number n holds n * 1000 + i
static NSMutableArray<id<MTLBuffer>> *buffers;    // number n holds n * 1000 + 500 + i
static NSMutableArray<id<MTLResource>> *argumentBuffers;
static NSMutableArray<Set *> *sets;
static uint32_t state, textureCount, bufferCount;

static uint32_t randomBelow(uint32_t limit) {
    state ^= state << 13, state ^= state >> 17, state ^= state << 5;
    return state % limit;
}
static BOOL isChance(uint32_t percent) { return randomBelow(100) < percent; }

// `copies`: how many Contents of this type there will be, each with textures and buffers of its own
static Set *randomSet(uint32_t depth, uint32_t copies) {
    Set *set = [Set new];
    set.name = [NSString stringWithFormat:@"Set%lu", sets.count], set.members = [NSMutableArray array];
    [sets addObject:set];
    const BOOL hasGaps = isChance(40);
    uint32_t next = hasGaps ? randomBelow(4) : 0;
    for (uint32_t m = 0, count = 1 + randomBelow(6); m < count; m++) {
        Member *member = [Member new];
        member.kind = (Kind)randomBelow(kKinds), member.count = 1;
        if (member.kind == kTextures) member.count = 1 + randomBelow(4);
        if (member.kind == kBuffers) member.count = 1 + randomBelow(3);
        if (member.kind == kSets) member.count = 2;
        const BOOL isTexture = member.kind == kTexture || member.kind == kTextures, isSet = member.kind == kSet || member.kind == kSets, isPointer = isSet || member.kind == kBuffer || member.kind == kBuffers;
        if (isTexture && textureCount + member.count * copies > kMaxTextures) member.kind = kUint, member.count = 1;
        else if (isPointer && (bufferCount + member.count * copies > kMaxBuffers || (isSet && !depth))) member.kind = kFloat, member.count = 1;
        else if (isTexture) textureCount += member.count * copies;
        else if (isPointer) bufferCount += member.count * copies;
        member.number = next, member.name = [NSString stringWithFormat:@"m%u", m];
        next += member.count + (hasGaps ? randomBelow(3) : 0);
        if (isSet && member.kind != kFloat) member.inner = randomSet(depth - 1, copies * member.count);
        [set.members addObject:member];
    }
    return set;
}
static NSString *declarationOf(Set *set) {
    NSMutableString *s = [NSMutableString stringWithFormat:@"struct %@ {", set.name];
    for (Member *m in set.members) {
        NSString *type = m.kind == kSet ? [NSString stringWithFormat:@"constant %@ *", m.inner.name] : m.kind == kSets ? [NSString stringWithFormat:@"array<constant %@ *, %u>", m.inner.name, m.count]
                         : m.kind == kBuffers ? [NSString stringWithFormat:@"array<constant uint *, %u>", m.count] : m.kind == kTextures ? [NSString stringWithFormat:@"array<texture2d<uint>, %u>", m.count] : @(kTypeNames[m.kind]);
        [s appendFormat:@" %@ %@ [[id(%u)]];", type, m.name, m.number];
    }
    [s appendString:@" };\n"];
    return s;
}

static id<MTLTexture> newTexture(void) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint width:kSide height:kSide mipmapped:NO];
    d.storageMode = MTLStorageModeManaged;
    uint32_t texels[kThreads];
    for (uint32_t i = 0; i < kThreads; i++) texels[i] = (uint32_t)textures.count * 1000 + i;
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    [texture replaceRegion:MTLRegionMake2D(0, 0, kSide, kSide) mipmapLevel:0 withBytes:texels bytesPerRow:kSide * 4];
    [textures addObject:texture];
    return texture;
}
static id<MTLBuffer> newBuffer(void) {
    id<MTLBuffer> buffer = [device newBufferWithLength:kThreads * 4 options:MTLResourceStorageModeShared];
    for (uint32_t i = 0; i < kThreads; i++) ((uint32_t *)buffer.contents)[i] = (uint32_t)buffers.count * 1000 + 500 + i;
    [buffers addObject:buffer];
    return buffer;
}
static void putConstant(void *place, Kind kind, uint32_t value) {
    if (kind == kUint) *(uint32_t *)place = value;
    else if (kind == kFloat) *(float *)place = value;
    else if (kind == kHalf) *(__fp16 *)place = (__fp16)value;
    else for (int k = 0; k < (kind == kUint3 ? 3 : 4); k++) kind == kUint3 ? (((uint32_t *)place)[k] = value + (uint32_t)k) : (void)(((float *)place)[k] = value + k);
}
static Content *newContent(Set *set, id<MTLArgumentEncoder> encoder, id<MTLBuffer> buffer, NSUInteger offset) {
    Content *content = [Content new];
    content.set = set, content.values = [NSMutableArray array];
    for (Member *m in set.members) {
        [encoder setArgumentBuffer:buffer offset:offset];
        NSMutableArray *elements = [NSMutableArray array];
        for (uint32_t e = 0; e < m.count; e++) {
            const NSUInteger index = m.number + e;
            if (m.kind == kTexture || m.kind == kTextures) {
                [elements addObject:@(textures.count)];
                [encoder setTexture:newTexture() atIndex:index];
            } else if (m.kind == kBuffer || m.kind == kBuffers) {
                [elements addObject:@(buffers.count)];
                [encoder setBuffer:newBuffer() offset:0 atIndex:index];
            } else if (m.kind == kSet || m.kind == kSets) {
                id<MTLArgumentEncoder> inner = [encoder newArgumentEncoderForBufferAtIndex:index];
                const NSUInteger start = randomBelow(3) * 256;
                id<MTLBuffer> innerBuffer = [device newBufferWithLength:start + inner.encodedLength options:MTLResourceStorageModeShared];
                [argumentBuffers addObject:innerBuffer];
                [elements addObject:newContent(m.inner, inner, innerBuffer, start)];
                [encoder setBuffer:innerBuffer offset:start atIndex:index];
            } else {
                const uint32_t value = 1 + randomBelow(1000);
                [elements addObject:@(value)];
                putConstant([encoder constantDataAtIndex:index], m.kind, value);
            }
        }
        [content.values addObject:elements];
    }
    return content;
}

typedef uint32_t (^Value)(uint32_t i);
static const uint32_t kPick = 1;  // what the shaders' `pick` holds
static Value addTo(Value value, uint32_t more) { return ^(uint32_t i) { return value(i) + more; }; }
static Value element(NSArray *numbers, uint32_t scale, int how, uint32_t fixed) {  // how: a fixed element, one that a constant picks, one for each thread
    return ^(uint32_t i) { return [numbers[how == 0 ? fixed : how == 1 ? kPick % numbers.count : i % numbers.count] unsignedIntValue] * scale + i; };
}
static NSString *placeIn(uint32_t count, int how, uint32_t fixed) {
    return how == 0 ? [NSString stringWithFormat:@"%u", fixed] : how == 1 ? [NSString stringWithFormat:@"pick %% %u", count] : [NSString stringWithFormat:@"i %% %u", count];
}
static NSString *constantRead(Member *m, NSString *name, uint32_t lane) {
    if (m.kind == kUint3 || m.kind == kFloat4) return [NSString stringWithFormat:@"uint(%@[%u])", name, lane];
    return m.kind == kUint ? name : [NSString stringWithFormat:@"uint(%@)", name];
}
static NSString *const kTexelRead = @".read(uint2(i % 8, i / 8)).x", *const kNumberRead = @"[i]";
static NSString *randomRead(Content *content, NSString *way, Value *value) {  // a member read through `way` ("a->", "a.")
    const NSUInteger k = randomBelow((uint32_t)content.set.members.count);
    Member *m = content.set.members[k];
    NSArray *held = content.values[k];
    NSString *name = [way stringByAppendingString:m.name];
    const uint32_t e = randomBelow(m.count), lane = randomBelow(m.kind == kUint3 ? 3 : 4);
    const int how = (int)randomBelow(3);
    if (m.kind == kSet) return randomRead(held[0], [name stringByAppendingString:@"->"], value);
    const NSUInteger picked = m.kind == kSets ? randomBelow((uint32_t)m.inner.members.count) : 0;
    Member *constant = m.kind == kSets ? m.inner.members[picked] : nil;
    if (constant && constant.kind >= kTexture && constant.kind <= kBuffers && how && getenv("CHOICES") && atoi(getenv("CHOICES")) > 1) {
        const BOOL isTexture = constant.kind == kTexture || constant.kind == kTextures, isList = constant.kind == kTextures || constant.kind == kBuffers;
        const uint32_t place = randomBelow(constant.count);
        const int howInside = isList ? (int)randomBelow(3) : 0;
        Value first = element(((Content *)held[0]).values[picked], 1000, howInside, place), second = element(((Content *)held[1]).values[picked], 1000, howInside, place);
        *value = addTo(^(uint32_t i) { return ((how == 1 ? kPick : i % 2) ? second : first)(i); }, isTexture ? 0 : 500);
        NSString *inside = isList ? [NSString stringWithFormat:@"[%@]", placeIn(constant.count, howInside, place)] : @"";
        return [name stringByAppendingFormat:@"[%@]->%@%@%@", placeIn(2, how, 0), constant.name, inside, isTexture ? kTexelRead : kNumberRead];
    }
    if (constant && constant.kind < kTexture && how) {
        const uint32_t innerLane = randomBelow(constant.kind == kUint3 ? 3 : 4), more = constant.kind == kUint3 || constant.kind == kFloat4 ? innerLane : 0;
        *value = ^(uint32_t i) { return [((Content *)held[how == 1 ? kPick : i % 2]).values[picked][0] unsignedIntValue] + more; };
        return constantRead(constant, [name stringByAppendingFormat:@"[%@]->%@", placeIn(2, how, 0), constant.name], innerLane);
    }
    if (m.kind == kSets) return randomRead(held[e], [name stringByAppendingFormat:@"[%u]->", e], value);
    if (m.kind == kBuffer) return *value = addTo(element(held, 1000, 0, 0), 500), [name stringByAppendingString:@"[i]"];
    if (m.kind == kBuffers) return *value = addTo(element(held, 1000, how, e), 500), [name stringByAppendingFormat:@"[%@][i]", placeIn(m.count, how, e)];
    if (m.kind == kTexture) return *value = element(held, 1000, 0, 0), [name stringByAppendingString:@".read(uint2(i % 8, i / 8)).x"];
    if (m.kind == kTextures) return *value = element(held, 1000, how, e), [name stringByAppendingFormat:@"[%@].read(uint2(i %% 8, i / 8)).x", placeIn(m.count, how, e)];
    const uint32_t number = [held[0] unsignedIntValue], more = m.kind == kUint3 || m.kind == kFloat4 ? lane : 0;
    *value = ^(uint32_t i) { return number + more; };
    return constantRead(m, name, lane);
}

typedef struct { NSString *condition; BOOL (^holds)(uint32_t i); } Condition;
static Condition randomCondition(void) {
    const uint32_t bit = 1u << randomBelow(4), limit = randomBelow(kThreads);
    switch (randomBelow(4)) {
        case 0: return (Condition){@"pick & 1", ^BOOL(uint32_t i) { return kPick & 1; }};
        case 1: return (Condition){[NSString stringWithFormat:@"i < %u", limit], ^BOOL(uint32_t i) { return i < limit; }};
        default: return (Condition){[NSString stringWithFormat:@"i & %u", bit], ^BOOL(uint32_t i) { return (i & bit) != 0; }};
    }
}
// Two or three textures, or buffers, that threads choose from before they read: statements for `r`, or nil if the argument buffers have no such members
static NSString *randomChoice(Content *__strong *contents, uint32_t count, uint32_t number, Value *value) {
    NSString *const read = isChance(65) ? kTexelRead : kNumberRead;
    NSMutableArray<NSString *> *members = [NSMutableArray array];
    NSMutableArray<Value> *held = [NSMutableArray array];
    const NSUInteger wanted = 2 + isChance(35);
    for (int k = 0; k < 60 && members.count < wanted; k++) {
        const uint32_t a = randomBelow(count);
        Value found = nil;
        NSString *text = randomRead(contents[a], [NSString stringWithFormat:@"a%u.", a], &found);
        if (![text hasSuffix:read]) continue;
        [members addObject:[text substringToIndex:text.length - read.length]], [held addObject:found];
    }
    if (members.count < wanted) return nil;
    const Condition first = randomCondition(), second = randomCondition();
    BOOL (^isFirst)(uint32_t) = first.holds, (^isSecond)(uint32_t) = second.holds;
    Value one = held[0], two = held[1], three = held.lastObject;
    *value = ^(uint32_t i) { return isFirst(i) ? one(i) : wanted == 2 || isSecond(i) ? two(i) : three(i); };
    NSString *name = [NSString stringWithFormat:@"c%u", number], *type = read == kTexelRead ? @"texture2d<uint>" : @"constant uint *";
    NSString *note = isChance(40) ? [NSString stringWithFormat:@"out[i + %d] = %u; ", kThreads, number] : @"";
    NSString *rest = wanted == 2 ? [NSString stringWithFormat:@"%@ = %@;", name, members[1]]
                     : isChance(50) ? [NSString stringWithFormat:@"%@ = %@ ? %@ : %@;", name, second.condition, members[1], members[2]]
                     : [NSString stringWithFormat:@"if (%@) %@ = %@; else %@ = %@;", second.condition, name, members[1], name, members[2]];
    NSString *choice = wanted == 2 && isChance(50) ? [NSString stringWithFormat:@"%@ %@ = %@ ? %@ : %@;", type, name, first.condition, members[0], members[1]]
                       : isChance(50) ? [NSString stringWithFormat:@"%@ %@; if (%@) { %@%@ = %@; } else { %@ }", type, name, first.condition, note, name, members[0], rest]
                       : [NSString stringWithFormat:@"%@ %@ = %@; if (!(%@)) { %@%@ }", type, name, members[0], first.condition, note, rest];
    return [NSString stringWithFormat:@"    %@\n    r = r * 7 + %@%@;\n", choice, name, read];
}

typedef struct { uint32_t argument[2], count, texture, buffer, out, pick; } Places;  // indices of what the function is given directly
static uint32_t freePlace(uint32_t *taken, uint32_t limit) {
    uint32_t place;
    do place = randomBelow(limit); while (*taken >> place & 1);
    *taken |= 1u << place;
    return place;
}
static void bind(id encoder, int stage, id<MTLBuffer> buffer, NSUInteger index) {
    if (stage == 0) [encoder setBuffer:buffer offset:0 atIndex:index];
    else if (stage == 1) [encoder setFragmentBuffer:buffer offset:0 atIndex:index];
    else [encoder setVertexBuffer:buffer offset:0 atIndex:index];
}

static int runSeed(uint32_t seed) {  // the number of wrong threads, or -1
    state = seed * 2654435761u + 1;
    textures = [NSMutableArray array], buffers = [NSMutableArray array], argumentBuffers = [NSMutableArray array], sets = [NSMutableArray array];
    textureCount = bufferCount = 0;
    const int stage = (int)randomBelow(3);
    Places at = {.count = 1 + isChance(35)};
    uint32_t takenBuffers = 0, takenTextures = 0;
    const uint32_t bufferPlaces = stage == 2 ? 17 : 31;  // a vertex function's above 16 are for what its argument buffers hold
    for (uint32_t a = 0; a < at.count; a++) at.argument[a] = freePlace(&takenBuffers, bufferPlaces);
    at.out = freePlace(&takenBuffers, bufferPlaces), at.pick = freePlace(&takenBuffers, bufferPlaces), at.buffer = freePlace(&takenBuffers, bufferPlaces), at.texture = freePlace(&takenTextures, 31);
    Set *roots[2];
    for (uint32_t a = 0; a < at.count; a++) roots[a] = randomSet(3, 1);
    NSMutableString *types = [NSMutableString string], *arguments = [NSMutableString string];
    for (Set *set in sets.reverseObjectEnumerator) [types appendString:declarationOf(set)];
    for (uint32_t a = 0; a < at.count; a++) [arguments appendFormat:@"constant %@ &a%u [[buffer(%u)]], ", roots[a].name, a, at.argument[a]];
    [arguments appendFormat:@"device uint *out [[buffer(%u)]], constant uint &pick [[buffer(%u)]], constant uint *direct [[buffer(%u)]], texture2d<uint> own [[texture(%u)]]", at.out, at.pick, at.buffer, at.texture];
    // Encoders need the function, the shader's reads need the contents: a first library holds the types only
    NSString *head = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n%@", reproUniqueComment(), types];
    NSError *error = nil;
    NSMutableString *probe = [head mutableCopy];
    for (uint32_t a = 0; a < at.count; a++) [probe appendFormat:@"kernel void probe%u(constant %@ &a [[buffer(0)]]) {}\n", a, roots[a].name];
    id<MTLLibrary> typesOnly = [device newLibraryWithSource:probe options:nil error:&error];
    if (!typesOnly) return printf("%u: %s\n", seed, error.localizedDescription.UTF8String), -1;
    Content *contents[2];
    id<MTLBuffer> rootBuffers[2];
    for (uint32_t a = 0; a < at.count; a++) {
        id<MTLArgumentEncoder> encoder = [[typesOnly newFunctionWithName:[NSString stringWithFormat:@"probe%u", a]] newArgumentEncoderWithBufferIndex:0];
        rootBuffers[a] = [device newBufferWithLength:encoder.encodedLength options:MTLResourceStorageModeShared];
        contents[a] = newContent(roots[a], encoder, rootBuffers[a], 0);
    }
    id<MTLTexture> own = newTexture();
    id<MTLBuffer> direct = newBuffer();
    const uint32_t ownNumber = (uint32_t)textures.count - 1, directNumber = (uint32_t)buffers.count - 1;
    NSMutableString *reads = [NSMutableString string];
    NSMutableArray<Value> *values = [NSMutableArray array];
    for (uint32_t r = 0, count = 2 + randomBelow(6); r < count; r++) {
        Value value = nil;
        NSString *choice = getenv("CHOICES") && isChance(60) ? randomChoice(contents, at.count, r, &value) : nil;
        if (choice) {
            [reads appendString:choice], [values addObject:value];
            continue;
        }
        const uint32_t a = randomBelow(at.count);
        [reads appendFormat:@"    r = r * 7 + %@;\n", randomRead(contents[a], [NSString stringWithFormat:@"a%u.", a], &value)];
        [values addObject:value];
    }
    if (isChance(50)) [reads appendString:@"    r = r * 7 + own.read(uint2(i % 8, i / 8)).x + direct[i];\n"], [values addObject:^(uint32_t i) { return ownNumber * 1000 + i + directNumber * 1000 + 500 + i; }];
    NSString *format = stage == 0 ? @"kernel void run(uint i [[thread_position_in_grid]], %@) {\n    uint r = 0;\n%@    out[i] = r;\n}\n"
                       : stage == 1 ? @"fragment float4 run(float4 p [[position]], %@) {\n    const uint i = uint(p.y) * 8 + uint(p.x);\n    uint r = 0;\n%@    out[i] = r;\n    return 1;\n}\n"
                       : @"struct Out { float4 p [[position]]; float size [[point_size]]; };\nvertex Out run(uint i [[vertex_id]], %@) {\n    uint r = 0;\n%@    out[i] = r;\n    return {float4(0), 1};\n}\n";
    NSString *source = [NSString stringWithFormat:@"%@%@vertex float4 whole(uint i [[vertex_id]]) { return float4(float(i & 1) * 4 - 1, float(i >> 1) * 4 - 1, 0, 1); }\nfragment float4 white() { return 1; }\n", head,
                                                  [NSString stringWithFormat:format, arguments, reads]];
    if (getenv("SHOW")) printf("%s\n", source.UTF8String);
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
    if (!library) return printf("%u: %s\n", seed, error.localizedDescription.UTF8String), -1;
    id<MTLFunction> function = [library newFunctionWithName:@"run"];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if (stage) d.vertexFunction = stage == 2 ? function : [library newFunctionWithName:@"whole"], d.fragmentFunction = stage == 2 ? [library newFunctionWithName:@"white"] : function;
    id pipeline = stage ? [device newRenderPipelineStateWithDescriptor:d error:&error] : (id)[device newComputePipelineStateWithFunction:function error:&error];
    if (!pipeline) return printf("%u: not built: %s\n", seed, error.localizedDescription.UTF8String), -1;
    if (getenv("BUILD")) return printf("%u built\n", seed), 0;
    id<MTLBuffer> out = [device newBufferWithLength:2 * kThreads * 4 options:MTLResourceStorageModeShared], pick = [device newBufferWithBytes:&kPick length:4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [[device newCommandQueue] commandBuffer];
    id encoder;
    if (stage) {
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:kSide height:kSide mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget, t.storageMode = MTLStorageModePrivate;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = [device newTextureWithDescriptor:t], pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        encoder = [commands renderCommandEncoderWithDescriptor:pass];
        [encoder setRenderPipelineState:pipeline];
        if (stage == 1) [encoder setFragmentTexture:own atIndex:at.texture];
        else [encoder setVertexTexture:own atIndex:at.texture];
    } else {
        encoder = [commands computeCommandEncoder];
        [encoder setComputePipelineState:pipeline], [(id<MTLComputeCommandEncoder>)encoder setTexture:own atIndex:at.texture];
    }
    for (uint32_t a = 0; a < at.count; a++) bind(encoder, stage, rootBuffers[a], at.argument[a]);
    bind(encoder, stage, out, at.out), bind(encoder, stage, pick, at.pick), bind(encoder, stage, direct, at.buffer);
    for (NSArray<id<MTLResource>> *list in @[textures, buffers, argumentBuffers])
        for (id<MTLResource> r in list) [encoder useResource:r usage:MTLResourceUsageRead];
    if (stage) [encoder drawPrimitives:stage == 2 ? MTLPrimitiveTypePoint : MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:stage == 2 ? kThreads : 3];
    else [encoder dispatchThreads:MTLSizeMake(kThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    [encoder endEncoding];
    reproRun(commands);
    int wrong = 0;
    for (uint32_t i = 0; i < kThreads; i++) {
        uint32_t wanted = 0;
        for (Value value in values) wanted = wanted * 7 + value(i);
        wrong += ((const uint32_t *)out.contents)[i] != wanted;
    }
    printf("%u %s, %lu set(s), %u texture(s), %u buffer(s): %s", seed, stage == 0 ? "kernel" : stage == 1 ? "fragment" : "vertex", sets.count, textureCount, bufferCount, wrong ? "WRONG" : "right\n");
    if (wrong) printf(" (%d of %d)\n", wrong, kThreads);
    if (wrong && getenv("SHOW"))
        for (uint32_t i = 0; i < 4; i++) {
            uint32_t wanted = 0;
            for (Value value in values) wanted = wanted * 7 + value(i);
            printf("  thread %u: %u, not %u\n", i, ((const uint32_t *)out.contents)[i], wanted);
        }
    return wrong;
}

int main(int argc, char **argv) {
    if (argc < 3) return printf("argumentfuzz <first seed> <last seed> [GPU name]\n"), 64;
    char *name[] = {argv[0], argc > 3 ? argv[3] : NULL, NULL};
    device = reproDevice(argc > 3 ? 2 : 1, name, "Intel");
    if (!device) return printf("no such GPU\n"), 77;
    int faults = 0, count = 0;
    setvbuf(stdout, NULL, _IOLBF, 0);  // nothing is lost if a seed ends the process
    for (uint32_t seed = (uint32_t)atoi(argv[1]); seed <= (uint32_t)atoi(argv[2]); seed++, count++) @autoreleasepool { faults += runSeed(seed) != 0; }
    printf("%d seeds, %d wrong or not built\n", count, faults);
    return faults != 0;
}
