"""k1dyn.py CALLGRIND SITES.tsv [N] : allocation calls per caller in a callgrind profile, and
the share made by functions that hold a K1 (tuple-scrutinee decision) site. SITES.tsv is the
core-known-constructor census table (class, module, mangled function, note)."""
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
        new = re.sub(r"\bm((?:[0-9a-f]{2})+)__", lambda m: unhex(m.group(1)) + ".", new)
        if new == out:
            break
        out = new
    return out

S, SITES = sys.argv[1], sys.argv[2]
out = subprocess.run(
    ["callgrind_annotate", "--tree=caller", "--inclusive=yes", "--threshold=100", S],
    capture_output=True, text=True).stdout
calls = collections.Counter()
pending = []
for line in out.splitlines():
    m = re.match(r"\s*([\d,]+)\s+\(\s*[\d.]+%\)\s+([<*>])\s+(\S.*)$", line)
    if not m:
        pending = []
        continue
    kind, rest = m.group(2), m.group(3)
    fn = rest.split(":", 1)[-1].split(" [")[0]
    if kind == "<":
        pending.append(fn)
    elif kind == "*":
        name = re.sub(r"'\d+$", "", fn)
        if name in ("mdk_alloc", "mdk_alloc_atomic"):
            for c in pending:
                k = re.search(r" \(([\d,]+)x\)$", c)
                c2 = demangle(re.sub(r" \(([\d,]+)x\)$", "", c))
                c2 = re.sub(r"'\d+$", "", c2)
                calls[c2] += int(k.group(1).replace(",", "")) if k else 0
        pending = []
    else:
        pending = []
tot = sum(calls.values())
print("total alloc calls", tot, "callers", len(calls))
k1 = set()
for l in open(SITES):
    p = l.rstrip("\n").split("\t")
    if p[0] == "K1":
        k1.add(demangle(p[2])[1:].replace("__", "."))
hit = sorted(((c, n) for n, c in calls.items() if any(n.endswith(s) for s in k1)), reverse=True)
s = sum(c for c, _ in hit)
print("K1-function alloc calls (upper bound)", s, "%.2f%%" % (100 * s / tot))
for c, n in hit[:25]:
    print("  ", c, n[:120])
print("--top callers")
for n, c in calls.most_common(int(sys.argv[3]) if len(sys.argv) > 3 else 45):
    print(c, "%.1f%%" % (100 * c / tot), n[:130])
