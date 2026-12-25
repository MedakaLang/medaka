#!/bin/sh
# diff_compiler_must_fail.sh — the MUST-FAIL suite: make the TRACKER self-drain.
#
# Every fixture here asserts that an OPEN issue's bug STILL REPRODUCES. When someone
# fixes the bug, the pinned observation stops holding, this gate goes RED, and the
# failure message tells them to close the issue and delete the fixture.
#
# ⭐ WHY THIS EXISTS (#547). `needs-repro` marks the claims nobody has confirmed.
# NOTHING marked the ones that silently became FALSE. When the backlog was re-derived
# on 2026-07-14, SIX entries were already fixed — two of them labelled "silent build
# miscompile", one billed as "the best value-to-risk item on the board". #72 had all
# four of its holes fixed and sat open regardless. Every one of those cost a later
# agent a read, several cost a full investigation. A bug list is a statement encoding
# a fact about the code ("this is broken") with NO DERIVATION AND NO EXPIRY — the
# exact disease .claude/ORCHESTRATING.md's "DERIVE, don't encode" section describes.
# This is the expiry.
#
# ── ⚠️ READ THIS BEFORE YOU ADD A FIXTURE: RUN IT, DO NOT REASON ABOUT IT ──────
#
# A FIXTURE IS A CLAIM ABOUT THE BROKEN BUILD, SO ONLY THE BROKEN BUILD CAN CHECK IT.
# You cannot derive a pin by reading the issue title. The agent who built this suite
# reasoned six repros out of six issue titles and THE BINARY CORRECTED TWO OF THEM —
# both had read as self-evidently correct. (One "reproduced" a bug in an interface
# declaration that was really a missing `where`; one's control was a syntax error the
# author had written himself and nearly filed as a finding.) Three non-discriminating
# probes were written in ONE session in this repo, each reading as obviously right.
#
#   Write the fixture. RUN it. Paste the REAL output into claim.txt. Never the reverse.
#
# ⚠️ AND MEASURE THE EXIT CODE WITH A FILE REDIRECT, NEVER A PIPELINE. `medaka run x.mdk |
# head`, `... | grep`, `... | tail` all report the exit status of the LAST stage, so a
# fixture that E-PANICs at exit 1 reads as exit 0 and you pin the wrong number — silently,
# with plausible-looking stdout. Write `medaka run x.mdk > out 2>&1; echo $?` and read the
# file. This has now bitten three people on this suite, including one working from a brief
# that warned about it.
#
# ── HOW A FIXTURE REFUSES TO CONFUSE "STILL BROKEN" WITH "SOMETHING ELSE BROKE" ──
#
# This is the whole design problem. A fixture that passes because the compiler crashed
# for an UNRELATED reason is WORSE THAN NO FIXTURE — it launders a regression as
# evidence that a bug is still open. Cf. #463: the shadow gate's BUILD_CRASH verdict
# accepts ANY nonzero exit, so an unrelated crash reads as the pinned bug. Hence:
#
#   1. NO ASSERTION IS EVER "NONZERO" OR "IT CRASHED". Every claim pins an EXACT exit
#      code AND an exact observable — stdout bytes, or a diagnostic's stable `code` +
#      `range` + message. An unrelated failure has a different exit or different bytes,
#      so it FAILS rather than matching.
#   2. EVERY FIXTURE SHIPS A CONTROL — a near-identical program isolating the bug's ONE
#      distinguishing feature, which must stay GREEN. #508 pins "a guard in an impl
#      method body is a parse error" and its control is the SAME GUARD standalone, which
#      must parse clean. If the control breaks, either the environment moved or the
#      control encodes behaviour the fix changed. This gate says CONTROL-BROKE, a verdict
#      distinct from both PASS and DRAINED, so "you broke the prelude" can never be read as "you fixed #508".
#      A fixture with no sensible control must say `control: none <reason>` OUT LOUD.
#      Silence is not an option; declining a control is a deliberate, visible act.
#   3. `checked N fixtures` is printed, and N == 0 IS A FAILURE. "This didn't run" must
#      never look like "this passed" — every silent-green bug in this repo is that
#      sentence.
#
# ── ⚠️ CHOOSING A PIN: A PIN THAT MOVES FOR AN UNRELATED REASON IS A FALSE DRAIN ─
#
# A false drain is WORSE THAN NO FIXTURE: the row goes RED, a reader believes the issue
# is fixed, and closes a LIVE BUG on the strength of it. So pin the NARROWEST thing that
# is actually the defect, and nothing else:
#
#   diag:         code + range + FULL MESSAGE. Use when THE MESSAGE IS THE DEFECT —
#                 #532 (never says `test` is reserved), #66/#135 (blames indentation).
#   diag-code:    code + range ONLY. THE DEFAULT per TESTING-DESIGN §4.5 ("the assertion
#                 is on `code` + `range` (stable); the prose can change freely").
#                 Use when the message legitimately varies. #333's message embeds the
#                 ENTIRE stdlib module list — a `diag:` pin there would drain the day
#                 someone adds a stdlib module, an event with no relation to #333.
#   stdout:       exact whole stdout. stdout-bytes: same, no trailing newline appended.
#   stdout-line:  each named EXACT WHOLE LINE must be present. For large dumps no fixture
#                 can pin whole — #93's `check --types` prints every prelude scheme, which
#                 move whenever the prelude does. Literal whole-line, never substring,
#                 never regex (ppx_expect and Dune both shipped regex matchers and then
#                 DELIBERATELY REMOVED them). Pin BOTH the bug's line AND a line proving
#                 the command still ran.
#   stderr-line:  the same literal whole-line rule, graded against the verb's STDERR side
#                 file ($out.err, #1130). The text of an eval E-PANIC lives there. NOT valid
#                 on `cmd: build`: that verb merges stderr into stdout (2>&1), so a
#                 stderr-line claim on it is MALFORMED rather than silently ungraded.
#   control-exit: the exit code the CONTROL must return (default 0, #1144). Use it when the
#                 control is a REJECTED near-twin of the pin: its rejection is the point.
#                 A non-zero control-exit waives the check-json "diagnostic-free" rule.
#   file-after:   the fixture's bytes after an in-place rewrite (fmt --write).
#
# Ask of every pin: "what ELSE in this repo could move this string?" If the answer is
# anything at all, pin something narrower.
#
# ── DIAGNOSTIC PINS ARE HAND-WRITTEN AND DELIBERATELY NOT BLESSABLE ─────────────
#
# There is no --bless here, on purpose (docs/ops/TESTING-DESIGN.md §4.5). A must-fail
# row you can rubber-stamp is a skip-list with extra steps, and a skip-list CANNOT
# NOTICE AN ACCIDENTAL FIX, so it rots — that is how test/ported/ died. Pins key on the
# stable `code` from `check --json` (DIAGNOSTIC-CODES-DESIGN.md), so message prose can
# be reworded freely without touching this suite; only the CODE and RANGE are load-bearing.
#
# ── THE MEMBER SET IS DERIVED, NEVER ENCODED ───────────────────────────────────
#
# The fixture set is `ls test/must_fail_fixtures/`. There is NO table in this script and
# NO count in this header. Adding a fixture is adding ONE DIRECTORY — no gate edit,
# nothing to remember, and no coverage self-audit to forget (contrast
# diff_compiler_shadow_semantics.sh, which needs one precisely BECAUSE it encodes a set
# it could have derived). Three issues — #446, #87, #516 — shipped a wrong fixture count,
# one of them while citing the AGENTS.md passage warning against exactly that.
#
# ── WHERE THIS RUNS, AND WHY IT IS NOT IN A GATE SHARD ─────────────────────────
#
# It is a NAMED step in the `compiler-soundness` job (.github/workflows/ci.yml), not a
# shard. A gate shard is NARROWED on `pull_request` by test/preflight.sh's path map: a fix
# to compiler/frontend/parser.mdk derives 'diff_compiler_parse*' and would NOT derive this
# gate — so the drain would only fire in the MERGE QUEUE, bouncing the PR after review.
# The alternative — adding this gate to a dozen preflight `add` arms — is a
# hand-maintained map of "which bug lives in which file", i.e. the encoded-fact disease
# this gate exists to cure; it would rot on the first new fixture.
# The compiler-soundness job (narrowed on `compiler_touched`/`soundness_corpora`) already
# builds ./medaka under `if: docs_only != 'true'` — and a docs-only PR cannot fix a compiler
# bug, so that guard is exactly right. Being named in a `run:` step satisfies
# diff_compiler_ci_shard_coverage.sh (its `named` set); this basename matches no shard
# pattern, so there is no duplicate either.
#
# ── RUNNING THIS YOURSELF (#1694) ───────────────────────────────────────────────
#
# This is the tracker's self-drain, so the fixture count only grows (101 and counting) —
# it has now crossed most foreground-tool default timeouts (e.g. a 120s ceiling), and a
# plain blocking `sh test/diff_compiler_must_fail.sh` will get auto-backgrounded partway
# through. Background it yourself and poll, same remedy AGENTS.md's [L-FOREGROUND-CEILING]
# gives for `test/selfcompile_fixpoint.sh` / `diff_compiler_perf_scaling.sh` /
# `lib_engines_differential.sh` — don't sit on a blocking foreground call waiting for it.
#
# Adding a SECOND fixture for an issue that already has one is not allowed — see
# "ONE FIXTURE PER ISSUE" below; the dup-check keyed on claim.txt's `issue:` field is
# real and unconditional, and it fails the whole gate (MALFORMED), not just your new
# fixture. And file the governing issue FIRST, then name the fixture directory after its
# number: a fixture authored with a TODO placeholder in place of a real issue number
# trips the malformed-corpus check on its very first run, costing a full extra pass.
#
# Usage:  sh test/diff_compiler_must_fail.sh      (always the whole corpus; it takes no selection)
# Exit:   0 every pinned bug still reproduces, or the corpus is empty
#         (test/lib_must_fail.sh); 1 a bug DRAINED (go close the issue), a changed pin does not hold (SUSPECT), a control broke, or a claim is
#         malformed; 2 the binary is missing or stale, or a tool is missing.
set -u

[ "$#" -eq 0 ] || { echo "takes no arguments (got: $*); it always grades the whole corpus"; exit 2; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/test/lib_must_fail.sh"
MEDAKA="$ROOT/medaka"
FIXDIR="$ROOT/test/must_fail_fixtures"
# mcp-call spawns `medaka mcp`, which resolves its stdlib via MEDAKA_ROOT (default:
# the running binary's own dir, which already equals $ROOT here — explicit for clarity).
export MEDAKA_ROOT="$ROOT"

[ -x "$MEDAKA" ] || { echo "build native first: make medaka (missing $MEDAKA)"; exit 2; }
# A stale binary answers for a compiler that is not this tree's, and its warning
# lands inside the bytes the rows compare, so any row could read as DRAINED.
_stale_msg=$(MEDAKA_STRICT=1 "$MEDAKA" --version 2>&1) || {
  echo "STALE BINARY — nothing was graded, no pin drained: $_stale_msg"
  echo "Rebuild it, then re-run:  make medaka"
  exit 2
}
[ -d "$FIXDIR" ] || { echo "missing fixture dir: $FIXDIR"; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "python3 not found (needed to render check --json)"; exit 2; }

# ── THE clang GUARD (build / build-run verbs only). ────────────────────────────
#
# The build and build-run verbs invoke `medaka build`, which shells out to clang — the
# ONLY verbs here that need a native toolchain. If any SELECTED fixture uses one and clang
# is absent, this gate FAILS LOUDLY (exit 2, infra error), exactly like the missing-binary
# and missing-python3 guards above. A SKIP THAT EXITS 0 IS THE SILENT-GREEN THIS SUITE
# EXISTS TO PREVENT (#590): every wasm gate exited 0 "skipping" for months because
# wasm-tools was missing, and nobody noticed the coverage had evaporated.
# `compiler-soundness` — where this suite runs — always has clang.
if grep -lE '^(cmd|control):[[:space:]]*build(-run)?[[:space:]]' "$FIXDIR"/*/claim.txt >/dev/null 2>&1; then
  command -v clang >/dev/null 2>&1 || {
    echo "clang not found, but a fixture uses the build/build-run verb (it needs a real native compile)."
    echo "This is an INFRA ERROR, not a skip: a must-fail suite that silently skipped a build"
    echo "fixture would report GREEN having never checked it — the exact silent-green this suite"
    echo "exists to prevent. Install clang (compiler-soundness, where this runs, has it)."
    exit 2
  }
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ── bound: the RUNAWAY fuse, and NOT a grading input (#2149) ──────────────────
#
# `perl -e alarm` kills with SIGALRM, so a fuse-kill surfaces as exit 142 (128+14).
# 142 is not any fixture's pinned exit — derive, do not trust this sentence:
#   grep -h '^exit:' test/must_fail_fixtures/*/claim.txt | sort -u   # -> 0 1 134 139
# so an expected-vs-got comparison reads a fuse-kill as "the pinned exit no longer
# holds" and prints "✅ ISSUE #N APPEARS FIXED", instructing the reader to close a live
# bug and `git rm` its pin. That is the [G-MUST-FAIL] false-DRAIN class, arrived at from
# the harness side rather than from a malformed claim, and it BIT: #2149 caught
# `1575-self-naming-requires-aborts-compiler` doing exactly this, intermittently.
#
# TWO INDEPENDENT REPAIRS, because either alone still leaves a silent edge:
#
#   1. A fuse-kill is INDETERMINATE, never a drain. Enforced at the verdict site below
#      (search MUST_FAIL_TIMEOUT_RC) — the gate FAILS, loudly, saying it could not
#      decide. This is the load-bearing half: it holds no matter how the timing moves,
#      on a slower runner, under `make gates` fan-out, or on a future fixture.
#
#   2. Enough headroom that the fuse does not fire in normal operation. 60 s was NOT
#      enough and was never derived from a measurement. What the numbers say, all on
#      the #1575 fixture (the slowest in the corpus by an order of magnitude — every
#      other fixture completes in well under a second):
#        * this box, unloaded, 5 direct runs: 42.39 / 41.74 / 42.84 / 43.98 / 42.27 s
#        * as measured and reported in #2149:  55.3 - 61.7 s
#      The spread across those two environments alone is 1.5x, and the slower one was
#      already OVER the old fuse. A fuse must sit above the SLOWEST plausible run, not
#      above the fastest; 300 s is ~4.9x the slowest observation on record, which is
#      headroom for a loaded CI runner and still a decisive fuse against a genuine
#      non-termination (the thing the fuse is actually for — nothing here should take
#      minutes, and something that takes five is hung).
#      🚨 This is NOT a widened threshold ([W-QUIETER]): the fuse grades nothing. It
#      bounds a hang. The GRADING thresholds — every fixture's `exit:` and `stdout:` —
#      are untouched, and repair 1 makes the fuse strictly LOUDER than it was.
MUST_FAIL_ALARM="${MUST_FAIL_ALARM:-300}"
MUST_FAIL_TIMEOUT_RC=142
bound() { perl -e 'alarm shift; exec @ARGV or die qq(exec: $!)' "$MUST_FAIL_ALARM" "$@"; }

# Render `check --json` to one stable line per diagnostic: CODE sl:sc-el:ec message
render_diags() {
  python3 - "$1" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as fh:
        doc = json.load(fh)
except Exception as e:
    print(f"!!UNPARSEABLE-JSON {e}")
    sys.exit(0)
for f in doc.get("files", []):
    for d in f.get("diagnostics", []):
        # An unlocated diagnostic renders `range: null` (#789) — `or {}` treats
        # both a null and a missing range as empty, yielding None:None-None:None.
        r = d.get("range") or {}
        s, e = r.get("start", {}), r.get("end", {})
        print("%s %s:%s-%s:%s %s" % (d.get("code"), s.get("line"), s.get("character"),
                                     e.get("line"), e.get("character"), d.get("message")))
PY
}

# claim_get <file> <key>  -> all values for that key, one per line
#
# This gate reads only the specific keys named above (issue, what, cmd, control, exit,
# stdout, ...) — an unrecognized key in claim.txt is silently invisible to it. That is
# why the optional `superseded-by:` field (#1653 — "closed as a duplicate of #N, pin
# deliberately retained", read by test/must_fail_census.sh's HALF 1) needs NO change
# here: this gate's uniqueness check (keyed on `issue:`) and its directory-prefix check
# both keep working unchanged with `superseded-by:` present in a claim.txt.
claim_get() { sed -n "s/^$2:[[:space:]]*//p" "$1"; }
claim_has() { grep -q "^$2:" "$1"; }

# run_verb <verb> <fixture-dir> <file> <outfile>  -> exit code
# fmt-write mutates its input, so it runs against a COPY: a gate must never edit the
# corpus it is grading.
#
# THE VERBS, and WHAT EACH GRADES (its exit code + what lands in <outfile>):
#   check / check-json / check-types  — `medaka check [flag]`: the diagnostics path. Grades
#                                       medaka's exit + stdout.
#   run                               — `medaka run`: the tree-walking interpreter. Grades
#                                       its exit + stdout.
#   test                               — `medaka test`: the doctest/property-test runner.
#                                       Grades its exit + stdout.
#   fmt-write                         — `medaka fmt --write` on a COPY; grades exit + the
#                                       rewritten bytes (file-after).
#   build                             — `medaka build` ITSELF: grades the EMITTER's exit +
#                                       its combined stdout+stderr. For bugs where a valid
#                                       program REFUSES to build (exit 1, no binary) — e.g.
#                                       #666, #671. This is the ONLY verb that grades a
#                                       build FAILURE as the pinned observation.
#   build-run                         — builds the program to a per-process temp binary,
#                                       then EXECUTES it and grades the BINARY's exit +
#                                       stdout. For bugs where build SUCCEEDS but the binary
#                                       crashes or prints the wrong thing (the run≠build
#                                       class — #670, #672). The graded exit is the
#                                       BINARY's, never `medaka build`'s. If `medaka build`
#                                       itself fails here the fixture is MALFORMED for this
#                                       verb (you cannot run a binary that did not build) —
#                                       run_verb returns 126 with an explanation, a HARD
#                                       error, NEVER silently gradeable as a wrong-binary
#                                       observation.
#   mcp-call                          — (#1042) feeds a newline-delimited JSON-RPC request
#                                       stream (the fixture's `<file>`, e.g. a
#                                       `request.jsonl`) to `medaka mcp` on stdin and grades
#                                       its stdout (one response line per request) — the
#                                       ONLY verb that reaches the cross-file REFERENCE
#                                       INDEX (`medaka_references`/`medaka_definition` via
#                                       `refindex.mdk`), for defects that are invisible to
#                                       every other verb because the program itself checks
#                                       and runs perfectly clean and only the INDEX is wrong.
#                                       Spawned with cwd = $ROOT (a subshell `cd`, not a
#                                       persistent chdir) so a request's `file` argument can
#                                       be a REPO-RELATIVE path — same path-stability idiom
#                                       as test/diff_compiler_mcp.sh's own goldens — and a
#                                       fixture's `.jsonl` must therefore reference itself as
#                                       `test/must_fail_fixtures/<name>/<file>.mdk`, never an
#                                       absolute path (that would bake this worktree's
#                                       location into the pin). No `--project` mode is
#                                       reachable this way; single-file `medaka_references`/
#                                       `medaka_definition` calls only.
#   check-policy                      — (#2047) `medaka check-policy`: the capability-policy
#                                       gate of docs/design/CAPABILITY-PLATFORM.md §3. The
#                                       ONLY parameterised verb — its verdict depends on the
#                                       `--allow` policy and the `--fn` entry point, so the
#                                       `cmd:` line carries those flags after the filename.
#                                       Grades check-policy's exit (0 accept / 1 reject) and
#                                       its stdout verdict line. ⚠️ A control here must be an
#                                       ACCEPT case unless the claim sets `control-exit: 1`: the
#                                       suite requires every control to exit 0 by default, and a
#                                       rejection exits 1.
#
# build / build-run need clang; the guard above fails loudly (exit 2) if it is absent.
# The binary goes to "$_out.bin" — "$_out" is "$TMP/<name>.out" (main) or "$TMP/<name>.ctl"
# (control), both inside the per-run mktemp -d, so no two fixtures ever share an -o basename.
# ⚠️ Keying the -o path on anything but a per-process dir is a documented trap that produced
# a stable-looking WRONG binary 19/20 times — do NOT.
run_verb() {
  _verb="$1"; _dir="$2"; _file="$3"; _out="$4"
  case "$_verb" in
    check)       bound "$MEDAKA" check         "$_dir/$_file" >"$_out" 2>"$_out.err"; return $? ;;
    check-json)  bound "$MEDAKA" check --json  "$_dir/$_file" >"$_out" 2>"$_out.err"; return $? ;;
    check-types) bound "$MEDAKA" check --types "$_dir/$_file" >"$_out" 2>"$_out.err"; return $? ;;
    run)        bound "$MEDAKA" run        "$_dir/$_file" >"$_out" 2>"$_out.err"; return $? ;;
    test)       bound "$MEDAKA" test        "$_dir/$_file" >"$_out" 2>"$_out.err"; return $? ;;
    build)
      # Grade `medaka build` itself: its exit code AND its combined stdout+stderr (the
      # emitter's own failure output IS the pinned observation).
      bound "$MEDAKA" build "$_dir/$_file" -o "$_out.bin" >"$_out" 2>&1; return $? ;;
    build-run)
      # Two-phase: build, then run the produced binary and grade THAT.
      bound "$MEDAKA" build "$_dir/$_file" -o "$_out.bin" >"$_out.buildlog" 2>&1; _brc=$?
      if [ "$_brc" -ne 0 ]; then
        # A build failure under build-run is NOT the pinned observation — it is a malformed
        # fixture (a wrong-binary claim on a program that produced no binary). Surface it as
        # a hard error with a distinctive exit (126, "command cannot execute"), so it can
        # never masquerade as the binary's own exit code.
        { echo "build-run MALFORMED: 'medaka build' itself failed (exit $_brc) — cannot run a"
          echo "binary that did not build. This verb grades the EXECUTED binary; if build"
          echo "fails, use the 'build' verb to pin the build failure instead."
          cat "$_out.buildlog"
        } >"$_out"
        return 126
      fi
      bound "$_out.bin" >"$_out" 2>"$_out.err"; return $? ;;
    fmt-write)
      _work="$TMP/fmtwork"; rm -rf "$_work"; mkdir -p "$_work"
      cp "$_dir/$_file" "$_work/$_file"
      bound "$MEDAKA" fmt --write "$_work/$_file" >"$_out" 2>"$_out.err"; _rc=$?
      cp "$_work/$_file" "$_out.after"
      return $_rc ;;
    mcp-call)
      ( cd "$ROOT" && bound "$MEDAKA" mcp <"$_dir/$_file" >"$_out" 2>"$_out.err" ); return $? ;;
    check-policy)
      # (#2047) `medaka check-policy` — the capability-policy gate. Unlike every verb
      # above, this one is PARAMETERISED: the verdict depends on `--allow` and `--fn`,
      # not on the file alone, so <file> here carries the plugin filename FOLLOWED BY
      # the policy flags:
      #   cmd: check-policy main.mdk --allow Cache,Log --fn transform
      # Word-splitting $_pargs is deliberate and safe: every token is a fixture-authored
      # literal (a label list, a function name), never data from outside this corpus.
      _pf="${_file%% *}"; _pargs="${_file#* }"
      [ "$_pargs" = "$_file" ] && _pargs=""
      # shellcheck disable=SC2086
      bound "$MEDAKA" check-policy "$_dir/$_pf" $_pargs >"$_out" 2>"$_out.err"; return $? ;;
    *) echo "unknown verb: $_verb" >"$_out"; return 127 ;;
  esac
}

printf '%s\n' "MUST-FAIL suite — every row asserts an OPEN issue's bug STILL reproduces."
printf '%s\n' "A RED run here usually means someone FIXED something. That is a good failure."
echo

# ── ONE FIXTURE PER ISSUE. ─────────────────────────────────────────────────────
#
# ⚠️ THIS IS NOT HYPOTHETICAL, AND IT HAPPENED WITHIN A DAY. Two sessions independently
# pinned #532 twenty-one minutes apart (`532-test-is-reserved-but-unsaid` and
# `532-test-keyword-no-reserved-diagnostic`, 0a76f3e6 + 9337e0d3) and NOTHING NOTICED.
# Deriving the member set from `ls` is right, but it means nothing enforces uniqueness.
#
# Why a duplicate is a real defect and not untidiness:
#   * when the bug is fixed, BOTH rows drain. The fixer deletes the one the message named,
#     and the second reads as a fresh unexplained failure — "didn't I just delete that?";
#   * two claims about one bug CAN SILENTLY DISAGREE about what it does. That is exactly
#     the reasoning that kept #142 out of this suite (it is already covered by the
#     self-draining test/fmt_roundtrip_known_divergence.txt ledger — duplicate machinery
#     in two places that can disagree). The same argument applies inside the corpus.
#
# DERIVED, NOT REGISTERED. The check reads the corpus itself — each claim's own `issue:`
# key — so there is no list of issue numbers to maintain and nothing to forget. A registry
# here would be the encoded-fact disease this whole suite exists to cure.
#
# It keys on the `issue:` FIELD, not the directory prefix: the field is the authoritative
# claim (it is what the drain message tells you to close), and two directories could
# collide on it while their names differ. The prefix is checked separately, below, because
# a directory whose name disagrees with its own claim sends the reader to the wrong issue.
dup_fail=0
for d in "$FIXDIR"/*/; do
  [ -d "$d" ] || continue
  [ -f "$d/claim.txt" ] || continue
  printf '%s\t%s\n' "$(sed -n 's/^issue:[[:space:]]*//p' "$d/claim.txt" | head -1)" "$(basename "$d")"
done | sort > "$TMP/issues"

for n in $(cut -f1 "$TMP/issues" | uniq -d); do
  dup_fail=1
  echo "MALFORMED: issue #$n is pinned by MORE THAN ONE fixture:"
  awk -F'\t' -v n="$n" '$1==n{print "       test/must_fail_fixtures/" $2 "/"}' "$TMP/issues"
  echo "  One fixture per issue. Both will drain when #$n is fixed, and the second will read"
  echo "  as an unexplained failure after the first is deleted. Merge them: keep the claim"
  echo '  with the sharper repro and the better "what:", port anything the other says, and'
  echo "  delete the loser. Decide on the PINS, not on which landed first."
  echo
done

# ── The NOT-PINNABLE ledger's TREE-SIDE drain (#569). ──────────────────────────
#
# test/MUST-FAIL-NOT-PINNABLE.txt lists issues a human judged out of shape for THIS
# harness. It is self-draining in BOTH directions, and each half is checked where it CAN
# be — half a ratchet is a skip-list, and a skip-list cannot notice when it stops earning
# its place:
#
#   * HERE (tree-only, no network): an entry that HAS A FIXTURE after all. The corpus
#     contradicts the exemption — someone found a way to pin it, and the line is now a lie.
#   * test/must_fail_census.sh (nightly, has the API): an entry whose issue is CLOSED —
#     the exemption has no subject left.
#
# This half lives in the gate because it needs nothing but the tree, so it catches the
# contradiction on the very PR that creates it.
_ledger="$ROOT/test/MUST-FAIL-NOT-PINNABLE.txt"
if [ -f "$_ledger" ]; then
  while IFS= read -r _line; do
    case "$_line" in ''|\#*) continue ;; esac
    # ANY whitespace separates the number from the reason, not a space specifically.
    # This was `${_line%% *}` and a TAB-separated entry produced a diagnostic that
    # flatly contradicted the line in front of it — "does not start with an issue
    # number" about `1017<TAB>PERF: …`, which plainly does. Worse, the census
    # (test/must_fail_census.sh) splits the same way but `continue`s SILENTLY on a
    # non-numeric prefix, so a tab entry dropped out of the stale-exemption half
    # altogether: half a ratchet, which is the one thing that ledger's header says
    # it must never become. Keep the two parsers' split rule identical.
    _n="${_line%%[[:space:]]*}"
    case "$_n" in ''|*[!0-9]*)
      dup_fail=1
      echo "MALFORMED: MUST-FAIL-NOT-PINNABLE.txt line does not start with an issue number:"
      echo "       $_line"
      echo "  Expected '<issue-number><whitespace><reason>'. The number must be the first"
      echo "  token and bare digits — no '#', no 'issue', no leading whitespace."
      echo
      continue ;;
    esac
    _reason="$(printf '%s' "${_line#"$_n"}" | tr -d '[:space:]')"
    if [ -z "$_reason" ]; then
      dup_fail=1
      echo "MALFORMED: MUST-FAIL-NOT-PINNABLE.txt entry #$_n has NO REASON."
      echo "  A reason is mandatory — name the SHAPE the harness cannot express. An entry"
      echo "  without one is a skip-list line, which is exactly what that ledger exists"
      echo "  not to be."
      echo
    fi
    if awk -F'\t' -v n="$_n" '$1==n{f=1} END{exit !f}' "$TMP/issues" 2>/dev/null; then
      dup_fail=1
      echo "MALFORMED: #$_n is listed in MUST-FAIL-NOT-PINNABLE.txt but IT HAS A FIXTURE:"
      awk -F'\t' -v n="$_n" '$1==n{print "       test/must_fail_fixtures/" $2 "/"}' "$TMP/issues"
      echo "  The exemption is contradicted by the corpus — somebody pinned it after all."
      echo "  DELETE the line. An exemption that outlives its reason silently swallows a"
      echo "  real future finding."
      echo
    fi
  done < "$_ledger"
fi

# A directory whose name disagrees with its own claim's `issue:` points the reader at the
# wrong issue — the drain message says "close #A" while the path says #B.
for d in "$FIXDIR"/*/; do
  [ -d "$d" ] || continue
  [ -f "$d/claim.txt" ] || continue
  _b="$(basename "$d")"
  _claimed="$(sed -n 's/^issue:[[:space:]]*//p' "$d/claim.txt" | head -1)"
  _prefix="${_b%%-*}"
  case "$_prefix" in
    ''|*[!0-9]*)
      dup_fail=1
      echo "MALFORMED: $_b/ does not start with its issue number — name it '<N>-<slug>'."
      echo ;;
    *)
      if [ "$_prefix" != "$_claimed" ]; then
        dup_fail=1
        echo "MALFORMED: $_b/ is named for issue #$_prefix but its claim.txt says 'issue: $_claimed'."
        echo "  The drain message would tell the reader to close #$_claimed while the path says #$_prefix."
        echo
      fi ;;
  esac
done

checked=0; repro=0; drained=0; broke=0; malformed=0; suspect=0

# The fixture files this branch adds or edits, committed or not. A pin that does
# not hold on the branch that wrote it is more likely wrong than fixed. PIN_BASE
# is empty when there is no origin/main to compare with (a shallow clone).
PIN_BASE=$(git -C "$ROOT" merge-base origin/main HEAD 2>/dev/null) || PIN_BASE=
{
  [ -z "$PIN_BASE" ] || git -C "$ROOT" diff --name-only "$PIN_BASE" -- test/must_fail_fixtures
  git -C "$ROOT" ls-files --others --exclude-standard -- test/must_fail_fixtures
} > "$TMP/changed-pins" 2>/dev/null

for dir in "$FIXDIR"/*/; do
  [ -d "$dir" ] || continue
  name="$(basename "$dir")"
  claim="$dir/claim.txt"
  checked=$((checked+1))

  if [ ! -f "$claim" ]; then
    printf 'MALFORMED  %-46s no claim.txt\n' "$name"
    malformed=$((malformed+1)); continue
  fi

  issue="$(claim_get "$claim" issue)"
  what="$(claim_get "$claim" what)"
  cmd="$(claim_get "$claim" cmd)"
  ctl="$(claim_get "$claim" control)"
  exp_exit="$(claim_get "$claim" exit)"
  ctl_exp="$(claim_get "$claim" control-exit)"
  [ -n "$ctl_exp" ] || ctl_exp=0

  if [ -z "$issue" ] || [ -z "$cmd" ] || [ -z "$exp_exit" ] || [ -z "$ctl" ]; then
    printf 'MALFORMED  %-46s claim.txt needs issue:, cmd:, exit: and control:\n' "$name"
    printf '           (control: none <reason> is allowed, but must be EXPLICIT)\n'
    malformed=$((malformed+1)); continue
  fi

  verb="${cmd%% *}"; file="${cmd#* }"
  # `build` merges stderr into stdout (run_verb, 2>&1), so there is no separate stderr to grade.
  if [ "$verb" = "build" ] && claim_has "$claim" stderr-line; then
    printf 'MALFORMED  %-46s stderr-line: on cmd: build (issue #%s)\n' "$name" "$issue"
    printf '           `build` merges stderr into stdout, so no separate stderr exists to grade.\n'
    printf '           Pin the build output with stdout-line:, or use build-run to grade the binary.\n'
    malformed=$((malformed+1)); continue
  fi
  out="$TMP/$name.out"
  run_verb "$verb" "$dir" "$file" "$out"
  got_exit=$?

  # ── build-run's build-failed sentinel (126): this is a MALFORMED fixture, never a
  #    DRAIN — the binary that would carry the pinned observation never came into being,
  #    so there is nothing meaningful left to compare (stdout/diag/control all skipped).
  #    Distinct from the "no claim.txt" MALFORMED case above: this one names the issue and
  #    the reason, and is counted here rather than falling through to the DRAINED branch
  #    below (which would misreport "ISSUE #N APPEARS FIXED" for a broken pin, not a fix).
  # ── the RUNAWAY FUSE fired (142 = 128+SIGALRM): INDETERMINATE, never a DRAIN (#2149).
  #    The run was killed mid-flight, so nothing was observed — not the exit code, not
  #    the stdout, not the diagnostics. Falling through would compare a pinned 134
  #    against 142 and print "✅ ISSUE #N APPEARS FIXED", telling the reader to close a
  #    live bug and delete its pin. Counted as MALFORMED so the gate exits NONZERO: an
  #    undecidable run must be loud, because the alternative is a verdict nobody earned.
  #    Suppressed only if a fixture ever legitimately PINS 142 (none does today).
  #
  # ── OBSERVED RED, 2026-08-28, BOTH ARMS. #2160 phase 1 rule 1: a branch nobody has
  #    watched fail is not a branch. Recipe, reproducible in ~2 minutes:
  #      git show HEAD:test/diff_compiler_must_fail.sh > test/_prefix_mf.sh
  #      sed -i 's/alarm 60;/alarm 5;/' test/_prefix_mf.sh   # forces the fuse on #1575
  #      sh test/_prefix_mf.sh                               # ARM A: pre-fix
  #      MUST_FAIL_ALARM=5 sh test/diff_compiler_must_fail.sh   # ARM B: this file
  #    (The 5 s fuse hits ONLY #1575 — ~42 s here — every other fixture finishes in well
  #    under a second, so exactly one row changes verdict. It must live under test/ or
  #    the gate's own ROOT walk-up lands outside the tree and exits 2. Leave it UNTRACKED
  #    and delete it after: diff_compiler_ci_shard_coverage enumerates via `git ls-files`,
  #    so an untracked scratch file is invisible to it but a `git add -A` would redden it.)
  #
  #    ARM A — pre-fix, exit 1, VERBATIM:
  #      DRAINED    1575-self-naming-requires-aborts-compiler      (issue #1575)
  #        ✅ ISSUE #1575 APPEARS FIXED — this is a GOOD failure, probably not your bug.
  #           1. gh issue close 1575 --comment "fixed by <sha>; must-fail fixture drained"
  #           2. git rm -r test/must_fail_fixtures/1575-self-naming-requires-aborts-compiler
  #      checked 50 fixtures: 49 still reproduce, 1 DRAINED, 0 control-broke, 0 malformed
  #      ⭐ The tracker just drained itself.
  #    ⇒ The gate instructed its reader to close a LIVE S0 and delete its pin, on a run
  #      where the bug reproduced perfectly and was merely interrupted. #2149, exactly.
  #
  #    ARM B — this file, exit 1, VERBATIM:
  #      TIMED-OUT  1575-self-naming-requires-aborts-compiler      (issue #1575)
  #           Do NOT close #1575 and do NOT delete this fixture on the strength of this run.
  #      checked 50 fixtures: 49 still reproduce, 0 DRAINED, 0 control-broke, 1 malformed
  #    ⇒ Still nonzero — an undecidable run stays loud — but DRAINED is 0 and the
  #      close-the-issue instruction is gone.
  if [ "$got_exit" = "$MUST_FAIL_TIMEOUT_RC" ] && [ "$exp_exit" != "$MUST_FAIL_TIMEOUT_RC" ]; then
    printf 'TIMED-OUT  %-46s (issue #%s)\n' "$name" "$issue"
    printf '  ⏱  The %s s runaway fuse fired — this is NOT a drain and NOT a repro.\n' "$MUST_FAIL_ALARM"
    printf '     Do NOT close #%s and do NOT delete this fixture on the strength of this run.\n' "$issue"
    printf '     The verdict is INDETERMINATE: the run was killed before it could be graded.\n'
    printf '     Re-run on a quieter box, or raise the fuse: MUST_FAIL_ALARM=<seconds>\n'
    printf '     If it fires reliably, the fixture became slow or genuinely hangs — fix the\n'
    printf '     FIXTURE, never the pin ([G-MUST-FAIL]: RED is the healthy state here).\n'
    echo
    malformed=$((malformed+1)); continue
  fi

  if [ "$verb" = "build-run" ] && [ "$got_exit" = "126" ]; then
    printf 'MALFORMED  %-46s build-run: '\''medaka build'\'' itself failed (issue #%s)\n' "$name" "$issue"
    printf '           cannot grade an executed binary that never built — see %s\n' "$out"
    malformed=$((malformed+1)); continue
  fi

  fail=""

  # ── exit code: EXACT. Never "nonzero". ──
  [ "$got_exit" = "$exp_exit" ] || \
    fail="$fail\n     exit: expected $exp_exit, got $got_exit"

  # ── stdout: exact, WITH trailing newline ──
  if claim_has "$claim" stdout; then
    claim_get "$claim" stdout | while IFS= read -r l; do printf '%b\n' "$l"; done > "$TMP/$name.want"
    cmp -s "$out" "$TMP/$name.want" || \
      fail="$fail\n     stdout: expected [$(tr '\n' '|' < "$TMP/$name.want")] got [$(tr '\n' '|' < "$out")]"
  fi

  # ── stdout-bytes: exact, NO trailing newline appended (that IS the bug, for #68) ──
  if claim_has "$claim" stdout-bytes; then
    printf '%b' "$(claim_get "$claim" stdout-bytes)" > "$TMP/$name.wantb"
    if ! cmp -s "$out" "$TMP/$name.wantb"; then
      fail="$fail\n     stdout-bytes: expected [$(xxd -p < "$TMP/$name.wantb" | tr -d '\n')]"
      fail="$fail\n                   got      [$(xxd -p < "$out" | tr -d '\n')]"
    fi
  fi

  # ── diag: the FULL ordered diagnostic list must match, exactly. No count field: the
  #    list IS the assertion, so it cannot drift out of sync with a number. ──
  if claim_has "$claim" diag; then
    render_diags "$out" > "$TMP/$name.diags"
    claim_get "$claim" diag > "$TMP/$name.wantdiags"
    if ! cmp -s "$TMP/$name.diags" "$TMP/$name.wantdiags"; then
      fail="$fail\n     diagnostics: expected:"
      while IFS= read -r l; do fail="$fail\n       - $l"; done < "$TMP/$name.wantdiags"
      fail="$fail\n                  actual:"
      if [ -s "$TMP/$name.diags" ]; then
        while IFS= read -r l; do fail="$fail\n       - $l"; done < "$TMP/$name.diags"
      else
        fail="$fail\n       - (none)"
      fi
    fi
  fi

  # ── diag-code: CODE + RANGE only, message NOT asserted. ────────────────────────
  #
  # ⚠️ USE THIS WHEN THE MESSAGE LEGITIMATELY VARIES — and use `diag:` when the MESSAGE
  # IS THE DEFECT. Getting this backwards manufactures a FALSE DRAIN, which is worse
  # than no fixture: the row goes RED, someone reads "issue fixed", and closes a live bug.
  #
  # This verb exists because #333's real message embeds the ENTIRE stdlib module list
  # ("unknown module: X — available modules: array, async, base64, …"). Pinning that with
  # `diag:` would drain the row the day ANYONE ADDS A STDLIB MODULE — an event with no
  # connection whatsoever to #333. The pin would have been an encoded fact about a set
  # that moves for unrelated reasons.
  #
  # It is also what docs/ops/TESTING-DESIGN.md §4.5 prescribes as the DEFAULT: "The
  # assertion is on `code` + `range` (stable); the prose can change freely." `diag:` is
  # the stricter, deliberate exception, for rows where the wording is the bug being
  # pinned (#532: the message never says `test` is reserved; #66: it blames indentation).
  if claim_has "$claim" diag-code; then
    render_diags "$out" | awk '{print $1, $2}' > "$TMP/$name.dcodes"
    claim_get "$claim" diag-code > "$TMP/$name.wantdcodes"
    if ! cmp -s "$TMP/$name.dcodes" "$TMP/$name.wantdcodes"; then
      fail="$fail\n     diagnostic code+range: expected:"
      while IFS= read -r l; do fail="$fail\n       - $l"; done < "$TMP/$name.wantdcodes"
      fail="$fail\n                            actual:"
      if [ -s "$TMP/$name.dcodes" ]; then
        while IFS= read -r l; do fail="$fail\n       - $l"; done < "$TMP/$name.dcodes"
      else
        fail="$fail\n       - (none)"
      fi
    fi
  fi

  # ── stdout-line: each named EXACT LINE must be present in stdout. ──────────────
  #
  # For a command whose output is a large DUMP that no fixture can pin whole — #93's
  # `check --types` prints every scheme in the prelude, ~130 lines that move whenever
  # the prelude does. Pinning all of it with `stdout:` would drain on any prelude edit.
  #
  # This is a LITERAL WHOLE-LINE match, not a substring and not a regex ("normalize the
  # ACTUAL, never the expected" — ppx_expect and Dune both shipped regex matchers and
  # then DELIBERATELY REMOVED them). Discrimination comes from pinning BOTH the bug's
  # line AND a line that proves the command still worked: #93 pins the fabricated
  # `eq : Num b => a -> a -> Bool` AND the real `eq : Num a => a -> a`, so a dump that
  # broke entirely fails as "expected line missing" on BOTH, and its control catches it.
  if claim_has "$claim" stdout-line; then
    claim_get "$claim" stdout-line > "$TMP/$name.wantlines"
    while IFS= read -r want; do
      [ -z "$want" ] && continue
      if ! grep -qxF -- "$want" "$out"; then
        fail="$fail\n     stdout-line: expected this EXACT line in stdout, and it is absent:"
        fail="$fail\n       - $want"
      fi
    done < "$TMP/$name.wantlines"
  fi

  # ── stderr-line: each named EXACT LINE must be present in the verb's stderr (#1130). ──
  #
  # Same literal whole-line rule as stdout-line:, graded against the side file every verb
  # but `build` writes.
  if claim_has "$claim" stderr-line; then
    claim_get "$claim" stderr-line > "$TMP/$name.wanterrlines"
    while IFS= read -r want; do
      [ -z "$want" ] && continue
      if ! grep -qxF -- "$want" "$out.err"; then
        fail="$fail\n     stderr-line: expected this EXACT line in stderr, and it is absent:"
        fail="$fail\n       - $want"
      fi
    done < "$TMP/$name.wanterrlines"
  fi

  # ── file-after: the fixture's bytes after an in-place rewrite (fmt --write) ──
  if claim_has "$claim" file-after; then
    claim_get "$claim" file-after | while IFS= read -r l; do printf '%b\n' "$l"; done > "$TMP/$name.wantf"
    if [ -f "$out.after" ]; then
      cmp -s "$out.after" "$TMP/$name.wantf" || \
        fail="$fail\n     file-after: expected [$(tr '\n' '|' < "$TMP/$name.wantf")] got [$(tr '\n' '|' < "$out.after")]"
    else
      fail="$fail\n     file-after: claimed, but verb '$verb' rewrites no file"
    fi
  fi

  # ── THE CONTROL. Must be green, or this is not a drain. ──
  ctl_broke=""
  case "$ctl" in
    none*) ;;
    *)
      cverb="${ctl%% *}"; cfile="${ctl#* }"
      cout="$TMP/$name.ctl"
      run_verb "$cverb" "$dir" "$cfile" "$cout"
      crc=$?
      # The control runs under the SAME fuse as the pin, so it can time out too.
      # Naming that case is not cosmetic: "exited 142, expected 0" reads like the
      # control program is broken, when in fact nothing was measured at all and
      # the honest verdict is INDETERMINATE. Same rc, same constant, as the pin
      # arm at :552 — one definition, so raising MUST_FAIL_ALARM moves both.
      if [ "$crc" = "$MUST_FAIL_TIMEOUT_RC" ]; then
        ctl_broke="control '$ctl' TIMED OUT (rc $MUST_FAIL_TIMEOUT_RC = fuse at ${MUST_FAIL_ALARM}s) — nothing was measured; raise MUST_FAIL_ALARM"
      else
        [ "$crc" = "$ctl_exp" ] || ctl_broke="control '$ctl' exited $crc, expected $ctl_exp"
      fi
      # A non-zero control-exit is a deliberate rejected control, so it may emit diagnostics.
      if [ -z "$ctl_broke" ] && [ "$cverb" = "check-json" ] && [ "$ctl_exp" = 0 ]; then
        render_diags "$cout" > "$TMP/$name.ctldiags"
        [ -s "$TMP/$name.ctldiags" ] && \
          ctl_broke="control '$ctl' must be diagnostic-free, but emitted: $(head -1 "$TMP/$name.ctldiags")"
      fi ;;
  esac

  if [ -n "$ctl_broke" ]; then
    broke=$((broke+1))
    printf 'CONTROL-BROKE  %-42s (issue #%s)\n' "$name" "$issue"
    printf '  ⚠️  This is NOT a drain — do not close #%s on this signal alone.\n' "$issue"
    printf '      The CONTROL now fails: either the environment moved, or the control\n'
    printf '      encoded behaviour your change intentionally altered. Verify which before draining or reverting.\n'
    printf '      %s\n' "$ctl_broke"
    echo
    continue
  fi

  if [ -z "$fail" ]; then
    repro=$((repro+1))
    # ── REPRO asserts ONLY WHAT IT CHECKED: the pin still reproduces (STILL BROKEN). ──
    #
    # It does NOT — and CANNOT — assert the issue is "still open". This gate is OFFLINE by
    # design: it runs on every dev box via `make gates`/preflight (no `gh` auth) and on fork
    # PRs (restricted token), so it has no GitHub API and no way to know the tracker's state.
    # This line USED to print "(issue #N still open, still broken)" — and "still open" was
    # PROSE IT NEVER CHECKED (#581). A live S0 (#567) was closed 2s after its pin merged, and
    # the gate kept asserting "still open" for a bug the tracker said did not exist. A pinned
    # fixture whose issue has been CLOSED is the PINNED-BUT-CLOSED contradiction; reconciling
    # it needs issue state, so it lives in test/must_fail_census.sh (nightly, has the API,
    # fails LOUD on an API blip and never silently). Putting a network read in THIS required
    # merge gate would make it fail OPEN on an api.github.com outage and block every merge —
    # worse than no check, and the exact failure mode the rest of this suite refuses to have.
    printf 'REPRO      %-46s (#%s: pin still reproduces — issue OPEN/CLOSED not checked here; see must_fail_census.sh)\n' "$name" "$issue"
  elif grep -q "^test/must_fail_fixtures/$name/" "$TMP/changed-pins"; then
    suspect=$((suspect+1))
    printf 'SUSPECT    %-46s (issue #%s)\n' "$name" "$issue"
    printf '  This branch adds or edits the pin, and the pin does not hold:%b\n' "$fail"
    printf '  Do NOT close #%s on this row. Run the program by hand: a wrong claim.txt (a\n' "$issue"
    printf '  missing newline, a wrong exit code) fails exactly like a fix does.\n'
    echo
  else
    drained=$((drained+1))
    printf 'DRAINED    %-46s (issue #%s)\n' "$name" "$issue"
    echo
    printf '  ✅ ISSUE #%s APPEARS FIXED — this is a GOOD failure, probably not your bug.\n' "$issue"
    printf '%s\n' "$what" | sed 's/^/     /'
    printf '     test/must_fail_fixtures/%s pinned the BROKEN behavior of:\n' "$name"
    printf '       medaka %s %s\n' "$verb" "$file"
    printf '     ...and that behavior no longer holds:%b\n' "$fail"
    echo
    printf '     Its CONTROL still passes, so this is a real fix, not a broken environment.\n'
    [ -n "$PIN_BASE" ] ||
      printf '     (No origin/main here to compare with: check that your branch did not edit this pin.)\n'
    printf '     DO THIS, IN THIS PR:\n'
    printf '       1. gh issue close %s --comment "fixed by <sha>; must-fail fixture drained"\n' "$issue"
    printf '       2. git rm -r test/must_fail_fixtures/%s\n' "$name"
    printf '          (or re-point it at a regression gate asserting the FIXED behavior)\n'
    echo
  fi
done

echo
printf 'checked %d fixtures: %d still reproduce, %d DRAINED, %d SUSPECT, %d control-broke, %d malformed\n' \
  "$checked" "$repro" "$drained" "$suspect" "$broke" "$malformed"
[ "$dup_fail" -eq 0 ] || echo "corpus is MALFORMED: see the one-fixture-per-issue findings above"

# A must-fail suite that graded nothing and printed green would be the exact bug this
# whole suite exists to prevent, so N == 0 passes only when the corpus is proven empty.
if [ "$checked" -eq 0 ]; then
  echo
  must_fail_corpus_is_empty "$FIXDIR" || exit 1
fi

if [ "$drained" -gt 0 ]; then
  echo
  echo "⭐ The tracker just drained itself. That is this gate's entire purpose — see the"
  echo "   per-fixture instructions above, close the issue(s), and delete the fixture(s)."
fi

[ $((drained + suspect + broke + malformed + dup_fail)) -eq 0 ]
