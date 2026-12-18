#!/bin/sh
# suite_ab.sh BASE_TREE OUT_DIR: every 2026-11-10 benchmark built by BASE_TREE's
# medaka and by this tree's; median of three instruction counts (GC_MARKERS=1)
# per arm, and output identity.
S=/var/tmp/medaka-scratch/claude-0/s/994869098313/scratchpad
W=/root/medaka/.claude/worktrees/polished-frolicking-finch
BASE="$1"
O="$2"
B="$W/archive/perf/2026-11-10-ocaml-haskell-baseline.1uUYEL/mdk"
mkdir -p "$O"
med3() {
  for i in 1 2 3; do
    (cd "$O" && GC_MARKERS=1 perf stat -x, -e instructions:u "./$1" 2>&1 >/dev/null | grep instr | cut -d, -f1)
  done | sort -n | sed -n 2p
}
for src in "$B"/*.mdk.txt; do
  p=$(basename "$src" .mdk.txt)
  sh "$S/tools/bench_renames.sh" "$src" "$O/$p.mdk"
  [ -n "$ONLY" ] && case " $ONLY " in *" $p "*) ;; *) continue ;; esac
  (cd "$BASE" && ./medaka build "$O/$p.mdk" -o "$O/$p.base" > "$O/$p.base.log" 2>&1) || { echo "$p: base build failed"; continue; }
  (cd "$W" && ./medaka build "$O/$p.mdk" -o "$O/$p.new" > "$O/$p.new.log" 2>&1) || { echo "$p: new build failed"; continue; }
  (cd "$O" && "./$p.base" > "$p.base.out" 2>&1; "./$p.new" > "$p.new.out" 2>&1)
  same=$(cmp -s "$O/$p.base.out" "$O/$p.new.out" && echo same || echo DIFFERENT)
  a=$(med3 "$p.base")
  b=$(med3 "$p.new")
  printf '%-14s base=%12s new=%12s %s output %s\n' "$p" "$a" "$b" "$(python3 -c "print('%+.2f%%' % (($b/$a-1)*100))")" "$same"
done
