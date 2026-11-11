#!/bin/sh
# cli_build.sh <tree> <out-dir>   (out-dir must be new and empty; absolute paths)
# One CLI self-build with the emitter and clang timed separately. Prints one line:
#   rc total emitter clang ll_bytes binary_bytes   (CPU = user+sys seconds)
# Emitter and clang are reached through wrappers (MEDAKA_EMITTER, CC) that append /usr/bin/time rows.
T=$1
O=$2
mkdir -p "$O/bin" "$O/cache" || exit 1
cat > "$O/bin/emit.sh" <<EOT
#!/bin/sh
exec /usr/bin/time -f "%U %S" -a -o "$O/emit.time" "$T/medaka_emitter" "\$@"
EOT
cat > "$O/bin/cc.sh" <<EOT
#!/bin/sh
exec /usr/bin/time -f "%U %S" -a -o "$O/clang.time" clang "\$@"
EOT
chmod +x "$O/bin/emit.sh" "$O/bin/cc.sh"
export MEDAKA_EMITTER="$O/bin/emit.sh" CC="$O/bin/cc.sh" MEDAKA_STRICT=1 MEDAKA_CODEGEN_JOBS=4
export MEDAKA_NO_OBJ_CACHE=1 MEDAKA_CACHE_DIR="$O/cache"
nice -n 10 /usr/bin/time -f "%U %S" -o "$O/total.time" "$T/medaka" build --keep-ir "$T/compiler/driver/medaka_cli.mdk" -o "$O/medaka_cli" > "$O/build.log" 2>&1
rc=$?
sum() { awk '{u+=$1+$2} END {printf "%.2f", u}' "$1"; }
ll=$(ls -l "$O"/medaka_cli.ll 2>/dev/null | awk '{print $5}')
bin=$(ls -l "$O"/medaka_cli | awk '{print $5}')
echo "rc=$rc total=$(sum "$O/total.time") emitter=$(sum "$O/emit.time") clang=$(sum "$O/clang.time") ll_bytes=${ll:-NA} binary_bytes=$bin"
