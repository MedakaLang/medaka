#!/bin/sh
# check_arms.sh <repeats> <arm>=<tree> ...
# Un-instrumented `medaka check` of the lexer and of medaka_cli.mdk, each arm's own ./medaka and its own tree,
# arms alternating within each repeat. One line per run: "<target> <arm> instructions:u=<n> cpu_s=<user+sys>".
N=$1
shift
i=1
while [ "$i" -le "$N" ]; do
  for t in frontend/lexer driver/medaka_cli; do
    for spec in "$@"; do
      arm=${spec%%=*}
      tree=${spec#*=}
      line=$(cd "$tree" && MEDAKA_STRICT=1 GC_MARKERS=1 perf stat -x, -e instructions:u,task-clock:u "$tree/medaka" check "compiler/$t.mdk" 2>&1 >/dev/null | awk -F, '/instructions:u/ {ins=$1} /task-clock/ {ms=$1} END {printf "instructions:u=%s task_clock_ms=%s", ins, ms}')
      echo "$(basename "$t") $arm $line"
    done
  done
  i=$((i + 1))
done
