#!/usr/bin/env python3
# texture_values.py make|check <folder>: coordinates for the shader functions gen_textures.py wrote there, and whether their results are right.
# make writes <part>.in; compile.m runs each function on it, with textures whose texels follow texel(), and writes <part>.out. check compares:
# - the forms of one call that must give the same: 16-bit and 32-bit coordinates, constant and computed offsets, the shader's own sampler and
#   one passed in, textures of float and half, of int, uint, short and ushort, and the results of every other <folder> of the same set
#   (textures-kernel, -vertex, -fragment) unless the call takes its level from the neighbors;
# - reads, sizes, and samples and gathers of all but cubes with what the CPU gives (filtered ones have room for 8-bit weights);
# - writes with what compile.m then copies out of the texture.
# - atomics with the texel after all calls, whose operand depends on the texel alone; their return values depend on the order.
# LEAVE_OUT=c: not the filtered samples through the shader's own sampler (AMD's compiler gives it a steeper blend between levels).
# Not run: arrays of multisampled textures. Not checked: bias() outside fragment functions, which Metal leaves undefined.
# Known on Kepler: sample_compare at a level above 0 compares with level 0 (FIXES.md, limits).
import collections, glob, math, os, random, re, struct, sys

ITEMS, SPAN, SIDE, LEVELS = 64, 4 * 2048, 8, 4
FILTER_ROOM = {True: 1 / 128, False: 2}  # what two filtered samples of one place may differ by, for depth (0 to 1) and other textures (0 to 250): 8-bit weights
OFFSET = {'o.x': '3', 'o.xy': 'int2(3, -2)', 'o.xyz': 'int3(3, -2, 1)'}
def texel(x, y, z, level, lane): return (x * 7 + y * 13 + z * 29 + level * 53 + lane * 71) % 251
def inputs():
    random.seed(7)
    u, n = [], []
    for i in range(ITEMS):
        w = i & 1  # the level: at level 1 the coordinates stay below 4
        u.append([random.randrange(-100, 400) / 256 + 1 / 1024 for _ in range(3)] + [random.randrange(0, 160) / 64])
        n.append([random.randrange(0, SIDE >> w) for _ in range(3)] + [w])
    def halfway(a, b):  # whether two pixels side by side select a level between two others, for 1 to 3 coordinates: there GPUs and samplers choose differently
        levels = [math.log2(math.hypot(*(SIDE * (x - y) for x, y in zip(a[:k], b[:k]))) or 1) for k in (1, 2, 3)]
        return any(0 < level < LEVELS - 1 and abs(level % 1 - 0.5) < 0.05 for level in levels)
    for i in range(0, ITEMS, 2):
        while halfway(u[i], u[i + 1]): u[i + 1][0] += 1 / 32
    return [[struct.unpack('f', struct.pack('f', v))[0] for v in row] for row in u], n

def packed(u, n): return b''.join(struct.pack('4f', *row) for row in u + n + [[3, -2, 1, 0]]).ljust(SPAN, b'\0')
def make(folder):
    block = packed(*inputs())
    for path in glob.glob(folder + '/[0-3].tsv'):
        count = sum(1 for _ in open(path))
        open(path[:-3] + 'in', 'wb').write(block * count)
        open(path[:-3] + 'out', 'wb').write(bytes(SPAN * count))

class Call:
    def __init__(self, text, kind):
        self.text, self.kind = text, kind
        self.texture, self.texel, self.access, self.name, arguments = re.match(r'(\w+)<(\w+), access::(\w+)> (\w+)\((.*)\)$', text).groups()
        arguments = re.sub(r'ushort[23]?\(((?:[^()]|\([^()]*\))*)\)', r'\1', arguments)
        self.arguments = [OFFSET.get(a, 's' if a == 'c' else a) for a in re.split(r',\s*(?![^(]*\))', arguments)] if arguments else []
        self.isInteger = self.texel not in ('float', 'half')
        self.isRed = self.access == 'read_write' or self.texture.startswith('depth')
        given = ' '.join(self.arguments)
        self.takesLevelFromNeighbors = kind == 'fragment' and self.name in ('sample', 'sample_compare') and 'level(' not in given and 'gradient' not in given
        # a GPU may approximate the level of a 3D gradient, another way in each kind of function (OpenGL allows the sum of the axes for the length)
        self.key = (self.texture, self.isInteger, self.name, tuple(self.arguments), self.takesLevelFromNeighbors, kind if 'gradient3d' in given else '')
    def place(self, n):  # the texel of a read, write or atomic
        cube, one, deep = 'cube' in self.texture, '1d' in self.texture or 'buffer' in self.texture, '3d' in self.texture or 'array' in self.texture
        if self.texture.endswith('_ms'): return n[0], n[1], (n[0] + n[2]) % 4  # compile.m draws the samples like layers
        return n[0], 0 if one else n[1], (n[2] * deep * 6 + (n[0] + n[1]) % 6) if cube else n[2] * deep
    def expected(self, u, n, calls):  # up to 4 lanes, or None: no reference; calls: how many had this texel
        size = lambda level: 64 if self.texture == 'texture_buffer' else SIDE >> level
        flat, cube, one, volume, array = self.texture.replace('depth', 'texture'), 'cube' in self.texture, '1d' in self.texture or 'buffer' in self.texture, '3d' in self.texture, 'array' in self.texture
        a = self.arguments
        if self.name.startswith('get_'):
            level = n[3] if a == ['n.w'] else 0
            v = {'get_width': size(level), 'get_height': size(level), 'get_depth': size(level), 'get_array_size': 8, 'get_num_samples': 4, 'get_num_mip_levels': 1 if one else LEVELS}.get(self.name)
            return None if v is None else [v] * 4
        scale = 256 if self.texture.startswith('depth') else 1
        def fetch(x, y, z, level):
            if self.isRed: v = texel(x, y, z, level, 0) / scale; return [v] * 4 if scale > 1 else [v, 0, 0, 1]
            return [texel(x, y, z, level, c) for c in range(4)]
        layer = n[2] if array else 0
        color = [c + n[0] + (0 if one else n[1] * 8) for c in (1, 2, 3, 4)]
        if self.name == 'write': return [c if i == 0 or not self.isRed else 0 for i, c in enumerate(color)]
        if self.name.startswith('atomic'):
            old, c = int(fetch(*self.place(n), 0)[0]), color[0]
            return [{'load': old, 'store': c, 'exchange': c, 'compare_exchange_weak': old if n[0] & 1 else c, 'fetch_add': old + calls * c, 'fetch_sub': old - calls * c, 'fetch_and': old & c,
                     'fetch_or': old | c, 'fetch_xor': old ^ c if calls & 1 else old, 'fetch_min': min(old, c), 'fetch_max': max(old, c)}[self.name[len('atomic_'):]]]
        if self.name == 'read':
            return fetch(*self.place(n), n[3] if 'n.w' in a else 0)
        if self.name not in ('sample', 'gather', 'sample_compare', 'gather_compare') or cube or self.takesLevelFromNeighbors or any(re.match('gradient|min_lod|bias', v) for v in a): return None
        dimensions = 1 if one else 3 if volume else 2
        offset = next(([int(v) for v in re.findall(r'-?\d+', re.sub(r'int\d', '', v))] for v in a if re.match(r'int[23]\(|3$', v)), [0] * 3)
        reference = u[0] * 3 - math.floor(u[0] * 3)
        value = (lambda t: [1.0 if reference < t[0] else 0.0] * 4) if self.name.endswith('compare') else lambda t: t
        def at(position, level):  # the texel at integer coordinates, which repeat
            p = [(position[k] + offset[k]) % size(level) if k < dimensions else 0 for k in range(3)]
            return value(fetch(p[0], p[1], p[2] if volume else layer, level))
        if self.name.startswith('gather'):
            x, y = (math.floor(u[k] * SIDE - 0.5) for k in (0, 1))
            lane = 1 if 'component::y' in a else 0
            return [at((x, y + 1, 0), 0)[lane], at((x + 1, y + 1, 0), 0)[lane], at((x + 1, y, 0), 0)[lane], at((x, y, 0), 0)[lane]]
        level = min(u[3], LEVELS - 1) if 'level(u.w)' in a and not one else 0
        def filtered(level):
            if self.isInteger: return at([math.floor(u[k] * size(level)) for k in range(3)], level)
            p = [u[k] * size(level) - 0.5 for k in range(3)]
            total = [0.0] * 4
            for corner in range(1 << dimensions):
                weight, q = 1.0, []
                for k in range(3):
                    f, up = p[k] - math.floor(p[k]), corner >> k & 1
                    q.append(math.floor(p[k]) + up)
                    if k < dimensions: weight *= f if up else 1 - f
                total = [t + weight * v for t, v in zip(total, at(q, level))]
            return total
        if self.isInteger: return filtered(int(math.floor(level + 0.5 - 1e-6)))
        low = int(level)
        return [(1 - level + low) * x + (level - low) * y for x, y in zip(filtered(low), filtered(min(low + 1, LEVELS - 1)))]

def results(folder):
    kind = folder.rstrip('/').rsplit('-', 1)[-1]
    for path in sorted(glob.glob(folder + '/[0-3].tsv')):
        ran = set(re.findall(r'^RAN (\w+)', open(path[:-3] + 'log', errors='replace').read(), re.M))
        out = open(path[:-3] + 'out', 'rb')
        for number, row in enumerate(open(path)):
            name, result, text = row.rstrip('\n').split('\t')
            out.seek(number * SPAN)
            data = out.read(ITEMS * 16)
            if 'bias(' in text and kind != 'fragment': continue  # only fragment functions have one
            if name in ran and (result != 'void' or '> write(' in text or '> atomic' in text): yield Call(text, kind), [struct.unpack_from('4f', data, i * 16) for i in range(ITEMS)]

def check(folder):
    u, n = inputs()
    groups, wrong, checked = collections.defaultdict(list), [], 0
    here = folder.rstrip('/').rsplit('-', 1)[-1]
    others = [f for f in sorted(glob.glob(folder.rstrip('/').rsplit('-', 1)[0] + '-*')) if os.path.exists(f + '/0.out')
              and open(f + '/0.in', 'rb').read(SPAN) == packed(u, n)]  # not one that ran with other inputs, of an older version
    for f in others:
        for call, got in results(f): groups[call.key].append((call, got))
    for members in groups.values():
        first, base = min(members, key=lambda m: (m[0].access == 'read_write', m[0].texel not in ('float', 'uint'), 'ushort' in m[0].text, 'o.x' in m[0].text, '(c' in m[0].text))
        for call, got in members:
            if call.kind != here or (os.environ.get('LEAVE_OUT') == 'c' and not call.isInteger and re.search(r'> sample(_compare)?\(c\b', call.text)): continue
            lanes = 1 if call.isRed and call.name in ('read', 'sample', 'write') or call.name.startswith('atomic') else 4
            checked += 1
            isFiltered = not call.isInteger and call.name in ('sample', 'sample_compare')
            room = lambda v: 0 if call.isInteger else FILTER_ROOM[scaleless(call)] if isFiltered else 0 if call.texel == first.texel else abs(v) / 512 + 0.01
            for i in range(ITEMS):
                if any(not abs(x - y) <= room(y) for x, y in zip(got[i][:lanes], base[i][:lanes])):
                    wrong.append(f'{call.text}: item {i} gives {got[i][:lanes]}, but {first.kind} {first.text} {base[i][:lanes]}'); break
            places = collections.Counter(call.place(v) for v in n)
            want = [call.expected(u[i], n[i], places[call.place(n[i])]) for i in range(ITEMS)]
            if want[0] is None: continue
            for i in range(ITEMS):
                limit = (0.03 if scaleless(call) else 6) if isFiltered else abs(want[i][0]) / 512 if call.texel == 'half' else 0
                if any(not abs(x - y) <= limit for x, y in zip(got[i], want[i])):
                    wrong.append(f'{call.text}: item {i} (u {u[i]}, n {n[i]}) gives {list(got[i])}, the CPU {want[i]}'); break
    open(folder + '/wrong.txt', 'w').write('\n'.join(wrong) + '\n' * bool(wrong))
    print(f'{checked} functions compared in {len(groups)} groups with {", ".join(os.path.basename(f) for f in others)}: {len(wrong)} differ{": " + folder + "/wrong.txt" if wrong else ""}')
def scaleless(call): return call.texture.startswith('depth')  # results from 0 to 1

if __name__ == '__main__': {'make': make, 'check': check}[sys.argv[1]](sys.argv[2])
