#!/usr/bin/env python3
"""constsites.py IR.ll : count mdk_alloc sites whose every stored word is a constant
(an integer, a ptrtoint of a global, or an earlier all-constant cell in the same block)."""
import collections
import re
import sys

TUPLE, REF = 6950939912435, 6382862214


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


alloc_re = re.compile(r"^\s+(%\S+) = (?:notail |tail |musttail )?call ptr @mdk_alloc\(i64 (\d+)\)")
store_re = re.compile(r"^\s+store i64 (.+), ptr (%\S+)$")
gep_re = re.compile(r"^\s+(%\S+) = getelementptr i8, ptr (%\S+), i64 (\d+)$")
p2i_re = re.compile(r"^\s+(%\S+) = ptrtoint ptr (%\S+) to i64$")
total = 0
const = 0
by_hdr = collections.Counter()
by_fn = collections.Counter()
by_mod = collections.Counter()
cur = None
lines = open(sys.argv[1], errors="replace").read().split("\n")
i = 0
constwords = set()
while i < len(lines):
    line = lines[i]
    if line.startswith("define "):
        m = re.search(r"@\"?([^\s(\"]+)", line)
        cur = demangle(m.group(1)) if m else "?"
        constwords = set()
    m = alloc_re.match(line)
    if not m:
        i += 1
        continue
    total += 1
    p, n = m.group(1), int(m.group(2)) // 8
    j = i + 1
    words = []
    geps = {}
    ok = True
    while len(words) < n and j < len(lines):
        g = gep_re.match(lines[j])
        s = store_re.match(lines[j])
        if g and g.group(2) == p:
            geps[g.group(1)] = int(g.group(3))
        elif s and (s.group(2) == p or s.group(2) in geps):
            words.append(s.group(1))
        else:
            ok = False
            break
        j += 1
    if ok and len(words) == n and n > 1:
        hdr = words[0]
        fields = words[1:]
        if hdr.lstrip("-").isdigit() and all((not w.startswith("%")) or w in constwords for w in fields):
            h = int(hdr)
            if h != REF and not (0 <= h <= 16) and h != -1:
                const += 1
                by_hdr["tuple" if h == TUPLE else h] += 1
                by_fn[cur] += 1
                k = p2i_re.match(lines[j]) if j < len(lines) else None
                if k and k.group(2) == p:
                    constwords.add(k.group(1))
    i += 1
print("mdk_alloc sites", total, " all-constant ctor/record sites", const)
print("-- by header")
for h, c in by_hdr.most_common(15):
    print(c, h)
print("-- by function")
for f, c in by_fn.most_common(40):
    print(c, f[-90:])
