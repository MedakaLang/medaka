#!/bin/sh
# selfcheck8.sh N TREE... : `medaka check compiler/driver/medaka_cli.mdk` in each tree, N rounds interleaved
# after one discarded warm-up each; perf stat instructions:u and user+sys CPU; GC_MARKERS=1, 2 GiB initial heap.
S=/var/tmp/medaka-scratch/claude-0/s/994869098313/scratchpad
n=$1; shift
for tree in "$@"; do (cd "$tree" && GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=${HEAP:-2147483648} ./medaka check compiler/driver/medaka_cli.mdk >/dev/null 2>&1); done
i=0
while [ $i -lt "$n" ]; do
  for tree in "$@"; do
    cd "$tree" || exit 1
    GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=${HEAP:-2147483648} perf stat -x, -e instructions:u -e task-clock ./medaka check compiler/driver/medaka_cli.mdk >/dev/null 2>$S/sc8.$$.txt
    ins=$(grep instructions $S/sc8.$$.txt | cut -d, -f1)
    clk=$(grep task-clock $S/sc8.$$.txt | cut -d, -f1)
    printf '%-28s instr=%s cpu_ms=%s\n' "$(basename "$tree")" "$ins" "$clk"
  done
  i=$((i + 1))
done
rm -f $S/sc8.$$.txt
