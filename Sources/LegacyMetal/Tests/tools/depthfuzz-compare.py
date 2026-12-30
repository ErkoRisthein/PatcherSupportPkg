#!/usr/bin/env python3
"""depthfuzz-compare.py <first run> <second run> [lines]: the checks of two depthfuzz runs that only the second gets wrong.

Grouped by format, kind of texture and way of reading, most frequent first. A kind that both runs mostly get wrong can show up by chance."""
import collections
import re
import sys


def load(path):
    checks = {}
    for line in open(path, errors='replace'):
        match = re.match(r'(\d+\.\d+) (.*?) \| (.*?): (.*)', line.strip())
        if match:
            checks[match[1]] = match.groups()[1:]
    return checks


def right(check):
    return check[2] == 'right'


def kind(check):
    texture, how, _ = check
    words = ' '.join(texture.split()[:2])
    for word in ('only drawn', 'only read', 'in a heap'):
        if word in texture:
            words += ' ' + word
    return words + ', ' + re.sub(r'level (\d+) slice \d+', lambda level: 'level ' + ('2+' if int(level[1]) > 1 else level[1]), how)


first, second = load(sys.argv[1]), load(sys.argv[2])
both = [key for key in first if key in second]
worse = [key for key in both if right(first[key]) and not right(second[key])]
better = [key for key in both if right(second[key]) and not right(first[key])]
print('%d checks in both runs. The first gets %d wrong, the second %d; only the second %d, only the first %d.' % (
    len(both), sum(not right(first[key]) for key in both), sum(not right(second[key]) for key in both), len(worse), len(better)))
totals = collections.Counter(kind(second[key]) for key in both)
wrong_before = collections.Counter(kind(first[key]) for key in both if not right(first[key]))
examples = {}
for key in worse:
    examples.setdefault(kind(second[key]), key)
for name, count in collections.Counter(kind(second[key]) for key in worse).most_common(int(sys.argv[3]) if len(sys.argv) > 3 else 25):
    print('%5d of %5d  %s (the first gets %d wrong)  e.g. %s: %s' % (
        count, totals[name], name, wrong_before[name], examples[name], second[examples[name]][2][:90]))
