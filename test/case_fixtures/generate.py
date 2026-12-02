"""Generate the Unicode 17.0 case-mapping tables inside stdlib/string.mdk.

Usage: python3 -I test/case_fixtures/generate.py <ucd dir> <path of stdlib/string.mdk>

The directory holds UnicodeData.txt, SpecialCasing.txt and DerivedCoreProperties.txt of
https://www.unicode.org/Public/17.0.0/ucd/ (the last under ucd/); each file is checked against its
published sha256. Only the text between the two marker lines at the end of string.mdk is rewritten;
running the script again leaves the file unchanged.

Each table is one triple-quoted string literal (`medaka fmt` keeps that spelling) whose code points
are the field values, turned into an `Array Char` by a single `stringToChars` when the module starts. Every field is a Unicode scalar value (never a
surrogate or U+0000), so deltas are biased by BIAS and padding is U+FFFFF.

  caseRows     five fields per row: lo, hi, upper delta, lower delta, title delta (each + BIAS);
               an alternating row (even offsets lowercase to the next code point, odd offsets
               uppercase and titlecase to the previous one) holds ALT in the upper field.
  specialRows  five fields per row: key = code point * 4 + kind (0 upper, 1 lower, 2 title),
               length, then up to three code points (padded): the full mappings that differ from
               the simple one. Only unconditional SpecialCasing rows (no language tag, no context).
  propRows     three fields per row: lo, hi, bits (1 Cased, 2 Case_Ignorable).
"""
from hashlib import sha256
from pathlib import Path
import sys

HASHES = {
    'UnicodeData.txt': '2e1efc1dcb59c575eedf5ccae60f95229f706ee6d031835247d843c11d96470c',
    'SpecialCasing.txt': 'efc25faf19de21b92c1194c111c932e03d2a5eaf18194e33f1156e96de4c9588',
    'DerivedCoreProperties.txt': '24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08',
}
BEGIN = '-- begin generated case data'
END = '-- end generated case data'
BIAS = 0x80000
ALT = 0xFFFFF
PAD = 0xFFFFF


def load(d):
    d = Path(d)
    for name, want in HASHES.items():
        got = sha256((d / name).read_bytes()).hexdigest()
        if got != want:
            raise ValueError(f'{name}: expected {want}, got {got}')
    su, sl, st = {}, {}, {}
    for line in (d / 'UnicodeData.txt').read_text().splitlines():
        f = line.split(';')
        cp = int(f[0], 16)
        if f[12]:
            su[cp] = int(f[12], 16)
        if f[13]:
            sl[cp] = int(f[13], 16)
        if f[14]:
            st[cp] = int(f[14], 16)
        elif f[12]:
            st[cp] = int(f[12], 16)
    full = ({}, {}, {})
    for line in (d / 'SpecialCasing.txt').read_text().splitlines():
        body = line.split('#')[0].strip()
        if not body:
            continue
        f = [x.strip() for x in body.split(';')]
        if len(f) > 4 and f[4]:
            continue
        cp = int(f[0], 16)
        for kind, col in ((0, 3), (1, 1), (2, 2)):
            full[kind][cp] = [int(x, 16) for x in f[col].split()] if f[col] else []
    cased, ignorable = set(), set()
    for line in (d / 'DerivedCoreProperties.txt').read_text().splitlines():
        f = [x.strip() for x in line.split('#')[0].split(';')]
        if len(f) < 2 or f[1] not in ('Cased', 'Case_Ignorable'):
            continue
        b = f[0].split('..')
        target = cased if f[1] == 'Cased' else ignorable
        target.update(range(int(b[0], 16), int(b[-1], 16) + 1))
    return (su, sl, st), full, cased, ignorable


def case_rows(simple):
    su, sl, st = simple
    cps = sorted(set(su) | set(sl) | set(st))

    def deltas(cp):
        return (su.get(cp, cp) - cp, sl.get(cp, cp) - cp, st.get(cp, cp) - cp)

    rows = []
    for cp in cps:
        d = deltas(cp)
        if rows and rows[-1][1] == cp - 1:
            lo, hi, rd = rows[-1]
            if rd == d and rd != 'UL':
                rows[-1][1] = cp
                continue
            if rd == 'UL':
                even = (cp - lo) % 2 == 0
                if d == ((0, 1, 0) if even else (-1, 0, -1)):
                    rows[-1][1] = cp
                    continue
            if rd == (0, 1, 0) and lo == hi and d == (-1, 0, -1):
                rows[-1] = [lo, cp, 'UL']
                continue
        rows.append([cp, cp, d])
    seen = {}
    for lo, hi, d in rows:
        for cp in range(lo, hi + 1):
            if d == 'UL':
                seen[cp] = (0, 1, 0) if (cp - lo) % 2 == 0 else (-1, 0, -1)
            else:
                seen[cp] = d
    for cp in cps:
        if seen.get(cp) != deltas(cp):
            raise ValueError(f'case rows disagree with UnicodeData at {cp:X}')
    fields = []
    for lo, hi, d in rows:
        if d == 'UL':
            fields += [lo, hi, ALT, BIAS, BIAS]
        else:
            fields += [lo, hi, d[0] + BIAS, d[1] + BIAS, d[2] + BIAS]
    return fields, len(rows)


def special_rows(simple, full):
    special = []
    for kind in range(3):
        for cp, seq in full[kind].items():
            if seq != [simple[kind].get(cp, cp)]:
                assert 1 <= len(seq) <= 3
                special.append((cp * 4 + kind, seq))
    special.sort()
    fields = []
    for key, seq in special:
        fields += [key, len(seq)] + seq + [PAD] * (3 - len(seq))
    return fields, len(special), special[0][0] // 4, special[-1][0] // 4


def prop_rows(cased, ignorable):
    props = {}
    for cp in cased:
        props[cp] = props.get(cp, 0) | 1
    for cp in ignorable:
        props[cp] = props.get(cp, 0) | 2
    rows = []
    for cp in sorted(props):
        if rows and rows[-1][1] == cp - 1 and rows[-1][2] == props[cp]:
            rows[-1][1] = cp
        else:
            rows.append([cp, cp, props[cp]])
    return [x for r in rows for x in r], len(rows)


def table(name, fields):
    for x in fields:
        assert 0 < x <= 0x10FFFF and not (0xD800 <= x <= 0xDFFF), (name, hex(x))
    body = ''.join('\\u{%X}' % x for x in fields)
    return f'{name} : Array Char\n{name} =\n  stringToChars\n    """{body}"""\n'


def region(ucd):
    simple, full, cased, ignorable = load(ucd)
    cf, ncase = case_rows(simple)
    sf, nspecial, slo, shi = special_rows(simple, full)
    pf, nprop = prop_rows(cased, ignorable)
    parts = [
        BEGIN + '\n',
        '-- Generated by test/case_fixtures/generate.py from the Unicode Character Database 17.0.0.\n'
        '-- Do not edit between the markers; run the script again.\n',
        'caseBias : Int\ncaseBias = %d\n' % BIAS,
        'caseAltMark : Int\ncaseAltMark = %d\n' % ALT,
        'specialLo : Int\nspecialLo = %d\n' % slo,
        'specialHi : Int\nspecialHi = %d\n' % shi,
        table('caseRows', cf),
        table('specialRows', sf),
        table('propRows', pf),
        END + '\n',
    ]
    sys.stderr.write(f'caseRows {ncase} specialRows {nspecial} propRows {nprop}\n')
    return '\n'.join(parts)


def splice(text, new):
    lines = text.split('\n')
    begins = [i for i, l in enumerate(lines) if l == BEGIN]
    ends = [i for i, l in enumerate(lines) if l == END]
    if len(begins) != 1 or len(ends) != 1 or begins[0] >= ends[0]:
        raise ValueError('string.mdk must hold exactly one begin and one end marker line, in order')
    if any(l.strip() for l in lines[ends[0] + 1:]):
        raise ValueError('the end marker line must be the last line of string.mdk')
    head = '\n'.join(lines[:begins[0]])
    return head + '\n' + new


def main():
    ucd, target = sys.argv[1], Path(sys.argv[2])
    out = splice(target.read_text(), region(ucd))
    if out != target.read_text():
        target.write_text(out)


if __name__ == '__main__':
    main()
