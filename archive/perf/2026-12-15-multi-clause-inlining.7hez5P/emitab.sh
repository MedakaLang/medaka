#!/bin/sh
# emitab.sh ENTRY : instructions of the build driver (Core passes + LLVM emit, not clang) for ENTRY,
# base binary vs this tree's, each in its own tree; plus the emitted IR size.
S=/var/tmp/medaka-scratch/claude-0/s/994869098313/scratchpad
for tree in $S/base /root/medaka/.claude/worktrees/polished-frolicking-finch; do
  cd "$tree" || exit 1
  rm -f $S/emitab.bin $S/emitab.bin.ll
  GC_MARKERS=1 valgrind --tool=callgrind --callgrind-out-file=/dev/null ./medaka build "$1" -o $S/emitab.bin --keep-ir >/dev/null 2>$S/emitab.log
  printf '%s %s ir=%s\n' "$(basename "$tree")" "$(grep Collected $S/emitab.log | awk '{print $NF}')" "$(wc -c < $S/emitab.bin.ll)"
done
