"""fix_bronze_driver.py <AMDMTLBronzeDriver>: eight fixes to the 12.5 Bronze driver, in place.

1. Reversed viewport depth ranges (n21). amdMtlBronzeSetViewports (BronzeRenderCmdEncoderMembersRec *, const MTLViewport *,
unsigned) sets the depth scale to zfar - znear and the offset to znear, which also works for a reversed range (znear >
zfar, which Metal allows), but on Metal's path it stores the depth clamp range as ZMIN = znear, ZMAX = zfar unordered
(encoder members 0x3f0 + 8i and 0x3f4 + 8i, written to PA_SC_VPORT_ZMIN/ZMAX in the same call). With a reversed range
ZMIN > ZMAX, and the clamp min(max(z, ZMIN), ZMAX) returns zfar for every fragment: viewport depth 1..0 stored 0 instead of
0.75 for z = 0.25, and 0.75..0.25 stored 0.25 instead of 0.625 (OpenGL's path, the other branch, orders them with minss /
maxss). The two stores become the ordered pair, from znear already in xmm3 and zfar:

    before                                         after
    xorps    %xmm4, %xmm4                          movaps   %xmm3, %xmm4
    cvtsd2ss 0x20(%rsi,%rax), %xmm4                cvtsd2ss 0x28(%rsi,%rax), %xmm1
    movss    %xmm4, 0x3f0(%rbx,%r12,8)             minss    %xmm1, %xmm4
    xorps    %xmm1, %xmm1                          maxss    %xmm3, %xmm1
    cvtsd2ss 0x28(%rsi,%rax), %xmm1                movss    %xmm4, 0x3f0(%rbx,%r12,8)
    movss    %xmm1, 0x3f4(%rbx,%r12,8)             movss    %xmm1, 0x3f4(%rbx,%r12,8); nop

The driver's change check right after compares xmm4 / xmm1 with the old members, so it sees what was stored.

2. Wide points centered outside the viewport (n23). The driver sets the clipper's guard band (PA_CL_GB_VERT/HORZ_CLIP_ADJ)
from the viewport but leaves the discard band (PA_CL_GB_VERT/HORZ_DISC_ADJ) at 1.0, the viewport itself, so a point whose
center is outside the viewport is dropped whole, even the part of it that's inside (on Intel and Apple GPUs it draws).
The four registers are encoder members 0x620 VERT_CLIP, 0x624 VERT_DISC, 0x628 HORZ_CLIP, 0x62c HORZ_DISC (offsets
0x2fc..0x308 of the BronzeRenderEncoderHwCtxRegsRec inside them), set in two places, which now set the discard band to the
guard band (as radeonsi caps it); the viewport scissor still keeps the pixels inside the viewport.
amdMtlBronzeInitRenderEncoderHwCtxRegs, for the render target's default viewport (v in xmm6, h in xmm7):

    movss    %xmm7, 0x304(%rdi)                    unpcklps %xmm6, %xmm6; unpcklps %xmm7, %xmm7
    movss    %xmm6, 0x2fc(%rdi)                    movlhps  %xmm7, %xmm6; movups %xmm6, 0x2fc(%rdi)

and amdMtlBronzeSetViewports, which stores the new guard band (v, h in xmm0, h in xmm1) and emits the four registers:

    movaps   -0x70(%rbp), %xmm1                    movaps   -0x70(%rbp), %xmm1
    movss    %xmm1, 0x628(%rbx)                    movaps   -0x50(%rbp), %xmm0
    movaps   -0x50(%rbp), %xmm0                    unpcklps %xmm0, %xmm0
    movss    %xmm0, 0x620(%rbx)                    movups   %xmm0, 0x620(%rbx)
    movl     0x624(%rbx), %ecx                     movd     %xmm0, %ecx
    movl     0x62c(%rbx), %edx                     movd     %xmm1, %edx; nopw (10 bytes)

3. Memory outside small Stencil8 textures (s116). amdBronzeMtlAddrLibGetBaseArrayMode picks 1D tiling (2) for private and managed
textures up to 32 texels wide or 16 high, and linear (1) for some one texel high, but the driver always tells the GPU that a Stencil8
texture is 2D tiled (4). So passes, copies and shaders used up to 16 KB of a texture that has 1 to 4 KB. The branch for shared textures
gives every depth and stencil format, format info bits 0xc0, 2D tiling whatever its size; now depth and stencil of every storage
mode take it. Shifting 32 bits instead of 64 makes room for the test:

    movq     %rax, %rcx; shrq $14, %rcx            testb    $0xc0, %al; jne <shared textures>
    andb     $7, %cl                               movl     %eax, %ecx; shrl $14, %ecx; andb $7, %cl
    movq     0x10(%rsi), %r8                       movq     0x10(%rsi), %r8
    movq     0x18(%rsi), %r9                       movq     0x18(%rsi), %r9
    shrq     %cl, %r8                              shrq     %cl, %r8
    movq     %rax, %rcx; shrq $17, %rcx            movl     %eax, %ecx; shrl $17, %ecx
    andb     $7, %cl; shrq %cl, %r9                andb     $7, %cl; shrq %cl, %r9

4. Multisample views of an array's later layers (a47). Shaders look up in a texture's FMASK where a sample lies. The FMASK's descriptor, which
amdMtlBronzeTextureCommonPostInit fills in, takes over the color's last layer, bits 13 to 25 of its word 5, but not the first one, bits 0 to 12. So
shaders that read a view of layer 2 looked the samples up in layer 0. Now it takes over both:

    movl     $0x3ffe000, %eax                      movl     $0x3ffffff, %eax
    andl     0x14(%r15), %eax                      andl     0x14(%r15), %eax

5. Constants of the command buffer before (a52) and of the pass before (a53). The GPU reads constants through a cache of their own, and a render pass doesn't clear it, neither at its
start nor at its end. When a command buffer began right after the one before had finished, its fragment functions got that one's constants from the
same address, 1 in about 1,000 (compute and blit passes do clear it). Numbers that the render pass before had written were wrong two times in three, if
every vertex or pixel read the same ones. amdMtlSurfSyncMgrNotifyBeginRenderEncoder sends a command that clears other
caches (SURFACE_SYNC), and amdMtlSurfSyncMgrNotifyEndRenderEncoder makes that and the event after it one NOP if the pass didn't need them. Now the
command clears the constants, too (bit 27, SH_KCACHE_ACTION_ENA), and if nothing else is needed, it stays for them alone and only the event becomes a
NOP. The room comes from the code that made the NOP longer for the markers of a GPU trace; with a trace running, the command now stays as it is:

    cmpq     $0, (%r14); je <end>                  movq     (%r14), %rax; testq %rax, %rax; je <end>
    movq     0x70(%rbx), %rax                      cmpl     $0xc0034300, (%rax); jne 1f
    movl     $0xc0051000, %ebx                     movl     $0x88000000, 4(%rax)
    testq    %rax, %rax; je ...                    movl     $0xc0001000, 0x14(%rax)
    ...                                            1: movq  $0, (%r14); jmp <end>

6. Memory barriers in a render pass (a54). Both barrier functions of the render encoder end by waiting for the vertex or the pixel shaders of the earlier
draws (EVENT_WRITE), and that's all they do about buffers: later draws still found the old numbers in the caches that shaders read through, and indices
and the arguments of draws had been fetched before. Barriers for both stages at once weren't even sent. Now the one by resources waits for the vertex
shaders, and for the pixel shaders too if the barrier names them, clears the caches (SURFACE_SYNC with the texture caches and the one for constants)
and makes the part of the GPU that fetches ahead wait (PFP_SYNC_ME, as Mesa does for the same two). The one by scope calls it without resources, which
leads straight there:

    cmpq     $2, %r8; je ...                       waits, for vertex and pixel shaders
    cmpq     $1, %r8; jne <end>                    movabsq  $0x88c00000c0034300, %rcx; ...
    movabsq  $0x40fc0004600, %rcx; ...             movl     $0xc0004200, %ecx; ...

7. Copies out of arrays of multisample textures (a56). The driver draws these copies, and its library for that works out the size of the source's FMASK from
the texture's height instead of the rows that the FMASK was made with, like the driver for shaders (a47; 64 rows instead of 128 for up to 64x64 texels with
8 samples of one byte). So copies from the layers above the first took wrong samples. Now SiBltAuxSurfMgr::HwlInitFmaskAsTexSurf takes the rows, and so does
HwlGenerateFmaskTexKey, whose number says which sizes it has worked out already:

    movl     0x60(%rsi), %eax                      movl     0x68(%rsi), %eax

8. Textures set to nil (a60). Shaders find a texture's description by its number in a table of all textures, and the driver gave nil the number -1. The GPU
counts in 32 bits from the start of the table, so shaders read the last 32 bytes of the 4 GB behind that. An app with that much memory can have its own data
there. Number 0 is an entry that the driver keeps empty and that slots without a texture start with, and is_null_texture is true for it as well. Now nil
gets that one, in encoders and in argument buffers:

    movq     $-1, %rdx                             movq     $0, %rdx

Each function is found through the symbol table and its old bytes must appear exactly once inside it ("??": any byte, for addresses; in the new
bytes: the one that was there); a file that
already has the new bytes is refused. Run before signing (build.sh signs the driver afterwards).
"""
import re
import struct
import sys

SET_VIEWPORTS = b"__ZL24amdMtlBronzeSetViewportsP32BronzeRenderCmdEncoderMembersRecPK11MTLViewportj"
INIT_HW_CTX = b"__Z38amdMtlBronzeInitRenderEncoderHwCtxRegsP31BronzeRenderEncoderHwCtxRegsRecjjPK21Bronze_DeviceSettingsPK15BronzeHwInfoRec"
BASE_ARRAY_MODE = b"__ZL35amdBronzeMtlAddrLibGetBaseArrayModePK18ati_si_format_infoPK27MTLTextureDescriptorPrivatePK15BronzeHwInfoRec"
TEXTURE_POST_INIT = b"__ZL33amdMtlBronzeTextureCommonPostInitP16BronzeMtlTexturey"
BEGIN_RENDER_ENCODER = b"__Z41amdMtlSurfSyncMgrNotifyBeginRenderEncoderP20BronzeSurfSyncMgrRecbP19BronzeCmdBufInfoRec"
END_RENDER_ENCODER = b"__Z39amdMtlSurfSyncMgrNotifyEndRenderEncoderP20BronzeSurfSyncMgrRecP19BronzeCmdBufInfoRec"
BARRIER_BY_SCOPE = b"-[BronzeMtlRenderCmdEncoder memoryBarrierWithScope:afterStages:beforeStages:]"
BARRIER_BY_RESOURCES = b"-[BronzeMtlRenderCmdEncoder memoryBarrierWithResources:count:afterStages:beforeStages:]"
COPY_FMASK_SIZE = b"__ZN15SiBltAuxSurfMgr21HwlInitFmaskAsTexSurfEPK13_UBM_SURFINFOP13CachedAuxSurf"
SET_COMPUTE_TEXTURE = b"__ZL29amdMtlBronzeSetComputeTextureP33BronzeComputeCmdEncoderMembersRecP15BronzeSRDMgrRecPU21objcproto10MTLTexture11objc_objectm"
SET_RENDER_TEXTURE = b"__ZL21amdMtl_HWL_SetTextureIL15AMDMtl_SqttMode0EEvP32BronzeRenderCmdEncoderMembersRecjPU21objcproto10MTLTexture11objc_objectjj"
SET_TRACED_RENDER_TEXTURE = SET_RENDER_TEXTURE.replace(b"SqttMode0", b"SqttMode1")
ENCODE_TEXTURE = b"-[BronzeMtlIndirectArgumentBufferEncoder setTexture:atIndex:]"
ENCODE_TEXTURES = b"-[BronzeMtlIndirectArgumentBufferEncoder setTextures:withRange:]"
COPY_FMASK_KEY = b"__ZN15SiBltAuxSurfMgr22HwlGenerateFmaskTexKeyEPK13_UBM_SURFINFO"
FIXES = [  # function, old bytes, new bytes, what
    (SET_VIEWPORTS,
     "0f57e4 f20f5a640620 f3420f11a4e3f0030000 0f57c9 f20f5a4c0628 f3420f118ce3f4030000",
     "0f28e3 f20f5a4c0628 f30f5de1 f30f5fcb f3420f11a4e3f0030000 f3420f118ce3f4030000 90",
     "viewport depth clamp range ordered"),
    (INIT_HW_CTX,
     "f30f11bf04030000 f30f11b7fc020000",
     "0f14f6 0f14ff 0f16f7 0f11b7fc020000",
     "default viewport's discard band = guard band"),
    (SET_VIEWPORTS,
     "0f284d90 f30f118b28060000 0f2845b0 f30f118320060000 8b8b24060000 8b932c060000",
     "0f284d90 0f2845b0 0f14c0 0f118320060000 660f7ec1 660f7eca 662e0f1f840000000000",
     "viewports' discard band = guard band"),
    (BASE_ARRAY_MODE,
     "4889c1 48c1e90e 80e107 4c8b4610 4c8b4e18 49d3e8 4889c1 48c1e911 80e107 49d3e9",
     "a8c0 756e 89c1 c1e90e 80e107 4c8b4610 4c8b4e18 49d3e8 89c1 c1e911 80e107 49d3e9",
     "depth and stencil 2D tiled at every size"),
    (TEXTURE_POST_INIT, "b800e0ff03 41234714", "b8ffffff03 41234714", "FMASK of views starts at their first layer"),
    (BEGIN_RENDER_ENCODER, "c703004303c0 c1e012 0dc07f8086", "c703004303c0 c1e012 0dc07f808e", "render passes clear the constant cache"),
    (END_RENDER_ENCODER,
     "49833e00 7472 488b4370 bb001005c0 4885c0 744f 488d0d???????? 488b09 488b7c0120 e8????????",
     "498b06 4885c0 7470 8138004303c0 750e c7400400000088 c74014001000c0 49c70600000000 eb51 90",
     "and do so when they need nothing else"),
    (BARRIER_BY_RESOURCES,
     "4983f802 7427 4983f801 755d 488b45d0 488b5808 4889df be02000000 e8???????? 48b9004600c00f040000 eb1f"
     "488b45d0 488b5808 4889df be02000000 e8???????? 48b9004600c010040000 488908 488d7008 4889df 4883c418 5b 415c 415d 415e 415f 5d e9????????"
     "4883c418 5b 415c 415d 415e 415f 5d c3",
     "488b45d0 488b5808 4889df 6a0b5e 4d89c4 49bd004600c00f040000 90 e8???????? 4183e402 49c1e41f 4d01ec 4c8928 4c896008"
     "48b9004303c00000c088 48894810 83c9ff eb23 6690 c740200a000000 488d702c 4889df 4883c418 5b 415c 415d 415e 415f 5d e9????????"
     "48894818 b9004200c0 48894824 ebce",
     "barriers in a render pass clear the shaders' caches"),
    (BARRIER_BY_SCOPE, "4883f901 740e 4883f902 7535", "4989c8 31c9 e8{barrier by resources} eb35", "and so do those by scope"),
    (COPY_FMASK_SIZE, "8b4660 89430c", "8b4668 89430c", "copies find the FMASK of an array's layers"),
    (COPY_FMASK_KEY, "8b4660 894704", "8b4668 894704", "and keep its size by its rows"),
    (SET_COMPUTE_TEXTURE, "48c7c2ffffffff", "48c7c200000000", "no texture is the table's empty entry in compute passes"),
    (SET_RENDER_TEXTURE, "48c7c2ffffffff", "48c7c200000000", "and in render passes"),
    (SET_TRACED_RENDER_TEXTURE, "48c7c2ffffffff", "48c7c200000000", "and in those of a GPU trace"),
    (ENCODE_TEXTURE, "49c7c1ffffffff", "49c7c100000000", "and in argument buffers"),
    (ENCODE_TEXTURES, "49c7c6ffffffff", "49c7c600000000", "and in several of their textures at once"),
]
CALLED = {"{barrier by resources}": BARRIER_BY_RESOURCES}  # in new bytes: the distance to that function from the byte after it
LC_SEGMENT_64, LC_SYMTAB, MH_MAGIC_64, CPU_TYPE_X86_64 = 0x19, 0x2, 0xFEEDFACF, 0x01000007


def bytes_of(code):  # None for "??"
    return [None if pair == "??" else int(pair, 16) for pair in re.findall("..", code.replace(" ", ""))]


def with_calls(code, address, address_of):  # of code that will be at this address
    for name, function in CALLED.items():
        before, found, _ = code.partition(name)
        if found:
            code = code.replace(name, struct.pack("<i", address_of[function] - (address + len(bytes_of(before)) + 4)).hex())
    return code


def with_any_calls(code):
    for name in CALLED:
        code = code.replace(name, "????????")
    return code


def pattern_of(code):
    return re.compile(b"".join(b"." if byte is None else re.escape(bytes([byte])) for byte in code), re.DOTALL)


def main():
    path = sys.argv[1]
    data = bytearray(open(path, "rb").read())
    magic, cputype, _, _, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", data, 0)
    if magic != MH_MAGIC_64 or cputype != CPU_TYPE_X86_64:
        sys.exit("not a thin x86_64 Mach-O")
    pos, text, symtab = 32, None, None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, pos)
        if cmd == LC_SEGMENT_64 and data[pos + 8:pos + 24].rstrip(b"\0") == b"__TEXT":
            text = struct.unpack_from("<QQQQ", data, pos + 24)  # vmaddr, vmsize, fileoff, filesize
        elif cmd == LC_SYMTAB:
            symtab = struct.unpack_from("<IIII", data, pos + 8)
        pos += size
    if not text or not symtab:
        sys.exit("no __TEXT segment or symbol table")
    symoff, nsyms, stroff, _ = symtab
    syms = [struct.unpack_from("<IBBHQ", data, symoff + 16 * i) for i in range(nsyms)]
    syms = [(bytes(data[stroff + s[0]:data.index(b"\0", stroff + s[0])]), s[4]) for s in syms if s[1] & 0x0E == 0x0E]
    starts = sorted(value for _, value in syms)
    address_of = dict(reversed(syms))  # the first one, if there are several of a name
    for symbol, old, new, what in FIXES:
        func = address_of.get(symbol)
        if func is None:
            sys.exit("%s not in the symbol table" % symbol.decode())
        end = next((s for s in starts if s > func), func + 0x1000)
        lo, hi = func - text[0] + text[2], end - text[0] + text[2]
        body = bytes(data[lo:hi])
        places = [found.start() for found in pattern_of(bytes_of(old)).finditer(body)]
        if pattern_of(bytes_of(with_any_calls(new))).search(body) and not places:
            sys.exit("already patched (%s)" % what)
        if len(places) != 1:
            sys.exit("%s: expected the old bytes once in %s, found %d" % (what, symbol.decode(), len(places)))
        at = lo + places[0]
        new = bytes_of(with_calls(new, func + places[0], address_of))
        assert len(new) == len(bytes_of(old))
        data[at:at + len(new)] = bytes(data[at + i] if byte is None else byte for i, byte in enumerate(new))
        print("AMDMTLBronzeDriver: %s at %#x" % (what, text[0] + at - text[2]))
    open(path, "wb").write(data)


if __name__ == "__main__":
    main()
