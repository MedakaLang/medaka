"""Total a libgc heap dump (GC_dump, written to GC_LOG_FILE) by object size and kind.

usage: python3 heap_summary.py <gc log>

A row of "Blocks in use" is kind,size_in_bytes,#_marks_set,#objs for one block.
Live bytes are marks * size; a block's capacity is its objects' bytes rounded up
to a 4 KiB page.  Kind 0 is pointer-free, 1 normal, 4 the runtime's fields kind.
"""
import collections
import re
import sys

live = collections.Counter()
capacity = collections.Counter()
objects = collections.Counter()
in_blocks = False
for line in open(sys.argv[1], errors="replace"):
    if line.startswith("Total heap size"):
        print(line.strip())
    if line.startswith("***Blocks in use"):
        in_blocks = True
        continue
    if not in_blocks:
        continue
    row = re.match(r"(\d+),(\d+),(\d+),(\d+)\s*$", line)
    if not row:
        if line.startswith("***"):
            break
        continue
    kind, size, marks, objs = map(int, row.groups())
    key = (kind, size)
    live[key] += marks * size
    capacity[key] += -(-max(objs * size, 1) // 4096) * 4096
    objects[key] += marks
print(f"capacity {sum(capacity.values()) / 1e6:.0f} MB, live {sum(live.values()) / 1e6:.0f} MB")
print("kind      size   objects  capacity MB   live MB  fill")
for key, cap in capacity.most_common(12):
    kind, size = key
    print(f"{kind:4d} {size:9d} {objects[key]:9d} {cap / 1e6:12.1f} {live[key] / 1e6:9.1f} {live[key] / cap:5.2f}")
