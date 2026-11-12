#!/usr/bin/env python3
"""analyze_cells.py <arm-dir>: read <arm>/head.hist, head.hist.clo, medaka_cli.ll, medaka_cli.

Prints total cells, bytes, cells by kind, and the parser cells by type NAME. Type ids renumber per build,
so ParserE and PR are resolved from the kept IR of the same build: the user headers stored by
`parse_engine__mapPR` are the PR constructors (POk, PErr, PFatal); the header stored by
`parse_engine__expectTok` that is not one of those is ParserE (its only constructor).
Closures are named by the lambda's symbol (nm of the same binary); deferThen/deferPure/ParserE-building
lambdas are listed with counts.
"""
import bisect
import collections
import re
import subprocess
import sys

TUPLE, REF = 6950939912435, 6382862214
BUILTIN = {(0, 0): "Cons", (1, 0): "Some", (2, 0): "Ok", (2, 1): "Err"}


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


arm = sys.argv[1].rstrip("/")
rows = []
for l in open(arm + "/head.hist"):
    k, n, c = map(int, l.split("\t"))
    rows.append(((k - (k & 1)) // 2, k & 1, n, c))
tot = sum(r[3] for r in rows)
totb = sum(r[2] * r[3] for r in rows)
kind = collections.Counter()
tid = collections.Counter()
hdr = collections.Counter()
for h, atomic, n, c in rows:
    if atomic:
        name = "atomic"
    elif h == -5:
        name = "raw"
    elif h == -1:
        name = "PAP"
    elif h in (-2, -4):
        name = "array"
    elif 0 <= h <= 16:
        name = "closure"
    elif h == TUPLE:
        name = "tuple"
    elif h == REF:
        name = "Ref"
    elif h >= (65536 << 32):
        name = "builtin " + BUILTIN.get(((h >> 32) - 65536, h & 0xFFFFFFFF), "?")
    else:
        name = "user ctor"
        tid[h >> 32] += c
        hdr[(h >> 32, h & 0xFFFFFFFF)] += c
    kind[name] += c
print("CELLS", tot, "BYTES", totb)
for k, c in kind.most_common():
    print("  %-22s %10d %6.2f%%" % (k, c, 100 * c / tot))

stores = collections.defaultdict(collections.Counter)
cur = None
want = ("parse_engine__expectTok", "parse_engine__mapPR")
ok = False
for line in open(arm + "/medaka_cli.ll", errors="replace"):
    if line.startswith("define "):
        m = re.search(r'@"?([^\s("]+)', line)
        cur = dem(m.group(1)) if m else None
        ok = bool(cur) and any(w in cur for w in want)
    elif ok and line.startswith("  store i64 "):
        v = line.split()[2].rstrip(",")
        try:
            iv = int(v)
        except ValueError:
            continue
        if (1 << 32) <= iv < (1 << 45):
            for w in want:
                if w in cur:
                    stores[w][(iv >> 32, iv & 0xFFFFFFFF)] += 1
pr = {t for (t, _) in stores["parse_engine__mapPR"]}
pe = {t for (t, _) in stores["parse_engine__expectTok"]} - pr
print("tids from kept IR: PR(mapPR stores)=%s  ParserE(expectTok stores minus PR)=%s" % (sorted(pr), sorted(pe)))
print("  mapPR stores:", dict(stores["parse_engine__mapPR"]))
print("  expectTok stores:", dict(stores["parse_engine__expectTok"]))
print("PARSERE_CELLS", sum(tid[t] for t in pe), "%.3f%% of cells" % (100 * sum(tid[t] for t in pe) / tot))
print("PR_CELLS", sum(tid[t] for t in pr), "%.3f%% of cells" % (100 * sum(tid[t] for t in pr) / tot))
for t in sorted(pe | pr):
    print("  tid %d ctors:" % t, {o: c for (tt, o), c in hdr.items() if tt == t})

syms = []
for l in subprocess.run(["nm", "-n", arm + "/medaka_cli"], capture_output=True, text=True).stdout.splitlines():
    p = l.split()
    if len(p) == 3 and p[1] in "tT":
        syms.append((int(p[0], 16), p[2]))
addrs = [a for a, _ in syms]
clo = collections.Counter()
for l in open(arm + "/head.hist.clo"):
    a, c = l.split()
    i = bisect.bisect_right(addrs, int(a, 16)) - 1
    clo[dem(syms[i][1]) if i >= 0 else a] += int(c)
print("CLOSURES", sum(clo.values()), "%.2f%% of cells" % (100 * sum(clo.values()) / tot))
for w in ("deferThen", "deferPure", "deferMap", "deferAp"):
    s = sum(c for n, c in clo.items() if w in n)
    print("CLOSURES_%s" % w, s)
print("-- top closure lambdas matching defer*/parse_engine/parser")
for n, c in clo.most_common(400):
    if re.search(r"defer(Then|Pure|Map|Ap)|parse_engine|frontend\.parser", n):
        print("%9d  %s" % (c, n[:150]))
