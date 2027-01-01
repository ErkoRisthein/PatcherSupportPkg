#!/usr/bin/env python3
"""fix_kepler_driver.py <GeForceMTLDriver>: eight changes to the Kepler driver's file, the guard bands (n20, n23), the depth clamp (n70), the pauses in
its command programs (n66), the last layer of cube arrays (n94), buffers bound for stages that don't read them (n106), the base instance
after a texture change (n107), constants bound for all stages in copies (n112) and pixels of tessellated draws that start too early (n106).

The driver sets SET_VIEWPORT_CLIP_CONTROL (method 0x193c) to 0x49d, or 0xc9d before a viewport is set. Bit 7 makes the viewport itself the
guard band, so triangles across its edge are drawn as fans and edge pixels run the fragment function more than once; bit 10 culls wide
points whose center is outside. Both bits are cleared at the 10 places of each value. LegacyMetalCompat/Kepler.m adds the other half,
scissors that keep drawing inside smaller viewports, when it finds the driver changed.

Bit 0 of that value has the GPU clamp depth to [0, 1] when clipping is off, instead of to the viewport's depth range (n70). The driver ORs
its clip mode into the value; those bits don't overlap, so XOR gives the same and lets LegacyMetalCompat take bit 0 out where it's needed.

The programs the driver loads into the GPU's command processor (MME) select a constant buffer and, when it's another one than before, send
PIPE_NOP (method 0x1a2c) three times. While fragments run a loop and read a `device` buffer, that ends in an MMU fault at address 0 and the
GPU is lost. The driver's second set of these programs, for other chips, has no PIPE_NOP there. The 13 groups of three become r0 = 0.
The driver also sends one right after STORE_ZCULL (method 0x1464), when a pass with a depth texture ends, and after INVALIDATE_ZCULL (0x1958),
when a pass starts with an empty region of the coarse depth test. Pixels of the pass before may still run then, so these 3 become NO_OPERATION.

Shaders write to a texture, and read a read_write one, through a record with the last layer they may use. The driver multiplies the layers by 6
for cubes (texture type 5) and for cube arrays (6), whose count has the faces in it already: a cube array of 8 gets 287 instead of 47, and
an index past its end reads or overwrites the memory behind the texture, or ends in an MMU fault. Now it multiplies for type 5 only.

Each constant buffer of the vertex function is bound for the vertex stage and both tessellation stages, and each render pipeline unbinds the
slots it doesn't use for all of them. The stages that don't read any never use these up, and after some hundred the GPU reads other constants
for pixels that still run: wrong pixels, wrong addresses, GPU errors. Unbinding isn't needed, as a pipeline binds the slots it uses. So the
function for it now adds one command to the pipeline's instead: it writes to the scratch register 127 (method 0x35fc), which nothing else
uses, how far the methods of the stage that reads them are from the vertex stage's: 0, or 0x10 (0x40 bytes) for the evaluation stage of one
that tessellates. The program that binds (macro 0x51, one version for some chips and one for the others) adds that and binds for this stage
only. LegacyMetalCompat/Kepler.m has the buffers bound again when the stage changes.

A draw's base vertex and instance are written into the constant buffer selected at the time, which has to be the vertex function's. A byte of
the renderer (0x942) says that another one was selected since, if the pipeline uses these numbers (bytes 0x6e68 and 0x6e69). The function that
sends changed textures selects the fragment function's, and clears the byte after it (0x943, "textures changed"), but doesn't set this one.
Now it does; a shorter end of its loop over the two stages makes the room.

The driver's own draws for copies bind its table of constants for all five stages, too, though they have a vertex and a fragment function only:
three of five bindings that no stage uses up. The function that binds it is called with its object in r15 by the ten copy routines and by nobody
else; for those it now stops after two stages. The code for this is where the function that unbinds was.

In tessellated draws, a pixel's first read of a constant now and then came from an older binding (19 of 64 million slow draws). When the
program that binds the pixels' buffers (macro 0x4a) sends the last command, the binding itself, twice, none of 90 million does. Why, and why
only with tessellation, isn't known. The second binding costs 9 ns, so only pipelines that tessellate do it, which scratch 127 says.

Done here rather than in memory: macOS may end a process that rewrites its code pages. Stops if not all places are there; sign the file
afterwards.
"""
import hashlib
import struct
import sys

# movl $0x49d, %eax; orl (after: xorl) 0xad0(%rdi), %eax  /  movl $0xc9d, %eax; movq 0x20(%rdi), %r8
CLIP = ((bytes.fromhex("b89d0400000b87"), bytes.fromhex("b81d0000003387")), (bytes.fromhex("b89d0c00004c8b"), bytes.fromhex("b81d0800004c8b")))
# movl $1, %r12d; testb $1, %r10b; movb $1, %r10b; je to the loop's start; movb $0, 0x943(%r15); movq $0, 0x948(%r15)  (after: xorl $1, %r12d;
# jne to the loop's start; movq %r12, 0x948(%r15); cmpw %r12w, 0x6e68(%r15); setne %r12b; movw %r12w, 0x942(%r15); nop)
TEXTURES = (bytes.fromhex("41bc0100000041f6c20141b2010f8413ffffff41c687430900000049c7874809000000000000"),
            bytes.fromhex("4183f4010f851cffffff4d89a748090000664539a7686e0000410f95c4664589a74209000090"))
EACH = 10

# cmpq $2, %rax (the type - 5; after: $1); leal (%rsi,%rsi,2), %eax; cmovael %edx, %eax; decl %eax
CUBE_LAYERS = (bytes.fromhex("4883f8028d04760f43c2ffc8"), bytes.fromhex("4883f8018d04760f43c2ffc8"))

# "method 0x1a2c, send 0" and "r0 = 0"; bit 7 ends the program after the next word and stays
PIPE_NOP, NOTHING, LAST = 0x01A2C071, 0x00000011, 0x80
GROUPS = 13
# The commands for it in front of "PIPE_NOP 0" and what follows it from now on, "NO_OPERATION 0"
ZCULL = ((0x20010656, 1), (0x20010519, 2))  # INVALIDATE_ZCULL, STORE_ZCULL and in how many places
SEND_PIPE_NOP, SEND_NOTHING = 0x2001068B, 0x20010040

# The function (the commands %rdi, a stage's shader or NULL %rsi, the stage %edx) that unbinds: its first bytes. After: cmpl $2, %edx; jne to
# the end; movq 8(%rdi), %rax; movl $0x20010d7f, (%rax); xorl %ecx, %ecx; testq %rsi, %rsi; setne %cl; shll $4, %ecx; movl %ecx, 4(%rax);
# addq $8, %rax; movq %rax, 8(%rdi); retq
UNBIND = (bytes.fromhex("554889e54885f6747383bed808000000746a4531c049c7c2e1ffffff4531c9428a8c16ff0800"),
          bytes.fromhex("83fa027520488b4708c7007f0d012031c94885f60f95c1c1e1048948044883c00848894708c3"))

# The function that binds the driver's table for five stages (4 bytes of a table each): its start, where its loop starts and where it ends. After
# (r11: 4 bytes a stage): at 0x0a a jump to AT_START, at 0x78 one to AT_LOOP, at 0xeb cmpq %r11, %rcx. The two pieces do what the jumps
# replaced, and end with a jump back.
TABLE = ((0x00, bytes.fromhex("554889e5415741564154534c8b66084c8b7620")), (0x78, bytes.fromhex("49b86e0e03a000000100")),
         (0xe4, bytes.fromhex("83c2e04883c1044883f91475a64829d04989")))
# pushq %rbx; movq 8(%rsi), %r12; movl $0x14, %ebx; cmpq %rdi, %r15; jne over the next; movl $8, %ebx
AT_START = bytes.fromhex("534c8b6608bb140000004939ff7505bb08000000")
AT_LOOP = bytes.fromhex("49b86e0e03a0000001004989db")  # movabsq $0x10000a0030e6e, %r8; movq %rbx, %r11
COMPARE = bytes.fromhex("4c39d990")


def jump(at, to):
    return b"\xe9" + struct.pack("<i", to - at - 5)


def add(to, register, number, then=1):  # r[to] = r[register] + number; then: 4 sends it, too
    return 1 | then << 4 | to << 8 | register << 11 | (number & 0x3FFFF) << 14


BIND = 0x22410021  # "method 0x2410, then every 0x20", six words before the end
ONE_STAGE = [0x035FC115, BIND | 1 << 11]  # r1 = scratch 127; method 0x2410 + r1
# macro 0x51: words, their SHA-256, and by position what takes a word's place. Three sends for the stages become one, and an addition that
# took two instructions takes one.
BINDERS = (
    (70, "6d56efab9a934ca1", {62: [], 63: [], 64: ONE_STAGE, 65: [add(7, 7, 1, 4) | LAST], 66: [NOTHING], 67: []}),
    (78, "17bfd27ca44e3932", {19: [], 20: [], 21: [], 66: [], 72: ONE_STAGE, 73: [add(6, 6, 1, 4) | LAST], 74: [NOTHING], 75: []}))

# macro 0x4a, for the pixels' constant buffers, in the version for GK104 and its like. It ends with "method 0x2490, a step" and the word for it.
# Now it reads scratch 127 first, and where the pipeline tessellates it jumps to a copy without the step, which sends the word twice. A draw with
# many buffers waits for this program, 1 ns per instruction, so two others go: they only loaded a number that the next one can add itself. The
# PIPE_NOPs' words make the room. The version for GK110 and GK208 stays as it is: nobody could try the change on one.
PIXEL_BIND, NO_STEP, SEND = 0x064900A1, 0x02490021, add(0, 7, 1, 4)
PIXEL_BINDER = (62, 58, "6f160541cee27b82", {
    10: [], 11: [], 12: [], 35: [], 36: [add(1, 7, -0x12, 1)], 51: [0x035FC115, 0x06380021], 52: [],
    58: [3 << 14 | 1 << 11 | 0x37, PIXEL_BIND], 59: [SEND, NO_STEP, SEND | LAST, SEND]})


def edited(words, edits):  # a program with these edits, as long as before; its jumps (operation 7) go where they went
    at, new = [], []
    for i, word in enumerate(words):
        at.append(len(new))
        new += edits.get(i, [word])
    for i, word in enumerate(words):
        if word & 7 == 7:
            new[at[i]] = word & 0x3FFF | at[i + (word >> 14)] - at[i] << 14
    return new + [NOTHING] * (len(words) - len(new))


path = sys.argv[1]
data = open(path, "rb").read()
for old, new in (*CLIP, TEXTURES):
    if data.count(old) != EACH or data.count(new):
        sys.exit(f"{path}: {data.count(old)} places with {old.hex()}, want {EACH}: not a driver build this knows")
    data = data.replace(old, new)

table = data.find(TABLE[0][1])
if any(data.count(old) != 1 or data.find(old) != table + at for at, old in TABLE):
    sys.exit(f"{path}: not the function that binds the driver's table: not a driver build this knows")
room = data.find(UNBIND[0]) + len(UNBIND[1]) + 15 & ~15
for old, new in (CUBE_LAYERS, UNBIND):
    if data.count(old) != 1 or data.count(new):
        sys.exit(f"{path}: {data.count(old)} places with {old.hex()}, want 1: not a driver build this knows")
    data = data.replace(old, new)

loop = room + len(AT_START) + 5
data = bytearray(data)
for at, new in ((table + 0x0A, jump(table + 0x0A, room)), (table + 0x78, jump(table + 0x78, loop) + b"\x90" * 5), (table + 0xEB, COMPARE),
                (room, AT_START + jump(loop - 5, table + 0x0F)), (loop, AT_LOOP + jump(loop + len(AT_LOOP), table + 0x82))):
    data[at : at + len(new)] = new
data = bytes(data)

words = list(struct.unpack(f"<{len(data) // 4}I", data[: len(data) // 4 * 4]))
groups = [i for i in range(len(words) - 2) if all(w & ~LAST == PIPE_NOP for w in words[i : i + 3])]
if len(groups) != GROUPS:
    sys.exit(f"{path}: {len(groups)} groups of three PIPE_NOP, want {GROUPS}: not a driver build this knows")
for i in groups:
    words[i : i + 3] = [NOTHING | w & LAST for w in words[i : i + 3]]
for method, places in ZCULL:
    found = [i for i in range(len(words) - 3) if words[i : i + 4] == [method, 0, SEND_PIPE_NOP, 0]]
    if len(found) != places:
        sys.exit(f"{path}: {len(found)} times PIPE_NOP after {method:#x}, want {places}: not a driver build this knows")
    for i in found:
        words[i + 2] = SEND_NOTHING
for length, digest, edits in BINDERS:
    ends = [i + 6 for i in range(len(words)) if words[i] == BIND]
    found = [i - length for i in ends if hashlib.sha256(struct.pack(f"<{length}I", *words[i - length : i])).hexdigest()[:16] == digest]
    if len(found) != 1:
        sys.exit(f"{path}: {len(found)} times macro 0x51 of {length} words, want 1: not a driver build this knows")
    words[found[0] : found[0] + length] = edited(words[found[0] : found[0] + length], edits)
length, last, digest, edits = PIXEL_BINDER
starts = [i - last for i in range(last, len(words)) if words[i] == PIXEL_BIND]
found = [i for i in starts if hashlib.sha256(struct.pack(f"<{length}I", *words[i : i + length])).hexdigest()[:16] == digest]
if len(found) != 1:
    sys.exit(f"{path}: {len(found)} times macro 0x4a of {length} words, want 1: not a driver build this knows")
words[found[0] : found[0] + length] = edited(words[found[0] : found[0] + length], edits)
data = struct.pack(f"<{len(words)}I", *words) + data[len(words) * 4 :]

open(path, "wb").write(data)
print(f"{path}: viewport clip control changed at {EACH * len(CLIP)} places, PIPE_NOP taken out at {GROUPS + sum(places for _, places in ZCULL)}, layers of cube arrays corrected, "
      f"buffers bound for one stage, base instance kept after textures at {EACH}, constants of copies bound for two stages, those of pixels twice")
