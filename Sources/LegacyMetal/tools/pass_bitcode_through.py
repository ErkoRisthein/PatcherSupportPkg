"""Make OCLP's wrapper around the AMD compiler (AMDShared) pass shaders on as they are.

usage: python3 pass_bitcode_through.py <in> <out>
For shaders with argument buffers, _GCNRewriteArguments takes "air.address_space" out of the metadata, which the 2022 compiler can't
read. It writes the module back with macOS's own LLVM, and the compiler's LLVM 5 often can't parse that ("Could not parse bitcode
module", then it exits): any shader that also has a volatile variable, which WebKit's WebGPU puts into every loop. Our libAMDIL902
(libAMDIL902/make_parser_fix.py, patch 1) reads the metadata as it is, so the function returns at once: 0, nothing rewritten. (a36, i85)
The input must be unsigned (codesign --remove-signature first); sign the output afterwards.
"""

import struct
import sys

LC_SEGMENT_64, LC_SYMTAB, LC_CODE_SIGNATURE = 0x19, 0x2, 0x1D
FUNCTION = b"_GCNRewriteArguments"
PROLOGUE = bytes.fromhex("554889e54157")  # pushq %rbp ; movq %rsp,%rbp ; pushq %r15
RETURN_ZERO = bytes.fromhex("31c0c3")  # xorl %eax,%eax ; retq

data = bytearray(open(sys.argv[1], "rb").read())
magic, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", data, 0)
assert magic == 0xFEEDFACF, "not a 64-bit Mach-O"
symtab, text, offset = None, None, 32
for _ in range(ncmds):
    cmd, size = struct.unpack_from("<II", data, offset)
    assert cmd != LC_CODE_SIGNATURE, "binary is signed; remove the signature first"
    if cmd == LC_SYMTAB:
        symtab = struct.unpack_from("<IIII", data, offset + 8)
    if cmd == LC_SEGMENT_64 and data[offset + 8 : offset + 24].rstrip(b"\0") == b"__TEXT":
        text = struct.unpack_from("<QQQ", data, offset + 24)  # address, size, file offset
    offset += size

symbols, count, strings, _ = symtab
addresses = []
for i in range(count):
    name, _, _, _, value = struct.unpack_from("<IBBHQ", data, symbols + 16 * i)
    if data[strings + name : data.index(b"\0", strings + name)] == FUNCTION:
        addresses.append(value)
assert len(addresses) == 1, "the wrapper has no _GCNRewriteArguments"
at = addresses[0] - text[0] + text[2]
assert data[at : at + len(PROLOGUE)] == PROLOGUE, "_GCNRewriteArguments isn't the known one"
data[at : at + len(RETURN_ZERO)] = RETURN_ZERO
open(sys.argv[2], "wb").write(data)
print(f"AMDShared: shaders are passed on as they are (_GCNRewriteArguments at {addresses[0]:x})")
