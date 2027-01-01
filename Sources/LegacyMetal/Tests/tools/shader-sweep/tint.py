#!/usr/bin/env python3
# tint.py <Tint's test folder> <out folder> [programs per file]: splits Tint's reference output (*.expected.msl, one or more programs each) and packs the programs that differ
# into Metal files, each in a namespace of its own: then Metal's headers are read once per file and not once per program. <out>/names.txt has where each came from.
import hashlib, os, re, sys
tests, out, per_file = sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 25
ENTRY = re.compile(r'^(?:\[\[[^\n]*\]\]\s*)?(kernel|fragment|vertex)\b', re.M)
programs, known, same, without = [], set(), 0, 0
for root, folders, files in os.walk(tests):
    folders.sort()
    for file in sorted(files):
        if not file.endswith('.expected.msl'): continue
        path = os.path.join(root, file)
        text = open(path, errors='replace').read()
        for part in re.split(r'(?=^//\n// \w+\n//\n)', text, flags=re.M):
            if 'SKIP:' in part or not ENTRY.search(part): without += bool(part.strip()); continue
            body = re.sub(r'^\s*(#include <metal_stdlib>|using namespace metal;)\s*$', '', part[part.index('#include <metal_stdlib>'):], flags=re.M).strip()
            digest = hashlib.md5(re.sub(r'\s+', ' ', re.sub(r'//[^\n]*', '', body)).encode()).digest()
            if digest in known: same += 1; continue
            known.add(digest)
            programs.append((os.path.relpath(path, tests)[:-len('.expected.msl')], body))
os.makedirs(os.path.join(out, 'msl'), exist_ok=True)
with open(os.path.join(out, 'names.txt'), 'w') as names:
    for start in range(0, len(programs), per_file):
        pieces = ['#include <metal_stdlib>\nusing namespace metal;\n']
        for k, (name, body) in enumerate(programs[start:start + per_file], start):
            pieces.append(f'namespace p{k} {{\n{body}\n}}\n'); names.write(f'p{k}\t{name}\n')
        open(os.path.join(out, 'msl', f'tint-{start // per_file:04}.metal'), 'w').write('\n'.join(pieces))
print(f'{len(programs)} programs in {-(-len(programs) // per_file)} files; {same} were the same as another, {without} parts had no function')
