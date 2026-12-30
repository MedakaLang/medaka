#!/bin/sh
# banned-oracle-cmd: self-referential
#   ^ opts this file out of test/check_no_banned_oracle_cmd.sh, which forbids any script
#     from PRINTING the bare `sh test/build_oracles.sh` — it builds every oracle and spawns
#     the xargs -P pool AGENTS.md documents as having killed several agents (#527). This
#     file IS the tool, not a caller: its own usage text must name it. Nothing else may.
# build_oracles.sh — compile the compiler STAGE ENTRIES the OCaml-free gates need
# into native binaries under test/bin/<entry>, via the native `./medaka build`.
#
# This is the category-C re-root build step (REROOT-PLAN.md §3b / Phase 2): each
# gate that used to host a compiler entry on the OCaml interpreter
# (`main.exe run compiler/entries/<entry>.mdk …`) instead runs the pre-compiled
# native binary `test/bin/<entry>` with the SAME positional args. Building these
# binaries is the whole OCaml-removal lever for those gates — no OCaml at gate time.
#
# Design:
#   * Idempotent: a binary is rebuilt only if it is older than ANY compiler/**.mdk
#     (or absent). FORCE=1 rebuilds unconditionally.
#   * Bootstraps ./medaka + ./medaka_emitter (warm `make medaka`) if absent — both
#     are OCaml-free (cold path bootstraps from the gz seed).
#   * Opt-in: skips cleanly (exit 2) when clang/libgc are absent, mirroring the
#     other native scripts (build_native_medaka.sh / diff_native_cli.sh).
#
# ENTRIES table below lists every entry a re-rooted gate consumes. Add a row when
# a new gate is re-rooted onto a native oracle.
#
# Usage:   sh test/build_oracles.sh          # build stale/missing oracles
#          FORCE=1 sh test/build_oracles.sh   # rebuild all
#          sh test/build_oracles.sh --list    # list every oracle name this script
#                                              # can build (builds nothing)
#          sh test/build_oracles.sh --build-one <entry>       # build exactly one
#          sh test/build_oracles.sh --deps <entry>            # print an entry's
#                                              # transitive .mdk import closure,
#                                              # one path per line; builds NO
#                                              # oracle (#1534) — pipe to grep
#                                              # to answer "does entry X depend
#                                              # on file Y" cheaply
#          sh test/build_oracles.sh --for '<gate-pattern>' …  # build only what
#                                              # those gates read (see #398/#183)
#                                              # each pattern is its OWN quoted arg:
#                                              # --for 'a' 'b', not --for 'a b' — a
#                                              # single whitespace-joined arg IS split
#                                              # into multiple patterns automatically
#                                              # (#743), so either form works
#          sh test/build_oracles.sh --for --list '<gate-pattern>' …
#                                              # DERIVE ONLY: print the oracle names
#                                              # a pattern resolves to; build nothing,
#                                              # touch no clang/libgc/medaka (#832)
#          sh test/build_oracles.sh --build-multicall  # build (if stale) the
#                                              # multicall oracle and hardlink every
#                                              # name it covers (see "The multicall
#                                              # oracle" below)
#          sh test/build_oracles.sh --link-multicall   # hardlink the names to an
#                                              # existing test/bin/oracle_multicall
#                                              # (CI: after downloading it); builds nothing
#          sh test/build_oracles.sh --multicall-names  # print the names the
#                                              # multicall covers; builds nothing
#          ORACLE_MULTICALL_PROVIDED=1 sh test/build_oracles.sh --for '<pat>' …
#                                              # build only the SINGLE oracles the
#                                              # pattern needs; the multicall names must
#                                              # already be linked (fails if not)
#          ORACLE_FROM_UNITS=0 sh test/build_oracles.sh …  # build every oracle whole
#                                              # with the tree's own emitter, as CI
#                                              # does (see _from_units)
#
# NOTE: gate REGISTRATION (which gates exist, their shard) now lives in
# test/gates.toml, the registry of record — read/verify/explain it with
# `medaka gate list`/`verify`/`explain`, and generate ci.yml's shard matrix
# from it with `make gen-ci`. `--for '<gate-pattern>'` above still derives
# which oracles a gate PATTERN needs by globbing test/diff_compiler_*.sh
# directly — that is unchanged for now (the registry's rollout is ordered:
# generator first, done; preflight and this script's own oracle derivation
# follow in later, separate changes).
# Exit:    0 built/up-to-date; 2 opt-in skip (no clang/libgc); 1 on a build error
#          or an unrecognized flag.
# ⚠️ An UNRECOGNIZED flag is a hard error (exit 1) — it does NOT fall through to
# build-all. Only truly NO ARGS means build-all; that is intentional (#474).
set -u

# Parallel harness: cores are already busy, so Boehm marker threads only add CPU (#4088).
# A caller's own GC_MARKERS wins.
export GC_MARKERS="${GC_MARKERS:-1}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Keep the build/test write-storm OUT OF RAM (/tmp is a RAM-backed tmpfs).
. "$ROOT/test/lib_scratch.sh"
mdk_warn_if_tmp_full
BINDIR="$ROOT/test/bin"
MEDAKA="$ROOT/medaka"
EMITTER="$ROOT/medaka_emitter"
CC="${CC:-clang}"

# ── Oracle build-cost record (#2209) ────────────────────────────────────────────
# A COLD oracle build is setup cost a CI row pays before any gate runs. With
# ORACLE_TIMING_LOG=<path> set, each cold build appends one `name<TAB>ms<TAB>JOBS`
# line (a cache hit builds nothing, so records nothing); one `printf` per line keeps
# concurrent xargs workers from interleaving. `--write-timing-report <out.json>`
# wraps the log in an `oracle-cost/1` report with the same provenance block as
# run_gates.sh's `gate-cost/1` (test/gate_cost_ingest.sh admits or refuses on it),
# and writes nothing for an empty log or a narrowable pull_request run.
_now_ms() {
  _n=$(date +%s%N 2>/dev/null)
  case "$_n" in
    ''|*[!0-9]*) date +%s | awk '{ printf "%d\n", $1 * 1000 }' ;;
    *)           echo $(( _n / 1000000 )) ;;
  esac
}
_jstr() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

if [ "${1:-}" = "--record-sample" ]; then
  # The ingest refuses a whole report over one malformed row, so a clock step
  # (negative ms) or an empty field is dropped here, loudly, rather than wedging
  # the nightly collector. test/wasm/build_wasm_oracle.sh records through this too.
  case "$3" in
    ''|*[!0-9]*|0)
      echo "build_oracles: skipping timing sample for '$2': non-positive or non-numeric ms '$3'" >&2
      exit 0 ;;
  esac
  case "${4:-${JOBS:-1}}" in
    ''|*[!0-9]*)
      echo "build_oracles: skipping timing sample for '$2': non-numeric jobs '${4:-${JOBS:-1}}'" >&2
      exit 0 ;;
  esac
  if [ -n "${ORACLE_TIMING_LOG:-}" ]; then
    printf '%s\t%s\t%s\n' "$2" "$3" "${4:-${JOBS:-1}}" >>"$ORACLE_TIMING_LOG"
  fi
  exit 0
fi

if [ "${1:-}" = "--write-timing-report" ]; then
  out="$2"
  _ev="${GITHUB_EVENT_NAME:-local}"
  case "$_ev" in pull_request|pull_request_target) exit 0 ;; esac
  [ -s "${ORACLE_TIMING_LOG:-}" ] || exit 0
  {
    echo '{'
    printf '  "schema": "oracle-cost/1",\n'
    printf '  "provenance": {\n'
    printf '    "event": "%s",\n'      "$(_jstr "$_ev")"
    printf '    "shard": "%s",\n'      "$(_jstr "${GATE_TIMING_SHARD:-local}")"
    printf '    "runId": "%s",\n'      "$(_jstr "${GITHUB_RUN_ID:-}")"
    printf '    "runAttempt": "%s",\n' "$(_jstr "${GITHUB_RUN_ATTEMPT:-}")"
    printf '    "repo": "%s",\n'       "$(_jstr "${GITHUB_REPOSITORY:-}")"
    printf '    "ref": "%s",\n'        "$(_jstr "${GITHUB_REF:-}")"
    printf '    "sha": "%s",\n'        "$(_jstr "${GITHUB_SHA:-}")"
    printf '    "date": "%s"\n'        "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '  },\n'
    printf '  "oracles": [\n'
    awk -F '\t' '{ printf "%s    {\"name\": \"%s\", \"ms\": %s, \"jobs\": %s}", (NR > 1 ? ",\n" : ""), $1, $2, $3 }' "$ORACLE_TIMING_LOG"
    printf '\n  ]\n}\n'
  } >"$out"
  echo "build_oracles: oracle cost report -> $out ($(wc -l <"$ORACLE_TIMING_LOG" | tr -d ' ') cold build(s))"
  exit 0
fi

# The multicall oracle is compiler-sized, so an optimised build of it goes through the
# compiler's own partitioned link (MEDAKA_LINK_ENTRY, test/build_native_medaka.sh)
# instead of one clang over one module.  An -O0 build has no optimiser time to split,
# and a caller's own $EMITTER is not the one that script would use.  Eight partitions
# and not one per module: this link starts with no cache to serve small ones from, and
# at one per module (~1500) it costs half as much CPU again.
_partitioned() {
  [ "$1" = oracle_multicall ] && [ "${ORACLE_OPT:--O0}" != "-O0" ] && [ "$EMITTER" = "$ROOT/medaka_emitter" ]
}

# An oracle is a program over the compiler's own modules, so in a development tree the
# builder emits it from the units the tree's build stored (MEDAKA_BUILD_BUILDER,
# `builderOf` in compiler/driver/builder_probe.mdk;
# docs/design/SEPARATE-COMPILATION-DESIGN.md §7.3): the entry and the modules edited
# since the build are lowered and compiled where a whole build lowers and compiles
# the program. A tree holds the builder's environment (.medaka/builder/probe.env)
# only while its code generator and runtime are the builder's, and CI holds none: a
# tree that edits either, and CI, build every oracle whole with the tree's own
# emitter, as ORACLE_FROM_UNITS=0 does anywhere. The symbol profilers are linked
# without LTO over a runtime object of their own (see --build-one) and are built
# whole.
_from_units() {
  [ "${ORACLE_FROM_UNITS:-1}" != 0 ] && [ -z "${CI:-}" ] \
    && [ -f "$ROOT/.medaka/builder/probe.env" ] || return 1
  case "$1" in profile_main | profile_modules_main | profile_eval_main) return 1 ;; esac
  return 0
}

# ── Parallel worker mode ───────────────────────────────────────────────────────
# The script re-invokes itself as `sh "$0" --build-one <entry>` under an xargs -P
# pool (see the main loop). Each build is collision-free: the emitter reads shared
# source read-only; the per-entry .ll temp is keyed by the entry's unique basename;
# GC detection here uses `brew --prefix` (no shared temp file). So N builds run
# concurrently with no interference. Worker exits 0 on success, 1 on failure.
if [ "${1:-}" = "--build-one" ]; then
  e="$2"
  src="$ROOT/compiler/entries/$e.mdk"
  out="$BINDIR/$e"
  # A fresh worktree/clone has no test/bin (it is not committed). The MAIN path
  # mkdir's it, but this worker path did not — so `--build-one` on a fresh tree died
  # with `cannot create .../test/bin/<e>.buildlog: Directory nonexistent`, and then a
  # SECOND, misleading error (`tail: cannot open ... buildlog`) hid the real cause.
  # Reported by two separate agents who each lost time to it.
  mkdir -p "$BINDIR"
  # test/bin/<e> may be a hardlink to the multicall oracle; unlink it so this
  # build makes a new file instead of writing through every linked name.
  rm -f "$out"
  printf 'building    %s ...\n' "$e"
  _t0=$(_now_ms)
  # The symbol profilers are read by the stage/interpreter scaling gates through
  # Callgrind's per-symbol attribution, so valgrind must be able to read their symbol
  # tables. valgrind 3.22 (CI's Ubuntu) reads none from some lld ThinLTO layouts and
  # reports every function as a bare address, and whether a build lands on such a
  # layout moves with unrelated code size. `medaka build` picks ThinLTO whenever clang
  # can find ld.lld, so these probes are linked plain on every box. The shared
  # MEDAKA_RT_OBJ / MEDAKA_PRELUDE_OBJ were compiled for the detected link mode (bitcode
  # under ThinLTO), so these builds compile their own instead.
  case "$e" in
    profile_main | profile_modules_main | profile_eval_main) set -- MEDAKA_NO_LTO=1 MEDAKA_RT_OBJ= MEDAKA_PRELUDE_OBJ= ;;
    *) set -- ;;
  esac
  if _partitioned "$e"; then
    if ! MEDAKA_LINK_ENTRY="$src" CLI_OPT="$ORACLE_OPT" MEDAKA_CODEGEN_PARTS="${MEDAKA_CODEGEN_PARTS:-8}" sh "$ROOT/test/build_native_medaka.sh" "$out" >"$BINDIR/$e.buildlog" 2>&1; then
      echo "FAIL: could not native-compile $e:" >&2; tail -8 "$BINDIR/$e.buildlog" >&2; exit 1
    fi
    tail -1 "$BINDIR/$e.buildlog"
  elif _from_units "$e"; then
    # No emitter and no prelude object are named: either is a way to build the
    # program whole, and the build would take it.
    if ! ( cd "$ROOT" && unset MEDAKA_EMITTER MEDAKA_PRELUDE_OBJ \
           && MEDAKA_ROOT="$ROOT" MEDAKA_BUILD_BUILDER=1 MEDAKA_CLANG_OPT="${ORACLE_OPT:--O0}" "$MEDAKA" build --allow-internal "$src" -o "$out" ) >"$BINDIR/$e.buildlog" 2>&1; then
      echo "FAIL: could not native-compile $e:" >&2; tail -8 "$BINDIR/$e.buildlog" >&2; exit 1
    fi
  elif ! ( cd "$ROOT" && env "$@" MEDAKA_ROOT="$ROOT" MEDAKA_EMITTER="$EMITTER" MEDAKA_CLANG_OPT="${ORACLE_OPT:--O0}" "$MEDAKA" build --allow-internal "$src" -o "$out" ) >"$BINDIR/$e.buildlog" 2>&1; then
    echo "FAIL: could not native-compile $e:" >&2; tail -8 "$BINDIR/$e.buildlog" >&2; exit 1
  fi
  [ -x "$out" ] || { echo "FAIL: $e build produced no binary" >&2; tail -8 "$BINDIR/$e.buildlog" >&2; exit 1; }
  rm -f "$BINDIR/$e.buildlog"
  sh "$0" --record-sample "$e" "$(( $(_now_ms) - _t0 ))" "${JOBS:-1}"
  printf 'built       %s\n' "$e"
  exit 0
fi

# ── Entries the step-1 OCaml-free gates need (one per line; no extension) ──────
#   eval_run_main     — diff_compiler_eval (=== EVAL === goldens)
#   eval_run_batch    — diff_compiler_eval (=== EVAL === goldens)
#   core_ir_run_main  — diff_compiler_eval (=== EVAL === goldens)
#   ── Phase 2 §2a value gates (eval / core-ir / llvm), goldens = .eval.golden
#      (llvm's own goldens are .native.golden as of #559 — see below) ──
#   ── The thirteen oracles below, plus the three above, are read by ONE gate,
#      the native 18-row sweep diff_compiler_eval (test/diff_compiler_eval_test.mdk,
#      16 oracles total), which replaced the eighteen per-(oracle, corpus) scripts
#      across #2593's slices.  --for derives them by
#      grepping that module for its `test/bin/<name>` literals, exactly as it
#      does for a .sh gate. ──
#   eval_main             — diff_compiler_eval
#   eval_prelude_main     — diff_compiler_eval
#   eval_prelude_batch    — diff_compiler_eval
#   eval_dict_main        — fuzz_diff.sh (differential oracle) + capture_goldens.sh
#                           (regenerates eval_dict_fixtures/*.eval.golden for the batch
#                            gate). Its own single-file gate migrated to the snapshot
#                            # EVAL section (the eval_dict_fixtures family of
#                            diff_compiler_snapshot_frontend_test.mdk), #81 R6.
#   eval_dict_batch       — diff_compiler_eval
#   eval_typed_main       — capture_goldens.sh (regenerates eval_typed_fixtures/
#                            *.eval.golden for the batch gate). Its own single-file gate
#                            migrated to the snapshot # EVAL section (the
#                            eval_typed_fixtures family of
#                            diff_compiler_snapshot_frontend_test.mdk), #81 R6.
#   eval_typed_batch      — diff_compiler_eval
#   eval_typed_modules_main — diff_compiler_eval
#   eval_modules_main     — diff_compiler_eval
#   core_ir_main          — diff_compiler_eval
#   core_ir_prelude_main  — diff_compiler_eval
#   core_ir_typed_main    — diff_compiler_eval
#   core_ir_roundtrip_main — diff_compiler_eval
#   core_ir_modules_main  — diff_compiler_eval
#   core_ir_typed_modules_main — diff_compiler_core_ir_typed_modules.sh (#1608): the
#                           FOURTH engine arm — cevalModules driven over MARKED +
#                           TYPECHECKED trees.  core_ir_modules_main runs the same
#                           driver on the desugar+annotate-only path, so no Route is
#                           ever stamped there and that gate cannot see a dispatch
#                           defect in either direction.
#   llvm_emit_main        — diff_compiler_llvm.sh        (emit → clang → run vs .native.golden)
#   llvm_emit_typed_main  — diff_compiler_llvm_typed.sh
#   core_ir_dict_pp_main  — diff_compiler_llvm_typed.sh CAPTURE=1 (#485): the typed
#                           Core-IR tree-walker oracle the gate's .eval.golden files
#                           are captured FROM (see STAGE2-DESIGN.md §2.4a; the gate's
#                           own CAPTURE branch cross-checks it against compiled
#                           `self` output before writing, so a known oracle gap —
#                           e.g. a Unit-typed `main`, STAGE2-DESIGN.md 2.4a-9 (ff) —
#                           is reported, never silently written)
#   llvm_emit_modules_main — diff_compiler_llvm_modules.sh
#   eval_autoprint_main   — lib_engines_differential.sh    (the INTERPRETER arm of the
#                           3-engine differential: `medaka run`'s exact eval path plus
#                           driver/main_autoprint's value-main wrap, so eval honours the
#                           same auto-print contract `medaka build` and wasm_emit do)
#   vm_autoprint_main     — VM arm of the engines parts: checked preparation,
#                           explicit phase reports, initialization and execution.
#   ── Phase 2 §2b front-end gates, goldens captured from dev probes ──
#   lex_main              — diff_compiler_fmt (the lex_files row of test/diff_compiler_fmt_test.mdk) / bootstrap_lex.sh
#                           (diff_compiler_lexer.sh MIGRATED to the # TOKENS section of
#                           test/diff_compiler_snapshot_frontend_test.mdk, #81 R4; lex_main
#                           survives because those three still drive it)
#   parse_main            — diff_compiler_check (test/diff_compiler_check_test.mdk):
#                           a sibling test, not a Row/Leg — the driver's pass condition
#                           is a non-zero exit, the opposite of every Row's.
#   parse_result_main     — diff_compiler_check, same file, same reason.
#   (parse/desugar/mark:  MIGRATED to test/diff_compiler_snapshot_frontend_test.mdk — the
#                         snapshot runner calls the stages in-process, so those five
#                         gates need no probe binary at all.  parse_main survives only
#                         because diff_compiler_check still drives it.)
#   resolve_main          — diff_compiler_check, same file: a Row over resolveLeg.
#   resolve_batch         — diff_compiler_check, same file, batched.
#   resolve_modules_main  — diff_compiler_check, same file: a Row over the
#                           `OrderedModules`-shaped resolve_module_fixtures.
#   ── Phase 2 §2b typecheck/check/error gates ──
#   typecheck_main          — diff_compiler_fmt (the typecheckErrorFailures row
#                             of test/diff_compiler_fmt_test.mdk)
#                             (was also _typecheck.sh + _panic_errors.sh — migrated to the
#                              TYPES snapshot families of
#                              diff_compiler_snapshot_frontend_test.mdk, #81 R5;
#                              and _golden/_golden_batch — RETIRED #81 Stage B1: the
#                              whole-prelude-inference invariant moved to the single
#                              `prelude` snapshot family dump, per-fixture user
#                              schemes to # TYPES_USER; typecheck_golden_batch had no other
#                              consumer, so its oracle + entry source went with them)
#   check_main              — diff_compiler_fmt (typecheckErrorFailures driver B) / diff_compiler_check
#   check_batch             — diff_compiler_check (batched leg)
#   check_modules_main      — diff_compiler_check (multi-module leg)
#   check_all_main          — diff_compiler_selfproc.sh (LEG A)
#   check_match_main        — diff_compiler_check (match-exhaustiveness leg)
#   lint_main               — diff_compiler_fmt (the lint row of
#                             test/diff_compiler_fmt_test.mdk; added by the lint workstream)
#   diagnostics_project_main — diff_compiler_fmt (analyzeProjectFixtureFailures,
#                             test/diff_compiler_fmt_test.mdk)
#   ── Phase 2 §2c tooling gates (fmt/new/test/repl/lsp) ──
#   fmt_main    — diff_compiler_fmt (the fmt row of test/diff_compiler_fmt_test.mdk: native host vs .fmt.golden)
#   new_main    — diff_compiler_fmt (its scaffold block: native scaffold tree vs golden tree)
#   test_main   — diff_compiler_fmt (the test_main row of test/diff_compiler_fmt_test.mdk: native test report vs .test.golden)
#   repl_main   — diff_compiler_fmt (the repl row of test/diff_compiler_fmt_test.mdk; SKIPPED re-root; see capture_goldens.sh)
#   (lsp_main is NOT a build target: `medaka build lsp_main.mdk` fails the native G1
#    typecheck gate — tools.lsp imports don't resolve under the build path's roots.
#    The 3 lsp gates stay on the OCaml oracle.  See REROOT-PLAN STOP guardrail.)
ENTRIES="eval_run_main eval_run_batch core_ir_run_main \
eval_main eval_prelude_main eval_prelude_batch \
eval_dict_main eval_dict_batch eval_typed_main eval_typed_batch \
eval_typed_modules_main eval_modules_main eval_autoprint_main vm_autoprint_main vm_object_main vm_split_main package_main \
core_ir_main core_ir_prelude_main core_ir_typed_main core_ir_roundtrip_main core_ir_modules_main \
core_ir_typed_modules_main \
core_ir_dict_pp_main \
llvm_emit_main llvm_emit_typed_main llvm_emit_modules_main \
wasm_emit_typed_main wasm_emit_modules_main playground_main \
llvm_bootstrap_lex_main \
lex_main parse_main parse_result_main \
resolve_main resolve_batch resolve_modules_main \
typecheck_main check_main check_batch \
check_modules_main check_all_main check_match_main lint_main lint_fix_main \
check_one_diags_main \
diagnostics_project_main \
fmt_main new_main test_main repl_main fuzz_gen_main \
 profile_main profile_modules_main profile_eval_main refindex_main"

# ── --list : print every oracle name this script knows how to build ───────────
# Derived from $ENTRIES (the single source of truth a few lines up), never
# hand-maintained — so it cannot drift from what --build-one/--for actually see.
# Needs no clang/libgc (runs before that check) and builds nothing.
if [ "${1:-}" = "--list" ]; then
  printf '%s\n' $ENTRIES
  exit 0
fi

# ── The multicall oracle ───────────────────────────────────────────────────────
# Every ENTRIES oracle except MULTICALL_SINGLES is served by ONE binary,
# test/bin/oracle_multicall (compiler/entries/oracle_multicall.mdk), hardlinked as
# test/bin/<entry>; it dispatches on the name it was run by.  One build costs about
# twice the largest single entry, so the default and `--for` paths build it
# whenever any covered name is missing or stale, and CI builds it once per run in
# ci.yml's `oracles` job; gate rows only link it (`--link-multicall`).
#
# The singles are built alone: the symbol profilers link without LTO so callgrind
# can attribute symbols (see --build-one).
#
# Links are HARDLINKS: the dispatcher reads executablePath (), which resolves a
# symlink to oracle_multicall.  Every name shares one inode and one mtime, so
# run_gates.sh's stale check sees the whole set go stale together.  A name is
# unlinked before anything is written to it (`--build-one` does the same), since
# writing through a hardlink would rewrite every name.
#
# compiler/entries/oracle_multicall.mdk's arms must equal `--multicall-names`;
# test/check_build_oracles_for_consistency.sh fails when they differ.
MULTICALL=oracle_multicall
MULTICALL_SINGLES="profile_main profile_modules_main profile_eval_main"
# --for and --build-multicall narrow ENTRIES; the multicall always covers all.
ALL_ENTRIES="$ENTRIES"

_multicall_names() {
  for _e in $ALL_ENTRIES; do
    case " $MULTICALL_SINGLES " in *" $_e "*) ;; *) echo "$_e" ;; esac
  done
}

_is_multicall() {
  case " $MULTICALL_SINGLES " in *" $1 "*) return 1 ;; esac
  case " $ALL_ENTRIES " in *" $1 "*) return 0 ;; esac
  return 1
}

_link_multicall() {
  [ -x "$BINDIR/$MULTICALL" ] || {
    echo "FAIL: $BINDIR/$MULTICALL is missing, so there is nothing to link" >&2; return 1; }
  _nl=0
  for _e in $(_multicall_names); do
    rm -f "$BINDIR/$_e"
    ln -f "$BINDIR/$MULTICALL" "$BINDIR/$_e" || {
      echo "FAIL: could not hardlink $BINDIR/$_e to $MULTICALL" >&2; return 1; }
    _nl=$((_nl + 1))
  done
  printf 'linked      %s oracle names -> %s\n' "$_nl" "$MULTICALL"
}

if [ "${1:-}" = "--multicall-names" ]; then
  _multicall_names
  exit 0
fi

if [ "${1:-}" = "--link-multicall" ]; then
  mkdir -p "$BINDIR"
  _link_multicall || exit 1
  exit 0
fi

# ── --deps <entry> : print the entry's transitive .mdk import closure ──────────
# (#1534) `--build-one`/`FORCE=1` answer "did a rebuild happen", not "does this
# entry's import graph actually reach file Y" — `FORCE=1` rebuilds
# unconditionally regardless of closure membership, and even without `FORCE`
# the staleness check ($newest_src, above) compares against the newest mtime
# across the WHOLE compiler/+stdlib/+runtime tree, not this entry's specific
# transitive imports. So there was no cheap way to answer "does oracle X
# depend on file Y" short of hand-reading the entry's `import` chain.
#
# Reuses the loader machinery `medaka check --json` already exposes — the SAME
# module graph `medaka build` compiles (`loadProgramFilesLocatedE`,
# compiler/driver/loader.mdk) — instead of reimplementing import-graph-walking
# in shell. `check --json`'s `{"files":[...]}` envelope carries one entry per
# module in the transitive closure, each with a "file" path, REGARDLESS of
# whether that module has any diagnostics (every module gets a bucket, even a
# clean one — in compiler/driver/diagnostics.mdk `seedAll` creates the buckets
# and `cjAllToJson` serialises them).
# `check` never shells out to clang or produces a `test/bin/*` binary — only
# `medaka build` does — so this is a genuine no-build discriminator: it needs
# `./medaka` to exist (bootstrapping it if absent, same as the default path
# below) but builds no oracle and links nothing.
#
#   sh test/build_oracles.sh --deps eval_run_main | grep compiler/frontend/parser.mdk
#
# One import path per line, sorted+deduped — deliberately plain (no "note:"/
# "building" chatter) so it is pipeable/greppable, mirroring `--for --list`'s
# convention (#832).
if [ "${1:-}" = "--deps" ]; then
  e="${2:-}"
  [ -n "$e" ] || { echo "usage: $0 --deps <entry>" >&2; exit 1; }
  src="$ROOT/compiler/entries/$e.mdk"
  [ -f "$src" ] || { echo "FAIL: missing entry $src" >&2; exit 1; }
  if [ ! -x "$MEDAKA" ]; then
    echo "native medaka absent — bootstrapping via 'make medaka' (OCaml-free) ..." >&2
    ( cd "$ROOT" && make medaka ) >&2 || { echo "FAIL: could not build ./medaka" >&2; exit 1; }
  fi
  [ -x "$MEDAKA" ] || { echo "FAIL: ./medaka still missing" >&2; exit 1; }
  ( cd "$ROOT" && MEDAKA_ROOT="$ROOT" "$MEDAKA" check --json --allow-internal "$src" 2>/dev/null ) \
    | grep -oE '"file":"[^"]*"' \
    | sed -E 's/^"file":"//; s/"$//' \
    | sort -u
  exit 0
fi

# ── Catch-all: an UNRECOGNIZED first arg is an error, not a silent build-all ───
# (#474). Before this fix, a typo'd or unimplemented flag (`--help`, `--list`
# before this fix existed, any fat-fingered `--build-one`/`--for`) fell through
# every `if` below and landed on the default path: build ALL of $ENTRIES,
# spawning the xargs -P pool that AGENTS.md documents as having killed agents.
# `--build-one` is handled (and exits) above this point; `--deps` is handled
# (and exits) just above; `--for` is handled (and does NOT shift $1 away)
# below — so by the time this case runs, the only LEGITIMATE values left for
# $1 are unset/empty (build-all — must stay that way) or `--for` (falls
# through on purpose to the block that consumes it).
case "${1:-}" in
  ''|--for|--build-multicall) ;;
  *)
    echo "FAIL: unknown argument: ${1:-}" >&2
    echo "usage: $0 [--list | --build-one <entry> | --deps <entry> | --for ['--list'] '<gate-pattern>' ... |" >&2
    echo "          --build-multicall | --link-multicall | --multicall-names]" >&2
    echo "       (no args = build all $(printf '%s\n' $ENTRIES | grep -vc '^$') oracles)" >&2
    exit 1
    ;;
esac

# ── `--for --list <pattern>...` : DERIVE ONLY, print names, build nothing (#832) ──
#
# `--for '<pattern>'` alone always went straight at compiling: the ONLY way to see
# which oracles a pattern resolves to (without actually building them) was to read
# the "building N of M oracles" count off stderr, or add a throwaway `echo`/`set -x`
# probe. That friction is what turned a same-family pattern mismatch during #816
# into a guessing game — each `--for 'diff_compiler_*'` run needed a separate
# `--build-one eval_modules_main` chaser before anyone could tell whether the broad
# pattern actually covered it (#832). It did (see the assert this landed alongside:
# test/check_build_oracles_for_consistency.sh) — the missing piece was never the
# derivation itself, it was having no eyes on it short of a real build.
#
# So: a peek mode, checked HERE (before the clang/libgc/medaka gates below) so it
# needs none of them — this is pure `grep`/`sed` over test/*.sh and the static
# $ENTRIES table, identical to what `--for` alone computes, just observed instead
# of consumed. `--for` (no `--list`) is UNCHANGED below.
_for_list_mode=0
if [ "${1:-}" = "--for" ] && [ "${2:-}" = "--list" ]; then
  _for_list_mode=1
fi

if [ "$_for_list_mode" -eq 0 ]; then
  # ── Opt-in skip when clang/libgc absent (mirror the other native scripts) ────
  command -v "$CC" >/dev/null 2>&1 || {
    echo "no C compiler ($CC) on PATH — skipping (opt-in)"; exit 2; }
  if [ -f "$ROOT/runtime/bdwgc/prefix/include/gc.h" ] || sh "$ROOT/runtime/bdwgc/build.sh" >/dev/null; then
    :
  elif command -v pkg-config >/dev/null 2>&1 && pkg-config --exists bdw-gc 2>/dev/null; then
    :
  elif [ -n "${GC_PREFIX:-}" ] && [ -d "${GC_PREFIX}" ]; then
    :
  elif [ -d /opt/homebrew/include/gc ] || [ -d /usr/local/include/gc ] || [ -d /usr/include/gc ]; then
    :
  else
    echo "libgc (bdw-gc) not found — skipping (opt-in; install bdw-gc or set GC_PREFIX)"; exit 2
  fi

  mkdir -p "$BINDIR"

  # ── Ensure the native compiler exists (OCaml-free; warm make path) ───────────
  if [ ! -x "$MEDAKA" ] || [ ! -x "$EMITTER" ]; then
    echo "native medaka/emitter absent — bootstrapping via 'make medaka' (OCaml-free) ..."
    ( cd "$ROOT" && make medaka ) || { echo "FAIL: could not build ./medaka"; exit 1; }
  fi
  [ -x "$MEDAKA" ] && [ -x "$EMITTER" ] || { echo "FAIL: ./medaka or ./medaka_emitter still missing"; exit 1; }
fi

# ── newest source mtime across everything an oracle links — any source newer
# than a binary => rebuild it. This MUST cover stdlib/*.mdk and runtime/*.c(.h)
# too: every test/bin/* oracle links stdlib/*.mdk and runtime/medaka_rt.c, so
# scanning only compiler/**.mdk left all 53 oracles silently stale whenever the
# stdlib or C runtime changed (a one-line bug — see AGENTS.md staleness gotcha).
# Skipped in `--for --list` mode: nothing gets staleness-compared when nothing
# gets built.
newest_src=0
if [ "$_for_list_mode" -eq 0 ]; then
  for f in $(find -H "$ROOT/compiler" "$ROOT/stdlib" -name '*.mdk' -not -name '*_test.mdk'; find "$ROOT/runtime" -name '*.c' -o -name '*.h'); do
    m=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null)
    [ "$m" -gt "$newest_src" ] && newest_src=$m
  done
fi

# ── `--for <gate-pattern>...` : build ONLY the oracles those gates actually read ──
#
# A bare build is one multicall binary linked under the names `--multicall-names`
# prints, plus one build per single-build symbol profiler.
# Before the multicall it was one medaka build + clang per oracle, which on a 2-core
# CI runner took 18+ minutes.
#
# But no gate needs every oracle. A gate names its oracle as `test/bin/<name>`, or in its
# registry row's `oracles`, so the set is derived from those two (`_gate_oracles` below). In CI the `oracles` job builds the multicall once and a row downloads it
# (ORACLE_MULTICALL_PROVIDED=1), so a row builds only the single-build oracles its
# gates read. A local `--for` builds the whole multicall plus those singles, because
# the multicall is one binary and not divisible. `test/preflight.sh` uses the same
# derivation.
#
#   sh test/build_oracles.sh --for 'diff_compiler_parse*' 'diff_compiler_fmt'
#
# The derivation is intentionally shared with preflight.sh and the CI matrix: ONE
# source of truth for "which oracle does this gate read".
# `--build-multicall`: the default build path over exactly the multicall names,
# which builds (if stale) the one binary and links them all.
if [ "${1:-}" = "--build-multicall" ]; then
  [ "${ORACLE_MULTICALL_PROVIDED:-0}" != 1 ] || {
    echo "FAIL: --build-multicall with ORACLE_MULTICALL_PROVIDED=1 asks to build what it says is provided" >&2; exit 1; }
  ENTRIES="$(_multicall_names)"
fi

if [ "${1:-}" = "--for" ]; then
  shift
  # Consume the optional `--list` sub-flag detected above (as `_for_list_mode`)
  # so it is never treated as a gate-name pattern.
  [ "${1:-}" = "--list" ] && shift
  [ "$#" -gt 0 ] || { echo "usage: $0 --for ['--list'] '<gate-pattern>' ..."; exit 1; }
  # ── Tolerate a single whitespace-joined pattern string (#743) ────────────────
  # `--for 'a b'` (one arg, space-joined — the form agents keep getting handed by
  # a copy-pasted prompt/CI line) used to resolve as ONE literal pattern named
  # "a b", match no gate file, and fall straight into the "matched no gates"
  # FAIL below with no clue why. Split every arg on whitespace before matching,
  # so both `--for 'a' 'b'` and `--for 'a b'` land on the same gate set.
  # `set -f` (noglob) guards this: an UNQUOTED word-split of a real glob
  # pattern like 'diff_compiler_parse*' would otherwise let the shell expand
  # it against $PWD before we ever get to match it against a gate filename.
  set -f
  _split=""
  for _raw in "$@"; do
    for _w in $_raw; do
      _split="$_split $_w"
    done
  done
  set -- $_split
  set +f
  # A pattern resolves against BOTH $ROOT/test/ and $ROOT/ — same rule as
  # run_gates.sh and diff_compiler_ci_shard_coverage.sh, so a shard pattern naming a
  # gate outside test/ (e.g. 'sqlite/test/*_oracle') selects the same gate set in all
  # three. A bare 'diff_compiler_*' matches nothing at the repo root, so this is
  # backwards-compatible. (Gates outside test/ read no test/bin oracle, so they
  # simply contribute none — but they must still RESOLVE, or --for would report
  # "matched no gates" for a shard whose patterns are all outside test/.)
  #
  # A `kind = "native"` registry entry (#2591) has no `.sh` for those globs to
  # find, so it resolves by registry NAME and the gate IS its `run` module. Its
  # oracles are then derived from that module the same way as from a script —
  # the `test/bin/<name>` grep below reads a `.mdk` as happily as a `.sh`, which
  # is why a native runner must spell its oracle paths literally. A native gate
  # that reads none simply contributes none — but it must still RESOLVE, or
  # `--for` would report "matched no gates" for a diff whose whole derived
  # pattern set is native, and preflight would abort on it.
  #
  # `_native_rows` (one line per row: "<name> <repo-relative run path>") is
  # defined in test/gate_native_rows.sh, sourced here rather than pasted, so
  # this script cannot drift from run_gates.sh's and preflight.sh's copies
  # (#2636) — this script also runs before any binary exists.
  . "$ROOT/test/gate_native_rows.sh"
  _native_pairs="$(_native_rows | tr ' ' ':')"
  _gates=""
  for _pat in "$@"; do
    for _g in "$ROOT"/test/$_pat.sh "$ROOT"/$_pat.sh; do
      [ -f "$_g" ] || continue
      case " $_gates " in *" $_g "*) ;; *) _gates="$_gates $_g" ;; esac
    done
    set -f          # a registry row must not be pathname-expanded on the split
    for _row in $_native_pairs; do
      case "${_row%%:*}" in
        $_pat)
          _ng="$ROOT/${_row#*:}"
          [ -f "$_ng" ] || continue
          case " $_gates " in *" $_ng "*) ;; *) _gates="$_gates $_ng" ;; esac ;;
      esac
    done
    set +f
  done
  if [ -z "$_gates" ]; then
    echo "FAIL: --for matched no gates: $*" >&2
    echo "  hint: each pattern is a SEPARATE quoted arg -- \`--for 'a' 'b'\`, not \`--for 'a b'\`" >&2
    echo "        (a single whitespace-joined arg IS split automatically now — #743 — so this" >&2
    echo "        usually means a genuine typo, not that shape)" >&2
    echo "  example valid gate names: diff_compiler_check, diff_compiler_fmt" >&2
    echo "  list every gate name a pattern resolves to (builds nothing): $0 --for --list '<pattern>' ..." >&2
    exit 1
  fi
  # The oracles one gate reads: the `test/bin/<name>` paths in its text, plus its registry
  # row's `oracles`. The row covers a gate that reaches a probe through a helper and so
  # never spells the path. `medaka gate` selects from the same union.
  _oracle_table="$(_oracle_rows)"
  _gate_oracles() {
    {
      grep -ohE 'test/bin/[a-z_0-9]+' "$1" 2>/dev/null | sed 's|test/bin/||'
      printf '%s\n' "$_oracle_table" |
        awk -v r="${1#"$ROOT"/}" '$1 == r { for (i = 2; i <= NF; i++) print $i }'
    } | sort -u
  }
  _sel=""
  _foreign=""
  for _g in $_gates; do
    for _o in $(_gate_oracles "$_g"); do
      # only accept names that are real entries — a gate may mention a path we
      # don't build, and silently "building" a non-entry would be a lie.
      case " $ENTRIES " in
        *" $_o "*) case " $_sel " in *" $_o "*) ;; *) _sel="$_sel $_o" ;; esac ;;
        # A test/bin/<name> this script does NOT know how to build. Until 2026-07-13 we
        # DROPPED these silently — and that is a phantom-FAIL generator, because the gate
        # still READS them. The emit probes (llvm_emit_main, wasm_emit_typed_main,
        # wasm_emit_modules_main) are not in ENTRIES at all; they are built by
        # test/wasm/build_wasm_oracle.sh. So the documented fresh-worktree recipe
        # (`--for 'diff_compiler_*'`) left diff_compiler_tmc_parity with no probes and it
        # failed with "missing test/bin/wasm_emit_modules_main" — a red gate for no reason,
        # on a clean tree, following the instructions. An agent lost time to exactly this.
        #
        # Dropping is still the right behavior (we genuinely cannot build them here). SAYING
        # NOTHING was the bug. Now it names them and names the script that does build them.
        *) case " $_foreign " in *" $_o "*) ;; *) _foreign="$_foreign $_o" ;; esac ;;
      esac
    done
  done
  # ── `--list`: print the derived set, build nothing (#832) ────────────────────
  # Plain names, one per line, sorted — deliberately no "note:"/"building N of M"
  # chatter, so this is pipeable/diffable (see
  # test/check_build_oracles_for_consistency.sh, which diffs two of these).
  if [ "$_for_list_mode" -eq 1 ]; then
    printf '%s\n' $_sel | sort
    exit 0
  fi
  # ── "needs no oracles" IS NOT "pattern matched nothing" ──────────────────────
  #
  # This used to `exit 1` with "FAIL: --for selected no oracles", conflating two
  # conditions that could not be more different:
  #
  #   pattern matched NO GATES        -> a typo. A real error. Still fails loudly,
  #                                      via the `_gates` check above.
  #   gates matched, need NO ORACLES  -> a legitimate no-op. Must SUCCEED.
  #
  # Plenty of gates drive ./medaka directly and reference zero test/bin/* probes:
  # diff_compiler_run_check_agreement, build_cmd, native_fixtures/run, and all 22
  # sqlite/test/*oracle gates. Failing on those broke two things at once — a CI shard
  # made only of such gates went red for having nothing to build, and `make preflight`
  # DIED on its single most common workflow: "I fixed a compiler bug, so I added a
  # regression fixture", which now correctly derives 1 consuming gate instead of 83 and
  # then fell over here if that gate happened to need no oracle.
  if [ -z "$_sel" ]; then
    for _g in $_gates; do
      # A `kind = "native"` gate's `$_g` is its `.mdk` module path, not a `.sh`
      # -- `basename "$_g" .sh` is a no-op on it and would label the gate by
      # its FILENAME (e.g. `effect_set_domain_test.mdk`) instead of the
      # registry NAME (`effect_set_domain`) every other consumer uses. Look
      # the name up in `_native_pairs` by its `run` path before falling back.
      case "$_g" in
        *.sh) _glabel="$(basename "$_g" .sh)" ;;
        *)
          _grel="${_g#"$ROOT"/}"
          _glabel=""
          set -f
          for _grow in $_native_pairs; do
            case "${_grow#*:}" in
              "$_grel") _glabel="${_grow%%:*}" ;;
            esac
          done
          set +f
          [ -n "$_glabel" ] || _glabel="$(basename "$_g")" ;;
      esac
      if [ -n "$_foreign" ]; then
        echo "--for: $_glabel needs no oracle this script builds."
      else
        echo "--for: $_glabel needs no oracles (drives ./medaka directly)."
      fi
    done
    if [ -n "$_foreign" ]; then
      echo "note: these gates read probe binaries this script does not build:$_foreign"
      echo "      build them with:  sh test/wasm/build_wasm_oracle.sh"
    fi
    echo "nothing to build."
    exit 0
  fi
  if [ -n "$_foreign" ]; then
    echo "note: these gates also read probe binaries this script does not build:$_foreign"
    echo "      build them with:  sh test/wasm/build_wasm_oracle.sh"
    echo "      (skipping them here is correct — but they are NOT optional for those gates.)"
  fi
  printf 'building %s of %s oracles (only what these gates read)\n' \
    "$(printf '%s\n' $_sel | grep -vc '^$')" "$(printf '%s\n' $ENTRIES | grep -vc '^$')"
  ENTRIES="$_sel"
fi

# ── Worklist: which entries actually need (re)building ─────────────────────────
# The probe entries are COMPILER internals (compiler/entries/*) whose graphs use
# the internal-only array-kernel externs (arrayGetUnsafe, …); the worker passes
# --allow-internal so the resolve-phase guard trusts them (part of this project).
#
# A multicall name is never a work item of its own: if any is missing or stale,
# the one multicall binary is (re)built when it is itself stale, and every name
# is relinked after the pool.  Under ORACLE_MULTICALL_PROVIDED=1 (a CI row that
# downloaded the multicall and ran `--link-multicall`) they are skipped
# outright: a row must not decide from mtimes, which artifact extraction sets.
worklist=""
uptodate=0
provided=0
_mc_need=0
for e in $ENTRIES; do
  src="$ROOT/compiler/entries/$e.mdk"
  out="$BINDIR/$e"
  [ -f "$src" ] || { echo "FAIL: missing entry $src"; exit 1; }
  if _is_multicall "$e"; then
    if [ "${ORACLE_MULTICALL_PROVIDED:-0}" = 1 ]; then
      [ -x "$out" ] || {
        echo "FAIL: ORACLE_MULTICALL_PROVIDED=1 but $out is not linked; run --link-multicall first"; exit 1; }
      provided=$((provided+1)); printf 'provided    %s\n' "$e"; continue
    fi
    if [ "${FORCE:-0}" != "1" ] && [ -x "$out" ]; then
      bm=$(stat -c %Y "$out" 2>/dev/null || stat -f %m "$out" 2>/dev/null)
      if [ "$bm" -ge "$newest_src" ]; then
        uptodate=$((uptodate+1)); printf 'up-to-date  %s\n' "$e"; continue
      fi
    fi
    _mc_need=1
    continue
  fi
  if [ "${FORCE:-0}" != "1" ] && [ -x "$out" ]; then
    bm=$(stat -c %Y "$out" 2>/dev/null || stat -f %m "$out" 2>/dev/null)
    if [ "$bm" -ge "$newest_src" ]; then
      uptodate=$((uptodate+1)); printf 'up-to-date  %s\n' "$e"; continue
    fi
  fi
  worklist="$worklist $e"
done
if [ "$_mc_need" = 1 ]; then
  _mc_bin="$BINDIR/$MULTICALL"
  _mc_fresh=0
  if [ "${FORCE:-0}" != "1" ] && [ -x "$_mc_bin" ]; then
    bm=$(stat -c %Y "$_mc_bin" 2>/dev/null || stat -f %m "$_mc_bin" 2>/dev/null)
    [ "$bm" -ge "$newest_src" ] && _mc_fresh=1
  fi
  [ "$_mc_fresh" = 1 ] || worklist="$MULTICALL $worklist"
fi

# ── CI FAST PATH: precompile the C runtime object ONCE ─────────────────────────
# Every --build-one worker otherwise recompiles the byte-identical
# runtime/medaka_rt.c from scratch (~0.6s of clang each). Precompile it ONCE at the
# SAME opt level the workers link at (ORACLE_OPT, default -O0 — CRITICAL: a mismatch
# would make the object incompatible), then export MEDAKA_RT_OBJ; each worker
# inherits it (env passes through `sh "$0" --build-one`) and LINKS the object rather
# than recompiling. The compiler emits the object (`--emit-rt-obj`) with exactly the
# flags its own link uses, so it can't drift; inline-vs-prebuilt is proven
# byte-identical by test/diff_compiler_rt_obj.sh. Best-effort: on failure we don't
# export it and every build falls back to the (unchanged) inline compile.
#
# ── CI FAST PATH #2: precompile the PRELUDE object ONCE (issue #118) ───────────
# Same trick, one level up, and a bigger win: the prelude is 88% of a small
# program's emitted IR, so without this every worker hands clang ~10k lines of
# identical prelude to re-optimise. Precompiled at the SAME ORACLE_OPT the workers
# link at (the same CRITICAL constraint as the runtime object: the compiler reads
# MEDAKA_CLANG_OPT for both, so a mismatch cannot arise as long as both are built
# with the same value here). Two link paths, identically-behaving programs — proven
# by test/diff_compiler_prelude_obj.sh. Best-effort, exactly as above.
_plain_work=0
for e in $worklist; do _partitioned "$e" || _from_units "$e" || _plain_work=1; done
if [ "$_plain_work" = 1 ]; then
  _rtobjdir="$(mktemp -d)"
  trap 'rm -rf "$_rtobjdir"' EXIT
  _rtobj="$_rtobjdir/medaka_rt.o"
  if ( cd "$ROOT" && MEDAKA_ROOT="$ROOT" MEDAKA_EMITTER="$EMITTER" MEDAKA_CLANG_OPT="${ORACLE_OPT:--O0}" \
         "$MEDAKA" build --emit-rt-obj "$_rtobj" ) >/dev/null 2>&1 && [ -f "$_rtobj" ]; then
    export MEDAKA_RT_OBJ="$_rtobj"
  fi
  _preludeobj="$_rtobjdir/prelude.o"
  if ( cd "$ROOT" && MEDAKA_ROOT="$ROOT" MEDAKA_EMITTER="$EMITTER" MEDAKA_CLANG_OPT="${ORACLE_OPT:--O0}" \
         "$MEDAKA" build --emit-prelude-obj "$_preludeobj" ) >/dev/null 2>&1 && [ -f "$_preludeobj" ]; then
    export MEDAKA_PRELUDE_OBJ="$_preludeobj"
  fi
fi

# ── Parallel build via an xargs -P job pool ────────────────────────────────────
# Default concurrency = logical CPU count (override with JOBS=n). Each build is a
# self-reinvocation (`sh "$0" --build-one <e>`); xargs exits non-zero if any fails.
JOBS="${JOBS:-$(sysctl -n hw.logicalcpu 2>/dev/null || nproc 2>/dev/null || echo 4)}"
export JOBS
built=0
rc=0
if [ -n "$worklist" ]; then
  built=$(printf '%s\n' $worklist | wc -l | tr -d ' ')
  printf '%s\n' $worklist \
    | xargs -P "$JOBS" -n 1 sh "$0" --build-one \
    || rc=$?
fi
[ "$rc" = 0 ] || { echo "FAIL: one or more oracle builds failed (see FAIL lines above)"; exit 1; }
if [ "$_mc_need" = 1 ]; then
  _link_multicall || exit 1
fi

printf '\noracles ready in %s (%d built, %d up-to-date, %d provided, JOBS=%s)\n' "$BINDIR" "$built" "$uptodate" "$provided" "$JOBS"
