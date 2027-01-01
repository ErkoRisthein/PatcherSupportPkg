# llvmnames.py: llvmnames.metal calls LLVM's own number functions by their names, one small kernel each
F=[('fabs',1),('copysign',2),('minnum',2),('maxnum',2),('fma',3),('fmuladd',3),('sqrt',1),('floor',1),('ceil',1),('trunc',1),('rint',1),('nearbyint',1),('round',1),('pow',2),('exp',1),('exp2',1),('log',1),('log2',1),('log10',1),('sin',1),('cos',1),('canonicalize',1),('minimum',2),('maximum',2),('roundeven',1)]
I=[('bswap',1),('ctpop',1),('bitreverse',1),('fshl',3),('fshr',3),('usub.sat',2),('ssub.sat',2),('uadd.sat',2),('sadd.sat',2),('smax',2),('smin',2),('umax',2),('umin',2),('ushl.sat',2),('sshl.sat',2)]
ft={'f32':'float','f16':'half','v2f32':'float2','v3f32':'float3','v4f32':'float4','v2f16':'half2','v4f16':'half4'}
it={'i32':'uint','i16':'ushort','i8':'uchar','i64':'ulong','v2i32':'uint2','v4i32':'uint4','v4i16':'ushort4','v3i8':'uchar3'}
out=['#include <metal_stdlib>\nusing namespace metal;\n']; names=[]; n=0
def add(f,c,s,t,extra='',call=''):
    global n
    k='n%03d'%n; n+=1; a=['x','y','z'][:c]
    out.append('extern %s %s_(%s) __asm("llvm.%s.%s");\nkernel void %s(device %s *o [[buffer(0)]], device const %s *a [[buffer(1)]], uint i [[thread_position_in_grid]]) { %s x = a[i * 3], y = a[i * 3 + 1], z = a[i * 3 + 2]; (void)y; (void)z; o[i] = %s_(%s); }\n'%(t,k,', '.join([t]*c)+extra,f,s,k,t,t,t,k,', '.join(a)+call)); names.append((k,t,'llvm.%s.%s'%(f,s)))
for f,c in F:
    for s,t in ft.items(): add(f,c,s,t)
for f,c in I:
    for s,t in it.items():
        if f=='bswap' and 'i8' in s: continue
        add(f,c,s,t)
for s,t in it.items():
    add('abs',1,s,t,', bool',', false'); add('ctlz',1,s,t,', bool',', false'); add('cttz',1,s,t,', bool',', false')
open('idioms.metal','w').write(''.join(out)); open('idioms.txt','w').write(''.join('%s\t%s\t%s\n'%x for x in names)); print(n,'functions')
