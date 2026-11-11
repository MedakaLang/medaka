#!/usr/bin/env python3
"""perfn_alloc.py BASE.ll HEAD.ll : per-function @mdk_alloc call-site counts, base against head.

Defines are keyed by their symbol with trailing digit runs stripped (generated lambda and dictionary
names carry counters that shift between arms); sites of defines that share a key are summed.
Prints the totals, the number of keys whose count rose / fell, and the keys that rose.
"""
import collections
import re
import sys


def counts(path):
    c = collections.Counter()
    nd = 0
    cur = None
    for line in open(path, errors="replace"):
        if line.startswith("define "):
            m = re.search(r"@(\"[^\"]+\"|[^\s(]+)\(", line)
            sym = m.group(1).strip('"') if m else "?"
            cur = re.sub(r"[0-9]+$", "", sym)
            c[cur] += 0
            nd += 1
        elif cur is not None:
            if "call ptr @mdk_alloc(" in line or "call ptr @mdk_alloc_atomic(" in line:
                c[cur] += 1
            if line.startswith("}"):
                cur = None
    return c, nd


b, nb = counts(sys.argv[1])
h, nh = counts(sys.argv[2])
print("defines base %d head %d; distinct keys base %d head %d" % (nb, nh, len(b), len(h)))
print("alloc sites base %d head %d (%+d)" % (sum(b.values()), sum(h.values()), sum(h.values()) - sum(b.values())))
rose = [(k, b.get(k, 0), v) for k, v in h.items() if v > b.get(k, 0)]
fell = [k for k, v in h.items() if v < b.get(k, 0)]
print("keys present only in head: %d; keys only in base: %d" % (len(set(h) - set(b)), len(set(b) - set(h))))
print("keys with head > base: %d; keys with head < base: %d" % (len(rose), len(fell)))
for k, x, y in sorted(rose, key=lambda t: t[0])[:40]:
    print("  rose", k, x, "->", y)
