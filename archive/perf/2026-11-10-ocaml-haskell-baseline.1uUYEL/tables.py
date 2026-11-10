#!/usr/bin/env python3
"""Print the report tables from results.json (Markdown)."""
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
res = json.loads((HERE / (sys.argv[1] if len(sys.argv) > 1 else "results.json")).read_text())
L = ["medaka", "ocaml", "haskell"]


def g(n, l, k):
    return res[n].get(l, {}).get(k)


def fmt_m(x):
    return "—" if x is None else "%.1f" % (x / 1e6)


def ratio(a, b):
    return "—" if not a or not b else "%.2f×" % (a / b)


names = [n for n in sorted(res) if n != "startup"]
floor = {l: g("startup", l, "ir") or 0 for l in L}

print("### Instructions executed (millions, start-up floor subtracted)\n")
print("| Program | Medaka | OCaml | Haskell | Medaka / OCaml | Medaka / Haskell |")
print("|---|---:|---:|---:|---:|---:|")
for n in names:
    v = {l: (g(n, l, "ir") - floor[l]) if g(n, l, "ir") else None for l in L}
    print("| %s | %s | %s | %s | %s | %s |" % (
        n, fmt_m(v["medaka"]), fmt_m(v["ocaml"]), fmt_m(v["haskell"]),
        ratio(v["medaka"], v["ocaml"]), ratio(v["medaka"], v["haskell"])))
print("\nStart-up floor (instructions): " + ", ".join("%s %s" % (l, format(floor[l], ",")) for l in L))

print("\n### CPU seconds (user + sys, minimum of the repeats) and peak RSS (MiB)\n")
print("| Program | Medaka s | OCaml s | Haskell s | Medaka / OCaml | Medaka / Haskell | RSS Medaka | RSS OCaml | RSS Haskell |")
print("|---|---:|---:|---:|---:|---:|---:|---:|---:|")
for n in names:
    c = {l: g(n, l, "cpu_s") for l in L}
    r = {l: g(n, l, "rss_kib") for l in L}
    print("| %s | %s | %s | %s | %s | %s | %s | %s | %s |" % (
        n, *["—" if c[l] is None else "%.3f" % c[l] for l in L],
        ratio(c["medaka"], c["ocaml"]), ratio(c["medaka"], c["haskell"]),
        *["—" if r[l] is None else "%.0f" % (r[l] / 1024) for l in L]))

print("\n### Allocation: bytes requested (MB) and share of instructions in allocator/collector symbols\n")
print("| Program | Medaka MB | OCaml MB | Haskell MB | Medaka mm % | OCaml mm % | Haskell mm % |")
print("|---|---:|---:|---:|---:|---:|---:|")
for n in names:
    a = {l: g(n, l, "alloc_bytes") for l in L}
    m = {l: (100.0 * g(n, l, "mm_ir") / g(n, l, "ir")) if g(n, l, "ir") else None for l in L}
    print("| %s | %s | %s | %s | %s | %s | %s |" % (
        n, *[fmt_m(a[l]) for l in L], *["—" if m[l] is None else "%.0f" % m[l] for l in L]))
