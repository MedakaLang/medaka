#!/bin/sh
# build_cold.sh <tree> <label> <workdir>: §7.4. One cold forced `make medaka` of <tree> with EVERY cache empty
# (a fresh MEDAKA_SCRATCH holds the build cache, the ThinLTO cache and the partition cache), under
# `perf record -e instructions:u -c 1000000` (one sample = 1,000,000 instructions, all children) and
# /usr/bin/time (user+sys seconds of the whole make). Prints instructions split by process name.
tree="$1"; label="$2"; work="$3"
here=$(cd "$(dirname "$0")" && pwd)
fresh=$(mktemp -d "$work/coldscratch.XXXXXX")
MEDAKA_SCRATCH=$fresh FORCE_EMITTER_REBUILD=1 MEDAKA_CODEGEN_JOBS=4 nice -n 10 \
  /usr/bin/time -f "$label make user=%U sys=%S wall=%e" -o "$work/cold_$label.time" \
  perf record -q -e instructions:u -c 1000000 -o "$work/cold_$label.data" -- make -C "$tree" medaka > "$work/cold_$label.log" 2>&1
echo "$label make rc=$?"
cat "$work/cold_$label.time"
perf report -i "$work/cold_$label.data" --sort comm --stdio -F sample,comm 2>/dev/null | grep -v '^#' | grep -v '^$' > "$work/cold_$label.comm"
python3 "$here/comm_split.py" "$work/cold_$label.comm" "$label"
rm -rf "$fresh"
