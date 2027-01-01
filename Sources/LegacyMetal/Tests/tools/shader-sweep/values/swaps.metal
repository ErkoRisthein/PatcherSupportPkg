#include <metal_stdlib>
using namespace metal;
#define S64(T) kernel void s64_##T(device T *o [[buffer(0)]], device const T *a [[buffer(1)]], uint i [[thread_position_in_grid]]) { T x = a[i]; o[i] = (x>>56)|((x>>40)&0xff00)|((x>>24)&0xff0000)|((x>>8)&0xff000000)|((x<<8)&0xff00000000)|((x<<24)&0xff0000000000)|((x<<40)&0xff000000000000)|(x<<56); }
S64(ulong) S64(ulong2) S64(ulong3) S64(ulong4) S64(long)
#define S32(T) kernel void s32_##T(device T *o [[buffer(0)]], device const T *a [[buffer(1)]], uint i [[thread_position_in_grid]]) { T x = a[i]; o[i] = (x>>24)|((x>>8)&0xff00)|((x<<8)&0xff0000)|(x<<24); }
S32(uint) S32(uint2) S32(uint3) S32(uint4)
#define S16(T) kernel void s16_##T(device T *o [[buffer(0)]], device const T *a [[buffer(1)]], uint i [[thread_position_in_grid]]) { T x = a[i]; o[i] = T((x>>8)|(x<<8)); }
S16(ushort) S16(ushort2) S16(ushort3) S16(ushort4)
kernel void rev64(device ulong *o [[buffer(0)]], device const ulong *a [[buffer(1)]], uint i [[thread_position_in_grid]]) { ulong v = a[i]; v=((v>>1)&0x5555555555555555)|((v&0x5555555555555555)<<1); v=((v>>2)&0x3333333333333333)|((v&0x3333333333333333)<<2); v=((v>>4)&0x0f0f0f0f0f0f0f0f)|((v&0x0f0f0f0f0f0f0f0f)<<4); v=((v>>8)&0x00ff00ff00ff00ff)|((v&0x00ff00ff00ff00ff)<<8); v=((v>>16)&0x0000ffff0000ffff)|((v&0x0000ffff0000ffff)<<16); o[i]=(v>>32)|(v<<32); }
kernel void rev16(device ushort *o [[buffer(0)]], device const ushort *a [[buffer(1)]], uint i [[thread_position_in_grid]]) { ushort v = a[i]; v=((v>>1)&0x5555)|((v&0x5555)<<1); v=((v>>2)&0x3333)|((v&0x3333)<<2); v=((v>>4)&0x0f0f)|((v&0x0f0f)<<4); o[i]=(v>>8)|(v<<8); }
kernel void rev8(device uchar *o [[buffer(0)]], device const uchar *a [[buffer(1)]], uint i [[thread_position_in_grid]]) { uchar v = a[i]; v=((v>>1)&0x55)|((v&0x55)<<1); v=((v>>2)&0x33)|((v&0x33)<<2); o[i]=(v>>4)|(v<<4); }
kernel void pair(device uint2 *o [[buffer(0)]], device const uint2 *a [[buffer(1)]], uint i [[thread_position_in_grid]]) { uint2 x = a[i]; uint2 s = (x>>24)|((x>>8)&0xff00)|((x<<8)&0xff0000)|(x<<24); o[i] = s.yx; }
