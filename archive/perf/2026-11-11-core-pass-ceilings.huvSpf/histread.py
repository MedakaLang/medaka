#!/usr/bin/env python3
"""histread.py HIST [IR.ll] : classify an allocation histogram written by the histarm runtime.
With the kept IR, name each user header by the functions that store it most often."""
import collections
import re
import sys

TUPLE, REF = 6950939912435, 6382862214
BUILTIN = {(0, 0): "Cons", (1, 0): "Some", (2, 0): "Ok", (2, 1): "Err", (4, 0): "ByteBlock",
           (5, 0): "U64", (6, 0): "I64"}


def demangle(sym):
    def unhex(h):
        try:
            return bytes.fromhex(h).decode("utf-8", "replace")
        except ValueError:
            return h
    out = sym
    for _ in range(3):
        new = re.sub(r"(?<![0-9a-f])((?:[0-9a-f]{2}){3,})(?![0-9a-f])", lambda m: unhex(m.group(1)), out)
        if new == out:
            break
        out = new
    return out


rows = []
for l in open(sys.argv[1]):
    k, n, c = map(int, l.split("\t"))
    rows.append(((k - (k & 1)) // 2, k & 1, n, c))
tot = sum(r[3] for r in rows)
totb = sum(r[2] * r[3] for r in rows)
cls = collections.Counter()
clsb = collections.Counter()
user = collections.Counter()
userb = collections.Counter()
for h, atomic, n, c in rows:
    if atomic:
        name = {1: "string", 2: "float box"}.get(h, "atomic other")
    elif h == -5:
        name = "raw first word (runtime buffer / dict)"
    elif h == -1:
        name = "PAP"
    elif h in (-2, -4):
        name = "array"
    elif 0 <= h <= 16:
        name = "closure"
    elif h == TUPLE:
        name = "tuple/%d" % (n // 8 - 1)
    elif h == REF:
        name = "Ref"
    elif h >= (65536 << 32):
        name = BUILTIN.get(((h >> 32) - 65536, h & 0xFFFFFFFF), "builtin?")
    else:
        name = "user ctor/record/dict"
        user[h] += c
        userb[h] += c * n
    cls[name] += c
    clsb[name] += c * n
print("cells %d  bytes requested %d" % (tot, totb))
for name, c in cls.most_common():
    print("%6.2f%% cells  %6.2f%% bytes  %s" % (100 * c / tot, 100 * clsb[name] / totb, name))
names = {}
if len(sys.argv) > 2:
    want = {str(h) for h, _ in user.most_common(40)}
    seen = collections.defaultdict(collections.Counter)
    cur = None
    for line in open(sys.argv[2], errors="replace"):
        if line.startswith("define "):
            m = re.search(r"@\"?([^\s(\"]+)", line)
            cur = m.group(1) if m else None
        elif line.startswith("  store i64 ") and cur:
            v = line.split()[2].rstrip(",")
            if v in want:
                seen[v][cur] += 1
    for v, fns in seen.items():
        names[int(v)] = "; ".join(demangle(f)[-60:] for f, _ in fns.most_common(3))
print("-- user headers")
for h, c in user.most_common(40):
    print("%6.2f%% cells  %6.2f%% bytes  tid %d ord %d  %s" % (
        100 * c / tot, 100 * userb[h] / totb, h >> 32, h & 0xFFFFFFFF, names.get(h, "")))
