#!/bin/sh
# selfcheck_def.sh N TREE...: like selfcheck8.sh, at the default heap (no
# GC_INITIAL_HEAP_SIZE), one GC marker, ASLR off.
S=/var/tmp/medaka-scratch/claude-0/s/994869098313/scratchpad
n=$1; shift
i=0
while [ $i -lt "$n" ]; do
  for tree in "$@"; do
    cd "$tree" || exit 1
    GC_MARKERS=1 setarch -R perf stat -x, -e instructions:u -o "$S/scd.$$.txt" ./medaka check compiler/driver/medaka_cli.mdk > /dev/null 2>&1
    printf '%-28s instr=%s\n' "$(basename "$tree")" "$(grep instructions "$S/scd.$$.txt" | cut -d, -f1)"
  done
  i=$((i + 1))
done
rm -f "$S/scd.$$.txt"
