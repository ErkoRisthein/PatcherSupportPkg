# idioms.py: everyday expressions for all number types, one Metal file per type, for what the front end makes of them (T: type, S: its scalar, U/I: the unsigned and signed one, N: bits)
import os
FLOAT = ['select(x,-x,x<0)','select(y,x,x<y)','select(x,y,x<y)','select(y,x,x<=y)','select(x,y,x>y)','select(select(x,T(0),x<0),T(1),x>1)','select(T(0),T(1),x>y)',
 'x-floor(x)','T(I(x))','T(U(x))','floor(x+S(0.5))','as_type<T>(U(as_type<U>(x)&U(M)))','as_type<T>(U(as_type<U>(x)|U(~M)))','as_type<T>(U(as_type<U>(x)^U(~M)))',
 'as_type<T>(U((as_type<U>(x)&U(M))|(as_type<U>(y)&U(~M))))','x*y+z','x*y-z','-(x*y)+z','fma(x,y,z)','sqrt(x)*sqrt(x)','sqrt(x*x)','sqrt(x)*sqrt(y)','pow(x,T(2))','pow(x,T(0.5))','pow(T(2),x)',
 'exp(log(x))','log(exp(x))','log2(pow(T(2),x))','exp2(x)*exp2(y)','x/y','S(1)/x','x/S(3)','fmod(x,y)','sin(x)/cos(x)','sin(-x)','cos(-x)','cos(fabs(x))','fabs(-x)','fabs(x*x)','fabs(x)*fabs(y)','fabs(x)*fabs(x)','max(-x,-y)','min(max(x,y),z)','max(x,max(y,z))',
 'copysign(x,-y)','copysign(-x,y)','sign(x)*x','T(isnan(x))','T(isinf(x))','T(isfinite(x))','T(isnormal(x))','T(signbit(x))','select(x,T(0),isnan(x))','x*T(x>0)','select(T(0),x,x>0)','select(x,-x,signbit(x))','trunc(x)+fract(x)','ceil(-x)','rint(x)','saturate(x*y)','mix(x,y,z)','step(x,y)*z','select(T(-1),T(1),x>=0)*x','ldexp(x,I(3))' if False else 'x*S(4)','x*S(8)','floor(floor(x))','-floor(-x)']
INT = ['select(x,T(-x),x<0)','select(T(-x),x,x>0)','select(y,x,x<y)','select(x,y,x<y)','select(y,x,x<=y)','select(x,T(0),x<0)','select(select(x,T(3),x>3),T(1),x<1)','select(T(0),T(x-y),x>y)','select(T(x+y),T(~T(0)),T(x+y)<x)','select(T(x+y),T(~T(0)),x>T(~y))',
 'T((x<<5)|(x>>(N-5)))','T((x<<(y&T(N-1)))|(x>>((T(0)-y)&T(N-1))))','T(T(U(x)<<5)|T(U(y)>>(N-5)))','T(T(U(x)<<5)|T(U(x)>>(N-5)))','T(x&T(-x))','T(x&T(x-1))','popcount(x)','clz(x)','ctz(x)','T(select(T(0),T(1),T(x&T(x-1))==0))','T(N-1)-clz(x)','T(N)-clz(x)','popcount(T(~x&T(x-1)))',
 'reverse_bits(reverse_bits(x))','T(x/T(8))','T(x%T(8))','T(x/T(7))','T(x%T(7))','T(x*T(y))+z','T((x+y)>>1)','T((x&y)+((x^y)>>1))','max(x,T(-x))','T(abs(x))','absdiff(x,y)','T(select(T(x-y),T(y-x),x<y))','addsat(x,y)','subsat(x,y)','mulhi(x,y)','T(x^y^x)','min(max(x,y),z)','max(x,max(y,z))','T((x>>(N-1))^x)-T(x>>(N-1))','T(x==y)','T((x<0)!=(y<0))','rotate(x,y)']
WHOLE = {'bswap':('uint','(x>>24)|((x>>8)&0xff00)|((x<<8)&0xff0000)|(x<<24)'),'bswap2':('ushort','ushort((x>>8)|(x<<8))'),'bswap8':('ulong','(x>>56)|((x>>40)&0xff00)|((x>>24)&0xff0000)|((x>>8)&0xff000000)|((x<<8)&0xff00000000)|((x<<24)&0xff0000000000)|((x<<40)&0xff000000000000)|(x<<56)'),
 'mulhi32':('uint','uint((ulong(x)*ulong(y))>>32)'),'smulhi32':('int','int((long(x)*long(y))>>32)'),'satu8':('uint','uint(min(x,255u))'),'over':('uint','(x+y<x)?1u:0u'),'overm':('uint','(y!=0&&x>0xffffffffu/y)?1u:0u'),'sover':('int','((x^(x+y))&(y^(x+y)))<0?1:0')}
BODIES = {  # loops, arrays and structs
 'popcountloop':'uint n=0; for(uint v=a[i]; v; v&=v-1) n++; o[i]=n;','ctzloop':'uint n=0; for(uint v=a[i]; v&&!(v&1); v>>=1) n++; o[i]=n;','clzloop':'uint n=32; for(uint v=a[i]; v; v>>=1) n--; o[i]=n;',
 'zeroarray':'uint t[16]; for(int k=0;k<16;k++) t[k]=0; for(int k=0;k<16;k++) t[a[i+k]&15]+=k; uint r=0; for(int k=0;k<16;k++) r+=t[k]*k; o[i]=r;',
 'initarray':'uint t[16]={1,2,3}; t[a[i]&15]+=5; o[i]=t[a[i+1]&15];','copyarray':'for(uint k=0;k<64;k++) o[i*64+k]=a[i*64+k];','fillarray':'for(uint k=0;k<64;k++) o[i*64+k]=0;',
 'structcopy':'struct S{uint v[12];}; S s=((device const S*)a)[i]; s.v[a[i]%12]=7; ((device S*)o)[i]=s;','structcopy2':'struct S{float4 p; uint v[20];}; ((device S*)o)[i]=((device const S*)a)[i];',
 'reduce':'uint r=0; for(int k=0;k<32;k++) r+=a[i+k]; o[i]=r;','reducemax':'uint r=0; for(int k=0;k<32;k++) r=max(r,a[i+k]); o[i]=r;','bitrev':'uint v=a[i]; v=((v>>1)&0x55555555u)|((v&0x55555555u)<<1); v=((v>>2)&0x33333333u)|((v&0x33333333u)<<2); v=((v>>4)&0x0f0f0f0fu)|((v&0x0f0f0f0fu)<<4); v=((v>>8)&0x00ff00ffu)|((v&0x00ff00ffu)<<8); o[i]=(v>>16)|(v<<16);',
 'popbits':'uint v=a[i]; v=v-((v>>1)&0x55555555u); v=(v&0x33333333u)+((v>>2)&0x33333333u); o[i]=(((v+(v>>4))&0x0f0f0f0fu)*0x01010101u)>>24;','assume':'uint v=a[i]; if (v>100) __builtin_unreachable(); o[i]=v>200?1:v;','powloop':'uint r=1,b=a[i],e=a[i+1]; while(e){ if(e&1) r*=b; b*=b; e>>=1;} o[i]=r;',
 'expect':'uint v=a[i]; if (__builtin_expect(v==7,0)) v=o[i]; o[i]=v;','bigfill':'threadgroup_barrier(mem_flags::mem_none); uint t[40]; for(int k=0;k<40;k++) t[k]=a[i+k]; uint r=0; for(int k=0;k<40;k++) r^=t[(k*7)%40]; o[i]=r;'}
def types():
    for s, u, i, n, m in (('float','uint','int',32,'0x7fffffffu'),('half','ushort','short',16,'ushort(0x7fff)')):
        for l in ('','2','3','4'): yield s+l, s, u+l, i+l, n, m, FLOAT
    for s, n in (('char',8),('uchar',8),('short',16),('ushort',16),('int',32),('uint',32),('long',64),('ulong',64)):
        for l in ('','2','3','4'): yield s+l, s, ('' if s[0]=='u' else 'u')+s+l, s.lstrip('u')+l if s[0]=='u' else s+l, n, '0', INT
HEAD = '#include <metal_stdlib>\nusing namespace metal;\n'
def kernel(name, t, s, u, i, n, m, e):
    return f'#define T {t}\n#define S {s}\n#define U {u}\n#define I {i}\n#define N {n}\n#define M {m}\nkernel void {name}(device T *o [[buffer(0)]], device const T *a [[buffer(1)]], uint i [[thread_position_in_grid]]) {{ T x = a[i], y = a[i+1], z = a[i+2]; o[i] = T({e}); }}\n#undef T\n#undef S\n#undef U\n#undef I\n#undef N\n#undef M\n'
def files():
    for t, s, u, i, n, m, expressions in types(): yield t, [(f'e{k}', e, kernel(f'e{k}', t, s, u, i, n, m, e)) for k, e in enumerate(expressions)]
    yield 'whole', [(k, e, kernel(k, t, t, t, t, 32, '0', e)) for k, (t, e) in WHOLE.items()] + [(k, b, f'kernel void {k}(device uint *o [[buffer(0)]], device const uint *a [[buffer(1)]], uint i [[thread_position_in_grid]]) {{ {b} }}\n') for k, b in BODIES.items()]
if __name__ == '__main__':
    os.makedirs('src', exist_ok=True)
    for name, kernels in files(): open(f'src/{name}.metal', 'w').write(HEAD + ''.join(k[2] for k in kernels))
    print(sum(len(k) for _, k in files()), 'kernels')
