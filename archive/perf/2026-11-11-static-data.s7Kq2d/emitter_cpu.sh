#!/bin/sh
# emitter_cpu.sh <work-dir> <repeats> <arm>=<tree> ...
# Emitter cost of the CLI self-build (the gated figure): each arm's own `medaka` front end and its own
# medaka_emitter over compiler/driver/medaka_cli.mdk of THAT arm's tree, clang replaced by a no-op (CC), so the
# emitter process (wrapped in /usr/bin/time and perf stat) is the whole signal.
# GC_MARKERS=1 as the survey harness (one collector thread: counts then do not depend on marker-thread scheduling).
# Arms alternate within each repeat. Prints one line per (repeat, arm):
#   "<arm> cpu_s=<user+sys seconds> instructions:u=<n>"   (instructions are the primary figure)
WORK=$1
N=$2
shift 2
mkdir -p "$WORK/bin"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/cc.sh"
chmod +x "$WORK/bin/cc.sh"
i=1
while [ "$i" -le "$N" ]; do
  for spec in "$@"; do
    arm=${spec%%=*}
    tree=${spec#*=}
    d=$WORK/$arm.$i
    mkdir -p "$d"
    printf '#!/bin/sh\nGC_MARKERS=1 exec /usr/bin/time -f "%%U %%S" -o "%s/emit.time" perf stat -x, -e instructions:u -o "%s/emit.instr" "%s/medaka_emitter" "$@"\n' "$d" "$d" "$tree" > "$d/emit.sh"
    chmod +x "$d/emit.sh"
    MEDAKA_EMITTER="$d/emit.sh" CC="$WORK/bin/cc.sh" MEDAKA_NO_OBJ_CACHE=1 MEDAKA_CODEGEN_JOBS=4 \
      nice -n 10 "$tree/medaka" build --keep-ir "$tree/compiler/driver/medaka_cli.mdk" -o "$d/medaka_cli" > "$d/build.log" 2>&1
    echo "$arm cpu_s=$(awk '{printf "%.2f", $1+$2}' "$d/emit.time") instructions:u=$(grep instructions:u "$d/emit.instr" | cut -d, -f1)"
  done
  i=$((i + 1))
done
