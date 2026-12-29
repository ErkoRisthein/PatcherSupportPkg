"""fix_bronze_texture_descriptor.py <AMDMTLBronzeDriver> <Darwin major>: the Monterey Bronze driver reads two fields of the
texture descriptor at Monterey's offsets; this rewrites the offsets, in place, to where that macOS version's Metal has them.

The driver reads MTLTextureDescriptorPrivate (what -[MTLTextureDescriptorInternal descriptorPrivate] points to) directly.
Newer versions of Metal put fields in front of the last three:

    offset of                      resolvedUsage  cpuCacheMode  storageMode
    macOS 12, 13                   0xa8           0xb0          0xb8
    macOS 15 (Darwin 24)           0xb0           0xb8          0xc0         colorSpaceConversionMatrix added
    macOS 26 (Darwin 25)           0xc0           0xc8          0xd0         writeAccessPattern, placementSparsePageSize too

(from the _private ivar's type encoding in each version's shared cache). So the driver took colorSpaceConversionMatrix, 0, for
the usage, and cpuCacheMode or placementSparsePageSize for the storage mode: no texture was marked as read, written or
rendered to by shaders, none was private, and private textures got the slow 1D tiling (35% lower blending rate on a FirePro
D500), as reported by scarabeeta. The layout code also asks for usage 5 (shader read + render target) with 4 or more samples.

Every read is in one of the functions below. Each is found through the symbol table and must hold exactly the instructions
listed, so a driver that is already fixed or built differently is refused. Run before signing.
"""
import struct
import sys

USAGE, STORAGE_MODE = 0xA8, 0xB8  # Monterey's offsets
OFFSETS = {24: {USAGE: 0xB0, STORAGE_MODE: 0xC0}, 25: {USAGE: 0xC0, STORAGE_MODE: 0xD0}}
TEXTURE = b"-[BronzeMtlTexture "
READS = [  # function (symbol prefix), bytes before the 32-bit offset, offset, bytes after it, how many
    (TEXTURE + b"initInternalWithDevice:descriptor:]", "418b8d", USAGE, "", 4),               # movl  usage(%r13), %ecx
    (TEXTURE + b"initInternalWithDevice:descriptor:]", "4983bd", STORAGE_MODE, "02", 1),      # cmpq  $2, storageMode(%r13)
    (TEXTURE + b"initWithHeap:resource:offset:length:device:descriptor:]", "418b8e", USAGE, "", 4),  # movl  usage(%r14), %ecx
    (TEXTURE + b"initIOSurfaceWithDevice:descriptor:iosurface:plane:field:]", "8b83", USAGE, "", 4),  # movl  usage(%rbx), %eax
    (b"__ZL28amdMtlBronzeGetTexLayoutInfo", "8b93", USAGE, "", 3),                            # movl  usage(%rbx), %edx
    (b"__ZL28amdMtlBronzeGetTexLayoutInfo", "8bb3", USAGE, "", 1),                            # movl  usage(%rbx), %esi
    (b"__ZL28amdMtlBronzeGetTexLayoutInfo", "4183b8", USAGE, "05", 1),                        # cmpl  $5, usage(%r8)
    (b"__ZL28amdMtlBronzeGetTexLayoutInfo", "664183b8", USAGE, "00", 1),                      # cmpw  $0, usage(%r8)
    (b"__ZL35amdBronzeMtlAddrLibGetBaseArrayMode", "6683be", USAGE, "00", 1),                 # cmpw  $0, usage(%rsi)
    (b"__ZL35amdBronzeMtlAddrLibGetBaseArrayMode", "488b86", STORAGE_MODE, "", 1),            # movq  storageMode(%rsi), %rax
]
LC_SEGMENT_64, LC_SYMTAB, MH_MAGIC_64, CPU_TYPE_X86_64 = 0x19, 0x2, 0xFEEDFACF, 0x01000007


def text_and_symbols(data):
    """((vmaddr, file offset) of __TEXT, [(name, address)] of the functions defined in the file)"""
    magic, cputype, _, _, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", data, 0)
    if magic != MH_MAGIC_64 or cputype != CPU_TYPE_X86_64:
        sys.exit("not a thin x86_64 Mach-O")
    pos, text, symtab = 32, None, None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, pos)
        if cmd == LC_SEGMENT_64 and data[pos + 8:pos + 24].rstrip(b"\0") == b"__TEXT":
            vmaddr, _, fileoff, _ = struct.unpack_from("<QQQQ", data, pos + 24)
            text = (vmaddr, fileoff)
        elif cmd == LC_SYMTAB:
            symtab = struct.unpack_from("<IIII", data, pos + 8)
        pos += size
    if not text or not symtab:
        sys.exit("no __TEXT segment or symbol table")
    symoff, nsyms, stroff, _ = symtab
    entries = [struct.unpack_from("<IBBHQ", data, symoff + 16 * i) for i in range(nsyms)]
    return text, [(bytes(data[stroff + e[0]:data.index(b"\0", stroff + e[0])]), e[4]) for e in entries if e[1] & 0x0E == 0x0E]


def occurrences(body, wanted):
    at, found = body.find(wanted), []
    while at >= 0:
        found.append(at)
        at = body.find(wanted, at + 1)
    return found


def main():
    path, darwin = sys.argv[1], int(sys.argv[2])
    if darwin not in OFFSETS:
        sys.exit("no offsets known for Darwin %d" % darwin)
    data = bytearray(open(path, "rb").read())
    (vmaddr, fileoff), symbols = text_and_symbols(data)
    starts = sorted({address for _, address in symbols})
    writes = []
    for symbol, before, offset, after, count in READS:
        function = [address for name, address in symbols if name.startswith(symbol)]
        if len(function) != 1:
            sys.exit("%s: found %d times in the symbol table" % (symbol.decode(), len(function)))
        end = next(s for s in starts if s > function[0])
        low = function[0] - vmaddr + fileoff
        body = bytes(data[low:end - vmaddr + fileoff])
        before, after = bytes.fromhex(before), bytes.fromhex(after)
        found = occurrences(body, before + struct.pack("<I", offset) + after)
        if len(found) != count:
            sys.exit("%s: expected %d reads of %#x by %s, found %d" % (symbol.decode(), count, offset, before.hex(), len(found)))
        writes += [(low + at + len(before), OFFSETS[darwin][offset]) for at in found]
    if len({at for at, _ in writes}) != len(writes):
        sys.exit("two entries match the same instruction")
    for at, offset in writes:
        struct.pack_into("<I", data, at, offset)
    open(path, "wb").write(data)
    print("AMDMTLBronzeDriver: %d reads of the texture descriptor moved to Darwin %d's offsets" % (len(writes), darwin))


if __name__ == "__main__":
    main()
