#!/bin/sh
# chk3.sh FILE [pinned] : instructions of `medaka check FILE` for base, armr7 and this tree,
# one GC marker; with "pinned" the heap is fixed at 4 GiB (mutator only), else default heap (GC included).
S=/var/tmp/medaka-scratch/claude-0/s/994869098313/scratchpad
for tree in $S/base $S/armr7 /root/medaka/.claude/worktrees/polished-frolicking-finch; do
  cd "$tree" || exit 1
  if [ "$2" = pinned ]; then
    GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=4294967296 valgrind --tool=callgrind --callgrind-out-file=/dev/null ./medaka check "$1" >/dev/null 2>$S/chk3.$$.log
  else
    GC_MARKERS=1 valgrind --tool=callgrind --callgrind-out-file=/dev/null ./medaka check "$1" >/dev/null 2>$S/chk3.$$.log
  fi
  printf '%s %s\n' "$(basename "$tree")" "$(grep Collected $S/chk3.$$.log | awk '{print $NF}')"
done
rm -f $S/chk3.$$.log
