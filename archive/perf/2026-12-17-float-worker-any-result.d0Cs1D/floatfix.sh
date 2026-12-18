#!/bin/sh
# floatfix.sh: the float bench fixtures built by base17's medaka and by this
# tree's; instructions and output identity.
S=/var/tmp/medaka-scratch/claude-0/s/994869098313/scratchpad
W=/root/medaka/.claude/worktrees/polished-frolicking-finch
O="$S/floatfix"
mkdir -p "$O"
for f in comp_ho_float floatlet_stress floatsum_guard floatsum; do
  (cd "$S/base17" && ./medaka build "$W/test/bench_fixtures/$f.mdk" -o "$O/$f.base" > /dev/null 2>&1) || { echo "$f base build failed"; continue; }
  (cd "$W" && ./medaka build "$W/test/bench_fixtures/$f.mdk" -o "$O/$f.new" > /dev/null 2>&1) || { echo "$f new build failed"; continue; }
  "$O/$f.base" > "$O/$f.base.out" 2>&1; "$O/$f.new" > "$O/$f.new.out" 2>&1
  same=$(cmp -s "$O/$f.base.out" "$O/$f.new.out" && echo same || echo DIFFERENT)
  a=$(GC_MARKERS=1 perf stat -x, -e instructions:u "$O/$f.base" 2>&1 >/dev/null | grep instr | cut -d, -f1)
  b=$(GC_MARKERS=1 perf stat -x, -e instructions:u "$O/$f.new" 2>&1 >/dev/null | grep instr | cut -d, -f1)
  printf '%-16s base=%12s new=%12s %s output %s\n' "$f" "$a" "$b" "$(python3 -c "print('%+.2f%%' % (($b/$a-1)*100))")" "$same"
done
