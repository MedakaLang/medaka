#!/bin/sh
# suiteab.sh : build each baseline benchmark with the base and the new compiler; instructions of each.
S=/var/tmp/medaka-scratch/claude-0/s/994869098313/scratchpad
W=/root/medaka/.claude/worktrees/polished-frolicking-finch
D=$S/suiteab
mkdir -p $D
for f in $W/archive/perf/2026-11-10-ocaml-haskell-baseline.1uUYEL/mdk/*.mdk.txt; do
  n=$(basename "$f" .mdk.txt)
  [ "$n" = wordfreq_hash ] && continue
  [ "$n" = startup ] && continue
  cp "$f" "$D/$n.mdk"
  cd $D || exit 1
  nice $S/base/medaka build "$n.mdk" -o "$n.base" >/dev/null 2>&1 || echo "build base failed $n"
  nice $W/medaka build "$n.mdk" -o "$n.new" >/dev/null 2>&1 || echo "build new failed $n"
  a=$(sh $S/tools/irun.sh "./$n.base" | cut -f2,3)
  b=$(sh $S/tools/irun.sh "./$n.new" | cut -f2,3)
  printf '%s\t%s\t%s\n' "$n" "$a" "$b"
done
