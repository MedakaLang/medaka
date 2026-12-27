#!/bin/sh
# shell-because: trust-anchor — circular: checks the machinery a native gate would run inside
# diff_compiler_partition_stability.sh — pins the ThinLTO partitioning property
# that the whole PARALLEL CODEGEN scheme (#2681, #2725, #2752) rests on: a
# one-module SOURCE edit changes only that module's own partition(s), so the
# ThinLTO cache serves every other partition unchanged (#2780).
#
# TEXT-ONLY: no clang, no link, no oracle. It sources pcg_partition() from
# test/lib/pcg_partition.sh — the same code test/build_native_medaka.sh runs —
# and drives it over small synthetic LLVM-IR-shaped fixtures built inline
# below, never real emitted IR. That is deliberate: the property under test is
# a property of the AWK TEXT TRANSFORM's own partitioning rule, not of any one
# compile, so a hand-built fixture that exercises the rule is strictly more
# targeted than a real .ll dump would be, and needs no build to run.
#
# Two things are checked:
#
#   1. THE STABILITY PROPERTY ITSELF, on three structurally different one-line
#      source edits, each partitioned before and after and diffed by partition
#      FILE CONTENT (never by index-name alone, so a partition that keeps its
#      number but changes its bytes still counts):
#        (a) a LEAF module (no cross-references)        -> expect 1 differing
#        (b) a MID-GRAPH module that owns a shared constant cell referenced
#            from another partition (compiler/frontend/desugar.mdk-shaped)
#            -> expect 1 differing: the referencing partition's DECLARATION
#            of the constant is just "external hidden <type>", so a change to
#            the constant's VALUE never touches it
#        (c) a TOP-LEVEL-BINDING edit — a module gains a new entity, and the
#            `program` scope's @mdk_program_main gains the matching reference,
#            exactly as the real emitter's initializer concatenation would
#            -> expect 2 differing (the module's own partition, AND program's)
#      Ratcheted on the actual differing-partition COUNT per case, never on
#      equality to one — (c) is supposed to touch two partitions by
#      construction (see the pcg_partition header comment on @mdk_program_main
#      in test/lib/pcg_partition.sh).
#
#   2. Five invariants pcg_partition's contract states but nothing had run:
#        - a fully-marked fixture partitions cleanly, every entity landing in
#          exactly the partition its marker names (no leak into a neighbor);
#        - no symbol is DEFINED in two partition files (a decl-only mention in
#          an importer is fine; a second `define`/non-external global is not);
#        - marker-less input degrades to one partition, byte-identical to the
#          input, printing "1 nomark";
#        - a corrupt top-level marker (`; mdk-module` with no scope name)
#          exits nonzero;
#        - an `internal` define is promoted to `hidden`, and a partition that
#          calls it gets a plain `declare`.
#
#   3. THE PREAMBLE'S DECLARATIONS: a partition carries the declarations of the
#      runtime functions it refers to and no other, so a runtime function added to
#      the preamble changes no partition that does not call it (the cache of
#      partition objects is keyed by a partition's bytes); every other preamble
#      line, and a declaration another preamble line refers to, is in each.
#
#   4. WHAT A LINK WOULD IMPORT, as text (test/diff_compiler_partition_edits.sh
#      asks lld): a global of a marked scope is defined as hidden `@g.o` with
#      `@g` an alias of it, and other partitions declare `@g`; an always-inline
#      function of `program` is written to a partition of its own, which an edit
#      to the rest of `program` leaves byte-identical.
#
# Usage: sh test/diff_compiler_partition_stability.sh
# Exit:  0 if every case and every invariant holds, else 1.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/test/lib/pcg_partition.sh"
# The alias rule is off on macOS; the cases below are about the rule, wherever run.
PCG_GLOBAL_ALIAS=1

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail=0

# ---- fixtures -------------------------------------------------------------

base_ir() {
  cat <<'EOF'
; mdk-module leaf_module
define void @leaf_fn(i32 %x) {
  %y = add i32 %x, 1
  ret void
}

; mdk-module midgraph_module
@shared_const = private constant [8 x i8] c"original"
define i32 @midgraph_fn() {
  ret i32 0
}

; mdk-module consumer_module
define i32 @consumer_fn() {
  %v = load i8, i8* @shared_const
  ret i32 %v
}

; mdk-module program
define void @mdk_program_main() {
  call void @leaf_fn(i32 0)
  call i32 @midgraph_fn()
  call i32 @consumer_fn()
  ret void
}
EOF
}

# (a) leaf edit: one instruction inside leaf_module's own body.
edit_leaf_ir() { base_ir | sed 's/%y = add i32 %x, 1/%y = add i32 %x, 2/'; }

# (b) mid-graph edit: the VALUE of a shared constant cell midgraph_module owns
# and consumer_module references cross-partition. Type/signature unchanged.
edit_midgraph_ir() { base_ir | sed 's/c"original"/c"modified"/'; }

# (c) top-level-binding edit: leaf_module gains a new global, and program's
# @mdk_program_main gains the matching reference — the initializer-
# concatenation behavior the pcg_partition header describes.
edit_topbinding_ir() {
  cat <<'EOF'
; mdk-module leaf_module
define void @leaf_fn(i32 %x) {
  %y = add i32 %x, 1
  ret void
}
@leaf_flag = private constant [1 x i8] c"1"

; mdk-module midgraph_module
@shared_const = private constant [8 x i8] c"original"
define i32 @midgraph_fn() {
  ret i32 0
}

; mdk-module consumer_module
define i32 @consumer_fn() {
  %v = load i8, i8* @shared_const
  ret i32 %v
}

; mdk-module program
define void @mdk_program_main() {
  call void @leaf_fn(i32 0)
  call i32 @midgraph_fn()
  call i32 @consumer_fn()
  %f = load i8, i8* @leaf_flag
  ret void
}
EOF
}

# ---- helpers ---------------------------------------------------------------

# count_diff <dir1> <dir2> [<nparts>] -> prints the number of partition files
# (p0..p<n-1>) whose CONTENT differs between the two directories.
count_diff() {
  d1="$1"; d2="$2"; n="$3"
  i=0
  diffcount=0
  while [ "$i" -lt "$n" ]; do
    if ! cmp -s "$d1/p$i" "$d2/p$i"; then diffcount=$((diffcount + 1)); fi
    i=$((i + 1))
  done
  echo "$diffcount"
}

# nparts_of <pcg_partition stdout line, "<k> mod"/"<k> nomark"> -> k
nparts_of() { echo "${1%% *}"; }

run_case() {
  case_name="$1"; edit_fn="$2"; expect="$3"
  before="$WORK/$case_name.before.ll"
  after="$WORK/$case_name.after.ll"
  before_out="$WORK/$case_name.before.out"; mkdir -p "$before_out"
  after_out="$WORK/$case_name.after.out"; mkdir -p "$after_out"
  base_ir > "$before"
  "$edit_fn" > "$after"

  before_info="$(pcg_partition "$before" "$before_out" "" 2>"$WORK/$case_name.before.err")"
  before_rc=$?
  after_info="$(pcg_partition "$after" "$after_out" "" 2>"$WORK/$case_name.after.err")"
  after_rc=$?
  if [ "$before_rc" -ne 0 ] || [ "$after_rc" -ne 0 ]; then
    printf 'FAIL %-16s partitioning itself failed (before rc=%s, after rc=%s): %s %s\n' \
      "$case_name" "$before_rc" "$after_rc" "$(cat "$WORK/$case_name.before.err")" "$(cat "$WORK/$case_name.after.err")"
    fail=$((fail + 1))
    return
  fi

  n_before="$(nparts_of "$before_info")"
  n_after="$(nparts_of "$after_info")"
  if [ "$n_before" != "$n_after" ]; then
    printf 'FAIL %-16s partition count moved (%s -> %s), expected it fixed for this case\n' \
      "$case_name" "$n_before" "$n_after"
    fail=$((fail + 1))
    return
  fi

  diffcount="$(count_diff "$before_out" "$after_out" "$n_before")"
  if [ "$diffcount" = "$expect" ]; then
    printf 'ok   %-16s %s differing partition(s) of %s (before: %s, after: %s)\n' \
      "$case_name" "$diffcount" "$n_before" "$before_info" "$after_info"
  else
    printf 'FAIL %-16s expected %s differing partition(s), got %s (before: %s, after: %s)\n' \
      "$case_name" "$expect" "$diffcount" "$before_info" "$after_info"
    fail=$((fail + 1))
  fi
}

run_case leaf_edit       edit_leaf_ir       1
run_case midgraph_edit   edit_midgraph_ir   1
run_case topbinding_edit edit_topbinding_ir 2

# ---- the preamble's declarations -------------------------------------------

# A preamble as the emitter writes one: a comment, a type, a declaration per
# runtime function, then the marked scopes. $1 is spliced in after the
# declarations (a runtime function added), $2 into leaf_module's function.
pre_ir() {
  cat <<EOF
; mdk-abi-version 5
%mdk.cell = type { i64, i64 }
declare void @mdk_panic_at(i64, i64) noreturn
declare i64 @mdk_alloc(i64) "alloc-family"="mdk_gc"
declare i64 @mdk_unused(i64)
declare i64 @mdk_table_fn(i64)
@mdk_table = external global [1 x ptr]
@mdk_table_user = global ptr @mdk_table_fn
$1
; mdk-module leaf_module
define void @leaf_fn(i64 %x) {
  %y = call i64 @mdk_alloc(i64 %x)
$2
  ret void
}

; mdk-module other_module
define i64 @other_fn() {
  call void @mdk_panic_at(i64 1, i64 2)
  ret i64 0
}

; mdk-module program
define void @mdk_program_main() {
  call void @leaf_fn(i64 0)
  ret void
}
EOF
}

# pre_case NAME PREAMBLE_LINE LEAF_LINE EXPECT: how many partitions differ from
# those of the fixture with a comment in each of the two places.
pre_case() {
  pc_name="$1"; pc_expect="$4"
  mkdir -p "$WORK/$pc_name.a" "$WORK/$pc_name.b"
  pre_ir '; no function added' '  ; no call added' > "$WORK/$pc_name.a.ll"
  pre_ir "$2" "$3" > "$WORK/$pc_name.b.ll"
  pc_a="$(pcg_partition "$WORK/$pc_name.a.ll" "$WORK/$pc_name.a" "" 2>&1)" \
    && pc_b="$(pcg_partition "$WORK/$pc_name.b.ll" "$WORK/$pc_name.b" "" 2>&1)" \
    || { printf 'FAIL %-16s partitioning failed: %s\n' "$pc_name" "$pc_a ${pc_b:-}"; fail=$((fail + 1)); return; }
  pc_got="$(count_diff "$WORK/$pc_name.a" "$WORK/$pc_name.b" "$(nparts_of "$pc_a")")"
  if [ "$pc_got" = "$pc_expect" ] && [ "$pc_a" = "$pc_b" ]; then
    printf 'ok   %-16s %s differing partition(s) of %s\n' "$pc_name" "$pc_got" "$(nparts_of "$pc_a")"
  else
    printf 'FAIL %-16s expected %s differing partition(s), got %s (%s, %s)\n' "$pc_name" "$pc_expect" "$pc_got" "$pc_a" "$pc_b"
    fail=$((fail + 1))
  fi
}

# A runtime function nothing calls yet, then one that one module starts to call.
pre_case decl_added  'declare i64 @mdk_new(i64)' '  ; no call added' 0
pre_case decl_called 'declare i64 @mdk_new(i64)' '  %z = call i64 @mdk_new(i64 %y)' 1

pre_out="$WORK/decl_added.a"
# p0 leaf_module, p1 other_module, p2 program.
pre_decls() { grep '^declare ' "$pre_out/$1" | sed 's/^declare [^@]*@//; s/(.*//' | tr '\n' ' '; }
if [ "$(pre_decls p0)" != "mdk_alloc mdk_table_fn " ] || [ "$(pre_decls p1)" != "mdk_panic_at mdk_table_fn " ] \
   || [ "$(pre_decls p2)" != "mdk_table_fn leaf_fn " ]; then
  printf 'FAIL %-16s a partition does not declare exactly what it refers to: [%s] [%s] [%s]\n' decl_own \
    "$(pre_decls p0)" "$(pre_decls p1)" "$(pre_decls p2)"
  fail=$((fail + 1))
elif ! grep -qx 'declare i64 @mdk_alloc(i64) "alloc-family"="mdk_gc"' "$pre_out/p0"; then
  printf 'FAIL %-16s a declaration lost its attributes\n' decl_own
  fail=$((fail + 1))
else
  printf 'ok   %-16s each partition declares the runtime functions it refers to, and one a preamble line refers to\n' decl_own
fi
pre_missing=0
for pre_p in p0 p1 p2; do
  grep -qx '%mdk.cell = type { i64, i64 }' "$pre_out/$pre_p" && grep -qx '@mdk_table = external global \[1 x ptr\]' "$pre_out/$pre_p" \
    && grep -qx '@mdk_table_user = global ptr @mdk_table_fn' "$pre_out/$pre_p" || pre_missing=$((pre_missing + 1))
done
if [ "$pre_missing" != 0 ]; then
  printf 'FAIL %-16s %s partition(s) lack a preamble line that is not a declaration\n' decl_rest "$pre_missing"
  fail=$((fail + 1))
else
  printf 'ok   %-16s the rest of the preamble is in every partition\n' decl_rest
fi

# ---- invariant 1: a fully-marked fixture lands every entity in ITS OWN
# partition, none leaking into a neighbor. -----------------------------------

inv1_out="$WORK/inv1.out"; mkdir -p "$inv1_out"
inv1_info="$(base_ir > "$WORK/inv1.ll"; pcg_partition "$WORK/inv1.ll" "$inv1_out" "" 2>"$WORK/inv1.err")"
inv1_rc=$?
if [ "$inv1_rc" -ne 0 ]; then
  printf 'FAIL %-16s well-formed fixture failed to partition: %s\n' inv1_no_leak "$(cat "$WORK/inv1.err")"
  fail=$((fail + 1))
elif grep -Eq '^define [^{]*@leaf_fn\(' "$inv1_out/p1" "$inv1_out/p2" "$inv1_out/p3" 2>/dev/null \
  || grep -Eq '^define [^{]*@midgraph_fn\(' "$inv1_out/p0" "$inv1_out/p2" "$inv1_out/p3" 2>/dev/null \
  || grep -Eq '^define [^{]*@consumer_fn\(' "$inv1_out/p0" "$inv1_out/p1" "$inv1_out/p3" 2>/dev/null; then
  printf 'FAIL %-16s a definition leaked into a neighboring partition\n' inv1_no_leak
  fail=$((fail + 1))
else
  printf 'ok   %-16s every definition stayed in its own marked partition (%s)\n' inv1_no_leak "$inv1_info"
fi

# ---- invariant 2: no symbol is DEFINED (not merely declared) in two
# partitions. A "declare"/"external" line for the same symbol elsewhere is
# fine; a second real definition is not. -------------------------------------

dup=0
for sym in leaf_fn midgraph_fn consumer_fn mdk_program_main shared_const; do
  defcount=0
  for p in "$inv1_out"/p*; do
    [ -f "$p" ] || continue
    # A global's DEFINITION carries its initializer; pcg_partition writes it as
    # hidden `@<sym>.o`, with `@<sym>` an alias of it. The declaration form
    # (`@<sym> = external hidden constant`) must not match, or every partition
    # that merely references the symbol would count as defining it.
    if grep -Eq "^define [^{]*@${sym}\\(|^@${sym}\\.o = hidden (constant|global) |^@${sym} = (hidden )?alias " "$p"; then
      defcount=$((defcount + 1))
    fi
  done
  if [ "$defcount" -gt 1 ]; then
    printf 'FAIL %-16s @%s is DEFINED in %s partitions\n' inv2_no_dup_def "$sym" "$defcount"
    dup=1
  fi
done
if ! grep -q '^@shared_const\.o = hidden constant ' "$inv1_out/p1"; then
  printf 'FAIL %-16s the partition of midgraph_module does not define @shared_const.o\n' inv2_no_dup_def
  fail=$((fail + 1))
elif [ "$dup" -eq 0 ]; then
  printf 'ok   %-16s no symbol defined in more than one partition\n' inv2_no_dup_def
else
  fail=$((fail + 1))
fi

# ---- invariant 3: marker-less input degrades to one verbatim partition,
# printing "1 nomark". --------------------------------------------------------

printf 'define void @plain() {\n  ret void\n}\n' > "$WORK/inv3.ll"
inv3_out="$WORK/inv3.out"; mkdir -p "$inv3_out"
inv3_info="$(pcg_partition "$WORK/inv3.ll" "$inv3_out" "" 2>"$WORK/inv3.err")"
inv3_rc=$?
if [ "$inv3_rc" -ne 0 ] || [ "$inv3_info" != "1 nomark" ]; then
  printf 'FAIL %-16s expected "1 nomark" exit 0, got rc=%s info=(%s)\n' inv3_nomark_degrade "$inv3_rc" "$inv3_info"
  fail=$((fail + 1))
elif ! cmp -s "$WORK/inv3.ll" "$inv3_out/p0"; then
  printf 'FAIL %-16s degraded p0 is not byte-identical to the input\n' inv3_nomark_degrade
  fail=$((fail + 1))
else
  printf 'ok   %-16s marker-less input degrades to a verbatim single p0 ("%s")\n' inv3_nomark_degrade "$inv3_info"
fi

# ---- invariant 4: a corrupt top-level marker (no scope name) exits nonzero. -

printf '; mdk-module\ndefine void @plain() {\n  ret void\n}\n' > "$WORK/inv4.ll"
inv4_out="$WORK/inv4.out"; mkdir -p "$inv4_out"
pcg_partition "$WORK/inv4.ll" "$inv4_out" "" >"$WORK/inv4.out.txt" 2>"$WORK/inv4.err"
inv4_rc=$?
if [ "$inv4_rc" -eq 0 ]; then
  printf 'FAIL %-16s corrupt marker exited 0, expected nonzero\n' inv4_corrupt_marker
  fail=$((fail + 1))
elif ! grep -q 'corrupt' "$WORK/inv4.err"; then
  printf 'FAIL %-16s exited nonzero but stderr does not name it corrupt: %s\n' inv4_corrupt_marker "$(cat "$WORK/inv4.err")"
  fail=$((fail + 1))
else
  printf 'ok   %-16s corrupt top-level marker exits nonzero ("%s")\n' inv4_corrupt_marker "$(cat "$WORK/inv4.err")"
fi

# ---- invariant 5: an `internal` function called from another partition is
# promoted to `define hidden`, and the caller's partition declares it without
# the `internal` keyword (a `declare internal` is not valid IR). -------------

printf '; mdk-module a\ndefine internal i64 @callee(i64 %%x) {\n  ret i64 %%x\n}\n; mdk-module program\ndefine i32 @mdk_program_main() {\n  %%r = call i64 @callee(i64 1)\n  ret i32 0\n}\n' > "$WORK/inv5.ll"
inv5_out="$WORK/inv5.out"; mkdir -p "$inv5_out"
inv5_info="$(pcg_partition "$WORK/inv5.ll" "$inv5_out" "" 2>"$WORK/inv5.err")"
inv5_rc=$?
if [ "$inv5_rc" -ne 0 ]; then
  printf 'FAIL %-16s internal-define fixture failed to partition: %s\n' inv5_internal_promote "$(cat "$WORK/inv5.err")"
  fail=$((fail + 1))
elif ! grep -qx 'define hidden i64 @callee(i64 %x) {' "$inv5_out/p0"; then
  printf 'FAIL %-16s p0 does not define @callee as hidden:\n%s\n' inv5_internal_promote "$(cat "$inv5_out/p0")"
  fail=$((fail + 1))
elif ! grep -qx 'declare i64 @callee(i64 %x)' "$inv5_out/p1"; then
  printf 'FAIL %-16s p1 lacks a plain declare of @callee:\n%s\n' inv5_internal_promote "$(cat "$inv5_out/p1")"
  fail=$((fail + 1))
else
  printf 'ok   %-16s internal define promoted to hidden, declared plainly across partitions (%s)\n' inv5_internal_promote "$inv5_info"
fi

# ---- a global is reached through an alias ------------------------------------

cat > "$WORK/alias.ll" <<'IR'
@pre_cell = external constant i64
; mdk-module a
@cell = private unnamed_addr constant { i64, i64 } { i64 1, i64 2 }
@counter = global i64 0
define i64 @own() {
  %v = load i64, ptr @cell
  ret i64 %v
}
; mdk-module b
define i64 @other() {
  %v = load i64, ptr @cell
  %w = load i64, ptr @counter
  %x = load i64, ptr @pre_cell
  ret i64 %v
}
; mdk-module program
@llvm.global_ctors = appending global [0 x { i32, ptr, ptr }] zeroinitializer
define i32 @mdk_program_main() {
  ret i32 0
}
IR
alias_out="$WORK/alias.out"; mkdir -p "$alias_out"
alias_miss=""
if ! pcg_partition "$WORK/alias.ll" "$alias_out" "" > /dev/null 2> "$WORK/alias.err"; then
  alias_miss="the fixture failed to partition: $(cat "$WORK/alias.err")"
else
  for want in \
    'p0:@cell.o = hidden unnamed_addr constant { i64, i64 } { i64 1, i64 2 }' \
    'p0:@cell = hidden unnamed_addr alias { i64, i64 }, ptr @cell.o' \
    'p0:@counter.o = hidden global i64 0' \
    'p0:@counter = alias i64, ptr @counter.o' \
    'p0:@pre_cell = external constant i64' \
    'p1:@cell = external hidden unnamed_addr constant { i64, i64 }' \
    'p1:@counter = external global i64' \
    'p1:@pre_cell = external constant i64' \
    'p2:@llvm.global_ctors = appending global [0 x { i32, ptr, ptr }] zeroinitializer'; do
    grep -qxF -- "${want#*:}" "$alias_out/${want%%:*}" || alias_miss="$alias_miss [${want%%:*} lacks: ${want#*:}]"
  done
  if grep -q '\.o' "$alias_out/p1" "$alias_out/p2"; then
    alias_miss="$alias_miss [a partition that does not define a global names its .o]"
  fi
fi
mkdir -p "$alias_out.off"
if ! (PCG_GLOBAL_ALIAS=0; pcg_partition "$WORK/alias.ll" "$alias_out.off" "" > /dev/null 2>> "$WORK/alias.err") \
    || ! grep -qxF '@cell = hidden unnamed_addr constant { i64, i64 } { i64 1, i64 2 }' "$alias_out.off/p0" \
    || ! grep -qxF '@counter = global i64 0' "$alias_out.off/p0" \
    || grep -q ' alias ' "$alias_out.off/p0"; then
  alias_miss="$alias_miss [with PCG_GLOBAL_ALIAS=0 a global is not left under its own name]"
fi
if [ -n "$alias_miss" ]; then
  printf 'FAIL %-16s %s\n' global_alias "$alias_miss"
  fail=$((fail + 1))
else
  printf 'ok   %-16s a global is defined as hidden .o behind an alias; others declare the alias\n' global_alias
fi

# ---- an always-inline function of `program` has a partition of its own -------

inline_ir() {
  cat <<EOF
; mdk-module a
define i64 @fa(i64 %x) {
  %r = call fastcc i64 @helper(i64 %x)
  ret i64 %r
}
; mdk-module program
define internal fastcc i64 @helper(i64 %x) alwaysinline {
  ret i64 %x
}
@table = private constant [1 x i64] [i64 $1]
define i32 @mdk_program_main() {
  %r = call fastcc i64 @helper(i64 0)
  ret i32 0
}
EOF
}
inline_a="$WORK/inline.a"; inline_b="$WORK/inline.b"; mkdir -p "$inline_a" "$inline_b"
inline_ir 1 > "$WORK/inline.a.ll"
inline_ir 2 > "$WORK/inline.b.ll"
inline_info="$(pcg_partition "$WORK/inline.a.ll" "$inline_a" "" 2> "$WORK/inline.err")"
inline_rc=$?
pcg_partition "$WORK/inline.b.ll" "$inline_b" "" > /dev/null 2>> "$WORK/inline.err" || inline_rc=1
if [ "$inline_rc" -ne 0 ] || [ "${inline_info%% *}" != 3 ]; then
  printf 'FAIL %-16s expected three partitions, got: %s %s\n' inline_apart "$inline_info" "$(cat "$WORK/inline.err")"
  fail=$((fail + 1))
elif ! grep -qx 'define hidden fastcc i64 @helper(i64 %x) alwaysinline {' "$inline_a/p1" \
    || [ "$(grep -c '^define \|^@' "$inline_a/p1")" != 1 ]; then
  printf 'FAIL %-16s p1 is not the helper alone:\n%s\n' inline_apart "$(cat "$inline_a/p1")"
  fail=$((fail + 1))
elif grep -q '^define [^{]*@helper(' "$inline_a/p0" "$inline_a/p2" \
    || ! grep -qx 'declare fastcc i64 @helper(i64 %x) alwaysinline' "$inline_a/p0" \
    || ! grep -qx 'declare fastcc i64 @helper(i64 %x) alwaysinline' "$inline_a/p2"; then
  printf 'FAIL %-16s the callers do not declare the helper, or one defines it\n' inline_apart
  fail=$((fail + 1))
elif ! cmp -s "$inline_a/p0" "$inline_b/p0" || ! cmp -s "$inline_a/p1" "$inline_b/p1" || cmp -s "$inline_a/p2" "$inline_b/p2"; then
  printf 'FAIL %-16s an edit to a table of program changed more or less than the program partition\n' inline_apart
  fail=$((fail + 1))
else
  printf 'ok   %-16s an always-inline function of program is apart from what program changes with\n' inline_apart
fi

# A function defined before the first marker is preamble, and so is what follows
# it: the second pass must not read the first pass's last scope there.
printf '%s\n' 'define linkonce_odr i64 @pre_fn() alwaysinline {' '  ret i64 1' '}' '%T = type { i64 }' \
  '; mdk-module a' 'define i64 @fa() {' '  ret i64 0' '}' \
  '; mdk-module program' 'define i32 @mdk_program_main() {' '  ret i32 0' '}' > "$WORK/predef.ll"
mkdir "$WORK/predef"
predef_info="$(pcg_partition "$WORK/predef.ll" "$WORK/predef" "" 2> "$WORK/predef.err")"
if [ "$predef_info" = "2 mod" ] \
    && grep -qx '%T = type { i64 }' "$WORK/predef/p0" && grep -qx '%T = type { i64 }' "$WORK/predef/p1" \
    && grep -q '^define linkonce_odr i64 @pre_fn() alwaysinline {' "$WORK/predef/p0" \
    && grep -q '^define linkonce_odr i64 @pre_fn() alwaysinline {' "$WORK/predef/p1"; then
  printf 'ok   %-16s a function of the preamble, and the lines after it, are in every partition\n' preamble_define
else
  printf 'FAIL %-16s a preamble function or the line after it is missing from a partition (%s %s)\n' preamble_define "$predef_info" "$(cat "$WORK/predef.err")"
  fail=$((fail + 1))
fi

# A single initializer can mention many globals. Their first-use order is
# part of the partition cache key, including when a name occurs twice.
mkdir "$WORK/reference-order"
cat > "$WORK/reference-order.ll" <<'IR'
; mdk-module library
@alpha = private constant i64 1
@beta.2 = private constant i64 2
@gamma-3 = private constant i64 3
; mdk-module program
@items = private constant [4 x ptr] [ptr @gamma-3, ptr @alpha, ptr @gamma-3, ptr @beta.2]
IR
printf '%s\n' '@gamma-3' '@alpha' '@beta.2' > "$WORK/reference-order.want"
if pcg_partition "$WORK/reference-order.ll" "$WORK/reference-order" "" >/dev/null &&
   awk '$2 == "=" && $3 == "external" {print $1}' "$WORK/reference-order/p1" > "$WORK/reference-order.got" &&
   cmp -s "$WORK/reference-order.want" "$WORK/reference-order.got"; then
  printf 'ok   %-16s references on one line retain first-use order\n' reference_order
else
  printf 'FAIL %-16s external declaration order changed\n' reference_order
  fail=$((fail + 1))
fi

# The bitcode cache is tested with a fake clang so a cache hit is observable
# without making this trust-anchor gate depend on LLVM being installed.
cache_ok=1
cache_test="$WORK/bitcode-cache-test"
mkdir -p "$cache_test/cache" "$cache_test/work"
cat > "$cache_test/fake-clang" <<'EOF'
#!/bin/sh
printf 'compile\n' >> "$PCG_TEST_LOG"
[ "${PCG_TEST_FAIL:-0}" = 0 ] || exit 1
while [ "$#" -gt 0 ]; do
  if [ "$1" = -o ]; then shift; output="$1"; fi
  shift
done
printf 'fake bitcode\n' > "$output"
EOF
chmod +x "$cache_test/fake-clang"
(
  cd "$cache_test/work" || exit 1
  # Extract the function under test, not a second implementation of the key.
  eval "$(sed -n '/^pcg_digest() {/,/^}/p' "$ROOT/test/build_native_medaka.sh")"
  eval "$(sed -n '/^pcg_key_text() {/,/^}/p' "$ROOT/test/build_native_medaka.sh")"
  eval "$(sed -n '/^pcg_cached_compile() {/,/^}/p' "$ROOT/test/build_native_medaka.sh")"
  eval "$(sed -n '/^pcg_evict_objects() {/,/^}/p' "$ROOT/test/build_native_medaka.sh")"
  hash_stream() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }
  CC="$cache_test/fake-clang"
  PCG_TEST_LOG="$cache_test/clang.log"; export PCG_TEST_LOG
  PCG_OBJECT_CACHE_DIR="$cache_test/cache"
  MACOSX_DEPLOYMENT_TARGET=; SDKROOT=; CCC_OVERRIDE_OPTIONS=
  FP_TOOLCHAIN=toolchain-a; PCG_TARGET=target-a; GC_SECTION_CFLAGS='-ffunction-sections -fdata-sections'
  : > "$PCG_TEST_LOG"
  printf 'first IR\n' > p0
  pcg_cached_compile p0 -O2 err || exit 1
  pcg_cached_compile p0 -O2 err || exit 1
  [ "$(wc -l < "$PCG_TEST_LOG" | tr -d ' ')" = 1 ] || exit 1
  MACOSX_DEPLOYMENT_TARGET=13.0
  pcg_cached_compile p0 -O2 err || exit 1
  [ "$(wc -l < "$PCG_TEST_LOG" | tr -d ' ')" = 2 ] || exit 1
  unset MACOSX_DEPLOYMENT_TARGET
  printf 'second IR\n' > p0
  pcg_cached_compile p0 -O2 err || exit 1
  pcg_cached_compile p0 -O1 err || exit 1
  FP_TOOLCHAIN=toolchain-b
  pcg_cached_compile p0 -O1 err || exit 1
  cp p0 p1
  pcg_cached_compile p1 -O1 err || exit 1
  GC_SECTION_CFLAGS='-ffunction-sections'
  pcg_cached_compile p1 -O1 err || exit 1
  [ "$(wc -l < "$PCG_TEST_LOG" | tr -d ' ')" = 7 ] || exit 1
  PCG_TARGET=target-b
  pcg_cached_compile p1 -O1 err || exit 1
  [ "$(wc -l < "$PCG_TEST_LOG" | tr -d ' ')" = 8 ] || exit 1
  # Corrupt every entry, so the current key must compile again.
  for entry in "$PCG_OBJECT_CACHE_DIR"/*.o; do printf 'corrupt' > "$entry"; done
  pcg_cached_compile p1 -O1 err || exit 1
  [ "$(wc -l < "$PCG_TEST_LOG" | tr -d ' ')" = 9 ] || exit 1
  printf 'failing IR\n' > p2
  PCG_TEST_FAIL=1; export PCG_TEST_FAIL
  if pcg_cached_compile p2 -O1 err; then exit 1; fi
  PCG_TEST_FAIL=0; export PCG_TEST_FAIL
  pcg_cached_compile p2 -O1 err || exit 1
  [ "$(wc -l < "$PCG_TEST_LOG" | tr -d ' ')" = 11 ] || exit 1
  PCG_OBJECT_CACHE_DIR=/dev/null/unavailable
  pcg_cached_compile p2 -O1 err || exit 1
  [ "$(wc -l < "$PCG_TEST_LOG" | tr -d ' ')" = 12 ] || exit 1
  PCG_OBJECT_CACHE_DIR="$cache_test/cache"
  hash_stream() { return 1; }
  printf 'hash failure IR\n' > p3
  pcg_cached_compile p3 -O1 err || exit 1
  pcg_cached_compile p3 -O1 err || exit 1
  [ "$(wc -l < "$PCG_TEST_LOG" | tr -d ' ')" = 14 ] || exit 1
  hash_stream() {
    data="$(cat)"
    case "$data" in partition-bitcode-v1*) return 1 ;; esac
    if command -v sha256sum >/dev/null 2>&1; then printf '%s' "$data" | sha256sum; else printf '%s' "$data" | shasum -a 256; fi
  }
  pcg_cached_compile p3 -O1 err || exit 1
  pcg_cached_compile p3 -O1 err || exit 1
  [ "$(wc -l < "$PCG_TEST_LOG" | tr -d ' ')" = 16 ] || exit 1
  PCG_OBJECT_CACHE_DIR="$cache_test/evict"
  PCG_OBJECT_CACHE_MAX=2
  mkdir -p "$PCG_OBJECT_CACHE_DIR"
  for item in a b c; do
    printf x > "$PCG_OBJECT_CACHE_DIR/$item.o"
    printf x > "$PCG_OBJECT_CACHE_DIR/$item.sha"
  done
  pcg_evict_objects
  [ "$(find "$PCG_OBJECT_CACHE_DIR" -name '*.o' | wc -l | tr -d ' ')" = 2 ] || exit 1
  [ "$(find "$PCG_OBJECT_CACHE_DIR" -name '*.sha' | wc -l | tr -d ' ')" = 2 ] || exit 1
  # The directory was counted a moment ago, so it is not counted again within the
  # hour, and is once the mark is older than that.
  for item in d e; do
    printf x > "$PCG_OBJECT_CACHE_DIR/$item.o"
    printf x > "$PCG_OBJECT_CACHE_DIR/$item.sha"
  done
  pcg_evict_objects
  [ "$(find "$PCG_OBJECT_CACHE_DIR" -name '*.o' | wc -l | tr -d ' ')" = 4 ] || exit 1
  touch -t 202001010000 "$PCG_OBJECT_CACHE_DIR/.counted"
  pcg_evict_objects
  [ "$(find "$PCG_OBJECT_CACHE_DIR" -name '*.o' | wc -l | tr -d ' ')" = 2 ] || exit 1
  [ "$(find "$PCG_OBJECT_CACHE_DIR" -name '*.sha' | wc -l | tr -d ' ')" = 2 ] || exit 1
) || cache_ok=0
if [ "$cache_ok" -eq 1 ]; then
  printf 'ok   %-16s hits, invalidation, corruption and fallback\n' bitcode_cache
else
  printf 'FAIL %-16s hit, invalidation, corruption or fallback\n' bitcode_cache
  fail=$((fail + 1))
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "all partition-stability cases and invariants held"
else
  echo "$fail check(s) FAILED"
fi
[ "$fail" -eq 0 ]
