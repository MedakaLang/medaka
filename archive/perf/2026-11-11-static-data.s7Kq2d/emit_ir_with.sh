#!/bin/sh
# emit_ir_with.sh <tree> <emitter-binary> <out.ll-dir>
# Emit the LLVM text of <tree>'s CLI graph (compiler/driver/medaka_cli.mdk) with a chosen emitter binary
# and stop before clang (CC is a no-op), so two emitters can be compared over the SAME source graph.
# <tree>/medaka does the front end; <emitter-binary> (a medaka_emitter) does the emission.
T=$1
E=$2
O=$3
mkdir -p "$O/bin" || exit 1
printf '#!/bin/sh\nexit 0\n' > "$O/bin/cc.sh"
chmod +x "$O/bin/cc.sh"
MEDAKA_EMITTER="$E" CC="$O/bin/cc.sh" MEDAKA_NO_OBJ_CACHE=1 MEDAKA_CODEGEN_JOBS=4 \
  nice -n 10 "$T/medaka" build --keep-ir "$T/compiler/driver/medaka_cli.mdk" -o "$O/medaka_cli" > "$O/build.log" 2>&1
echo "exit $?; $(ls -l "$O"/medaka_cli.ll 2>/dev/null | awk '{print $5}') bytes of .ll"
