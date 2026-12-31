// wide-numbers [GPU name (default: NVIDIA)]: 72 small functions around 64-bit and narrow numbers (indexes, switches, loop counters, arguments, arrays,
// vectors), the same text compiled as Metal and as C++: every result against the CPU's, in a kernel, a vertex and a fragment function. The fuzzer only
// has 32-bit indexes, counters and switches. And 24 around private arrays (in structs, of structs, 2D, 3D, cleared, copied, through pointers) of six
// element types. ONLY=numbers or arrays; NAME=x: that function only; SHOW=1: its source too.
//   clang++ -std=c++20 -fobjc-arc -O1 -Wno-everything -I. -framework Foundation -framework Metal -framework CoreGraphics tools/wide-numbers.mm -o build/wide-numbers
#include "stages.h"
#include <algorithm>
#include <vector>
typedef unsigned long ulong; typedef unsigned char uchar;
#define V(t) typedef t t##2 __attribute__((ext_vector_type(2))); typedef t t##3 __attribute__((ext_vector_type(3))); typedef t t##4 __attribute__((ext_vector_type(4)));
V(uint) V(ulong) V(long) V(ushort) V(uchar) V(float)
#define constant static const
#define thread
#define PRELUDE(...) static const char *const kPrelude = #__VA_ARGS__; __VA_ARGS__
#define ARRAYS_PRELUDE(...) static const char *const kArraysPrelude = #__VA_ARGS__; __VA_ARGS__
PRELUDE(
constant uint kWords[16] = {3u, 0xffffffffu, 17u, 0x80000000u, 5u, 99u, 1234567u, 0u, 42u, 0xdeadbeefu, 7u, 8u, 0x7fffffffu, 11u, 65536u, 65535u};
constant ulong kWide[9] = {1ul, 0xffffffffffffffful, 0x100000000ul, 77ul, 0x8000000000000000ul, 0xfffffffful, 12345678901234567ul, 0ul, 9ul};
constant uchar kBytes[13] = {1, 200, 3, 255, 5, 128, 7, 127, 9, 0, 11, 12, 250};
constant ushort kHalves[7] = {1, 65535, 32768, 32767, 5, 60000, 7};
struct Mixed { uchar b; ulong w; ushort h; uint x; };
struct Holder { uint t[4]; ulong w; uchar tail[3]; };
union Parts { ulong w; uint h[2]; };
__attribute__((noinline)) static ulong called(ulong x, uint y, ulong z) { return (x ^ (z >> 7)) * (ulong(y) | 1ul) + z; }
__attribute__((noinline)) static long calledSigned(long x, char y, short z) { return x * long(y) - long(z); }
__attribute__((noinline)) static Mixed calledMixed(ulong w, ushort h) { Mixed m; m.b = uchar(w >> 9); m.w = w * 3ul; m.h = ushort(h + 1); m.x = uint(w >> 32); return m; }
static void change(thread ulong &x, thread ushort &y) { x = x * 5ul + ulong(y); y = ushort(y + ushort(x)); }
)
struct Case { const char *name, *text; ulong (*f)(uint a, uint b, uint c, uint i); };
#define F(name, ...) {name, #__VA_ARGS__, [](uint a, uint b, uint c, uint i) -> ulong { __VA_ARGS__ }},
static const Case kCases[] = {
F("switch ulong dense", switch (ulong(a) % 9ul) { case 0: return b; case 1: return c; case 2: return ulong(b) * c; case 3: return 17; case 4: return b ^ c; case 5: return b + 5u; case 6: return c - 3u; default: return 99; })
F("switch ulong high half", ulong x = (ulong(b & 3u) << 32) | ulong(a & 3u); switch (x) { case 0x100000000ul: return 1; case 0x100000001ul: return b; case 0x200000003ul: return c; case 3ul: return 4; case 0ul: return ulong(b) << 9; case 0x300000000ul: return 6; default: return x * 7ul; })
F("switch long negative", long x = long(int(a % 11u) - 5); switch (x) { case -5: return 1; case -3: return b; case -1: return c; case 0: return 4; case 2: return ulong(b) << 20; case 5: return 6; default: return ulong(x) * 7ul; })
F("switch char", char x = char(a); switch (x) { case -128: return 1; case -1: return b; case 127: return c; case 0: return 4; case 5: return 5; case -77: return 6; default: return ulong(long(x)); })
F("switch ushort", ushort x = ushort(a % 6u + 65532u); switch (x) { case 65532: return b; case 65535: return c; case 0: return 4; case 1: return ulong(b) + c; default: return x; })
F("switch uchar dense", uchar x = uchar(a & 7u); uint r = 0; switch (x) { case 0: r = b; break; case 1: r = c; case 2: r += 3u; break; case 3: r = b * c; break; case 4: r = 9u; break; case 5: r = b >> 3; break; case 6: r = c >> 5; break; case 7: r = ~b; break; } return r;)
F("switch in a loop on ulong", ulong s = b; for (ulong k = 0; k < 12ul; k++) { switch ((k + a) % 5ul) { case 0: s = s * 3ul + 1ul; break; case 1: s ^= s >> 11; break; case 2: s += c; continue; case 3: if (s & 1ul) break; s >>= 1; break; default: s = ~s; } s += k; } return s;)
F("uint array by ulong", uint t[7]; for (ulong k = 0; k < 7ul; k++) t[k] = b + uint(k) * c; t[ulong(b) % 7ul] ^= a; return t[ulong(a) % 7ul];)
F("ulong array by ulong", ulong t[6]; for (ulong k = 0; k < 6ul; k++) t[k] = ulong(b) * (k + 1ul) << k; t[ulong(b) % 6ul] = ~ulong(c); return t[ulong(a) % 6ul];)
F("ulong array by long", ulong t[5]; for (long k = 4; k >= 0; k--) t[k] = (ulong(b) << 32) + ulong(k) * c; t[long(b % 5u)] += a; return t[long(a % 5u)];)
F("uchar array by long", uchar t[11]; for (long k = 0; k < 11; k++) t[k] = uchar(b >> uint(k)); t[long(c % 11u)] = uchar(a); return t[long(a % 11u)] * 256u + t[long(b % 11u)];)
F("ushort array by ushort", ushort t[9]; for (ushort k = 0; k < 9; k++) t[k] = ushort(b >> k); t[ushort(c % 9u)] = ushort(a); return t[ushort(a % 9u)];)
F("uint array by char", uint t[8]; for (char k = 0; k < 8; k++) t[k] = b * uint(k + 1); t[char(c & 7u)] = a; return t[char(a & 7u)];)
F("ulong array large", ulong t[40]; for (uint k = 0; k < 40u; k++) t[k] = ulong(b) * (k + 3u) + (ulong(k) << 40); t[ulong(c) % 40ul] = a; return t[ulong(a) % 40ul] ^ t[(a >> 7) % 40u];)
F("2D array by ulong", uint t[3][5]; for (ulong j = 0; j < 3ul; j++) for (ulong k = 0; k < 5ul; k++) t[j][k] = b * uint(j * 5ul + k + 1ul); t[ulong(b) % 3ul][ulong(c) % 5ul] = a; return t[ulong(a) % 3ul][ulong(a >> 8) % 5ul];)
F("struct array by ulong", Mixed t[4]; for (ulong k = 0; k < 4ul; k++) { t[k].b = uchar(b >> uint(k)); t[k].w = ulong(b) << (k * 8ul); t[k].h = ushort(c >> uint(k)); t[k].x = uint(k); } t[ulong(c) % 4ul].w ^= a; const Mixed m = t[ulong(a) % 4ul]; return m.w + m.b + (ulong(m.h) << 20) + m.x;)
F("array in a struct", Holder s; for (uint k = 0; k < 4u; k++) s.t[k] = b + k; s.w = ulong(a) * b; for (uint k = 0; k < 3u; k++) s.tail[k] = uchar(c >> k); Holder r = s; r.t[ulong(a) % 4ul] = c; r.tail[ulong(b) % 3ul] = 7; return (r.t[ulong(b) % 4ul] ^ s.t[ulong(a) % 4ul]) + s.w + r.tail[ulong(c) % 3ul] * 3u;)
F("union", Parts p; p.w = ulong(a) * b; p.h[c & 1u] ^= c; return p.w;)
F("words table by ulong", return ulong(kWords[ulong(a) % 16ul]) * 3ul + kWords[long(b % 16u)];)
F("wide table by ulong", return kWide[ulong(a) % 9ul] ^ (kWide[long(b % 9u)] >> 3);)
F("wide table by uint", return kWide[a % 9u] + kWide[b % 9u];)
F("bytes table by ulong", return kBytes[ulong(a) % 13ul] * 1000u + kBytes[ushort(b % 13u)];)
F("halves table by long", return kHalves[long(a % 7u)] * 3u + kHalves[ulong(b) % 7ul];)
F("count down over 32 bits", ulong s = b; for (ulong k = ulong(a % 20u) + 0x100000000ul; k > 0xfffffffful; k--) s = s * 31ul + k; return s;)
F("count up over 32 bits", ulong s = 0; for (ulong k = 0xfffffff0ul; k < 0x100000000ul + ulong(a % 9u); k++) s += k ^ b; return s;)
F("long counter", ulong s = 0; for (long k = -long(a % 9u); k <= long(b % 5u); k += 2) s += ulong(k * 7) ^ c; return s;)
F("uchar counter that wraps", uchar k = uchar(a); uint n = 0; do { k = uchar(k + 37); n++; } while (k > 40 && n < 50u); return n * 1000u + k;)
F("ushort counter", uint s = 0; for (ushort k = ushort(a % 30u + 65500u); k != 5; k++) s = s * 3u + k; return s;)
F("short counter down", int s = 0; for (short k = short(a % 7u); k >= -3; k--) s = s * 5 + k * 3; return ulong(uint(s));)
F("while on ulong", ulong x = (ulong(a) << 20) | 1ul; uint n = 0; while (x > 1000ul) { x = x & 1ul ? x - 1ul : x >> 1; if (n++ > 100u) break; } return x + n * 10000u;)
F("gcd", ulong x = (ulong(a) << 8) | 1ul; ulong y = ulong(b) | 1ul; while (y != 0ul) { const ulong r = x % y; x = y; y = r; } return x;)
F("shift register", ulong x = (ulong(a) << 32) | b | 1ul; for (uint k = 0; k < 64u; k++) x = (x >> 1) ^ (x & 1ul ? 0xD800000000000000ul : 0ul); return x;)
F("splitmix", ulong x = (ulong(a) << 32 | b) + 0x9e3779b97f4a7c15ul; x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ul; x = (x ^ (x >> 27)) * 0x94d049bb133111ebul; return x ^ (x >> 31);)
F("hash of bytes", ulong h = 0xcbf29ce484222325ul; for (uint k = 0; k < 4u; k++) { h ^= ulong(uchar(a >> (k * 8u))); h *= 0x100000001b3ul; } return h;)
F("called with ulongs", return called(ulong(a) << 7, b, called(c, a, ulong(b) * a));)
F("called with long, char, short", return ulong(calledSigned(long(int(a)) * 3, char(b), short(c)) + calledSigned(long(int(b)), char(c), short(a)));)
F("called for a struct", const Mixed m = calledMixed(ulong(a) * b, ushort(c)); return m.w + m.b * 3u + (ulong(m.h) << 33) + m.x;)
F("called in a loop", ulong s = a; for (ushort k = 0; k < 5; k++) s = called(s, uint(k) + b, s >> k); return s;)
F("by reference", ulong x = a; ushort y = ushort(b); change(x, y); change(x, y); return x + (ulong(y) << 48);)
F("by reference into arrays", ulong x[3]; ushort y[3]; for (uint k = 0; k < 3u; k++) { x[k] = a + k; y[k] = ushort(b >> k); } change(x[ulong(b) % 3ul], y[ulong(c) % 3ul]); return x[0] ^ (x[1] << 5) ^ (x[2] << 10) ^ y[0] ^ (uint(y[1]) << 8) ^ (uint(y[2]) << 16);)
F("pointer picked", ulong x = a; ulong y = b; thread ulong *p = c & 1u ? &x : &y; *p = *p * 9ul + c; return x * 3ul + y;)
F("pointer arithmetic", uint t[8]; for (uint k = 0; k < 8u; k++) t[k] = b ^ (k * 77u); thread uint *p = t + 1 + ulong(a) % 5ul; p += long(b % 3u) - 1; *p = c; return ulong(p - t) * 1000000ul + t[ulong(c) % 8ul] % 1000000u;)
F("float of ulong", return ulong(float((ulong(a) << 20) | c));)
F("float of long", return ulong(long(float(long(int(a)) * 4099)));)
F("long of float", return ulong(long(float(int(a)) * 4096.0f)) + ulong(float(b) * 3.0f);)
F("shifts by uint", return (ulong(a) << (b % 64u)) ^ (((ulong(c) << 32) | a) >> (a % 64u));)
F("shifts by ulong", return (ulong(a) << (ulong(b) % 64ul)) ^ (((ulong(c) << 32) | a) >> (ulong(a) % 64ul));)
F("shifts by uchar", return (ulong(a) << uchar(b % 64u)) ^ (((ulong(c) << 32) | a) >> ushort(a % 64u));)
F("shifts of a long", const long x = long((ulong(a) << 32) | b); return ulong(x >> (c % 64u)) ^ ulong(x >> ushort(a % 64u));)
F("ushort steps", ushort x = ushort(a); x = ushort(x << (b & 7u)); x += ushort(c); x /= ushort((b & 255u) | 1u); x = ushort(~x); return x;)
F("char and short products", const char x = char(a); const short y = short(b); const int z = x * y; const long w = long(x) * long(y) - long(z) * 3; return ulong(w) ^ ulong(long(z));)
F("bools", const bool p = a > b; const bool q = b > c; const bool r = p != q; return ulong(p) + ulong(q) * 2ul + ulong(r) * 4ul + ulong(p && !q) * 8ul + (p ? ulong(a) << 8 : ulong(q));)
F("bool array", bool t[9]; for (uint k = 0; k < 9u; k++) t[k] = (b >> k) & 1u; t[ulong(c) % 9ul] = !t[ulong(a) % 9ul]; uint n = 0; for (ushort k = 0; k < 9; k++) n = n * 2u + uint(t[k]); return n;)
F("compares", const ulong x = (ulong(a) << 32) | b; const ulong y = (ulong(b) << 32) | a; const long s = long(x); const long t = long(y); return ulong(x < y) + ulong(s < t) * 2ul + ulong(x >= (y >> 1)) * 4ul + ulong(s <= -1) * 8ul + ulong(x == (y ^ (x ^ y))) * 16ul + ulong((x >> 32) == ulong(a)) * 32ul;)
F("compares with constants", const ulong x = ((ulong(a & 1u) - 1ul) << 32) | (b & 1u); return ulong(x == 0xffffffff00000000ul) + ulong(x > 0xfffffffful) * 2ul + ulong(long(x) < 0) * 4ul + ulong(x != 1ul) * 8ul;)
F("joins of ulongs", ulong x; if (a & 1u) { if (b & 1u) x = ulong(b) << 32; else x = c; } else if (b & 2u) x = ~0ul; else x = ulong(a) * c; if (c & 4u) x += 5ul; return x;)
F("joins of narrow and wide", const ulong x = a & 1u ? ulong(b) : ulong(ushort(c)); const long y = b & 1u ? long(char(a)) : long(short(c)); return x + ulong(y);)
F("long division", const long x = long(int(a)) * 100003; return ulong(x / 7) + ulong(x % 13) * 3ul + ulong(x / long(int(b | 1u))) + ulong(long(int(b)) / -9);)
F("ulong division", const ulong x = ulong(a) * b; return x / 10ul + (x % 1000003ul) + x / (ulong(c) | 1ul) + (x >> 1) / ((ulong(c) << 20) | 1ul);)
F("minimum and maximum", const ulong x = ulong(a) * c; const ulong y = ulong(b) * a; const long s = long(int(a)) * 5; const long t = long(int(b)); return (x < y ? x : y) ^ (x > y ? x >> 1 : y >> 1) ^ ulong(s < t ? s : t);)
F("sort", ulong t[5]; t[0] = a; t[1] = ulong(b) << 3; t[2] = c; t[3] = ulong(a) ^ c; t[4] = ulong(b) * 2ul; for (ushort j = 0; j < 5; j++) for (ushort k = 0; k + 1 < 5 - j; k++) if (t[k] > t[k + 1]) { const ulong x = t[k]; t[k] = t[k + 1]; t[k + 1] = x; } return t[0] + t[1] * 3ul + t[2] * 5ul + t[3] * 7ul + (t[4] << 4);)
F("return out of loops", for (long j = 0; j < 6; j++) for (ulong k = 0; k < 6ul; k++) if (((a >> uint(j)) ^ (b >> uint(k))) % 7u == 3u) return ulong(j) * 100ul + k; return 12345;)
F("index that steps", uint t[8]; ulong k = 0; while (k < 8ul) t[k++] = b * uint(k); k = ulong(a) % 4ul; const uint x = t[k++]; const uint y = t[++k]; return x ^ (ulong(y) << 7) ^ k;)
F("ulong2", ulong2 v; v.x = a; v.y = ulong(b) << 9; ulong2 w; w.x = c; w.y = a; v = v * w + 7ul; v ^= v >> 13ul; v -= w; return v.x ^ (v.y << 1);)
F("ulong4", ulong4 v; v.x = a; v.y = b; v.z = c; v.w = ulong(a) * b; v = v * 0x100000001ul + v.wzyx; v = v / 5ul; v = v | v.yxwz << 3ul; return v.x + v.y * 3ul + v.z * 5ul + v.w * 7ul;)
F("long3", long3 v; v.x = int(a); v.y = int(b); v.z = -long(c); v = v * v.zxy; v = v >> 5l; v[ulong(a) % 3ul] = 11; return ulong(v.x) + ulong(v.y) * 3ul + ulong(v[ulong(b) % 3ul]) * 5ul;)
F("swizzles", uint4 v; v.x = a; v.y = b; v.z = c; v.w = i; v.xz = v.yx; v.wy = v.zw + v.xy; return ulong(v.x) + (ulong(v.y) << 9) + (ulong(v.z) << 18) + (ulong(v.w) << 27);)
F("vector array by ulong", uint3 t[3]; for (ulong k = 0; k < 3ul; k++) { t[k].x = a + uint(k); t[k].y = b ^ uint(k); t[k].z = c * uint(k); } t[ulong(a) % 3ul][ulong(b) % 3ul] = 77u; const uint3 v = t[ulong(c) % 3ul]; return v.x ^ (ulong(v.y) << 13) ^ (ulong(v[ulong(a >> 5) % 3ul]) << 26);)
F("uchar4 array by ulong", uchar4 t[4]; for (ulong k = 0; k < 4ul; k++) { t[k].x = uchar(a >> uint(k)); t[k].y = uchar(b); t[k].z = uchar(k); t[k].w = 9; } t[ulong(b) % 4ul][ulong(c) % 4ul] = 200; const uchar4 v = t[ulong(a) % 4ul]; return v.x + v.y * 256u + v.z * 65536u + uint(v[ulong(b >> 3) % 4ul]) * 16777216u;)
F("ushort3 array by long", ushort3 t[3]; for (long k = 0; k < 3; k++) { t[k].x = ushort(a >> uint(k)); t[k].y = ushort(b); t[k].z = ushort(k); } t[long(b % 3u)][long(c % 3u)] = 60000; const ushort3 v = t[long(a % 3u)]; return v.x + v.y * 3u + uint(v[long(b % 3u)]) * 65536u;)
F("ulong2 array by ulong", ulong2 t[3]; for (ulong k = 0; k < 3ul; k++) { t[k].x = ulong(a) << k; t[k].y = ulong(b) * k; } t[ulong(b) % 3ul][ulong(c) % 2ul] = c; const ulong2 v = t[ulong(a) % 3ul]; return v.x * 3ul + v[ulong(b >> 4) % 2ul];)
F("float4 array as a matrix", float4 m[4]; for (ulong k = 0; k < 4ul; k++) { m[k].x = float(a & 255u) + float(k); m[k].y = float(b & 255u); m[k].z = float(k * 3ul); m[k].w = 1.0f; } m[ulong(a) % 4ul][ulong(b) % 4ul] = 500.0f; float4 r = m[0] + m[1] * 2.0f + m[2] * 3.0f + m[3] * 4.0f; return ulong(r.x) + ulong(r.y) * 10007ul + ulong(r[ulong(c) % 4ul]) * 1000003ul;)
};
// Private memory: arrays of structs, arrays in structs, arrays of 2 and 3 dimensions, cleared and copied ones, of each type E
ARRAYS_PRELUDE(
template <typename T> struct Of { static T made(uint n) { return T(n & 0xffffffu); } static ulong bits(T x) { return ulong(x); } };
template <> struct Of<uint2> { static uint2 made(uint n) { uint2 v; v.x = n; v.y = n * 40503u; return v; } static ulong bits(uint2 v) { return ulong(v.x) | (ulong(v.y) << 32); } };
template <typename T> __attribute__((noinline)) static void setOne(thread T *row, uint at, T value) { row[at] = value; }
)
#define made Of<E>::made
#define bits Of<E>::bits
#define ADD(x) r = r * 1000003ul + bits(x)
template <typename E> static const std::vector<Case> &arrays() { static const std::vector<Case> cases = {
F("E[2][3]", E t[2][3]; for (uint j = 0; j < 2u; j++) for (uint k = 0; k < 3u; k++) t[j][k] = made(b + j * 7u + k); t[b % 2u][c % 3u] = made(a); ulong r = bits(t[a % 2u][(a >> 4) % 3u]); for (uint j = 0; j < 2u; j++) for (uint k = 0; k < 3u; k++) ADD(t[j][k]); return r;)
F("E[7][3]", E t[7][3]; for (uint j = 0; j < 7u; j++) for (uint k = 0; k < 3u; k++) t[j][k] = made(b + j * 7u + k); t[b % 7u][c % 3u] = made(a); ulong r = bits(t[a % 7u][(a >> 4) % 3u]); for (uint j = 0; j < 7u; j++) for (uint k = 0; k < 3u; k++) ADD(t[j][k]); return r;)
F("E[3][3][3]", E t[3][3][3]; for (uint h = 0; h < 3u; h++) for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 3u; k++) t[h][j][k] = made(b + h * 50u + j * 7u + k); t[a % 3u][b % 3u][c % 3u] = made(a); ulong r = bits(t[c % 3u][a % 3u][b % 3u]); for (uint h = 0; h < 3u; h++) for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 3u; k++) ADD(t[h][j][k]); return r;)
F("E[4][16]", E t[4][16]; for (uint j = 0; j < 4u; j++) for (uint k = 0; k < 16u; k++) t[j][k] = made(b + j * 70u + k); t[b % 4u][c % 16u] = made(a); ulong r = bits(t[a % 4u][(a >> 4) % 16u]); for (uint k = 0; k < 16u; k++) ADD(t[c % 4u][k]); return r;)
F("E[7][3] by ulong and ushort", E t[7][3]; for (uint j = 0; j < 7u; j++) for (uint k = 0; k < 3u; k++) t[j][k] = made(b + j * 7u + k); t[ulong(b) % 7ul][ushort(c % 3u)] = made(a); ulong r = bits(t[ushort(a % 7u)][ulong(a >> 4) % 3ul]); for (uint j = 0; j < 7u; j++) ADD(t[j][c % 3u]); return r;)
F("E[7][3], one index constant", E t[7][3]; for (uint j = 0; j < 7u; j++) for (uint k = 0; k < 3u; k++) t[j][k] = made(b + j * 7u + k); t[b % 7u][1] = made(a); t[4][c % 3u] = made(c); ulong r = bits(t[a % 7u][2]); ADD(t[a % 7u][1]); ADD(t[4][b % 3u]); ADD(t[0][a % 3u]); return r;)
F("E[7][3] cleared", E t[7][3] = {}; t[b % 7u][c % 3u] = made(a); t[c % 7u][a % 3u] = made(b); ulong r = bits(t[a % 7u][b % 3u]); for (uint j = 0; j < 7u; j++) for (uint k = 0; k < 3u; k++) ADD(t[j][k]); return r;)
F("E[15] cleared", E t[15] = {}; t[b % 15u] = made(a); t[c % 15u] = made(b); ulong r = bits(t[a % 15u]); for (uint k = 0; k < 15u; k++) ADD(t[k]); return r;)
F("struct {E[3][5]; uint}", struct S { E t[3][5]; uint n; }; S s; s.n = c; for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 5u; k++) s.t[j][k] = made(b + j * 7u + k); s.t[b % 3u][c % 5u] = made(a); ulong r = bits(s.t[a % 3u][(a >> 4) % 5u]) + s.n; for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 5u; k++) ADD(s.t[j][k]); return r;)
F("struct {uint; E[15]}", struct S { uint n; E t[15]; }; S s; s.n = c; for (uint k = 0; k < 15u; k++) s.t[k] = made(b + k); s.t[c % 15u] = made(a); ulong r = bits(s.t[a % 15u]) + s.n; for (uint k = 0; k < 15u; k++) ADD(s.t[k]); return r;)
F("struct {uint; E[15]} cleared", struct S { uint n; E t[15]; }; S s = {}; s.t[c % 15u] = made(a); s.t[b % 15u] = made(c); s.n += b; ulong r = bits(s.t[a % 15u]) + s.n; for (uint k = 0; k < 15u; k++) ADD(s.t[k]); return r;)
F("struct {E[8]; uint; E[3]}", struct S { E t[8]; uint n; E u[3]; }; S s; s.n = c; for (uint k = 0; k < 8u; k++) s.t[k] = made(b + k); for (uint k = 0; k < 3u; k++) s.u[k] = made(c + k); s.t[c % 8u] = s.u[a % 3u]; s.u[b % 3u] = s.t[a % 8u]; ulong r = s.n; for (uint k = 0; k < 8u; k++) ADD(s.t[k]); for (uint k = 0; k < 3u; k++) ADD(s.u[k]); return r;)
F("struct {E, E, E}[5]", struct S { E x; E y; E z; }; S t[5]; for (uint j = 0; j < 5u; j++) { t[j].x = made(b + j); t[j].y = made(c + j); t[j].z = made(a + j); } t[b % 5u].y = made(a); t[c % 5u].z = t[a % 5u].x; ulong r = 1; for (uint j = 0; j < 5u; j++) { ADD(t[j].x); ADD(t[j].y); ADD(t[j].z); } ADD(t[a % 5u].z); return r;)
F("struct {E, E, E}[5] cleared", struct S { E x; E y; E z; }; S t[5] = {}; t[b % 5u].y = made(a); t[c % 5u].z = made(b); ulong r = 1; for (uint j = 0; j < 5u; j++) { ADD(t[j].x); ADD(t[j].y); ADD(t[j].z); } ADD(t[a % 5u].z); return r;)
F("struct {E; E[2]}[5]", struct S { E x; E q[2]; }; S t[5]; for (uint j = 0; j < 5u; j++) { t[j].x = made(b + j); t[j].q[0] = made(c + j); t[j].q[1] = made(a + j); } t[b % 5u].q[c % 2u] = made(a); t[c % 5u].x = t[a % 5u].q[b % 2u]; ulong r = 1; for (uint j = 0; j < 5u; j++) { ADD(t[j].x); ADD(t[j].q[0]); ADD(t[j].q[1]); } ADD(t[a % 5u].q[a % 2u]); return r;)
F("struct {uchar; {E; ushort}[2]; E[3]}[3]", struct I { E v; ushort k; }; struct S { uchar g; I i[2]; E w[3]; }; S t[3]; for (uint j = 0; j < 3u; j++) { t[j].g = uchar(b >> j); for (uint k = 0; k < 2u; k++) { t[j].i[k].v = made(b + j * 9u + k); t[j].i[k].k = ushort(c >> k); } for (uint k = 0; k < 3u; k++) t[j].w[k] = made(c + j * 5u + k); } t[a % 3u].i[b % 2u].v = made(a); t[b % 3u].i[c % 2u].k = 777; t[c % 3u].w[a % 3u] = made(b); ulong r = t[a % 3u].g; for (uint j = 0; j < 3u; j++) { r += t[j].g; for (uint k = 0; k < 2u; k++) { ADD(t[j].i[k].v); r += t[j].i[k].k; } for (uint k = 0; k < 3u; k++) ADD(t[j].w[k]); } ADD(t[b % 3u].w[c % 3u]); return r + t[c % 3u].i[a % 2u].k;)
F("copy of {uint; E[15]}", struct S { uint n; E t[15]; }; S s; s.n = c; for (uint k = 0; k < 15u; k++) s.t[k] = made(b + k); S o = s; o.t[a % 15u] = made(a); o.n++; s.t[b % 15u] = made(c); ulong r = s.n + o.n * 3ul; for (uint k = 0; k < 15u; k++) { ADD(s.t[k]); ADD(o.t[k]); } return r;)
F("copy of {E[3][5]; uint}", struct S { E t[3][5]; uint n; }; S s; s.n = c; for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 5u; k++) s.t[j][k] = made(b + j * 7u + k); S o = s; o.t[a % 3u][b % 5u] = made(a); s = o; s.t[c % 3u][a % 5u] = made(b); ulong r = s.n; for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 5u; k++) { ADD(s.t[j][k]); ADD(o.t[j][k]); } return r;)
F("copy inside {E; E[2]}[5]", struct S { E x; E q[2]; }; S t[5]; for (uint j = 0; j < 5u; j++) { t[j].x = made(b + j); t[j].q[0] = made(c + j); t[j].q[1] = made(a + j); } t[a % 5u] = t[b % 5u]; const S o = t[c % 5u]; t[2] = o; ulong r = bits(o.q[a % 2u]); for (uint j = 0; j < 5u; j++) { ADD(t[j].x); ADD(t[j].q[0]); ADD(t[j].q[1]); } return r;)
F("one of two structs", struct S { uint n; E t[4]; }; S x; S y; x.n = a; y.n = b; for (uint k = 0; k < 4u; k++) { x.t[k] = made(a + k); y.t[k] = made(b + k); } S s; if (c & 1u) s = x; else s = y; s.t[a % 4u] = made(c); ulong r = s.n; for (uint k = 0; k < 4u; k++) ADD(s.t[k]); return r;)
F("pointer to a row", E t[7][3]; for (uint j = 0; j < 7u; j++) for (uint k = 0; k < 3u; k++) t[j][k] = made(b + j * 7u + k); thread E *row = t[a % 7u]; row[b % 3u] = made(a); row = t[c % 7u]; ulong r = bits(row[a % 3u]); for (uint j = 0; j < 7u; j++) for (uint k = 0; k < 3u; k++) ADD(t[j][k]); return r;)
F("pointer to a struct", struct S { E x; E q[2]; }; S t[5]; for (uint j = 0; j < 5u; j++) { t[j].x = made(b + j); t[j].q[0] = made(c + j); t[j].q[1] = made(a + j); } thread S *p = &t[a % 5u]; p->q[b % 2u] = made(a); p = t + c % 4u; p[1].x = made(c); ulong r = bits(p->q[a % 2u]); for (uint j = 0; j < 5u; j++) { ADD(t[j].x); ADD(t[j].q[0]); ADD(t[j].q[1]); } return r;)
F("set by a function", struct S { uint n; E t[3][4]; }; S s; s.n = c; for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 4u; k++) s.t[j][k] = made(b + j * 7u + k); setOne(s.t[a % 3u], b % 4u, E(made(a))); setOne(&s.t[0][0], c % 4u, E(made(c))); ulong r = s.n; for (uint j = 0; j < 3u; j++) for (uint k = 0; k < 4u; k++) ADD(s.t[j][k]); return r;)
F("two arrays side by side", E x[5]; E y[2][4]; for (uint k = 0; k < 5u; k++) x[k] = made(a + k); for (uint j = 0; j < 2u; j++) for (uint k = 0; k < 4u; k++) y[j][k] = made(b + j * 9u + k); x[c % 5u] = y[a % 2u][b % 4u]; y[b % 2u][c % 4u] = x[a % 5u]; ulong r = 1; for (uint k = 0; k < 5u; k++) ADD(x[k]); for (uint j = 0; j < 2u; j++) for (uint k = 0; k < 4u; k++) ADD(y[j][k]); return r;)
}; return cases; }
#undef made
#undef bits
#undef ADD
static const struct { const char *type; const std::vector<Case> &cases; } kArrays[] = {{"uint", arrays<uint>()}, {"float", arrays<float>()}, {"ushort", arrays<ushort>()}, {"uchar", arrays<uchar>()}, {"ulong", arrays<ulong>()}, {"uint2", arrays<uint2>()}};

typedef struct { id<MTLDevice> dev; id<MTLCommandQueue> queue; id<MTLBuffer> in, out; int shaders, wrong; } Run;
static void check(Run &run, const Case &k, const char *type) { @autoreleasepool {
    NSString *name = type ? [@(k.name) stringByReplacingOccurrencesOfString:@"E" withString:@(type)] : @(k.name);
    if (getenv("NAME") && ![name isEqual:@(getenv("NAME"))]) return;
    NSError *error = nil;
    NSString *before = type ? [NSString stringWithFormat:@"%s\ntypedef %s E;\n#define made Of<E>::made\n#define bits Of<E>::bits\n#define ADD(x) r = r * 1000003ul + bits(x)\n", kArraysPrelude, type] : @(kPrelude);
    NSString *text = inEveryStage([NSString stringWithFormat:@"typedef device const uint *IN;\n%@\nstatic ulong f(uint a, uint b, uint c, uint i) { %s }\nstatic void work(uint i, IN in, device ulong *out) { const uint a = in[i], b = a * 1664525u + 1013904223u, c = b ^ (b >> 13); out[i] = f(a, b, c, i); }\n", before, k.text]);
    if (getenv("SHOW")) puts(text.UTF8String);
    id<MTLLibrary> library = [run.dev newLibraryWithSource:text options:nil error:&error];
    if (!library) { printf("%s: %.300s\n", name.UTF8String, error.localizedDescription.UTF8String); run.wrong++; return; }
    const uint *n = (const uint *)run.in.contents;
    for (int stage = 0; stage < kStages; stage++) {
        run.shaders++;
        memset(run.out.contents, 0, run.out.length);
        if (!runInStage(run.queue, library, (Stage)stage, run.in, run.out, &error)) { printf("%-44s %-17s %.160s\n", name.UTF8String, kStageNames[stage], error.localizedDescription.UTF8String ?: "the GPU failed"); run.wrong++; continue; }
        int bad = 0, first = 0; ulong want0 = 0;
        for (uint i = 0; i < kItems; i++) { const uint a = n[i], b = a * 1664525u + 1013904223u, c = b ^ (b >> 13); const ulong want = k.f(a, b, c, i); if (((ulong *)run.out.contents)[i] != want && !bad++) first = i, want0 = want; }
        if (bad) { run.wrong++; printf("%-44s %-17s %3d of %d wrong, item %d: %#lx, want %#lx\n", name.UTF8String, kStageNames[stage], bad, kItems, first, ((ulong *)run.out.contents)[first], want0); }
    }
} }
int main(int argc, char **argv) { @autoreleasepool {
    id<MTLDevice> dev = reproDevice(argc, argv, "NVIDIA");
    if (!dev) return SKIP("wide-numbers", "no such GPU");
    Run run = {dev, [dev newCommandQueue], [dev newBufferWithLength:kItems * 4 options:0], [dev newBufferWithLength:kItems * 8 options:0], 0, 0};
    uint *n = (uint *)run.in.contents;
    for (uint i = 0; i < kItems; i++) n[i] = i < 24 ? (i < 12 ? i : 0u - (i - 11)) : i * 2246822519u;
    const char *only = getenv("ONLY");
    if (!only || !strcmp(only, "numbers")) for (const Case &k : kCases) check(run, k, nullptr);
    if (!only || !strcmp(only, "arrays")) for (const auto &group : kArrays) for (const Case &k : group.cases) check(run, k, group.type);
    printf("%d of %d shaders wrong\n", run.wrong, run.shaders);
    return run.wrong != 0;
} }
