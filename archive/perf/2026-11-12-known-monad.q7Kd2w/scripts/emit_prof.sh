#!/bin/sh
# emit_prof.sh <tree> <label> <workdir>: §7.6. Instruction profile (instructions:u, one sample per 2,000,000) of the
# stage-B emit by symbol, single GC marker. Writes <workdir>/prof_<label>.txt (symbol, samples).
tree="$1"; label="$2"; work="$3"
GC_MARKERS=1 nice -n 10 perf record -q -e instructions:u -c 2000000 -o "$work/prof_$label.data" -- \
  "$tree/medaka_emitter" "$tree/stdlib/runtime.mdk" "$tree/stdlib/core.mdk" "$tree/compiler/driver/medaka_cli.mdk" "$tree/compiler" "$tree/stdlib" > /dev/null 2> "$work/prof_$label.err"
perf report -i "$work/prof_$label.data" --sort sym --stdio -F sample,sym 2>/dev/null | grep -v '^#' | grep -v '^$' > "$work/prof_$label.txt"
echo "$label prof done: $(wc -l < "$work/prof_$label.txt") symbols"
