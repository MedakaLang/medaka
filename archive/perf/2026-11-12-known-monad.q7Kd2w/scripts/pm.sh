#!/bin/sh
# pm.sh <tree> <label> <outdir>: §7.1 probe. Builds pm.mdk with the tree's medaka, dumps Core after simplify,
# counts CMethod "deferThen", runs the native binary and the evaluator.
tree="$1"; label="$2"; out="$3"
here=$(cd "$(dirname "$0")" && pwd)
cp "$here/pm.mdk" "$out/pm_$label.mdk"
MEDAKA_STRICT=1 MEDAKA_DUMP_CORE_AFTER=simplify "$tree/medaka" build "$out/pm_$label.mdk" -o "$out/pm_$label" > "$out/pm_$label.dump" 2>&1
echo "$label build rc=$?"
echo "$label native: $("$out/pm_$label")"
echo "$label eval: $(MEDAKA_STRICT=1 "$tree/medaka" run "$out/pm_$label.mdk" 2>&1)"
echo "$label deferThen: $(grep -c 'CMethod "deferThen"' "$out/pm_$label.dump")"
echo "$label two CLam count: $(grep '^(CBind "[0-9a-z_]*__two"' "$out/pm_$label.dump" | grep -o '(CLam' | wc -l)"
