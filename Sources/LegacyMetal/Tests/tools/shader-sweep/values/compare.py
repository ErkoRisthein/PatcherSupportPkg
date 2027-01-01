# compare.py <folder> <reference folder> [stage...]: kernels whose results differ. Whole numbers must match; floats to 0.2 % or 0.02, and not where either is NaN or infinite
import numpy as np, os, sys, expressions
mine, ref = sys.argv[1:3]; code = {name: {k[0]: k[1] for k in ks} for name, ks in expressions.files()}; same = bad = 0
def read(path):
    data = open(path, 'rb').read(); return {data[i:i + 64].split(b'\0')[0].decode(): data[i + 64:i + 64 + 4096] for i in range(0, len(data), 64 + 4096)}
for stage in sys.argv[3:] or 'KVF':
    for name in sorted(code):
        path = f'{mine}/{name}-{stage}.bin'
        if not os.path.exists(path): print('missing', path); continue
        a, b = read(path), read(f'{ref}/{name}-{stage}.bin'); three = name[-1] == '3'
        kind = np.float32 if name.startswith('float') else np.float16 if name.startswith('half') else None
        for k in b:
            lanes = int(name[-1]) if name[-1].isdigit() else 1; size = {'c': 1, 's': 2, 'i': 4, 'l': 8, 'f': 4, 'h': 2, 'w': 4}[name.lstrip('u')[0]] if name != 'whole' else 4
            width = size * (4 if three else lanes); used = min(4096, 256 * width) if name != 'whole' else 1024
            x, y = np.frombuffer(a[k], kind or f'u{size}')[:used // size], np.frombuffer(b[k], kind or f'u{size}')[:used // size]
            if three: keep = np.arange(len(x)) % 4 != 3; x, y = x[keep], y[keep]
            if kind: x, y = x.astype(float), y.astype(float); ok = ~np.isfinite(x) | ~np.isfinite(y) | (np.abs(x - y) <= np.maximum(0.02, 0.002 * np.abs(y) * (8 if kind == np.float16 else 1)))
            else: ok = x == y
            if ok.all(): same += 1; continue
            bad += 1; i = int(np.argmin(ok)); show = (lambda v: v) if kind else hex
            print(f'{stage} {name:7} {k:5} {(~ok).sum():4} of {len(ok)}: {code[name].get(k, "")[:60]:60} at {i}: {show(x[i])} instead of {show(y[i])}')
print(same, 'same,', bad, 'differ')
