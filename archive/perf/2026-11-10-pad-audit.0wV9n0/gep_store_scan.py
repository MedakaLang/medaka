#!/usr/bin/env python3
"""Scan emitted (unoptimised) LLVM IR for a derived pointer stored as a value.

Usage: python3 -I gep_store_scan.py <file.ll>

Per define, the registers derived from a pointer by offset are seeded from
`getelementptr` results and closed under `ptrtoint`, `inttoptr`, `bitcast`,
`add`/`sub`/`or` with a derived operand, `phi`/`select` over a derived operand,
and a `load` from an alloca that some derived value was stored into.  Every
`store <ty> <derived>, ptr <dst>` is printed with the instruction defining
<dst>, so each one can be classified as a stack slot (alloca) or not.  Prints a
summary line counting stores whose destination is not an alloca."""
import re
import sys

DEF = re.compile(r"^\s*(%[\w.$-]+)\s*=\s*(.*)$")
STORE = re.compile(r"^\s*store\s+(?:volatile\s+)?\S+\s+(%[\w.$-]+),\s*ptr\s+(%[\w.$-]+|@[\w.$-]+)")
REG = re.compile(r"%[\w.$-]+")


def scan(path):
    defines = []
    cur = None
    for line in open(path, encoding="utf-8", errors="replace"):
        if line.startswith("define "):
            cur = {"name": line.split("@", 1)[1].split("(", 1)[0], "lines": []}
            defines.append(cur)
        elif line.startswith("}"):
            cur = None
        elif cur is not None:
            cur["lines"].append(line.rstrip("\n"))
    total = bad = 0
    for d in defines:
        defs = {}
        for ln in d["lines"]:
            m = DEF.match(ln)
            if m:
                defs[m.group(1)] = m.group(2)
        derived = {r for r, rhs in defs.items() if rhs.startswith("getelementptr")}
        alloca_tainted = set()
        changed = True
        while changed:
            changed = False
            for ln in d["lines"]:
                sm = STORE.match(ln)
                if sm and sm.group(1) in derived and sm.group(2) not in alloca_tainted:
                    if defs.get(sm.group(2), "").startswith("alloca"):
                        alloca_tainted.add(sm.group(2))
                        changed = True
            for r, rhs in defs.items():
                if r in derived:
                    continue
                op = rhs.split(" ", 1)[0]
                ops = set(REG.findall(rhs))
                hit = False
                if op in ("ptrtoint", "inttoptr", "bitcast", "add", "sub", "or",
                          "phi", "select", "getelementptr"):
                    hit = bool(ops & derived)
                elif op == "load":
                    hit = bool(ops & alloca_tainted)
                if hit:
                    derived.add(r)
                    changed = True
        for ln in d["lines"]:
            sm = STORE.match(ln)
            if sm and sm.group(1) in derived:
                total += 1
                dst = sm.group(2)
                ddef = defs.get(dst, "(global or argument)")
                kind = "alloca" if ddef.startswith("alloca") else "NOT-ALLOCA"
                if kind != "alloca":
                    bad += 1
                print(f"{d['name']}: {ln.strip()}  ; dst {dst} = {ddef.strip()}  [{kind}]")
    print(f"SUMMARY defines={len(defines)} derived-value-stores={total} non-alloca-destinations={bad}")


if __name__ == "__main__":
    scan(sys.argv[1])
