# rk.py <seed> <count> <out prefix>: random kernels that fill an array from a buffer and then read and write it at fixed and computed places; the same text as MSL and as C++
import random, sys
seed, count, out = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
T = ['uint', 'int', 'ushort', 'short', 'uchar', 'schar']
def case(k):
    r = random.Random(seed * 100003 + k); t = r.choice(T); lay = r.choice(['flat', 'flat', 'rows', 'parts', 'mixed']); space = r.choice(['own', 'own', 'group', 'buffer'])
    small = r.random() < .6
    if lay == 'flat': n = r.choice([3, 4, 5, 6, 8, 8, 9, 12, 16]) if small else r.randint(20, 100); decl = f'{t} v[{n}];'; leaves = [('v[{0}]', (n,), t)]
    elif lay == 'rows': a, b = (r.randint(2, 4), r.randint(2, 4)) if small else (r.randint(2, 10), r.randint(3, 10)); decl = f'{t} v[{a}][{b}];'; leaves = [('v[{0}][{1}]', (a, b), t)]
    elif lay == 'parts': a, b, t2 = r.randint(2, 3 if small else 8), r.randint(2, 4 if small else 9), r.choice(T); decl = f'struct E {{ {t2} p; {t} q[{b}]; }} e[{a}];'; leaves = [('e[{0}].p', (a,), t2), ('e[{0}].q[{1}]', (a, b), t), ('e[{0}].q[{1}]', (a, b), t)]
    else:
        ns = [r.randint(2, 8) if small else r.randint(5, 40) for _ in range(3)]; ts = [r.choice(T) for _ in range(3)]; decl = ' '.join(f'{x} m{j}[{y}];' for j, (x, y) in enumerate(zip(ts, ns))); leaves = [(f'm{j}[{{0}}]', (ns[j],), ts[j]) for j in range(3)]
    V = ['x', 'y', 'z']; hot = {}
    def expr(d=0):
        a, b = r.choice(V), r.choice(V)
        return r.choice([a, f'({a} + {b})', f'({a} ^ {b})', f'({a} * {r.choice([3, 5, 17, 257, 65599])}u)', f'({a} >> {r.randint(1, 24)})', f'{r.randint(0, 70000)}u', f'({a} - {b})', f'({a} < {b} ? {a} : {b} + 1u)', f'uint(ushort({a}) >> {r.randint(1, 9)})', f'uint(uchar({a} + {b}))', f'uint(schar({a}))', f'(uint(ushort({a})) * uint(uchar({b})))', f'(uchar({a}) < uchar({b}) ? {a} : {b})'] + ([] if d else [f'(uint({acc(1)}) + {a})']))
    def index(n, d=0):
        q = r.random()
        h = hot.setdefault(n, [r.randrange(n) for _ in range(r.randint(1, 2))])
        if q < .5: return str(r.choice(h) if r.random() < .8 else r.randrange(n))
        e = expr(1) if d else expr(0)
        if q < .56 and min(h) + 1 < n: return f'({min(h)}u + ({e} & 1u))'
        if q < .6: return f'min({e}, {n - 1}u)'
        m = 1
        while m * 2 <= n: m *= 2
        if q < .72: return f'({e} & {m - 1}u)'
        return f'({e} % {n}u)'
    def leaf(d=0): f, dims, ty = r.choice(leaves); return 'a.' + f.format(*[index(n, d) for n in dims]), ty
    def acc(d=0): return leaf(d)[0]
    def store(): l, ty = leaf(); q = r.random(); return f'{l} = {ty}({expr()});' if q < .65 else f'{l} = {ty}(uint({l}) {r.choice("+^*-")} {expr(1)});' if q < .85 else f'{l} = {ty}({acc(1)});'
    body = []; nops = r.randint(4, 14)
    def fixed(): f, dims, ty = r.choice(leaves); return 'a.' + f.format(*[str(r.choice(hot.setdefault(n, [r.randrange(n)]))) for n in dims])
    def turns():
        part = []
        for _ in range(r.randint(1, 3)):
            m = r.choice(['x', 'y', 'z']); part.append(r.choice([f'{m} = uint({fixed()});', f'{m} = {m} * 5u + uint({fixed()});', store(), f'if ({expr(1)} > {expr(1)}) {{ {m} = uint({fixed()}); {store()} }}', f'if (({expr(1)} & 3u) == 1u) {{ {store()} }} else {{ {m} = {m} + uint({acc(1)}); }}']))
        w = r.choice(['x', 'y', 'z']); return f'{{ uint q = 0; while (q < {r.randint(3, 9)}u) {{ q++; {" ".join(part)} if ((({expr(1)} ^ q) & 3u) == 0u) break; }} {w} += q; }}'
    for o in range(nops):
        q = r.random()
        if r.random() < .22: body.append(turns()); continue
        if q < .36:
            name = f'v{o}'; l, ty = leaf(); nt = r.choice(['uint', 'uint', ty, ty, 'ushort', 'uchar']); body.append(f'const {nt} {name} = {nt}({l});'); V.append(f'uint({name})' if nt != 'uint' else name)
        elif q < .72: body.append(store())
        elif q < .80: body.append(f'if ({r.choice(V)} & {1 << r.randint(0, 5)}u) {{ {store()} {store() if r.random() < .5 else ""} }}')
        elif q < .87: v = r.choice(['x', 'y', 'z']); body.append(f'{v} = {v} * 31u + uint({acc()});')
        elif q < .93:
            f, dims, ty = r.choice(leaves); c = r.randint(2, 6); base = r.choice(V); ix = [f'(({base} + q * {r.randint(1, 5)}u) % {n}u)' if j == 0 else index(n, 1) for j, n in enumerate(dims)]; l = 'a.' + f.format(*ix)
            body.append(f'for (uint q = 0; q < {c}u; q++) {{ {l} = {ty}(uint({l}) + {r.choice(V)} + q); }}')
        elif lay == 'parts': n = leaves[0][1][0]; body.append(f'a.e[{index(n, 1)}] = a.e[{index(n, 1)}];')
        elif lay == 'rows': (n, m) = leaves[0][1]; i1, i2 = index(n, 1), index(n, 1); body.append(f'{{ const uint i1 = {i1}, i2 = {i2}; for (uint q = 0; q < {m}u; q++) a.v[i1][q] = a.v[i2][q]; }}')
        else: l1, t1 = leaf(1); l2, t2_ = leaf(1); body.append(f'{{ const uint s = uint({l1}); {l1} = {t1}({l2}); {l2} = {t2_}(s); }}')
    def walk(dim_leaf, text):  # all elements
        f, dims, ty = dim_leaf; names = ['g', 'h'][:len(dims)]; s = text.format(l='a.' + f.format(*names), ty=ty)
        for nm, n in reversed(list(zip(names, dims))): s = f'for (uint {nm} = 0; {nm} < {n}u; {nm}++) {{ {s} }}'
        return s
    uniq = list(dict.fromkeys(leaves))
    each = [(f.format(*ix), ty) for f, dims, ty in uniq for ix in (__import__('itertools').product(*[range(n) for n in dims]))]; byplace = len(each) <= 16 and r.random() < .6
    fill = ' '.join(f'a.{l} = {ty}(in[(i * 13u + {j}u) % 512u]);' for j, (l, ty) in enumerate(each)) if byplace else ' '.join(walk(l, '{l} = {ty}(in[(i * 13u + c++) % 512u]);') for l in uniq); hash_ = '' if r.random() < .3 else ' '.join(walk(l, 'hash = hash * 31u + uint({l});') for l in uniq)
    outs = ' '.join(f'out[i * 24u + {j}u] = {v};' for j, v in enumerate(V)) + f' out[i * 24u + 23u] = hash;'
    text = f'uint x = in[i], y = in[i + 64u], z = in[i * 3u + 100u], c = 0, hash = 0; {fill}\n  ' + '\n  '.join(body) + f'\n  {hash_} {outs}'
    where = {'own': 'A a;', 'group': 'GROUP A &a = *(GROUP A *)(mine + l * 1024u);', 'buffer': 'DEVICE A &a = *(DEVICE A *)(memory + i * 1024u);'}[space]
    return f'namespace n{k} {{ struct A {{ {decl} }};  // {t} {lay} {space}\nKERNEL({k}) {{ {where} {text}\n}} }}\n', f'{t} {lay} {space} {len(V)}'
C = [case(k) for k in range(count)]
open(out + '.body', 'w').write(''.join(c[0] for c in C)); open(out + '.names', 'w').write('\n'.join(c[1] for c in C) + '\n')
open(out + '.metal', 'w').write('#include <metal_stdlib>\nusing namespace metal;\ntypedef char schar;\n#define GROUP threadgroup\n#define DEVICE device\n#define KERNEL(k) kernel void k##k(uint i [[thread_position_in_grid]], uint l [[thread_position_in_threadgroup]], const device uint *in [[buffer(0)]], device uint *out [[buffer(1)]], device uchar *memory [[buffer(2)]], threadgroup uchar *mine [[threadgroup(0)]])\n'.replace('k##k', 'k_##k') + ''.join(c[0] for c in C))
open(out + '.cpp', 'w').write('''#include <cstdio>
#include <cstdlib>
#include <cstring>
typedef unsigned uint; typedef unsigned short ushort; typedef unsigned char uchar; typedef signed char schar;
static uint min(uint a, uint b) { return a < b ? a : b; }
#define GROUP
#define DEVICE
#define KERNEL(k) void k_##k(uint i, uint l, const uint *in, uint *out, uchar *memory, uchar *mine)
''' + ''.join(c[0] for c in C) + 'typedef void (*F)(uint, uint, const uint *, uint *, uchar *, uchar *);\nstatic const F all[] = {' + ', '.join(f'n{k}::k_{k}' for k in range(count)) + '''};
int main(int, char **v) { uint in[512]; uint s = ''' + str(seed * 7919 + 1) + '''u; for (uint &x : in) { s = s * 1664525u + 1013904223u; x = s ^ (s >> 13); if ((s >> 20) % 3 == 0) x %= 200; }
  FILE *f = fopen(v[1], "wb"); fwrite(in, 4, 512, f); for (F one : all) { uint out[32 * 24]; memset(out, 0xEE, sizeof out); for (uint i = 0; i < 32; i++) { void *m = aligned_alloc(16, 1024), *g = aligned_alloc(16, 1024); memset(m, 0, 1024); memset(g, 0, 1024); one(i, 0, in, out, (uchar *)m - i * 1024ul, (uchar *)g); free(m); free(g); } fwrite(out, 4, 32 * 24, f); } fclose(f); return 0; }
''')
