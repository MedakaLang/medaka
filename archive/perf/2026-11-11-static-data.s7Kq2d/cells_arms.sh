#!/bin/sh
# cells_arms.sh <survey-dir> <work-dir> <arm>=<tree> ...
# For each arm: build the histogram-instrumented compiler (survey histarm.py; the tree's own ./medaka, its own
# runtime copied and patched), then run `check` on the lexer and on medaka_cli.mdk under `perf stat -e instructions:u`
# with MDK_ALLOC_HIST set. Writes <work>/<arm>/{lexer,cli}.{hist,instr} and prints a line per (arm, target):
#   arm target cells bytes_requested instructions
# <survey-dir> holds histarm.py and histread.py (the filed copies beside the survey report).
SURVEY=$1
WORK=$2
shift 2
mkdir -p "$WORK"
for spec in "$@"; do
  arm=${spec%%=*}
  tree=${spec#*=}
  d=$WORK/$arm
  mkdir -p "$d"
  python3 "$SURVEY/histarm.py" "$tree" "$d" compiler/driver/medaka_cli.mdk > "$d/build.log" 2>&1
  for t in frontend/lexer driver/medaka_cli; do
    n=$(basename "$t")
    MEDAKA_ROOT="$tree" GC_MARKERS=1 MDK_ALLOC_HIST="$d/$n.hist" \
      perf stat -x, -e instructions:u -o "$d/$n.instr" "$d/medaka_cli" check "$tree/compiler/$t.mdk" > "$d/$n.out" 2> "$d/$n.err"
    ins=$(grep instructions:u "$d/$n.instr" | cut -d, -f1)
    awk -v a="$arm" -v n="$n" -v i="$ins" -F'\t' '{c+=$3; b+=$2*$3} END {printf "%s %s cells=%d bytes=%d instructions=%s\n", a, n, c, b, i}' "$d/$n.hist"
  done
done
