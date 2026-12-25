#!/usr/bin/env python3
"""Minimal Chip32 assembler, driven by Analogue's bass architecture table.

    tools/jagcd/c32asm.py <chip32.vm.arch> <in.asm> <out.bin>
    tools/jagcd/c32asm.py --selftest <chip32.vm.arch> <asm> <bin> [<asm> <bin> ...]   assemble and compare byte for byte

Written so the loader can be built without downloading and running the prebuilt bass binary. It implements the subset
of bass syntax that Chip32 loaders use: `architecture`/`output` lines (ignored), `constant NAME = expr`, `label:`,
`db` (strings and numbers), `align(n)`, `//` comments, and every instruction line of chip32.vm.arch. It is validated
by reproducing reference binaries byte for byte (Analogue's chip32_test.asm/.bin, agg23's PC Engine loader) and it refuses
operands that would be truncated.

Encoding rules taken from the table (confirmed by the reference binaries):
  * tokens are emitted in order; 4-bit tokens pair into one byte, the first in the high nibble;
  * `$xx` is a byte; `%bbbb` 4 literal bits; `=x` the argument at its declared width (r*04 -> 4 bits, *16 -> 16 bits
    little endian); `~x` the low 16 bits; `>>16x` bits 31..16; `Cx` / `C>>16x` the complemented halves; `Dx` the
    4-bit argument minus one; `>>NNx` (NN < 16) the 4-bit field (x >> NN) & 0xF;
  * the first table line whose pattern matches and whose 16-bit arguments fit is used (16-bit before 32-bit forms).
"""
import re, sys

def parse_arch(path):
    rules = []
    for ln in open(path):
        ln = ln.rstrip("\n")
        if not ln.strip() or ln.startswith("//") or ln.startswith("#"):
            continue
        pat, enc = ln.split(";", 1)
        pat = " ".join(pat.split())
        # pattern -> regex; arguments a, b, c, d in order of appearance
        names = iter("abcd")
        widths = {}
        rx = ""
        i = 0
        while i < len(pat):
            if pat.startswith("r*04", i):
                n = next(names); widths[n] = ("reg", 4); rx += r"r(?P<%s>1[0-5]|[0-9])" % n; i += 4
            elif pat.startswith("*16", i) or pat.startswith("*04", i):
                n = next(names); widths[n] = ("num", int(pat[i+1:i+3])); rx += r"(?P<%s>[^,()\s][^,()]*?)" % n; i += 3
            elif pat[i] == " ":
                rx += r"\s+"; i += 1
            elif pat[i] == ",":
                rx += r"\s*,\s*"; i += 1
            else:
                rx += re.escape(pat[i]); i += 1
        rules.append((re.compile("^" + rx + "$", re.I), widths, enc.split(), pat))
    return rules

def evaluate(expr, sym):
    expr = expr.strip()
    def tok(m):
        t = m.group(0)
        if t[:2].lower() == "0x": return str(int(t, 16))
        if t[0].isdigit(): return t
        if t in sym: return str(sym[t])
        raise KeyError(t)
    e = re.sub(r"0[xX][0-9A-Fa-f]+|\d+|[A-Za-z_]\w*", tok, expr)
    if not re.fullmatch(r"[0-9+\-*/()<>&|^~ ]+", e): raise SystemExit("bad expression: %r" % expr)
    return int(eval(e, {"__builtins__": {}}, {}))

def check_range(enc, args, src):
    """Refuse any operand the encoding would truncate."""
    for n, (v, w) in args.items():
        toks = [t for t in enc if t[-1] == n and not t.startswith("%") and not t.startswith("$")]
        if w == 4 and any(t == "=" + n for t in toks): continue          # register field
        if any(t.startswith("D") for t in toks):
            if not 1 <= v <= 16: raise SystemExit("operand %d out of range 1..16: %r" % (v, src))
            continue
        nib = [int(t[2:4]) for t in toks if t.startswith(">>") and not t.startswith(">>16")]
        if nib and not any(t.startswith("~") for t in toks):
            mask = 0
            for sh in nib: mask |= 0xF << sh
            if v < 0 or v & ~mask: raise SystemExit("address 0x%x not encodable (mask 0x%x): %r" % (v, mask, src))
            continue
        if any(t.startswith(("~", "C", ">>16")) for t in toks):
            if not -(1 << 31) <= v <= 0xFFFFFFFF: raise SystemExit("operand out of 32-bit range: %r" % src)
            continue
        if w == 16 and not 0 <= v <= 0xFFFF: raise SystemExit("operand out of 16-bit range: %r" % src)

def encode(enc, args):
    out, half = bytearray(), [None]
    def nib(v):
        v &= 0xF
        if half[0] is None: half[0] = v
        else: out.append((half[0] << 4) | v); half[0] = None
    def byte(v):
        assert half[0] is None, "byte token on a half byte"
        out.append(v & 0xFF)
    for t in enc:
        if t.startswith("$"): byte(int(t[1:], 16))
        elif t.startswith("%"):
            for k in range(0, len(t) - 1, 4): nib(int(t[1+k:5+k], 2))
        elif t.startswith("="):
            v, w = args[t[1]]
            if w == 4: nib(v)
            else: byte(v); byte(v >> 8)
        elif t.startswith("~"):
            v, _ = args[t[1]]; byte(v); byte(v >> 8)
        elif t.startswith("C>>16"):
            v, _ = args[t[5]]; v = ~v >> 16; byte(v); byte(v >> 8)
        elif t.startswith("C"):
            v, _ = args[t[1]]; v = ~v; byte(v); byte(v >> 8)
        elif t.startswith(">>16"):
            v, _ = args[t[4]]; byte(v >> 16); byte(v >> 24)
        elif t.startswith(">>"):
            sh, n = int(t[2:4]), t[4]; nib(args[n][0] >> sh)
        elif t.startswith("D"):
            nib(args[t[1]][0] - 1)
        else:
            raise ValueError("unknown token " + t)
    assert half[0] is None, "odd nibble count"
    return bytes(out)

def assemble(arch, src):
    rules = parse_arch(arch)
    lines = []
    for raw in open(src):
        s = raw.split("//", 1)[0].strip()
        if s: lines.append(s)
    sym, prev, out = {}, None, None
    for it in range(12):                    # lenient passes until every symbol is stable, then one strict pass
        strict = prev is not None and prev == sym
        prev = dict(sym)
        pas = 2 if strict else 1
        pc, out = 0, bytearray()
        for s in lines:
            if s.startswith("architecture") or s.startswith("output"): continue
            m = re.match(r"constant\s+(\w+)\s*=\s*(.+)$", s)
            if m:
                sym[m.group(1)] = evaluate(m.group(2), sym); continue
            m = re.match(r"(\w+):\s*(.*)$", s)
            if m:
                sym[m.group(1)] = pc; s = m.group(2).strip()
                if not s: continue
            m = re.match(r"align\((\d+)\)$", s)
            if m:
                n = int(m.group(1))
                while pc % n: out.append(0); pc += 1
                continue
            if s.lower().startswith("db "):
                for part in re.findall(r'"[^"]*"|[^,]+', s[3:]):
                    part = part.strip()
                    if part.startswith('"'): b = part[1:-1].encode()
                    else: b = bytes([evaluate(part, sym) & 0xFF]) if pas == 2 or not re.search(r"[A-Za-z_]", part) else b"\0"
                    out += b; pc += len(b)
                continue
            for rx, widths, enc, pat in rules:
                m = rx.match(s)
                if not m: continue
                args, fits = {}, True
                for n, (kind, w) in widths.items():
                    if kind == "reg": args[n] = (int(m.group(n)), 4)
                    else:
                        try: v = evaluate(m.group(n).lstrip("#"), sym)
                        except KeyError:
                            if pas == 2: raise
                            v = 0
                        if w == 16 and not (0 <= v <= 0xFFFF) and "~" not in " ".join(enc) and "C>>16" not in " ".join(enc) and ">>16" not in " ".join(enc):
                            fits = False
                        args[n] = (v, w)
                if not fits: continue
                if pas == 2: check_range(enc, args, s)
                b = encode(enc, args); out += b; pc += len(b); break
            else:
                raise SystemExit("no table rule for: %r" % s)
            if pc % 2: raise SystemExit("instruction at odd address after: %r" % s)
        if strict:
            if sym != prev: raise SystemExit("symbols changed in the final pass")
            if pc > 0x2000: raise SystemExit("program larger than 8 KiB")
            return bytes(out)
    raise SystemExit("symbols did not converge")

if __name__ == "__main__":
    a = sys.argv[1:]
    if a and a[0] == "--selftest":
        arch, pairs, ok = a[1], a[2:], True
        for i in range(0, len(pairs), 2):
            got, want = assemble(arch, pairs[i]), open(pairs[i+1], "rb").read()
            same = got == want
            ok &= same
            print("%s %s (%d vs %d bytes)" % ("IDENTICAL" if same else "DIFFERS", pairs[i], len(got), len(want)))
            if not same:
                for k in range(min(len(got), len(want))):
                    if got[k] != want[k]: print("  first difference at 0x%x: %02x vs %02x" % (k, got[k], want[k])); break
        sys.exit(0 if ok else 1)
    if len(a) != 3: sys.exit(__doc__)
    b = assemble(a[0], a[1])
    open(a[2], "xb").write(b)
    print("wrote %s (%d bytes)" % (a[2], len(b)))
