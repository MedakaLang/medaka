#!/bin/sh
# cells.sh <tree> <label> <workdir>: §7.2 histogram arm of one tree. Builds the tree's medaka_cli with the
# allocation-histogram runtime (histarm.py of the core-pass-ceilings report; the tree is not written), runs
# `check compiler/frontend/lexer.mdk` of that tree, and writes <workdir>/$label/{head.hist,head.hist.clo,medaka_cli.ll}.
# Then analyze_cells.py reads them.
tree="$1"; label="$2"; work="$3"
here=$(cd "$(dirname "$0")" && pwd)
arm="$work/arm_$label"
mkdir -p "$arm"
cd "$tree" || exit 1
MEDAKA_CODEGEN_JOBS=4 nice python3 "$here/../../2026-11-11-core-pass-ceilings.huvSpf/histarm.py" "$tree" "$arm" compiler/driver/medaka_cli.mdk > "$arm/build.log" 2>&1 || { echo ARMFAIL; tail -5 "$arm/build.log"; exit 1; }
MEDAKA_ROOT="$tree" GC_MARKERS=1 MDK_ALLOC_HIST="$arm/head.hist" "$arm/medaka_cli" check compiler/frontend/lexer.mdk > "$arm/chk.out" 2>&1
echo "$label check rc=$?"
python3 "$here/analyze_cells.py" "$arm"
