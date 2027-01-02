#!/bin/sh
# preflight.sh — the LOCAL agent loop. Fast, targeted, and deliberately INCOMPLETE.
#
#   sh test/preflight.sh [base-ref]        # default base: origin/main (NOT `main` — #560)
#   sh test/preflight.sh --vs-base <gate>  # was this red gate red before this branch?
#                                          # (test/gate_vs_base.sh)
#   PREFLIGHT_INLANG_ONLY=1 sh test/preflight.sh [base-ref]
#                                          # only the `make test` files the diff reaches,
#                                          # on the ./medaka there is (make preflight-inlang)
#
# WHY THIS EXISTS
# ---------------
# An agent that changes `parser.mdk` used to run `FORCE=1 build_oracles.sh`, which
# builds ALL 54 oracle binaries (54 × `medaka build` + clang) when it needs FOUR.
# On a shared box with several agents that is the single biggest source of CPU
# waste. This script derives the gate set from the DIFF, derives the oracle set from
# those gates, and builds only what it needs.
#
# ⚠️ THIS IS A FILTER, NOT AN AUTHORITY. ⚠️
# ------------------------------------------
# It runs a SUBSET. A green preflight does NOT mean the change is good — it means
# the change did not break the gates most likely to notice. **CI, running the FULL
# suite on a pull request, is the authority.** Nothing merges on a green preflight.
#
# That distinction is load-bearing. This project's whole testing overhaul exists
# because the suite used to report green while silently testing nothing (a missing
# oracle exited 2 = SKIP != FAIL; a gate that could not even be parsed by dash was
# counted as "skipped" for months). A targeted local run RE-INTRODUCES exactly that
# hazard if anyone mistakes it for the real suite. So this script ENDS by printing
# what it did not run. Do not make it quiet.
#
# WHAT IT DELIBERATELY SKIPS (CI runs these):
#   * diff_compiler_engines_part* — the whole three-engine fixture corpus × clang. The clang
#     storm, and the most expensive gate in the tree: minutes on a shared box. (Neither
#     the fixture count nor the wall time is written down here on purpose — the gate
#     derives and prints its own live count, and the time is whatever your box does
#     today. Measure it; do not trust a cardinal in a comment.)
#     ⚠️ That skip lives in ONE place — the LOCAL_SKIP block, which is BELOW the
#     PREFLIGHT_DRY exit. It must never be expressed in the selection: CI reads that
#     to narrow its PR run, so a "local" skip written there is not local. See
#     #402 and the LOCAL_SKIP comment.
#   * selfcompile_build_fixpoint — minutes. Derived only for a BACKEND or seed
#                               change, because for the emitter it is the decisive
#                               gate. selfcompile_fixpoint, the same check over the
#                               bootstrap driver, is nightly.
#   * the full diff_compiler_* suite — CI shards it across hosted runners for free.
#     (How many gates that is: `ls test/diff_compiler_*.sh | wc -l`. How many gate
#     scripts exist in the tree at all, shard coverage included:
#     `sh test/diff_compiler_ci_shard_coverage.sh | grep TOTAL`. Both drift with every
#     gate added, so this file names the derivation and never the number.)
set -u

# Parallel harness: cores are already busy, so Boehm marker threads only add CPU (#4088).
# A caller's own GC_MARKERS wins.
export GC_MARKERS="${GC_MARKERS:-1}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Keep the build/test write-storm OUT OF RAM (/tmp is a RAM-backed tmpfs).
. "$ROOT/test/lib_scratch.sh"
mdk_warn_if_tmp_full
if [ "${1:-}" = "--vs-base" ]; then
  shift
  exec sh "$ROOT/test/gate_vs_base.sh" "$@"
fi
BASE_ARG="${1:-}"
cd "$ROOT" || exit 1

# Normalize the changed-path set once, then feed every derivation pass from the
# same newline-delimited file. A path can therefore never become shell syntax or
# collide with a here-document delimiter. The trap owns the only scratch path.
CHANGED_PATHS="$(mktemp "${TMPDIR:-/tmp}/medaka-preflight-changed.XXXXXX")" || {
  echo "preflight: mktemp failed while preparing changed paths" >&2
  exit 1
}
trap 'rm -rf "$CHANGED_PATHS" "$CHANGED_PATHS.index"*' EXIT HUP INT TERM

# ── Where the changed-file list comes from ───────────────────────────────────
#
# Normally: git, relative to $BASE. But CI cannot use that. On a `pull_request`
# event `actions/checkout` gives a SHALLOW checkout of the PR's MERGE ref, so
# there is no `main` branch locally and no merge-base to three-dot against; the
# `detect` job already resolves base/head SHAs (fetching them explicitly) and
# diffs them itself. PREFLIGHT_CHANGED_FILE lets it hand that list straight in.
#
# This parameterizes only the INPUT ("what changed"), never the DERIVATION
# ("which gates does that touch"). The derivation below stays the single
# implementation — CI narrowing its PR run must not become a second, drifting
# copy of this file's selection. See .github/workflows/ci.yml.
if [ -n "${PREFLIGHT_CHANGED_FILE:-}" ]; then
  [ -f "$PREFLIGHT_CHANGED_FILE" ] || {
    echo "preflight: PREFLIGHT_CHANGED_FILE='$PREFLIGHT_CHANGED_FILE' does not exist."
    exit 1
  }
  LC_ALL=C sort -u "$PREFLIGHT_CHANGED_FILE" | grep -v '^$' > "$CHANGED_PATHS"
  BASE="(PREFLIGHT_CHANGED_FILE)"
else
  # ── Which base ref? NOT `main`. ────────────────────────────────────────────
  #
  # In a worktree, `refs/heads/main` is UNMAINTAINABLE from where every agent
  # works: it is checked out in the primary tree, so `git checkout main` in an
  # agent worktree fails outright ("'main' is already used by worktree at …").
  # Nothing an agent does can advance it; it sits at whatever the last `git pull`
  # in the primary tree left, forever. `refs/remotes/origin/main` lives in the
  # same shared common dir but is refreshed by ANY fetch anywhere in the fleet —
  # including the `git merge origin/main` every agent is told to run first. So
  # origin/main is the ref the fleet actually maintains; `main` is one it cannot.
  #
  # Three-dot ALREADY handles a base that has ADVANCED past the fork point — it
  # diffs from the merge-base — so a base being "ahead" is harmless, and that is
  # why defaulting to origin/main needs no fetch to be correct. The failure is a
  # base BEHIND the fork point: the merge-base drags back, and every commit that
  # landed in between is attributed to your branch. That was #560 — a diff
  # touching only parser.mdk grew to 22 files, enrolled the wasm gates and the
  # clang storm, then exited 2 having run NOTHING. It scales with fleet
  # productivity: the more `main` lags, the more of other people's work preflight
  # blames on you.
  if [ -n "$BASE_ARG" ]; then
    BASE="$BASE_ARG"
  elif git rev-parse --verify --quiet origin/main >/dev/null 2>&1; then
    BASE="origin/main"
  elif git rev-parse --verify --quiet main >/dev/null 2>&1; then
    # Fork, or a remote not named `origin`. `main` may be right here — but we
    # cannot verify freshness without origin/main, so say so rather than imply it.
    BASE="main"
    echo "preflight: NOTE — no 'origin/main' ref; falling back to local 'main'."
    echo "preflight:   Freshness is UNVERIFIABLE without it. If 'main' is behind this"
    echo "preflight:   branch's fork point, the list below includes commits that are"
    echo "preflight:   not yours and the gate set is fiction (#560)."
  else
    BASE=""
  fi

  # An unresolvable base must not be swallowed. `git diff <bad-ref>...HEAD
  # 2>/dev/null` fails silently, leaving only working-tree changes — or none at
  # all, whereupon preflight printed "no changes — nothing to do" and exited 0
  # over real committed work. Verified against this script before the fix: a green
  # that ran nothing, the exact hazard this file's header exists to rail about.
  if [ -z "$BASE" ] || ! git rev-parse --verify --quiet "$BASE^{commit}" >/dev/null 2>&1; then
    echo "preflight: cannot resolve base ref '${BASE_ARG:-origin/main}' — refusing to guess." >&2
    echo "preflight:   A base that does not resolve yields a SILENTLY EMPTY diff, which" >&2
    echo "preflight:   would report 'nothing to do' and exit 0 over your committed work." >&2
    echo "preflight:   Fetch it (git fetch origin main), or pass one: sh test/preflight.sh <ref>" >&2
    exit 1
  fi

  # ── Staleness assert ──────────────────────────────────────────────────────
  #
  # Network-free. Compares the fork point $BASE implies against the one
  # origin/main implies, and fires ONLY when $BASE is a PROPER ANCESTOR of the
  # true fork point — i.e. provably reaches back too far and WILL invent files.
  # Vacuous (and free) on the default, where the two are the same commit.
  #
  # Deliberately not `--is-ancestor $BASE HEAD`: that proves ANCESTRY, not
  # FRESHNESS, and passes cheerfully on a stale main — which is precisely why the
  # BASE_OK assert every agent runs could never catch #560.
  #
  # A deliberately-NARROW override (say HEAD~3 on a branch with commits) is a
  # DESCENDANT of the fork point, so it correctly does not fire.
  #
  # WARN, not fail: after the default flip the answer is now CORRECT rather than
  # plausible-wrong, so the only way here is to ASK for a stale base — and
  # `make preflight BASE=main` is a documented invocation (Makefile). Hard-failing
  # a documented override on the most-run script in the repo buys a workaround,
  # not a fix. The unresolvable-base arm above still hard-fails, because that one
  # has no legitimate use and no way to be labelled.
  if git rev-parse --verify --quiet origin/main >/dev/null 2>&1; then
    mb_base="$(git merge-base "$BASE" HEAD 2>/dev/null || true)"
    mb_true="$(git merge-base origin/main HEAD 2>/dev/null || true)"
    if [ -n "$mb_base" ] && [ -n "$mb_true" ] && [ "$mb_base" != "$mb_true" ] &&
      git merge-base --is-ancestor "$mb_base" "$mb_true" 2>/dev/null; then
      echo "preflight: ⚠️  BASE '$BASE' is $(git rev-list --count "$mb_base".."$mb_true") commit(s) BEHIND"
      echo "preflight:   this branch's fork point ($(git rev-parse --short "$mb_true"))."
      echo "preflight:   The list below WILL include commits that are not yours, and the"
      echo "preflight:   derived gate set with them (#560). Prefer: sh test/preflight.sh origin/main"
      echo
    fi
  fi

  # committed-vs-base, working tree, INDEX, and untracked. `--cached` is not optional:
  # without it a fully-`git add`ed change is invisible here (working-tree diff is empty and
  # nothing is committed yet), so `preflight` printed "no changes vs main — nothing to do"
  # and exited 0 over a staged rewrite of the compiler. That is the same silent-green
  # failure as the gate-existence check below, one step earlier in the pipe.
  {
    git diff --name-only "$BASE"...HEAD 2>/dev/null
    git diff --name-only 2>/dev/null
    git diff --name-only --cached 2>/dev/null
    git ls-files -o --exclude-standard 2>/dev/null
  } | LC_ALL=C sort -u | grep -v '^$' > "$CHANGED_PATHS"
fi

# ── The record of a pass ─────────────────────────────────────────────────────
#
# `scripts/pr.sh land` warns when the head it lands has none. A pass counts for a commit
# only when the tree was that commit's, unedited, from start to end, and the diff was
# taken from no later than where the branch leaves origin/main.
_tree_is() { [ "$(git rev-parse HEAD 2>/dev/null)" = "$1" ] && [ -z "$(git status --porcelain 2>/dev/null)" ]; }
_passing=""
if [ -z "${PREFLIGHT_CHANGED_FILE:-}${PREFLIGHT_DRY:-}${PREFLIGHT_INLANG_ONLY:-}" ]; then
  _passing="$(git rev-parse HEAD 2>/dev/null)"
  _tree_is "$_passing" || _passing=""
  if git rev-parse --verify --quiet origin/main >/dev/null 2>&1; then
    git merge-base --is-ancestor "$(git merge-base "$BASE" HEAD)" "$(git merge-base origin/main HEAD)" 2>/dev/null ||
      _passing=""
  fi
fi
# _record_pass <exit code>: keep, or on a failure drop, the record of this commit.
_record_pass() {
  [ -n "$_passing" ] || return 0
  _records="$(git rev-parse --git-common-dir)/preflight-ok"
  if [ "$1" -ne 0 ]; then
    rm -f "$_records/$_passing"
  elif _tree_is "$_passing" && mkdir -p "$_records" 2>/dev/null; then
    find "$_records" -type f -mtime +30 -exec rm -f {} + 2>/dev/null
    git merge-base "$BASE" HEAD > "$_records/$_passing"
  fi
}

if [ ! -s "$CHANGED_PATHS" ]; then
  echo "preflight: no changes vs $BASE — nothing to do."
  exit 0
fi

echo "── changed vs $BASE ──────────────────────────────────────────"
sed 's/^/  /' "$CHANGED_PATHS"
echo

# ── changed path → gate patterns ─────────────────────────────────────────────
# Deliberately CONSERVATIVE: a change to an early stage cascades downstream, so we
# select downstream gates too. When in doubt, run MORE. A false positive costs
# seconds; a false negative costs a red CI and a round-trip.
pats=""
add() { case " $pats " in *" $1 "*) ;; *) pats="$pats $1" ;; esac; }

# ── fixture/golden directory → its ACTUAL consumers ──────────────────────────
#
# Naively, ANY change under a `*fixtures*`/`*goldens*` dir used to `add
# 'diff_compiler_*'` — every gate, including `diff_compiler_engines` (the whole
# fixture corpus × clang, the single most expensive gate in the tree). That is every
# well-behaved bug fix, since a regression fixture is required with every fix.
#
# Fix: derive the consuming gates from the gate SCRIPTS, same philosophy as the
# rest of this file (and `build_oracles.sh --for`) — never a hand-maintained
# fixture-dir→gate map, which drifts. AGENTS.md already prescribes this
# procedure manually ("Before touching a fixture dir, find every consumer:
# `grep -rl '<fixture_dir>' test/`. Then run all of them.") — this automates it.
#
# "gate" candidate universe. First cut was an INCLUDE-list by naming family
# (diff_compiler_*, bootstrap_*, selfcompile_*, wasm/diff_*) — wrong: this repo
# has plenty of real corpus-consuming gates outside those families
# (cross_project_deps_test.mdk reads test/cross_project_fixtures/twonames/goldens,
# check_removed_constructs_test.mdk, effect_*_domain.sh, build_construct_coverage.sh,
# manifest_emit.sh, lsp_harness.sh, assemble_check_main.sh, w1.sh, …), so an
# include-list silently produced FALSE "no consumer found" on real corpora —
# exactly the failure mode this derivation exists to prevent. An include-list
# by naming convention also rots the same way a hand-maintained map does: every
# new gate with a novel name needs a new entry.
#
# So: the universe is EVERY GATE, MINUS the scripts that are infra (build/capture/
# orchestrate/profile) rather than pass/fail regression gates over a corpus. An
# EXCLUDE-list is far more stable than an include-list — a new *gate* is added
# constantly; a new *infra utility* is not.
#
# ⚠️ The exclude-list is NOT written here. It is test/CI-COVERAGE-TOOLS.txt — see
# _gate_candidates below for why a second copy of it in this file was itself a bug.
# ── THE GATE UNIVERSE: every TRACKED-OR-UNTRACKED-NOT-IGNORED .sh in the repo
#    that is not a TOOL ─────────────────────────────────────────────────────
#
# This used to enumerate `test/*.sh` + `test/wasm/*.sh`, filtered by a hand-written
# _NONGATE list. Both halves were the same bug, and it is the bug this whole workstream
# exists to kill:
#
#   * The ROOTS were a curated pair of globs. So the derivation could not see
#     test/native_fixtures/run.sh (a SUBDIRECTORY of test/), the 22
#     sqlite/test/*oracle.sh gates, or playground/e2e/run.sh — 24 real gates. A corpus
#     consumed only by one of those derived ZERO consumers, hit the fallback, and ran
#     the full diff_compiler_* suite while proving nothing about what actually reads it.
#   * _NONGATE was a SECOND, hand-maintained copy of the tools list, free to drift from
#     test/CI-COVERAGE-TOOLS.txt — the file that already answers "is this a gate?" and
#     that diff_compiler_ci_shard_coverage.sh treats as authoritative.
#
# So: one source of truth (CI-COVERAGE-TOOLS.txt), and the same universe the coverage
# gate enumerates. This makes preflight the FIFTH consumer of one rule, alongside
# run_gates.sh, build_oracles.sh --for, the coverage gate, and preflight's own pattern
# resolver. A derivation that disagreed with the other four would quietly under-run.
#
# `git ls-files`, not a filesystem walk: this box keeps ~30 agent worktrees under
# `.claude/worktrees/`, and a `find` from the main checkout would happily enumerate every
# OTHER worktree's copy of every gate. `git -C "$ROOT" ls-files` (tracked and, via
# `-o --exclude-standard`, untracked-not-ignored) stays scoped to THIS worktree's
# working tree, so it can't leak another worktree's files the way `find` would.
#
# Tracked-only was itself a bug (#257): `changed` (~line 68) deliberately folds in
# untracked-not-ignored files via `git ls-files -o --exclude-standard` so a brand-new,
# not-yet-`git add`ed gate script is exercised — but a tracked-only candidate universe
# couldn't count that same file, so `total_gates` undercounted by exactly the untracked
# gates in `$gates`. The union below mirrors the same `-o --exclude-standard` `changed`
# already uses, so the denominator covers exactly what `$gates` can ever contain.
_TOOLS=" $(grep -v '^[[:space:]]*#' "$ROOT/test/CI-COVERAGE-TOOLS.txt" 2>/dev/null \
           | awk 'NF { print $1 }' | tr '\n' ' ')"
_gate_candidates() {
  { git -C "$ROOT" ls-files '*.sh' 2>/dev/null; \
    git -C "$ROOT" ls-files -o --exclude-standard '*.sh' 2>/dev/null; } \
    | sort -u | while IFS= read -r _rel; do
    case "$_TOOLS" in *" ${_rel%.sh} "*) continue ;; esac
    [ -f "$ROOT/$_rel" ] || continue
    printf '%s\n' "$ROOT/$_rel"
  done
}

# ── The half of the gate universe that is not a script ───────────────────────
#
# A `kind = "native"` registry entry (#2591) runs a `*_test.mdk` module, so
# `_gate_candidates` above cannot see it — correctly, since that function answers
# "which .sh scripts exist" for the orphan-script scan and for `total_gates`'s
# denominator, and neither question changed. What DOES change is every consumer
# that asks "which gates are there": the corpus scan, the path scan, and the two
# pattern resolvers. Miss one and a fixture-only diff silently widens to the FULL
# suite, or a derived pattern hard-fails as matching NO gate.
#
# Read straight out of test/gates.toml, the same line-scan the corpus-edge loop
# below and ci.yml's `plan` step use: this file runs in ci.yml's `detect` job,
# which is upstream of `build:` by construction, so no ./medaka exists here.
#
# `_native_rows` (one line per row: "<name> <repo-relative run path>") is
# defined in test/gate_native_rows.sh, sourced here rather than pasted, so this
# file cannot drift from run_gates.sh's and build_oracles.sh's copies (#2636).
. "$ROOT/test/gate_native_rows.sh"

# "<name>:<run>" pairs — ':' because a `for` split over "<name> <run>" tears the
# pair in half, and neither a gate name nor a path in this tree contains one.
_native_pairs="$(_native_rows | tr ' ' ':')"

# The native half of the gate universe, as absolute paths, in the same shape
# `_gate_candidates` emits so the two concatenate.
_native_gate_candidates() {
  printf '%s\n' "$_native_pairs" | while IFS= read -r _nrow; do
    [ -n "$_nrow" ] || continue
    _nrun="${_nrow#*:}"
    [ -f "$ROOT/$_nrun" ] || continue
    printf '%s\n' "$ROOT/$_nrun"
  done
}

# Every gate, script or native, as an absolute path.
_all_gates() { { _gate_candidates; _native_gate_candidates; } | sort -u; }

# The PATTERN form of a resolved gate — the token run_gates.sh,
# build_oracles.sh --for, ci.yml's `plan` step and this file's own resolver all
# resolve back to this same gate. For a script it is the repo-relative path minus
# a leading `test/` and minus `.sh`; stripping `$ROOT/test/` alone would leave a
# gate outside test/ (sqlite/test/*_oracle.sh, playground/e2e/run.sh) as an
# ABSOLUTE path, which resolves to no gate and trips the "matches NO gate"
# hard-fail. A native gate has no path rule at all — the resolvers select those
# by registry NAME — so ask the registry rather than invent one.
_pattern_for_gate() {
  case "$1" in
    *.mdk)
      _native_rows | awk -v r="${1#"$ROOT"/}" '$2 == r { print $1; exit }' ;;
    *)
      _pfg="${1#"$ROOT"/}"
      _pfg="${_pfg#test/}"
      printf '%s\n' "${_pfg%.sh}" ;;
  esac
}

# Live (non-comment) reference to fixture-dir $2 inside file $1. Comments are
# stripped FIRST (full-line `#...` only) so a gate's header PROSE can't be
# mistaken for a live dependency — the exact bug `run_gates.sh`'s stale-oracle
# scrape has today (it greps `test/bin/...` including comment blocks, so a gate
# whose header says "REPLACES test/bin/parse_main" is believed to depend on a
# probe it never opens). Word-boundaries on both sides so `llvm_fixtures`
# cannot match `llvm_fixtures_modules`/`llvm_fixtures_typed` (real sibling
# corpora in this tree), and so `test/diff_fixtures` cannot match inside
# `test/snapshots/diff_fixtures` (also real, also distinct).
# `--` as well as `#`: a `kind = "native"` gate is a Medaka module, whose header
# prose is a `--` comment and would otherwise read as a live dependency — the
# very false positive this strip exists to prevent.
_refs() {
  grep -vE '^[[:space:]]*(#|--)' "$1" 2>/dev/null | grep -qE "(^|[^A-Za-z0-9_])$2([^A-Za-z0-9_]|\$)"
}

# Other test/*.sh or test/wasm/*.sh scripts $1 ACTUALLY INVOKES (live,
# non-comment). Anchored on the literal `sh "$ROOT/test/...` idiom this repo
# uses EVERY real invocation site (verified: 9/9 real invocations in test/*.sh
# use this exact quoted-$ROOT form). Deliberately NOT a bare `test/[name].sh`
# scrape — this codebase is full of human-readable hint strings like
# `echo "build oracles first: sh test/build_oracles.sh"` that name a script
# without invoking it; a bare scrape (the same shape as run_gates.sh's stale-
# oracle `test/bin/...` bug) falsely turned the retired diff_compiler_new script into an
# "indirect consumer" of test/llvm_fixtures via its unrelated
# `echo "no golden tree ... run sh test/capture_goldens.sh"` error message,
# ballooning one fixture's consumer set from 3 gates to 42. Caught by testing
# this derivation against the real corpus before trusting it.
#
# A second form is recognised: `exec bash "$(dirname "$0")/<name>.sh`, the way the
# diff_compiler_engines_part{1,2,3} wrappers hand off to their shared body. It
# resolves against the wrapper's own directory, so the body's corpus reads reach
# the same one-hop consumer check as the quoted-$ROOT form.
_invokes() {
  _idir="$(dirname "$1")"; _idir="${_idir#"$ROOT"/}"
  {
    grep -vE '^[[:space:]]*(#|--)' "$1" 2>/dev/null | grep -ohE 'sh "\$ROOT/test/(wasm/)?[A-Za-z0-9_]+\.sh' \
      | sed 's/^sh "\$ROOT\///'
    grep -vE '^[[:space:]]*(#|--)' "$1" 2>/dev/null | grep -ohE 'exec bash "\$\(dirname "\$0"\)/[A-Za-z0-9_]+\.sh' \
      | sed "s|^exec bash \"\$(dirname \"\$0\")/|$_idir/|"
  } | sort -u
}

# Does gate $1 consume fixture dir $2 — directly, OR indirectly via one hop
# through a helper it invokes? (Real case: diff_compiler_tmc_parity_test.mdk never
# mentions test/wasm/fixtures itself — it shells to test/tmc_census.sh, and
# THAT script reads the corpus. Missing this one-hop case would silently drop
# a genuine consumer, exactly the false-negative this derivation must avoid.)
_consumes() {
  _gate="$1"; _d="$2"
  _refs "$_gate" "$_d" && return 0
  for _h in $(_invokes "$_gate"); do
    _hp="$ROOT/$_h"
    [ -f "$_hp" ] && [ "$_hp" != "$_gate" ] && _refs "$_hp" "$_d" && return 0
  done
  return 1
}

# ── The consumer index: each gate is read once per run ───────────────────────
#
# Asking `_consumes` of every gate for every directory re-read and re-stripped the
# same few hundred files each time. The index holds, built on first use:
#   gates      the candidates, in candidate order
#   text/<n>   the comment-stripped text of a gate or of a helper it invokes
#   edges      "<gate number> <n> <gate path>", one line per text a gate answers for
# and one `grep -l` over text/ then answers a directory for every gate at once.
# It lives in files because the callers run inside `$(...)` subshells.
_INDEX="$CHANGED_PATHS.index"

_index_build() {
  [ -f "$_INDEX/ready" ] && return 0
  mkdir "$_INDEX" "$_INDEX/text" 2>/dev/null || return 1
  { _gate_candidates; _native_gate_candidates; } > "$_INDEX/gates"
  _n=0
  for _g in $(cat "$_INDEX/gates"); do
    _n=$((_n + 1))
    grep -vE '^[[:space:]]*(#|--)' "$_g" 2>/dev/null > "$_INDEX/text/$_n"
  done
  # Only a gate holding one of the two invocation idioms has helpers to ask for.
  _invokers=" $(cd "$_INDEX/text" && grep -lE \
    'sh "\$ROOT/test/(wasm/)?[A-Za-z0-9_]+\.sh|exec bash "\$\(dirname "\$0"\)/[A-Za-z0-9_]+\.sh' \
    * 2>/dev/null | tr '\n' ' ') "
  _i=0
  for _g in $(cat "$_INDEX/gates"); do
    _i=$((_i + 1))
    printf '%s %s %s\n' "$_i" "$_i" "$_g"
    case "$_invokers" in *" $_i "*) ;; *) continue ;; esac
    for _h in $(_invokes "$_g"); do
      _hp="$ROOT/$_h"
      [ -f "$_hp" ] && [ "$_hp" != "$_g" ] || continue
      _n=$((_n + 1))
      grep -vE '^[[:space:]]*(#|--)' "$_hp" 2>/dev/null > "$_INDEX/text/$_n"
      printf '%s %s %s\n' "$_i" "$_n" "$_g"
    done
  done > "$_INDEX/edges"
  : > "$_INDEX/ready"
}

# Can the index answer for $1? Not when the pattern `_refs` would make of it gets a
# diagnostic from grep: `_consumes` repeats that once per file it reads, so such a
# name is left to it.
_indexable() {
  _probe="$(grep -E "(^|[^A-Za-z0-9_])$1([^A-Za-z0-9_]|\$)" </dev/null 2>&1)"
  [ $? -eq 1 ] && [ -z "$_probe" ] && _index_build
}

# The gates for which `_consumes <gate> $1` holds, in candidate order.
_indexed_consumers() {
  ( cd "$_INDEX/text" && grep -lE "(^|[^A-Za-z0-9_])$1([^A-Za-z0-9_]|\$)" * 2>/dev/null ) |
    awk 'FILENAME == "-" { hit[$0] = 1; next }
         ($2 in hit) && $1 != last { last = $1; sub(/^[0-9]+ [0-9]+ /, ""); print }
        ' - "$_INDEX/edges"
}

# Fixture directory for a changed path: climb from its parent to the nearest
# ancestor whose name contains "fixtures" or "goldens".
_fixture_dir_for() {
  _fd="$(dirname "$1")"
  while [ "$_fd" != "." ] && [ "$_fd" != "/" ] && [ "$_fd" != "test" ]; do
    case "$(basename "$_fd")" in
      *fixtures*|*goldens*) printf '%s\n' "$_fd"; return 0 ;;
    esac
    _fd="$(dirname "$_fd")"
  done
  return 1
}

# Gates that consume fixture dir $1. If the exact dir has no direct/one-hop
# consumer, climb to its parent and retry — some gates key off the PARENT, not
# the leaf (real case: test/snapshots/diff_fixtures is a snapshot-golden
# subdir; diff_compiler_snapshot_frontend_test.mdk reads `$ROOT/test/snapshots`
# as a whole via SNAPDIR, never the literal string "test/snapshots/diff_fixtures").
# Stops before climbing to bare "test" (which would trivially match everything).
_gates_for_fixture_dir() {
  _d="$1"
  while : ; do
    _found=""
    if _indexable "$_d"; then
      _found="$(_indexed_consumers "$_d")"
    else
      for _g in $(_gate_candidates; _native_gate_candidates); do
        _consumes "$_g" "$_d" && _found="$_found
$_g"
      done
    fi
    if [ -n "$_found" ]; then
      printf '%s\n' "$_found" | grep -v '^$'
      return 0
    fi
    _parent="$(dirname "$_d")"
    case "$_parent" in
      test|.) return 1 ;;
    esac
    _d="$_parent"
  done
}

# ── THE MANIFEST-DERIVED PROJECT SET ─────────────────────────────────────────
#
# "What is a project in this monorepo?" has exactly one answer, and it is not a
# list anybody maintains: a directory with a `medaka.toml`, outside `compiler/`
# (the compiler is a project, but its gates name what they read in their own rows)
# and outside `test/` (those manifests are FIXTURES for the loader's multi-project
# tests, not projects to CI).
#
# A project's path that no rule claimed would be UNMAPPED, which ci.yml widens to the
# FULL suite: the most expensive possible answer, and not for any blast radius.
#
# Computed ONCE, here, not re-shelled per changed file.
_projects="$(git -C "$ROOT" ls-files '*medaka.toml' 2>/dev/null \
  | grep -v '^test/' | grep -v '^compiler/' \
  | sed 's|/medaka\.toml$||' | sort -u | tr '\n' ' ')"

# ── PROJECT-GRAPH EDGES (dependency + corpus) ─────────────────────────────────
#
# A project's gates can be reached from a path outside the project in two ways:
#
#   DEPENDENCY edge (project → project, from `[dependencies]` in a manifest):
#   when `app/medaka.toml` declares `lib = "../lib"`, a lib/ change can break
#   app's build without touching a single app/ file. The edge runs the
#   CONSUMER's gates when the DEPENDENCY changes, not the reverse.
#   `agent-service` depends on `compiler`, which is no edge: `compiler` is not
#   in `$_projects`, and the gate names the modules it imports in `sources`.
#   test/diff_compiler_project_enrolment.sh runs this walk on throwaway projects.
#
#   CORPUS edge (project → gate, from `test/gates.toml`'s `corpus =`/`project =`
#   fields): a `project = "compiler"` gate whose `corpus` names a library
#   project (today `wasm/diff_gzip` → `gzip`, `wasm/diff_sqlite` → `sqlite`)
#   reads that project's fixtures directly, so a change anywhere in that
#   project must also run the gate — not just a change under its `test/`.
#
# Manifests and `test/gates.toml` only, per the FS-derived rule this file
# already uses for `$_projects` — NOT an import-name grep (an import name can
# coincide with a stdlib module's name and would fabricate phantom edges).
# `./medaka gate reach --json -- <path>` (compiler/tools/gate_reach.mdk) is the
# reference implementation these two derivations must agree with; read the
# manifests/registry directly, as it does, rather than reverse-engineering its
# source.
_dep_edges=""     # lines: "<consumer-project> <dependency-project>"
for _pr in $_projects; do
  _mf="$ROOT/$_pr/medaka.toml"
  [ -f "$_mf" ] || continue
  _in_deps=0
  while IFS= read -r _ln; do
    case "$_ln" in
      '[dependencies]'*) _in_deps=1; continue ;;
      '['*) _in_deps=0 ;;
    esac
    [ "$_in_deps" -eq 1 ] || continue
    _depname="$(printf '%s\n' "$_ln" | sed -n 's/^\([A-Za-z0-9_-][A-Za-z0-9_-]*\)[[:space:]]*=.*/\1/p')"
    [ -n "$_depname" ] && _dep_edges="$_dep_edges
$_pr $_depname"
  done < "$_mf"
done

_corpus_edges=""  # lines: "<gate-name> <project>", gate name may contain '/'
_cur_gate=""
while IFS= read -r _ln; do
  case "$_ln" in
    'name = "'*)
      # Expansions, not a `sed` per line: the registry has hundreds of rows.
      _cur_gate=""
      case "$_ln" in
        'name = "'*'"') _cur_gate="${_ln#'name = "'}"; _cur_gate="${_cur_gate%'"'}" ;;
      esac ;;
    'corpus = ['*)
      _cval=""
      case "$_ln" in
        'corpus = ['*']') _cval="${_ln#'corpus = ['}"; _cval="${_cval%']'}" ;;
      esac
      for _cp in $_projects; do
        case ",$_cval," in
          *"\"$_cp\""*) _corpus_edges="$_corpus_edges
$_cur_gate $_cp" ;;
        esac
      done ;;
  esac
done < "$ROOT/test/gates.toml"

# Transitive closure over dependency edges only, starting from project $1 —
# every project reachable by "who consumes this?" hops. Bounded by
# `$_projects`'s size (six today), so a fixed small number of passes suffices;
# a pass that adds nothing new stops the loop early.
_affected_projects() {
  _ap_seed="$1"
  _ap_set=" $_ap_seed "
  _ap_pass=0
  while [ "$_ap_pass" -lt 8 ]; do
    _ap_added=0
    for _ap_pr in $_projects; do
      case "$_ap_set" in *" $_ap_pr "*) continue ;; esac
      for _ap_dep in $(printf '%s\n' "$_dep_edges" | awk -v c="$_ap_pr" '$1==c{print $2}'); do
        case "$_ap_set" in
          *" $_ap_dep "*) _ap_set="$_ap_set$_ap_pr "; _ap_added=1 ;;
        esac
      done
    done
    [ "$_ap_added" -eq 1 ] || break
    _ap_pass=$((_ap_pass + 1))
  done
  printf '%s' "$_ap_set"
}

# Gates from the transitive corpus edges of every project reflected in a
# space-padded set string (as `_affected_projects` returns).
_corpus_gates_for_set() {
  _cg_set="$1"
  for _cg_pr in $_projects; do
    case "$_cg_set" in *" $_cg_pr "*) : ;; *) continue ;; esac
    printf '%s\n' "$_corpus_edges" | awk -v p="$_cg_pr" '$2==p{print $1}'
  done
}

# ── THE SELECTION: each gate's own row in test/gates.toml ────────────────────
#
# A changed path selects a gate when the gate's row says the gate reads it:
#   sources   a glob of the row matches the path (`*` crosses `/`);
#   corpus    the path is one of the row's directories, or lies in one;
#   run       the path is the gate itself;
#   oracles   the path is the entry module of a probe the gate builds.
# `medaka gate explain <path>` answers from the same rows by the same rules, and
# test/diff_compiler_gate_registry.sh compares the two. A gate that is missing for
# some path is therefore a row to correct, never an arm to add here.
#
# Three refinements, each shared with `gate explain`:
#
#   WHOLE TREE. A glob starting with `*`, `compiler/*` or `test/*` selects its gate
#   but does not make the path MAPPED. Such a gate looks at one property of every
#   file, so it is no evidence that anything examines what this file does.
#
#   SIBLING TESTS. A `compiler/**/*_test.mdk` module is linked into no binary, so
#   `compiler/types/*` does not claim a test module there; only a glob that
#   starts with `*` or ends in `_test.mdk` does. The in-language suite runs it.
#
#   NIGHTLY. A row without the `merge` tier runs on no pull request, so it is
#   reported and not selected, unless its own file changed.
#
# Output, one line each:
#   GATE <pattern>  ·  NIGHTLY <pattern> <run>  ·  FULL <reason>  ·  MAPPED <path>
_registry_selection() {
  [ -f "$ROOT/test/gates.toml" ] || set -- /dev/null
  awk '
    # A glob is split at each `*`: the first piece is a prefix, the last a suffix,
    # and those between are found left to right.
    function globs(g, p,    n, parts, i, at, rest) {
      n = split(g, parts, "*")
      if (n == 1) return g == p
      if (substr(p, 1, length(parts[1])) != parts[1]) return 0
      rest = substr(p, length(parts[1]) + 1)
      for (i = 2; i < n; i++) {
        if (parts[i] == "") continue
        at = index(rest, parts[i])
        if (!at) return 0
        rest = substr(rest, at + length(parts[i]))
      }
      return length(rest) >= length(parts[n]) && \
             substr(rest, length(rest) - length(parts[n]) + 1) == parts[n]
    }
    function starts(s, prefix) { return substr(s, 1, length(prefix)) == prefix }
    function ends(s, suffix) {
      return length(s) >= length(suffix) && substr(s, length(s) - length(suffix) + 1) == suffix
    }
    function strings(line, out,    n, i, parts) {
      n = split(line, parts, "\"")
      for (i = 2; i <= n; i += 2) out[i / 2] = parts[i]
      return int(n / 2)
    }
    function pattern(g,    p) {
      p = run[g]
      if (p ~ /\.mdk$/) return name[g]
      sub(/^test\//, "", p); sub(/\.sh$/, "", p)
      return p
    }
    part == "registry" && /^\[\[/ { inside = 0 }
    part == "registry" && /^\[\[gate\]\]/ { inside = 1; gates++ }
    part == "registry" && inside && /^name = "/ { strings($0, v); name[gates] = v[1] }
    part == "registry" && inside && /^run = "/ { strings($0, v); run[gates] = v[1] }
    part == "registry" && inside && /^tiers = \[/ { if ($0 ~ /"merge"/) merge[gates] = 1 }
    part == "registry" && inside && /^sources = \[/ {
      sources[gates] = strings($0, v)
      for (i = 1; i <= sources[gates]; i++) source[gates, i] = v[i]
    }
    part == "registry" && inside && /^corpus = \[/ {
      corpora[gates] = strings($0, v)
      for (i = 1; i <= corpora[gates]; i++) corpus[gates, i] = v[i]
    }
    part == "registry" && inside && /^oracles = \[/ {
      n = strings($0, v)
      for (i = 1; i <= n; i++) builds[gates, "compiler/entries/" v[i] ".mdk"] = 1
    }
    part == "registry" { next }
    {
      path = $0
      sibling = starts(path, "compiler/") && ends(path, "_test.mdk")
      mapped = sibling
      if (!sibling) {
        if (starts(path, "compiler/support/")) print "FULL compiler/support"
        else if (starts(path, "compiler/entries/")) print "FULL compiler/entries"
        else if (starts(path, "stdlib/") || starts(path, "runtime/")) print "FULL stdlib-or-runtime"
        if (path ~ /^(compiler\/(support|entries)|stdlib|runtime)\//) mapped = 1
      }
      for (g = 1; g <= gates; g++) {
        hit = 0; own = 0
        if (path == run[g]) { hit = 1; own = 1; mapped = 1 }
        if ((g, path) in builds) hit = 1
        for (i = 1; i <= sources[g]; i++) {
          s = source[g, i]
          if (sibling && !starts(s, "*") && !ends(s, "_test.mdk")) continue
          if (!globs(s, path)) continue
          hit = 1
          if (!starts(s, "*") && !starts(s, "compiler/*") && !starts(s, "test/*")) mapped = 1
        }
        for (i = 1; i <= corpora[g]; i++)
          if (path == corpus[g, i] || starts(path, corpus[g, i] "/")) { hit = 1; mapped = 1 }
        if (!hit) continue
        if (merge[g] || own) print "GATE " pattern(g)
        else print "NIGHTLY " pattern(g) " " run[g]
      }
      if (mapped) print "MAPPED " path
    }
  ' part=registry "$1" part=paths "$CHANGED_PATHS" | awk '!seen[$0]++'
}

# ── UNMAPPED: a changed path no gate's row names ─────────────────────────────
#
# Locally that is harmless: preflight is a filter, and such a file contributes no
# gate. But for a consumer that decides what to SKIP, "contributes no gate" and "I
# have no opinion about this file" are different answers, so the second is said out
# loud. .github/workflows/ci.yml refuses to narrow a pull request when a path listed
# here is not provably prose: an unmapped file widens CI to the full suite.
unmapped=""
note_unmapped() { case " $unmapped " in *" $1 "*) ;; *) unmapped="$unmapped $1" ;; esac; }

# ── BLAST RADIUS: the changed path is used EVERYWHERE. Run the whole suite. ───
#
# The compiler's private mini-stdlib is in every stage, an entry probe IS the binary
# its gates read, and the stdlib and the C runtime are in every program. That is a
# rule about the path, not a fact about any one gate, so it is not in the rows.
#
# `diff_compiler_*` is NOT "the whole suite": it misses build_cmd, bootstrap_*,
# every library project's gates, and more. So the flag is raised as well: locally
# the glob is what runs, and CI reads the flag and does not narrow at all.
full_suite=0
full_reasons=""
mark_full() {
  full_suite=1
  case " $full_reasons " in *" $1 "*) ;; *) full_reasons="$full_reasons $1" ;; esac
  add 'diff_compiler_*'
}

nightly=""
_mapped=" "
while read -r _kind _what _more; do
  case "$_kind" in
    GATE)    add "$_what" ;;
    FULL)    mark_full "$_what" ;;
    NIGHTLY) nightly="$nightly $_more" ;;
    MAPPED)  _mapped="$_mapped$_what " ;;
  esac
done <<SELECTION
$(_registry_selection "$ROOT/test/gates.toml")
SELECTION

# ── What a row cannot say ────────────────────────────────────────────────────
#
# Three edges are derived from the tree, because a list of them would drift: which
# gates read a fixture directory, which native gates import a shared test module, and
# which projects depend on which. Each ADDS to what the rows selected.
_fixture_dirs=""        # changed fixture directories
_gateless_dirs=" "      # those no gate reads, judged again below against `make test`
while IFS= read -r f; do
  case "$_mapped" in *" $f "*) _is_mapped=1 ;; *) _is_mapped=0 ;; esac
  case "$f" in
    test/*fixtures*/*|test/*goldens*/*)
      _fdir="$(_fixture_dir_for "$f")" || _fdir=""
      # The answer depends on the directory alone, and the scan costs a second or
      # more, so a directory is judged at its first changed file (#4967).
      case " ${_judged_dirs:-} " in *" ${_fdir:-?}:$_is_mapped "*) continue ;; esac
      _judged_dirs="${_judged_dirs:-} ${_fdir:-?}:$_is_mapped"
      [ -n "$_fdir" ] && [ -d "$ROOT/$_fdir" ] && _fixture_dirs="$_fixture_dirs $_fdir"
      if [ -z "$_fdir" ]; then
        [ "$_is_mapped" -eq 1 ] && continue
        echo "preflight: WARNING — could not identify a fixture directory for '$f'; falling back to the FULL suite."
        mark_full "unidentifiable-fixture-dir:$f"
      # `_fixture_dir_for` is lexical, so it names a directory that is gone. A corpus
      # deleted in this diff has no reader for that reason, not for want of one (#337).
      elif [ ! -d "$ROOT/$_fdir" ]; then
        echo "preflight: note — fixture dir '$_fdir' is DELETED in this diff; nothing to run for it."
      elif _gset="$(_gates_for_fixture_dir "$_fdir")" && [ -n "$_gset" ]; then
        printf 'preflight: %s → %s\n' "$_fdir" \
          "$(printf '%s\n' "$_gset" | xargs -n1 basename | tr '\n' ' ')"
        for _g in $_gset; do
          add "$(_pattern_for_gate "$_g")"
        done
      elif [ "$_is_mapped" -eq 0 ]; then
        _gateless_dirs="$_gateless_dirs$_fdir "
      fi
      continue ;;

    # A shared module of native gates runs only through the gates that import it.
    # The scan also answers for a DELETED module: its importers are what breaks.
    test/*_test_support.mdk)
      _ntmod="${f##*/}"
      _ntmod="${_ntmod%.mdk}"
      for _ntg in $(_native_gate_candidates); do
        _refs "$_ntg" "$_ntmod" || continue
        add "$(_pattern_for_gate "$_ntg")"
        _is_mapped=1
      done ;;

    # A gate deleted in this diff has no row left, and nothing to run.
    test/diff_compiler_*.sh|test/wasm/diff_*.sh|test/*_test.mdk)
      if [ "$_is_mapped" -eq 0 ]; then
        if [ ! -f "$ROOT/$f" ]; then
          echo "preflight: note — gate '$f' is DELETED in this diff; nothing to run for it."
          continue
        fi
        case "$f" in *.mdk)
          echo "preflight: note — '$f' is no gate's \`run\` in test/gates.toml; only the in-language suite can run it."
          continue ;;
        esac
      fi ;;

    *)
      # A change to a project runs the gates of every project that depends on it, and
      # each compiler gate whose corpus is one of those projects ("PROJECT-GRAPH
      # EDGES" above). `<project>/*` and not a list of its parts: a part nobody named
      # would be UNMAPPED, which costs a pull request the full suite.
      for _pr in $_projects; do
        case "$f" in "$_pr"/*) ;; *) continue ;; esac
        _proj_set="$(_affected_projects "$_pr")"
        for _ap in $_proj_set; do
          # A gate name spells a directory's '-' as '_'; '?' matches both.
          add "$(printf '%s' "$_ap" | tr - '?')/test/*"
        done
        for _cg in $(_corpus_gates_for_set "$_proj_set"); do
          add "$_cg"
        done
        _is_mapped=1
        break
      done ;;
  esac
  [ "$_is_mapped" -eq 1 ] || note_unmapped "$f"
done < "$CHANGED_PATHS"

# ── the IN-LANGUAGE suite (`make test`) is NOT a gate, so nothing above can reach it ──
#
# `$gates` is a set of `test/*.sh` scripts run through run_gates.sh. `make test` is a
# different animal: it invokes `./medaka test <file>` directly on a handful of .mdk
# modules, and it is a REQUIRED check of its own (`inlang`). So every gate
# selected above can pass, and the doctests of the very file you edited never run.
#
# That is not hypothetical — it is why this block exists. PR #1270 changed
# compiler/types/registry.mdk; `make preflight` was run TWICE, including on the merged
# tree, and could not see that the file's own doctests were red. The gate set it derives
# (25 gates) is correct and none of them run a doctest. The break was a merge artifact
# between two branches that were each green alone, so no pre-merge signal existed
# anywhere except `make test` — the one thing the loop did not call.
#
# The file list is DERIVED from the Makefile's `inlang-*` step recipes (between the
# `# inlang-steps: begin/end` markers), never re-listed here.
# That matters more than the saved keystrokes: the Makefile's own comment instructs
# "Add a line here for every call-site-free compiler module", so this list is expected
# to GROW, and a copy here would silently stop covering whatever was added. Scoped to
# the `./medaka test` lines only.
#
# Cost: measured 0.5s for compiler/types/registry.mdk (144 doctests) on the dev box,
# against a preflight that spends ~1m41s building ./medaka before it runs anything. It
# adds ZERO gates — it is a separate step — so the `would run N
# gate(s)` count is unchanged by design.
# One row per target: path|environment assignments|test flags. A recipe may name
# several paths or a directory, and the same path may have several profiles.
# Refuse an unrecognised option rather than quietly treating its argument as a
# target. The recipe convention is plain shell words, as in the Makefile.
inlang_rows=$(awk '
  /^# inlang-steps: begin/ { inside=1; next }
  /^# inlang-steps: end/ { exit }
  inside && /^\t/ {
    n=split($0, a, /[ \t]+/); i=2; env=""; flags=""; count=0
    if ($0 ~ /\.\/medaka[ \t]+test([ \t]|$)/) {
      for (k=2; k<=n; k++) {
        if (a[k] != "" && a[k] !~ /^[A-Za-z0-9_.\/=,:+-]+$/) {
          print "preflight: unsupported in-language recipe word " a[k] > "/dev/stderr"; exit 1
        }
      }
    }
    while (i<=n && a[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=[A-Za-z0-9_.\/-]+$/) {
      env=env (env ? " " : "") a[i++]
    }
    if (a[i] != "./medaka" || a[i+1] != "test") {
      if ($0 ~ /\.\/medaka[ \t]+test([ \t]|$)/) {
        print "preflight: unsupported in-language recipe " $0 > "/dev/stderr"; exit 1
      }
      next
    }
    i+=2
    while (i<=n && a[i] != "") {
      arg=a[i++]
      if (arg == "--engines" || arg == "--cases" || arg == "--seed" || arg == "--filter") {
        if (i>n || a[i] == "" || a[i] ~ /^--/) { print "preflight: missing argument for " arg > "/dev/stderr"; exit 1 }
        flags=flags (flags ? " " : "") arg " " a[i++]
      } else if (arg == "--native" || arg ~ /^--(engines|cases|seed|filter)=/) {
        flags=flags (flags ? " " : "") arg
      } else if (arg ~ /^-/) {
        print "preflight: unsupported in-language test option " arg > "/dev/stderr"; exit 1
      } else {
        if (arg ~ /^\// || arg ~ /(^|\/)\.\.?($|\/)/ || arg ~ /\/\// || arg ~ /\/$/) {
          print "preflight: noncanonical in-language test target " arg > "/dev/stderr"; exit 1
        }
        paths[++count]=arg
      }
    }
    if (!count) { print "preflight: in-language test has no target" > "/dev/stderr"; exit 1 }
    for (j=1; j<=count; j++) print paths[j] "|" env "|" flags
  }
' "$ROOT/Makefile") || exit 1
inlang_files=$(printf '%s\n' "$inlang_rows" | awk -F '|' 'NF == 3 {print $1}')

# Emit every distinct profile covering a file, including a directory recipe's
# profile. The caller runs the changed descendant itself, not the entire tree.
_inlang_configs() {
  _target=$1
  # awk keeps the rows naming the target or a path above it, so the loop below,
  # which asks the filesystem, runs for those alone.
  printf '%s\n' "$inlang_rows" | _T="$_target" awk -F '|' '
    $1 != "" && ($1 == ENVIRON["_T"] || index(ENVIRON["_T"], $1 "/") == 1)
  ' | while IFS='|' read -r _path _env _flags; do
    [ -n "$_path" ] || continue
    if [ "$_path" != "$_target" ]; then
      [ -d "$ROOT/$_path" ] || continue
      case "$_target" in "$_path"/*) ;; *) continue ;; esac
    fi
    printf '%s|%s\n' "$_env" "$_flags"
  done | awk '!seen[$0]++'
}
inlang_run=""

# One line for each command of `make test` the diff selects.
_print_inlang() {
  for _if in $inlang_run; do
    _configs=$(_inlang_configs "$_if")
    [ -n "$_configs" ] || { echo "preflight: no in-language profile for $_if" >&2; exit 1; }
    while IFS='|' read -r _env _flags; do
      printf '  INLANG    %s./medaka test %s%s\n' "${_env:+$_env }" "${_flags:+$_flags }" "$_if"
    done <<EOF
$_configs
EOF
  done
}
# The targets as one string to match a file against, and those that are
# directories, so a changed path is not compared with every target in turn.
_inlang_named=" "
_inlang_dirs=""
for _if in $inlang_files; do
  _inlang_named="$_inlang_named$_if "
  [ -d "$ROOT/$_if" ] && _inlang_dirs="$_inlang_dirs $_if"
done
while IFS= read -r f; do
  # Only if it still exists — a DELETED module cannot be doctested, and `changed`
  # lists deletions (#337).
  [ -f "$ROOT/$f" ] || continue
  _hit=0
  case "$_inlang_named" in *" $f "*) _hit=1 ;; esac
  for _if in $_inlang_dirs; do
    case "$f" in "$_if"/*) _hit=1 ;; esac
  done
  [ "$_hit" -eq 1 ] || continue
  case " $inlang_run " in *" $f "*) ;; *) inlang_run="$inlang_run $f" ;; esac
done < "$CHANGED_PATHS"

# A changed fixture directory re-runs the in-language tests that read it. When no
# gate reads it either, nothing would grade the change, and the suite runs whole.
_inlang_readers() {
  for _if in $inlang_files; do
    if [ -d "$ROOT/$_if" ]; then
      (cd "$ROOT" && find "$_if" -name '*_test.mdk')
    else
      printf '%s\n' "$_if"
    fi
  done | sort -u | while IFS= read -r _if; do
    _refs "$ROOT/$_if" "$1" && printf '%s\n' "$_if"
  done
}
for _fdir in $_fixture_dirs; do
  _readers="$(_inlang_readers "$_fdir")"
  for _if in $_readers; do
    case " $inlang_run " in *" $_if "*) ;; *) inlang_run="$inlang_run $_if" ;; esac
  done
  case "$_gateless_dirs" in *" $_fdir "*) ;; *) continue ;; esac
  if [ -n "$_readers" ]; then
    echo "preflight: $_fdir → no gate; make test's $(printf '%s ' $_readers)"
    continue
  fi
  echo "preflight: WARNING — '$_fdir' has NO discoverable consumer: no gate's row names it, no gate script (every .sh not in test/CI-COVERAGE-TOOLS.txt, and one hop through a helper it runs) refers to it, and no test \`make test\` runs does. Either it is a DEAD fixture directory or a gate's \`corpus\` in test/gates.toml is missing it. Falling back to the FULL suite for safety."
  mark_full "no-consumer:$_fdir"
done

# The interpreter's extern tables are graded by in-language tests no gate runs
# (the catalog's interpreter column, #3913; the engine matrix's drift guard): a
# change under compiler/eval/, to the runtime extern declarations or to the
# catalog's rows (the matrix's native and wasm columns) re-runs both.
if grep -q -e '^compiler/eval/' -e '^stdlib/runtime\.mdk$' -e '^compiler/backend/extern_catalog\.mdk$' "$CHANGED_PATHS"; then
  for _if in $inlang_files; do
    case "$_if" in compiler/backend/extern_catalog_test.mdk|compiler/tools/engine_table_test.mdk) ;; *) continue ;; esac
    case " $inlang_run " in *" $_if "*) ;; *) inlang_run="$inlang_run $_if" ;; esac
  done
fi

# The lint rules pages are generated from the registry, and the error page is held to
# the diagnostic codes; the tests that compare them read the pages, and no gate does.
if grep -qxE 'docs/ops/LINT-RULES\.md|docs/reference/lint-rules\.md' "$CHANGED_PATHS"; then
  case " $inlang_run " in *" compiler/tools/lint_test.mdk "*) ;; *) inlang_run="$inlang_run compiler/tools/lint_test.mdk" ;; esac
fi
if grep -qxE 'docs/reference/errors\.md|compiler/DIAGNOSTIC-CODES-DESIGN\.md' "$CHANGED_PATHS"; then
  case " $inlang_run " in *" test/error_page_test.mdk "*) ;; *) inlang_run="$inlang_run test/error_page_test.mdk" ;; esac
fi

# ── PREFLIGHT_INLANG_ONLY: the in-language tests the diff reaches, and no gate ────
#
# To the files selected above it adds the `make test` files that name a changed path,
# then those that import a changed module, the nearest importers first, up to
# PREFLIGHT_INLANG_MAX of them. It builds nothing.
#
# Prints "<distance> <file>" for each target that reaches a changed path. The roots an
# import is looked up under are the loader's for the compiler and test trees; a module
# it cannot place (a package's, a fixture's) ends the walk there.
_inlang_reached() {
  _tests="$CHANGED_PATHS.index.tests"
  for _if in $inlang_files; do
    if [ -d "$ROOT/$_if" ]; then
      find "$_if" -name '*_test.mdk'
    else
      printf '%s\n' "$_if"
    fi
  done | LC_ALL=C sort -u > "$_tests"
  # The stdlib's own suite names every stdlib module and takes minutes.
  grep -v '^stdlib/' "$CHANGED_PATHS" > "$_tests.paths"
  if [ -s "$_tests.paths" ]; then
    xargs grep -lF -f "$_tests.paths" /dev/null < "$_tests" 2>/dev/null | sed 's/^/0 /'
  fi
  git ls-files -co --exclude-standard 'compiler/*.mdk' 'stdlib/*.mdk' 'test/*.mdk' |
    grep -v 'fixtures' > "$_tests.modules"
  xargs grep -E '^(export +)?import +[a-z]' /dev/null < "$_tests.modules" 2>/dev/null > "$_tests.imports"
  awk '
    function place(m, dir,    i, p) {
      gsub(/\./, "/", m)
      for (i = 1; i <= 4; i++) {
        p = (i == 1 ? dir : i == 2 ? "compiler/" : i == 3 ? "stdlib/" : "test/") m ".mdk"
        if (p in module) return p
      }
      return ""
    }
    part == "modules" { module[$0] = 1; next }
    part == "tests" { wanted[$0] = 1; next }
    part == "changed" { module[$0] = 1; at[$0] = 0; queue[++last] = $0; next }
    {
      colon = index($0, ":")
      from = substr($0, 1, colon - 1); name = substr($0, colon + 1)
      sub(/^(export +)?import +/, "", name)
      match(name, /^[A-Za-z0-9_.]*/); name = substr(name, 1, RLENGTH); sub(/\.$/, "", name)
      dir = from; sub(/[^\/]*$/, "", dir)
      to = place(name, dir)
      if (to == "" && sub(/\.[^.]*$/, "", name)) to = place(name, dir)
      if (to != "") importers[to] = importers[to] " " from
    }
    END {
      for (i = 1; i <= last; i++) {
        n = split(importers[queue[i]], next_ones, " ")
        for (j = 1; j <= n; j++) if (!(next_ones[j] in at)) {
          at[next_ones[j]] = at[queue[i]] + 1; queue[++last] = next_ones[j]
        }
      }
      for (t in wanted) if (at[t] > 0) print at[t], t
    }
  ' part=modules "$_tests.modules" part=tests "$_tests" part=changed "$CHANGED_PATHS" \
    part=imports "$_tests.imports"
}

if [ -n "${PREFLIGHT_INLANG_ONLY:-}" ]; then
  _max="${PREFLIGHT_INLANG_MAX:-30}"
  case "$_max" in ''|*[!0-9]*) echo "preflight: PREFLIGHT_INLANG_MAX takes a number" >&2; exit 1 ;; esac
  _own="$(printf '%s\n' $inlang_run | grep -c .)"
  _added=0
  _left=0
  _reached="$(_inlang_reached | LC_ALL=C sort -k1,1n -k2,2)"
  while read -r _far _if; do
    [ -n "$_if" ] || continue
    case " $inlang_run " in *" $_if "*) continue ;; esac
    if [ "$_added" -lt "$_max" ]; then
      _added=$((_added + 1))
      inlang_run="$inlang_run $_if"
    else
      _left=$((_left + 1))
    fi
  done <<REACHED
$_reached
REACHED
  # The architecture gate pins what each compiler module imports and defines. It is a
  # native gate, so no `make test` step has it.
  _arch=0
  grep '^compiler/.*\.mdk$' "$CHANGED_PATHS" | grep -qv '_test\.mdk$' && _arch=1

  echo "── in-language tests: $_own of the changed files, $_added that name or import one ─────"
  _print_inlang
  [ "$_arch" -eq 0 ] || echo "  GATE      arch_boundaries"
  [ "$_left" -eq 0 ] ||
    echo "  NOT RUN: $_left more that reach a changed module, past PREFLIGHT_INLANG_MAX=$_max; CI's \`inlang\` check runs them"
  if grep -q '^stdlib/' "$CHANGED_PATHS"; then
    echo "  NOT RUN: test/stdlib_suite_test.mdk, which runs the tests of every stdlib module"
  fi
  [ -z "${PREFLIGHT_DRY:-}" ] || exit 0
  if [ -z "$inlang_run" ] && [ "$_arch" -eq 0 ]; then
    echo "preflight: no in-language test reaches these changes, so none ran."
    exit 0
  fi
  if ! _why="$(MEDAKA_STRICT=1 "$ROOT/medaka" --version 2>&1)"; then
    echo "$_why" >&2
    echo "preflight: ./medaka is missing or older than its sources, and this mode builds nothing: make medaka" >&2
    exit 1
  fi
  # One command for up to five files of a profile, which then share a front end, and
  # JOBS commands at once. A command prints when it is done, all it said only when red.
  _cmds="$CHANGED_PATHS.index.cmds"
  mkdir "$_cmds" || exit 1
  for _if in $inlang_run; do
    _inlang_configs "$_if" | while IFS= read -r _p; do printf '%s|%s\n' "$_p" "$_if"; done
  done | awk -F '|' -v dir="$_cmds" -v medaka="$ROOT/medaka" '
    { p = $1 "|" $2
      if (!(p in cmd) || held[p] == 5) { cmd[p] = ++n; held[p] = 0; head[n] = "env " $1 " \"" medaka "\" test " $2 }
      files[cmd[p]] = files[cmd[p]] " " $3; held[p]++ }
    END { for (i = 1; i <= n; i++) {
      one = dir "/" i
      print head[i] files[i] " > \"" one ".log\" 2>&1 && : > \"" one ".ok\"" > one
      close(one)
      print one } }' |
    xargs -P "${JOBS:-3}" -I{} sh -c '
      sh "$1"
      { [ -f "$1.ok" ] && grep "^[^ ]*: .* passed$" "$1.log"; } || cat "$1.log"' sh {}
  # A command passed when it left its `.ok`: one that was killed leaves nothing.
  rc=0
  for _one in "$_cmds"/*; do
    case "$_one" in *.ok|*.log|*'*') ;; *) [ -f "$_one.ok" ] || rc=1 ;; esac
  done
  if [ "$_arch" -eq 1 ]; then
    "$ROOT/medaka" gate run --no-stale-check arch_boundaries || rc=1
  fi
  echo "preflight: in-language tests $([ "$rc" -eq 0 ] && echo passed || echo FAILED). No other gate ran; CI runs them all."
  exit "$rc"
fi

# ── resolve gates → the ORACLES they actually need ───────────────────────────
#
# ⚠️ A PATTERN THAT MATCHES ZERO GATES IS AN ERROR, NOT AN EMPTY SET.
#
# A pattern comes from a row, whose `run` may be gone, or from a project's
# `<project>/test/*`, which may hold no gate. The changed file would then resolve to
# NO GATE AT ALL, and preflight would report success having tested it with nothing.
# "This didn't run" must never be indistinguishable from "this passed."
gates=""
# `set -f` (noglob), NOT just for this outer split: $pats is an unquoted variable
# expansion, so without it a pattern that happens to literally match a real
# on-disk path (e.g. 'pds/test/*', which DOES match pds/test/*.sh files —
# unlike 'sqlite/test/*oracle', which never matches a real filename because
# real oracle files end '_oracle.sh' not literal 'oracle') gets pathname-
# expanded HERE, before the intended two-arm resolution below ever runs —
# corrupting the pattern into an already-extensioned filename that then fails
# the '$pat.sh' suffix the inner loop appends.
# `set +f` for the INNER loop, which relies on genuine glob expansion to
# resolve '$pat.sh' against real files.
set -f
for pat in $pats; do
  matched=0
  set +f
  # Resolve against BOTH $ROOT/test/ and $ROOT/ — the same rule run_gates.sh,
  # build_oracles.sh --for, diff_compiler_ci_shard_coverage.sh and ci.yml's `plan`
  # step use, so a pattern naming a gate outside test/ ('sqlite/test/*oracle')
  # resolves identically in every one of them. Without it the
  # guard below would fire on a pattern the selection had just emitted.
  for g in "$ROOT"/test/$pat.sh "$ROOT"/$pat.sh; do
    [ -f "$g" ] || continue
    matched=1
    case " $gates " in *" $g "*) ;; *) gates="$gates $g" ;; esac
  done
  set -f
  # A `kind = "native"` entry (#2591) has no script for those globs to find, so
  # it resolves by registry NAME. Under noglob the word split cannot expand a
  # registry row, while `case` patterns still glob — which is what keeps
  # 'diff_compiler_*' selecting a native gate exactly as it selects a script one.
  for _row in $_native_pairs; do
    case "${_row%%:*}" in
      $pat)
        _ng="$ROOT/${_row#*:}"
        [ -f "$_ng" ] || continue
        matched=1
        case " $gates " in *" $_ng "*) ;; *) gates="$gates $_ng" ;; esac ;;
    esac
  done
  if [ "$matched" -eq 0 ]; then
    set +f
    echo "preflight: FAIL — the selection names '$pat', which matches NO gate."
    # Two causes with different remedies: a registry row whose gate file is gone, or a
    # project that has a manifest and no floor gate yet.
    _no_floor_proj=""
    for _pr in $_projects; do
      if [ "$pat" = "$_pr/test/*" ]; then
        _no_floor_proj="$_pr"
        break
      fi
    done
    if [ -n "$_no_floor_proj" ] && { [ ! -d "$ROOT/$_no_floor_proj/test" ] || \
        [ -z "$(git -C "$ROOT" ls-files "$_no_floor_proj/test/*.sh" 2>/dev/null)" ]; }; then
      echo "  A project with a manifest and no floor gate cannot be enrolled:"
      echo "  a ci.yml shard pattern matching NO gate is a hard ::error::."
      # The selection is right here; what is missing is the gate and its row, as
      # diff_compiler_project_enrolment.sh's own FLOOR and CI failures say.
      echo "  Your change would have been tested by NOTHING. The selection is right; the"
      echo "  ENROLMENT is incomplete. Add a floor gate under $_no_floor_proj/test/,"
      echo "  then a glob (e.g. '$_no_floor_proj/test/*') to a shard's pattern: in"
      echo "  .github/workflows/ci.yml, chosen by measured cost (sh scripts/ci_shard_cost.sh)."
      echo "  sh test/diff_compiler_project_enrolment.sh checks all three legs."
    else
      echo "  A gate was probably renamed or deleted without its row."
      echo "  Your change would have been tested by NOTHING. Correct the row's \`run\` in test/gates.toml."
    fi
    exit 1
  fi
done
# NOTE: noglob STAYS ON from here to end of script. Every consumer of $pats
# below — the LOCAL_SKIP filter (which REWRITES $pats), the re-resolve, and the
# unquoted `--for $pats` / `run_gates.sh $pats` argument splits — needs word
# splitting but must NEVER pathname-expand a pattern like 'pds/test/*' that
# literally matches real files. `set -f` gives exactly that; `case` patterns are
# unaffected, and it is not inherited by child processes, so build_oracles.sh
# and run_gates.sh still glob normally on their own. RUN-PDS0-006.

# ── PREFLIGHT_DRY=1: print the derived gate set and stop ──────────────────────
# The change→gate derivation is the part most likely to silently under-run, and it was
# the only part with no way to inspect it short of a full 5-minute build+run. Now you
# can ask it what it WOULD run, which is also how the T8/T15 integration cases are
# verified.
#
# It is ALSO what .github/workflows/ci.yml's `detect` job runs to narrow the
# `pull_request` gate run (the `merge_group` run stays FULL). So it must be free —
# no `make medaka`, no oracle build, nothing but the derivation. It runs BEFORE the
# build for exactly that reason; do not move the build back above it.
#
# Three machine-readable prefixes, deliberately stable — CI parses them:
#   GATE      <repo-relative path of a gate this diff selects>
#   UNMAPPED  <changed path no gate names>
#   FULL      <reason this diff has whole-suite blast radius>
# CI narrows a `pull_request` run ONLY when there is no FULL line and every UNMAPPED
# path is provably prose (its own docs allowlist decides that). Anything else widens
# it back to the full suite. `merge_group` is never narrowed, whatever this prints.
#
# ⚠️ EVERYTHING ABOVE THIS EXIT IS A STATEMENT ABOUT THE DIFF, NOT ABOUT THIS BOX (#402).
# CI cannot tell the two apart — it just reads the GATE lines. So a gate this script
# declines to RUN for local cost reasons must still be PRINTED here, and must be dropped
# below, in LOCAL_SKIP. Putting a cost decision above this line silently exports it to
# every PR: `gates (engines)` reported SUCCESS in 5s having run ZERO gates on every
# backend PR because `diff_compiler_engines` was "locally skipped" by being absent from
# the selection that CI reads.
if [ -n "${PREFLIGHT_DRY:-}" ]; then
  printf '── would run %s of %s gate(s) ─────\n' \
    "$(printf '%s\n' $gates | grep -c .)" "$(_all_gates | wc -l | tr -d ' ')"
  for g in $gates; do printf '  GATE      %s\n' "${g#"$ROOT"/}"; done
  if [ "$full_suite" -eq 1 ]; then
    printf '── BLAST RADIUS: this diff touches something used everywhere ─────\n'
    for r in $full_reasons; do printf '  FULL      %s\n' "$r"; done
    # DERIVED, never hand-written: this line is program OUTPUT, so a stale cardinal
    # here is a lie told on every blast-radius run, not just to a comment reader.
    # ⚠️ noglob (`set -f`) is ON from the pattern resolver to the end of this script,
    # so the glob is expanded in a subshell that turns it back off — otherwise this
    # counts `1`, the literal unexpanded pattern.
    printf '  (locally that means all %s diff_compiler_* gates; in CI it means the whole suite.)\n' \
      "$(set +f; ls "$ROOT"/test/diff_compiler_*.sh 2>/dev/null | grep -c .)"
  fi
  if [ -n "$inlang_run" ]; then
    # SURFACED IN DRY ON PURPOSE: a step the real run will perform must appear in the
    # dry-run's account of the real run.
    printf '── would also run the IN-LANGUAGE suite (`make test`; the `inlang` check) ─────\n'
    _print_inlang
  fi
  if [ -n "$unmapped" ]; then
    printf '── %s path(s) no gate names in test/gates.toml ─────\n' \
      "$(printf '%s\n' $unmapped | grep -c .)"
    for u in $unmapped; do printf '  UNMAPPED  %s\n' "$u"; done
  fi
  if [ -n "$nightly" ]; then
    printf '── nightly gates that read these paths, run by no pull request ─────\n'
    for _g in $nightly; do printf '  NIGHTLY   %s\n' "$_g"; done
  fi
  exit 0
fi

# ⚠️ `$inlang_run` is part of the "is there anything to do?" test, not just `$pats`.
# A module that only the Makefile's `test:` recipe runs may select no gate, and exiting
# here would skip the one check that can see it.
[ -n "$pats" ] || [ -n "$inlang_run" ] || { echo "preflight: no gates map to these changes (docs/config only?) — nothing to run."; _record_pass 0; exit 0; }

# ── UNMAPPED, on the REAL run path too — not just under PREFLIGHT_DRY ────────
#
# The whole-tree gates run for any diff, so `$pats` is not empty for a path no row
# names, and the exit above is not what reports it. Without this block a Makefile-only
# diff would run them, print a clean green, and say NOTHING about having examined no
# part of what changed.
#
# ⚠️ DIAGNOSTIC ONLY. This block must never skip, exit, or drop a gate:
# diff_compiler_source_bytes legitimately covers these paths and still runs below.
# Do not turn this back into an exit-0 short-circuit.
if [ -n "$unmapped" ]; then
  printf '── %s path(s) no gate names in test/gates.toml ─────\n' \
    "$(printf '%s\n' $unmapped | grep -c .)"
  for u in $unmapped; do printf '  UNMAPPED  %s\n' "$u"; done
  printf '  No per-file-targeted gate was derived for the path(s) above — only whole-tree\n'
  printf '  gates (diff_compiler_source_bytes and friends) reach them. A green run below\n'
  printf '  is NOT evidence that anything examined them. If they deserve targeted\n'
  printf '  coverage, name them in the `sources` of the gate that reads them (test/gates.toml).\n'
fi

# ── LOCAL_SKIP: what THIS BOX declines to pay for. Not what the diff misses. ──
#
# ⚠️ THIS BLOCK IS BELOW THE PREFLIGHT_DRY EXIT ON PURPOSE. DO NOT MOVE IT UP. (#402)
#
# The two questions this script answers are different, and only one of them is CI's:
#
#     which gates does this diff TOUCH?   -> the selection above. CI READS THIS.
#     which of those will I run HERE?     -> this block. Local only. CI never sees it.
#
# They were the same answer until #402, and the selection was where the cost decision lived —
# `diff_compiler_engines` was skipped locally by simply never being added. .github/
# workflows/ci.yml derives its `pull_request` gate set by running this script with
# PREFLIGHT_DRY=1 (deliberately — one derivation, not two drifting copies), so it
# inherited the omission and skipped the gate on the PR too. `gates (engines)` reported
# SUCCESS in 5 seconds having run ZERO gates on every backend change, while the summary
# at the bottom of this file promised "CI runs these on the PR". Both halves were
# reasonable; composing them made the suite lie.
#
# The cost is real and the local skip is deliberate: the entire three-engine fixture
# corpus × (medaka build + clang), minutes of wall time, on a box several agents share.
# It just is not a claim about the diff.
#
# ⚠️ No fixture count and no wall-clock number is written down here, on purpose. The
# gate itself says why (test/lib_engines_differential.sh: "Corpus size is NOT hardcoded
# here on purpose … a hand-maintained total rots the moment it does. The gate derives
# and reports the live count itself; read it off a run."). A cardinal in this comment
# rots the same way and is invisible when it does — the count written here before
# 2026-08-26 had drifted by hundreds. Measure, don't quote.
#
# A pattern is dropped when an entry below matches it whole. A wildcard ('diff_compiler_*', a blast-radius diff)
# that still matches the gate legitimately pulls it back in and it runs like any other —
# the re-resolve below is what makes that fall out for free rather than needing a rule.
#
# `playground/e2e/run` launches the SYSTEM Google Chrome through Playwright and needs a
# freshly built playground/dist/playground.wasm (~2.6 MB, gitignored). It is a NIGHTLY
# gate, selected only when its own script changes, not a
# PR gate (.github/workflows/nightly.yml `playground-e2e`; see the reasoning in
# test/CI-COVERAGE-EXCEPTIONS.txt), so no PR shard runs it either.
LOCAL_SKIP='diff_compiler_engines_part* playground/e2e/run'

local_skipped=""
_np=""
for _p in $pats; do
  _skip=0
  for _s in $LOCAL_SKIP; do
    # shellcheck disable=SC2254  # a LOCAL_SKIP entry is a glob over gate patterns
    case "$_p" in $_s) _skip=1 ;; esac
  done
  if [ "$_skip" -eq 1 ]; then local_skipped="$local_skipped $_p"; else _np="$_np $_p"; fi
done
pats="$_np"

if [ -n "$local_skipped" ]; then
  # Re-resolve the surviving patterns against the same two roots the resolver above
  # uses, so `$gates` keeps describing exactly what will run. Re-resolving (rather than
  # subtracting a path) is what preserves the wildcard case: if 'diff_compiler_*' is
  # still in $pats it matches the skipped gate again and it comes back, correctly.
  gates=""
  for pat in $pats; do
    set +f          # the INNER loop needs real globbing (mirrors the resolver above)
    for g in "$ROOT"/test/$pat.sh "$ROOT"/$pat.sh; do
      [ -f "$g" ] || continue
      case " $gates " in *" $g "*) ;; *) gates="$gates $g" ;; esac
    done
    set -f
    for _row in $_native_pairs; do   # the native arm, mirroring the resolver above
      case "${_row%%:*}" in
        $pat)
          _ng="$ROOT/${_row#*:}"
          [ -f "$_ng" ] || continue
          case " $gates " in *" $_ng "*) ;; *) gates="$gates $_ng" ;; esac ;;
      esac
    done
  done
  [ -n "$pats" ] || {
    echo "preflight: every gate this diff derives is a local-only skip ($local_skipped) — nothing to run HERE."
    echo "  That is a LOCAL cost decision, not a coverage gap: CI's pull_request run derives and RUNS them."
    exit 0
  }
fi

# ── BLAST RADIUS: say so BEFORE you spend the box on it (#492) ───────────────
#
# `mark_full` adds the `diff_compiler_*` catch-all, so for a blast-radius path
# (stdlib/core.mdk, compiler/support/*, compiler/entries/*, …) `make preflight` IS the
# full diff_compiler_* suite (`ls test/diff_compiler_*.sh | wc -l` — do not hand-write
# the number here) — the exact thing AGENTS.md tells agents never to run locally. The
# WIDENING IS CORRECT AND STAYS: a prelude change moves essentially every golden, and a
# narrow preflight would report green having run lexer + snapshot + doctests.
#
# The bug was that it was INVISIBLE. PREFLIGHT_DRY has printed this banner for a while,
# but the run path — the one agents actually take — said nothing, so an agent obeyed
# "the loop", the shared box hit load 30, and the agent got blamed for ignoring a brief
# they had followed to the letter. Two were killed for this in one session. An
# instruction that silently expands into what another instruction forbids is worse than
# either alone: the person who obeys is the one who pays.
#
# So: announce it, and offer a documented way out that does NOT lie about coverage.
# PREFLIGHT_NO_FULL=1 runs NOTHING and says so — it deliberately does NOT fall back to a
# narrower subset, because a suite that reports green while testing less than it appears
# to is this repo's #1 hazard, and the whole point here is that the narrow set is wrong.
if [ "$full_suite" -eq 1 ]; then
  echo
  echo "── ⚠️  BLAST RADIUS — THIS IS THE FULL SUITE ─────────────────"
  for r in $full_reasons; do echo "  FULL      $r"; done
  echo "  A path in this diff is used everywhere, so the selection widened to the"
  echo "  'diff_compiler_*' catch-all: this run IS the whole local gate suite, not a"
  echo "  targeted subset. On this SHARED box that takes the load average past 10 and"
  echo "  turns everyone else's 30-second gate into minutes."
  echo
  echo "  The widening is CORRECT — a prelude/support change moves essentially every"
  echo "  golden, and a narrow run here would be green for the wrong reason."
  echo "  Preferred: push and let CI run it across its parallel runners."
  echo
  echo "  To decline locally:  PREFLIGHT_NO_FULL=1 sh test/preflight.sh"
  echo "  Exact command this run is about to become:"
  echo "      sh test/run_gates.sh $pats"
  echo
  if [ -n "${PREFLIGHT_NO_FULL:-}" ]; then
    echo "── PREFLIGHT_NO_FULL=1 — DECLINED. RAN NOTHING. ──────────────"
    echo "  This is NOT a pass and NOT a coverage statement: zero gates ran here."
    echo "  Nothing about this diff has been verified locally. Push and let CI answer —"
    echo "  CI is the authority regardless (preflight is a filter, never an authority)."
    # The in-language tests of the changed files are cheap, and no gate runs them, so
    # declining the gate suite does not decline these too without being asked.
    if [ -n "$inlang_run" ] && [ "${PREFLIGHT_SKIP_INLANG:-}" != 1 ]; then
      echo "  NOT RUN: inlang ($(printf '%s\n' $inlang_run | grep -c .) entries)"
      _print_inlang
      echo "  Run them, or set PREFLIGHT_SKIP_INLANG=1 to decline them as well."
      exit 1
    fi
    exit 0
  fi
fi

# ── who still names what this diff deletes (#5014) ───────────────────────────
# Printed before the build: each hit is a row some gate below, or CI, would red on.
if [ -z "${PREFLIGHT_CHANGED_FILE:-}" ] && [ -f "$ROOT/test/removed_names.sh" ]; then
  sh "$ROOT/test/removed_names.sh" "$BASE"
fi

# ── build the compiler ───────────────────────────────────────────────────────
#
# NO EMITTER BORROW. `make medaka` cold-bootstraps from compiler/seed/emitter.ll.gz.
#
# This block used to `cp` an emitter out of /root/medaka or a SIBLING WORKTREE, on the
# stated grounds that "a fresh worktree cannot cold-bootstrap". That justification is
# FALSE — measured on 2026-07-16 in a fresh worktree with no ./medaka_emitter:
#
#     BOOTSTRAP-FROM-SEED PASS: built .../medaka_emitter OCaml-free from the gzipped seed.
#
# and AGENTS.md says so directly: "A fresh worktree has NO ./medaka_emitter and that is
# FINE — it cold-bootstraps from compiler/seed/emitter.ll.gz and works."
#
# The borrow was actively harmful. AGENTS.md bans exactly this cp for worktree-isolated
# subagents: reading from a tree that is not yours can trip the auto-mode isolation
# classifier, and the denial is STATEFUL — it carries forward and blocks every later
# `make` you attempt, including a clean cold-bootstrap entirely inside your own worktree.
# An agent lost a whole session to this cp on 2026-07-16. So THE SANCTIONED AGENT LOOP
# was silently performing the one command the docs tell agents never to run, in the tree
# of whichever sibling agent happened to be live. Same disease as #492 and #470: the
# tooling made the banned path the silent default.
#
# The cost of not borrowing is the SEED BOOTSTRAP ONLY — measured 31s on this box
# (2026-07-16, `time sh test/bootstrap_from_seed.sh` -> real 0m31.003s, exit 0). It is not
# the ~1m52s a fresh `make medaka` takes: stages A and B run in the BORROW path too, because
# `cp` copies the emitter binary but NOT $ROOT/.medaka_emitter.srcstamp, so the borrowed
# emitter reads as "provenance unknown" and gets rebuilt from source anyway
# (build_native_medaka.sh:212-221 — "fresh bootstrap, or copied in from another tree" is ONE
# branch). Borrowing buys 31s and risks the session. Do not reintroduce it.
echo "── building ./medaka ─────────────────────────────────────────"
make -C "$ROOT" medaka >/dev/null 2>&1 || { echo "preflight: make medaka FAILED"; _record_pass 1; exit 1; }

# Build this diff's oracles by DELEGATING to build_oracles.sh --for. Do not re-derive
# the set here.
#
# preflight used to scrape `test/bin/<name>` out of the gate scripts itself, with the
# same one-line grep build_oracles uses — but WITHOUT build_oracles' crucial second
# step: intersecting the scraped names against the authoritative ENTRIES list. The grep
# matches COMMENTS, and a snapshot gate's header carried a comment naming
# `test/bin/desugar_batch` — an oracle whose entry was deleted when that gate was
# migrated into the snapshot corpus. So preflight dutifully tried to build a
# nonexistent oracle and hard-failed:
#
#     preflight: oracle build FAILED: desugar_batch
#
# after ~4.5 minutes of building. That made preflight — THE agent inner loop — unusable
# for ANY compiler-source change, since snapshot_frontend is in almost every gate set.
#
# The bug is not really the grep. It is that TWO PLACES derived the same set and only one
# of them knew the rule. So now there is one: build_oracles.sh --for is the single source
# of truth for "which oracles does this gate set need", and preflight calls it. Same
# derivation, one implementation, cannot drift again.
rc=0

# ⚠️ BOTH of these are guarded on `$pats` being NON-EMPTY, and that guard is not
# defensive tidiness. `build_oracles.sh --for` with no pattern builds EVERY oracle
# and `run_gates.sh` with no pattern runs EVERY gate — i.e. word-splitting an empty
# `$pats` turns the narrowest possible diff into the two commands AGENTS.md most
# explicitly forbids. That path became reachable the moment `$inlang_run` alone could
# get us past the "nothing to run" exit above.
if [ -n "$pats" ]; then
  printf '── building the oracles these gates read ─────\n'
  if ! sh "$ROOT/test/build_oracles.sh" --for $pats; then
    echo "preflight: oracle build FAILED"
    _record_pass 1
    exit 1
  fi

  # ── run the targeted gates ─────────────────────────────────────────────────
  echo
  echo "── gates ─────────────────────────────────────────────────────"
  sh "$ROOT/test/run_gates.sh" $pats || rc=$?
fi

# ── the in-language suite, for the modules `make test` names ─────────────────
# Needs no oracle and no golden — `./medaka test` typechecks the file and runs its
# doctests against the ./medaka just built above.
if [ -n "$inlang_run" ]; then
  echo
  echo "── in-language suite (\`make test\` names these; the \`inlang\` required check) ──"
  for _if in $inlang_run; do
    _configs=$(_inlang_configs "$_if")
    if [ -z "$_configs" ]; then
      echo "preflight: no in-language profile for $_if" >&2
      rc=1
      continue
    fi
    while IFS='|' read -r _env _flags; do
      # Environment assignments and flags are plain recipe words, split on purpose.
      # shellcheck disable=SC2086
      env $_env "$ROOT/medaka" test $_flags "$ROOT/$_if" || rc=1
    done <<EOF
$_configs
EOF
  done
fi

# ── SAY WHAT YOU DID NOT RUN. Never be quiet about this. ─────────────────────
#
# The total comes from the universe `$gates` is drawn from, scripts and native gates
# alike; a narrower one would count more gates run than exist (#113, #4941). And
# `diff_compiler_engines` is named as a skip only when it was one: a wildcard pattern
# brings it back into `$gates`.
total_gates=$(_all_gates | wc -l | tr -d ' ')
ran_count=$(printf '%s\n' $gates | grep -vc '^$')
remaining=$(( total_gates - ran_count ))
if [ "$remaining" -lt 0 ]; then
  # Every pattern resolves to a gate file of the universe counted above, so this is
  # a bookkeeping bug (#113): say so rather than clamp it away.
  echo "preflight: INTERNAL INCONSISTENCY — ran_count ($ran_count) exceeds total_gates ($total_gates); the skip-count math below is WRONG. Report this, don't trust the number."
  remaining=0
fi

# WHERE a skipped gate actually runs is not one answer, it is three — and printing the
# wrong one is how #402 stayed invisible. "CI runs these on the PR" was asserted
# unconditionally, including for gates the PR run had ALSO just been told to skip.
# Say which of the three this is, every time.
engines_gate="$ROOT/test/diff_compiler_engines_part"
case " $gates $local_skipped " in
  *" $engines_gate"[0-9]*)
    engines_line="  diff_compiler_engines_part* ran above (pulled in by a wildcard gate match) — not a skip" ;;
  *" diff_compiler_engines_part"[0-9]*)
    engines_line="  diff_compiler_engines_part* the 3-engine differential (whole fixture corpus × clang, in
                             three parts). This diff DOES touch it — skipped HERE for cost
                             only; CI's PR run derives it and RUNS it." ;;
  *)
    engines_line="  diff_compiler_engines_part* not derived for this diff — so whichever \`gates_N\` rows
                             hold the parts will no-op on the PR too. They run FULL in the
                             merge queue." ;;
esac

cat <<EOF

── NOT RUN LOCALLY ───────────────────────────────────────────────
$engines_line
$([ -n "$inlang_run" ] && echo "  make test                  PARTIAL — ran only the modules THIS diff touched ($(echo $inlang_run)).
                             The \`inlang\` check runs the whole recipe, doctests of every
                             module it names." \
                       || echo "  make test                  the in-language suite (doctests/props). No module this diff
                             touches is named in the Makefile's \`test:\` recipe, so nothing
                             here would run it; the \`inlang\` check runs it in full.")
  the other $remaining of $total_gates gates

  This preflight is a FILTER, not an authority. A green run here means the gates
  most likely to notice your change did not break — nothing more. Push a branch and
  open a PR; CI runs the full suite on free hosted runners. DO NOT merge on this.
EOF

_record_pass "$rc"
exit "$rc"
