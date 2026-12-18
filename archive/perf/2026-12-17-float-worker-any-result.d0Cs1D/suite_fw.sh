#!/bin/sh
# suite_fw.sh: every 2026-11-10 benchmark built by base17's medaka and by this
# tree's; instructions (GC_MARKERS=1) and output identity.
S=/var/tmp/medaka-scratch/claude-0/s/994869098313/scratchpad
W=/root/medaka/.claude/worktrees/polished-frolicking-finch
B="$W/archive/perf/2026-11-10-ocaml-haskell-baseline.1uUYEL/mdk"
O="$S/suitefw"
mkdir -p "$O"
for src in "$B"/*.mdk.txt; do
  p=$(basename "$src" .mdk.txt)
  cp "$src" "$O/$p.mdk"
  (cd "$S/base17" && ./medaka build "$O/$p.mdk" -o "$O/$p.base" > "$O/$p.base.log" 2>&1) || { echo "$p: base build failed"; continue; }
  (cd "$W" && ./medaka build "$O/$p.mdk" -o "$O/$p.new" > "$O/$p.new.log" 2>&1) || { echo "$p: new build failed"; continue; }
  (cd "$O" && ./$p.base > "$p.base.out" 2>&1; ./$p.new > "$p.new.out" 2>&1)
  same=$(cmp -s "$O/$p.base.out" "$O/$p.new.out" && echo same || echo DIFFERENT)
  a=$(cd "$O" && GC_MARKERS=1 perf stat -x, -e instructions:u ./$p.base 2>&1 >/dev/null | grep instr | cut -d, -f1)
  b=$(cd "$O" && GC_MARKERS=1 perf stat -x, -e instructions:u ./$p.new 2>&1 >/dev/null | grep instr | cut -d, -f1)
  printf '%-14s base=%12s new=%12s %s output %s\n' "$p" "$a" "$b" "$(python3 -c "print('%+.2f%%' % (($b/$a-1)*100))")" "$same"
done
