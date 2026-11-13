#!/usr/bin/env python3
"""prof_delta.py <base-prof.txt> <head-prof.txt> [N]: top N symbols by instruction delta (head - base), in
millions of instructions (1 sample = 2,000,000 instructions)."""
import re
import sys


def dem(s):
    def unhex(h):
        try:
            return bytes.fromhex(h).decode("utf-8", "replace")
        except ValueError:
            return h
    for _ in range(3):
        n = re.sub(r"(?<![0-9a-f])((?:[0-9a-f]{2}){3,})(?![0-9a-f])", lambda m: unhex(m.group(1)), s)
        if n == s:
            break
        s = n
    return s


def load(p):
    d = {}
    for l in open(p):
        parts = l.split(None, 1)
        if len(parts) == 2:
            k = dem(parts[1].strip()); d[k] = d.get(k, 0) + int(parts[0]) * 2
    return d


b, h = load(sys.argv[1]), load(sys.argv[2])
n = int(sys.argv[3]) if len(sys.argv) > 3 else 10
print("total base %d M  head %d M  delta %d M (%.2f%%)" % (sum(b.values()), sum(h.values()), sum(h.values()) - sum(b.values()),
                                                           100 * (sum(h.values()) - sum(b.values())) / sum(b.values())))
rows = sorted(set(b) | set(h), key=lambda s: -(h.get(s, 0) - b.get(s, 0)))
print("%-48s %10s %10s %10s" % ("symbol", "base(M)", "head(M)", "delta(M)"))
for s in rows[:n]:
    print("%-48s %10d %10d %10d" % (s[:48], b.get(s, 0), h.get(s, 0), h.get(s, 0) - b.get(s, 0)))
print("-- largest decreases")
for s in rows[-5:]:
    print("%-48s %10d %10d %10d" % (s[:48], b.get(s, 0), h.get(s, 0), h.get(s, 0) - b.get(s, 0)))
