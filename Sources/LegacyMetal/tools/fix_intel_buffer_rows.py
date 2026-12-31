#!/usr/bin/env python3
"""fix_intel_buffer_rows.py <AppleIntelHD4000GraphicsMTLDriver or AppleIntelHD5000GraphicsMTLDriver>: describes device buffers with rows of 16 bytes (i154).

For draws, the driver keeps one description of each buffer that is bound at offset 0, and shares it between constants and device buffers. The two
differ in one thing, the rows: 16 bytes for constants, 5 for device buffers, whose reads and writes don't look at them. So constants of a buffer that
was bound as a device buffer first came from the wrong place: row 1 from byte 5. With rows of 16 bytes both descriptions are the same.
Stops if the code isn't found in exactly two places (updateUAVTable and getUAVSurfaceState); sign the file afterwards.
"""
import sys

SIZE_BITS, ROW_BITS = (0x7FE00000).to_bytes(4, "little"), b"\x0f"  # of the third and fourth byte quartet: the size's upper part, and 16 - 1
NOTHING = bytes.fromhex("0f1f440000")
PLACES = (
    # shrl $21, %ecx; andl $0x3ff, %ecx; shlq $53, %rcx; orq %rcx, %rbx; btsq $34, %rbx
    (bytes.fromhex("c1e915" "81e1ff030000" "48c1e135" "4809cb" "480fbaeb22"),
     # andl $0x7fe00000, %ecx; orl $15, %ecx; shlq $32, %rcx; orq %rcx, %rbx
     bytes.fromhex("81e1") + SIZE_BITS + bytes.fromhex("83c9") + ROW_BITS + bytes.fromhex("48c1e120" "4809cb") + NOTHING),
    # the same with %eax and %rsi
    (bytes.fromhex("c1e815" "25ff030000" "48c1e035" "4809c6" "480fbaee22"),
     bytes.fromhex("25") + SIZE_BITS + bytes.fromhex("83c8") + ROW_BITS + bytes.fromhex("48c1e020" "4809c6") + NOTHING),
)

path = sys.argv[1]
data = open(path, "rb").read()
found = sum(data.count(old) for old, _ in PLACES)
if found != 2:
    sys.exit(f"{path}: {found} places that describe device buffers, want 2: not a driver build this knows")
for old, new in PLACES:
    assert len(old) == len(new)
    data = data.replace(old, new)
open(path, "wb").write(data)
print(f"{path}: device buffers are described like constants")
