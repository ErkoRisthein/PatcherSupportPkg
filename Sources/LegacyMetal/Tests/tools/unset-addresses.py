# unset-addresses.py <folder>...: reads the Gen7 machine code in replies of Intel's compiler and names every register address that is made from a register which no
# earlier instruction sets. A texture's number read there is whatever ran before on that thread: writes go to another texture, or hang the GPU (i148).
# The replies: LOCALCC_DUMP=<folder> with localcc.dylib, for example around a test or fuzzer that only builds. Written for Ivy Bridge.
import glob, struct, sys

SHL, ADD = 0x09, 0x40
SENDS = {0x31, 0x32}
THREE_SOURCES = {0x59, 0x5a, 0x5b, 0x5c}
FLOW = {0x20, 0x22, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2c, 0x2e, 0x30, 0x7e}
OPCODES = FLOW | SENDS | THREE_SOURCES | {0x01, 0x02, *range(0x04, 0x0a), 0x0c, 0x10, 0x11, 0x21, 0x23, 0x2b, 0x38, *range(0x40, 0x52), *range(0x54, 0x59), 0x60}
GENERAL, IMMEDIATE, ADDRESS_REGISTER = 1, 3, 0x10
FIRST_FREE = 16  # the registers before it may hold what the thread starts with
SHORTEST = 9  # instructions: anything less is data that looks like code


class Instruction:
    def __init__(self, data, at):
        words = struct.unpack_from('<2I', data, at)
        self.opcode, self.is_compact = words[0] & 0x7f, bool(words[0] >> 29 & 1)
        self.size = 8 if self.is_compact else 16
        self.is_code = self.opcode in OPCODES and not words[0] & 0x80 and at + self.size <= len(data)
        self.destination, self.length, self.source, self.sets_address, self.ends_thread = None, 1, None, False, False
        if not self.is_code or self.opcode in FLOW: return
        self.length = 2 if self.is_compact or words[0] >> 21 & 7 == 4 else 1
        if self.is_compact:
            self.destination, self.source = words[1] >> 8 & 0xff, words[1] >> 16 & 0xff
            return
        words = struct.unpack_from('<4I', data, at)
        self.ends_thread = self.opcode in SENDS and bool(words[3] >> 31)
        if self.opcode in THREE_SOURCES:
            self.destination = words[1] >> 24
            return
        is_indirect, file, number = words[1] >> 31, words[1] & 3, words[1] >> 21 & 0xff
        if file == GENERAL and not is_indirect: self.destination = number
        self.sets_address = file == 0 and not is_indirect and number & 0xf0 == ADDRESS_REGISTER
        if words[1] >> 5 & 3 == GENERAL and not words[2] >> 15 & 1: self.source = words[2] >> 5 & 0xff
        if self.opcode in SENDS and words[1] >> 10 & 3 == IMMEDIATE: self.length = max(1, words[3] >> 20 & 31)


def programs(data):  # every run of instructions up to a send that ends the thread; they may start at any byte
    seen = set()
    for start in range(len(data) - 16):
        at, run = start, []
        while at not in seen and at + 16 <= len(data):
            instruction = Instruction(data, at)
            if not instruction.is_code: break
            seen.add(at)
            run.append(instruction)
            at += instruction.size
            if instruction.ends_thread: break
        if len(run) >= SHORTEST and run[-1].ends_thread: yield run


def unset_addresses(program):  # (instruction, register) of each, and how many register addresses there are
    setters, faults, addresses = {}, [], 0
    for number, instruction in enumerate(program):
        if instruction.sets_address and instruction.opcode == SHL:  # address = register's number << 2, or in bytes; the number is a sum of a constant and the index
            addresses += 1
            made = setters.get(instruction.source)
            index = made.source if made and made.opcode == ADD else None
            if index is not None and index >= FIRST_FREE and index not in setters: faults.append((number, index))
        if instruction.destination is not None:
            for register in range(instruction.destination, instruction.destination + instruction.length): setters[register] = instruction
    return faults, addresses


def main(folders):
    replies = unread = total = addressed = faulty = 0
    for name in sorted(name for folder in folders for name in glob.glob(folder + '/reply-*.bin')):
        with open(name, 'rb') as reply: found = list(programs(reply.read()))
        replies, unread = replies + 1, unread + (not found)
        for program in found:
            faults, addresses = unset_addresses(program)
            total, addressed, faulty = total + 1, addressed + bool(addresses), faulty + bool(faults)
            if faults: print(f'{name}: {len(program)} instructions, {addresses} register addresses, from an unset register:', *(f'r{register} at {number}' for number, register in faults[:4]))
    print(f'{replies} replies ({unread} without code), {total} programs, {addressed} with register addresses, {faulty} with one from an unset register')
    return bool(faulty)


if __name__ == '__main__': sys.exit(main(sys.argv[1:]))
