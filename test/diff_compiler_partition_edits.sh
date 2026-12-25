#!/bin/sh
# shell-because: trust-anchor — circular: checks the emitter and partitioner that build the binary a native gate would run inside
# diff_compiler_partition_edits.sh — a one-line source edit changes only the
# partitions of the module it was made in, measured on IR the REAL emitter writes.
#
# diff_compiler_partition_stability.sh drives pcg_partition() over hand-written
# IR, so it cannot see the emitter putting a module's code under the wrong
# `; mdk-module` marker. This gate emits the fixture project
# test/partition_edit_fixtures/ with ./medaka_emitter exactly as
# test/build_native_medaka.sh's emit_graph does, partitions it with the same
# pcg_partition(), applies scripted one-line edits, and compares the partitions
# BY NAME (the `names` file), ignoring top-level `;` comment lines.
#
# Every edit asserts the set of scopes whose partitions differ, and that the
# `program` partition is byte-identical.
#
# The base partitions are also compiled and handed to lld for the first half of a
# ThinLTO link, which says what each partition would import. A partition is keyed
# in the link's cache by the bytes of every partition it imports from, so an
# import from `program`, which nearly every source edit changes, or from a module
# costs a back-end run for each importer. The link may import from the partition
# of `program`'s always-inline helpers and from no other.
#
# Every emit is also made a second time over one module store
# (compiler/driver/module_store.mdk) carried through the whole run, and must
# write the same bytes: the store serves the modules an edit left alone, so this
# is the check that a served module lowers to what its own check lowers to. The
# second emit also runs with MEDAKA_EMIT_AUDIT=0, as the builder's does, so it
# checks that the emitter's self-checks do not change the bytes.
#
# Usage: sh test/diff_compiler_partition_edits.sh
# Exit:  0 every check held, 1 a check failed, 2 no emitter built.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/test/lib/pcg_partition.sh"
unset PCG_GLOBAL_ALIAS

EMITTER="${MEDAKA_EMITTER:-$ROOT/medaka_emitter}"
FIX="$ROOT/test/partition_edit_fixtures"
[ -x "$EMITTER" ] || { echo "build native first: make medaka (missing $EMITTER)"; exit 2; }
unset MEDAKA_EMIT_HALF MEDAKA_MODULE_STORE MEDAKA_STAGE_COUNTS MEDAKA_EMIT_AUDIT

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fail=0

ok() { printf 'ok   %-18s %s\n' "$1" "$2"; }
bad() { printf 'FAIL %-18s %s\n' "$1" "$2"; fail=$((fail + 1)); }

# The fixture is emitted from one directory every time, because the IR names the
# source paths of trap sites.
PROJ="$WORK/proj"
reset_project() {
  rm -rf "$PROJ"
  mkdir "$PROJ"
  cp "$FIX"/*.mdk "$PROJ"/
}

# edit_line <file> <whole line> <replacement, with \n between lines>: exactly one
# line of the fixture must equal the second argument, or the edit tests nothing.
edit_line() {
  awk -v from="$2" -v to="$3" \
    '$0 == from { print to; n++; next } { print } END { exit n == 1 ? 0 : 1 }' \
    "$PROJ/$1" > "$WORK/edited" || return 1
  cp "$WORK/edited" "$PROJ/$1"
}

# snapshot <name>: emit $PROJ into $WORK/<name>.ll and split it. The emit over
# the store leaves its stage counts in $WORK/<name>.stored.err.
snapshot() {
  if ! "$EMITTER" "$ROOT/stdlib/runtime.mdk" "$ROOT/stdlib/core.mdk" \
      "$PROJ/main.mdk" "$PROJ" "$ROOT/stdlib" > "$WORK/$1.ll" 2> "$WORK/$1.err"; then
    cat "$WORK/$1.err"
    return 1
  fi
  if ! MEDAKA_MODULE_STORE="$WORK/store" MEDAKA_STAGE_COUNTS=1 MEDAKA_EMIT_AUDIT=0 \
      "$EMITTER" "$ROOT/stdlib/runtime.mdk" "$ROOT/stdlib/core.mdk" \
      "$PROJ/main.mdk" "$PROJ" "$ROOT/stdlib" > "$WORK/$1.stored.ll" 2> "$WORK/$1.stored.err"; then
    cat "$WORK/$1.stored.err"
    return 1
  fi
  if cmp -s "$WORK/$1.ll" "$WORK/$1.stored.ll"; then
    rm -f "$WORK/$1.stored.ll"
  else
    bad store "$1: the IR differs over a module store with the emit audit off"
    diff "$WORK/$1.ll" "$WORK/$1.stored.ll" | grep '^[<>]' | head -10 | cut -c1-200
  fi
  split_ir "$1"
}

# stored_count <name> <counter>: that counter of the store's emit of <name>, 0
# when it printed none.
stored_count() {
  awk -F'\t' -v k="$2" '$1 == "[stage]" && $2 == k { n = $3 } END { print n + 0 }' \
    "$WORK/$1.stored.err"
}

# split_ir <name>: split $WORK/<name>.ll into
#   $WORK/<name>/by/<partition name>    the partition, top-level comments dropped
#   $WORK/<name>/label/<partition name> the scopes whose symbols it defines
split_ir() {
  s="$WORK/$1"
  mkdir -p "$s/raw" "$s/by" "$s/label"
  info="$(pcg_partition "$s.ll" "$s/raw" "" 2> "$s.err")" || { cat "$s.err"; return 1; }
  case "$info" in
    *" mod") ;;
    *) echo "pcg_partition did not split by module: $info"; return 1 ;;
  esac
  # <symbol> <scope> for every definition in the emitted IR.  A module or impl
  # scope is spelled in hex by the emitter; decode it so a failure can be read.
  awk '
    BEGIN { for (i = 32; i < 127; i++) chr[sprintf("%02x", i)] = sprintf("%c", i) }
    function unhex(h,   i, out) {
      for (i = 1; i < length(h); i += 2) out = out chr[substr(h, i, 2)]
      return out
    }
    function readable(s,   n, i, part, out) {
      n = split(s, part, ".")
      out = part[1]
      for (i = 2; i <= n; i++) out = out "." unhex(part[i])
      return out
    }
    body { if ($0 ~ /^\}/) body = 0; next }
    /^; mdk-module / { scope = readable($3); next }
    /^define / {
      body = 1; s = $0; sub(/^[^@]*/, "", s); sub(/\(.*/, "", s)
      # pcg_partition() writes these to a partition of their own.
      print s, (scope == "program" && $0 ~ / alwaysinline \{$/ ? "program:inline" : scope)
      next
    }
    /^@/ { print $1, scope }
  ' "$s.ll" > "$s.owners"
  i=0
  while IFS= read -r n; do
    sed '/^;/d' "$s/raw/p$i" > "$s/by/$n"
    awk '
      NR == FNR { owner[$1] = $2; next }
      body { if ($0 ~ /^\}/) body = 0; next }
      /^define / { body = 1; s = $0; sub(/^[^@]*/, "", s); sub(/\(.*/, "", s); if (s in owner) print owner[s]; next }
      /^@/ && $3 != "external" { if ($1 in owner) print owner[$1] }
    ' "$s.owners" "$s/by/$n" | LC_ALL=C sort -u > "$s/label/$n"
    i=$((i + 1))
  done < "$s/raw/names"
}

# changed_scopes <snapshot> <snapshot>: the scopes of every partition whose bytes
# differ or that only one side has, one per line; the partition names go to
# $WORK/changed.
changed_scopes() {
  a="$WORK/$1"
  b="$WORK/$2"
  { ls "$a/by"; ls "$b/by"; } | LC_ALL=C sort -u > "$WORK/all"
  : > "$WORK/changed"
  while IFS= read -r n; do
    cmp -s "$a/by/$n" "$b/by/$n" 2>/dev/null || echo "$n" >> "$WORK/changed"
  done < "$WORK/all"
  while IFS= read -r n; do
    cat "$a/label/$n" "$b/label/$n" 2>/dev/null
  done < "$WORK/changed" | LC_ALL=C sort -u
}

# show_diff <snapshot> <snapshot>: the first 20 differing lines of each partition
# changed_scopes listed.
show_diff() {
  while IFS= read -r n; do
    printf '  --- partition %s (%s)\n' "$n" \
      "$(cat "$WORK/$1/label/$n" "$WORK/$2/label/$n" 2>/dev/null | LC_ALL=C sort -u | tr '\n' ' ')"
    [ -f "$WORK/$1/by/$n" ] || { echo "  only after the edit"; continue; }
    [ -f "$WORK/$2/by/$n" ] || { echo "  only before the edit"; continue; }
    diff "$WORK/$1/by/$n" "$WORK/$2/by/$n" | grep '^[<>]' | head -20 | cut -c1-200
  done < "$WORK/changed"
}

# check_scopes <case> <before> <after> <required> <allowed>: the changed scopes
# include every scope of <required>, and nothing outside <required> and <allowed>
# (both space-separated). `program` is in neither list in any case.
check_scopes() {
  got="$(changed_scopes "$2" "$3" | tr '\n' ' ')"
  wrong=""
  for s in $got; do
    case " $4 $5 " in *" $s "*) ;; *) wrong="$wrong unexpected:$s" ;; esac
  done
  for s in $4; do
    case " $got " in *" $s "*) ;; *) wrong="$wrong missing:$s" ;; esac
  done
  if [ -z "$wrong" ]; then
    ok "$1" "changed: $got"
  else
    bad "$1" "changed: ${got:-nothing};$wrong"
    show_diff "$2" "$3"
  fi
}

IMPL='impl.c::Sized|c.Box|.size'

reset_project
snapshot base || { echo "FAIL the base fixture did not emit or partition"; exit 1; }

# ---- the store is in use, so the comparisons above it are not vacuous -------

# An emitter with no source stamp keeps no store, and every pair of emits would
# then agree for no reason. The first emit writes the store; an emit of the same
# sources reads its parses from it and writes nothing.
snapshot again || { echo "FAIL the base fixture did not emit a second time"; exit 1; }
if [ "$(stored_count base modstore.write)" -gt 0 ] \
    && [ "$(stored_count again modstore.write)" -eq 0 ] \
    && [ "$(stored_count again modstore.parsed.served)" -gt 0 ]; then
  ok store "written by the first emit ($(stored_count base modstore.write) writes), served to the second"
else
  bad store "writes: first emit $(stored_count base modstore.write), second $(stored_count again modstore.write); parses served to the second: $(stored_count again modstore.parsed.served)"
fi

# ---- the fixture still exercises what the edits are about ------------------

# A generated function is named mdk.user.<hex of its source-level name>.
# defined_names <file>: the decoded name of every function it defines.
defined_names() {
  sed -n 's/^define .*@mdk\.user\.\([0-9a-f]*\).*/\1/p' "$1" |
    awk '
      BEGIN { for (i = 32; i < 127; i++) chr[sprintf("%02x", i)] = sprintf("%c", i) }
      { out = ""; for (i = 1; i < length($0); i += 2) out = out chr[substr($0, i, 2)]; print out }'
}

# partition_of <scope>: the base partition that defines that scope's symbols.
partition_of() {
  for f in "$WORK/base/label"/*; do
    if grep -qxF -- "$1" "$f"; then echo "$WORK/base/by/${f##*/}"; return 0; fi
  done
  return 1
}

# expect_generated <scope> <marker>: the scope's partition defines a generated
# function of that kind, so an edit of the scope has one to move.
expect_generated() {
  if p="$(partition_of "$1")" && defined_names "$p" | grep -qF -- "$2"; then
    ok fixture "$1 defines a $2 function"
  else
    bad fixture "$1 defines no $2 function, so the edits test less than they claim"
  fi
}
expect_generated module.b '$static$'
expect_generated module.b '$lb'
expect_generated module.c '$static$'
expect_generated module.c '$lb'
expect_generated module.c '$specialize$'
if partition_of "$IMPL" > /dev/null; then
  ok fixture "the impl has its own scope, $IMPL"
else
  bad fixture "no partition defines the impl scope $IMPL"
fi
if grep -q '^define .*@mdk\.init\.61()' "$WORK/base.ll"; then
  ok fixture "module a has an initialiser"
else
  bad fixture "module a has no initialiser"
fi

# ---- `program` holds no code generated for a module ------------------------

if ! program_partition="$(partition_of program)"; then
  bad program_content "no partition defines anything of the program scope"
else
  defined_names "$program_partition" > "$WORK/program_symbols"
  if grep -E '\$static\$|\$specialize\$|\$lb' "$WORK/program_symbols" > "$WORK/leaked"; then
    bad program_content "generated functions in program: $(head -20 "$WORK/leaked" | tr '\n' ' ')"
  else
    ok program_content "no \$static\$, \$specialize\$ or lifted-local function in program"
  fi
fi

# ---- what a link imports ----------------------------------------------------

# find_lld: the directory of an lld that reads `--thinlto-index-only`.
find_lld() {
  for d in "${MEDAKA_LLVM_BINDIR:-}" "$(dirname "$(command -v ld.lld 2>/dev/null || echo /nonexistent/ld.lld)")" \
           $(ls -d /usr/lib/llvm-*/bin 2>/dev/null | sort -r) /usr/local/bin; do
    if [ -n "$d" ] && [ -x "$d/ld.lld" ]; then echo "$d"; return 0; fi
  done
  return 1
}

# import_edges: `<importer> <- <imported from>` for every import of the base
# partitions' link, by partition name; 1 when a partition did not compile or the
# link did not run.
import_edges() {
  imp="$WORK/imports"
  mkdir -p "$imp"
  while IFS= read -r n; do
    "${CC:-clang}" -x ir -O2 -flto=thin -c "$WORK/base/by/$n" -o "$imp/$n.o" 2> "$imp/$n.err" || {
      echo "partition $n did not compile: $(head -2 "$imp/$n.err" | tr '\n' ' ')"; return 1; }
    echo "$n.o"
  done < "$WORK/base/raw/names" > "$imp/objs"
  ( cd "$imp" && "${CC:-clang}" -O2 -flto=thin "-fuse-ld=$1/ld.lld" -nostdlib -Wl,-e,main \
      -Wl,--thinlto-index-only -Wl,--thinlto-emit-imports-files -Wl,--unresolved-symbols=ignore-all \
      -Wl,-mllvm,-import-instr-limit=0 @objs -o index.out 2> link.err ) || {
    echo "the index link failed: $(head -2 "$imp/link.err" | tr '\n' ' ')"; return 1; }
  for f in "$imp"/*.imports; do
    [ -e "$f" ] || { echo "the index link wrote no imports files"; return 1; }
    n="${f##*/}"; n="${n%.o.imports}"
    sed "s|.*/||; s|\.o\$||; s|^|$n <- |" "$f"
  done
}

if [ "$(uname -s)" = Darwin ]; then
  echo "skip imports          Apple's ld has no --thinlto-index-only"
elif ! lld_dir="$(find_lld)"; then
  bad imports "no ld.lld to ask what the link imports"
elif ! inline_partition="$(partition_of program:inline)"; then
  bad imports "the fixture has no always-inline helper of program, so nothing is imported at all"
elif ! import_edges "$lld_dir" > "$WORK/edges"; then
  bad imports "$(cat "$WORK/edges")"
else
  inline_name="${inline_partition##*/}"
  if [ ! -s "$WORK/edges" ]; then
    bad imports "the link imports nothing, so the helpers' partition is not what keeps the others apart"
  elif grep -v -- " <- $inline_name\$" "$WORK/edges" > "$WORK/edges.bad"; then
    bad imports "a partition is keyed by another's bytes: $(head -5 "$WORK/edges.bad" | tr '\n' ';')"
  else
    ok imports "$(wc -l < "$WORK/edges" | tr -d ' ') import(s), each from the partition of program's always-inline helpers"
  fi
fi

# ---- the edits --------------------------------------------------------------
# None of these adds or removes a constant cell, so `image` (the registration
# tables, which list every module's cells) is allowed to change in none.

# run_edit <case> <file> <line> <replacement> <required scopes> <allowed scopes>
run_edit() {
  reset_project
  if ! edit_line "$2" "$3" "$4"; then
    bad "$1" "the fixture line to edit is not in $2 exactly once: $3"
    return
  fi
  if ! snapshot "$1"; then
    bad "$1" "the edited fixture did not emit or partition"
    return
  fi
  check_scopes "$1" base "$1" "$5" "$6"
}

run_edit b_lambda_body b.mdk \
  'shifted k n = mapList (x => x + k + 1) [n, n + 1, bump n]' \
  'shifted k n = mapList (x => x + k + 2) [n, n + 1, bump n]' \
  'module.b' ''

run_edit a_function_body a.mdk \
  'bump n = n * 3 + 1' \
  'bump n = n * 3 + 2' \
  'module.a' ''

# A new binder in the first module, ahead of every capturing lambda.
run_edit a_new_binder a.mdk \
  'bump n = n * 3 + 1' \
  'bump n =\n  let m = n * n\n  m + n * 3 + 1' \
  'module.a' ''

# A function nothing reaches is dropped before emission, so the new one is used
# from `a` itself and from nowhere else.
run_edit a_new_function a.mdk \
  'bump n = n * 3 + 1' \
  'bump n = n * 3 + nudge n\n\n@noinline\nnudge : Int -> Int\nnudge n = n - n + 1' \
  'module.a' ''

run_edit a_value_initialiser a.mdk \
  'limit = bump 13' \
  'limit = bump 14' \
  'module.a' ''

# The impl method is emitted in the impl's own scope; the copy its lambda is
# specialized into and the local lifted out of it belong to module c.
run_edit c_impl_lambda c.mdk \
  '  size (Box n) = total (mapList (x => x * 2 + n) [n, climbBox 3 0])' \
  '  size (Box n) = total (mapList (x => x * 2 + n + 5) [n, climbBox 3 0])' \
  'module.c' "$IMPL"

# ---- control: the comparison sees an entity that lands in `program` ----------

# Move one edited function of module b under the `program` marker, as the emitter
# once did with generated code, and require the comparison to say so.
awk -v sym='@mdk.user.6d36325f5f73686966746564(' '
  NR > 1 {
    if (prev == "; mdk-module module.62" && index($0, "define ") == 1 && index($0, sym)) {
      prev = "; mdk-module program"
      moved++
    }
    print prev
  }
  { prev = $0 }
  END { print prev; exit moved == 1 ? 0 : 1 }
' "$WORK/b_lambda_body.ll" > "$WORK/control.ll"
if [ $? -ne 0 ] || ! split_ir control; then
  bad control "could not move module b's function under program"
else
  got="$(changed_scopes b_lambda_body control | tr '\n' ' ')"
  case " $got " in
    *" program "*) ok control "a moved marker is reported: $got" ;;
    *) bad control "moved a module b function under program, yet changed: ${got:-nothing}" ;;
  esac
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "every one-line edit changed only its own module's partitions"
else
  echo "$fail check(s) FAILED"
fi
[ "$fail" -eq 0 ]
