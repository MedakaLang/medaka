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

# ── When the stdlib's interface files are left alone (test/lib/interface_stamp.sh) ──
#
# A build that skips the write vouches for files it did not make. Every case that
# must take the write is a state in which the files may differ from what this
# binary would write: another binary, other sources, a file gone, added or rewritten.
. "$ROOT/test/lib/emitter_fingerprint.sh"
. "$ROOT/test/lib/interface_stamp.sh"
IFACE="$WORK/iface"
mkdir -p "$IFACE/stdlib/crypto" || exit 1
echo binary-one >"$IFACE/medaka"
for _m in core list crypto/sha256; do
  echo source >"$IFACE/stdlib/$_m.mdk"
  for _x in mdki mdke mdkd; do echo "$_m" >"$IFACE/stdlib/$_m.$_x"; done
done
# A written file takes the clock's time, and two writes within one tick of it share a
# time, so the files and the stamp are dated apart and every later write is newer.
iface_settle() {
  find "$IFACE/stdlib" -exec touch -t 202001010000 {} + || return 1
  iface_stamp "$IFACE/stamp" "$IFACE/stdlib" "$IFACE/medaka" "$1" || return 1
  touch -t 202001010001 "$IFACE/stamp"
}
# iface_case WANT LABEL [SOURCES]: iface_fresh answers WANT (skip or write).
iface_case() {
  if iface_fresh "$IFACE/stamp" "$IFACE/stdlib" "$IFACE/medaka" "${3-sources-one}"; then _got=skip; else _got=write; fi
  [ "$_got" = "$1" ] || fail "interface stamp: $2: answered $_got, should be $1"
}
if [ "$HASH_KIND" = cksum ]; then
  iface_settle sources-one; iface_case write "no strong digest on this machine"
else
  rm -f "$IFACE/stamp"; iface_case write "no stamp"
  iface_settle sources-one || fail "interface stamp: could not write the stamp"
  iface_case skip "the files as the same binary left them"
  iface_case write "other sources" sources-two
  iface_case write "a binary whose sources moved" ""
  echo binary-two >"$IFACE/medaka"; iface_case write "another binary"
  echo binary-one >"$IFACE/medaka"; iface_case skip "the first binary back"
  rm -f "$IFACE/stdlib/list.mdki"; iface_case write "a file deleted"
  iface_settle sources-one; iface_case skip "stamped again without it"
  echo list >"$IFACE/stdlib/list.mdki"; iface_case write "a file added"
  iface_settle sources-one
  echo edited >"$IFACE/stdlib/crypto/sha256.mdke"; iface_case write "a file rewritten in a nested directory"
  iface_settle sources-one
  echo cfg >"$IFACE/stdlib/medaka.toml"; iface_case write "a new file that is not an interface file"
  iface_settle sources-one
  : >"$IFACE/stamp"; iface_case write "an empty stamp"
  iface_settle sources-one
  rm -f "$IFACE/medaka"; iface_case write "no binary" 2>/dev/null
fi

# ── A binary's set of interface files, kept in the build cache ─────────────────────
#
# A set that is restored stands for a write that did not run, so a restore must
# leave the bytes the binary wrote, and must be refused for any other binary, other
# sources, or an entry that is not whole.
ICACHE="$WORK/iface-cache"
# iface_sums DIR: the interface files below DIR and their contents, in one line each.
iface_sums() {
  ( cd "$1" && find . -type f \( -name '*.mdki' -o -name '*.mdke' -o -name '*.mdkd' \) -print | LC_ALL=C sort \
      | while IFS= read -r _f; do printf '%s %s\n' "$_f" "$(hash_stream < "$_f" | cut -d' ' -f1)"; done )
}
echo binary-one >"$IFACE/medaka"
for _m in core list crypto/sha256; do
  for _x in mdki mdke mdkd; do echo "$_m as binary-one writes it" >"$IFACE/stdlib/$_m.$_x"; done
done
if [ "$HASH_KIND" = cksum ]; then
  [ -z "$(iface_key "$ICACHE" "$IFACE/medaka" sources-one)" ] || fail "interface cache: a key under the cksum floor"
else
  _k1="$(iface_key "$ICACHE" "$IFACE/medaka" sources-one)"
  [ -n "$_k1" ] || fail "interface cache: no key for a binary and its sources"
  [ -z "$(iface_key "" "$IFACE/medaka" sources-one)" ] || fail "interface cache: a key with no cache"
  [ -z "$(iface_key "$ICACHE" "$IFACE/medaka" "")" ] || fail "interface cache: a key for a binary whose sources moved"
  [ "$(iface_key "$ICACHE" "$IFACE/medaka" sources-two)" != "$_k1" ] || fail "interface cache: other sources, the same key"
  iface_restore "$ICACHE" "$_k1" "$IFACE/stdlib" && fail "interface cache: a set restored before any was kept"
  iface_restore "$ICACHE" "" "$IFACE/stdlib" && fail "interface cache: a set restored under no key"
  _wrote="$(iface_sums "$IFACE/stdlib")"
  iface_store "$ICACHE" "$_k1" "$IFACE/stdlib" 3
  [ -f "$ICACHE/$_k1.tgz" ] && [ -f "$ICACHE/$_k1.tgz.sha" ] || fail "interface cache: the set was not kept"
  # Another binary writes other files over them; the first binary's set comes back whole.
  echo binary-two >"$IFACE/medaka"
  _k2="$(iface_key "$ICACHE" "$IFACE/medaka" sources-one)"
  [ "$_k2" != "$_k1" ] || fail "interface cache: another binary, the same key"
  iface_restore "$ICACHE" "$_k2" "$IFACE/stdlib" && fail "interface cache: another binary took the first one's set"
  for _m in core list crypto/sha256; do
    for _x in mdki mdke mdkd; do echo "$_m as binary-two writes it" >"$IFACE/stdlib/$_m.$_x"; done
  done
  rm -f "$IFACE/stdlib/list.mdke"
  echo binary-one >"$IFACE/medaka"
  iface_restore "$ICACHE" "$(iface_key "$ICACHE" "$IFACE/medaka" sources-one)" "$IFACE/stdlib" \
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
echo "diff_compiler_preflight_base: PASS (base selection, frontend selector parity, whose sources are main's, when the interface files are left alone, and a kept set of them)"
