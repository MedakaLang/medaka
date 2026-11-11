#!/bin/sh
# global_rhs_count.sh <tree> <out-dir>
# Core dump after mark-static-data of <tree>'s CLI graph (no clang): how many roots are marked, and how many
# zero-parameter bindings (global right-hand sides, the #4411 pool) are a single CStatic root, by root kind.
T=$1
O=$2
mkdir -p "$O/bin" || exit 1
printf '#!/bin/sh\nexit 0\n' > "$O/bin/cc.sh"
chmod +x "$O/bin/cc.sh"
MEDAKA_DUMP_CORE_AFTER=mark-static-data CC="$O/bin/cc.sh" MEDAKA_NO_OBJ_CACHE=1 MEDAKA_CODEGEN_JOBS=4 \
  nice -n 10 "$T/medaka" build --keep-ir "$T/compiler/driver/medaka_cli.mdk" -o "$O/medaka_cli" > "$O/build.log" 2> "$O/core.dump"
echo "build exit $?"
echo "CStatic roots:        $(grep -o '(CStatic ' "$O/core.dump" | wc -l)"
echo "nested CStatic:       $(grep -c '(CStatic (CStatic' "$O/core.dump")"
echo "global RHS = CStatic: $(grep -c '^(CBind "[^"]*" (CClause () (CStatic ' "$O/core.dump")"
for k in CList CTuple CRecord CApp; do
  echo "  of which $k: $(grep -c "^(CBind \"[^\"]*\" (CClause () (CStatic ($k " "$O/core.dump")"
done
