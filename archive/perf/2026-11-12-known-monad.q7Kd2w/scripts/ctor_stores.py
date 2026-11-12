#!/usr/bin/env python3
"""ctor_stores.py <medaka_cli.ll> <tid> [ord]: the functions of the kept IR that store the header word of
constructor (tid, ord) -- the static sites that allocate that constructor -- with store counts, demangled.
Static sites only: the allocation histogram has no per-site dynamic count for non-closure cells."""
import collections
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


tid = int(sys.argv[2])
ordn = int(sys.argv[3]) if len(sys.argv) > 3 else 0
want = str((tid << 32) | ordn)
cur = None
c = collections.Counter()
for line in open(sys.argv[1], errors="replace"):
    if line.startswith("define "):
        m = re.search(r'@"?([^\s("]+)', line)
        cur = dem(m.group(1)) if m else None
    elif line.startswith("  store i64 ") and cur and line.split()[2].rstrip(",") == want:
        c[cur] += 1
print("sites storing (tid %d, ord %d): %d stores in %d functions" % (tid, ordn, sum(c.values()), len(c)))
for f, n in c.most_common(40):
    print("%4d  %s" % (n, f[:140]))
