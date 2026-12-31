#!/usr/bin/env python3
"""fix_kepler_driver.py <GeForceMTLDriver>: four changes to the Kepler driver's file, the guard bands (n20, n23), the depth clamp (n70), the pauses in
its command programs (n66) and the last layer of cube arrays (n94).

The driver sets SET_VIEWPORT_CLIP_CONTROL (method 0x193c) to 0x49d, or 0xc9d before a viewport is set. Bit 7 makes the viewport itself the
guard band, so triangles across its edge are drawn as fans and edge pixels run the fragment function more than once; bit 10 culls wide
points whose center is outside. Both bits are cleared at the 10 places of each value. LegacyMetalCompat/Kepler.m adds the other half,
scissors that keep drawing inside smaller viewports, when it finds the driver changed.

Bit 0 of that value has the GPU clamp depth to [0, 1] when clipping is off, instead of to the viewport's depth range (n70). The driver ORs
its clip mode into the value; those bits don't overlap, so XOR gives the same and lets LegacyMetalCompat take bit 0 out where it's needed.

The programs the driver loads into the GPU's command processor (MME) select a constant buffer and, when it's another one than before, send
PIPE_NOP (method 0x1a2c) three times. While fragments run a loop and read a `device` buffer, that ends in an MMU fault at address 0 and the
GPU is lost. The driver's second set of these programs, for other chips, has no PIPE_NOP there. The 13 groups of three become r0 = 0.

Shaders write to a texture, and read a read_write one, through a record with the last layer they may use. The driver multiplies the layers by 6
for cubes (texture type 5) and for cube arrays (6), whose count has the faces in it already: a cube array of 8 gets 287 instead of 47, and
an index past its end reads or overwrites the memory behind the texture, or ends in an MMU fault. Now it multiplies for type 5 only.

Done here rather than in memory: macOS may end a process that rewrites its code pages. Stops if not all places are there; sign the file
afterwards.
"""
import struct
import sys

# movl $0x49d, %eax; orl (after: xorl) 0xad0(%rdi), %eax  /  movl $0xc9d, %eax; movq 0x20(%rdi), %r8
PLACES = ((bytes.fromhex("b89d0400000b87"), bytes.fromhex("b81d0000003387")), (bytes.fromhex("b89d0c00004c8b"), bytes.fromhex("b81d0800004c8b")))
EACH = 10

# cmpq $2, %rax (the type - 5; after: $1); leal (%rsi,%rsi,2), %eax; cmovael %edx, %eax; decl %eax
CUBE_LAYERS = (bytes.fromhex("4883f8028d04760f43c2ffc8"), bytes.fromhex("4883f8018d04760f43c2ffc8"))

# "method 0x1a2c, send 0" and "r0 = 0"; bit 7 ends the program after the next word and stays
PIPE_NOP, NOTHING, LAST = 0x01A2C071, 0x00000011, 0x80
GROUPS = 13

path = sys.argv[1]
data = open(path, "rb").read()
for old, new in PLACES:
    if data.count(old) != EACH or data.count(new):
        sys.exit(f"{path}: {data.count(old)} places with {old.hex()}, want {EACH}: not a driver build this knows")
    data = data.replace(old, new)

old, new = CUBE_LAYERS
if data.count(old) != 1 or data.count(new):
    sys.exit(f"{path}: {data.count(old)} places with {old.hex()}, want 1: not a driver build this knows")
data = data.replace(old, new)

words = list(struct.unpack(f"<{len(data) // 4}I", data[: len(data) // 4 * 4]))
groups = [i for i in range(len(words) - 2) if all(w & ~LAST == PIPE_NOP for w in words[i : i + 3])]
if len(groups) != GROUPS:
    sys.exit(f"{path}: {len(groups)} groups of three PIPE_NOP, want {GROUPS}: not a driver build this knows")
for i in groups:
    words[i : i + 3] = [NOTHING | w & LAST for w in words[i : i + 3]]
data = struct.pack(f"<{len(words)}I", *words) + data[len(words) * 4 :]

open(path, "wb").write(data)
print(f"{path}: viewport clip control changed at {EACH * len(PLACES)} places, PIPE_NOP taken out at {GROUPS}, layers of cube arrays corrected")
