# wide-expressions.py <count> [seed] [signs], or: wide-expressions.py products
# Random 64-bit expressions, or sums and comparisons of all kinds of products with all kinds of values, for wide-expressions.mm: one F(...) a line, the same text in
# Metal and C++. signs: mostly one 32-bit value extended both ways. x and w are uints, y and z ulongs. The constants are the ones compilers rewrite: powers of two and their negatives, and the edges of 32 bits.
import random, sys

if sys.argv[1] == "products":
    products = ["z * -2ull", "u64(x) * -4ull", "z * -1ull", "z << 2", "z * 0xfffffffcull", "u64(x) * 0xfffffffeull", "0 - z", "0 - (z << 3)", "~z", "~(z << 2)", "z * 0x500000004ull",
                "u64(x) << 5", "u64(x) * -0x80000000ull", "z * -12ull", "u64(i64(int(x))) * -2ull", "z * -0x100000000ull"]
    products += ["u64(uint(u64(x) * -8ull))", "u64(x * 0xfffffff8u)", "u64(x << 2)", "u64(uint(z << 3))", "u64(i64(int(x << 2)))", "u64(i64(int(x * 0xfffffffcu)))", "(z * -4ull & 0xffffffffull)",
                 "(z * -4ull & 0xffffffffffull)", "((z << 2) & 0xffffffffull)", "u64(0u - (x << 2))", "u64(uint(z * -2ull) + w)", "u64(0u - x)", "u64(~x)", "u64(uint(z * -4ull)) * 3",
                 "((y << 32) | u64(x * 0xfffffffcu))", "((y << 32) + u64(x << 2))", "u64(w - (x << 2))", "u64(5u - (x << 2))", "u64(uint(-4ull - (z << 2)))", "(z * -4ull >> 1)", "(z * -4ull ^ y)",
                 "(z * -4ull | 1)", "u64((x & 7) << 4)", "u64((x & 7) * 0xfffffff0u)", "u64(x < 3 ? x << 2 : w * 0xfffffffcu)", "u64(w < 3 ? 0 : x * 0xfffffffcu)"]
    values = ["-5ull", "4ull", "0x100000000ull", "0xffffffff00000000ull", "0xfffffffeffffffffull", "0x500000010ull", "y", "u64(w)", "u64(i64(int(w)))", "(y + 3)", "(y << 1)", "(y * -2ull)"]
    for p in products:
        for v in values:
            print(f"F(({p}) + {v})\nF(({p}) - {v})\nF({v} - ({p}))")
            for op in ["<", ">", "<=", ">=", "==", "!="]:
                print(f"F(({p}) {op} {v} ? 7 : 9)")
                if op not in ("==", "!="): print(f"F(i64({p}) {op} i64({v}) ? 7 : 9)")
    sys.exit()

r = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 1)
constants = ["1ull", "2ull", "3ull", "4ull", "5ull", "8ull", "12ull", "16ull", "-1ull", "-2ull", "-4ull", "-8ull", "-12ull", "0xffffffffull", "0x100000000ull", "0x80000000ull", "0x7fffffffull",
             "0xfffffffcull", "0x500000000ull", "0x7ffffffffull", "0xffffffff00000000ull", "0x8000000000000000ull", "255ull", "0xffffull"]
shifts = [1, 2, 3, 4, 5, 8, 16, 24, 31, 32, 33, 40, 48, 63]
variables = ["u64(x)", "u64(x)", "y", "z", "z", "u64(w)", "u64(i64(int(x)))", "u64(x & 3)"]
if sys.argv[3:] == ["signs"]: variables = ["u64(x)", "u64(i64(int(x)))", "u64(x)", "u64(i64(int(x)))", "y"]

def expression(depth):
    if depth == 0 or r.random() < .08: return r.choice(variables) if r.random() < .72 else r.choice(constants)
    k, e = r.random(), lambda: expression(depth - 1)
    if k < .22: return f"({e()} + {e()})"
    if k < .42: return f"({e()} - {e()})"
    if k < .52: return f"({e()} * {e() if r.random() < .33 else r.choice(constants)})"
    if k < .62: return f"({e()} << {r.choice(shifts)})"
    if k < .68: return f"({e()} >> {r.choice(shifts)})"
    if k < .72: return f"u64(i64({e()}) >> {r.choice(shifts)})"
    if k < .76: return f"({e()} << (x & {r.choice([7, 31, 63])}))"
    if k < .86: return f"({e()} {r.choice('&&||^')} {e()})"
    if k < .89: return f"(~{e()})"
    if k < .92: return f"(0 - {e()})"
    if k < .95: return f"u64(uint({e()}))"
    if k < .97: return f"u64(i64(int({e()})))"
    if k < .985: return f"({e()} {r.choice(['<', '>', '==', '<=', '!='])} {e()} ? {e()} : {e()})"
    return f"(i64({e()}) {r.choice(['<', '>', '<=', '>='])} i64({e()}) ? {e()} : {e()})"

for _ in range(int(sys.argv[1])): print(f"F({expression(r.choice([2, 3, 3, 4]))})")
