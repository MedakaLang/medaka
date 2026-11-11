#!/usr/bin/env python3
"""irfn.py FILE.ll NAME... : print the body of each define whose symbol ends in hex(NAME),
or with --count, the mdk_alloc call count per matching define."""
import re
import sys

args = sys.argv[1:]
count = "--count" in args
args = [a for a in args if a != "--count"]
path, names = args[0], args[1:]
hexes = {n.encode().hex(): n for n in names}
cur, body, hit = None, [], None
for line in open(path, errors="replace"):
    if line.startswith("define "):
        m = re.search(r"@([^\s(]+)\(", line)
        sym = m.group(1) if m else ""
        hit = next((n for h, n in hexes.items() if sym.rstrip('"').endswith("5f5f" + h)), None)
        cur, body = sym, [line]
    elif cur is not None:
        body.append(line)
        if line.startswith("}"):
            if hit:
                if count:
                    print(hit, sum("@mdk_alloc" in b for b in body), "alloc sites,", len(body), "lines")
                else:
                    print("".join(body))
            cur = None
