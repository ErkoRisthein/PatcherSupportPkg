#!/usr/bin/env python3
"""fix_haswell_scratch.py <AppleIntelHD5000GraphicsMTLDriver>: lets a fragment function use 64 KB of private memory per thread on the Iris Pro (i92).

The driver takes private memory from each command buffer's 1 MB heap, next to the shaders, and refuses a pipeline that needs more than 520 KB
("Compilation failed"). The Iris Pro has two slices and needs memory for 16 pixel threads at least, so 32 KB was the most. The heap becomes
1.25 MB, and a pipeline may need up to 1032 KB. The limit from which the driver gives the stages fewer threads stays, so pipelines that worked
get the same memory as before. Stops if a place isn't found exactly once (the heap size: twice); sign the file afterwards.
"""
import sys

OLD_HEAP, NEW_HEAP = (0x100000).to_bytes(4, "little"), (0x140000).to_bytes(4, "little")
OLD_LIMIT, NEW_LIMIT = (0x82001).to_bytes(4, "little"), (0x102001).to_bytes(4, "little")
OTHER_HEAPS = b"".join(size.to_bytes(4, "little") for size in (0x80000, 0x40000, 0x20000, 0x80000))
PLACES = (
    (bytes.fromhex("48bf00040000") + OLD_HEAP, bytes.fromhex("48bf00040000") + NEW_HEAP, 1),  # movabsq: size and flags of the heap's buffers
    (OLD_HEAP + OTHER_HEAPS, NEW_HEAP + OTHER_HEAPS, 2),  # IntelStateHeaps::kHeapSizes and kHeapViewSizes
    (b"\x3d" + OLD_LIMIT, b"\x3d" + NEW_LIMIT, 1),  # allocatePerUnitThreadCount, cmpl %eax: what the stages need at least
    (b"\x81\xfe" + OLD_LIMIT, b"\x81\xfe" + NEW_LIMIT, 1),  # cmpl %esi: what they get
)

path = sys.argv[1]
data = open(path, "rb").read()
for old, new, count in PLACES:
    if data.count(old) != count:
        sys.exit(f"{path}: {data.count(old)} places with {old.hex()}, want {count}: not a driver build this knows")
    data = data.replace(old, new)
open(path, "wb").write(data)
print(f"{path}: 64 KB of private memory per pixel thread")
