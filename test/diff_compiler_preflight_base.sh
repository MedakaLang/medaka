#!/bin/sh
# shell-because: trust-anchor — circular: checks the machinery a native gate would run inside
# diff_compiler_preflight_base.sh — preflight must not blame other people's commits on you.
#
# THE BUG THIS PINS (#560)
# -----------------------
# `preflight.sh` derives the gate set from `git diff $BASE...HEAD`. It defaulted
# $BASE to LOCAL `main` — a ref that, in a worktree, is UNMAINTAINABLE: `main` is
# checked out in the primary tree, so `git checkout main` in an agent worktree
# fails outright and NOTHING an agent does can advance it. It sits at whatever the
# last `git pull` in the primary tree left.
#
# Three-dot ALREADY handles a base that has ADVANCED past the fork point (it diffs
# from the merge-base), so an "ahead" base is harmless. The failure is a base
# BEHIND the fork point: the merge-base drags back and every commit that landed in
# between is attributed to your branch. Measured on the real repo: a diff touching
# ONLY parser.mdk grew to 22 files, enrolled the wasm gates and the 2.5-min clang
# storm, then exited 2 having run NOTHING.
#
# ⚠️ The STEP-0 `git merge-base --is-ancestor <tip> HEAD && echo BASE_OK` assert
# every agent runs CANNOT catch this: it proves ANCESTRY, not FRESHNESS, and a
# stale `main` IS an ancestor. It passed, correctly, throughout the bug's life.
#
# WHY A SYNTHETIC REPO, AND WHY IT IS NOT A FAKE TEST
# ---------------------------------------------------
# The bug only exists in a specific git shape (local main BEHIND the branch's fork
# point). The ambient checkout is not reliably in that shape — and in CI it is a
# shallow merge ref with no `main` at all — so this builds the shape from scratch
# with `git init`. It depends on git and nothing else: no compiler, no oracle, no
# `./medaka`, ~0 CPU-s, so it runs anywhere and is parked in the cheapest shard.
#
# It is SELF-VALIDATING, which is the part that matters. A fixture is a claim about
# the BROKEN build, so only the broken build can check it — assertion 2 below
# re-runs the SAME repo against the STALE base and demands it still sees the
# phantom file. If the fixture ever stops encoding the bug (a git behaviour change,
# a botched edit), assertion 2 fails loudly rather than letting assertion 1 pass
# vacuously against a repo that no longer reproduces anything.
#
# Exit: 0 all assertions hold; 1 otherwise.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/test/lib_scratch.sh"

fails=0
fail() {
  echo "FAIL: $1"
  fails=$((fails + 1))
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mdk-pf-base.XXXXXX")" || {
  echo "FAIL: could not create scratch dir — refusing to skip."
  exit 1
}
trap 'rm -rf "$WORK"' EXIT INT TERM

# ── Build the shape ──────────────────────────────────────────────────────────
#
#   A ── B(origin/main)             A: base. B: ANOTHER agent's wasm_emit commit.
#   │      └── C(topic, HEAD)       C: OUR commit, parser.mdk only.
#   └── main                        main PINNED at A — as in a real worktree.
#
#   merge-base(main,        HEAD) = A  -> diff = {wasm_emit.mdk, parser.mdk}  WRONG
#   merge-base(origin/main, HEAD) = B  -> diff = {parser.mdk}                 RIGHT
setup() {
  cd "$WORK" || return 1
  git init -q . || return 1
  # `git init -b` needs git 2.28+; symbolic-ref works on every version and on both
  # platforms (the dual-platform invariant: this must run on the macOS box too).
  git symbolic-ref HEAD refs/heads/main || return 1
  git config user.email preflight@test.invalid || return 1
  git config user.name preflight || return 1
  git config commit.gpgsign false || return 1

  mkdir -p test compiler/frontend compiler/backend || return 1
  echo base >compiler/frontend/parser.mdk
  echo base >compiler/backend/wasm_emit.mdk
  # The script under test, committed in the BASE commit so it is not itself part of
  # any diff below.
  cp "$ROOT/test/preflight.sh" "$ROOT/test/lib_scratch.sh" "$ROOT/test/gate_native_rows.sh" test/ || return 1

  git add test compiler || return 1
  git commit -qm A || return 1
  a="$(git rev-parse HEAD)"
  git update-ref refs/remotes/origin/main "$a" || return 1

  # Another agent lands a backend commit. origin/main advances; main cannot.
  echo other-agent >>compiler/backend/wasm_emit.mdk
  git add compiler/backend/wasm_emit.mdk || return 1
  git commit -qm B || return 1
  b="$(git rev-parse HEAD)"
  git update-ref refs/remotes/origin/main "$b" || return 1
  git update-ref refs/heads/main "$a" || return 1

  # Our branch, correctly forked from the CURRENT origin/main.
  git checkout -q -b topic "$b" || return 1
  echo ours >>compiler/frontend/parser.mdk
  git add compiler/frontend/parser.mdk || return 1
  git commit -qm C || return 1
}

setup || {
  echo "FAIL: could not build the synthetic repo — refusing to report green on a setup that did not run."
  exit 1
}

# Extract preflight's "changed vs X" block: the indented lines after the banner, up
# to the blank line that ends it. preflight then FAILS in this repo (its map points
# at real gate scripts that a synthetic tree does not have) — irrelevant and
# deliberately not asserted on; the file list is printed before that and is the
# whole contract under test. The emptiness guards below are what keep that from
# becoming a silent pass.
changed_for() {
  PREFLIGHT_DRY=1 sh test/preflight.sh ${1:+"$1"} 2>&1 |
    awk '/^── changed vs /{inblk=1; next} inblk && /^  /{print $1} inblk && /^$/{exit}'
}

# ── 1. DEFAULT base: must see OUR file and ONLY our file ─────────────────────
fresh="$(changed_for)"
if [ -z "$fresh" ]; then
  fail "default base produced an EMPTY file list — preflight changed shape; this gate is no longer testing anything."
else
  echo "$fresh" | grep -qx 'compiler/frontend/parser.mdk' ||
    fail "default base did not report our own changed file (compiler/frontend/parser.mdk). Got: $(echo "$fresh" | tr '\n' ' ')"
  if echo "$fresh" | grep -qx 'compiler/backend/wasm_emit.mdk'; then
    fail "#560 REGRESSION: default base attributed ANOTHER agent's commit (compiler/backend/wasm_emit.mdk) to this branch. It would enrol the wasm/backend gates for a diff that never touched them."
  fi
fi

# ── 2. The fixture must actually reproduce the bug (self-validation) ─────────
# Same repo, STALE base. This MUST still see the phantom file: it is the proof that
# assertion 1 passed because the fix works, not because the shape is wrong.
stale="$(changed_for main)"
if [ -z "$stale" ]; then
  fail "stale base produced an EMPTY file list — cannot confirm this fixture still encodes #560."
else
  echo "$stale" | grep -qx 'compiler/backend/wasm_emit.mdk' ||
    fail "the synthetic repo NO LONGER REPRODUCES #560 (stale base 'main' did not pick up the phantom wasm_emit.mdk), so assertion 1 above proves nothing. Fix the fixture, do not delete this check."
fi

# ── 3. A stale EXPLICIT base must be LABELLED, not silently believed ─────────
PREFLIGHT_DRY=1 sh test/preflight.sh main 2>&1 | grep -q 'BEHIND' ||
  fail "a base behind the fork point produced NO staleness warning — the contaminated list would read as plausible."

# ── 4. An unresolvable base must FAIL, never silent-green ────────────────────
# `git diff <bad-ref>...HEAD 2>/dev/null` fails silently, leaving an empty diff and
# "nothing to do", exit 0 — a green over real committed work.
# NB: unpiped on purpose. `cmd | head; echo $?` reads the LAST stage's status, so a
# pipe here would silently assert nothing.
if PREFLIGHT_DRY=1 sh test/preflight.sh definitely-no-such-ref >/dev/null 2>&1; then
  fail "an unresolvable base exited 0 — a green that tested nothing over committed work."
fi

# ── 5. A shared native-gate helper must derive every declared consumer ───────
printf 'test/compiler_cli_test_support.mdk\n' > "$WORK/helper_changed.txt"
helper_out="$(
  cd "$ROOT" || exit 1
  PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1
)"
for helper_gate in \
  effect_builtin_param_domain_test.mdk \
  effect_param_domain_test.mdk \
  effect_product_domain_test.mdk \
  effect_set_domain_test.mdk
do
  printf '%s\n' "$helper_out" | grep -q "^  GATE      test/$helper_gate$" ||
    fail "shared native-gate helper did not derive test/$helper_gate"
done
printf '%s\n' "$helper_out" | grep -q '^  UNMAPPED  test/compiler_cli_test_support.mdk$' &&
  fail "shared native-gate helper is still reported UNMAPPED"

# ── 6. Deleting a shared helper must still derive its surviving consumers ───
# Add a native row whose importer names an absent helper. This is the post-delete
# shape: the changed path no longer exists, while the consumer still does.
cp "$ROOT/Makefile" "$WORK/Makefile" ||
  fail "could not copy Makefile for deleted-helper fixture"
cp "$ROOT/test/gates.toml" "$WORK/test/gates.toml" ||
  fail "could not copy gate registry for deleted-helper fixture"
cp "$ROOT"/test/*.sh "$WORK/test/" ||
  fail "could not copy shell gates for deleted-helper fixture"
# Native rows resolve only when their run file exists, and preflight always adds
# the tree-wide diff_compiler_source_bytes, which is a native gate-test.
cp "$ROOT"/test/*_test.mdk "$WORK/test/" ||
  fail "could not copy native gate-tests for deleted-helper fixture"
cat >> "$WORK/test/gates.toml" <<'EOF'
[[gate]]
name = "native_consumer"
kind = "native"
run = "test/native_consumer_test.mdk"
EOF
cat > "$WORK/test/native_consumer_test.mdk" <<'EOF'
import removed_test_support.{fixture}

test "consumer" = fixture
EOF
printf 'test/removed_test_support.mdk\n' > "$WORK/helper_deleted.txt"
deleted_helper_out="$(
  cd "$WORK" || exit 1
  PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/helper_deleted.txt" sh test/preflight.sh 2>&1
))"
printf '%s\n' "$deleted_helper_out" | grep -q '^  GATE      test/native_consumer_test.mdk$' ||
  fail "deleted shared native-gate helper did not derive its surviving consumer. Got: $(printf '%s' "$deleted_helper_out" | tr '\n' ' ')"
printf '%s\n' "$deleted_helper_out" | grep -q '^  UNMAPPED  test/removed_test_support.mdk$' &&
  fail "deleted shared native-gate helper is reported UNMAPPED despite a surviving consumer"

# Each extracted module inherits the selector of its owning stage.
for pair in \
  'lex_token lexer' \
  'lex_scan lexer' \
  'lex_literal lexer' \
  'lex_layout lexer' \
  'parse_engine parser' \
  'parse_positions parser' \
  'parse_result parser' \
  'name_scope resolve'
do
  set -- $pair
  printf 'compiler/frontend/%s.mdk\n' "$1" > "$WORK/helper_changed.txt"
  extracted_out="$(cd "$ROOT" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1)"
  printf 'compiler/frontend/%s.mdk\n' "$2" > "$WORK/helper_changed.txt"
  owner_out="$(cd "$ROOT" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1)"
  extracted_gates="$(printf '%s\n' "$extracted_out" | grep '^  GATE ')"
  owner_gates="$(printf '%s\n' "$owner_out" | grep '^  GATE ')"
  [ -n "$extracted_gates" ] || fail "$1 selector has no gates"
  printf '%s\n' "$owner_gates" > "$WORK/owner_gates.txt"
  while IFS= read -r gate; do
    case "$gate" in *diff_interface_onoff.sh) continue ;; esac
    printf '%s\n' "$extracted_gates" | grep -Fxq "$gate" ||
      fail "$1 selector lacks $gate from $2"
  done < "$WORK/owner_gates.txt"
  printf '%s\n' "$extracted_out" | grep -q "^  UNMAPPED  compiler/frontend/$1.mdk$" &&
    fail "$1 is reported UNMAPPED"
done

# In-language paths are derived from every argv target, including descendants
# of directory targets. Profiles and engine flags belong to each recipe.
{
  for name in runtime_abi_test extern_source_test private_mangle_test symbol_origins_test prelude_elab_test prelude_decls_test; do
    printf 'compiler/types/%s.mdk\n' "$name"
  done
  printf '%s\n' \
    compiler/backend/extern_requirements_test.mdk \
    compiler/backend/wasm_demand_test.mdk \
    compiler/backend/llvm_emit_tail_call_test.mdk \
    compiler/frontend/desugar_test.mdk \
    unknown_component/unmapped.mdk
} > "$WORK/inlang_changed.txt"
inlang_out="$(cd "$ROOT" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/inlang_changed.txt" sh test/preflight.sh 2>&1)"
for name in runtime_abi_test extern_source_test private_mangle_test symbol_origins_test prelude_elab_test prelude_decls_test; do
  printf '%s\n' "$inlang_out" | grep -Fxq "  INLANG    ./medaka test compiler/types/$name.mdk" ||
    fail "directory target did not select compiler/types/$name.mdk"
done
for name in extern_requirements_test wasm_demand_test; do
  printf '%s\n' "$inlang_out" | grep -Fxq "  INLANG    ./medaka test --native compiler/backend/$name.mdk" ||
    fail "multi-target native recipe did not select $name"
done
for command in \
  '  INLANG    ./medaka test --native compiler/backend/llvm_emit_tail_call_test.mdk' \
  '  INLANG    MEDAKA_TEST_CLANG_OPT=-O2 ./medaka test --native compiler/backend/llvm_emit_tail_call_test.mdk' \
  '  INLANG    ./medaka test --engines vm,native compiler/frontend/desugar_test.mdk' \
  '  UNMAPPED  unknown_component/unmapped.mdk'
do
  printf '%s\n' "$inlang_out" | grep -Fxq "$command" ||
    fail "preflight lost expected selection: $command"
done

# A directory recipe's flags must follow the selected descendant as well.
mkdir -p "$WORK/test/preflight_probe_dir/nested"
printf 'main = 1\n' > "$WORK/test/preflight_probe_dir/nested/probe.mdk"
awk '
  /^# inlang-steps: end/ {
    print "inlang-preflight-probe:"
    print "\t./medaka test --engines eval,native test/preflight_probe_dir"
  }
  { print }
' "$WORK/Makefile" > "$WORK/Makefile.new" && mv "$WORK/Makefile.new" "$WORK/Makefile"
printf 'test/preflight_probe_dir/nested/probe.mdk\n' > "$WORK/inlang_changed.txt"
dir_out="$(cd "$WORK" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/inlang_changed.txt" sh test/preflight.sh 2>&1)"
printf '%s\n' "$dir_out" | grep -Fxq '  INLANG    ./medaka test --engines eval,native test/preflight_probe_dir/nested/probe.mdk' ||
  fail "directory recipe did not carry its engine flags to the descendant"
cp "$WORK/Makefile" "$WORK/inlang_valid_makefile"

# A new recipe option must be understood before it can be used for narrowing.
sed 's|--engines eval,native test/preflight_probe_dir|--unknown-option test/preflight_probe_dir|' \
  "$WORK/Makefile" > "$WORK/Makefile.new" && mv "$WORK/Makefile.new" "$WORK/Makefile"
if (cd "$WORK" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/inlang_changed.txt" sh test/preflight.sh >/dev/null 2>&1); then
  fail "unknown in-language recipe option silently narrowed preflight"
fi

# Quoted targets are not plain recipe words and must not become literal paths.
sed 's|--unknown-option test/preflight_probe_dir|--native "test/preflight_probe_dir"|' \
  "$WORK/Makefile" > "$WORK/Makefile.new" && mv "$WORK/Makefile.new" "$WORK/Makefile"
if (cd "$WORK" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/inlang_changed.txt" sh test/preflight.sh >/dev/null 2>&1); then
  fail "quoted in-language target silently narrowed preflight"
fi

# A rewritten target must resolve to the same path the Makefile names, and JSON
# cannot be split into individual file runs without changing its validity.
for bad in \
  './test/preflight_probe_dir' \
  'test/preflight_probe_dir/' \
  'test//preflight_probe_dir' \
  'test/../test/preflight_probe_dir' \
  '/test/preflight_probe_dir'
do
  sed "s|--engines eval,native test/preflight_probe_dir|--native $bad|" \
    "$WORK/inlang_valid_makefile" > "$WORK/Makefile"
  if (cd "$WORK" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/inlang_changed.txt" sh test/preflight.sh >/dev/null 2>&1); then
    fail "noncanonical in-language target was accepted: $bad"
  fi
done
sed 's|--engines eval,native test/preflight_probe_dir|--json test/preflight_probe_dir|' \
  "$WORK/inlang_valid_makefile" > "$WORK/Makefile"
if (cd "$WORK" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/inlang_changed.txt" sh test/preflight.sh >/dev/null 2>&1); then
  fail "in-language JSON recipe silently narrowed preflight"
fi

# ── A deleted declaration's rows in other files (test/removed_names.sh) ──────────
#
# `goneFn`, `GoneCtor` and `value` are deleted; `movedFn` moves to another module.
NAMES="$WORK/names"
mkdir -p "$NAMES/test" "$NAMES/compiler/types" "$NAMES/docs/spec" || exit 1
cp "$ROOT/test/removed_names.sh" "$ROOT/test/lib_scratch.sh" "$NAMES/test/"
cat > "$NAMES/compiler/types/a.mdk" <<'EOF'
goneFn : Int -> Int
goneFn x = x

export
movedFn : Int
movedFn = 1

value : Int
value = 2

data Route
  = KeptCtor
  | GoneCtor Int
EOF
printf 'goneFn\tDecl\t1/14\nmovedFn\tDecl\t1/14\nvalue\tDecl\t1/14\n' > "$NAMES/test/catch_all_census.ledger"
printf '# goneFn is discussed here\nneed GoneCtor\nthe value of it\n' > "$NAMES/test/typecheck_compiler_source.sh"
printf 'See `goneFn`, `movedFn` and `value`.\nA goneFn in prose.\n' > "$NAMES/AGENTS.md"
names_out="$(
  cd "$NAMES" && git init -q . && git config user.email p@test.invalid && git config user.name p &&
    git config commit.gpgsign false && git add . && git commit -qm base || exit 1
  printf 'data Route = KeptCtor\n' > compiler/types/a.mdk
  printf 'movedFn : Int\nmovedFn = 1\n' > compiler/types/b.mdk
  git add . && git commit -qm delete && sh test/removed_names.sh HEAD~1
)" || fail "removed_names.sh failed on the synthetic repo"
names_got="$(printf '%s\n' "$names_out" | sed -n 's/^  STALE     \([^:]*:[0-9]*\):.*/\1/p' | tr '\n' ' ')"
[ "$names_got" = "test/typecheck_compiler_source.sh:2 test/catch_all_census.ledger:1 test/catch_all_census.ledger:3 AGENTS.md:1 " ] ||
  fail "removed_names.sh named '$names_got', not the four lines that name a deleted declaration"

# ── Selections that were once missing, from the rows of test/gates.toml ───────────
while read -r changed gate; do
  printf '%s\n' "$changed" > "$WORK/helper_changed.txt"
  (cd "$ROOT" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1) |
    grep -Eq "^  (GATE|NIGHTLY) +$gate\$" || fail "a change to $changed does not name $gate"
done <<'EOF'
compiler/types/tc_solve.mdk test/diff_compiler_lint_baseline.sh
compiler/types/tc_solve.mdk test/typecheck_compiler_source.sh
test/typecheck_compiler_source.sh test/typecheck_compiler_source.sh
compiler/types/tc_solve.mdk test/check_agent_doc_symbols.sh
stdlib/list.mdk test/check_agent_doc_symbols.sh
compiler/tools/test_cmd.mdk test/diff_native_cli.sh
test/diff_compiler_fmt_write_safety_test.mdk test/diff_compiler_gate_registry.sh
compiler/entries/profile_modules_main.mdk test/diff_compiler_stage_ir_scaling.sh
compiler/frontend/resolve.mdk test/diff_compiler_stage_ir_scaling.sh
EOF

# ── A fixture directory only an in-language test reads ────────────────────────────
#
# No gate reads it, but `make test` does, so a change runs that test and does not
# widen to the whole suite. A directory nothing reads still widens.
# preflight finds a gate's fixture directories in its text, and this file is a gate,
# so it spells neither directory whole.
bound="test/exec_bound_$(printf fixtures)"
unread="test/unread_$(printf fixtures)"
printf '%s\n' "$bound/reach.mdk" > "$WORK/helper_changed.txt"
fixture_out="$(cd "$ROOT" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1)"
printf '%s\n' "$fixture_out" | grep -Fxq '  INLANG    ./medaka test --native test/exec_bound_test.mdk' ||
  fail "a change to $bound does not run the in-language test that reads it"
printf '%s\n' "$fixture_out" | grep -Eq '^  (FULL|UNMAPPED) ' &&
  fail "a change to $bound still widens to the whole suite"
# CI runs `make test` for such a directory only when the workflow's own list of paths
# names it, so the list must hold each one.
for dir in "$ROOT"/test/*fixtures*/; do
  dir="${dir%/}"
  printf 'test/%s/x\n' "${dir##*/}"
done > "$WORK/helper_changed.txt"
gateless="$(cd "$ROOT" && PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1 |
  sed -n 's/^preflight: \(test[^ ]*\) → no gate; .*/\1/p')"
[ -n "$gateless" ] || fail "no fixture directory is read by an in-language test alone"
for dir in $gateless; do
  grep -Fq "$dir/*" "$ROOT/.github/workflows/ci.yml" ||
    fail "ci.yml's detect job does not run the in-language tests for a change to $dir"
done

cp "$WORK/inlang_valid_makefile" "$WORK/Makefile"
mkdir -p "$WORK/$unread"
printf 'main = 1\n' > "$WORK/$unread/a.mdk"
printf '%s\n' "$unread/a.mdk" > "$WORK/helper_changed.txt"
(cd "$WORK" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1) |
  grep -Fxq "  FULL      no-consumer:$unread" ||
  fail "a fixture directory nothing reads did not widen to the whole suite"

# ── Declining the whole suite does not decline the in-language tests silently ────
declined() {
  (cd "$ROOT" || exit 1; env -u PREFLIGHT_SKIP_INLANG "$@" PREFLIGHT_NO_FULL=1 \
    PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1)
}
printf 'stdlib/list.mdk\ncompiler/types/repr_test.mdk\n' > "$WORK/helper_changed.txt"
if declined_out="$(declined)"; then
  fail "PREFLIGHT_NO_FULL=1 exits 0 with in-language tests of the diff not run"
fi
printf '%s\n' "$declined_out" | grep -Eq '^  NOT RUN: inlang \([1-9][0-9]* entries\)$' ||
  fail "PREFLIGHT_NO_FULL=1 does not say which in-language tests it left out"
declined PREFLIGHT_SKIP_INLANG=1 >/dev/null ||
  fail "PREFLIGHT_SKIP_INLANG=1 does not decline the in-language tests"
printf 'compiler/entries/lex_main.mdk\n' > "$WORK/helper_changed.txt"
declined >/dev/null || fail "PREFLIGHT_NO_FULL=1 fails for a diff with no in-language test"

# ── A path a row names selects that row's gate ──────────────────────────────────
#
# A gate's manifest and its own script select it without widening the run. Under a
# blast-radius path, whose catch-all is the diff_compiler_* gates, the gates of
# another name that list the file are selected as well.
dry_run_of() {
  printf '%s\n' "$@" > "$WORK/helper_changed.txt"
  (cd "$ROOT" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1)
}
selects() {
  printf '%s\n' "$1" | grep -Fqx "  GATE      $2" || fail "$3 does not select $2"
}
named_out="$(dry_run_of test/rejection_parity_fixtures.txt test/wasm/diff_gzip.sh)"
selects "$named_out" test/diff_compiler_rejection_parity.sh "its manifest"
selects "$named_out" test/wasm/diff_gzip.sh "its own script"
if printf '%s\n' "$named_out" | grep -Eq '^  (UNMAPPED|FULL) '; then
  fail "a gate's manifest or script widens the run to the full suite"
fi
selects "$(dry_run_of compiler/types/typecheck.mdk)" \
  test/diff_compiler_error_quality_baseline_test.mdk "a typechecker edit"
blast_out="$(dry_run_of compiler/support/manifest.mdk stdlib/toml.mdk docs/ops/LINT-RULES.md)"
selects "$blast_out" test/target_fixtures_test.mdk "compiler/support/manifest.mdk"
selects "$blast_out" test/cross_project_deps_test.mdk "compiler/support/manifest.mdk"
selects "$blast_out" test/stdlib_wasm_suite_test.mdk "stdlib/toml.mdk"
printf '%s\n' "$blast_out" | grep -q '^  INLANG .* compiler/tools/lint_test\.mdk$' ||
  fail "an edit of docs/ops/LINT-RULES.md does not select the test that compares it with the registry"

# ── PREFLIGHT_INLANG_ONLY: the tests that reach the diff, and no gate ─────────────
inlang_dry() {
  printf '%s\n' "$1" > "$WORK/helper_changed.txt"
  (cd "$ROOT" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_INLANG_ONLY=1 PREFLIGHT_INLANG_MAX="$2" \
    PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1)
}
in_out="$(inlang_dry compiler/driver/loader.mdk 1000)"
for test in compiler/driver/loader_test.mdk compiler/tools/test_pins_report_test.mdk; do
  printf '%s\n' "$in_out" | grep -Fxq "  INLANG    ./medaka test $test" ||
    fail "an edit of the loader does not select $test, which imports it at some distance"
done
[ "$(printf '%s\n' "$in_out" | grep '^  GATE ')" = "  GATE      arch_boundaries" ] ||
  fail "the in-language mode names another gate than arch_boundaries for a compiler edit"
in_out="$(inlang_dry compiler/driver/loader.mdk 1)"
[ "$(printf '%s\n' "$in_out" | grep -c '^  INLANG ')" -eq 1 ] &&
  printf '%s\n' "$in_out" | grep -q '^  NOT RUN: [1-9][0-9]* more .* PREFLIGHT_INLANG_MAX=1;' ||
  fail "PREFLIGHT_INLANG_MAX=1 does not stop at one importer, or does not say what it left out"
inlang_dry compiler/support/manifest.mdk 1000 |
  grep -Fxq '  INLANG    ./medaka test --native test/compiler_module_roster_test.mdk' ||
  fail "an edit of a module the doctest roster names does not select the roster"
in_out="$(inlang_dry compiler/types/repr_test.mdk 0)"
printf '%s\n' "$in_out" | grep -Fxq '  INLANG    ./medaka test compiler/types/repr_test.mdk' ||
  fail "the in-language mode's limit left out a changed test"
printf '%s\n' "$in_out" | grep -q '^  GATE ' &&
  fail "the in-language mode runs arch_boundaries for a test module alone"

# The run itself, on a stub binary that does with a test file what the file says.
INRUN="$WORK/inrun"
mkdir -p "$INRUN/test" "$INRUN/stdlib"
cp "$ROOT/test/preflight.sh" "$ROOT/test/lib_scratch.sh" "$ROOT/test/gate_native_rows.sh" "$INRUN/test/"
cat > "$INRUN/medaka" <<'EOF'
#!/bin/sh
[ "$1" = test ] || exit 0
shift
for f in "$@"; do . "./$f"; echo "$f: 1/1 passed"; done
EOF
chmod +x "$INRUN/medaka"
printf '# inlang-steps: begin\ninlang-a:\n\t./medaka test a.txt b.txt\n# inlang-steps: end\n' > "$INRUN/Makefile"
printf 'a.txt\nb.txt\n' > "$WORK/helper_changed.txt"
git -C "$INRUN" init -q .
# inlang_run WANT_EXIT WANT_LINE LABEL B: what b.txt says is B.
inlang_run() {
  printf '%s\n' "$4" > "$INRUN/b.txt"
  : > "$INRUN/a.txt"
  _got="$(cd "$INRUN" && PREFLIGHT_INLANG_ONLY=1 PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1)"
  _rc=$?
  [ "$_rc" -eq "$1" ] && printf '%s\n' "$_got" | grep -Fqx "$2" || fail "in-language mode, $3: exit $_rc: $_got"
}
inlang_run 0 "b.txt: 1/1 passed" "two green files" ':'
inlang_run 1 "why" "a red file" 'echo why; exit 1'
inlang_run 1 "a.txt: 1/1 passed" "a command that is killed" 'kill -9 $PPID; exit 1'

# ── The record of a pass, and whose red a red gate is ────────────────────────────
#
#   F(origin/main) ── H(HEAD)       both_red is red at F and H, mine at H alone.
#
# The build and the oracles are stubs; run_gates.sh is the real one.
PASSES="$WORK/passes"
passes_setup() {
  mkdir -p "$PASSES/test" && cd "$PASSES" || return 1
  git init -q . || return 1
  git symbolic-ref HEAD refs/heads/main || return 1
  git config user.email preflight@test.invalid || return 1
  git config user.name preflight || return 1
  git config commit.gpgsign false || return 1
  cp "$ROOT/test/preflight.sh" "$ROOT/test/gate_vs_base.sh" "$ROOT/test/run_gates.sh" "$ROOT/test/lib_scratch.sh" \
    "$ROOT/test/lib_stale_warning.sh" "$ROOT/test/gate_native_rows.sh" test/ || return 1
  printf 'medaka:\n\t@touch built\n# inlang-steps: begin\n# inlang-steps: end\n' > Makefile
  printf 'built\n' > .gitignore
  printf '#!/bin/sh\nexit 0\n' > test/build_oracles.sh
  for g in watched both_red mine; do
    printf '[[gate]]\nname = "%s"\nrun = "test/%s.sh"\ntiers = ["merge"]\nsources = ["%s.txt"]\n' "$g" "$g" "$g"
  done > test/gates.toml
  cd test || return 1
  printf '#!/bin/sh\ngrep -q good "$(dirname "$0")/../watched.txt"\n' > watched.sh
  printf '#!/bin/sh\nexit 1\n' > both_red.sh
  printf '#!/bin/sh\n[ ! -f "$(dirname "$0")/../mine.txt" ]\n' > mine.sh
  printf '#!/bin/sh\necho "build the oracle first"; exit 2\n' > no_oracle.sh
  printf '#!/bin/sh\ntouch "%s/slow"; sleep 60\n' "$WORK" > slow.sh
  cd .. || return 1
  echo good > watched.txt
  git add . && git commit -qm F || return 1
  git update-ref refs/remotes/origin/main HEAD || return 1
  echo still good >> watched.txt
  git commit -qam H || return 1
}
passes_setup || {
  echo "FAIL: could not build the repo for the pass and base cases, so they did not run."
  exit 1
}
record="$PASSES/.git/preflight-ok/$(git -C "$PASSES" rev-parse HEAD)"
PREFLIGHT_DRY=1 sh test/preflight.sh >/dev/null 2>&1
[ ! -f "$record" ] || fail "a dry run recorded a pass"
echo '# edit' >> Makefile
sh test/preflight.sh >/dev/null 2>&1 || fail "preflight is red on the synthetic green branch"
[ ! -f "$record" ] || fail "a pass over an edited tree was recorded for its commit"
git checkout -q -- Makefile
sh test/preflight.sh HEAD >/dev/null 2>&1
[ ! -f "$record" ] || fail "a run over less than the branch's diff recorded a pass"
sh test/preflight.sh >/dev/null 2>&1
[ -f "$record" ] || fail "a green preflight left no record for scripts/pr.sh land"
echo bad > watched.txt
touch mine.txt
(cd test && printf '#!/bin/sh\nexit 1\n' > fresh.sh)
git add . && git commit -qm red
record="$PASSES/.git/preflight-ok/$(git rev-parse HEAD)"
sh test/preflight.sh >/dev/null 2>&1 && fail "preflight is green on the synthetic red branch"
[ ! -f "$record" ] || fail "a red preflight recorded a pass"

# vs_base WANT_EXIT WANT_VERDICTS GATE...
vs_base() {
  _want="$1"; _lines="$2"; shift 2
  _before="$(git status --porcelain --ignored; git rev-parse HEAD)"
  _got="$(sh test/preflight.sh --vs-base "$@" 2>"$WORK/vs_err")"
  _rc=$?
  _said="$(printf '%s\n' "$_got" | sed -n 's/^vs-base: \([A-Z]* [a-z_]*\)$/\1/p' | tr '\n' ',')"
  [ "$_rc $_said" = "$_want $_lines" ] ||
    fail "--vs-base $*: exit and verdicts '$_rc $_said', should be '$_want $_lines': $_got $(cat "$WORK/vs_err")"
  [ "$_before" = "$(git status --porcelain --ignored; git rev-parse HEAD)" ] || fail "--vs-base $* touched the caller's tree"
  [ "$(git worktree list | wc -l)" -eq 1 ] || fail "--vs-base $* left its worktree"
}
rm -f built
vs_base 0 "BASE both_red," both_red
vs_base 1 "BASE both_red,OURS mine,OURS fresh," both_red mine fresh
vs_base 1 "OURS watched," --base origin/main watched
vs_base 2 "UNKNOWN no_oracle," no_oracle
vs_base 2 "" no_such_gate
vs_base 2 "" --base no-such-ref mine
# A signal to the script alone ends the gate it is running and removes the worktree.
scratch="$WORK/vs_scratch"
mkdir "$scratch"
TMPDIR="$scratch" sh test/preflight.sh --vs-base slow >/dev/null 2>&1 &
vs_pid=$!
tries=0
until [ -f "$WORK/slow" ] || [ "$tries" -ge 60 ]; do sleep 1; tries=$((tries + 1)); done
[ -f "$WORK/slow" ] || fail "--vs-base did not start the slow gate"
kill -TERM "$vs_pid"
wait "$vs_pid"
[ $? -eq 143 ] || fail "--vs-base under SIGTERM does not exit 143"
[ "$(git worktree list | wc -l)" -eq 1 ] && ! ls "$scratch"/medaka-vs-base.* >/dev/null 2>&1 ||
  fail "--vs-base under SIGTERM left its worktree"
cd "$WORK" || exit 1

# ── The denominator counts native gates as well as scripts ───────────────────────
printf 'stdlib/list.mdk\n' > "$WORK/helper_changed.txt"
count_line="$(cd "$ROOT" || exit 1; PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$WORK/helper_changed.txt" sh test/preflight.sh 2>&1 | sed -n 's/^── would run \([0-9]*\) of \([0-9]*\) gate(s).*/\1 \2/p')"
[ -n "$count_line" ] && [ "${count_line% *}" -gt 0 ] && [ "${count_line% *}" -le "${count_line#* }" ] ||
  fail "a blast-radius diff counts more gates run than exist, or none: '$count_line'"

# ── One run of `make test` shows every red step ─────────────────────────────────
#
# Make stops a recipe at its first failing line, so a step of two commands hides
# the second one's red; `-k` keeps the other steps running after one fails.
two_line_steps="$(awk '
  /^# inlang-steps: begin/ { inside=1; next }
  /^# inlang-steps: end/ { exit }
  inside && /^inlang-[^ :]*:/ { step=$1; n=0 }
  inside && /^\t/ { if (++n == 2) print step }
' "$ROOT/Makefile")"
[ -z "$two_line_steps" ] ||
  fail "in-language step(s) of more than one command, whose later reds a first red hides: $two_line_steps"
mkdir -p "$WORK/two_reds"
awk '
  /^# inlang-steps: begin/ {
    print; skip=1
    print "inlang-red-one:\n\t@echo red-one-ran; false\n"
    print "inlang-red-two:\n\t@echo red-two-ran; false\n"
  }
  /^# inlang-steps: end/ { skip=0 }
  !skip { print }
' "$ROOT/Makefile" > "$WORK/two_reds/Makefile"
: > "$WORK/two_reds/medaka"
if (cd "$WORK/two_reds" || exit 1; MAKEFLAGS='' make -o medaka test INLANG_JOBS=1 INLANG_SHARD='' INLANG_SOLO=inlang-red-one > two_reds.log 2>&1); then
  fail "make test is green with two failing in-language steps"
fi
for red in red-one-ran red-two-ran; do
  grep -Fxq "$red" "$WORK/two_reds/two_reds.log" ||
    fail "one failing in-language step hid another: make test did not reach $red"
done

# ── Whose sources are main's (test/lib/builder_share.sh) ─────────────────────────
#
# The build script asks the same kind of question of a tree as preflight does:
# which commit of origin/main it stands on. Here the answer decides whether the
# tree's `medaka` is stored as the builder other trees take, so every case below
# that must be refused is a tree whose compiler the merge queue never tested.
#
#   M0 ── M1 ── M2(origin/main)     first-parent line: M0, M1, M2
#          \    /
#           S ─┘                    S: a commit that reached main inside a branch
. "$ROOT/test/lib/builder_share.sh"
SHARE="$WORK/share"
share_setup() {
  mkdir -p "$SHARE" && cd "$SHARE" || return 1
  git init -q . || return 1
  git symbolic-ref HEAD refs/heads/main || return 1
  git config user.email preflight@test.invalid || return 1
  git config user.name preflight || return 1
  git config commit.gpgsign false || return 1
  mkdir -p compiler stdlib runtime docs || return 1
  echo m0 >compiler/a.mdk; echo m0 >stdlib/core.mdk; echo m0 >runtime/rt.c; echo m0 >docs/x.md
  printf 'runtime/out/\n' >.gitignore
  git add . && git commit -qm M0 || return 1
  echo m1 >>compiler/a.mdk
  git commit -qam M1 || return 1
  m1="$(git rev-parse HEAD)"
  git checkout -q -b side || return 1
  echo s >>stdlib/core.mdk
  git commit -qam S || return 1
  side="$(git rev-parse HEAD)"
  git checkout -q main || return 1
  git merge -q --no-ff -m M2 side || return 1
  m2="$(git rev-parse HEAD)"
  git update-ref refs/remotes/origin/main "$m2" || return 1
}
share_setup || {
  echo "FAIL: could not build the repo for the builder cases, so they did not run."
  exit 1
}
# share_case WANT LABEL: builder_sources_on_main on $SHARE answers WANT (yes or no).
share_case() {
  if builder_sources_on_main "$SHARE"; then _got=yes; else _got=no; fi
  [ "$_got" = "$1" ] || fail "builder sources: $2: answered $_got, should be $1"
}
share_at() { git -C "$SHARE" checkout -q --detach "$1" && git -C "$SHARE" clean -qfdx; }

share_at "$m2"; share_case yes "a checkout of origin/main"
share_at "$m1"; share_case yes "a checkout of an earlier commit of main"
echo note >>"$SHARE/docs/x.md"; share_case yes "an edit outside compiler, stdlib and runtime"
git -C "$SHARE" commit -qam docs; share_case yes "a branch commit that touches none of the three"
mkdir -p "$SHARE/runtime/out"; echo o >"$SHARE/runtime/out/built.o"; share_case yes "an ignored build output under runtime"
echo edit >>"$SHARE/compiler/a.mdk"; share_case no "an uncommitted compiler edit"
git -C "$SHARE" checkout -q -- compiler/a.mdk; share_case yes "that edit reverted"
echo new >"$SHARE/stdlib/new.mdk"; share_case no "a new untracked stdlib file"
rm -f "$SHARE/stdlib/new.mdk"
echo edit >>"$SHARE/runtime/rt.c"; git -C "$SHARE" commit -qam rt; share_case no "a committed runtime edit on a branch"
share_at "$side"; share_case no "a commit that reached main only inside a merged branch"
share_at "$m2"; git -C "$SHARE" update-ref -d refs/remotes/origin/main; share_case no "a repository with no origin/main"
cd "$WORK" || exit 1

# ── Whose builder a tree may take (builder_kin, test/lib/builder_share.sh) ────────
#
# A tree with no builder takes the one of a worktree on its own line of work. Every
# case below that must be refused is a builder that would compile a tree whose work
# it is no part of, or one that cannot compile it in one stage.
#
#   M0 ── M1 ── M2(origin/main)      G1: a branch that has merged
#          \    / ├── W1 ── W2       the branch the asking tree is on
#           G1 ─┘  └── S1            another branch
KIN="$WORK/kin"
kin_setup() {
  mkdir -p "$KIN/repo" && cd "$KIN/repo" || return 1
  git init -q . || return 1
  git symbolic-ref HEAD refs/heads/main || return 1
  git config user.email preflight@test.invalid || return 1
  git config user.name preflight || return 1
  git config commit.gpgsign false || return 1
  echo m0 >a.txt && git add . && git commit -qm M0 || return 1
  echo m1 >>a.txt && git commit -qam M1 || return 1
  k_m1="$(git rev-parse HEAD)"
  git checkout -q -b merged || return 1
  echo g1 >g.txt && git add . && git commit -qm G1 || return 1
  k_g1="$(git rev-parse HEAD)"
  git checkout -q main || return 1
  git merge -q --no-ff -m M2 merged || return 1
  k_m2="$(git rev-parse HEAD)"
  git update-ref refs/remotes/origin/main "$k_m2" || return 1
  git checkout -q -b work || return 1
  echo w1 >>a.txt && git commit -qam W1 || return 1
  k_w1="$(git rev-parse HEAD)"
  echo w2 >>a.txt && git commit -qam W2 || return 1
  k_w2="$(git rev-parse HEAD)"
  git checkout -q -b side "$k_m2" || return 1
  echo s1 >b.txt && git add . && git commit -qm S1 || return 1
  k_s1="$(git rev-parse HEAD)"
  git checkout -q --detach "$k_m2" || return 1
  git worktree add -q --detach "$KIN/asks" "$k_w2" || return 1
  git worktree add -q --detach "$KIN/p" "$k_w2" || return 1
  git worktree add -q --detach "$KIN/q" "$k_w1" || return 1
}
kin_setup || {
  echo "FAIL: could not build the repo for the kin cases, so they did not run."
  exit 1
}
kin_none() { rm -rf "${KIN:?}/${1:?}/.medaka"; }
# kin_builder TREE GENERATION CODEGEN [SOURCES]: give TREE a builder with those stamps.
# SOURCES `main` writes the stamp the build script writes, with the builder's digest;
# any other text is written as it is.
kin_builder() {
  kin_none "$1"
  mkdir -p "$KIN/$1/.medaka/builder" "$KIN/$1/.medaka/package" || return 1
  printf '#!/bin/sh\n# MEDAKA_EMITTER_MODE %s\n' "$1" >"$KIN/$1/.medaka/builder/medaka_emitter" && chmod +x "$KIN/$1/.medaka/builder/medaka_emitter"
  printf '%s\n' "$2" >"$KIN/$1/.medaka/builder/generation"
  printf '%s\n' "$3" >"$KIN/$1/.medaka/builder/codegen.srcstamp"
  echo be >"$KIN/$1/.medaka/builder/backend.srcstamp"
  echo "package of $1" >"$KIN/$1/.medaka/package/package.o"
  case "${4:-}" in
    '') ;;
    main) printf 'main %s\n' "$(builder_digest "$KIN/$1/.medaka/builder/medaka_emitter")" >"$KIN/$1/.medaka/builder/sources" ;;
    *) printf '%s\n' "$4" >"$KIN/$1/.medaka/builder/sources" ;;
  esac
}
kin_at() { git -C "$KIN/$1" checkout -q --detach "$2"; }
# kin_case WANT LABEL: builder_kin for $KIN/asks, generation 5, code generator cg,
# prints the tree named WANT (p or q), or nothing when WANT is none.
kin_case() {
  _kc="$(builder_kin "$KIN/asks" 5 cg)"
  _kc_rc=$?
  case "$1" in
    none) [ -z "$_kc" ] && [ "$_kc_rc" != 0 ] || fail "builder kin: $2: answered '$_kc', should be none" ;;
    *) [ -n "$_kc" ] && [ "$_kc_rc" = 0 ] && [ "$_kc" -ef "$KIN/$1" ] || fail "builder kin: $2: answered '$_kc', should be $1" ;;
  esac
}

kin_case none "no worktree has a builder"
kin_builder p 5 cg; kin_case p "a worktree at the same branch commit"
kin_builder asks 5 cg; kin_none p; kin_case none "the asking tree's own builder is not an answer"
kin_none asks
kin_builder p 4 cg; kin_case none "a builder of another generation"
kin_builder p 5 other; kin_case none "a builder with another code generator"
kin_builder p 5 cg; rm -f "$KIN/p/.medaka/package/package.o"; kin_case none "a builder with no kept package"
kin_builder p 5 cg; rm -f "$KIN/p/.medaka/builder/backend.srcstamp"; kin_case none "a builder with no stamp of its passes"
kin_builder p 5 cg; chmod -x "$KIN/p/.medaka/builder/medaka_emitter"; kin_case none "a builder that is not executable"
kin_none p
kin_builder q 5 cg; kin_case q "a worktree at an earlier commit of the branch"
kin_builder p 5 cg; kin_case p "the nearer of two worktrees on the branch"
kin_at q "$k_w2"; kin_builder q 5 cg main; kin_case q "of two equally near, the one whose builder is of main's sources"
kin_builder p 5 cg "main 0000"; kin_case q "a main stamp that speaks of another binary is no main stamp"
kin_at asks "$k_m2"; kin_at p "$k_m2"; kin_at q "$k_m2"; kin_builder p 5 cg "main 0000"; kin_builder q 5 cg main
kin_case q "on main, a tree with a stale stamp does not hide one with a good stamp"
kin_at asks "$k_w2"; kin_at p "$k_w2"
kin_at q "$k_w1"; kin_none p; kin_none q
kin_at asks "$k_w1"; kin_at p "$k_w2"; kin_builder p 5 cg; kin_case p "a worktree at a later commit of the branch"
kin_none p
kin_at asks "$k_w2"; kin_at p "$k_s1"; kin_builder p 5 cg; kin_case none "a worktree on another branch"
kin_at p "$k_m1"; kin_builder p 5 cg; kin_case none "a worktree at a commit of main, its builder of its own edits"
kin_builder p 5 cg main; kin_case p "a worktree at a commit of main, its builder of main's sources"
kin_at p "$k_g1"; kin_builder p 5 cg; kin_case none "a worktree left at a commit of a branch that has merged"
kin_builder p 5 cg main; kin_case p "that worktree with a builder of main's sources"
kin_at asks "$k_m2"; kin_builder p 5 cg; kin_case none "the asking tree on main, a worktree left on a merged branch"
kin_at p "$k_m2"; kin_builder p 5 cg; kin_case none "two trees at one commit of main, a builder of one's own edits"
kin_builder p 5 cg main; kin_case p "two trees at one commit of main, a builder of main's sources"
kin_at p "$k_w1"; kin_builder p 5 cg; kin_case none "the asking tree on main, the other on a branch off it"
kin_at asks "$k_w2"; kin_at p "$k_w2"; kin_builder p 5 cg
git -C "$KIN/repo" update-ref refs/remotes/origin/main "$k_m1"
git -C "$KIN/repo" update-ref refs/remotes/other/main "$k_w2"; kin_case none "a commit that is in another remote's main"
git -C "$KIN/repo" update-ref -d refs/remotes/other/main
git -C "$KIN/repo" update-ref refs/remotes/team/fork/main "$k_w2"; kin_case none "a commit that is in the main of a remote with a slash in its name"
git -C "$KIN/repo" update-ref -d refs/remotes/team/fork/main
git -C "$KIN/repo" update-ref -d refs/remotes/origin/main; kin_case none "a repository with no origin/main"
git -C "$KIN/repo" update-ref refs/remotes/origin/main "$k_m2"

# The take (builder_from_kin, test/build_native_medaka.sh) judges what it copies
# again, because the tree it was pointed at may have built or moved in between. Here
# it is pointed at $KIN/p whatever state that tree is in.
eval "$(sed -n '/^builder_from_kin() {/,/^}/p' "$ROOT/test/build_native_medaka.sh")"
# take_case WANT LABEL: the take by $KIN/asks succeeds (yes) or is refused (no).
take_case() {
  _tc="$(
    ROOT="$KIN/asks"
    BUILDER_GENERATION=5
    FP_CODEGEN=cg
    BUILDER_DIR="$ROOT/.medaka/builder"
    BUILDER="$BUILDER_DIR/medaka_emitter"
    BUILDER_STAMP="$BUILDER_DIR/codegen.srcstamp"
    BUILDER_BACKEND_STAMP="$BUILDER_DIR/backend.srcstamp"
    BUILDER_GENERATION_STAMP="$BUILDER_DIR/generation"
    BUILDER_SOURCES_STAMP="$BUILDER_DIR/sources"
    BUILDER_UNTRIED="$BUILDER_DIR/untried"
    PKG_KEEP_DIR="$ROOT/.medaka/package"
    PKG_KEEP_RUNTIME="$PKG_KEEP_DIR/runtime"
    BASE_RECORD_DIR="$ROOT/.medaka/base-record"
    builder_kin() { printf '%s\n' "$KIN/p"; }
    mkdir -p "$BUILDER_DIR"
    if builder_from_kin; then echo yes; else echo no; fi
  )"
  [ "$_tc" = "$1" ] || fail "builder take: $2: answered $_tc, should be $1"
}
took() { cat "$KIN/asks/.medaka/$1" 2>/dev/null; }

kin_none asks; kin_at asks "$k_w2"; kin_at p "$k_w2"
kin_builder p 5 cg; echo k >"$KIN/p/.medaka/package/key"; echo r >"$KIN/p/.medaka/package/runtime"
mkdir -p "$KIN/p/.medaka/base-record"; echo rec >"$KIN/p/.medaka/base-record/base-1.rec"; echo ll >"$KIN/p/.medaka/base-record/base-1.ll"
take_case yes "a builder of the same branch commit"
cmp -s "$KIN/asks/.medaka/builder/medaka_emitter" "$KIN/p/.medaka/builder/medaka_emitter" || fail "builder take: the builder is not the other tree's"
[ "$(took builder/codegen.srcstamp)/$(took builder/generation)/$(took builder/backend.srcstamp)" = "cg/5/be" ] || fail "builder take: the stamps are not the other tree's"
[ "$(took package/package.o)/$(took package/key)/$(took package/runtime)" = "package of p/k/r" ] || fail "builder take: the package or its key is not the other tree's"
[ "$(took base-record/base-1.rec)/$(took base-record/base-1.ll)" = "rec/ll" ] || fail "builder take: the pair is not the other tree's"
[ ! -e "$KIN/asks/.medaka/builder/sources" ] || fail "builder take: a builder of a tree's own edits was stamped main"
kin_none asks; kin_builder p 5 cg "main 0000"; take_case yes "a branch builder beside a main stamp that speaks of another binary"
[ ! -e "$KIN/asks/.medaka/builder/sources" ] || fail "builder take: a main stamp of another binary was carried over"
kin_none asks; kin_builder p 5 other; take_case no "a builder whose stamp names another code generator"
[ ! -e "$KIN/asks/.medaka/builder/medaka_emitter" ] || fail "builder take: a refused builder was installed"
kin_builder p 4 cg; take_case no "a builder of another generation"
kin_builder p 5 cg; rm -f "$KIN/p/.medaka/builder/backend.srcstamp"; take_case no "a builder with no stamp of its passes"
kin_builder p 5 cg; printf '#!/bin/sh\n' >"$KIN/p/.medaka/builder/medaka_emitter"; take_case no "a file that is no medaka"
kin_at p "$k_s1"; kin_builder p 5 cg; take_case no "a tree that moved to another branch"
kin_at p "$k_m1"; kin_builder p 5 cg; take_case no "a tree at a commit of main, its builder of its own edits"
kin_builder p 5 cg; printf 'main\n' >"$KIN/p/.medaka/builder/sources"; take_case no "a main stamp with no digest"
kin_builder p 5 cg "main 0000"; take_case no "a main stamp that speaks of another binary"
kin_builder asks 5 other; take_case no "a refusal"
grep -q "MEDAKA_EMITTER_MODE asks" "$KIN/asks/.medaka/builder/medaka_emitter" 2>/dev/null || fail "builder take: a refused take replaced the asking tree's own builder"
kin_none asks; kin_builder p 5 cg main; take_case yes "a tree at a commit of main, its builder of main's sources"
[ "$(took builder/sources)" = "$(cat "$KIN/p/.medaka/builder/sources")" ] || fail "builder take: a builder of main's sources lost its stamp"
cd "$WORK" || exit 1

# ── The stored builder a tree takes when none has its code generator ─────────────
#
# builder_stored_other (test/lib/builder_share.sh) picks the entry and builder_take
# (test/build_native_medaka.sh) installs it. What matters in the install is what the
# stamps say afterwards: a builder of another code generator must not read as one of
# this tree's, or its binary would stand with no comparison of the stdlib package.
STORE="$WORK/builder-store"
mkdir -p "$STORE" || exit 1
# stored KEY MINUTE: an entry with a builder, a package and its key, last used at MINUTE.
stored() {
  rm -rf "$STORE/in" && mkdir -p "$STORE/in" || return 1
  printf '#!/bin/sh\n# MEDAKA_EMITTER_MODE %s\n' "$1" >"$STORE/in/medaka_emitter"
  echo "package of $1" >"$STORE/in/package.o"
  echo "key of $1" >"$STORE/in/key"
  echo rec >"$STORE/in/base-0a.rec"; echo ll >"$STORE/in/base-0a.ll"
  ( cd "$STORE/in" && tar -cf "$STORE/$1.bin" medaka_emitter package.o key base-0a.rec base-0a.ll ) || return 1
  echo sum >"$STORE/$1.sha"
  touch -t "2020010100$2" "$STORE/$1.bin" "$STORE/$1.sha"
  rm -rf "$STORE/in"
}
# other_case WANT LABEL: the entry chosen for code generator cg, link tail, generation 5.
other_case() {
  _oc="$(builder_stored_other "$STORE" builder-g5- tail cg)" || _oc=none
  [ "$_oc" = "$1" ] || fail "stored builder: $2: chose $_oc, should be $1"
}
other_case none "an empty store"
builder_stored_other "$WORK/no-such-store" builder-g5- tail cg >/dev/null && fail "stored builder: a store that is not there gave one"
stored builder-g5-cg-tail 30
other_case none "this code generator's alone"
stored builder-g4-old-tail 40; stored builder-g5-linked-otherwise 41; stored builder-g50-x-tail 42; stored cli-g5-x-tail 43
other_case none "another generation, another link and another kind of entry"
stored builder-g5-a-tail 10; stored builder-g5-b-tail 20
other_case builder-g5-b-tail "two of other code generators"
touch -t 202001010050 "$STORE/builder-g5-a-tail.bin"
other_case builder-g5-a-tail "the older one, used since"
rm -f "$STORE/builder-g5-a-tail.bin"; echo left >"$STORE/builder-g5-a-tail.sha"
other_case builder-g5-b-tail "a digest whose entry is gone"

eval "$(sed -n '/^builder_take() {/,/^}/p; /^builder_take_last() {/,/^}/p; /^builder_main_stamp() {/,/^}/p' "$ROOT/test/build_native_medaka.sh")"
# store_take WHAT [KEEPS]: in a tree with no builder whose code generator is cg, run
# WHAT (a call of one of the two) and print what the tree holds afterwards. With
# KEEPS the tree has a package of its own, under a key.
store_take() {
  rm -rf "$STORE/tree"
  if [ -n "${2:-}" ]; then
    mkdir -p "$STORE/tree/.medaka/package"
    echo "package of the tree" >"$STORE/tree/.medaka/package/package.o"
    echo "key of the tree" >"$STORE/tree/.medaka/package/key"
    echo "rt-of-tree" >"$STORE/tree/.medaka/package/runtime"
    mkdir -p "$STORE/tree/.medaka/builder"
  fi
  (
    ROOT="$STORE/tree"
    CACHE_DIR="$STORE"
    BUILDER_GENERATION=5
    BUILDER_TAIL=tail
    FP_CODEGEN=cg
    FP_BACKEND=be-of-tree
    FP_RUNTIME=rt-of-tree
    BUILDER_DIR="$ROOT/.medaka/builder"
    BUILDER="$BUILDER_DIR/medaka_emitter"
    BUILDER_STAMP="$BUILDER_DIR/codegen.srcstamp"
    BUILDER_BACKEND_STAMP="$BUILDER_DIR/backend.srcstamp"
    BUILDER_GENERATION_STAMP="$BUILDER_DIR/generation"
    BUILDER_SOURCES_STAMP="$BUILDER_DIR/sources"
    BUILDER_UNTRIED="$BUILDER_DIR/untried"
    PKG_KEEP_DIR="$ROOT/.medaka/package"
    PKG_KEEP_RUNTIME="$PKG_KEEP_DIR/runtime"
    BASE_RECORD_DIR="$ROOT/.medaka/base-record"
    cache_tag() { printf '%s' "$1"; }
    cache_get() { [ -f "$CACHE_DIR/$1.bin" ] && cp "$CACHE_DIR/$1.bin" "$2"; }
    mkdir -p "$BUILDER_DIR"
    # A marker an earlier builder left says nothing of the one that replaces it.
    case "${2:-}" in *untried*) : > "$BUILDER_UNTRIED" ;; esac
    if eval "$1"; then _st=took; else _st=refused; fi
    _st_untried=no
    [ ! -f "$BUILDER_UNTRIED" ] || _st_untried=yes
    _st_main=no
    [ ! -s "$BUILDER_SOURCES_STAMP" ] || [ "$(cat "$BUILDER_SOURCES_STAMP")" != "main $(builder_digest "$BUILDER")" ] || _st_main=yes
    printf '%s codegen=%s backend=%s generation=%s main=%s untried=%s package=%s key=%s runtime=%s pair=%s by=%s\n' "$_st" \
      "$(cat "$BUILDER_STAMP" 2>/dev/null)" "$(cat "$BUILDER_BACKEND_STAMP" 2>/dev/null)" \
      "$(cat "$BUILDER_GENERATION_STAMP" 2>/dev/null)" "$_st_main" "$_st_untried" "$(cat "$PKG_KEEP_DIR/package.o" 2>/dev/null)" \
      "$(cat "$PKG_KEEP_DIR/key" 2>/dev/null)" \
      "$(cat "$PKG_KEEP_RUNTIME" 2>/dev/null)" "$(cat "$BASE_RECORD_DIR/base-0a.rec" 2>/dev/null)" \
      "$(sed -n 's/^# MEDAKA_EMITTER_MODE //p' "$BUILDER" 2>/dev/null)"
  )
}
_own="$(store_take 'builder_take builder-g5-cg-tail cg')"
[ "$_own" = "took codegen=cg backend=be-of-tree generation=5 main=yes untried=no package=package of builder-g5-cg-tail key=key of builder-g5-cg-tail runtime=rt-of-tree pair=rec by=builder-g5-cg-tail" ] \
  || fail "stored builder: this code generator's was installed as: $_own"
_own="$(store_take 'builder_take builder-g5-cg-tail cg' keeps-untried)"
[ "$_own" = "took codegen=cg backend=be-of-tree generation=5 main=yes untried=no package=package of the tree key=key of the tree runtime=rt-of-tree pair=rec by=builder-g5-cg-tail" ] \
  || fail "stored builder: this code generator's, in a tree with a package, was installed as: $_own"
# A package of another runtime ABI goes, so that the builder brings its own.
eval "$(sed -n '/^drop_foreign_package() {/,/^}/p' "$ROOT/test/build_native_medaka.sh")"
# abi_case WANT TEXT LABEL: whether a kept package that holds TEXT stays under ABI 5.
abi_case() {
  PKG_KEEP_DIR="$STORE/abi"; PKG_KEEP_RUNTIME="$PKG_KEEP_DIR/runtime"; ABI_VERSION=5
  BUILDER="$PKG_KEEP_DIR/builder"
  mkdir -p "$PKG_KEEP_DIR"
  printf '%s\n' "$2" >"$PKG_KEEP_DIR/package.o"; echo k >"$PKG_KEEP_DIR/key"; echo r >"$PKG_KEEP_RUNTIME"; echo b >"$BUILDER"
  drop_foreign_package >/dev/null
  _ab="$(ls "$PKG_KEEP_DIR" | tr '\n' ' ')"
  [ "$_ab" = "$1" ] || fail "kept package: $3: left '$_ab', should be '$1'"
}
abi_case "builder key package.o runtime " "x mdk_runtime_abi_5 y" "this tree's ABI"
abi_case "" "x mdk_runtime_abi_4 y" "an earlier ABI"
abi_case "" "x mdk_runtime_abi_55 y" "an ABI this one is a prefix of"
# The entry's key is of the sources it was stored from, which are not this tree's.
_last="$(store_take builder_take_last)"
[ "$_last" = "took codegen=b backend= generation=5 main=yes untried=yes package=package of builder-g5-b-tail key= runtime= pair=rec by=builder-g5-b-tail" ] \
  || fail "stored builder: another code generator's was installed as: $_last"
# A package the tree keeps under a key was never compared with this builder's.
_last="$(store_take builder_take_last keeps)"
[ "$_last" = "took codegen=b backend= generation=5 main=yes untried=yes package=package of the tree key= runtime= pair=rec by=builder-g5-b-tail" ] \
  || fail "stored builder: another code generator's, in a tree with a package under a key, was installed as: $_last"
_off="$(MEDAKA_BUILDER_LAST=0 store_take builder_take_last)"
[ "$_off" = "refused codegen= backend= generation= main=no untried=no package= key= runtime= pair= by=" ] \
  || fail "stored builder: MEDAKA_BUILDER_LAST=0 left: $_off"
rm -f "$STORE/builder-g5-b-tail.bin"
_none="$(store_take builder_take_last)"
[ "$_none" = "refused codegen= backend= generation= main=no untried=no package= key= runtime= pair= by=" ] \
  || fail "stored builder: a store with this code generator's alone left: $_none"
# An entry that is not a builder and a package installs nothing.
echo damaged >"$STORE/builder-g5-c-tail.bin"; echo sum >"$STORE/builder-g5-c-tail.sha"
_bad="$(store_take builder_take_last)"
[ "$_bad" = "refused codegen= backend= generation= main=no untried=no package= key= runtime= pair= by=" ] \
  || fail "stored builder: a damaged entry left: $_bad"

# ── When the stdlib's interface files are left alone (test/lib/interface_stamp.sh) ──
#
# A build that skips the write vouches for files it did not make. Every case that
# must take the write is a state in which the files may differ from what this
# binary would write: a binary made another way, other sources, a file gone, added
# or rewritten. A binary is named by what made it (the maker), so one linked again
# from the same sources, which differs in the commit and the date it carries, takes
# no write.
. "$ROOT/test/lib/emitter_fingerprint.sh"
. "$ROOT/test/lib/interface_stamp.sh"
IFACE="$WORK/iface"
mkdir -p "$IFACE/stdlib/crypto" || exit 1
IMAKER=maker-one
for _m in core list crypto/sha256; do
  echo source >"$IFACE/stdlib/$_m.mdk"
  for _x in mdki mdke mdkd; do echo "$_m" >"$IFACE/stdlib/$_m.$_x"; done
done
# A written file takes the clock's time, and two writes within one tick of it share a
# time, so the files and the stamp are dated apart and every later write is newer.
iface_settle() {
  find "$IFACE/stdlib" -exec touch -t 202001010000 {} + || return 1
  iface_stamp "$IFACE/stamp" "$IFACE/stdlib" "$IMAKER" "$1" || return 1
  touch -t 202001010001 "$IFACE/stamp"
}
# iface_case WANT LABEL [SOURCES]: iface_fresh answers WANT (skip or write).
iface_case() {
  if iface_fresh "$IFACE/stamp" "$IFACE/stdlib" "$IMAKER" "${3-sources-one}"; then _got=skip; else _got=write; fi
  [ "$_got" = "$1" ] || fail "interface stamp: $2: answered $_got, should be $1"
}
if [ "$HASH_KIND" = cksum ]; then
  iface_settle sources-one; iface_case write "no strong digest on this machine"
else
  rm -f "$IFACE/stamp"; iface_case write "no stamp"
  iface_settle sources-one || fail "interface stamp: could not write the stamp"
  iface_case skip "the files as a binary so made left them"
  iface_case write "other sources" sources-two
  iface_case write "a binary whose sources moved" ""
  IMAKER=maker-two; iface_case write "a binary made another way"
  IMAKER=; iface_case write "a binary with no maker"
  IMAKER=maker-one; iface_case skip "the first maker back"
  rm -f "$IFACE/stdlib/list.mdki"; iface_case write "a file deleted"
  iface_settle sources-one; iface_case skip "stamped again without it"
  echo list >"$IFACE/stdlib/list.mdki"; iface_case write "a file added"
  iface_settle sources-one
  echo edited >"$IFACE/stdlib/crypto/sha256.mdke"; iface_case write "a file rewritten in a nested directory"
  iface_settle sources-one
  echo cfg >"$IFACE/stdlib/medaka.toml"; iface_case write "a new file that is not an interface file"
  iface_settle sources-one
  : >"$IFACE/stamp"; iface_case write "an empty stamp"
  rm -f "$IFACE/stamp"; IMAKER=; iface_settle sources-one
  IMAKER=maker-one; iface_case write "no stamp is left for a binary with no maker"
fi

# ── A binary's set of interface files, kept in the build cache ─────────────────────
#
# A set that is restored stands for a write that did not run, so a restore must
# leave the bytes the binary wrote, and must be refused for a binary made another
# way, other sources, or an entry that is not whole.
ICACHE="$WORK/iface-cache"
# iface_sums DIR: the interface files below DIR and their contents, in one line each.
iface_sums() {
  ( cd "$1" && find . -type f \( -name '*.mdki' -o -name '*.mdke' -o -name '*.mdkd' \) -print | LC_ALL=C sort \
      | while IFS= read -r _f; do printf '%s %s\n' "$_f" "$(hash_stream < "$_f" | cut -d' ' -f1)"; done )
}
for _m in core list crypto/sha256; do
  for _x in mdki mdke mdkd; do echo "$_m as maker-one writes it" >"$IFACE/stdlib/$_m.$_x"; done
done
if [ "$HASH_KIND" = cksum ]; then
  [ -z "$(iface_key "$ICACHE" maker-one sources-one)" ] || fail "interface cache: a key under the cksum floor"
else
  _k1="$(iface_key "$ICACHE" maker-one sources-one)"
  [ -n "$_k1" ] || fail "interface cache: no key for a maker and its sources"
  [ -z "$(iface_key "" maker-one sources-one)" ] || fail "interface cache: a key with no cache"
  [ -z "$(iface_key "$ICACHE" maker-one "")" ] || fail "interface cache: a key for a binary whose sources moved"
  [ -z "$(iface_key "$ICACHE" "" sources-one)" ] || fail "interface cache: a key for a binary with no maker"
  [ "$(iface_key "$ICACHE" maker-one sources-two)" != "$_k1" ] || fail "interface cache: other sources, the same key"
  iface_restore "$ICACHE" "$_k1" "$IFACE/stdlib" && fail "interface cache: a set restored before any was kept"
  iface_restore "$ICACHE" "" "$IFACE/stdlib" && fail "interface cache: a set restored under no key"
  _wrote="$(iface_sums "$IFACE/stdlib")"
  iface_store "$ICACHE" "$_k1" "$IFACE/stdlib" 3
  [ -f "$ICACHE/$_k1.tgz" ] && [ -f "$ICACHE/$_k1.tgz.sha" ] || fail "interface cache: the set was not kept"
  # A binary made another way writes other files over them; the first one's set comes back whole.
  _k2="$(iface_key "$ICACHE" maker-two sources-one)"
  [ "$_k2" != "$_k1" ] || fail "interface cache: another maker, the same key"
  iface_restore "$ICACHE" "$_k2" "$IFACE/stdlib" && fail "interface cache: a binary made another way took the first one's set"
  for _m in core list crypto/sha256; do
    for _x in mdki mdke mdkd; do echo "$_m as maker-two writes it" >"$IFACE/stdlib/$_m.$_x"; done
  done
  rm -f "$IFACE/stdlib/list.mdke"
  iface_restore "$ICACHE" "$(iface_key "$ICACHE" maker-one sources-one)" "$IFACE/stdlib" \
    || fail "interface cache: the kept set was not restored"
  [ "$(iface_sums "$IFACE/stdlib")" = "$_wrote" ] || fail "interface cache: the restored files are not the ones kept"
  [ "$(cat "$IFACE/stdlib/core.mdk")" = source ] || fail "interface cache: a restore touched a source file"
  # An entry whose bytes are not the ones its digest names is a miss, and is dropped.
  echo damage >>"$ICACHE/$_k1.tgz"
  iface_restore "$ICACHE" "$_k1" "$IFACE/stdlib" && fail "interface cache: a damaged set was restored"
  [ ! -f "$ICACHE/$_k1.tgz" ] || fail "interface cache: a damaged set was left in the cache"
  # Storing keeps the sets used last.
  for _n in 1 2 3 4 5; do
    iface_store "$ICACHE" "iface-n$_n" "$IFACE/stdlib" 3
    touch -t "20200101000$_n" "$ICACHE/iface-n$_n.tgz"
  done
  iface_store "$ICACHE" "iface-n6" "$IFACE/stdlib" 3
  _kept="$(cd "$ICACHE" && ls iface-*.tgz | LC_ALL=C sort | tr '\n' ' ')"
  [ "$_kept" = "iface-n4.tgz iface-n5.tgz iface-n6.tgz " ] || fail "interface cache: kept '$_kept', should be the three used last"
  [ ! -f "$ICACHE/iface-n1.tgz.sha" ] || fail "interface cache: a dropped set left its digest"
fi

if [ "$fails" -ne 0 ]; then
  echo "diff_compiler_preflight_base: $fails assertion(s) FAILED"
  exit 1
fi
echo "diff_compiler_preflight_base: PASS (base selection, frontend selector parity, whose sources are main's, which stored builder a tree takes, when the interface files are left alone, a kept set of them, the in-language mode, the record of a pass, and --vs-base)"
