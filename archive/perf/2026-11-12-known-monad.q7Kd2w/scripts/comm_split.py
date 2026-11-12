#!/usr/bin/env python3
"""comm_split.py <perf-comm-file> <label>: split `perf report --sort comm -F sample,comm` into
emit (medaka*, GC-marker-*: the compiler's own processes, whose collector threads are named GC-marker-N),
clang (clang*, ld*, lld*, llvm*, opt, llc, cc1*), and other. 1 sample = 1,000,000 instructions."""
import collections
import re
import sys

b = collections.Counter()
raw = collections.Counter()
for l in open(sys.argv[1]):
    p = l.split()
    if len(p) < 2:
        continue
    n, comm = int(p[0]), " ".join(p[1:])
    raw[comm] += n
    if re.match(r"(medaka|GC-marker|mdk)", comm):
        b["emit"] += n
    elif re.match(r"(clang|ld|lld|llvm|opt|llc|cc1|\.?ld|wasm-ld|ThinLTO|LTO)", comm):
        b["clang"] += n
    else:
        b["other"] += n
tot = sum(b.values())
print("%s instr(M): emit=%d clang=%d other=%d total=%d" % (sys.argv[2], b["emit"], b["clang"], b["other"], tot))
print("%s comms: %s" % (sys.argv[2], ", ".join("%s=%d" % kv for kv in raw.most_common(12))))
