#!/bin/sh
# check_cpu.sh <base-tree> <head-tree> <pairs> <outfile>: §7.3. `medaka check` of the HEAD tree's compiler/driver/medaka_cli.mdk
# by each arm's own binary (same input both arms; only compiler/ir differs between the trees), interleaved,
# order alternating per pair. One untimed warm-up run per arm first (in-tree prelude caches).
# Per run: whole-process instructions:u (perf stat, children included) and user+sys seconds.
base="$1"; head="$2"; pairs="$3"; out="$4"
IN="$head/compiler/driver/medaka_cli.mdk"
run() { # label tree
  MEDAKA_STRICT=1 MEDAKA_ROOT="$2" nice -n 10 perf stat -x, -e instructions:u -o "$out.perf" -- \
    /usr/bin/time -f "%U %S" -o "$out.time" "$2/medaka" check "$IN" > "$out.stdout.$1" 2>/dev/null
  echo "$1 instr=$(grep instructions "$out.perf" | cut -d, -f1) cpu_user_sys=$(cat "$out.time")" >> "$out"
}
: > "$out"
run warmbase "$base"; run warmhead "$head"; : > "$out"
i=1
while [ "$i" -le "$pairs" ]; do
  if [ $((i % 2)) -eq 1 ]; then run base "$base"; run head "$head"; else run head "$head"; run base "$base"; fi
  i=$((i + 1))
done
cmp "$out.stdout.base" "$out.stdout.head" && echo "stdout identical" >> "$out"
