#!/usr/bin/env python3
# values.py make|check <folder>: arguments for the shader functions gen.py wrote there, and whether their results are what the CPU gives.
# make writes <part>.in, compile.m runs each function on it and writes <part>.out, check compares and prints the functions with wrong
# results. Integers must be exact. Floats have room for a GPU's rounding: this is to find wrong lanes, signs and cases, not the last bits.
# Ordinary numbers only: no NaN, infinity or denormals, so isnan and its like are only seen to give one answer.
import math, os, random, struct, sys

ITEMS, ARGUMENTS, SPAN = 64, 4, 64 * 32  # each argument and result has SPAN bytes: ITEMS of up to 4 lanes of 8 bytes
WIDTH = dict(bool=8, char=8, uchar=8, short=16, ushort=16, int=32, uint=32, long=64, ulong=64, half=16, float=32)
CODE = dict(bool='B', char='b', uchar='B', short='h', ushort='H', int='i', uint='I', long='q', ulong='Q', half='e', float='f')

def split(t):  # float3& -> float, 3
    t = t.rstrip('&')
    return (t[:-1], int(t[-1])) if t[-1] in '234' and t[:-1] in WIDTH else (t, 1)
def stride(lanes): return 4 if lanes == 3 else lanes
def least(t): return -1 << (WIDTH[t] - 1) if t in SIGNED else 0
def most(t): return (1 << (WIDTH[t] - (t in SIGNED))) - 1
SIGNED, FLOATS = ('char', 'short', 'int', 'long'), ('half', 'float')
def wrap(v, t):
    v &= (1 << WIDTH[t]) - 1
    return v - (1 << WIDTH[t]) if t in SIGNED and v >> (WIDTH[t] - 1) else v
def saturate(v, t): return max(least(t), min(most(t), v))
def bits(v, t): return v & ((1 << WIDTH[t]) - 1)
def rounded(v, t):
    try: return struct.unpack(CODE[t], struct.pack(CODE[t], v))[0]
    except OverflowError: return math.copysign(math.inf, v)

# functions of one lane: (type, arguments) -> result, or a tuple with the result arguments' values after it
def extract(t, v, offset, count):
    field = bits(v, t) >> offset & ((1 << count) - 1)
    return wrap(field - (1 << count) if t in SIGNED and count and field >> (count - 1) & 1 else field, t)
def insert(t, v, w, offset, count):
    mask = ((1 << count) - 1) << offset
    return wrap(bits(v, t) & ~mask | bits(w, t) << offset & mask, t)
def rotate(t, v, n):
    n = bits(n, t) % WIDTH[t]
    return wrap(bits(v, t) << n | bits(v, t) >> (WIDTH[t] - n), t)
INTEGER = {
    'abs': lambda t, a: wrap(abs(a), t), 'absdiff': lambda t, a, b: abs(a - b), 'addsat': lambda t, a, b: saturate(a + b, t), 'subsat': lambda t, a, b: saturate(a - b, t),
    'clamp': lambda t, a, b, c: min(max(a, b), c), 'clz': lambda t, a: WIDTH[t] - bits(a, t).bit_length(), 'ctz': lambda t, a: (bits(a, t) & -bits(a, t)).bit_length() - 1 if a else WIDTH[t],
    'extract_bits': extract, 'insert_bits': insert, 'hadd': lambda t, a, b: (a + b) >> 1, 'rhadd': lambda t, a, b: (a + b + 1) >> 1,
    'madhi': lambda t, a, b, c: wrap((a * b >> WIDTH[t]) + c, t), 'mulhi': lambda t, a, b: a * b >> WIDTH[t], 'madsat': lambda t, a, b, c: saturate(a * b + c, t),
    'mad24': lambda t, a, b, c: wrap(a * b + c, t), 'mul24': lambda t, a, b: wrap(a * b, t), 'max': lambda t, a, b: max(a, b), 'min': lambda t, a, b: min(a, b),
    'max3': lambda t, *a: max(a), 'min3': lambda t, *a: min(a), 'median3': lambda t, *a: sorted(a)[1], 'popcount': lambda t, a: bin(bits(a, t)).count('1'),
    'reverse_bits': lambda t, a: wrap(int(f'{bits(a, t):0{WIDTH[t]}b}'[::-1], 2), t), 'rotate': rotate, 'select': lambda t, a, b, c: b if c else a}
def split10(x): return math.frexp(x) if x else (0.0, 0)
def after(t, a, b):  # nextafter in the type's own steps
    if a == b: return b
    if a == 0: return math.copysign(rounded(2.0 ** (-24 if t == 'half' else -149), t), b)
    n = struct.unpack('<' + {'half': 'H', 'float': 'I'}[t], struct.pack('<' + CODE[t], a))[0]
    return struct.unpack('<' + CODE[t], struct.pack('<' + {'half': 'H', 'float': 'I'}[t], n + (1 if (b > a) == (a > 0) else -1)))[0]
def smooth(t, a, b, x):
    x = min(max((x - a) / (b - a), 0.0), 1.0)
    return x * x * (3 - 2 * x)
def one(f): return lambda t, a: f(a)
FLOAT = {**{n: one(getattr(math, n)) for n in 'acos acosh asin asinh atan atanh cos cosh exp log log10 log2 sin sinh sqrt tan tanh floor ceil trunc fabs'.split()},
    'abs': one(abs), 'rint': one(round), 'round': lambda t, a: math.copysign(math.floor(abs(a) + 0.5), a), 'rsqrt': lambda t, a: 1 / math.sqrt(a), 'saturate': lambda t, a: min(max(a, 0.0), 1.0),
    'exp2': lambda t, a: 2.0 ** a, 'exp10': lambda t, a: 10.0 ** a, 'sinpi': lambda t, a: math.sin(math.pi * a), 'cospi': lambda t, a: math.cos(math.pi * a), 'tanpi': lambda t, a: math.tan(math.pi * a),
    'fract': lambda t, a: a - math.floor(a), 'sign': lambda t, a: (a > 0) - (a < 0), 'signbit': lambda t, a: math.copysign(1, a) < 0, 'atan2': lambda t, a, b: math.atan2(a, b), 'copysign': lambda t, a, b: math.copysign(a, b),
    'divide': lambda t, a, b: a / b, 'fdim': lambda t, a, b: max(a - b, 0.0), 'fma': lambda t, a, b, c: a * b + c, 'fmod': lambda t, a, b: math.fmod(a, b), 'pow': lambda t, a, b: a ** b, 'powr': lambda t, a, b: a ** b,
    'max': lambda t, a, b: max(a, b), 'min': lambda t, a, b: min(a, b), 'fmax': lambda t, a, b: max(a, b), 'fmin': lambda t, a, b: min(a, b), 'nextafter': after, 'step': lambda t, a, b: float(b >= a),
    **{p + n: f for p in ('', 'f') for n, f in {'max3': lambda t, *a: max(a), 'min3': lambda t, *a: min(a), 'median3': lambda t, *a: sorted(a)[1]}.items()},
    'clamp': lambda t, a, b, c: min(max(a, b), c), 'mix': lambda t, a, b, c: a + (b - a) * c, 'smoothstep': smooth, 'select': lambda t, a, b, c: b if c else a, 'ldexp': lambda t, a, n: math.ldexp(a, n),
    'ilogb': lambda t, a: split10(a)[1] - 1, 'frexp': lambda t, a: split10(a), 'modf': lambda t, a: math.modf(a), 'sincos': lambda t, a: (math.sin(a), math.cos(a)),
    'isfinite': lambda t, a: 1, 'isinf': lambda t, a: 0, 'isnan': lambda t, a: 0, 'isnormal': lambda t, a: 1, 'isordered': lambda t, a, b: 1, 'isunordered': lambda t, a, b: 0}

# functions of whole vectors: arguments and result are lists
def dot(a, b): return sum(x * y for x, y in zip(a, b))
def refract(i, n, eta):
    d = dot(n, i); k = 1 - eta[0] ** 2 * (1 - d * d)
    return [0.0] * len(i) if k < 0 else [eta[0] * x - (eta[0] * d + math.sqrt(k)) * y for x, y in zip(i, n)]
VECTOR = {'dot': lambda a, b: [dot(a, b)], 'length': lambda a: [math.sqrt(dot(a, a))], 'length_squared': lambda a: [dot(a, a)], 'distance': lambda a, b: [math.dist(a, b)],
    'distance_squared': lambda a, b: [math.dist(a, b) ** 2], 'normalize': lambda a: [x / math.sqrt(dot(a, a)) for x in a], 'any': lambda a: [any(a)], 'all': lambda a: [all(a)],
    'cross': lambda a, b: [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]], 'faceforward': lambda n, i, r: n if dot(r, i) < 0 else [-x for x in n],
    'reflect': lambda i, n: [x - 2 * dot(n, i) * y for x, y in zip(i, n)], 'refract': refract}
def toSRGB(x): return 12.92 * x if x < 0.0031308 else 1.055 * x ** (1 / 2.4) - 0.055
def fromSRGB(x): return x / 12.92 if x <= 0.04045 else ((x + 0.055) / 1.055) ** 2.4
def packing(name):  # pack_float_to_unorm4x8 or unpack_unorm4x8_to_float: widths from the low bits up, signed?, sRGB?
    widths = [8] * 4 if '4x8' in name else [16] * 2 if '2x16' in name else [10, 10, 10, 2] if '10a2' in name else [5, 6, 5]
    return widths, 'snorm' in name, 'srgb' in name
def unpack(name, word):
    widths, isSigned, isSRGB = packing(name); values = []
    for lane, w in enumerate(widths):
        v = word & ((1 << w) - 1); word >>= w
        v = max((v - (1 << w) if v >> (w - 1) else v) / ((1 << (w - 1)) - 1), -1.0) if isSigned else v / ((1 << w) - 1)
        values.append(fromSRGB(v) if isSRGB and lane < 3 else v)
    return values

def arguments(rng, name, types):  # one item: a list of lanes for each argument
    base, (first, lanes) = name.split('::')[-1], split(types[0])
    def integer(t): return rng.choice([rng.randint(least(t), most(t)), rng.randint(least(t), most(t)), wrap(rng.getrandbits(rng.randint(1, WIDTH[t])), t), least(t), most(t), 0, 1, wrap(-1, t)])
    def real(t, low=-6.0, high=6.0):
        v = 0
        while abs(v) < 0.01: v = rounded(rng.uniform(low, high), t)
        return v
    values = [[integer(t) & 1 if t == 'bool' else integer(t) if t not in FLOATS else real(t) for _ in range(n)] for t, n in map(split, types)]
    if base in ('acos', 'asin', 'atanh'): values[0] = [real(first, -0.95, 0.95) for _ in range(lanes)]
    if base == 'acosh': values[0] = [real(first, 1.05, 9) for _ in range(lanes)]
    if base in ('log', 'log2', 'log10', 'sqrt', 'rsqrt', 'pow', 'powr'): values[0] = [real(first, 0.05, 9) for _ in range(lanes)]
    if base in ('pow', 'powr', 'exp10'): values[-1] = [real(first, -3, 3) for _ in values[-1]]
    if base in ('tanpi', 'tan'): values[0] = [real(first, -0.4, 0.4) for _ in range(lanes)]
    if base in ('sinpi', 'cospi'): values[0] = [real(first, -2, 2) for _ in range(lanes)]
    if base in ('fmod', 'divide'): values[1] = [math.copysign(abs(v) + 0.5, v) for v in values[1]]
    if base == 'ldexp': values[1] = [rng.randint(-6, 6) for _ in values[1]]
    if base in ('mul24', 'mad24'): values[:2] = [[rng.randint(-1 << 23, (1 << 23) - 1) if first in SIGNED else rng.randrange(1 << 24) for _ in a] for a in values[:2]]
    if base in ('clamp', 'smoothstep'):  # the lower limit first
        low = 1 if base == 'clamp' else 0
        for k in range(len(values[low])):
            a, b = sorted((values[low][k], values[low + 1][k])); values[low][k], values[low + 1][k] = a, b + 0.5 if first in FLOATS else b
    if base in ('extract_bits', 'insert_bits'):
        offset = rng.randint(0, WIDTH[first]); values[-2:] = [offset], [rng.randint(0, WIDTH[first] - offset)]
    if base in ('refract', 'reflect'):
        for a in values[:2]: size = math.sqrt(dot(a, a)); a[:] = [rounded(v / size, first) for v in a]
        if base == 'refract': values[2] = [real(first, 0.4, 1.6)]
    if base.startswith('pack'): values[0] = [real(first, -1.2, 1.2) for _ in range(lanes)]
    return values

def wanted(name, result, types, values):  # the result's lanes, then those of each result argument; None: a function this file doesn't know
    base, (first, _), (_, lanes) = name.split('::')[-1], split(types[0]), split(result)
    values = [v for v, t in zip(values, types) if not t.endswith('&')]
    if base in VECTOR: return [VECTOR[base](*values)]
    if base.startswith('unpack'): return [unpack(base, values[0][0])]
    table = FLOAT if first in FLOATS else INTEGER
    if base not in table: return None
    lanewise = [table[base](first, *(a[k if len(a) > 1 else 0] for a in values)) for k in range(lanes)]
    return [list(r) for r in zip(*lanewise)] if isinstance(lanewise[0], tuple) else [lanewise]
def right(name, t, got, want, values):
    if t not in FLOATS: return got == (int(want) if t != 'bool' else int(bool(want)))
    if math.isnan(got): return False
    share = 0.006 if 'half' in name or t == 'half' else 3e-5
    return abs(got - want) <= share * max(1.0, abs(want)) if math.isfinite(want) else got == want
def packedRight(name, got, values):  # each field within one step of the value it stands for
    fields, (widths, isSigned, isSRGB) = unpack(name, got), packing(name)
    for lane, (f, v, w) in enumerate(zip(fields, values[0], widths)):
        v = min(max(v, -1.0 if isSigned else 0.0), 1.0)
        if isSRGB and lane < 3: f, v = toSRGB(f), toSRGB(v)
        if abs(f - v) > 1.01 / ((1 << (w - isSigned)) - 1) + (0.002 if 'half' in name else 0): return False
    return True

def rowsOf(folder):
    for part in sorted(f[:-4] for f in os.listdir(folder) if f.endswith('.tsv')):
        yield part, [line.rstrip('\n').split('\t') for line in open(f'{folder}/{part}.tsv')]
def items(row):
    rng = random.Random(' '.join(row[1:]))  # the same in a kernel, a vertex and a fragment function
    return [arguments(rng, row[2], row[3:]) for _ in range(ITEMS)]

mode, folder = sys.argv[1:3]
if mode == 'make':
    for part, rows in rowsOf(folder):
        data = bytearray(len(rows) * ARGUMENTS * SPAN)
        for r, row in enumerate(rows):
            for i, values in enumerate(items(row)):
                for a, (t, n) in enumerate(map(split, row[3:])):
                    struct.pack_into(f'<{n}{CODE[t]}', data, (r * ARGUMENTS + a) * SPAN + i * stride(n) * WIDTH[t] // 8, *values[a])
        open(f'{folder}/{part}.in', 'wb').write(data)
        open(f'{folder}/{part}.out', 'wb').write(b'\xa5' * len(data))
else:
    compared, unknown, wrong, missing = 0, set(), [], 0
    for part, rows in rowsOf(folder):
        data, log = open(f'{folder}/{part}.out', 'rb').read(), open(f'{folder}/{part}.log', errors='replace').read()
        ran = {line.split()[1] for line in log.split('\n') if line.startswith('RAN ')}
        for r, row in enumerate(rows):
            function, result, name, types = row[0], row[1], row[2], row[3:]
            if function not in ran: missing += 1; continue
            outputs, bad, first = [result] + [t for t in types if t.endswith('&')], 0, ''
            for i, values in enumerate(items(row)):
                got = [list(struct.unpack_from(f'<{n}{CODE[t]}', data, (r * ARGUMENTS + a) * SPAN + i * stride(n) * WIDTH[t] // 8)) for a, (t, n) in enumerate(map(split, outputs))]
                if name.startswith('pack'): want, ok = '?', packedRight(name, got[0][0], values)
                else:
                    want = wanted(name, result, types, values)
                    if want is None: unknown.add(name); break
                    ok = all(right(name, split(t)[0], g, w, values) for t, gs, ws in zip(outputs, got, want) for g, w in zip(gs, ws))
                if not ok: bad += 1; first = first or f'{values} gives {got}, want {want}'
            else: compared += 1
            if bad: wrong.append(f'{result} {name}({", ".join(types)})\t{bad} of {ITEMS} items, the first: {first}')
    open(f'{folder}/wrong.txt', 'w').write(''.join(w + '\n' for w in sorted(wrong)))
    print(f'values: {compared - len(wrong)} functions as the CPU, {len(wrong)} wrong ({folder}/wrong.txt), {missing} did not run', f'; not compared: {sorted(unknown)}' if unknown else '')
