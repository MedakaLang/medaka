"""Generate the Unicode 17.0 grapheme tables from the official UCD files.

Pass a directory containing GraphemeBreakProperty.txt, emoji-data.txt,
DerivedCoreProperties.txt and EastAsianWidth.txt. Each file is checked against
its published copy. The output is written to stdout; the committed module is
that output after `medaka fmt --write`. The input files are available under
https://www.unicode.org/Public/17.0.0/ucd/auxiliary/, emoji/, and ucd/.
"""
from hashlib import sha256
from bisect import bisect_left
from pathlib import Path
import sys

source = Path(sys.argv[1])
hashes = {
    'GraphemeBreakProperty.txt': 'd6b51d1d2ae5c33b451b7ed994b48f1f4dc62b2272a5831e7fd418514a6bae89',
    'emoji-data.txt': '2cb2bb9455cda83e8481541ecf5b6dfda66a3bb89efa3fa7c5297eccf607b72b',
    'DerivedCoreProperties.txt': '24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08',
    'EastAsianWidth.txt': 'ea7ce50f3444a050333448dffef1cadd9325af55cbb764b4a2280faf52170a33',
}
for filename, expected in hashes.items():
    actual = sha256((source / filename).read_bytes()).hexdigest()
    if actual != expected:
        raise ValueError(f'{filename}: expected {expected}, got {actual}')

codes = {'CR': 1, 'LF': 2, 'Control': 3, 'Extend': 4, 'Regional_Indicator': 5,
         'Prepend': 6, 'SpacingMark': 7, 'L': 8, 'V': 9, 'T': 10, 'ZWJ': 13}
incb = {'Consonant': 1, 'Extend': 2, 'Linker': 3}

def parse(path, kind):
    rows = []
    for line in Path(path).read_text().splitlines():
        parts = [x.strip() for x in line.split('#')[0].split(';')]
        if len(parts) < 2:
            continue
        if kind == 'gcb':
            name = parts[1]
            if name in ('LV', 'LVT'):
                continue
            value = codes[name]
        elif kind == 'incb':
            if len(parts) < 3 or parts[1] != 'InCB':
                continue
            value = incb[parts[2]]
        else:
            if parts[1] != 'Extended_Pictographic':
                continue
            value = 1
        bounds = parts[0].split('..')
        rows.append((int(bounds[0], 16), int(bounds[-1], 16), value))
    rows.sort()
    merged = []
    for lo, hi, value in rows:
        if merged and lo <= merged[-1][1]:
            raise ValueError((kind, merged[-1], (lo, hi, value)))
        if merged and lo == merged[-1][1] + 1 and value == merged[-1][2]:
            old = merged.pop()
            merged.append((old[0], hi, value))
        else:
            merged.append((lo, hi, value))
    return merged

points = [0] * 0x110000

# East_Asian_Width Wide or Fullwidth sets bit 7. Code points the file does not
# list are N, except the unassigned ones of these ranges, which are W; a listed
# row overrides that default.
WIDE = 1 << 7
for lo, hi in [(0x3400, 0x4DBF), (0x4E00, 0x9FFF), (0xF900, 0xFAFF),
               (0x20000, 0x2FFFD), (0x30000, 0x3FFFD)]:
    for cp in range(lo, hi + 1):
        points[cp] |= WIDE
for line in (source / 'EastAsianWidth.txt').read_text().splitlines():
    parts = [x.strip() for x in line.split('#')[0].split(';')]
    if len(parts) < 2:
        continue
    bounds = parts[0].split('..')
    for cp in range(int(bounds[0], 16), int(bounds[-1], 16) + 1):
        if parts[1] in ('W', 'F'):
            points[cp] |= WIDE
        else:
            points[cp] &= ~WIDE
for name, kind, shift in [
    ('GraphemeBreakProperty.txt', 'gcb', 0),
    ('emoji-data.txt', 'ep', 4),
    ('DerivedCoreProperties.txt', 'incb', 5),
]:
    for lo, hi, value in parse(source / name, kind):
        for cp in range(lo, hi + 1):
            points[cp] |= value << shift

rows = []
first = 0
value = points[0]
for cp in range(1, len(points) + 1):
    next_value = points[cp] if cp < len(points) else -1
    if next_value != value:
        if value:
            rows.append((first, cp - 1, value))
        first = cp
        value = next_value
tables = [('combinedRanges', rows)]
chunks = []
for name, rows in tables:
    packed = ''.join(f'{lo:06X}{hi:06X}{value:02X}' for lo, hi, value in rows)
    lines = [packed[i:i + 280] for i in range(0, len(packed), 280)]
    body = '\n'.join('  "' + line + '"' + (',' if i < len(lines) - 1 else '')
                     for i, line in enumerate(lines))
    chunks.append(name + ' : Array Int\n' + name + ' = decodeRanges (concat [\n' + body + '\n])\n')

ends = [hi for _, hi, _ in rows]
page_starts = [bisect_left(ends, page * 1024) for page in range(1089)]
assert max(page_starts) < 4096
packed_index = ''.join(f'{index:03X}' for index in page_starts)
index_lines = [packed_index[i:i + 240] for i in range(0, len(packed_index), 240)]
index_body = '\n'.join('  "' + line + '"' + (',' if i < len(index_lines) - 1 else '')
                       for i, line in enumerate(index_lines))
chunks.append('pageStarts : Array Int\npageStarts = decodePageStarts (concat [\n' + index_body + '\n])\n')

header = '''{- | Unicode 17.0.0 grapheme break property tables.

   This module stores the Unicode Character Database data used by
   grapheme segmentation. The terms for the data are in
   stdlib/UNICODE-LICENSE.txt. -}

-- Unicode Character Database, Copyright © 2025 Unicode, Inc.
-- Generated by test/grapheme_fixtures/generate.py from Unicode 17.0.0.

import string.{concat, toChars}

-- Each row contains six hexadecimal digits for each bound and two for its
-- property. The packed form keeps source and emitted code compact.

'''
functions = '''hexDigit : Char -> Int
hexDigit c =
  let n = charCode c
  if n <= 57 then n - 48 else n - 55

hexBound : Array Char -> Int -> Int
hexBound chars i =
  hexDigit chars[i] * 1048576 + hexDigit chars[i + 1] * 65536
    + hexDigit chars[i + 2] * 4096 + hexDigit chars[i + 3] * 256
    + hexDigit chars[i + 4] * 16 + hexDigit chars[i + 5]

-- Unpack once so each later binary search compares integers.
decodeRanges : String -> Array Int
decodeRanges packed =
  let chars = toChars packed
  let count = arrayLength chars / 14
  let ranges = arrayMake (count * 3) 0
  decodeRows chars ranges count
  ranges

decodeRows : Array Char -> Array Int -> Int -> Unit
decodeRows chars ranges count = go 0
  where
    go i =
      if i >= count then
        ()
      else
        let source = i * 14
        let target = i * 3
        arraySetUnsafe target (hexBound chars source) ranges
        arraySetUnsafe (target + 1) (hexBound chars (source + 6)) ranges
        let value = hexDigit chars[source + 12] * 16 + hexDigit chars[source + 13]
        arraySetUnsafe (target + 2) value ranges
        go (i + 1)

-- Each index is the first range whose end reaches the page start.
decodePageStarts : String -> Array Int
decodePageStarts packed =
  let chars = toChars packed
  let count = arrayLength chars / 3
  let pages = arrayMake count 0
  decodePageRows chars pages count
  pages

decodePageRows : Array Char -> Array Int -> Int -> Unit
decodePageRows chars pages count = go 0
  where
    go i =
      if i >= count then
        ()
      else
        let offset = i * 3
        let value = hexDigit chars[offset] * 256
          + hexDigit chars[offset + 1] * 16 + hexDigit chars[offset + 2]
        arraySetUnsafe i value pages
        go (i + 1)

findRange : Array Int -> Int -> Int
findRange ranges code =
  if code < 0 || code > 1114111 then
    0
  else
    findRangeInPage ranges code (code / 1024)

findRangeInPage : Array Int -> Int -> Int -> Int
findRangeInPage ranges code page = go pageStarts[page] (min (arrayLength ranges / 3) (pageStarts[page + 1] + 1))
  where
    go lo hi =
      if lo >= hi then
        0
      else
        let mid = (lo + hi) / 2
        let offset = mid * 3
        let first = ranges[offset]
        let last = ranges[offset + 1]
        if code < first then
          go lo mid
        else if code > last then
          go (mid + 1) hi
        else
          ranges[offset + 2]

{- | The encoded Unicode grapheme properties of a codepoint.

   Bits 0 through 3 hold Grapheme_Cluster_Break. Bit 4 is set for
   Extended_Pictographic. Bits 5 and 6 hold Indic_Conjunct_Break. Bit 7 is
   set when East_Asian_Width is Wide or Fullwidth. -}
export
properties : Int -> Int
properties code =
  let value = findRange combinedRanges code
  if code >= 44032 && code <= 55203 then
    let property = if (code - 44032) % 28 == 0 then 11 else 12
    value - value % 16 + property
  else
    value

{- | The Unicode Grapheme_Cluster_Break property as an integer.

   Other is 0, CR 1, LF 2, Control 3, Extend 4, Regional_Indicator 5,
   Prepend 6, SpacingMark 7, L 8, V 9, T 10, LV 11, LVT 12, and ZWJ 13. -}
export
graphemeProperty : Int -> Int
graphemeProperty code = properties code % 16

-- | Whether the codepoint has the Unicode Extended_Pictographic property.
export
extendedPictographic : Int -> Bool
extendedPictographic code = (properties code / 16) % 2 == 1

{- | The Unicode Indic_Conjunct_Break property as an integer.

   None is 0, Consonant is 1, Extend is 2, and Linker is 3. -}
export
conjunctProperty : Int -> Int
conjunctProperty code = properties code / 32 % 4

-- | Whether the codepoint's East_Asian_Width is Wide or Fullwidth.
export
eastAsianWide : Int -> Bool
eastAsianWide code = properties code / 128 == 1
'''
sys.stdout.write(header + '\n'.join(chunks) + '\n' + functions)
