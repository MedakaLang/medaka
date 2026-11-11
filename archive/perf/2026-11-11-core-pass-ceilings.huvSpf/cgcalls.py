#!/usr/bin/env python3
"""cgcalls.py FILE : call counts and self cost per function family in a callgrind profile."""
import collections
import re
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


names = {}
calls = collections.Counter()
selfc = collections.Counter()
cur = None
total = 0
pend = None
fnre = re.compile(r"^(c?fn)=\((\d+)\)(?: (.*))?$")
for line in open(sys.argv[1], errors="replace"):
    line = line.rstrip("\n")
    m = fnre.match(line)
    if m:
        kind, i, nm = m.groups()
        if nm:
            names[i] = nm
        if kind == "fn":
            cur = i
        else:
            pend = i
        continue
    if line.startswith("calls="):
        calls[pend] += int(line.split("=")[1].split()[0])
        skip = True
        continue
    if line.startswith("totals:"):
        total = int(line.split()[1])
    if line and (line[0].isdigit() or line[0] in "+-*") and cur:
        parts = line.split()
        if len(parts) >= 2:
            if locals().get("skip"):
                skip = False
                continue
            try:
                selfc[cur] += int(parts[1])
            except ValueError:
                pass


def fam(n):
    d = demangle(n)
    for p in ("mdk.slot.", "mdk.gen.eta", "mdk.gen.ctoreta", "mdk.gen.lambda", "mdk.gen.namedpap",
              "mdk.vectorcall", "mdk.slotcall"):
        if d.startswith(p):
            return p
    if d in ("__mdk_apply", "mdk_alloc", "mdk_alloc_atomic", "mdk_alloc_refill"):
        return d
    if d.startswith("mdk_num_") or d.startswith("mdk_cmp") or d.startswith("mdk_eq"):
        return "runtime generic num/cmp/eq"
    if d.startswith("mdk.user.$specialize$"):
        return "specialised clones"
    if d.startswith("mdk.user."):
        return "mdk.user"
    if d.startswith("mdk.impl") or d.startswith("mdk_impl"):
        return "impl methods"
    return "other"


fc = collections.Counter()
fs = collections.Counter()
for i, n in names.items():
    f = fam(n)
    fc[f] += calls[i]
    fs[f] += selfc[i]
print("total Ir", total, " self-sum", sum(selfc.values()))
for f, c in fc.most_common():
    print("%12d calls  %6.2f%% self  %s" % (c, 100 * fs[f] / max(total, 1), f))
print("-- top slot / apply targets by calls")
tops = sorted(((calls[i], demangle(n)) for i, n in names.items()
               if fam(n) in ("mdk.slot.", "runtime generic num/cmp/eq")), reverse=True)[:25]
for c, n in tops:
    print("%12d  %s" % (c, n[:110]))
