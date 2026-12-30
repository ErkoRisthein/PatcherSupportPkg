#!/usr/bin/env python3
# gen_textures.py <kernel|vertex|fragment> <output folder> [parts]: like gen.py, one shader function for each member function of Metal's
# texture types: every type of texel, a sampler argument and a constexpr one, offsets left out, constant and computed. The front end refuses
# combinations that don't exist (FRONTEND). SKIP=<pattern> leaves out types and calls. <part>.tsv: shader function, result type, texture type and call.
import glob, os, re, sys

kind, folder, parts = sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 4
headers = '/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/[0-9]*/Libraries/lib/clang/*/include/metal/__bits'
include = max(glob.glob(headers), key=lambda p: int(re.search(r'Versions/(\d+)', p).group(1)))
# An argument by its name, else by its type. u: coordinates; n: integer coordinates in x, y and z, level in w; o: offsets, all
# read from the buffer. A 16-bit argument and an offset in o have the same value as the 32-bit and the constant one (texture_values.py).
NAMES = {'array': 'n.z', 'face': '(n.x + n.y) % 6', 'lod': 'n.w', 'sample': '(n.x + n.z) % 4', 'compare_value': 'fract(u.x * 3)', 'color': 'color', 'operand': 'color', 'desired': 'color'}
COORDINATES = {'float': 'u.x', 'float2': 'u.xy', 'float3': 'u.xyz', 'uint': 'n.x', 'uint2': 'n.xy', 'uint3': 'n.xyz'}
TYPES = {'level': 'level(u.w)', 'bias': 'bias(u.w - 1)', 'min_lod_clamp': 'min_lod_clamp(u.w)', 'gradient2d': 'gradient2d(u.xy * 0.2, u.zw * 0.2)',
         'gradient3d': 'gradient3d(u.xyz * 0.2, u.yzw * 0.2)', 'gradientcube': 'gradientcube(u.xyz * 0.2, u.yzw * 0.2)', 'component': 'component::y', 'vec<T, 4>*': '&expected'}
OFFSETS = {'int': ['3', 'o.x'], 'int2': ['int2(3, -2)', 'o.xy'], 'int3': ['int3(3, -2, 1)', 'o.xyz']}
def values(texture, t, name):  # the arguments to try, or None
    if t == 'sampler': return ['s', 'c']
    if t in OFFSETS: return OFFSETS[t]
    if t in TYPES: return [TYPES[t]]
    wide = t.replace('ushort', 'uint')
    v = COORDINATES.get(wide) if name == 'coord' else '0' if name == 'lod' and '1d' in texture else NAMES.get(name)
    if v and name == 'coord' and wide == 'float3' and 'cube' in texture: v = 'u.xyz * 2 - 0.9'
    return [v if t == wide else f'{t}({v})'] if v else None
rows, unknown = {}, set()
for path in sorted(glob.glob(include + '/metal_*')):
    texture = os.path.basename(path)[len('metal_'):]
    if texture == 'texture_common': continue
    isDepth = texture.startswith('depth')
    for line in open(path):
        m = re.match(r'\s*METAL_FUNC\s+(.+?)\s+(\w+)\((.*?)\)\s+const thread\b', line)
        if not m or m.group(2).startswith(('sparse_', 'operator')): continue
        result, name, text = m.groups()
        choices, whole = [[]], True  # the argument lists: with and without the ones that have a default
        for argument in re.split(r',\s*(?![^<(]*[>)])', text) if text.strip() else []:
            argument = re.sub(r'METAL_\w+(\([^)]*\))?|thread\b|const\b', '', argument)
            t, _, default = (p.strip() for p in argument.partition('='))
            name_of = re.search(r'(\w+)$', t).group(1)
            t = re.sub(r'\s*\w+$', '', t).replace(' *', '*').strip()
            options = values(texture, t, name_of)
            if options is None: unknown.add(f'{t} {name_of}'); whole = False; break
            choices = [c + [o] for c in choices for o in options] + ([c for c in choices] if default else [])
        if not whole: continue
        if name.startswith('calculate') and kind != 'fragment': continue  # needs the neighbors' coordinates
        accesses = ['read_write'] if name.startswith(('atomic', 'fence')) else ['write', 'read_write'] if name == 'write' else \
            ['sample', 'read', 'read_write'] if name == 'read' else ['sample']
        if '_ms' in texture: accesses = ['read']
        elif texture == 'texture_buffer': accesses = ['read' if a == 'sample' else a for a in accesses if a != 'read']
        elif isDepth: accesses = [a for a in accesses if a != 'read_write']
        for access in accesses:
            for texel in ['float'] if isDepth else ['int', 'uint'] if name.startswith('atomic') else ['float', 'half', 'int', 'uint', 'short', 'ushort']:
                for c in choices: rows[(f'{texture}<{texel}, access::{access}>', result, texel, f'{name}({", ".join(c)})')] = True

os.makedirs(folder, exist_ok=True)
index = {'kernel': 'uint i [[thread_position_in_grid]]', 'vertex': 'uint i [[vertex_id]]', 'fragment': 'float4 at [[position]]'}[kind]
files = [([], []) for _ in range(parts)]
skip = os.environ.get('SKIP')
if skip: rows = [r for r in rows if not re.search(skip, f'{r[0]} {r[3]}')]
for number, (texture, result, texel, call) in enumerate(rows):
    body = ('uint i = uint(at.x); ' if kind == 'fragment' else '') + (f'typedef {texel} T; float4 u = in[i]; uint4 n = uint4(in[i + 64]); int4 o = int4(in[128]); '
        f'vec<T, 4> color = vec<T, 4>(uint4(1, 2, 3, 4) + n.x{"" if "1d" in texture or "buffer" in texture else " + n.y * 8"}), expected = color; ')
    # swaps at even x only; every call for one texel has the same color, so the order of the calls makes no difference
    if 'compare_exchange' in call: body += f'expected = t.atomic_load({call.split("(", 1)[1].split(", &")[0]}); expected.x += n.x & 1; '
    filters = 'linear' if texel in ('float', 'half') else 'nearest'  # integer textures can't be filtered; the sampler s is made like c
    if ', c' in call or '(c' in call:
        body += f'constexpr sampler c(filter::{filters}, mip_filter::{filters}, address::repeat{", compare_func::less" if "_compare(" in call else ""}); '
    body += f't.{call};' if result == 'void' else f'out[i] = float4(t.{call});'
    shaders, names = files[number % parts]
    shaders.append(f'{kind} void f{number}({texture} t [[texture(0)]], sampler s [[sampler(0)]], device const float4 *in [[buffer(0)]], device float4 *out [[buffer(1)]], {index}) {{ {body} (void)u; (void)n; (void)o; (void)expected; }}')
    names.append(f'f{number}\t{result}\t{texture} {call}')
for part, (shaders, names) in enumerate(files):
    top = '#include <metal_stdlib>\nusing namespace metal;\nvertex float4 wholeTarget(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n'
    open(f'{folder}/{part}.metal', 'w').write(top + '\n'.join(shaders) + '\n')
    open(f'{folder}/{part}.tsv', 'w').write('\n'.join(names) + '\n')
print(f'{len(rows)} {kind} functions in {folder}, from {include}', '; left out, with arguments of', sorted(unknown) if unknown else 'no other type')
