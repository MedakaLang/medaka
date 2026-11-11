#!/bin/sh
# wasm_arms.sh <work-dir> <arm>=<tree> ...   (work-dir new; trees already `make medaka`d)
# Per arm: build the tree's Wasm emitter (test/wasm/build_wasm_oracle.sh --modules-only), compile
#   * compiler/entries/playground_main.mdk (the playground compiler) to Wasm: module size in bytes,
#   * the bintrees benchmark to Wasm: module size, then 5 node runs alternating nothing but itself: user+sys seconds.
# Prints one line per arm. The benchmark source is the baseline report's mdk/bintrees.mdk.txt.
WORK=$1
shift
HERE=$(cd "$(dirname "$0")" && pwd)
BENCH=$HERE/../2026-11-10-ocaml-haskell-baseline.1uUYEL/mdk/bintrees.mdk.txt
mkdir -p "$WORK"
for spec in "$@"; do
  arm=${spec%%=*}
  tree=${spec#*=}
  d=$WORK/$arm
  mkdir -p "$d"
  MEDAKA_CODEGEN_JOBS=4 nice -n 10 sh "$tree/test/wasm/build_wasm_oracle.sh" --modules-only > "$d/oracle.log" 2>&1 || { echo "$arm oracle build failed"; continue; }
  export MEDAKA_WASM_EMITTER="$tree/test/bin/wasm_emit_modules_main"
  # playground.wasm as playground/build_playground_wasm.sh makes it, minus the strip/wasm-opt steps: raw module, name section kept.
  nice -n 10 "$tree/test/bin/wasm_emit_modules_main" "$tree/stdlib/runtime.mdk" "$tree/stdlib/core.mdk" \
    "$tree/compiler/entries/playground_main.mdk" "$tree/compiler" "$tree/stdlib" > "$d/playground.wat" 2> "$d/playground.log"
  wasm-tools parse "$d/playground.wat" -o "$d/playground.wasm" >> "$d/playground.log" 2>&1
  wasm-tools validate --features=all "$d/playground.wasm" >> "$d/playground.log" 2>&1 || echo "$arm playground INVALID"
  cp "$BENCH" "$d/bintrees.mdk"
  (cd "$tree" && MEDAKA_STRICT=1 ./medaka build --target wasm "$d/bintrees.mdk" -o "$d/bintrees.wasm" > "$d/bintrees.log" 2>&1)
  times=""
  for i in 1 2 3 4 5; do
    t=$( { /usr/bin/time -f "%U %S" node "$tree/test/wasm/run.js" "$d/bintrees.wasm" > "$d/bintrees.out"; } 2>&1 | tail -1 | awk '{printf "%.2f", $1+$2}')
    times="$times $t"
  done
  echo "$arm playground_bytes=$(wc -c < "$d/playground.wasm") bintrees_bytes=$(wc -c < "$d/bintrees.wasm") bintrees_out=$(cat "$d/bintrees.out") bintrees_cpu_s:$times"
done
