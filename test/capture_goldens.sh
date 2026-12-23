#!/bin/sh
# capture_goldens.sh — REROOT-PLAN §3a / Phase 1.
#
# Capture reference output into committed `.golden` siblings.  (Historical note:
# this originally captured the OCaml oracle while it was TRUSTED.  The OCaml
# compiler was REMOVED 2026-06-26 — the goldens are now checked-in NATIVE output,
# re-captured from the native `test/bin/*` stage binaries; there is no external
# oracle to disagree with.)  These goldens are the reference the re-rooted gates
# diff the native stage against.  Run MANUALLY at soak checkpoints, never in the
# gate loop.
#
# PURELY ADDITIVE: writes `.golden` files next to each fixture; touches no gate.
#
# Output is LOCATION-FREE and DETERMINISTIC (eval_probe prints `pp_value` of
# `main`, no source positions), mirroring the existing `.golden`/`.expected`/
# `.sexp` conventions.  Re-running re-derives byte-identical goldens.
#
# DRIVER TABLE.  Each row: <fixture-glob> | <oracle-command-template> | <suffix>.
# %f in the template is the fixture path.  Add rows here as later phases capture
# more surfaces (front-end dumps via gen_golden, construct binary output, …).
# Phase 1 captured the eval_probe VALUE goldens — the largest A cluster:
#   test/eval_fixtures/*.mdk  (20)   eval engine value oracle
#
# ⚠️ CHECK THE SET, NOT ONE MEMBER (#1241): most `test/*_fixtures/` corpora are NOT
# covered by this file. What happens for an uncovered one depends on whether you
# passed a tag:
#   * BARE (`sh test/capture_goldens.sh`, or a tag that happens to prefix-match
#     "eval" — see the `want()` trap noted further down): SILENT no-op for any
#     uncovered corpus — no error, exit 0, "0 oracle failures" — indistinguishable
#     from success. This is the #1241 shape.
#   * an UNKNOWN TAG that matches no row/want-block/`--frozen` arm at all: LOUD —
#     the ROWS-preflight block below refuses with "MISSING ORACLE BINARIES" for a
#     recognized-but-unbuilt tag, and an unrecognized filter that matches zero
#     fixtures is caught at the bottom of this file ("ERROR: filter '<tag>' matched
#     ZERO fixtures — 0 goldens written, this is NOT a bless", exit 2). A gate
#     recipe naming a dead TAG (e.g. `capture_goldens.sh build_diff`) is still a
#     dead recipe — it just fails loudly instead of silently — so both shapes are
#     worth fixing at the gate, only one of them is #1241's silent-success trap.
# Only three things in this file ever WRITE a golden:
#   1. a `ROWS=` driver-table row (grep -n '^ROWS=' -A5 this file) — currently only
#      eval_dict_fixtures / eval_typed_fixtures;
#   2. an explicit `if want <tag>; then … fi` block with a body (grep -n '^if want '
#      this file) — currently only `eval_modules` and `repl`;
#   3. an opt-in `--frozen <tag>` arm in the FROZEN_TAG case — DERIVE this, don't
#      trust a list here (the `--frozen` usage/error strings elsewhere in this file
#      say `printer` is valid; it has no case arm and falls through to "unknown
#      --frozen tag", exit 2):
#        grep -nE '^    [A-Za-z_]+\)$' test/capture_goldens.sh
#      — currently `fmt`, `lextok`, `lint`, `lint_fix`, `selfproc_legA`,
#      `boot_typecheck`, `llvm_eval`, `build_construct`, `native_cli`,
#      `references_correctness`, `test`.
# EVERY OTHER corpus this file's comments describe as "FROZEN" (eval, eval_prelude,
# eval_list, eval_typed_modules, tcmod, tc_probe, diag_analyze, analyze_project,
# new, build_diff, selfproc's lex/parse/tc probes, …) has NO regenerator here at
# all — most because their OCaml dev-probe oracle was removed with OCaml and never
# had a native replacement written. Before trusting "run sh test/capture_goldens.sh
# [tag]" from ANY gate's own error message, verify the tag is one of the three
# groups above; if it isn't, that gate's message is stale (file it, and hand-derive
# the golden per that gate's own header comment instead).
#
# ⚠️ `want()`'s FILTER match is a PREFIX-OF-"eval" check, not a tag match: `case
# "eval" in "$FILTER"*)`. Any FILTER that is itself a prefix of the literal string
# "eval" — "e", "ev", "eva", "eval" — makes want() return true UNCONDITIONALLY,
# enabling every `if want <tag>` block (repl, eval_modules) regardless of what tag
# you actually meant. `sh test/capture_goldens.sh e` silently also (re)writes the
# repl and eval_modules goldens, not just an "eval*"-named corpus.
#
# `test/llvm_fixtures/*.mdk` is the original instance of this trap (a
# `test/llvm_fixtures/*.mdk (180)` row was advertised here for months after it was
# deleted in 6869cc8d, so the documented "capture a golden" recipe silently did
# NOTHING for the one corpus you add an emitter fixture to) — its `.native.golden`s
# (renamed from `.eval.golden` by #559) are the emitted program's RUNTIME STDOUT, so
# regenerating one means emit -> clang -> link -> RUN, not a stage dump. It now has
# a real, supported regenerator, group 3 above:
#
#   sh test/capture_goldens.sh --frozen llvm_eval
#
# Usage:
#   sh test/capture_goldens.sh            capture all rows
#   sh test/capture_goldens.sh eval       capture only rows whose suffix-tag matches
#   sh test/capture_goldens.sh --check    DON'T write; re-derive to a temp and diff
#                                         vs committed goldens (determinism / drift
#                                         check).  Non-zero exit on any mismatch.
#   sh test/capture_goldens.sh --frozen <tag> --only <fixture-or-glob>
#                                         narrow a `--frozen` regen to ONE fixture
#                                         (or a shell-glob-matching subset) inside
#                                         that family, instead of rewriting the
#                                         whole corpus (#1717). Matches against the
#                                         fixture's basename (no `.mdk`/`.golden`
#                                         suffix) — e.g. `--only foo_bar` or
#                                         `--only 'foo_*'`. Every golden whose
#                                         content actually MOVED, in EVERY mode, is
#                                         echoed at the end under "Changed
#                                         golden(s):" so "did this move only what I
#                                         meant" is answerable from the tool's own
#                                         output, no separate `git status` needed.
#                                         (A byte-identical rewrite is NOT listed —
#                                         #1838 — even though it was still written.)
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WRITTEN_LOG="$(mktemp)"   # every golden path this run wrote AND actually CHANGED, one per line (#1717, #1838)
record_golden() { printf '%s\n' "$1" >> "$WRITTEN_LOG"; }

# finish_write <golden-path> <tmp-file-with-new-content> : install <tmp-file>
# as <golden-path>, calling record_golden ONLY when the new content differs
# from what was already on disk (#1838 — a byte-identical rewrite must not
# show up under "Changed golden(s):", which #1717 promised would answer "did
# this move only what I meant" without a separate `git status` round-trip). A
# golden that didn't exist before this write is always a change (there is no
# pre-image to be identical to).
finish_write() {
  _fw_golden="$1"; _fw_tmp="$2"
  if [ -f "$_fw_golden" ] && cmp -s "$_fw_tmp" "$_fw_golden"; then
    : # identical content — still (re)installed below for idempotence, but not reportable
  else
    record_golden "$_fw_golden"
  fi
  mkdir -p "$(dirname "$_fw_golden")"
  cp "$_fw_tmp" "$_fw_golden"
}

# finish_write_dir <golden-dir> <tmp-dir> : directory analogue of finish_write,
# for the one golden that is a whole scaffold tree (native_cli's `new/proj`).
finish_write_dir() {
  _fwd_golden="$1"; _fwd_tmp="$2"
  if [ -d "$_fwd_golden" ] && diff -rq "$_fwd_golden" "$_fwd_tmp" >/dev/null 2>&1; then
    :
  else
    record_golden "$_fwd_golden"
  fi
  rm -rf "$_fwd_golden"
  mkdir -p "$(dirname "$_fwd_golden")"
  cp -R "$_fwd_tmp" "$_fwd_golden"
}
print_written() {  # print_written : summarize $WRITTEN_LOG, relative to $ROOT
  if [ -s "$WRITTEN_LOG" ]; then
    echo "Changed golden(s):"
    LC_ALL=C sort -u "$WRITTEN_LOG" | sed "s#^$ROOT/##; s/^/  /"
  fi
  rm -f "$WRITTEN_LOG"
}
# NATIVE Stage-4 oracles (OCaml-free).
MAIN="${MAIN:-$ROOT/medaka}"
CORE="$ROOT/stdlib/core.mdk"; LIST="$ROOT/stdlib/list.mdk"; RUNTIME="$ROOT/stdlib/runtime.mdk"
DICT_BIN="$ROOT/test/bin/eval_dict_main"
TYPED_BIN="$ROOT/test/bin/eval_typed_main"
EVAL_MODULES_BIN="$ROOT/test/bin/eval_modules_main"
REPL_BIN="$ROOT/test/bin/repl_main"

# capture_build_golden <fixture.mdk> <golden path> — mirrors
# test/build_construct_coverage_test.mdk's build step: `medaka build
# --allow-internal <fixture> -o <bin>` under the same MEDAKA_ROOT/
# MEDAKA_EMITTER env, then run <bin> and capture stdout. Defined here (ahead
# of the FROZEN_TAG block below, which calls it and `exit 0`s before reaching
# the rest of this file) rather than down in the §2d comment block where it
# used to live — see that block for the "why" (it was dead code for months).
# CHECK/fixtures/mism/wrote are all defined by the caller before use.
capture_build_golden() {  # $1=fixture .mdk  $2=golden path
  src="$1"; golden="$2"; fixtures=$((fixtures+1))
  bin="$TMP/cb.bin"; out="$TMP/cb.out"
  rm -f "$bin"
  MEDAKA_ROOT="$ROOT" MEDAKA_EMITTER="${MEDAKA_EMITTER:-$ROOT/medaka_emitter}" \
    perl -e 'alarm 180; exec @ARGV or die qq(exec: $!)' -- "$MAIN" build --allow-internal "$src" -o "$bin" >/dev/null 2>&1 || true
  if [ -x "$bin" ]; then "$bin" > "$out" 2>/dev/null || true; else : > "$out"; fi
  if [ "$CHECK" -eq 1 ]; then
    if [ -f "$golden" ] && cmp -s "$out" "$golden"; then :
    else mism=$((mism+1)); [ -f "$golden" ] && { echo "DRIFT $golden"; diff "$golden" "$out" | head -6 | sed 's/^/    /'; } || echo "MISSING $golden"; fi
  else
    wrote=$((wrote+1)); finish_write "$golden" "$out"
  fi
}

CHECK=0
FILTER=""
FROZEN_TAG=""
ONLY_FILTER=""
case "${1:-}" in
  --check) CHECK=1 ;;
  --frozen)
    FROZEN_TAG="${2:-}"
    [ -n "$FROZEN_TAG" ] || {
      echo "usage: sh test/capture_goldens.sh --frozen <fmt|lextok|lint|lint_fix|boot_typecheck|selfproc_legA|llvm_eval|build_construct|native_cli|references_correctness|test> [--only <fixture-or-glob>]"
      exit 2
    }
    case "${3:-}" in
      --only)
        ONLY_FILTER="${4:-}"
        [ -n "$ONLY_FILTER" ] || {
          echo "usage: sh test/capture_goldens.sh --frozen <tag> --only <fixture-or-glob>"
          exit 2
        }
        ;;
      "") ;;
      *)
        echo "usage: sh test/capture_goldens.sh --frozen <tag> [--only <fixture-or-glob>]"
        exit 2
        ;;
    esac
    ;;
  "") ;;
  *) FILTER="$1" ;;
esac

# only_match <name> : true if no --only filter was given, or <name> matches it
# (shell-glob `case` match, same idiom as $FILTER's prefix match in want() below —
# an exact name and a `foo_*` pattern both work). <name> is always a bare fixture
# basename (no directory, no .mdk/.golden suffix) so a filter reads the same way
# the fixture file itself is named on disk.
only_match() {
  [ -z "$ONLY_FILTER" ] && return 0
  case "$1" in
    $ONLY_FILTER) return 0 ;;
  esac
  return 1
}

# --frozen <tag> : EXPLICITLY regenerate ONE frozen family (see the FROZEN list
# below) by re-running the EXACT `test/bin/<stage>_main` invocation + strip_unit
# that the corresponding diff_compiler_*.sh / bootstrap_*.sh gate uses to produce
# its "actual" side — so the regenerated golden is guaranteed to be what that gate
# compares against. Needs only the stage oracle binaries (`sh test/build_oracles.sh
# --build-one <entry>`, or the full test/build_oracles.sh), NOT $MAIN. Deliberately
# opt-in — a bare `capture_goldens.sh` / `--check` never touches these, so the
# "these families are frozen" default is unchanged; this only fires when a
# developer follows a gate's "no golden ... run sh test/capture_goldens.sh --frozen
# <tag>" hint on purpose.
if [ -n "$FROZEN_TAG" ]; then
  strip_unit() { sed '$ s/()$//; ${/^$/d;}'; }
  BIN="$ROOT/test/bin"

  fwrote=0
  # regen_frozen <run-binary> <golden-suffix> <extra-first-arg-or-""> <globs...>
  regen_frozen() {
    run_bin="$1"; suffix="$2"; extra="$3"; shift 3
    RUN="$BIN/$run_bin"
    [ -x "$RUN" ] || { echo "missing $RUN — run: sh test/build_oracles.sh --build-one $run_bin (or sh test/build_oracles.sh)"; return 2; }
    for glob in "$@"; do
      for f in $glob; do
        [ -f "$f" ] || continue
        only_match "$(basename "$f" .mdk)" || continue
        golden="${f%.mdk}.$suffix"
        rf_tmp="$(mktemp)"
        if [ -n "$extra" ]; then
          "$RUN" "$extra" "$f" 2>/dev/null | strip_unit | sed "s#$ROOT/##g" > "$rf_tmp"
        else
          "$RUN" "$f" 2>/dev/null | strip_unit | sed "s#$ROOT/##g" > "$rf_tmp"
        fi
        fwrote=$((fwrote+1))
        finish_write "$golden" "$rf_tmp"
        rm -f "$rf_tmp"
      done
    done
  }

  # parse / desugar / mark / boot_parse / boot_desugar / boot_mark: GONE.  That whole
  # family migrated to test/diff_compiler_snapshot_frontend_test.mdk — one `.md` per fixture,
  # regenerated by `medaka snapshot`, which never re-blesses an existing snapshot.
  case "$FROZEN_TAG" in
    fmt)
      regen_frozen fmt_main fmt.golden "" \
        "$ROOT/test/fmt_fixtures/*.mdk" "$ROOT/test/parse_fixtures/*.mdk"
      if [ -n "$ONLY_FILTER" ] && [ "$fwrote" -eq 0 ]; then
        echo "wrote 0 goldens — --only '$ONLY_FILTER' matched no fixture under test/fmt_fixtures/ or test/parse_fixtures/"; exit 2
      fi ;;
    lextok)
      # The self-lex corpus is REAL SOURCE, not a fixture directory: the lexer
      # itself plus twelve stdlib modules, named one by one here and by the same
      # list in test/diff_compiler_fmt_test.mdk's `lexCorpus`.  Both sides run
      # `lex_main <f> | strip_unit`, so a captured golden cannot drift from what
      # the gate checks (#167).
      regen_frozen lex_main lextok.golden "" \
        "$ROOT/compiler/frontend/lexer.mdk" \
        "$ROOT/compiler/frontend/lex_scan.mdk" "$ROOT/compiler/frontend/lex_literal.mdk" "$ROOT/compiler/frontend/lex_layout.mdk" \
        "$ROOT/stdlib/core.mdk" "$ROOT/stdlib/list.mdk" \
        "$ROOT/stdlib/array.mdk" "$ROOT/stdlib/string.mdk" \
        "$ROOT/stdlib/map.mdk" "$ROOT/stdlib/set.mdk" \
        "$ROOT/stdlib/io.mdk" "$ROOT/stdlib/hash_map.mdk" \
        "$ROOT/stdlib/hash_set.mdk" "$ROOT/stdlib/vector.mdk" \
        "$ROOT/stdlib/json.mdk" "$ROOT/stdlib/test.mdk"
      # Fallback for --only <name> outside the fixed 13-module gate corpus above:
      # the pre-commit hook (check 5) enforces every TRACKED `.lextok.golden`
      # sibling, not just the 13 the diff_compiler_fmt gate's lexCorpus checks, so
      # a name outside those 13 must still be reachable. Search the whole tree for
      # a tracked `<name>.mdk` with a `.lextok.golden` sibling and regenerate it
      # through the same regen_frozen/lex_main capture used above — never a second
      # copy of the capture logic.
      if [ -n "$ONLY_FILTER" ] && [ "$fwrote" -eq 0 ]; then
        fallback_srcs=""
        fallback_n=0
        for g in $(git -C "$ROOT" ls-files '*.lextok.golden'); do
          src="$ROOT/${g%.lextok.golden}.mdk"
          [ -f "$src" ] || continue
          only_match "$(basename "$src" .mdk)" || continue
          fallback_srcs="$fallback_srcs $src"
          fallback_n=$((fallback_n+1))
        done
        if [ "$fallback_n" -gt 1 ]; then
          echo "wrote 0 goldens — --only '$ONLY_FILTER' matched $fallback_n tracked .lextok.golden siblings; refusing to guess"; exit 2
        fi
        [ "$fallback_n" -eq 1 ] && regen_frozen lex_main lextok.golden "" $fallback_srcs
      fi
      if [ -n "$ONLY_FILTER" ] && [ "$fwrote" -eq 0 ]; then
        echo "wrote 0 goldens — --only '$ONLY_FILTER' matched no module in the self-lex corpus or any tracked .lextok.golden sibling"; exit 2
      fi ;;
    lint_fix)
      # Each fixture runs with `--only=<its rules>` from ONLY.txt, the file the
      # gate reads, so a golden holds no edit by a rule the fixture is not about.
      LFIX="$BIN/lint_fix_main"
      [ -x "$LFIX" ] || { echo "missing $LFIX — run: sh test/build_oracles.sh --build-one lint_fix_main"; exit 2; }
      for f in "$ROOT"/test/lint_fix_fixtures/*.mdk; do
        [ -f "$f" ] || continue
        only_match "$(basename "$f" .mdk)" || continue
        rules="$(awk -v n="$(basename "$f" .mdk)" '$1 == n { print $2 }' "$ROOT/test/lint_fix_fixtures/ONLY.txt")"
        [ -n "$rules" ] || { echo "no row for $(basename "$f") in test/lint_fix_fixtures/ONLY.txt"; exit 2; }
        lf_tmp="$(mktemp)"
        "$LFIX" "--only=$rules" "$f" 2>/dev/null | strip_unit | sed "s#$ROOT/##g" > "$lf_tmp"
        fwrote=$((fwrote+1))
        finish_write "${f%.mdk}.fixed" "$lf_tmp"
        rm -f "$lf_tmp"
      done
      if [ -n "$ONLY_FILTER" ] && [ "$fwrote" -eq 0 ]; then
        echo "wrote 0 goldens — --only '$ONLY_FILTER' matched no fixture under test/lint_fix_fixtures/"; exit 2
      fi ;;
    lint)
      # test/lint_fixtures/<name>.expected : lint_main's report limited to the rules
      # named for <name> in test/lint_fixtures/ONLY.txt, trailing
      # Unit auto-print dropped and LC_ALL=C sorted — the order the
      # `diff_compiler_lint` row in test/diff_compiler_fmt_test.mdk compares in.
      # regen_frozen cannot serve this family: it neither sorts nor pins
      # MEDAKA_ROOT. The pin is load-bearing, not defensive — lint_main builds
      # its stdlib index from $MEDAKA_ROOT/stdlib and indexes nothing when that
      # is unset, which silences every rule-stdlib-reimpl finding and would
      # capture a shorter, wrong golden for eight of these fixtures.
      LINT="$BIN/lint_main"
      [ -x "$LINT" ] || { echo "missing $LINT — run: sh test/build_oracles.sh --build-one lint_main"; exit 2; }
      MEDAKA_ROOT="$ROOT"
      export MEDAKA_ROOT
      for f in "$ROOT"/test/lint_fixtures/*.mdk; do
        [ -f "$f" ] || continue
        only_match "$(basename "$f" .mdk)" || continue
        lt_tmp="$(mktemp)"
        rules="$(awk -v n="$(basename "$f" .mdk)" '$1 == n { print $2 }' "$ROOT/test/lint_fixtures/ONLY.txt")"
        [ -n "$rules" ] || { echo "no row for $(basename "$f") in test/lint_fixtures/ONLY.txt"; exit 2; }
        "$LINT" "--only=$rules" "$f" 2>/dev/null | strip_unit | LC_ALL=C sort > "$lt_tmp"
        fwrote=$((fwrote+1))
        finish_write "${f%.mdk}.expected" "$lt_tmp"
        rm -f "$lt_tmp"
      done
      if [ "$fwrote" -eq 0 ]; then
        echo "wrote 0 goldens — --only '$ONLY_FILTER' matched no fixture under test/lint_fixtures/"; exit 2
      fi ;;
    test)
      # <module>.test.golden : the `medaka test` report for each module in the
      # corpus the `test-report` block of test/diff_compiler_fmt_test.mdk
      # grades, with this checkout's absolute root prefix stripped and the
      # trailing Unit auto-print dropped — the same normalization that block's
      # `testRelative` applies before comparing. Each module is its own root
      # (`dirname`), and each run is bounded at the same 120s the block's
      # `testReportSeconds` names, so a fixture that starts hanging fails the
      # capture instead of wedging it.
      TESTB="$BIN/test_main"
      [ -x "$TESTB" ] || { echo "missing $TESTB — run: sh test/build_oracles.sh --build-one test_main"; exit 2; }
      # tr_captured <report> <stderr> <fixture> : succeed when the oracle told
      # its whole answer.  Every module's report ends in a summary line; an
      # oracle that stopped early (a stale one under MEDAKA_STRICT=1, a crash,
      # the alarm) leaves none.  doctest_typecheck_gate.mdk is refused before a
      # test runs, so its report is empty and its answer is the located error.
      tr_captured() {
        case "$3" in
          */doctest_typecheck_gate.mdk)
            grep -q 'doctest_typecheck_gate\.mdk:[0-9][0-9]*:[0-9]' "$2" ;;
          *)
            grep -v '^$' "$1" | tail -n 1 \
              | grep -Eq '^[^ ]+: (properties |total )?[0-9]+/[0-9]+ passed' ;;
        esac
      }
      tr_run() { perl -e 'alarm shift; exec @ARGV or die qq(exec: $!)' "$@"; }
      for f in "$ROOT"/stdlib/core.mdk "$ROOT"/stdlib/args.mdk \
        "$ROOT"/stdlib/json.mdk "$ROOT"/stdlib/toml.mdk \
        "$ROOT"/stdlib/list.mdk "$ROOT"/stdlib/set.mdk \
        "$ROOT"/stdlib/string.mdk "$ROOT"/stdlib/async.mdk \
        "$ROOT"/stdlib/byte_parser.mdk "$ROOT"/stdlib/byte_builder.mdk \
        "$ROOT"/stdlib/hash_map.mdk "$ROOT"/stdlib/hash_set.mdk \
        "$ROOT"/stdlib/array.mdk "$ROOT"/stdlib/vector.mdk \
        "$ROOT"/stdlib/map.mdk \
        "$ROOT"/test/compiler_test_fixtures/mixed.mdk \
        "$ROOT"/test/compiler_test_fixtures/sum_dict.mdk \
        "$ROOT"/test/compiler_test_fixtures/record_prop.mdk \
        "$ROOT"/test/compiler_test_fixtures/int_shrink.mdk \
        "$ROOT"/test/compiler_test_fixtures/user_arbitrary.mdk \
        "$ROOT"/test/compiler_test_fixtures/mappable_not_foldable.mdk \
        "$ROOT"/test/compiler_test_fixtures/shadow_impl_tolist.mdk \
        "$ROOT"/test/compiler_test_fixtures/blockquote_and_valid.mdk \
        "$ROOT"/test/compiler_test_fixtures/doctest_typecheck_gate.mdk \
        "$ROOT"/test/compiler_test_fixtures/doctest_import_qualified.mdk; do
        [ -f "$f" ] || continue
        only_match "$(basename "$f" .mdk)" || continue
        tr_tmp="$(mktemp)"; tr_err="$(mktemp)"
        tr_run 120 "$TESTB" "$RUNTIME" "$CORE" "$f" "$(dirname "$f")" 2>"$tr_err" \
          | sed "s#$ROOT/##g" | strip_unit > "$tr_tmp"
        if ! tr_captured "$tr_tmp" "$tr_err" "$f"; then
          echo "refused: the report of ${f#"$ROOT"/} ends in no summary line, so $TESTB did not finish it; ${f%.mdk}.test.golden is unchanged. Its stderr:" >&2
          cat "$tr_err" >&2
          rm -f "$tr_tmp" "$tr_err"
          exit 1
        fi
        fwrote=$((fwrote+1))
        finish_write "${f%.mdk}.test.golden" "$tr_tmp"
        rm -f "$tr_tmp" "$tr_err"
      done
      if [ "$fwrote" -eq 0 ]; then
        echo "wrote 0 goldens — --only '$ONLY_FILTER' matched no module in the medaka-test corpus"; exit 2
      fi ;;
    selfproc_legA)
      # Mirrors LEG A of test/diff_compiler_selfproc.sh EXACTLY: one full-closure
      # check_all_main run over all_modules_entry.mdk, split by `## MODULE <mid>`,
      # one golden per module id (LC_ALL=C sorted, matching the gate's own sort
      # before comparing). No OCaml oracle exists for this leg any more — the
      # native self-hosted front-end's own output IS the reference (like every
      # other FROZEN native-canonical family in this file).
      CHECK_ALL="$BIN/check_all_main"
      [ -x "$CHECK_ALL" ] || { echo "missing $CHECK_ALL — run: sh test/build_oracles.sh --build-one check_all_main"; exit 2; }
      RUNTIME="$ROOT/stdlib/runtime.mdk"
      ENTRY="$ROOT/compiler/entries/all_modules_entry.mdk"
      LEGA_GOLD="$ROOT/test/selfproc_goldens/legA"
      mkdir -p "$LEGA_GOLD"
      ALL="$(mktemp)"
      trap 'rm -f "$ALL"' EXIT
      "$CHECK_ALL" "$RUNTIME" "$CORE" "$ENTRY" "$ROOT/compiler" "$ROOT/stdlib" 2>/dev/null > "$ALL"
      MODULES="$(tr '\n' ' ' < "$ROOT/test/selfproc_modules.txt")"
      for m in $MODULES; do
        only_match "$m" || continue
        lega_tmp="$(mktemp)"
        awk -v M="$m" '/^## MODULE /{cur=($3==M)?1:0; next} cur{print}' "$ALL" | LC_ALL=C sort > "$lega_tmp"
        fwrote=$((fwrote+1))
        finish_write "$LEGA_GOLD/$m.golden" "$lega_tmp"
        rm -f "$lega_tmp"
      done
      rm -f "$ALL"; trap - EXIT
      if [ "$fwrote" -eq 0 ]; then
        if [ -n "$ONLY_FILTER" ]; then echo "wrote 0 goldens — --only '$ONLY_FILTER' matched no module in: $MODULES"
        else echo "wrote 0 goldens — MODULES list is empty (should never happen)"; fi
        exit 2
      fi
      ;;
    boot_typecheck)
      regen_frozen typecheck_main boot_typecheck.golden "" "$ROOT/test/typecheck_fixtures/*.mdk"
      if [ -n "$ONLY_FILTER" ] && [ "$fwrote" -eq 0 ]; then
        echo "wrote 0 goldens — --only '$ONLY_FILTER' matched no fixture under test/typecheck_fixtures/"; exit 2
      fi ;;
    llvm_eval)
      # test/llvm_fixtures/*.native.golden — the emitted program's RUNTIME STDOUT.
      #
      # Unlike every other frozen family this is not a stage dump, so regen_frozen
      # cannot express it: the golden only exists after emit -> clang -> link -> RUN.
      # This block mirrors test/diff_compiler_llvm.sh's `--one` worker EXACTLY (same
      # emit binary, same trailing-`()` strip, same GC detection, same link line), so
      # a regenerated golden is BY CONSTRUCTION the "actual" side that gate compares
      # against — there is no second implementation to drift.
      #
      # CONTRACT (why this renders Bools as True/False).  The probe is PRELUDE-FREE,
      # so a bare value main (`main = 3 >= 4`) has no `println` in scope and the
      # composite-main auto-print wrap (compiler/driver/main_autoprint.mdk) cannot
      # fire; the emitter's own scalar auto-print (emitPrint) calls the C runtime's
      # mdk_print_bool instead.  That function now renders the CONSTRUCTOR names
      # `True`/`False` — Medaka's `impl Display Bool` — so the probe's stdout equals
      # what a real `medaka build` of the same fixture prints (which goes through
      # `println`/`display`).  It used to print OCaml's lowercase `string_of_bool`,
      # which pinned this corpus to a rendering NO shipping binary could produce.
      LEMIT="$BIN/llvm_emit_main"
      [ -x "$LEMIT" ] || { echo "missing $LEMIT — run: sh test/build_oracles.sh --build-one llvm_emit_main"; exit 2; }
      LCC="${CC:-clang}"
      command -v "$LCC" >/dev/null 2>&1 || { echo "no C compiler ($LCC) on PATH"; exit 2; }
      if command -v pkg-config >/dev/null 2>&1 && pkg-config --exists bdw-gc 2>/dev/null; then
        LGC_CFLAGS="$(pkg-config --cflags bdw-gc)"; LGC_LIBS="$(pkg-config --libs bdw-gc)"
      elif LGC_PREFIX="$(brew --prefix bdw-gc 2>/dev/null)" && [ -n "$LGC_PREFIX" ] && [ -f "$LGC_PREFIX/include/gc.h" ]; then
        LGC_CFLAGS="-I$LGC_PREFIX/include"; LGC_LIBS="-L$LGC_PREFIX/lib -lgc"
      elif printf '#include <gc.h>\nint main(void){return 0;}\n' | "$LCC" -x c - -lgc -o /dev/null 2>/dev/null; then
        LGC_CFLAGS=""; LGC_LIBS="-lgc"
      else
        echo "libgc (bdw-gc) not found — cannot regenerate llvm_eval goldens"; exit 2
      fi
      LW="$(mktemp -d)"
      trap 'rm -rf "$LW"' EXIT
      LRT="$LW/medaka_rt.o"
      "$LCC" $LGC_CFLAGS -c "$ROOT/runtime/medaka_rt.c" -o "$LRT" 2>/dev/null || LRT="$ROOT/runtime/medaka_rt.c"
      lfail=0
      for f in "$ROOT"/test/llvm_fixtures/*.mdk; do
        [ -f "$f" ] || continue
        n="$(basename "$f" .mdk)"
        only_match "$n" || continue
        # refused at emit by design (test/diff_compiler_llvm.sh grades the refusal)
        [ -f "${f%.mdk}.emit_refused" ] && continue
        if ! "$LEMIT" "$f" 2>/dev/null | perl -0pe 's/\(\)\s*\z//' > "$LW/$n.ll"; then
          echo "  FAIL $n (emit)"; lfail=$((lfail+1)); continue
        fi
        if ! "$LCC" $LGC_CFLAGS "$LW/$n.ll" "$LRT" $LGC_LIBS -lm -o "$LW/$n.bin" 2>/dev/null; then
          echo "  FAIL $n (clang)"; lfail=$((lfail+1)); continue
        fi
        # The fixture's own exit status is part of its behaviour (abort_*/panic
        # fixtures exit non-zero AFTER printing); capture stdout regardless.
        "$LW/$n.bin" > "$LW/$n.out" 2>/dev/null
        fwrote=$((fwrote+1))
        finish_write "${f%.mdk}.native.golden" "$LW/$n.out"
      done
      rm -rf "$LW"; trap - EXIT
      # A regenerator that silently writes 0 goldens is how a stale golden ships.
      if [ "$fwrote" -eq 0 ]; then
        if [ -n "$ONLY_FILTER" ]; then echo "wrote 0 goldens — --only '$ONLY_FILTER' matched no fixture under test/llvm_fixtures/"
        else echo "wrote 0 goldens — no fixtures found under test/llvm_fixtures/"; fi
        exit 2
      fi
      [ "$lfail" -eq 0 ] || { echo "$lfail fixture(s) failed to emit/compile — goldens NOT written for those"; exit 1; }
      ;;
    build_construct)
      # test/construct_fixtures/*.build.golden — see capture_build_golden
      # (defined near the top of this file) for the producer contract.
      # Captures EVERY fixture under test/construct_fixtures/ — matching
      # build_construct_coverage.sh, whose own SKIP list is empty (#601: a
      # stale 5-name skip-list here once diverged from that, claiming those
      # 5 fixtures had no golden and were ungated — both claims were false
      # by the time anyone checked; a hand-maintained copy of a skip-list
      # rots the moment the source of truth changes and nothing re-derives it).
      [ -x "$MAIN" ] || { echo "missing $MAIN — run: make medaka"; exit 2; }
      fixtures=0; mism=0; wrote=0
      TMP="$(mktemp -d)"
      trap 'rm -rf "$TMP"' EXIT
      for f in "$ROOT"/test/construct_fixtures/*.mdk; do
        [ -f "$f" ] || continue
        only_match "$(basename "$f" .mdk)" || continue
        capture_build_golden "$f" "${f%.mdk}.build.golden"
      done
      rm -rf "$TMP"; trap - EXIT
      fwrote="$wrote"
      if [ "$fwrote" -eq 0 ]; then
        if [ -n "$ONLY_FILTER" ]; then echo "wrote 0 goldens — --only '$ONLY_FILTER' matched no fixture under test/construct_fixtures/"
        else echo "wrote 0 goldens — no fixtures found under test/construct_fixtures/"; fi
        exit 2
      fi
      ;;
    native_cli)
      # test/native_cli_goldens/{check,fmt,new,run,test,build,lsp} — mirrors
      # test/diff_native_cli.sh's own per-subtest producers EXACTLY (same
      # MEDAKA_ROOT + perl-alarm bound() invocation, same strip_unit, same
      # sort/sed), so a regenerated golden is BY CONSTRUCTION the gate's
      # "actual" side — no second implementation to drift (#621). Needs only
      # $MAIN (a fresh `make medaka`); build/ additionally needs
      # $MEDAKA_EMITTER + clang + libgc and lsp/ needs python3 — both are
      # SKIPPED (noted, not fatal) if missing, mirroring the gate's own
      # build_skip fallback rather than refusing the whole regen.
      [ -x "$MAIN" ] || { echo "missing $MAIN — run: make medaka"; exit 2; }
      NCGOLD="$ROOT/test/native_cli_goldens"
      NCFIX="$ROOT/test/native_cli_fixtures"
      NCEMITTER="${MEDAKA_EMITTER:-$ROOT/medaka_emitter}"
      ncbound() { perl -e 'alarm 120; exec @ARGV or die qq(exec: $!)' "$@"; }
      nc_strip_unit() { sed '${/^0$/d;}'; }

      # ── check/ ──────────────────────────────────────────────────────────
      for f in "$ROOT"/test/diff_fixtures/*.mdk; do
        [ -f "$f" ] || continue
        n="$(basename "$f" .mdk)"
        only_match "$n" || continue
        nc_tmp="$(mktemp)"
        MEDAKA_ROOT="$ROOT" ncbound "$MAIN" check --types "$f" 2>/dev/null \
          | nc_strip_unit | LC_ALL=C sort > "$nc_tmp"
        fwrote=$((fwrote+1)); finish_write "$NCGOLD/check/$n.golden" "$nc_tmp"; rm -f "$nc_tmp"
      done

      # ── fmt/ ────────────────────────────────────────────────────────────
      for f in "$ROOT"/test/fmt_fixtures/*.mdk; do
        [ -f "$f" ] || continue
        n="$(basename "$f" .mdk)"
        only_match "$n" || continue
        nc_tmp="$(mktemp)"
        MEDAKA_ROOT="$ROOT" ncbound "$MAIN" fmt --stdout "$f" 2>/dev/null \
          | nc_strip_unit > "$nc_tmp"
        fwrote=$((fwrote+1)); finish_write "$NCGOLD/fmt/$n.golden" "$nc_tmp"; rm -f "$nc_tmp"
      done

      # ── new/ ────────────────────────────────────────────────────────────
      if only_match new; then
        NCTMP="$(mktemp -d)"
        ( cd "$NCTMP" && MEDAKA_ROOT="$ROOT" ncbound "$MAIN" new proj >/dev/null 2>&1 )
        if [ -d "$NCTMP/proj" ]; then
          mkdir -p "$NCGOLD/new"
          fwrote=$((fwrote+1)); finish_write_dir "$NCGOLD/new/proj" "$NCTMP/proj"
        else
          echo "  SKIP new/proj (native \`new\` produced no tree)"
        fi
        rm -rf "$NCTMP"
      fi

      # ── run/ ────────────────────────────────────────────────────────────
      for base in hello arith recur adt listsum strcat; do
        f="$NCFIX/run/$base.mdk"
        [ -f "$f" ] || continue
        only_match "$base" || continue
        nc_tmp="$(mktemp)"
        MEDAKA_ROOT="$ROOT" ncbound "$MAIN" run "$f" 2>/dev/null \
          | nc_strip_unit > "$nc_tmp"
        fwrote=$((fwrote+1)); finish_write "$NCGOLD/run/$base.golden" "$nc_tmp"; rm -f "$nc_tmp"
      done

      # ── test/ ───────────────────────────────────────────────────────────
      for base in doc prop nodoc shebang; do
        f="$NCFIX/test/$base.mdk"
        [ -f "$f" ] || continue
        only_match "$base" || continue
        nc_tmp="$(mktemp)"
        MEDAKA_ROOT="$ROOT" ncbound "$MAIN" test "$f" 2>/dev/null \
          | sed "s#$ROOT/##g" | nc_strip_unit > "$nc_tmp"
        fwrote=$((fwrote+1)); finish_write "$NCGOLD/test/$base.golden" "$nc_tmp"; rm -f "$nc_tmp"
      done
      if [ -d "$NCFIX/test_dir" ] && only_match dir; then
        nc_tmp="$(mktemp)"
        MEDAKA_SEED=1 MEDAKA_ROOT="$ROOT" ncbound "$MAIN" test "$NCFIX/test_dir" 2>/dev/null \
          | sed "s#$ROOT/##g" | nc_strip_unit > "$nc_tmp"
        fwrote=$((fwrote+1)); finish_write "$NCGOLD/test/dir.golden" "$nc_tmp"; rm -f "$nc_tmp"
      fi

      # ── build/ (native emit host; needs emitter + clang + libgc) ─────────
      build_ok=1
      command -v "${CC:-clang}" >/dev/null 2>&1 || build_ok=0
      [ -x "$NCEMITTER" ] || build_ok=0
      if [ "$build_ok" = 1 ]; then
        NCBTMP="$(mktemp -d)"
        for base in hello arith recur adt listsum strcat; do
          f="$NCFIX/run/$base.mdk"
          [ -f "$f" ] || continue
          only_match "$base" || continue
          ( export MEDAKA_ROOT="$ROOT"; export MEDAKA_EMITTER="$NCEMITTER"
            ncbound "$MAIN" build "$f" -o "$NCBTMP/nat_$base" ) >/dev/null 2>&1
          if [ -x "$NCBTMP/nat_$base" ]; then
            "$NCBTMP/nat_$base" > "$NCBTMP/nat_$base.out" 2>/dev/null
            fwrote=$((fwrote+1)); finish_write "$NCGOLD/build/$base.golden" "$NCBTMP/nat_$base.out"
          else
            echo "  SKIP build/$base (native build failed)"
          fi
        done
        rm -rf "$NCBTMP"
      else
        echo "  SKIP build/* (no clang/libgc or missing $NCEMITTER)"
      fi

      # ── lsp/session.ndjson — scripted stdin session (NOT a "live" session;
      # mirrors diff_native_cli.sh's own lframe/ldecode driver EXACTLY) ─────
      if command -v python3 >/dev/null 2>&1 && only_match lsp; then
        NCLTMP="$(mktemp -d)"
        nc_lframe() { python3 - "$1" <<'PY'
import sys
b=sys.argv[1].encode("utf-8")
sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n"%len(b)); sys.stdout.buffer.write(b)
PY
        }
        nc_ldecode() { python3 - "$1" <<'PY'
import sys,re,json,os
data=open(sys.argv[1],"rb").read()
def stab(o):
    if isinstance(o,dict): return {k:stab(v) for k,v in o.items()}
    if isinstance(o,list): return [stab(x) for x in o]
    if isinstance(o,str) and o.startswith("file://"): return "file:///"+os.path.basename(o)
    return o
for p in re.split(rb"Content-Length: \d+\r\n", data):
    s=p.decode("utf-8","replace"); i=s.find("{")
    if i<0: continue
    s=s[i:].strip()
    try: obj,_=json.JSONDecoder().raw_decode(s)
    except Exception: continue
    print(json.dumps(stab(obj),sort_keys=True))
PY
        }
        : > "$NCLTMP/lsp_in.bin"
        LSRC='greet x = x + 1\nmain = println (greet 41)\n'
        for m in \
          '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}' \
          '{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///lsp_sess.mdk","languageId":"medaka","version":1,"text":"'"$LSRC"'"}}}' \
          '{"jsonrpc":"2.0","id":2,"method":"textDocument/documentSymbol","params":{"textDocument":{"uri":"file:///lsp_sess.mdk"}}}' \
          '{"jsonrpc":"2.0","id":3,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///lsp_sess.mdk"},"position":{"line":0,"character":1}}}' \
          '{"jsonrpc":"2.0","method":"exit","params":{}}'; do nc_lframe "$m" >> "$NCLTMP/lsp_in.bin"; done
        MEDAKA_ROOT="$ROOT" ncbound "$MAIN" lsp < "$NCLTMP/lsp_in.bin" > "$NCLTMP/lsp_out.bin" 2>/dev/null
        nc_ldecode "$NCLTMP/lsp_out.bin" > "$NCLTMP/lsp_out.ndjson"
        fwrote=$((fwrote+1)); finish_write "$NCGOLD/lsp/session.ndjson" "$NCLTMP/lsp_out.ndjson"
        rm -rf "$NCLTMP"
      elif ! command -v python3 >/dev/null 2>&1; then
        only_match lsp && echo "  SKIP lsp/session.ndjson (no python3)"
      fi
      if [ "$fwrote" -eq 0 ]; then
        if [ -n "$ONLY_FILTER" ]; then echo "wrote 0 goldens — --only '$ONLY_FILTER' matched nothing in native_cli"
        else echo "wrote 0 goldens — check test/native_cli_fixtures/ and test/diff_fixtures/ exist"; fi
        exit 2
      fi
      ;;
    references_correctness)
      # test/references_fixtures/<name>/expected.golden : a refindex_main
      # --dump of <name>/main.mdk rooted at <name>/, with the fixture's own
      # absolute path prefix stripped so the golden stays machine-
      # independent (the same normalization
      # test/diff_compiler_fmt_test.mdk's references-correctness block
      # applies before comparing).
      RX="$BIN/refindex_main"
      [ -x "$RX" ] || { echo "missing $RX — run: sh test/build_oracles.sh --build-one refindex_main"; exit 2; }
      for name in binder_loc correctness dup_field_def iface_collide \
        ctor_import iface_method_loc iface_ty_collide iface_use iface_use_alias impl_method \
        multiclause self_rec_local sig_name; do
        only_match "$name" || continue
        fixdir="$ROOT/test/references_fixtures/$name"
        [ -d "$fixdir" ] || { echo "missing fixture dir $fixdir"; exit 2; }
        rx_tmp="$(mktemp)"
        "$RX" --dump "$RUNTIME" "$CORE" "$fixdir/main.mdk" "$fixdir" 2>&1 | sed "s#$fixdir/##g" > "$rx_tmp"
        fwrote=$((fwrote+1))
        finish_write "$fixdir/expected.golden" "$rx_tmp"
        rm -f "$rx_tmp"
      done
      if [ "$fwrote" -eq 0 ]; then
        echo "wrote 0 goldens — --only '$ONLY_FILTER' matched no fixture under test/references_fixtures/"; exit 2
      fi ;;
    *)
      echo "unknown --frozen tag: $FROZEN_TAG (expected fmt|lextok|lint|lint_fix|boot_typecheck|selfproc_legA|llvm_eval|build_construct|native_cli|references_correctness|test)"
      exit 2 ;;
  esac
  status=$?
  [ "$status" -eq 0 ] || exit "$status"
  if [ -n "$ONLY_FILTER" ]; then
    printf 'CAPTURED (frozen %s, --only %s): %d goldens written\n' "$FROZEN_TAG" "$ONLY_FILTER" "$fwrote"
  else
    printf 'CAPTURED (frozen %s): %d goldens written\n' "$FROZEN_TAG" "$fwrote"
  fi
  print_written
  exit 0
fi

[ -x "$MAIN" ]  || { echo "build first: make medaka (missing $MAIN)"; exit 2; }

# ── driver table ───────────────────────────────────────────────────────────────
# oracle_<tag> <fixture> -> stdout.
#
# ⚠️ eval_dict / eval_typed do NOT use `medaka run` as their oracle. `medaka run`
# gates on a STRICTER/DIFFERENT check than the probes it's supposed to stand in
# for (e.g. it rejects `test/eval_dict_fixtures/inferred_chain.mdk` with
# "Ambiguous instance for `Semigroup`" — a program the dict-passing probe
# resolves and the eval_dict_batch oracle of diff_compiler_eval runs green,
# 26/26). A `medaka run`
# oracle silently regenerated a "drifted" golden that was never wrong — the
# committed golden was right, `medaka run` was the wrong reference. Mirror the
# gate's REAL producer exactly (test/bin/eval_dict_main / eval_typed_main with
# the same $RUNTIME/$CORE args and the same strip_unit), so a regenerated
# golden is BY CONSTRUCTION the gate's "actual" side — same model as the
# `--frozen llvm_eval` row below.
oracle_eval_dict() {
  [ -x "$DICT_BIN" ] || { echo "missing $DICT_BIN — run: sh test/build_oracles.sh --build-one eval_dict_main" >&2; return 2; }
  "$DICT_BIN" "$RUNTIME" "$CORE" "$1" 2>/dev/null | sed '${/^()$/d;}'
}
oracle_eval_typed() {
  [ -x "$TYPED_BIN" ] || { echo "missing $TYPED_BIN — run: sh test/build_oracles.sh --build-one eval_typed_main" >&2; return 2; }
  "$TYPED_BIN" "$RUNTIME" "$CORE" "$1" 2>/dev/null | sed '${/^()$/d;}'
}
# (`oracle_print_probe`/`FMT_NATIVE`/`PRINTER_NATIVE` used to live here — 100%
# dead code, called from nowhere: fmt/printer regeneration goes through the
# `regen_frozen` helper in the `--frozen` block above against
# test/bin/{fmt,printer}_main directly. Removed rather than left to rot further.)

# FROZEN families (dev/ OCaml probes had no native equivalent; goldens committed as-is):
#   eval / eval_prelude / eval_list (eval_probe.exe)
#   lextok (lextok.exe)
#   parse / desugar / mark (astdump.exe)
#   positions_dump (positions_dump.exe)
#   comment_dump (comment_dump.exe)
#   tc_probe / tc_module / tcmod (tc_probe.exe / tc_module_probe.exe)
#   diag_analyze / resolve / exhaust / check_match (diagdump.exe)
#   parse_result (astdump.exe)
#   stack (eval_probe.exe)
#
# Of these, fmt / printer now HAVE a native equivalent
# (test/bin/{fmt,printer}_main, built by test/build_oracles.sh)
# — they stay frozen by DEFAULT (a plain `capture_goldens.sh` run must not churn
# them), but a developer who hits a gate's "no golden ... run sh
# test/capture_goldens.sh --frozen <tag>" hint can regenerate that ONE family on
# purpose via `sh test/capture_goldens.sh --frozen <tag>` (see the FROZEN_TAG
# block below) instead of hand-replicating the gate's capture invocation.

# rows: "<glob>::<oracle-tag>::<golden-suffix>"
# FROZEN families omitted (eval/eval_prelude/eval_list/positions_dump/comment_dump/
# tc_probe/diag_analyze — OCaml dev/ probes, no native equivalent;
# fmt — requires test/bin/fmt_main which needs a fresh
# native build; eval_typed_modules/build_*/test/new — require an up-to-date
# native binary to reproduce committed goldens; native_cli — see the
# `--frozen native_cli` tag instead (§2d below), which IS wired).
ROWS="
$ROOT/test/eval_dict_fixtures/*.mdk::eval_dict::eval.golden
$ROOT/test/eval_typed_fixtures/*.mdk::eval_typed::eval.golden
"

want() {  # want <tag> : true if no FILTER, or FILTER prefixes the tag/"eval"
  [ -z "$FILTER" ] && return 0
  case "eval" in "$FILTER"*) return 0 ;; esac
  case "$1" in "$FILTER"*) return 0 ;; esac
  return 1
}

# ── PREFLIGHT: a missing test/bin/* probe must NEVER look like a golden drift ──
#
# This mirrors test/run_gates.sh's stale-oracle refusal (same principle, same
# reason it exists): "I could not run this" and "the answer was wrong" are
# different failures and this tool must never conflate them. Before this
# preflight existed, a missing probe made `oracle_eval_dict`/`oracle_eval_typed`
# print "missing <bin> — run: ..." to STDERR, which `emit_golden` immediately
# discards (`"$@" 2>/dev/null`) — so the warning vanished, the probe's empty
# stdout got compared (or, in capture mode, WRITTEN) as if it were real output,
# and `--check` reported a wall of "DRIFT" for every fixture in that row. Worse:
# a plain (non-`--check`) capture run with the probe missing SILENTLY OVERWROTE
# every golden in that row with empty content and printed "0 oracle failures" —
# a real golden-corruption bug, not just a misleading message.
#
# So: determine which test/bin/* binaries THIS invocation actually needs
# (honoring $FILTER with the exact same row/tag selection the loops below use),
# check them ALL before touching a single golden, and if any are missing or
# non-executable, name them, print the exact fix, and exit — zero comparisons
# happened, so this is not a mismatch and must not be counted as one.
missing_bins=""
add_missing() {  # add_missing <binary-basename> (deduped)
  case " $missing_bins " in
    *" $1 "*) ;;
    *) missing_bins="$missing_bins $1" ;;
  esac
}
for row in $ROWS; do
  [ -n "$row" ] || continue
  glob="${row%%::*}"; rest="${row#*::}"
  tag="${rest%%::*}"; suffix="${rest#*::}"
  if [ -n "$FILTER" ]; then
    case "$suffix" in "$FILTER"*) ;; *) case "$tag" in "$FILTER"*) ;; *) continue ;; esac ;; esac
  fi
  case "$tag" in
    eval_dict)  [ -x "$DICT_BIN" ]  || add_missing eval_dict_main ;;
    eval_typed) [ -x "$TYPED_BIN" ] || add_missing eval_typed_main ;;
  esac
done
if want eval_modules; then
  [ -x "$EVAL_MODULES_BIN" ] || add_missing eval_modules_main
fi
if want repl; then
  [ -x "$REPL_BIN" ] || add_missing repl_main
fi

if [ -n "$missing_bins" ]; then
  echo "════════════════════════════════════════════════════════════════════"
  echo "MISSING ORACLE BINARIES — REFUSING TO RUN."
  echo
  echo "  Required by this invocation but not built (or not executable):"
  for b in $missing_bins; do echo "    test/bin/$b"; done
  echo
  echo "A missing probe is NOT a golden drift and this run made ZERO"
  echo "comparisons — do not read anything below this line as one."
  echo "(Comparing — or worse, in capture mode, WRITING — a missing binary's"
  echo "empty output against a committed golden looks exactly like a real"
  echo "regression, or silently corrupts the golden.)"
  echo
  echo "  Build them:"
  for b in $missing_bins; do
    echo "    FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one $b"
  done
  echo "════════════════════════════════════════════════════════════════════"
  exit 2
fi

total=0 wrote=0 mism=0 fixtures=0
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# emit_golden <golden-path> <cmd...> : run cmd (stderr/exit ignored, mirroring the
# gates), then write/check its stdout against <golden-path>.  Honours $FILTER via
# the caller (callers gate themselves on the suffix tag).  Updates fixtures/wrote/mism.
emit_golden() {
  golden="$1"; shift
  fixtures=$((fixtures+1))
  out="$TMP/out"
  # Strip the repo-root prefix: no golden should bake the absolute build path
  # (some subcommands, e.g. `test`, echo the fixture path) — keep goldens
  # worktree-relative and stable. Gates that echo paths strip the same.
  "$@" 2>/dev/null | sed "s#$ROOT/##g" > "$out" || true
  if [ "$CHECK" -eq 1 ]; then
    if [ -f "$golden" ] && cmp -s "$out" "$golden"; then :
    else
      mism=$((mism+1))
      if [ ! -f "$golden" ]; then echo "MISSING  $golden"
      else echo "DRIFT    $golden"; diff "$golden" "$out" | head -6 | sed 's/^/    /'; fi
    fi
  else
    wrote=$((wrote+1)); finish_write "$golden" "$out"
  fi
}

# emit_to <golden> <precomputed-out-file>: like emit_golden but the output was
# already produced into $2 (used where the oracle needs post-processing, e.g. sort).
emit_to() {
  golden="$1"; src="$2"; fixtures=$((fixtures+1))
  if [ "$CHECK" -eq 1 ]; then
    if [ -f "$golden" ] && cmp -s "$src" "$golden"; then :
    else
      mism=$((mism+1))
      if [ ! -f "$golden" ]; then echo "MISSING  $golden"
      else echo "DRIFT    $golden"; diff "$golden" "$src" | head -6 | sed 's/^/    /'; fi
    fi
  else
    wrote=$((wrote+1)); finish_write "$golden" "$src"
  fi
}

for row in $ROWS; do
  [ -n "$row" ] || continue
  glob="${row%%::*}"; rest="${row#*::}"
  tag="${rest%%::*}"; suffix="${rest#*::}"
  # suffix-tag filter (match against the suffix's leading word, e.g. "eval")
  if [ -n "$FILTER" ]; then
    case "$suffix" in "$FILTER"*) ;; *) case "$tag" in "$FILTER"*) ;; *) continue ;; esac ;; esac
  fi
  total=$((total+1))
  for f in $glob; do
    [ -f "$f" ] || continue
    golden="${f%.mdk}.$suffix"
    # Mirror the gates exactly: the oracle PRODUCT is stdout; stderr is discarded
    # and the exit code is ignored (the gates use `$("$PROBE" "$f" 2>/dev/null)`).
    # This is load-bearing for the abort/panic fixtures (e.g. llvm_fixtures/
    # abort_exit_nonzero, abort_panic): they exit non-zero with EMPTY stdout, and
    # the gate compares that empty stdout against the native binary's empty stdout.
    # So the correct golden is an empty file, NOT a skip.
    emit_golden "$golden" "oracle_$tag" "$f"
  done
done

# ── directory + compiler-oracle fixtures (not a single-glob/single-arg shape) ──
# These goldens are captured from the EXACT OCaml oracle each gate used (a compiler
# entry run via main.exe, or `main.exe run <entry>` per fixture dir), so the
# re-rooted gate diffs its native host's stdout against this committed reference.
# (`want()` used to be defined here; moved up next to the PREFLIGHT block above —
# that block needs it too, and `want()` doesn't depend on anything defined between
# the two locations.)

# eval_modules : golden = the SAME native loader-driven probe the
# eval_modules_main oracle of diff_compiler_eval diffs against
# (test/bin/eval_modules_main), invoked identically ($CORE $entry $dir +
# strip_unit), so a regenerated golden is BY CONSTRUCTION the gate's "actual" side.
#
# Previously used `medaka run <entry>` as a stand-in (same risk class as the
# eval_dict/eval_typed rows above: `medaka run` runs a typecheck GATE the raw
# probe doesn't, so agreement isn't guaranteed). It happened not to diverge
# on this corpus — verified byte-identical on all 6 fixtures before this
# change — but the probe is the actual gate producer, so use it directly
# rather than relying on that agreement continuing to hold by luck.
oracle_eval_modules_dir() { "$EVAL_MODULES_BIN" "$1" "$2" "$3" 2>/dev/null | sed '${/^()$/d;}'; }
if want eval_modules; then
  total=$((total+1))
  if [ -x "$EVAL_MODULES_BIN" ]; then
    for dir in "$ROOT"/test/eval_modules_fixtures/*/; do
      [ -d "$dir" ] || continue
      entry="$(ls "$dir"main_*.mdk 2>/dev/null | head -1)"
      [ -n "$entry" ] || continue
      emit_golden "${dir%/}/main.eval.golden" oracle_eval_modules_dir "$CORE" "$entry" "${dir%/}"
    done
  else
    mism=$((mism+1))
    echo "missing $EVAL_MODULES_BIN — run: sh test/build_oracles.sh --build-one eval_modules_main"
  fi
fi

# eval_typed_modules : FROZEN — committed goldens require the current native binary;
# the worktree binary may be stale relative to the June 26 default-method
# specialization changes (commit 265b0a2).  Re-capture after Phase 3 rebuild.

# print_probe : MIGRATED to the # PRINTER section of
# test/diff_compiler_snapshot_frontend_test.mdk (#81 C-track); re-cut with its --bless.

# stack : FROZEN (native canonical; eval_probe.exe had no native equivalent —
# LIB-REMOVAL-DESIGN §6 Stage B/D).  Committed goldens are the reference.


# selfproc : FROZEN — selfproc_*_probe.mdk entries call args() (native-only extern);
# `./medaka run` (interpreter) returns empty output → cannot recapture.
# Committed selfproc_goldens/*.golden files are the reference for diff_compiler_selfproc.sh.

# ── §2b multi-glob corpus gates (parse / desugar / mark / lex_files) ──────────
# These read a multi-directory corpus that the line-split ROWS loop can't express
# (one row = one glob token), so capture them here with explicit globs.  The gate
# applies its own `norm` (float-text) to BOTH golden and native output, so we
# capture the RAW oracle dump.

# parse + desugar + mark : MIGRATED OUT.  The .parse/.desugar/.mark goldens (and their
# .boot_* twins) are gone; the family lives in test/snapshots/ as one `.md` per fixture,
# checked by test/diff_compiler_snapshot_frontend_test.mdk and regenerated by `medaka snapshot`
# (which never overwrites an existing snapshot — there is no bless).

# parse_result : FROZEN (native canonical; astdump.exe had no native equivalent).
# Committed .parse_result_oracle files are the reference.

# lex_files : re-cuttable via `sh test/capture_goldens.sh --frozen lextok` (the
# arm in the FROZEN_TAG case above), which writes each .lextok.golden through the
# IDENTICAL "$RUN" "$f" | strip_unit invocation the gate reads with (single source
# of truth; #167). Needs only test/bin/lex_main (`sh test/build_oracles.sh
# --build-one lex_main`), NOT $MAIN. Historical note: lextok.exe (OCaml) had no
# native equivalent, which is why this family was frozen in the first place —
# the goldens are native-canonical output, not a cross-checked oracle.

# lint_fix : re-cuttable via `sh test/capture_goldens.sh --frozen lint_fix`, the
# same shape. A fixture whose .fixed equals its .mdk proves the fixer's
# safe-subset guard declined to touch it, so a regen that "fixes" one of those is
# a real change to review, not a formatting refresh.

# check_modules / tcmod : FROZEN (native canonical; tc_module_probe.exe had no
# native equivalent).  Committed oracle.tcmod files are the reference.

# analyze_project fixtures : FROZEN — native `./medaka check --json` produces a
# different file-traversal order than the OCaml oracle; committed oracle.json files
# were captured from the OCaml oracle.  diff_compiler_analyze_project.sh compares
# by basename (ordering-insensitive), so the existing goldens remain valid.
# Re-root by running `./medaka check --json` with sorted output if goldens need refresh.

# capture_boot : FROZEN — all stage_main entries (lex_main, parse_main,
# resolve_main, typecheck_main, eval_main) call args() (native-only extern);
# `./medaka run` (interpreter) returns empty output → cannot recapture via interpreter.
# Committed .boot_*.golden files (captured from the NATIVE binary) are the reference
# for bootstrap_*.sh gates.  Re-mint by running the compiled stage binaries directly.

# ── §2c TOOLING goldens (fmt / test) ──────────────────────────────────────────
# fmt : FROZEN — requires test/bin/fmt_main (built by build_oracles.sh after a
# full native rebuild).  Missing binary produces empty output → would clobber
# committed .fmt.golden files.  Re-capture after Phase 3 rebuild + build_oracles.sh.
# test : FROZEN — `medaka test` output depends on the current native binary; the
# worktree binary may be stale.  Re-capture after Phase 3 rebuild.
# new  : FROZEN — scaffold tree from `medaka new` depends on current binary.
#        Re-capture after Phase 3 rebuild.

# ── §2d build goldens : FROZEN ──────────────────────────────────────────────────
# build_cmd / build_diff committed *.build.golden files require the current
# native binary (stale worktree binary produces different output).  Re-capture
# after Phase 3 rebuild.
#
# build_construct is now WIRED UP as an opt-in `--frozen build_construct` tag
# (see the FROZEN_TAG block near the top of this file; `capture_build_golden`
# is defined up there too, alongside the other oracle helpers, so it's
# available when the FROZEN_TAG block runs — that block executes and `exit 0`s
# before reaching this point in the file) — it used to be dead code:
# `capture_build_golden` was defined but never called from anywhere in this
# script, and `test/build_construct_coverage.sh`'s own header told developers
# to run `sh test/capture_goldens.sh build_construct` to regenerate a missing
# golden — a tag/invocation that did not exist. Fixed here rather than there:
# mirroring `build_construct_coverage.sh` is out of scope for this file to
# edit, but this file owns the regenerator, so the fix belongs here. It is
# `--frozen`-gated, not a bare-`want` default row, because it is 144
# `medaka build` + clang link/run invocations — the same "must not churn a
# plain run" reasoning fmt/printer/llvm_eval are already gated on.

# ── §2d `repl` golden — captured from the NATIVE repl (CANONICAL), NOT OCaml ──
# DESIGN CALL (flagged for maintainer): the OCaml `medaka repl` and the self-hosted
#   repl diverge on the post-error command sequence — after an unbound-variable line
#   the OCaml repl keeps emitting prompts for the remaining commands; the compiler
#   repl (both interpreted AND native-compiled, which AGREE byte-for-byte) stops
#   short.  Per REROOT-PLAN the self-hosted backend is CANONICAL, so the golden is
#   captured from the NATIVE repl binary (test/bin/repl_main), the OCaml leg is
#   dropped, and diff_compiler_repl.sh gates native-vs-golden.  The native output is
#   DETERMINISTIC across runs (the :browse sort bug was fixed in cc49e60).
if want repl; then
  total=$((total+1)); fixtures=$((fixtures+1))
  REPL_BIN="$ROOT/test/bin/repl_main"
  REPL_IN="$ROOT/test/repl_fixtures/session.in"
  golden="$ROOT/test/repl_fixtures/session.golden"
  err_golden="$ROOT/test/repl_fixtures/session.stderr.golden"
  out="$TMP/repl_out"
  err_out="$TMP/repl_err_out"
  if [ -x "$REPL_BIN" ] && [ -f "$REPL_IN" ]; then
    perl -e 'alarm 120; exec @ARGV or die qq(exec: $!)' -- "$REPL_BIN" "$RUNTIME" "$CORE" \
      < "$REPL_IN" > "$out" 2> "$err_out" || true
    if [ "$CHECK" -eq 1 ]; then
      if [ -f "$golden" ] && cmp -s "$out" "$golden"; then :
      else mism=$((mism+1)); [ -f "$golden" ] && { echo "DRIFT $golden"; diff "$golden" "$out" | head -6 | sed 's/^/    /'; } || echo "MISSING $golden"; fi
      if [ -f "$err_golden" ] && cmp -s "$err_out" "$err_golden"; then :
      else mism=$((mism+1)); [ -f "$err_golden" ] && { echo "DRIFT $err_golden"; diff "$err_golden" "$err_out" | head -6 | sed 's/^/    /'; } || echo "MISSING $err_golden"; fi
    else
      wrote=$((wrote+1)); finish_write "$golden" "$out"
      wrote=$((wrote+1)); finish_write "$err_golden" "$err_out"
    fi
  else
    mism=$((mism+1)); echo "SKIP repl golden — missing $REPL_BIN (run FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one $(basename "$REPL_BIN")) or $REPL_IN"
  fi
fi

# ── §2c `lsp` goldens — HISTORICAL, SUPERSEDED ────────────────────────────────
# This block described an EARLIER state (`medaka build
# compiler/entries/lsp_main.mdk` failing the native G1 typecheck gate, so no
# native lsp host binary could be built and the 3 lsp gates stayed on the
# OCaml oracle). That is no longer true: `./medaka lsp` builds and runs
# natively, and diff_compiler_lsp{,_b3,_b4}.sh are OCaml-free today (see the
# "self-hosted LSP differential goldens" block below for the current, WIRED
# re-mint path — #621).

# ── §2d native-CLI goldens : opt-in FROZEN tag (WIRED, #621) ──────────────────
# native_cli_goldens/{check,fmt,new,run,test,build,lsp} — re-mint ALL
# subsections in one command:
#
#   sh test/capture_goldens.sh --frozen native_cli
#
# (see the `native_cli)` arm of the FROZEN_TAG case above for what each
# subsection actually runs — it mirrors test/diff_native_cli.sh's own
# producers EXACTLY, so a regenerated golden is BY CONSTRUCTION that gate's
# "actual" side).  `--frozen`-gated, not a bare-`want` row, for the same
# "must not churn a plain run" reason fmt/llvm_eval/build_construct already
# are.  Needs only $MAIN (a fresh `make medaka`); build/ additionally needs
# $MEDAKA_EMITTER + clang + libgc, and lsp/ needs python3 — both SKIP (noted,
# not fatal) rather than abort the whole regen if absent.
#
# Historical note: the previous text here said every subsection was FROZEN
# with no re-mint path except a fresh Phase-3 rebuild — that was accurate
# before this tag existed, but `check --types | strip_unit | sort` (etc.) was
# always mechanical to reproduce; the only missing piece was the driver.

# ── self-hosted LSP differential goldens : re-mint path is its own tool ─────
# test/lsp_goldens/ were originally captured from the OCaml reference server +
# `check --json`. `sh test/capture_goldens.sh lsp` was NEVER a real route — `lsp`
# is not a ROWS tag — and "re-capture requires a live LSP session" was stale: the
# whole read side is a scripted stdin stream, with no human or editor involved.
#
# All ten are now re-minted by ONE tool, ledgered in CI-COVERAGE-TOOLS.txt:
#
#   sh test/lsp_bless.sh                     every golden
#   sh test/lsp_bless.sh b4_hover.ndjson …   only the named ones
#
# check_{clean,err,project}.json come from `medaka check --json` and b3_fmt.txt
# from `medaka fmt --stdout` — independent oracles over the same sources. The
# six b3_*/b4_*.ndjson files are raw protocol dumps of the server under test, so
# blessing one is tautological and has to be read by hand. The gate that
# consumes them is test/diff_compiler_lsp_test.mdk, whose last test holds that
# tool's golden list to the one its own rows read.
#
# Needs only an up-to-date native `./medaka` — no OCaml, no live session.

echo
# A run that examined/wrote NOTHING must never look like a pass. This is how an
# unknown corpus/tag name (falling into the bare `*) FILTER="$1"` arm above,
# which becomes a suffix-prefix filter that matches zero rows) used to silently
# "bless" zero goldens and still exit 0 — you'd believe you captured a corpus
# when the run touched nothing. Read the count back, always: a filtered run
# prints WHY it matched nothing; an unfiltered run with zero output is just as
# wrong and gets the same refusal.
if [ "$CHECK" -eq 1 ]; then
  if [ "$fixtures" -eq 0 ]; then
    if [ -n "$FILTER" ]; then
      echo "ERROR: filter '$FILTER' matched ZERO fixtures — 0 checked, this is NOT a pass." >&2
    else
      echo "ERROR: 0 fixtures checked — this run examined nothing, this is NOT a pass." >&2
    fi
    echo "(Filters match a ROWS suffix/tag by PREFIX — see the ROWS table and want() near the top of this file.)" >&2
    exit 2
  fi
  printf 'CHECK: %d rows, %d fixtures, %d mismatch(es)\n' "$total" "$fixtures" "$mism"
  print_written
  [ "$mism" -eq 0 ]
else
  if [ "$wrote" -eq 0 ]; then
    if [ -n "$FILTER" ]; then
      echo "ERROR: filter '$FILTER' matched ZERO fixtures — 0 goldens written, this is NOT a bless." >&2
    else
      echo "ERROR: 0 goldens written — this run blessed nothing, this is NOT a bless." >&2
    fi
    echo "(Filters match a ROWS suffix/tag by PREFIX — see the ROWS table and want() near the top of this file.)" >&2
    exit 2
  fi
  printf 'CAPTURED: %d rows, blessed %d goldens (%d oracle failures)\n' "$total" "$wrote" "$mism"
  print_written
  [ "$mism" -eq 0 ]
fi
