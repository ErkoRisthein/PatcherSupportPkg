"""Build libAMDIL902-parserfix.dylib: the stock 12.5 libAMDIL902 (Monterey AMD shader backend) taught two pieces of
the argument metadata that Sequoia's Metal compiler writes differently.

1. Argument buffers (replaces OCLP's Tahoe stub that disables initializeIABArgTypeSet):
The 2022 llvm::ArgType::ArgType(MDNode*, unsigned) parser matches keys strictly in sequence. Sequoia's compiler adds
"air.address_space", <i32> (and the flag "air.buffer_stride") to buffer arguments, ahead of "air.struct_type_info";
the old parser stalls on them, never records the argument buffer's struct layout (ArgType+0x80 stays null) and
ILMetadataPropagation::initializeIABArgTypeSet then dereferences that null pointer.

Patch: at the "air.struct_type_info" check (0x63b62), jump to code in the header padding that first skips any
number of those keys, then resumes the original check.

2. Colour (framebuffer) fragment inputs: Sequoia writes "air.render_target", <attachment> for inputs (no blending
index, which only outputs have). ILEntryFunc::initShaderArgType insists on two integers after every
"air.render_target" and otherwise aborts the compile with "Unsupported 'air.render_target' metadata configuration",
so any [[color(n)]] input, even an unused one, failed. The old argument parser does not read render_target on
inputs itself; AIRRenderTargetType(MDNode*, unsigned&) does, and it reads the operand after the attachment index as
the blending index without checking its type, so with the one-integer form it dereferences a key string (crash with
"air.raster_order_group", silent misparse with "air.arg_type_name"). Fix: the check accepts the one-integer form
(its four failure branches continue the scan), and AIRRenderTargetType only takes a blending index when the next
operand is a constant (otherwise 0, leaving that operand for the caller).

4. Private arrays read through a shared address (Tests/c03-amdil-gep-select): the IL GEP
Select pass (ILGEPSelect::runOnFunction) rewrites each load through a dynamically indexed GEP into a small private
array (<= 4 elements, alloca) as loads of every element + selects on the index. It positions its IRBuilder at the GEP
once and never moves it, so every expansion lands at the GEP: when one GEP serves several loads (LLVM computes
&w[i].field once and reuses it), loads after stores to that field read the values from before the stores. Fix: when
the pass picks up each load, the builder is moved to that load first (IRBuilderBase::SetInsertPoint(load)).

5. Struct type map entries left behind (Tests/c04-amdil-struct-type-map): a global multimap goes from a struct's metadata
node to the AIRStructTypeInfo objects using it. ~AIRStructTypeInfo removes the first entry holding the same
StructTypeInfo, which can be another object's: struct S { array a; ... } used by a buffer argument along with that same
array on its own. The freed object's entry stays, and a later compile whose node lands on the same address reads the
freed object as a StructTypeInfo pointer and crashes in CheckStructIndirectArgumentBuffer. Fix: it removes its own entry.
6. A bit-field extract combine that reads a constant's operands (Tests/c05-amdil-bfe-constant): while it combines
the selection DAG, ILTargetLowering::AnalyzeBFECombine matches shift and mask patterns, and in one of them reads operand
0 of a node it takes for an operation. When the DAG has folded that node into a constant, which has no operands, the
read goes through a null operand list and the compiler service crashes ("Compiler encountered an internal error").
Fix: the combine returns false there (no BFE node; the caller drops what it had collected).
7. The wrong argument as a computed texel offset (Tests/i115): in a sample call the offset comes after
the gradients, and after the minimum level when there are gradients too. ILTargetLowering::getTexAddr counts that way for
constant offsets, but LowerINTRINSIC_W_CHAIN, which passes on a computed one, leaves out the gradients' part of the test: it
took the "has an offset" flag (-1, -1) for a sample with gradients, and the argument after the offset for one with a minimum
level and no gradients. Fix: the same count as getTexAddr's.
8. Samplers written in a shader blend mip levels only in the middle between them (Tests/i115): GenerateHwSamplerFromAIREncoding sets
SQ_IMG_SAMP_WORD1.PERF_MIP to 6 + the anisotropy, as the driver does for the app's samplers (s19, fixed in AMDBronzeCompat).
Fix: PERF_MIP stays 0.
9. Negative indices from a computed pointer (Tests/a44): where a pointer is chosen between two buffers or walks through one, a load, store or atomic takes
its offset from the pointer as an unsigned 32-bit number, so p[-1] is 4 GB further on. Fix: such an offset is added to the pointer first.
10. The bytes of a 64-bit number reversed by hand (Tests/a62): the optimizer makes one llvm.bswap.i64 of the shifts, for which there are no instructions, and
the compiler service crashes. Fix: recognizeBSwapOrBitReverseIdiom leaves numbers wider than 63 bits alone, not only those wider than 128.
11. Arrays inside small arrays of structs (Tests/a65): the pass of patch 4 looks up how many elements a computed index can pick from by following the indices
before it into the variable's type. At a struct it stopped following, and took the number of structs: in `S t[2]; t[1].v[i]` only v[0] and v[1] were read. It also
followed indices that start from a part of the variable, not from its type. Fix: it follows them into structs, and leaves the other ones alone.

The input is the stock 12.5 file or the 12.5-GCN-25 one (Tahoe), which is the stock file with OCLP's stub at the
start of initializeIABArgTypeSet (0x7dbbc: return 0). The GCN-25 output keeps that stub and leaves out patch 1.

usage: python3 make_parser_fix.py <stock 12.5 or 12.5-GCN-25 libAMDIL902.dylib> <out>
       PARSERFIX_SKIP_GEP_SELECT=1: without patch 4 (the tests' "without the fix" build for c03)
       PARSERFIX_SKIP_STRUCT_MAP=1: without patch 5 (the same for c04)
       PARSERFIX_SKIP_BFE_GUARD=1: without patch 6 (the same for c05)
       PARSERFIX_SKIP_COMPUTED_OFFSET=1: without patch 7 (the same for i115)
       PARSERFIX_SKIP_EXACT_TRILINEAR=1: without patch 8
       PARSERFIX_SKIP_NEGATIVE_INDEX=1: without patch 9 (the same for a44)
       PARSERFIX_SKIP_WIDE_SWAP=1: without patch 10 (the same for a62)
       PARSERFIX_SKIP_STRUCT_STEP=1: without patch 11 (the same for a65)
"""

import hashlib
import os
import struct
import sys

BASE = 0x4FFA0D370000  # __TEXT vmaddr (file offset 0)
SITE = 0x4FFA0D3D3B62  # movl -0x2c(%rbp),%eax ; movl (%r12),%ecx   (start of the struct_type_info check)
RESUME = 0x4FFA0D3D3B69  # cmpl %ecx,%eax
GET_STRING = 0x4FFA0DE4F410  # llvm::MDString::getString() const
CAVE = 0x4FFA0D372000  # zero padding between the load commands (end 0x8c8) and __text (0x3ac0)
# The stock 12.5 build, independent of its code signature (Dortania's release signing and PatcherSupportPkg's ad-hoc
# copies differ): LC_UUID + SHA-256 of the __TEXT bytes after the load commands (see AMDTextureAtomics' provider check).
STOCK_UUID = "d5cf000789353193b3f1d0b3dd0dcc91"
STOCK_TEXT_SHA = "e43893cb0b79ed8199ad298013b2e1ccc37ca55103469006406cbbb1a2769c49"
GCN25_TEXT_SHA = "56df179a640a6355d76fd89065b57e5e3519a71e11d34693f5db32735ffc362a"  # 12.5-GCN-25: same UUID
TAHOE_UUID = "d5ce000a89353193b3f1d0b3dd0dcc91"  # 12.5-25: the code of 12.5-GCN-25, linked at another address
# 12.7.6-GCN-Extended-22 / -23 (OCLP 3.0.0): the same code at the same file offsets, linked at another address. The addresses here
# are only used relative to BASE, so the patches are the same too.
EXTENDED_UUID = "d1dd66b41de43639ad04a0fe2ac68aae"
EXTENDED_TEXT_SHA = "50568d673416a4eb6513f50de09c432e753a0a00d03c237511f42844ab8f8474"


def text_pin(data):
    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    off, uuid, text_end = 32, None, None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, off)
        if cmd == 0x1B:
            uuid = data[off + 8 : off + 24].hex()
        if cmd == 0x19 and data[off + 8 : off + 24].rstrip(b"\0") == b"__TEXT":
            fileoff, filesize = struct.unpack_from("<QQ", data, off + 40)
            text_end = fileoff + filesize
        off += size
    return uuid, hashlib.sha256(data[32 + sizeofcmds : text_end]).hexdigest()


SITE_BYTES = bytes.fromhex("8b45d4418b0c24")


def q(s):
    return struct.pack("<Q", int.from_bytes(s.encode(), "little"))


code = bytearray()
labels, fixups = {}, []  # fixups: (position of rel8/rel32 field, label or absolute target, size)


def emit(b):
    code.extend(b)


def label(n):
    labels[n] = len(code)


def jcc8(op, target):
    emit(bytes([op, 0]))
    fixups.append((len(code) - 1, target, 1))


def rel32(op, target):
    emit(bytes([op]) + b"\0\0\0\0")
    fixups.append((len(code) - 4, target, 4))


label("loop")
emit(bytes.fromhex("8b45d4"))  # movl -0x2c(%rbp),%eax        index of the next metadata operand
emit(bytes.fromhex("418b0c24"))  # movl (%r12),%ecx             operand count
emit(bytes.fromhex("39c8"))  # cmpl %ecx,%eax
jcc8(0x73, "resume")  # jae resume
emit(bytes.fromhex("4829c8"))  # subq %rcx,%rax               operands are stored before the node
emit(bytes.fromhex("488b3cc3"))  # movq (%rbx,%rax,8),%rdi
emit(bytes.fromhex("4885ff"))  # testq %rdi,%rdi
jcc8(0x74, "resume")  # je resume
emit(bytes.fromhex("803f00"))  # cmpb $0,(%rdi)               MDString?
jcc8(0x75, "resume")
rel32(0xE8, GET_STRING)  # call MDString::getString     -> rax = data, rdx = length
emit(bytes.fromhex("4883fa11"))  # cmpq $17,%rdx                both keys are 17 characters
jcc8(0x75, "resume")
emit(bytes.fromhex("8078106 5".replace(" ", "")))  # cmpb $'e',0x10(%rax)  both end in 'e'
jcc8(0x75, "resume")
emit(b"\x48\xb9" + q("air.addr"))
emit(bytes.fromhex("483908"))  # cmpq "air.addr",(%rax)
jcc8(0x75, "stride")
emit(b"\x48\xb9" + q("ess_spac"))
emit(bytes.fromhex("48394808"))  # cmpq "ess_spac",8(%rax)
jcc8(0x75, "resume")
emit(bytes.fromhex("8345d402"))  # addl $2,-0x2c(%rbp)          "air.address_space", <value>
jcc8(0xEB, "loop")
label("stride")
emit(b"\x48\xb9" + q("air.buff"))
emit(bytes.fromhex("483908"))  # cmpq "air.buff",(%rax)
jcc8(0x75, "resume")
emit(b"\x48\xb9" + q("er_strid"))
emit(bytes.fromhex("48394808"))  # cmpq "er_strid",8(%rax)
jcc8(0x75, "resume")
emit(bytes.fromhex("8345d401"))  # addl $1,-0x2c(%rbp)          "air.buffer_stride" (flag, no value)
jcc8(0xEB, "loop")
label("resume")
emit(SITE_BYTES)  # the two instructions the jump at SITE replaced
rel32(0xE9, RESUME)  # jmp back to cmpl %ecx,%eax

for pos, target, size in fixups:
    addr = (CAVE + labels[target]) if isinstance(target, str) else target
    disp = addr - (CAVE + pos + size)
    if size == 1:
        assert -128 <= disp < 128, (target, disp)
        code[pos] = disp & 0xFF
    else:
        code[pos : pos + 4] = struct.pack("<i", disp)

data = bytearray(open(sys.argv[1], "rb").read())
pin = text_pin(data)
assert pin in ((STOCK_UUID, STOCK_TEXT_SHA), (STOCK_UUID, GCN25_TEXT_SHA), (TAHOE_UUID, GCN25_TEXT_SHA), (EXTENDED_UUID, EXTENDED_TEXT_SHA)), "not a known stock libAMDIL902"
gcn25 = pin[1] == GCN25_TEXT_SHA
site, cave = SITE - BASE, CAVE - BASE
assert data[site : site + 7] == SITE_BYTES
assert data[cave : cave + len(code) + 16] == bytes(len(code) + 16), "cave is not free"
if not gcn25:  # patch 1 (12.5-25 and 12.5-GCN-25 keep OCLP's stub instead)
    data[cave : cave + len(code)] = code
    data[site : site + 7] = b"\xe9" + struct.pack("<i", CAVE - (SITE + 5)) + b"\x90\x90"

# Patch 3: AIRRenderTargetType::AIRRenderTargetType(MDNode const*, unsigned&). After the attachment index has been
# read (r9 = its operand index, r8d = r9 + 1, rdx = &index, rsi = node, rdi = this), continue in a second cave that
# reads the blending index only if operand r8 is a ConstantAsMetadata.
RT_SITE, RT_SITE_BYTES = 0x4FFA0D3D23FF, bytes.fromhex("418d41028902")  # lea 0x2(%r9),%eax ; mov %eax,(%rdx)
CAVE2 = CAVE + 0x100
rt = bytes.fromhex(
    "8b4608"  # movl 0x8(%rsi),%eax           operand count
    "4489c1"  # movl %r8d,%ecx
    "39c1"  # cmpl %eax,%ecx
    "7334"  # jae noblend
    "4829c1"  # subq %rax,%rcx
    "488b04ce"  # movq (%rsi,%rcx,8),%rax        operand r9 + 1
    "4885c0"  # testq %rax,%rax
    "7428"  # je noblend
    "803801"  # cmpb $1,(%rax)                 ConstantAsMetadata?
    "7523"  # jne noblend
    "488b8880000000"  # movq 0x80(%rax),%rcx           its ConstantInt
    "488d4118"  # leaq 0x18(%rcx),%rax           APInt value (inline when <= 64 bits)
    "83792040"  # cmpl $0x40,0x20(%rcx)
    "7603"  # jbe 1f
    "488b00"  # movq (%rax),%rax
    "488b00"  # 1: movq (%rax),%rax
    "48894708"  # movq %rax,0x8(%rdi)            blending index
    "418d4102"  # leal 0x2(%r9),%eax
    "8902"  # movl %eax,(%rdx)               consumed both integers
    "5d"
    "c3"  # popq %rbp ; retq
    "48c7470800000000"  # noblend: movq $0,0x8(%rdi)     index stays at r9 + 1
    "5d"
    "c3"
)  # popq %rbp ; retq
off = RT_SITE - BASE
assert data[off : off + 6] == RT_SITE_BYTES
assert data[CAVE2 - BASE : CAVE2 - BASE + len(rt)] == bytes(len(rt))
data[CAVE2 - BASE : CAVE2 - BASE + len(rt)] = rt
data[off : off + 6] = b"\xe9" + struct.pack("<i", CAVE2 - (RT_SITE + 5)) + b"\x90"

# Patch 2: in initShaderArgType, the branches to the render_target error (0x4FFA0D3DB491) continue the scan at
# 0x4FFA0D3DB43E instead. (address of the 2-byte jcc, its opcode)
CONTINUE = 0x4FFA0D3DB43E
for jcc, opcode in ((0x4FFA0D3DB41C, 0x73), (0x4FFA0D3DB42A, 0x75), (0x4FFA0D3DB42F, 0x74), (0x4FFA0D3DB43C, 0x75)):
    off = jcc - BASE
    assert data[off] == opcode and jcc + 2 + struct.unpack("b", data[off + 1 : off + 2])[0] == 0x4FFA0D3DB491
    data[off + 1] = CONTINUE - (jcc + 2)
# Patch 4: ILGEPSelect::runOnFunction, per use of the GEP: after it has found that the user is a load (rax = the load,
# rbx = the use), save both as before and also move the IRBuilder (at -0x178(%rbp)) to the load.
GS_SITE, GS_RESUME = 0x4FFA0D39B9BB, 0x4FFA0D39B9C9
GS_SITE_BYTES = bytes.fromhex("48899d40ffffff" "48898548ffffff")  # movq %rbx,-0xc0(%rbp) ; movq %rax,-0xb8(%rbp)
SET_INSERT_POINT = 0x4FFA0D396E0C  # llvm::IRBuilderBase::SetInsertPoint(llvm::Instruction*)
CAVE4 = CAVE + 0x200
gs = bytearray(GS_SITE_BYTES)  # the two stores the jump replaces
gs += bytes.fromhex("50" "50")  # pushq %rax (twice: keep the stack 16-byte aligned for the call)
gs += bytes.fromhex("488dbd88feffff")  # leaq -0x178(%rbp),%rdi   the IRBuilder
gs += bytes.fromhex("4889c6")  # movq %rax,%rsi              the load
gs += b"\xe8" + struct.pack("<i", SET_INSERT_POINT - (CAVE4 + len(gs) + 5))  # call SetInsertPoint
gs += bytes.fromhex("58" "58")  # popq %rax (twice)
gs += b"\xe9" + struct.pack("<i", GS_RESUME - (CAVE4 + len(gs) + 5))  # jmp back to movq (%rax),%rdi
if os.environ.get("PARSERFIX_SKIP_GEP_SELECT") != "1":
    off = GS_SITE - BASE
    assert data[off : off + 14] == GS_SITE_BYTES
    assert data[CAVE4 - BASE : CAVE4 - BASE + len(gs) + 16] == bytes(len(gs) + 16), "cave 4 is not free"
    data[CAVE4 - BASE : CAVE4 - BASE + len(gs)] = gs
    data[off : off + 14] = b"\xe9" + struct.pack("<i", CAVE4 - (GS_SITE + 5)) + b"\x90" * 9
# Patch 5: ~AIRStructTypeInfo, in its walk over the map (rbx = entry, rdx = the object the entry refers to, r14 = this):
# compare the object instead of the StructTypeInfo it holds (cmpq (%rdx),%rcx -> cmpq %r14,%rdx).
STI_CMP, STI_CMP_BYTES = 0x4FFA0D3D2660, bytes.fromhex("483b0a")
if os.environ.get("PARSERFIX_SKIP_STRUCT_MAP") != "1":
    off = STI_CMP - BASE
    assert data[off : off + 3] == STI_CMP_BYTES
    data[off : off + 3] = bytes.fromhex("4c39f2")
# Patch 6: ILTargetLowering::AnalyzeBFECombine, in the pattern whose second node's operand 0 it has in r15: before it
# reads that node's operand 0 (movq 0x20(%r15),%rax ; movq (%rax),%rsi), return false when the node has no operands
# (its operand list is null: a constant the DAG folded it into). The caller then makes no BFE node and drops the
# operands it was collecting.
BFE_SITE, BFE_RESUME, BFE_EXIT = 0x4FFA0D3C4FA1, 0x4FFA0D3C4FA8, 0x4FFA0D3C5BE3  # exit: return %ebx
BFE_SITE_BYTES = bytes.fromhex("498b4720" "488b30")
CAVE6 = CAVE + 0x300
bfe = bytearray(bytes.fromhex("498b4720" "4885c0" "7408" "488b30"))  # movq 0x20(%r15),%rax ; testq ; je 1f ; movq (%rax),%rsi
bfe += b"\xe9" + struct.pack("<i", BFE_RESUME - (CAVE6 + len(bfe) + 5))  # jmp back to movl 0x8(%rax),%edx
bfe += bytes.fromhex("31db")  # 1: xorl %ebx,%ebx                   false
bfe += b"\xe9" + struct.pack("<i", BFE_EXIT - (CAVE6 + len(bfe) + 5))  # jmp to the epilogue
assert bfe[12] == 0xE9 and bfe[17:19] == b"\x31\xdb"  # the je (+8) skips the 3-byte load and the 5-byte jmp
if os.environ.get("PARSERFIX_SKIP_BFE_GUARD") != "1":
    off = BFE_SITE - BASE
    assert data[off : off + 7] == BFE_SITE_BYTES
    assert data[BFE_EXIT - BASE : BFE_EXIT - BASE + 3] == bytes.fromhex("488b05")  # movq ___stack_chk_guard(%rip),%rax
    assert data[CAVE6 - BASE : CAVE6 - BASE + len(bfe) + 16] == bytes(len(bfe) + 16), "cave 6 is not free"
    data[CAVE6 - BASE : CAVE6 - BASE + len(bfe)] = bfe
    data[off : off + 7] = b"\xe9" + struct.pack("<i", CAVE6 - (BFE_SITE + 5)) + b"\x90" * 2
# Patch 7: ILTargetLowering::LowerINTRINSIC_W_CHAIN, where it finds the operand of a computed offset: operand 6 + the
# coordinate's extra ones (flags >> 17) + 1 for an array (flags bit 4) + 1 for a minimum level (r15 bit 7). That last one becomes
# "gradients (flags bit 2) and a minimum level argument (r15 bit 6)", as in the call of getTexAddr. Same length, no jumps into it.
OFFSET_SITE = 0x4FFA0D3B71FD
OFFSET_SITE_BYTES = bytes.fromhex(
    "8b85b0fdffff" "89c1" "c1e911" "83e10f" "c1e804" "83e001"  # eax = flags ; ecx = extra coordinates ; eax = array
    "4489fa" "c1ea07" "83e201"  # edx = r15 bit 7
    "4801ca" "4801c2" "488d0492" "498b0c24" "488d34c1" "4881c6f0000000"  # rsi = &operands[6 + rdx + rcx + rax]
)
OFFSET_FIXED_BYTES = bytes.fromhex(
    "8b85b0fdffff" "4489fa" "c1ea04" "21c2" "c1ea02" "83e201"  # eax = flags ; edx = r15 bit 6 and flags bit 2
    "89c1" "c1e911" "83e10f" "c1e804" "83e001"  # ecx = extra coordinates ; eax = array
    "01ca" "01c2" "488d0492" "498b0c24" "488db4c1f0000000"  # rsi = &operands[6 + rdx + rcx + rax]
)
assert len(OFFSET_FIXED_BYTES) == len(OFFSET_SITE_BYTES)
if os.environ.get("PARSERFIX_SKIP_COMPUTED_OFFSET") != "1":
    off = OFFSET_SITE - BASE
    assert data[off : off + len(OFFSET_SITE_BYTES)] == OFFSET_SITE_BYTES
    data[off : off + len(OFFSET_FIXED_BYTES)] = OFFSET_FIXED_BYTES
# Patch 8: GenerateHwSamplerFromAIREncoding, second word: shll $24,%r15d ; addl %r15d,%eax ; addl $0x6000000,%eax -> nothing.
TRILINEAR_SITE, TRILINEAR_SITE_BYTES = 0x4FFA0D40FC70, bytes.fromhex("41c1e718" "4401f8" "0500000006")
if os.environ.get("PARSERFIX_SKIP_EXACT_TRILINEAR") != "1":
    off = TRILINEAR_SITE - BASE
    assert data[off : off + len(TRILINEAR_SITE_BYTES)] == TRILINEAR_SITE_BYTES
    data[off : off + len(TRILINEAR_SITE_BYTES)] = b"\x90" * len(TRILINEAR_SITE_BYTES)
# Patch 9: ILTargetLowering::getRsrcDescNode splits the address of a load, store or atomic into a base and an offset. Where the base is an address of its own
# (a pointer chosen between two buffers, or a loop's), its callers cut the offset to an unsigned 32-bit number. A wrapper adds an offset that can be negative to
# the base instead; a constant on top of it that isn't negative stays the offset, so that the fields of a struct share one base.
SPLIT_SITE, SPLIT_SITE_BYTES = 0x4FFA0D3B10F6, bytes.fromhex("55" "4889e5" "4157")  # pushq %rbp ; movq %rsp,%rbp ; pushq %r15
GET_NODE, GET_CONSTANT, SIGN_BIT_IS_ZERO = 0x4FFA0D5D2270, 0x4FFA0D5D4F20, 0x4FFA0D5DCA70  # llvm::SelectionDAG's
CAVE9 = CAVE + 0x400
split = bytearray(bytes.fromhex(
    "55 4889e5 53 4154 4155 4156 4157 4883ec28"  # push the callee-saved registers ; 0x28 bytes of locals
    "4889cb 4d89c4 4d89cd 4989f6 4c8b7d10"  # rbx = &offset ; r12 = &base ; r13 = &options ; r14 = the load, store or atomic ; r15 = the DAG
    "ff7518 4157 e842010000 4883c410"  # call the original function
    "8845d0 84c0 0f84fc000000"  # nothing to do when it returns false,
    "41f6450201 0f84f1000000"  # when the base isn't an address of its own (options bit 16 clear),
    "4889df e8fb000000 0f85e3000000 4c89e7 e8ed000000 0f85d5000000"  # when offset or base aren't 64-bit,
    "0f1003 0f1145b0 488d7db0 e8e9000000 84c0 0f85bd000000"  # or when the offset can't be negative (part = offset)
    "48c745c000000000 418b463c 8945c8"  # SDLoc: no debug location, the node's order
    "4531ed 488b0b 6683791834 752f 4c8b7120"  # r13 = constant = null ; is the offset an ISD::ADD
    "498b4e28 0fb74118 83f80a 7405 83f820 7519"  # whose operand 1 is a Constant or TargetConstant
    "498d7e28 e8a6000000 84c0 740c"  # that isn't negative?
    "4d8b6e28 410f1006 0f1145b0"  # then constant = operand 1 and part = operand 0
    "0f1045b0 410f100c24 4883ec20 0f110c24 0f11442410 4c89ff be34000000 488d55c0 b906000000 4531c0 4531c9 e800000000 4883c420 49890424 4189542408"  # base = getNode(ISD::ADD, i64, base, part)
    "4d85ed 7524 6a00 6a00 4c89ff 31f6 488d55c0 b906000000 4531c0 4531c9 e800000000 4883c410 4989c5"  # no constant: constant = getConstant(0, i64)
    "4c892b c7430800000000"  # offset = constant
    "8a45d0 488d65d8 415f 415e 415d 415c 5b 5d c3"  # return what the original did
    "488b07 8b4f08 48c1e104 48034828 803906 c3"  # is64bit(rdi = &value): flags of its type == MVT::i64
    "55 488b37 8b5708 4c89ff 31c9 e800000000 5d c3"  # isPositive(rdi = &value): SelectionDAG::SignBitIsZero(value, 0)
    "55 4889e5 4157 e900000000"  # the original: its first three instructions, then on in it
))
for at, target in ((0xF1, GET_NODE), (0x120, GET_CONSTANT), (0x166, SIGN_BIT_IS_ZERO), (0x173, SPLIT_SITE + 6)):
    assert split[at] in (0xE8, 0xE9) and split[at + 1 : at + 5] == bytes(4)
    split[at + 1 : at + 5] = struct.pack("<i", target - (CAVE9 + at + 5))
if os.environ.get("PARSERFIX_SKIP_NEGATIVE_INDEX") != "1":
    off = SPLIT_SITE - BASE
    assert data[off : off + 6] == SPLIT_SITE_BYTES
    assert data[CAVE9 - BASE : CAVE9 - BASE + len(split) + 16] == bytes(len(split) + 16), "cave 9 is not free"
    data[CAVE9 - BASE : CAVE9 - BASE + len(split)] = split
    data[off : off + 6] = b"\xe9" + struct.pack("<i", CAVE9 - (SPLIT_SITE + 5)) + b"\x90"
# Patch 10: recognizeBSwapOrBitReverseIdiom: cmpl $0x80ff,%r13d, a type's width << 8 and its kind, before "too wide" -> cmpl $0x3fff,%r13d.
SWAP_SITE, SWAP_SITE_BYTES, SWAP_FIXED_BYTES = 0x4FFA0DA6191F, bytes.fromhex("4181fd" "ff800000"), bytes.fromhex("4181fd" "ff3f0000")
if os.environ.get("PARSERFIX_SKIP_WIDE_SWAP") != "1":
    off = SWAP_SITE - BASE
    assert data[off : off + len(SWAP_SITE_BYTES)] == SWAP_SITE_BYTES
    data[off : off + len(SWAP_SITE_BYTES)] = SWAP_FIXED_BYTES
# Patch 11: ILGEPSelect::runOnFunction. r13 = the GEP, r14 = the type reached so far, r15d = its number of elements (the pass takes up to 4), rbx = an index.
LENGTH_SITE, LENGTH_SITE_BYTES = 0x4FFA0D39B895, bytes.fromhex("448b7820" "418b4514")  # movl 0x20(%rax),%r15d ; movl 0x14(%r13),%eax
STEP_SITE, STEP_SITE_BYTES = 0x4FFA0D39B918, bytes.fromhex("498b5e10" "488b1b" "807b080e" "7507" "448b7b20" "4989de")  # r14 = its element, if that is an array
NEXT_GEP, CAVE11 = 0x4FFA0D39BB4D, CAVE + 0x600
steps = bytearray(bytes.fromhex(
    "4d3b7538 0f8500000000"  # cmpq 0x38(%r13),%r14 ; jne NEXT_GEP: its indices start from another type than the variable's
    "448b7820 418b4514 e900000000"  # the two instructions the jump at LENGTH_SITE replaced, and back
    "4d8b4610 4531c9"  # step: r8 = the types in r14 ; r9 = 0
    "41807e080d 7504 448b4b18"  # a struct: r9 = the index, its member's number
    "4f8b34c8 41bf05000000"  # r14 = types[r9] ; r15d = 5, too many, unless
    "41807e080e 7504 458b7e20"  # it is an array: r15d = its number of elements
    "e900000000"  # back
))
STEP = steps.index(bytes.fromhex("4d8b46104531c9"))
for at, target in ((6, NEXT_GEP), (STEP - 4, LENGTH_SITE + 8), (len(steps) - 4, STEP_SITE + 20)):
    assert steps[at : at + 4] == bytes(4)
    steps[at : at + 4] = struct.pack("<i", target - (CAVE11 + at + 4))
if os.environ.get("PARSERFIX_SKIP_STRUCT_STEP") != "1":
    for site, site_bytes, to in ((LENGTH_SITE, LENGTH_SITE_BYTES, CAVE11), (STEP_SITE, STEP_SITE_BYTES, CAVE11 + STEP)):
        off = site - BASE
        assert data[off : off + len(site_bytes)] == site_bytes
        data[off : off + len(site_bytes)] = b"\xe9" + struct.pack("<i", to - (site + 5)) + b"\x90" * (len(site_bytes) - 5)
    assert data[CAVE11 - BASE : CAVE11 - BASE + len(steps) + 16] == bytes(len(steps) + 16), "cave 11 is not free"
    data[CAVE11 - BASE : CAVE11 - BASE + len(steps)] = steps
open(sys.argv[2], "wb").write(data)
patch1 = "OCLP's stub kept instead of patch 1" if gcn25 else f"cave {len(code)} bytes at {hex(cave)}"
print(f"{patch1}; text pin {text_pin(data)[1]} (re-sign the output: its signature is stale)")
