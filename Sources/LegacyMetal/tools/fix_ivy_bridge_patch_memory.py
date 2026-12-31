#!/usr/bin/env python3
"""fix_ivy_bridge_patch_memory.py <AppleIntelHD4000GraphicsMTLDriver>: gives tessellated functions their own part of the vertex memory (i155).

The driver divides the GPU's vertex memory (32 blocks of 8 KB) between vertex, hull and domain functions, one part after another. It says where the
hull functions' part ends instead of where it starts, and the same for the domain functions' part, so that one is too far back by its own size. From
256 bytes a corner on (10 values of four numbers that the function hands on), it goes past the last block: the likely cause of a
GPU hang. The parts themselves are right, they fit into the 32 blocks. Haswell's driver does it right.
Stops if the two instructions aren't found once each; sign the file afterwards.
"""
import sys

PLACES = (
    # leal 2(%r11,%r14), %edi: the 2 blocks of constants + the hull functions' part + the vertex functions' -> leal 2(%r14), %edi; nop
    (bytes.fromhex("438d7c3302" "89f8" "83e01f"), bytes.fromhex("418d7e02" "90" "89f8" "83e01f")),
    # addl %r9d, %edi: ... + the domain functions' part -> addl %r11d, %edi: ... + the hull functions'
    (bytes.fromhex("4401cf" "83e71f"), bytes.fromhex("4401df" "83e71f")),
)

path = sys.argv[1]
data = open(path, "rb").read()
found = [data.count(old) for old, _ in PLACES]
if found != [1, 1]:
    sys.exit(f"{path}: {found} places that divide the vertex memory, want one of each: not a driver build this knows")
for old, new in PLACES:
    assert len(old) == len(new)
    data = data.replace(old, new)
open(path, "wb").write(data)
print(f"{path}: hull and domain functions' parts of the vertex memory start where the part before ends")
