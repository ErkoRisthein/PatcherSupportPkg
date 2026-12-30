"""Make a driver call one of its own functions through a pointer that our library beside it can set (Common/RedirectedCall.h).

usage: python3 redirect_calls.py <in> <out> <function's symbol> <number of calls>
Every call of the function goes to a stub in the free space between the load commands and the first section, which jumps to the
pointer, or to the function itself while the pointer is 0. The pointer is in the free space at the end of the segment __DATA. For a second
function of the same driver, run it again on the output.
Changing the function's code at run time instead would need amfi=0x80: macOS ends hardened processes for that.
The input must be unsigned (codesign --remove-signature first); sign the output afterwards.
"""

import struct
import sys

LC_SEGMENT_64, LC_SYMTAB, LC_CODE_SIGNATURE = 0x19, 0x2, 0x1D
FUNCTION, EXPECTED_CALLS = sys.argv[3].encode(), int(sys.argv[4])
STUB_SIZE, STUB_PLACES = 32, 8  # RedirectedCall.h looks for the stub in the last places of this size in front of the first section

data = bytearray(open(sys.argv[1], "rb").read())
magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IiiIIIII", data, 0)
assert magic == 0xFEEDFACF, "not a 64-bit Mach-O"

segments, sections, symtab, offset = {}, [], None, 32
for _ in range(ncmds):
    cmd, size = struct.unpack_from("<II", data, offset)
    assert cmd != LC_CODE_SIGNATURE, "binary is signed; remove the signature first"
    if cmd == LC_SYMTAB:
        symtab = struct.unpack_from("<IIII", data, offset + 8)
    if cmd == LC_SEGMENT_64:
        name = bytes(data[offset + 8 : offset + 24]).rstrip(b"\0")
        segments[name] = struct.unpack_from("<QQQQ", data, offset + 24)  # address, size, file offset, file size
        for s in range(struct.unpack_from("<I", data, offset + 64)[0]):
            sect = offset + 72 + s * 80
            address, length, start = struct.unpack_from("<QQI", data, sect + 32)
            sections.append((name, bytes(data[sect : sect + 16]).rstrip(b"\0"), address, length, start))
    offset += size

symbols, count, strings, _ = symtab
functions = []
for i in range(count):
    name, _, _, _, value = struct.unpack_from("<IBBHQ", data, symbols + 16 * i)
    if data[strings + name : data.index(b"\0", strings + name)] == FUNCTION:
        functions.append(value)
assert len(functions) == 1, f"{sys.argv[3]} not found"
function = functions[0]

text = next(s for s in sections if s[1] == b"__text")
base = segments[b"__TEXT"][0]
first = min(s[2] for s in sections if s[0] == b"__TEXT") - base  # __TEXT starts at file offset 0
places = [first - STUB_SIZE * (k + 1) for k in range(STUB_PLACES)]
stub = next((p for p in places if not any(data[p : p + STUB_SIZE])), 0)
assert segments[b"__TEXT"][2] == 0 and stub >= 32 + sizeofcmds + 64, "no room for the stub"

address, size, _, _ = segments[b"__DATA"]
end = max(s[2] + s[3] for s in sections if s[0] == b"__DATA")
pointer = ((end + 7) & ~7) + 8 * places.index(stub)  # a second function's pointer comes after the first one's
assert pointer + 8 <= address + size, "no room for the pointer"
file_offset = pointer - address + segments[b"__DATA"][2]
if pointer + 8 <= address + segments[b"__DATA"][3]:
    assert not any(data[file_offset : file_offset + 8]), "the pointer's space is not empty"

calls = []
at = data.find(0xE8, text[4])
while 0 <= at < text[4] + text[3] - 4:
    if base + at + 5 + struct.unpack_from("<i", data, at + 1)[0] == function:
        calls.append(at)
    at = data.find(0xE8, at + 1)
assert len(calls) == EXPECTED_CALLS, f"{len(calls)} calls of {sys.argv[3]}"

code = b"\x48\x8b\x05" + struct.pack("<i", pointer - (base + stub + 7))  # mov rax, [pointer]
code += b"\x48\x85\xc0\x74\x02\xff\xe0"  # test rax, rax; jz +2; jmp rax
code += b"\xe9" + struct.pack("<i", function - (base + stub + len(code) + 5))  # jmp function
data[stub : stub + len(code)] = code
for call in calls:
    struct.pack_into("<i", data, call + 1, stub - (call + 5))
open(sys.argv[2], "wb").write(data)
print(f"{sys.argv[3]}: {len(calls)} call(s) go through the pointer at {pointer:x}")
