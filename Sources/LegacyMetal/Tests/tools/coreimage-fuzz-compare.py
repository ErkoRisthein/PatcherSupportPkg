#!/usr/bin/env python3
"""coreimage-fuzz-compare.py <means> <means> [...]: the renderings where the first GPU differs from the others.

The files come from coreimage-fuzz with MEANS=<file>. With two others that agree with each other, the first one is wrong."""
import collections
import sys

LIMIT = 0.02


def load(path):
    rows = {}
    for line in open(path):
        words = line.split()
        rows[words[0], int(words[1])] = [float(word) for word in words[2:]]
    return rows


def differ(a, b):
    return any(abs(x - y) > LIMIT * max(1, abs(y)) for x, y in zip(a, b))


runs = [load(path) for path in sys.argv[1:]]
if len(runs) < 2:
    sys.exit(__doc__)
found = collections.defaultdict(list)
shared = [key for key in runs[0] if all(key in run for run in runs[1:])]
for key in shared:
    if all(differ(runs[0][key], run[key]) for run in runs[1:]):
        alike = len(runs) == 2 or not any(differ(runs[1][key], run[key]) for run in runs[2:])
        found[key[0]].append(f'{key[1]}{"" if alike else "?"}')
for name, seeds in sorted(found.items(), key=lambda item: -len(item[1])):
    print(f'{name}: {len(seeds)} ({", ".join(seeds[:20])})')
print(f'{len(shared)} renderings in all files; {sum(map(len, found.values()))} of them differ, from {len(found)} filters (?: the others differ from each other too)')
