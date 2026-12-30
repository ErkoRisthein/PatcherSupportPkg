#!/usr/bin/env python3
# gen.py <kernel|vertex|fragment> <output folder> [parts]: one shader function for each function of Metal's standard library (integer,
# math, common, relational, geometric and pack), for scalars and 2 to 4 lanes, from the headers of this Mac's Metal compiler.
# Writes <part>.metal, one shader function per line, and <part>.tsv: shader function, result type, name, argument types ("&": a result
# too). Argument n is read from in + 128 n with the index i, up to 63; the result goes to out, and the result arguments behind it to out + 128, ...
import glob, os, re, sys

kind, folder, parts = sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 4
headers = '/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/[0-9]*/Libraries/lib/clang/*/include/metal'
include = max(glob.glob(headers), key=lambda p: int(re.search(r'Versions/(\d+)', p).group(1)))
scalars = 'bool char uchar short ushort int uint long ulong half float'.split()
TYPE = re.compile('(' + '|'.join(scalars) + ')([234]?)')  # no double, bfloat, or 8 and 16 lanes: Macs' GPUs have none

def memory(t):  # a bool is kept in a uchar
    return 'uchar' + t[4:] if t.startswith('bool') else t
def load(t, n):
    value = f'((device const {memory(t)} *)(in + {n * 128}))[i]'
    return f'{t}({value} & 1)' if t.startswith('bool') else value
def store(t, value, n):
    return f'((device {memory(t)} *)(out + {n * 128}))[i] = {memory(t)}({value});'

found = {}
for header in 'metal_integer metal_math metal_common metal_relational metal_geometric metal_pack'.split():
    spaces = []
    for line in open(f'{include}/{header}'):
        if m := re.match(r'\s*namespace (\w+)', line): spaces.append(m.group(1))
        elif re.match(r'}\s*//\s*namespace', line) and spaces: spaces.pop()
        elif m := re.match(r'\s*METAL_FUNC\s+(\w+)\s+(\w+)\((.*)\)', line):
            result, name, arguments = m.groups()
            arguments = [re.fullmatch(r'\s*(thread\s+)?(\w+)\s*&?\s*\w*\s*', re.sub(r'METAL_\w+(\([^)]*\))?', '', a)) for a in arguments.split(',')]
            if not all(arguments) or not all(TYPE.fullmatch(t) for t in [result] + [a.group(2) for a in arguments]): continue
            space = ''.join(s + '::' for s in spaces if s in ('fast', 'precise'))
            found[(space + name, result, tuple((a.group(2), bool(a.group(1))) for a in arguments))] = True

os.makedirs(folder, exist_ok=True)
index = {'kernel': 'uint i [[thread_position_in_grid]]', 'vertex': 'uint i [[vertex_id]]', 'fragment': 'float4 at [[position]]'}[kind]
files = [([], []) for _ in range(parts)]
for n, (name, result, arguments) in enumerate(found):
    body = 'uint i = uint(at.x); ' if kind == 'fragment' else ''
    body += ''.join(f'{t} a{k} = {load(t, k)}; ' for k, (t, _) in enumerate(arguments))
    body += f'{result} r = metal::{name}({", ".join(f"a{k}" for k in range(len(arguments)))}); ' + store(result, 'r', 0)
    results = [(t, k) for k, (t, isResult) in enumerate(arguments) if isResult]
    body += ''.join(' ' + store(t, f'a{k}', n + 1) for n, (t, k) in enumerate(results))
    shaders, names = files[n % parts]
    shaders.append(f'{kind} void f{n}(device const uint4 *in [[buffer(0)]], device uint4 *out [[buffer(1)]], {index}) {{ {body} }}')
    names.append('\t'.join([f'f{n}', result, name] + [t + ('&' if isResult else '') for t, isResult in arguments]))
for part, (shaders, names) in enumerate(files):
    top = '#include <metal_stdlib>\nusing namespace metal;\nvertex float4 wholeTarget(uint v [[vertex_id]]) { return float4(float2((v << 1) & 2, v & 2) * 2 - 1, 0, 1); }\n'
    open(f'{folder}/{part}.metal', 'w').write(top + '\n'.join(shaders) + '\n')
    open(f'{folder}/{part}.tsv', 'w').write('\n'.join(names) + '\n')
print(f'{len(found)} {kind} functions in {folder}, from {include}')
