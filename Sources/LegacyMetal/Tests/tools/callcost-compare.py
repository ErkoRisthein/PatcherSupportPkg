#!/usr/bin/env python3
"""callcost-compare.py [--all] <base> <other>...: compares the output of callcost on several builds, and lists what costs clearly more than on the first.

Each is a file, or several runs of one build with + between them (the best of them counts): callcost-compare.py plain1+plain2+plain3 ours1+ours2+ours3
Clearly more: CPU 1.5 times and 150 ns, GPU 1.25 times and 200 ns; also what only one of them can do. --all lists everything."""
import sys

def read(files):
    best = {}
    for name in files.split("+"):
        for line in open(name):
            parts = line.rstrip("\n").split("\t")
            if len(parts) != 3:
                if "ERROR" in line: print(f"{name}: {line.strip()}")
                continue
            values = [float(x) if x.isdigit() else None for x in parts[1:]]
            old = best.setdefault(parts[0], values)
            best[parts[0]] = [min((x for x in pair if x is not None), default=None) for pair in zip(old, values)]
    return best

def clearly_more(value, base, times, least):
    return value is not None and base is not None and value > base * times and value - base > least

arguments = sys.argv[1:]
show_all = "--all" in arguments
builds = [read(a) for a in arguments if a != "--all"]
if len(builds) < 2: sys.exit(__doc__)
names = list(dict.fromkeys(name for build in builds for name in build))
width = max(map(len, names), default=0)
listed = 0
print(" " * width + "CPU ns".rjust(11) * len(builds) + "GPU ns".rjust(11) * len(builds))
for name in names:
    rows = [build.get(name, [None, None]) for build in builds]
    base = rows[0]
    more = any(clearly_more(r[0], base[0], 1.5, 150) or clearly_more(r[1], base[1], 1.25, 200) or (r[0] is None) != (base[0] is None) for r in rows[1:])
    listed += more
    if more or show_all:
        print(f"{name:{width}}" + "".join(("-" if r[i] is None else f"{r[i]:.0f}").rjust(11) for i in (0, 1) for r in rows))
print(f"{listed} of {len(names)} cost clearly more than on the first, or work on one side only")
