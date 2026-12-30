// n83-kepler-narrow-join: where branches join, the plugin makes a 16-bit value out of extended 8/16-bit values and
// constants; its copies write half a register and the code after them takes the other half for 0, so a division read
// whatever the register had held. Fix: GeForceAIRCompat NVAIR_NARROW_JOIN_FIX. Checks: a reduced fuzz fragment function
// (seed 3927), one pixel per thread, against cpuref.py, after draws that leave ones in the registers; and 6 shaders in
// which several cases of a switch jump to the same join, as a kernel and as a fragment function, against the same code on
// the CPU (each join needs one value for them, or the compiler aborts). Argument: GPU name (default: NVIDIA).
#import "repro.h"

// C and Metal: CASE(name, body), s, c and h loaded from 8- and 16-bit buffers, r the result
#define SWITCHES \
    CASE(large, uint r = s; switch (x & 7u) { case 1: r = 5u; break; case 2: case 3: break; case 4: r = 70000u; break; default: r = s + 1u; break; } r = r / d;) \
    CASE(five, uint r = s; switch (x & 15u) { case 1: r = 5u; break; case 2: case 3: case 6: case 9: case 12: break; case 4: r = 7u; break; case 5: r = 11u; break; default: r = 3u; break; } r = r / d;) \
    CASE(negative, uint r = uint(int(h)); switch (x & 7u) { case 1: r = 5u; break; case 2: case 3: case 5: break; case 4: r = 9u; break; default: r = 1u; break; } r = r % d;) \
    CASE(two, uint r = c; uint q = s; switch (x & 7u) { case 1: r = 5u; q = 2u; break; case 2: case 3: case 6: break; case 4: r = 200u; break; default: q = 40000u; break; } r = r / d + q % d;) \
    CASE(mixed, uint r = s; switch (x % 11u) { case 0: r = y; break; case 2: case 3: case 7: case 8: break; case 4: r = y / 3u; break; case 5: r = c; break; default: r = s; break; } r = r / d;) \
    CASE(loop, uint r = 0u; for (uint n = 0u; n < (x & 3u) + 1u; n++) { uint t = s; switch ((x >> n) & 7u) { case 1: t = 5u; break; case 2: case 3: case 6: break; case 4: t = y; break; default: t = 12u; break; } r += t / (d + n); })
typedef uint32_t uint;
#define uint(value) ((uint32_t)(value))
#define int(value) ((int)(value))
#define CASE(name, ...) static uint name(uint16_t s, uint8_t c, int16_t h, uint x, uint y, uint d) { (void)c, (void)h, (void)y; __VA_ARGS__ return r; }
SWITCHES
#undef CASE
#undef uint
#undef int
#define CASE(name, ...) {#name, #__VA_ARGS__, name},
static const struct { const char *name, *body; uint (*want)(uint16_t s, uint8_t c, int16_t h, uint x, uint y, uint d); } kSwitches[] = {SWITCHES};
#undef CASE

static NSString *const src = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "vertex float4 vfull(uint vid [[vertex_id]]) { float2 q = float2((vid << 1) & 2, vid & 2); return float4(q * 2.0 - 1.0, 0.0, 1.0); }\n"
    // 48 registers that hold ones for the whole loop
    "fragment float4 ones(float4 pos [[position]], device const uint4 *in [[buffer(0)]]) {\n"
    "    uint i = uint(pos.x);\n"
    "    uint4 a0 = in[(i + 0u) & 63u];\n"
    "    uint4 a1 = in[(i + 1u) & 63u];\n"
    "    uint4 a2 = in[(i + 2u) & 63u];\n"
    "    uint4 a3 = in[(i + 3u) & 63u];\n"
    "    uint4 a4 = in[(i + 4u) & 63u];\n"
    "    uint4 a5 = in[(i + 5u) & 63u];\n"
    "    uint4 a6 = in[(i + 6u) & 63u];\n"
    "    uint4 a7 = in[(i + 7u) & 63u];\n"
    "    uint4 a8 = in[(i + 8u) & 63u];\n"
    "    uint4 a9 = in[(i + 9u) & 63u];\n"
    "    uint4 a10 = in[(i + 10u) & 63u];\n"
    "    uint4 a11 = in[(i + 11u) & 63u];\n"
    "    for (uint n = 0; n < (in[0].x & 15u); n++) {\n"
    "        a0 = a0.yzwx & a1;\n"
    "        a1 = a1.yzwx & a2;\n"
    "        a2 = a2.yzwx & a3;\n"
    "        a3 = a3.yzwx & a4;\n"
    "        a4 = a4.yzwx & a5;\n"
    "        a5 = a5.yzwx & a6;\n"
    "        a6 = a6.yzwx & a7;\n"
    "        a7 = a7.yzwx & a8;\n"
    "        a8 = a8.yzwx & a9;\n"
    "        a9 = a9.yzwx & a10;\n"
    "        a10 = a10.yzwx & a11;\n"
    "        a11 = a11.yzwx & a0;\n"
    "    }\n"
    "    return float4((a0 & a1 & a2 & a3 & a4 & a5 & a6 & a7 & a8 & a9 & a10 & a11) & 1u);\n"
    "}\n"
    "static uint vf(uchar2 v) { return (uint(v.x) * 1u) ^ (uint(v.y) * 257u); }\n"
    "static uint vf(uchar3 v) { return (uint(v.x) * 1u) ^ (uint(v.y) * 257u) ^ (uint(v.z) * 65599u); }\n"
    "static uint vf(uchar4 v) { return (uint(v.x) * 1u) ^ (uint(v.y) * 257u) ^ (uint(v.z) * 65599u) ^ (uint(v.w) * 16777619u); }\n"
    "static uint vf(char2 v) { return (uint(v.x) * 1u) ^ (uint(v.y) * 257u); }\n"
    "static uint vf(char3 v) { return (uint(v.x) * 1u) ^ (uint(v.y) * 257u) ^ (uint(v.z) * 65599u); }\n"
    "static uint vf(char4 v) { return (uint(v.x) * 1u) ^ (uint(v.y) * 257u) ^ (uint(v.z) * 65599u) ^ (uint(v.w) * 16777619u); }\n"
    "static uint vf(ushort2 v) { return (uint(v.x) * 1u) ^ (uint(v.y) * 257u); }\n"
    "static uint vf(ushort3 v) { return (uint(v.x) * 1u) ^ (uint(v.y) * 257u) ^ (uint(v.z) * 65599u); }\n"
    "static uint vf(ushort4 v) { return (uint(v.x) * 1u) ^ (uint(v.y) * 257u) ^ (uint(v.z) * 65599u) ^ (uint(v.w) * 16777619u); }\n"
    "static uint vf(short2 v) { return (uint(v.x) * 1u) ^ (uint(v.y) * 257u); }\n"
    "static uint vf(short3 v) { return (uint(v.x) * 1u) ^ (uint(v.y) * 257u) ^ (uint(v.z) * 65599u); }\n"
    "fragment float4 k(float4 pos [[position]], device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]]) {\n"
    "    uint t = uint(pos.x);\n"
    "    uint p[8];\n"
    "    for (uint j = 0; j < 8u; j++) p[j] = in[(t * 4u + (j & 3u))] + j;\n"
    "    uchar pc[8];\n"
    "    for (uint j = 0; j < 8u; j++) pc[j] = uchar(in[(t * 4u + (j & 3u))] >> j);\n"
    "    uint v0 = in[(t * 4u + 0u)] * 1u + t;\n"
    "    uint v1 = in[(t * 4u + 1u)] * 3u + t;\n"
    "    uint v2 = in[(t * 4u + 2u)] * 5u + t;\n"
    "    uint v3 = in[(t * 4u + 3u)] * 7u + t;\n"
    "    uint v4 = in[(t * 4u + 0u)] * 9u + t;\n"
    "    uint v5 = in[(t * 4u + 1u)] * 11u + t;\n"
    "    v1 = (uint)((ushort)(vf((ushort3((ushort)(16260), (ushort)(41220), (ushort)(18983))))));\n"
    "    if (((465224038u % ((~(v4 ^ t)) | 1u))) != (v5 ^ t)) {\n"
    "        switch ((vf((as_type<ushort2>((char4((char)(insert_bits(2024945189u, 1668912220u, (uint)(178u & 15u), (uint)(3644450912u & 15u))), (char)((uint)(-(int)(v4 & 0x7fffffffu))), (char)((uint)((ushort)(696960769u) >> (v0 & 7u))), (char)((uint)(-(int)(v5 & 0x7fffffffu)))) & char4((char)(7), (char)(-126), (char)(-107), (char)(78))))))) & 3u) {\n"
    "        case 0u: {\n"
    "            v1 = (uint)((int)((uint)((ushort)((uint)((uchar)(in[(t * 4u + 2u)]) >> (45u & 7u))) / (ushort)(insert_bits(in[(t * 4u + 0u)], v4, (uint)(v3 & 15u), (uint)((v0 ^ t) & 15u)) | 1u))) % (int)(((uint)((bool)(insert_bits(638490439u, 65535u, (uint)(in[(t * 4u + 1u)] & 15u), (uint)(in[(t * 4u + 1u)] & 15u)) & (uint)((int)(76u) % (int)((32u | 1u) & 0x7fffffffu)))) | 1u) & 0x7fffffffu));\n"
    "            break; }\n"
    "        case 1u: {\n"
    "            v2 = hadd(((in[(t * 4u + 0u)] >> (2897274489u & 31u)) | (uint)((ushort)(v4) + (ushort)(v4))), ((int)(insert_bits(in[(t * 4u + 0u)], v0, (uint)(v4 & 15u), (uint)(v5 & 15u))) < (int)(madsat(v3, v4, in[(t * 4u + 3u)])) ? (uint)((bool)(v0 & (v2 ^ t))) : (uint)((int)(in[(t * 4u + 0u)]) >> (int)(81u & 31u))));\n"
    "            break; }\n"
    "        default: {\n"
    "            v4 = extract_bits((uint)(pc[(((v3 ^ t) << (188u & 31u))) & 7u]), (uint)(((ushort)((v3 >> (226u & 31u))) >= (ushort)((v1 ^ t)) ? ctz(v0) : rotate(13u, v2)) & 15u), (uint)(7u));\n"
    "            break; }\n"
    "        }\n"
    "        v0 ^= p[(subsat(((uint)((int)((char)(3543579182u))) ^ (v0 ^ t)), mulhi(256u, 37u))) & 7u];\n"
    "    } else {\n"
    "    }\n"
    "    v4 -= (uint)((short)((v1 ^ t)));\n"
    "    v5 = (uint)((ushort)(clz((uint)((bool)(in[(t * 4u + 2u)] & in[(t * 4u + 1u)])))) ^ (ushort)((uint)((ushort)(rhadd(v0, v0)) - (ushort)(hadd((v4 ^ t), 256u)))));\n"
    "    v0 ^= (uint)(max((int)((uint)(min((int)((uint)((int)(217u) / (int)(((v4 ^ t) | 1u) & 0x7fffffffu))), (int)(((65535u & 1u) != 0u ? (v5 ^ t) : v3))))), (int)(((v3 ^ t) > (v1 ^ t) ? max(246u, in[(t * 4u + 1u)]) : ((int)(in[(t * 4u + 2u)]) <= (int)(in[(t * 4u + 2u)]) ? in[(t * 4u + 0u)] : in[(t * 4u + 0u)])))));\n"
    "    v1 = max3(in[(t * 4u + 0u)], rotate(absdiff(v0, 31u), madhi(v0, v0, (v0 ^ t))), (uint)((ushort)((uint)(max((int)(v2), (int)(v3))))));\n"
    "    for (uint i0 = 0; i0 < 2u; i0++) {\n"
    "        v2 += i0 * 7u;\n"
    "        pc[((uint)((int)((short)((256u << (v0 & 31u))) >> (((v5 % (v3 | 1u))) & 15u)))) & 7u] = (uchar)(vf((as_type<short2>(rotate(v2, in[(t * 4u + 3u)])))));\n"
    "    }\n"
    "    out[t * 8u + 0u] = v0;\n"
    "    out[t * 8u + 1u] = v1;\n"
    "    out[t * 8u + 2u] = v2;\n"
    "    out[t * 8u + 3u] = v3;\n"
    "    out[t * 8u + 4u] = v4;\n"
    "    out[t * 8u + 5u] = v5;\n"
    "    out[t * 8u + 6u] = p[0] ^ p[1] ^ p[2] ^ p[3] ^ p[4] ^ p[5] ^ p[6] ^ p[7] ^ (uint(pc[0]) | (uint(pc[1]) << 8u) | (uint(pc[2]) << 16u) | (uint(pc[3]) << 24u)) ^ (uint(pc[4]) * 3u + uint(pc[5]) * 5u + uint(pc[6]) * 7u + uint(pc[7]) * 11u);\n"
    "    out[t * 8u + 7u] = 0u;\n"
    "    return float4(0.0);\n"
    "}\n";

// FNV-1a of each thread's 8 words (bytes in little-endian order), from cpuref.py's output for this function and input seed 1
static const uint32_t want[256] = {
    0x874001a3u, 0x9f285f4au, 0x2cbc7a71u, 0x78751ed7u, 0xa6321acau, 0x5ebc5235u, 0x2070738fu, 0x1ff3330bu,
    0x923eefdbu, 0xdd8cf065u, 0xe5d215ecu, 0x4344fb0bu, 0xfcf4fb08u, 0xb9f7aaa8u, 0x1b407403u, 0x2a5172b0u,
    0x7257a2ffu, 0x9ac3de21u, 0x96265d0fu, 0x36f1d716u, 0xb72466e0u, 0x4a5f75b5u, 0x63e9738cu, 0xd8599fabu,
    0x3d5bc05bu, 0x0b50865fu, 0xb906eea4u, 0x4b1269d4u, 0x8800de68u, 0x300e834du, 0x1f3de56fu, 0x08ed9dfau,
    0x90694eb5u, 0x1f0a0e96u, 0x10762013u, 0x4e53b82bu, 0x13af3498u, 0xf59a042eu, 0xf5b63481u, 0x1a26c1b5u,
    0x675b4965u, 0x92bd1e81u, 0x8aca4e21u, 0x948901d9u, 0x06f7db99u, 0x3d06558cu, 0xf725d0a4u, 0x13904953u,
    0xfe45823bu, 0xe03ab9ffu, 0x99818609u, 0xed06703au, 0xbd3864a3u, 0xe71683c9u, 0x4234a5f5u, 0x97253b3du,
    0x602a0a8du, 0x1fb996d7u, 0x4f6c34e0u, 0xdbc5eb8au, 0x8ec3625eu, 0x00794a46u, 0x861c33efu, 0xe298ec2fu,
    0xa585e4d5u, 0x306bec2bu, 0xb8d9030fu, 0x8ee496ecu, 0x94f6438bu, 0xeb3ee529u, 0x31b858cau, 0xa294ca68u,
    0x27d62f0cu, 0x4a31978eu, 0xd73e7b11u, 0xcd7196c3u, 0xdbe23af4u, 0x4c2d1256u, 0xa49b23c2u, 0x999604f4u,
    0xb0729cddu, 0xef38f90du, 0x4477e33au, 0x6efc3717u, 0x9ee1a683u, 0xbeeaf485u, 0xe16c685bu, 0xb56078fcu,
    0xf6d8b7dau, 0x40250631u, 0x2e80485fu, 0xf8275c8bu, 0x974fdf0fu, 0xa32ebfc5u, 0x30b36856u, 0x36dd925fu,
    0xafd6383fu, 0x1e8d0760u, 0x111e3e7cu, 0x82068248u, 0x58d4e7f7u, 0xd30f1145u, 0x8bb0f132u, 0x43878693u,
    0x441c3e38u, 0x05a3645eu, 0x3bfca064u, 0xd9721c3cu, 0x28016c18u, 0x27f61580u, 0x6bd32eb3u, 0x96cac6e6u,
    0xa810a5f1u, 0xdb13d555u, 0x55a1bf96u, 0xec063bceu, 0x1dd76194u, 0x44ea6272u, 0x47b8648bu, 0x2deee268u,
    0x443be9c3u, 0x23cc751fu, 0x23909b0du, 0x07838ffdu, 0xe02833c5u, 0x7663d374u, 0xe234cf90u, 0x829bed39u,
    0x577df114u, 0xbde9ea46u, 0x09b41278u, 0x330dcd7au, 0x8e132d8cu, 0x8f22f2d8u, 0x615534b2u, 0x7ced5372u,
    0x3c8b6a69u, 0x447ad1d7u, 0x3688774fu, 0xf0065935u, 0xd9a041ebu, 0xdd557295u, 0xb58bc6c2u, 0x7e34d92cu,
    0x17c8b941u, 0x52fa74f5u, 0x90ec56ebu, 0x9b638f6du, 0x9e08bb89u, 0xfc0a394bu, 0x1c811a64u, 0x17510eb5u,
    0xa8a125d1u, 0x12d665b8u, 0x3d0eaff4u, 0x677628a5u, 0x7501f820u, 0xd2ad702eu, 0x27d0eca9u, 0xb4e4f724u,
    0xeb21c99cu, 0xd1106095u, 0xcad4134au, 0x6593c0f2u, 0x3c10bf5du, 0x73b98a39u, 0xed8f5ad9u, 0xcc8cd869u,
    0x60e9574du, 0x39abedf8u, 0xa062871eu, 0x937ad6e2u, 0x5cb4a676u, 0x40de49aeu, 0x109c1ed6u, 0x6310b57du,
    0xa6930dafu, 0xdf947f21u, 0xa00e8233u, 0x7d24f0f0u, 0x5f07b004u, 0xca842e65u, 0xff3bce7fu, 0xb5b43fcfu,
    0xefb199f9u, 0x32fb8790u, 0xc7b2dcf3u, 0x3f11c5f3u, 0x29c8b78bu, 0x8287caccu, 0x405419efu, 0xcc18bff2u,
    0x0220cd99u, 0x979ce714u, 0xc85054feu, 0x812deb83u, 0x05981c14u, 0x8ac641e7u, 0xbb307efau, 0xf3a50108u,
    0x6362dbbeu, 0xc2b45210u, 0x0cee6916u, 0xbca8333cu, 0x31f55b48u, 0xa1204f27u, 0x3e78d52au, 0x89525032u,
    0x14df4533u, 0x4bae4ea5u, 0xd83bf55au, 0x07d74c77u, 0x661f63bcu, 0x2d95a652u, 0xde7be590u, 0x166ab56fu,
    0x56d37c6du, 0xcbefd7cfu, 0x61ea142au, 0xdda6711eu, 0x6ff0480eu, 0xb01ae171u, 0x561ab2b7u, 0x73eaf5fdu,
    0xfb1f5260u, 0x596ebd7cu, 0xaf38bc15u, 0xc89613aeu, 0xa354efd2u, 0x3cfbc06fu, 0xe69251c5u, 0xd77dfb94u,
    0x5a2d8651u, 0x809ee93au, 0x111a073fu, 0x239663e5u, 0x868c7686u, 0x9b0d84dau, 0xe0ae1faeu, 0x78fd5e50u,
    0xab4006e9u, 0x5ac20486u, 0x2ab40564u, 0xc15e295eu, 0x1c752a3eu, 0xb13175ecu, 0x17c42624u, 0xfc635201u,
    0x618c3df5u, 0x1a8a850bu, 0x153302a4u, 0x813b3a64u, 0x7300125du, 0x3886214du, 0xb0b2b491u, 0x055718ebu,
};

// The switch shaders; NULL, or the first that is wrong
static NSString *wrongSwitch(id<MTLDevice> dev) {
    enum { kCount = 1024 };
    id<MTLCommandQueue> queue = [dev newCommandQueue];
    id<MTLBuffer> in = [dev newBufferWithLength:kCount * 16 options:0], out = [dev newBufferWithLength:kCount * 4 options:0];
    uint32_t *v = in.contents, z = 12345;
    for (int i = 0; i < kCount * 4; i++) { z ^= z << 13; z ^= z >> 17; z ^= z << 5; v[i] = i % 4 == 3 ? z % 300 + 1 : z; }
    for (size_t n = 0; n < sizeof kSwitches / sizeof *kSwitches * 2; n++) @autoreleasepool {
        const bool isKernel = n & 1;
        const char *name = kSwitches[n / 2].name, *kind = isKernel ? "kernel" : "fragment function";
        NSString *source = [NSString stringWithFormat:@"%@#include <metal_stdlib>\nusing namespace metal;\n"
            "vertex float4 v(uint i [[vertex_id]]) { return float4(float2((i << 1) & 2, i & 2) * 2 - 1, 0, 1); }\n"
            "%s void k(device const uint4 *in [[buffer(0)]], device const ushort *in16 [[buffer(1)]], device const uchar *in8 [[buffer(2)]],\n"
            "    device const short *inSigned [[buffer(3)]], device uint *out [[buffer(4)]], %s) {\n"
            "    ushort s = in16[i * 8]; uchar c = in8[i * 16 + 2]; short h = inSigned[i * 8 + 1]; uint x = in[i].y, y = in[i].z, d = in[i].w;\n    %s\n    out[i] = r;\n}\n",
            reproUniqueComment(), isKernel ? "kernel" : "fragment", isKernel ? "uint i [[thread_position_in_grid]]" : "float4 at [[position]]", kSwitches[n / 2].body];
        if (!isKernel) source = [source stringByReplacingOccurrencesOfString:@"{\n    ushort s" withString:@"{\n    uint i = uint(at.x); ushort s"];
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:source options:nil error:&err];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        memset(out.contents, 0xcd, out.length);
        if (isKernel) {
            id<MTLComputePipelineState> ps = lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err] : nil;
            if (!ps) return [NSString stringWithFormat:@"the switch \"%s\" in a %s: %@", name, kind, err.localizedDescription];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:ps];
            for (NSUInteger k = 0; k < 5; k++) [e setBuffer:k < 4 ? in : out offset:0 atIndex:k];
            [e dispatchThreadgroups:MTLSizeMake(kCount / 32, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            [e endEncoding];
        } else {
            MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
            rd.vertexFunction = [lib newFunctionWithName:@"v"];
            rd.fragmentFunction = [lib newFunctionWithName:@"k"];
            rd.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
            id<MTLRenderPipelineState> ps = lib ? [dev newRenderPipelineStateWithDescriptor:rd error:&err] : nil;
            if (!ps) return [NSString stringWithFormat:@"the switch \"%s\" in a %s: %@", name, kind, err.localizedDescription];
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:kCount height:1 mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget;
            td.storageMode = MTLStorageModePrivate;
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass];
            [e setRenderPipelineState:ps];
            for (NSUInteger k = 0; k < 5; k++) [e setFragmentBuffer:k < 4 ? in : out offset:0 atIndex:k];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [e endEncoding];
        }
        if (!reproRun(cb)) return [NSString stringWithFormat:@"the switch \"%s\" in a %s: command buffer failed", name, kind];
        for (int i = 0; i < kCount; i++) {
            const uint32_t *a = v + i * 4, got = ((const uint32_t *)out.contents)[i];
            uint32_t want = kSwitches[n / 2].want((uint16_t)a[0], (uint8_t)(a[0] >> 16), (int16_t)(a[0] >> 16), a[1], a[2], a[3]);
            if (got != want) return [NSString stringWithFormat:@"the switch \"%s\" in a %s: value %d is %u, want %u", name, kind, i, got, want];
        }
    }
    return nil;
}

int main(int argc, char **argv) { @autoreleasepool {
    const char *bug = "n83-kepler-narrow-join";
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP(bug, "no such GPU");
    const char *name = dev.name.UTF8String;
    NSError *err = nil;
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.fastMathEnabled = NO;  // as the fuzzer compiles
    id<MTLLibrary> lib = [dev newLibraryWithSource:[reproUniqueComment() stringByAppendingString:src] options:options error:&err];
    if (!lib) return FAIL(bug, "compile: %s", err.localizedDescription.UTF8String);
    id<MTLRenderPipelineState> ps[2];
    for (int i = 0; i < 2; i++) {
        MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
        rd.vertexFunction = [lib newFunctionWithName:@"vfull"];
        rd.fragmentFunction = [lib newFunctionWithName:i ? @"k" : @"ones"];
        rd.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
        if (!(ps[i] = [dev newRenderPipelineStateWithDescriptor:rd error:&err])) return FAIL(bug, "%s: pipeline: %s", name, err.localizedDescription.UTF8String);
    }
    enum { T = 256, H = 16, ROUNDS = 8 };
    id<MTLBuffer> in = [dev newBufferWithLength:T * 4 * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> ones = [dev newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> out = [dev newBufferWithLength:T * 8 * 4 * ROUNDS options:MTLResourceStorageModeShared];
    uint32_t x = 1u * 2654435761u + 12345u;  // the fuzzer's inputs, seed 1
    for (int i = 0; i < T * 4; i++) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; ((uint32_t *)in.contents)[i] = (i % 7 == 0) ? (x & 0xff) : x; }
    memset(ones.contents, 0xff, ones.length);
    memset(out.contents, 0xcd, out.length);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:T height:H mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionDontCare;
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:pass];
    for (int r = 0; r < ROUNDS; r++) {
        [re setScissorRect:(MTLScissorRect){0, 0, T, H}];
        [re setRenderPipelineState:ps[0]];
        [re setFragmentBuffer:ones offset:0 atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re setScissorRect:(MTLScissorRect){0, 0, T, 1}];
        [re setRenderPipelineState:ps[1]];
        [re setFragmentBuffer:in offset:0 atIndex:0];
        [re setFragmentBuffer:out offset:r * T * 8 * 4 atIndex:1];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [re endEncoding];
    if (!reproRun(cb)) return FAIL(bug, "%s: command buffer failed", name);
    const uint32_t *o = out.contents;
    int wrong = 0, first = -1;
    for (int t = 0; t < T * ROUNDS; t++) {
        uint32_t h = 2166136261u;
        for (int w = 0; w < 8; w++)
            for (int b = 0; b < 4; b++) { h ^= (o[t * 8 + w] >> (8 * b)) & 0xff; h *= 16777619u; }
        if (h != want[t % T]) { wrong++; if (first < 0) first = t % T; }
    }
    if (wrong) return FAIL(bug, "%s: %d of %d pixels differ from the CPU reference (first: pixel %d)", name, wrong, T * ROUNDS, first);
    NSString *wrongOne = wrongSwitch(dev);
    if (wrongOne) return FAIL(bug, "%s: %s", name, wrongOne.UTF8String);
    return PASS(bug, "%s: extended 8- and 16-bit values that meet constants where branches join are whole", name);
}}
