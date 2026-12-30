# floorpack.py <floordump's folder> <outdir>: packs what floordump.dylib saved: the buffers of draw 0 (gzip), draws.txt, and quads.bin.gz
import sys, os, gzip, shutil, struct, array, collections
src, out = sys.argv[1:3]; W, H = 1024, 640; os.makedirs(out, exist_ok=True)
for f in sorted(os.listdir(src + '/pass0/draw000')):
    if f.endswith('.bin') and f.startswith('buffer'): open(f'{out}/{f}.gz', 'wb').write(gzip.compress(open(f'{src}/pass0/draw000/{f}', 'rb').read(), 9, mtime=0))
shutil.copy(src + '/pass0/draw000/draw.txt', out + '/draw000.txt'); shutil.copy(src + '/draws0.txt', out + '/draws.txt')
a = array.array('f'); a.frombytes(open(src + '/shared0.raw', 'rb').read())
number = lambda x, y: int(a[(y * W + x) * 16 + 11]) - 1 if a[(y * W + x) * 16 + 7] else -1
draws = collections.defaultdict(list); chosen = set()
for y in range(0, 600, 2):
    for x in range(0, 960, 2):
        n = [number(x + i, y + j) for j in (0, 1) for i in (0, 1)]
        if x % 16 == 0 and y % 16 == 0: chosen.add((x, y))       # an even grid over the picture
        for m in set(n) - {-1}: draws[m].append((n.count(m) == 4, x, y))
for m, q in draws.items():                                       # and of every draw 2 whole quads and 2 at its edges
    for whole in (True, False):
        k = [c[1:] for c in q if c[0] == whole]; chosen.update(k[len(k) // 3:][:1] + k[2 * len(k) // 3:][:1])
rows = bytearray(); count = 0
for x, y in sorted(chosen, key=lambda c: (c[1], c[0])):
    for j in (0, 1):
        for i in (0, 1):
            m = number(x + i, y + j); v = a[((y + j) * W + x + i) * 16:((y + j) * W + x + i) * 16 + 16]
            rows += struct.pack('<hhhh12f', x + i, y + j, m, int(v[7] == 1), *v[0:4], *v[4:7], *v[8:11], *v[12:14]); count += m >= 0
open(out + '/quads.bin.gz', 'wb').write(gzip.compress(bytes(rows), 9, mtime=0)); print(len(chosen), 'quads,', count, 'pixels drawn,', len(draws), 'draws')
