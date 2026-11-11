#!/usr/bin/env python3
"""cloread.py HIST.clo BINARY [TOTAL_CELLS] : closures allocated per lambda, by code pointer."""
import bisect
import collections
import re
import subprocess
import sys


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


syms = []
for l in subprocess.run(["nm", "-n", sys.argv[2]], capture_output=True, text=True).stdout.splitlines():
    p = l.split()
    if len(p) == 3 and p[1] in "tT":
        syms.append((int(p[0], 16), p[2]))
addrs = [a for a, _ in syms]
cnt = collections.Counter()
for l in open(sys.argv[1]):
    a, c = l.split()
    i = bisect.bisect_right(addrs, int(a, 16)) - 1
    cnt[demangle(syms[i][1]) if i >= 0 else a] += int(c)
tot = sum(cnt.values())
cells = int(sys.argv[3]) if len(sys.argv) > 3 else tot
print("closures", tot, "= %.2f%% of cells" % (100 * tot / cells))
fam = collections.Counter()
for n, c in cnt.items():
    m = re.match(r"(mdk\.gen\.[a-z]+|mdk\.user|mdk\.slot|mdk\.impl|[a-z_.]+)", n)
    fam[m.group(1) if m else n] += c
for f, c in fam.most_common(8):
    print("  %5.1f%%  %s" % (100 * c / tot, f))
mod = collections.Counter()
for n, c in cnt.items():
    m = re.match(r"mdk\.gen\.[a-z]+\.(?:module\.|impl\.)?([^ ]*?)\.\.\d+$", n)
    mod[m.group(1) if m else n] += c
print("-- by owning module / impl")
acc = 0
for n, c in mod.most_common(30):
    acc += c
    print("%5.2f%% (cum %5.1f%%)  %9d  %s" % (100 * c / tot, 100 * acc / tot, c, n[:110]))
print("-- top lambdas")
for n, c in cnt.most_common(25):
    print("%5.2f%%  %9d  %s" % (100 * c / tot, c, n[:120]))
