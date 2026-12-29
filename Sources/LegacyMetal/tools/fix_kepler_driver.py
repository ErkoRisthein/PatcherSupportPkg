#!/usr/bin/env python3
"""fix_kepler_driver.py <GeForceMTLDriver>: widens the Kepler driver's guard bands in the file (n20, n23).

The driver sets SET_VIEWPORT_CLIP_CONTROL (method 0x193c) to 0x49d, or 0xc9d before a viewport is set. Bit 7 makes the viewport itself the
guard band, so triangles across its edge are drawn as fans and edge pixels run the fragment function more than once; bit 10 culls wide
points whose center is outside. Both bits are cleared at the 10 places of each value. LegacyMetalCompat/Kepler.m adds the other half,
scissors that keep drawing inside smaller viewports, when it finds the driver changed. Done here rather than in memory: macOS may end a
process that rewrites its code pages. Stops if the 20 places aren't all there; sign the file afterwards.
"""
import sys

# movl $0x49d, %eax; orl 0xad0(%rdi), %eax  /  movl $0xc9d, %eax; movq 0x20(%rdi), %r8
PLACES = ((bytes.fromhex("b89d0400000b87"), bytes.fromhex("b81d0000000b87")), (bytes.fromhex("b89d0c00004c8b"), bytes.fromhex("b81d0800004c8b")))
EACH = 10

path = sys.argv[1]
data = open(path, "rb").read()
for old, new in PLACES:
    if data.count(old) != EACH or data.count(new):
        sys.exit(f"{path}: {data.count(old)} places with {old.hex()}, want {EACH}: not a driver build this knows")
    data = data.replace(old, new)
open(path, "wb").write(data)
print(f"{path}: viewport clip control changed at {EACH * len(PLACES)} places")
