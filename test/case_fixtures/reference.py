"""Reference Unicode case mapping, read straight from the UCD 17.0.0 files (no Python unicodedata),
and the expected-values file test/case_mapping_conformance_test.mdk checks the library against.

Usage: python3 -I test/case_fixtures/reference.py <ucd dir> > test/case_fixtures/CaseMappings.txt

The directory holds UnicodeData.txt, SpecialCasing.txt and DerivedCoreProperties.txt of
https://www.unicode.org/Public/17.0.0/ucd/ (sha256-checked). This is a second implementation of the
mapping, independent of generate.py: full mappings are the unconditional SpecialCasing rows (no
language tag, no context) over the UnicodeData simple mappings; `lower` applies Final_Sigma (Unicode
17.0 core spec, section 3.13, Table 3-17) with Cased and Case_Ignorable from DerivedCoreProperties.
A code point that is both Cased and Case_Ignorable is skipped as case-ignorable (the reading of CPython
`str.lower` and Rust), not counted as the cased letter of the table's regex read literally;
`title1` (capitalize) maps the first code point through its full titlecase mapping.

Output: a header, then two sections. "mappings": one line per code point any of whose three mappings
(upper, lower, title of the lone character) is not the identity, as `<cp> U <cps> L <cps> T <cps>`
(hex). "sigma": for every scalar value x, the lowercase of "Alpha x Sigma" and "Alpha Sigma x" (Greek capitals),
one line `<x> <last code point> <second code point>` (decimal) where the pair is not the default
(U+03C3 at the end of the first, U+03C2 second in the other).
"""
import os
import sys
from hashlib import sha256
from pathlib import Path

# The sha256 pins live once, in generate.py next to this file; `python3 -I` puts no script directory on sys.path.
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from generate import HASHES


def _check(d):
    for name, want in HASHES.items():
        got = sha256((d / name).read_bytes()).hexdigest()
        if got != want:
            raise ValueError(f'{name}: {got} != {want}')


def _ranges(lines, prop):
    out = set()
    for line in lines:
        f = [x.strip() for x in line.split('#')[0].split(';')]
        if len(f) < 2 or f[1] != prop:
            continue
        b = f[0].split('..')
        for cp in range(int(b[0], 16), int(b[-1], 16) + 1):
            out.add(cp)
    return out


class Case:
    def __init__(self, d):
        d = Path(d)
        _check(d)
        self.su, self.sl, self.st = {}, {}, {}
        for line in (d / 'UnicodeData.txt').read_text().splitlines():
            f = line.split(';')
            cp = int(f[0], 16)
            if f[12]:
                self.su[cp] = int(f[12], 16)
            if f[13]:
                self.sl[cp] = int(f[13], 16)
            if f[14]:
                self.st[cp] = int(f[14], 16)
            elif f[12]:
                self.st[cp] = int(f[12], 16)
        self.fu, self.fl, self.ft = {}, {}, {}
        self.conditional = []
        for line in (d / 'SpecialCasing.txt').read_text().splitlines():
            body = line.split('#')[0].strip()
            if not body:
                continue
            f = [x.strip() for x in body.split(';')]
            cp = int(f[0], 16)
            cond = f[4] if len(f) > 4 else ''
            if cond:
                self.conditional.append((cp, cond))
                continue
            seq = lambda s: [int(x, 16) for x in s.split()] if s else []
            self.fl[cp] = seq(f[1])
            self.ft[cp] = seq(f[2])
            self.fu[cp] = seq(f[3])
        dcp = (d / 'DerivedCoreProperties.txt').read_text().splitlines()
        self.cased = _ranges(dcp, 'Cased')
        self.ignorable = _ranges(dcp, 'Case_Ignorable')

    def up1(self, cp):
        if cp in self.fu:
            return self.fu[cp]
        return [self.su.get(cp, cp)]

    def lo1(self, cp):
        if cp in self.fl:
            return self.fl[cp]
        return [self.sl.get(cp, cp)]

    def ti1(self, cp):
        if cp in self.ft:
            return self.ft[cp]
        return [self.st.get(cp, cp)]

    def final_sigma(self, cps, i):
        j = i - 1
        while j >= 0 and cps[j] in self.ignorable:
            j -= 1
        if j < 0 or cps[j] not in self.cased:
            return False
        k = i + 1
        while k < len(cps) and cps[k] in self.ignorable:
            k += 1
        return not (k < len(cps) and cps[k] in self.cased)

    def upper(self, s):
        return ''.join(chr(c) for cp in map(ord, s) for c in self.up1(cp))

    def lower(self, s):
        cps = [ord(c) for c in s]
        out = []
        for i, cp in enumerate(cps):
            if cp == 0x03A3:
                out.append(0x03C2 if self.final_sigma(cps, i) else 0x03C3)
            else:
                out.extend(self.lo1(cp))
        return ''.join(map(chr, out))

    def title1(self, s):
        if not s:
            return s
        return ''.join(map(chr, self.ti1(ord(s[0])))) + s[1:]


def load(d):
    return Case(d)


def codes(s):
    return ''.join(' %04X' % ord(c) for c in s)


def main():
    C = load(sys.argv[1])
    out = ['# Unicode 17.0.0 case mappings, written by test/case_fixtures/reference.py.']
    for name, want in HASHES.items():
        out.append('# %s sha256 %s' % (name, want))
    out.append('# section: mappings')
    for cp in range(0x110000):
        if 0xD800 <= cp <= 0xDFFF:
            continue
        ch = chr(cp)
        u, l, t = C.upper(ch), C.lower(ch), C.title1(ch)
        if u == ch and l == ch and t == ch:
            continue
        out.append('%04X U%s L%s T%s' % (cp, codes(u), codes(l), codes(t)))
    out.append('# section: sigma')
    for cp in range(0x110000):
        if 0xD800 <= cp <= 0xDFFF:
            continue
        x = chr(cp)
        before = C.lower('\u0391' + x + '\u03a3')
        after = C.lower('\u0391\u03a3' + x)
        b, a = ord(before[-1]), ord(after[1])
        if not (b == 963 and a == 962):
            out.append('%d %d %d' % (cp, b, a))
    sys.stdout.write('\n'.join(out) + '\n')


if __name__ == '__main__':
    main()
