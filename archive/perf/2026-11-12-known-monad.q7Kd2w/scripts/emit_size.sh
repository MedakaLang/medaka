#!/bin/sh
# emit_size.sh <tree> <label> <workdir> <rep>: §7.4/§7.5/§7.6. The stage-B emit of medaka_cli.mdk with the tree's own
# emitter (as the forced self-build runs it), single GC marker (GC_MARKERS=1) so the instruction count is one
# process's. Prints LLVM text bytes, instructions:u (perf stat), user+sys seconds; keeps the .ll for size.
tree="$1"; label="$2"; work="$3"; rep="$4"
GC_MARKERS=1 nice -n 10 perf stat -x, -e instructions:u -o "$work/emit_${label}_$rep.perf" -- \
  /usr/bin/time -f "%U %S" -o "$work/emit_${label}_$rep.time" \
  "$tree/medaka_emitter" "$tree/stdlib/runtime.mdk" "$tree/stdlib/core.mdk" "$tree/compiler/driver/medaka_cli.mdk" "$tree/compiler" "$tree/stdlib" > "$work/emit_${label}_$rep.ll" 2> "$work/emit_${label}_$rep.err"
echo "$label rep$rep emit rc=$? llvm_bytes=$(wc -c < "$work/emit_${label}_$rep.ll") instr=$(grep instructions "$work/emit_${label}_$rep.perf" | cut -d, -f1) cpu_user_sys=$(cat "$work/emit_${label}_$rep.time")"
