#!/bin/sh
# shell-because: external-harness — subject is a shell/python/browser harness or live gh state; wrap gains nothing
# pr_helper_test.sh — exercises scripts/pr.sh by mocking `gh` (never touches a
# real repository) plus one local throwaway git repo for the `complete` command.
# POSIX sh, runs on Linux and macOS.
#
# Run:  sh test/pr_helper_test.sh

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PR="$ROOT/scripts/pr.sh"
MOCK="$ROOT/test/fixtures/pr_mock_gh.sh"

[ -f "$PR" ] || { echo "FAIL: $PR missing" >&2; exit 1; }
[ -f "$MOCK" ] || { echo "FAIL: $MOCK missing" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/pr-helper-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Fixture events and the helper's attempt timestamp share a clock. A fixture
# written before a wall-clock second boundary must not become a stale event.
PR_TEST_REAL_DATE="$(command -v date)"
export PR_TEST_REAL_DATE
mkdir "$WORK/clock"
cat >"$WORK/clock/date" <<'EOF'
#!/bin/sh
if [ "$*" = '-u +%Y-%m-%dT%H:%M:%SZ' ]; then
  printf '%s\n' '2026-11-10T00:00:00Z'
else
  exec "$PR_TEST_REAL_DATE" "$@"
fi
EOF
chmod +x "$WORK/clock/date"
PATH="$WORK/clock:$PATH"
export PATH

pass=0
fail=0

# run <name> <expect_exit> <args...>
run_expect() {
  name="$1"; expect="$2"; shift 2
  set +e
  out="$("$PR" "$@" 2>"$WORK/err")"
  rc=$?
  set -e
  if [ "$rc" -eq "$expect" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $name — expected exit $expect, got $rc" >&2
    echo "  stdout: $out" >&2
    echo "  stderr: $(cat "$WORK/err")" >&2
  fi
}

# run_contains <name> <expect_exit> <needle> <args...>
run_contains() {
  name="$1"; expect="$2"; needle="$3"; shift 3
  set +e
  out="$("$PR" "$@" 2>"$WORK/err")"
  rc=$?
  err="$(cat "$WORK/err")"
  both="$out
$err"
  set -e
  if [ "$rc" -eq "$expect" ] && printf '%s' "$both" | grep -qF "$needle"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $name — rc=$rc (want $expect); missing needle '$needle'" >&2
    echo "  stdout: $out" >&2
    echo "  stderr: $err" >&2
  fi
}

export GH="$MOCK"
export GH_REPO="MedakaLang/medaka"
export MOCK_LOG="$WORK/mock.log"
: >"$MOCK_LOG"

# ---------------------------------------------------------------------------
# body
# ---------------------------------------------------------------------------

# Body with backticks, $(), quotes, leading @, blank lines, non-ASCII: must
# round-trip byte-identical.
cat >"$WORK/body.md" <<'EOF'
# Title

A `tick` and a $(sub) and "quotes" and 'single' and a trailing @.

non-ASCII: café — 日本語 — 🐟

@leading-at

last line
EOF

MOCK_READBACK_FILE="$WORK/body.md" run_expect "body round-trip ok" 0 \
  body --number 7 --file "$WORK/body.md" --repo MedakaLang/medaka

# The write must have used -F ... body=@file (file expansion), never -f.
if grep -q ' -F body=@' "$MOCK_LOG"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: body did not use -F body=@file (file expansion)" >&2
fi
if grep -q ' -f body=@' "$MOCK_LOG"; then
  fail=$((fail + 1)); echo "FAIL: body used -f (would write literal @file)" >&2
else
  pass=$((pass + 1))
fi

# Mismatched readback -> nonzero, names the operation.
MOCK_READBACK="something else entirely" run_contains \
  "body readback mismatch fails" 1 "does not match" \
  body --number 7 --file "$WORK/body.md" --repo MedakaLang/medaka

# A body WITHOUT a trailing newline must round-trip byte-identical (the
# --template readback must not inject or swallow a final LF).
printf 'no trailing newline' >"$WORK/body-nolf.md"
MOCK_READBACK_FILE="$WORK/body-nolf.md" run_contains \
  "body no-trailing-LF round-trip ok" 0 "updated and verified" \
  body --number 7 --file "$WORK/body-nolf.md" --repo MedakaLang/medaka
# ...and a body with MULTIPLE trailing newlines round-trips too.
printf 'two trailing\n\n\n' >"$WORK/body-multilf.md"
MOCK_READBACK_FILE="$WORK/body-multilf.md" run_contains \
  "body multi-trailing-LF round-trip ok" 0 "updated and verified" \
  body --number 7 --file "$WORK/body-multilf.md" --repo MedakaLang/medaka

# The PATCH exit code is deliberately NOT trusted: a PATCH that exits nonzero
# but whose readback matches must report success (the write did land), and a
# PATCH that exits 0 with a mismatched readback must fail (covered by the
# "readback mismatch" test above). Read the state back, never the return code.
MOCK_PATCH_FAIL=yes MOCK_READBACK_FILE="$WORK/body.md" run_contains \
  "body ignores meaningless PATCH exit code when readback matches" 0 "updated and verified" \
  body --number 7 --file "$WORK/body.md" --repo MedakaLang/medaka

# Issue variant targets the issues/ resource, not pulls/.
: >"$MOCK_LOG"
MOCK_READBACK_FILE="$WORK/body.md" run_expect "body issue ok" 0 \
  body --number 13 --issue --file "$WORK/body.md" --repo MedakaLang/medaka
if grep -q 'issues/13' "$MOCK_LOG"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: body issue did not target issues/13" >&2
fi
if grep -q 'pulls/13' "$MOCK_LOG"; then
  fail=$((fail + 1)); echo "FAIL: body issue wrongly targeted pulls/13" >&2
else
  pass=$((pass + 1))
fi

# A closing keyword in prose warns (#583) but still writes; a dedicated
# closing line, a bulleted one, and an issue body do not warn.
cat >"$WORK/body-kw.md" <<'EOF'
Fixes #12
- Closes: MedakaLang/medaka#13

This does not fix #508 yet; the prefix #9 and suffix #9 are not keywords.
Resolves #4, and also closes #77.
EOF
MOCK_READBACK_FILE="$WORK/body-kw.md" run_contains \
  "body warns on prose closing keyword" 0 "line 4:" \
  body --number 7 --file "$WORK/body-kw.md" --repo MedakaLang/medaka
if grep -qF 'line 5:' "$WORK/err"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: body missed a second keyword on a closing line" >&2
fi
for n in 'line 1:' 'line 2:'; do
  if grep -qF "$n" "$WORK/err"; then
    fail=$((fail + 1)); echo "FAIL: body warned on dedicated closing line ($n)" >&2
  else
    pass=$((pass + 1))
  fi
done
MOCK_READBACK_FILE="$WORK/body-kw.md" run_expect "body issue does not warn" 0 \
  body --number 13 --issue --file "$WORK/body-kw.md" --repo MedakaLang/medaka
if grep -q 'closing keyword' "$WORK/err"; then
  fail=$((fail + 1)); echo "FAIL: body --issue warned about closing keywords" >&2
else
  pass=$((pass + 1))
fi
MOCK_READBACK_FILE="$WORK/body.md" run_expect "body without keywords" 0 \
  body --number 7 --file "$WORK/body.md" --repo MedakaLang/medaka
if grep -q 'closing keyword' "$WORK/err"; then
  fail=$((fail + 1)); echo "FAIL: body warned with no closing keyword present" >&2
else
  pass=$((pass + 1))
fi

# ---------------------------------------------------------------------------
# enqueue
# ---------------------------------------------------------------------------

# Queued -> ok.
MOCK_GRAPHQL='{"isInMergeQueue":true,"state":"OPEN"}' run_contains \
  "enqueue queued ok" 0 "is in the merge queue" \
  enqueue --number 7 --interval 1 --timeout 2 --repo MedakaLang/medaka

# Merged before observable -> ok (race handling).
MOCK_GRAPHQL='{"isInMergeQueue":false,"state":"MERGED"}' run_contains \
  "enqueue already merged ok" 0 "already MERGED" \
  enqueue --number 7 --interval 1 --timeout 2 --repo MedakaLang/medaka

# Never queued nor merged -> nonzero after timeout.
MOCK_GRAPHQL='{"isInMergeQueue":false,"state":"OPEN"}' run_contains \
  "enqueue never queued fails" 1 "did not join the merge queue" \
  enqueue --number 7 --interval 1 --timeout 2 --repo MedakaLang/medaka

# GraphQL query must carry isInMergeQueue and state (command construction).
: >"$MOCK_LOG"
MOCK_GRAPHQL='{"isInMergeQueue":true,"state":"OPEN"}' run_expect \
  "enqueue constructs graphql" 0 \
  enqueue --number 9 --interval 1 --timeout 2 --repo MedakaLang/medaka
if grep -qF 'isInMergeQueue state' "$MOCK_LOG"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: enqueue GraphQL query missing isInMergeQueue/state" >&2
fi
# The auto-merge request itself must have been issued (command construction).
if grep -q 'pr merge 9 --repo MedakaLang/medaka --auto --merge' "$MOCK_LOG"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: enqueue did not issue gh pr merge --auto --merge" >&2
fi

# ---------------------------------------------------------------------------
# watch
# ---------------------------------------------------------------------------

# The waiter's mock serves one post-jq snapshot per poll from $MOCK_SNAPS
# (snapshots separated by `--`). PR_SH_SLEEP=0 makes each poll instant while
# --interval 1 still counts polls toward --timeout and the grace windows.
export PR_SH_SLEEP=0
W="--interval 1 --timeout 30 --repo MedakaLang/medaka"

# prrow STATE MERGEABLE MERGESTATE HEAD INQUEUE QUEUESTATE ARMED [DRAFT] [POSITION]
prrow() {
  printf 'pr\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\ttopic\n' "$1" "${8:-false}" "$2" "$3" "$4" \
    "$5" "$6" "${6:+2026-10-22T00:00:00Z}" "$7" "${9:-}"
}
# ck NAME STATUS CONCLUSION [ISREQUIRED]
ck() { printf 'check\t%s\t%s\t%s\t%s\t555\t77\t2026-10-22T00:01:00Z\n' "$1" "$2" "$3" "${4:-true}"; }
open_row() { prrow OPEN MERGEABLE BLOCKED h1 false '' ''; }

{ open_row; ck a COMPLETED SUCCESS; ck b COMPLETED SUCCESS; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch all required green" 0 "verdict: GREEN" \
  watch --number 7 --required a,b $W

# also <name> <needle>: the last run's output holds the needle too.
also() {
  if printf '%s\n' "$out" | grep -qF -e "$2"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1)); printf 'FAIL: %s — no "%s" in:\n%s\n' "$1" "$2" "$out" >&2
  fi
}
also_not() {
  if printf '%s\n' "$out" | grep -qF -e "$2"; then
    fail=$((fail + 1)); printf 'FAIL: %s — unexpected "%s" in:\n%s\n' "$1" "$2" "$out" >&2
  else
    pass=$((pass + 1))
  fi
}
also_not "a branch with no full run gets no line about one" "full-run:"

# The newest full run of the branch, started by hand, is on this head or it is stale.
MOCK_SNAPS="$WORK/s" MOCK_FULL_RUN="88	0123456789abcdef	completed	success" run_contains \
  "watch names a stale full run" 0 "full-run: STALE (run 88 on 012345678, head h1)" \
  watch --number 7 --required a,b $W
also "a stale full run leaves the verdict alone" "verdict: GREEN"
MOCK_SNAPS="$WORK/s" MOCK_FULL_RUN="88	h1	completed	failure" run_contains \
  "watch says how the full run on this head went" 0 "full-run: run 88 is on this head: completed failure" \
  watch --number 7 --required a,b $W
MOCK_SNAPS="$WORK/s" MOCK_FULL_RUN_FAIL=1 run_contains \
  "watch says when it cannot read the full runs" 0 "full-run: could not read the full CI runs of topic" \
  watch --number 7 --required a,b $W

# First fail wins: a required check that already failed is reported while
# another is still running.
{ open_row; ck a COMPLETED FAILURE; ck b IN_PROGRESS ''; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch reports first required failure" 1 "required check failed: a (failure)" \
  watch --number 7 --required a,b $W

# The same verdict says the run is unfinished and how to re-run it (#5055).
also "RED names the unfinished run" "run 555 is STILL IN PROGRESS (unfinished: b)"
also "RED says when a re-run is possible" \
  "refused until run 555 completes: gh run watch 555 --repo MedakaLang/medaka >/dev/null; gh run rerun 555 --repo MedakaLang/medaka --failed"

# Every check of the snapshot is done, but the run has jobs that are no check yet.
{ open_row; ck a COMPLETED FAILURE; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" MOCK_RUN_STATUS=in_progress run_contains "RED asks the run whether it is done" 1 \
  "run 555 is STILL IN PROGRESS" watch --number 7 --required a $W
# known NUMBER SIGHTINGS TITLE [CELL...]: one row as `gh issue list` gives them.
known() { (IFS="$(printf '\t')"; printf '%s\n' "$*"); }
ESC="$(printf '\033')"
MOCK_SNAPS="$WORK/s" \
  MOCK_JOB_LOG="2026-10-22T00:08:59.1234567Z ${ESC}[36;1mrun${ESC}[0m
2026-10-22T00:09:00.1234567Z FAILED: diff_compiler_perf_scaling check_x a-b_test_c" \
  MOCK_KNOWN_RED="$(known 11 2 'known-red: perf_scaling DEEP'
    known 12 1 'known-red: diff_compiler_perf_scaling_more'
    known 13 1 'known-red: MCP replays'
    known 14 3 'known-red: a_b/test/c flakes')" \
  run_contains "RED names the failed gates of a shard" 1 \
  "check a: failed gates: diff_compiler_perf_scaling check_x a-b_test_c" watch --number 7 --required a $W
also "RED names the known-red issue of a failed gate, with its sightings" \
  "known-red: #11 (known-red: perf_scaling DEEP): 2 sightings"
also "the third sighting is a call to fix it" \
  "known-red: #14 (known-red: a_b/test/c flakes): 3 sightings; flake fix due: cut it now"
also "the RED verdict names the issues" "verdict: RED (known-red #11 #14) — PR 7"
also_not "RED does not name an issue for another gate" "#12"
also_not "RED does not name an unrelated known-red issue" "#13"
also_not "RED of a finished run says nothing about progress" "STILL IN PROGRESS"
# An issue that lists cells is about those failures of its gate, and no others.
MOCK_SNAPS="$WORK/s" \
  MOCK_JOB_LOG='FAILED: process_runtime
fixture alarm(30) fired' \
  MOCK_KNOWN_RED="$(known 21 1 'process_runtime: owner' 'alarm(30) fired' 'other'
    known 22 1 'process_runtime: linkage' 'linkage.py')" \
  run_contains "RED names the issue whose cell the log holds" 1 "verdict: RED (known-red #21) —" \
  watch --number 7 --required a $W
# An in-language shard names test files, not gates.
MOCK_SNAPS="$WORK/s" \
  MOCK_JOB_LOG='2026-10-22T00:09:00.1234567Z   FAIL /home/runner/work/medaka/medaka/x/y_test.mdk:3: one [native]
2026-10-22T00:09:00.1234567Z   FAIL /home/runner/work/medaka/medaka/x/y_test.mdk:9: two [native]' \
  MOCK_KNOWN_RED="$(known 31 1 'x/y_test.mdk:3 fails under load')" \
  run_contains "RED names the failed test file of a shard" 1 "check a: failed gates: x/y_test.mdk" \
  watch --number 7 --required a $W
also "RED names the known-red issue of a test file" "verdict: RED (known-red #31) —"

# A required check with no check-run yet (a `needs:` job) blocks GREEN even
# when everything visible is green; transitions print once each.
{ open_row; ck a COMPLETED SUCCESS; echo --
  open_row; ck a COMPLETED SUCCESS; ck c QUEUED ''; echo --
  open_row; ck a COMPLETED SUCCESS; ck c COMPLETED SUCCESS; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch waits for a not-yet-created required check" 0 "all 2 required checks passed" \
  watch --number 7 --required a,c $W
for needle in "check c: queued" "check c: success"; do
  if printf '%s' "$out" | grep -qF "$needle"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1)); echo "FAIL: watch transitions missing '$needle'" >&2
  fi
done
if [ "$(printf '%s\n' "$out" | grep -c '^check a:')" -eq 1 ]; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: watch reprinted an unchanged check" >&2
fi

# A conflict that appears mid-run ends the wait even though checks still run.
{ open_row; ck a IN_PROGRESS ''; echo --
  prrow OPEN CONFLICTING DIRTY h1 false '' ''; ck a IN_PROGRESS ''; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch reports a mid-run conflict" 2 "verdict: CONFLICT" \
  watch --number 7 --required a $W

# One CONFLICTING read alone is GitHub's stale mergeable cache, not a verdict.
{ prrow OPEN CONFLICTING DIRTY h1 false '' ''; ck a IN_PROGRESS ''; echo --
  open_row; ck a COMPLETED SUCCESS; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch ignores a single CONFLICTING read" 0 "verdict: GREEN" \
  watch --number 7 --required a $W

{ open_row; ck a IN_PROGRESS ''; echo --
  prrow OPEN MERGEABLE BLOCKED h2 false '' ''; ck a QUEUED ''; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch reports a moved head" 4 "head is now h2" \
  watch --number 7 --required a $W
also "watch names the checks a push cancelled" "checks of h1 cancelled by HEAD_MOVED: a"

{ open_row; ck a COMPLETED CANCELLED; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch reads cancelled as infra, with a rerun hint" 1 "gh run rerun 555" \
  watch --number 7 --required a $W

# A failed non-required check is reported but does not block GREEN.
{ open_row; ck a COMPLETED SUCCESS; ck adv COMPLETED FAILURE false; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch notes but does not fail on a non-required check" 0 "non-required check adv failed" \
  watch --number 7 --required a $W

{ open_row; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch reports a PR that never gets checks" 6 "no checks registered" \
  watch --number 7 --required a --no-checks-grace 2 $W

{ open_row; ck a IN_PROGRESS ''; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch times out without claiming success" 7 "verdict: TIMEOUT" \
  watch --number 7 --required a --interval 1 --timeout 2 --repo MedakaLang/medaka

{ prrow CLOSED MERGEABLE BLOCKED h1 false '' ''; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch reports a closed PR" 5 "verdict: CLOSED" \
  watch --number 7 --required a $W

rm -f "$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch gives up after repeated failed reads" 9 "verdict: ERROR" \
  watch --number 7 --required a $W

# Without --required the set comes from the active rulesets.
{ open_row; ck a COMPLETED SUCCESS false; ck b COMPLETED SUCCESS false; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" MOCK_RULESET_IDS=1 MOCK_REQUIRED=a,b run_contains \
  "watch reads the required set from rulesets" 0 "2 required checks" watch --number 7 $W
# ...and with no readable ruleset, from each check's isRequired flag, which
# alone may not certify GREEN while GitHub still reads BLOCKED.
{ open_row; ck a COMPLETED SUCCESS; echo --
  prrow OPEN MERGEABLE CLEAN h1 false '' ''; ck a COMPLETED SUCCESS; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "watch isRequired fallback waits for CLEAN" 0 "mergeState=CLEAN" \
  watch --number 7 $W

# ---------------------------------------------------------------------------
# receipt
# ---------------------------------------------------------------------------

jobs="gates (types)	success	Plan this shard=success | Build medaka=success | Gate shard — types=success
gates (engines)	success	Plan this shard=success | Build medaka=skipped | Gate shard — engines=skipped"
MOCK_HEAD=deadbeef MOCK_RUN_META="deadbeef	pull_request	completed	success" MOCK_JOBS="$jobs" run_contains \
  "receipt reports exact head and skipped steps" 0 "Build medaka=skipped" \
  receipt --number 7 --run 123 --repo MedakaLang/medaka

MOCK_RUN_META="cafebabe	pull_request	completed	success" MOCK_JOBS="$jobs" run_contains \
  "receipt rejects run for another head" 1 "does not match expected head" \
  receipt --number 7 --run 123 --repo MedakaLang/medaka

MOCK_RUN_META="deadbeef	pull_request	completed	failure" MOCK_JOBS="$jobs" run_contains \
  "receipt rejects failed run after printing evidence" 1 "did not succeed" \
  receipt --sha deadbeef --run 123 --repo MedakaLang/medaka

: >"$MOCK_LOG"
MOCK_RUN_META="deadbeef	merge_group	completed	success" MOCK_JOBS="$jobs" run_expect \
  "receipt accepts explicit merge-group sha" 0 \
  receipt --sha deadbeef --run 456 --repo MedakaLang/medaka
if grep -q 'actions/runs/456/jobs?per_page=100 --paginate' "$MOCK_LOG"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: receipt did not paginate the selected run's jobs" >&2
fi

# ---------------------------------------------------------------------------
# complete
# ---------------------------------------------------------------------------

# Build a throwaway bare repo + clone so the git ancestry logic is real.
BARE="$WORK/bare.git"
CLONE="$WORK/work-repo"
{
  mkdir -p "$CLONE"
  cd "$CLONE"
  git init -q
  git config user.email t@t && git config user.name t
  git commit -q --allow-empty -m init
  git branch -M main
}
git init -q --bare "$BARE"
git -C "$BARE" symbolic-ref HEAD refs/heads/main
git -C "$CLONE" remote add origin "$BARE"
git -C "$CLONE" push -q -u origin main
C1="$(git -C "$CLONE" rev-parse HEAD)"
git clone -q "$BARE" "$WORK/complete-work"

cd "$WORK/complete-work"

# Ancestor head -> ok. MOCK_REPO_URL points the helper's authoritative fetch
# at the throwaway bare repo (not this checkout's "origin").
MOCK_STATE=MERGED MOCK_REPO_URL="$BARE" run_contains \
  "complete ok when sha on main" 0 "is an ancestor of MedakaLang/medaka main" \
  complete --number 7 --sha "$C1" --interval 1 --timeout 2 --repo MedakaLang/medaka

# Non-ancestor head -> nonzero, mentions the race / merged sha.
MOCK_STATE=MERGED MOCK_REPO_URL="$BARE" MOCK_MERGED_SHA="$C1" run_contains \
  "complete fails when sha not on main" 1 "push-after-enqueue race" \
  complete --number 7 --sha 0000000000000000000000000000000000000000 \
    --interval 1 --timeout 2 --repo MedakaLang/medaka

# Resolving a clone URL for the repo fails -> nonzero (refuse, never guess).
MOCK_STATE=MERGED MOCK_REPO_URL="" run_contains \
  "complete refuses when repo URL unresolvable" 1 "cannot resolve a clone URL" \
  complete --number 7 --sha "$C1" --interval 1 --timeout 2 --repo MedakaLang/medaka

# PR never merges -> nonzero.
MOCK_STATE=OPEN run_contains "complete times out waiting for MERGED" 1 "did not reach MERGED" \
  complete --number 7 --sha "$C1" --interval 1 --timeout 2 --repo MedakaLang/medaka

# ---------------------------------------------------------------------------
# land (runs in the throwaway clone: a MERGED verdict checks real ancestry)
# ---------------------------------------------------------------------------

q_row() { prrow OPEN MERGEABLE CLEAN "$C1" true AWAITING_CHECKS ''; }
green_row() { prrow OPEN MERGEABLE CLEAN "$C1" false '' "${1:-armed}"; }
merged_row() { prrow MERGED UNKNOWN UNKNOWN "$C1" false '' ''; }
removed_row() { printf 'removal\t%s\t%s\t%s\n' "${2:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}" "$1" "${3:-event1}"; }

: >"$MOCK_LOG"
{ green_row; ck a COMPLETED SUCCESS; echo --
  q_row; ck a COMPLETED SUCCESS; echo --
  merged_row; ck a COMPLETED SUCCESS; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" MOCK_REPO_URL="$BARE" run_contains "land arms, queues, merges, verifies ancestry" 0 \
  "is an ancestor of MedakaLang/medaka main" land --number 7 --required a $W
if grep -q 'pr merge 7 --repo MedakaLang/medaka --auto --merge' "$MOCK_LOG"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: land did not arm auto-merge" >&2
fi

{ prrow MERGED UNKNOWN UNKNOWN 0000000000000000000000000000000000000000 false '' ''; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" MOCK_REPO_URL="$BARE" run_contains "land reports a merged head missing from main" 8 \
  "push-after-enqueue race" land --number 7 --required a $W

# Out of the queue while OPEN, with a failed merge_group run: QUEUE_FAILED.
{ green_row; ck a COMPLETED SUCCESS; echo --
  q_row; ck a COMPLETED SUCCESS; echo --
  green_row ''; ck a COMPLETED SUCCESS; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" MOCK_QUEUE_RUN="901	completed	failure" MOCK_JOBS="gates_3	77	failure" run_contains \
  "land reports a failed merge-queue run" 3 "merge_group run 901 concluded failure: gates_3=failure" \
  land --number 7 --required a $W

# A failure that a known-red issue covers is tried once more, and only once.
bounces() {
  : >"$MOCK_LOG"
  { green_row; ck a COMPLETED SUCCESS; echo --
    q_row; ck a COMPLETED SUCCESS; echo --
    green_row ''; ck a COMPLETED SUCCESS; echo --
    q_row; ck a COMPLETED SUCCESS; echo --
    "$1"; ck a COMPLETED SUCCESS; } >"$WORK/s"
  printf '901\tcompleted\tfailure\n902\tcompleted\tfailure\n' >"$WORK/queue_runs"
}
# armed <name> <count>: how often the last land asked for the merge.
armed() {
  arms="$(grep -c 'pr merge 7' "$MOCK_LOG" || true)"
  if [ "$arms" -eq "$2" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1)); echo "FAIL: $1 — $arms arm requests, expected $2" >&2
  fi
}
KNOWN="$(known 41 1 'known-red: flaky_gate')"
bounces merged_row
MOCK_SNAPS="$WORK/s" MOCK_REPO_URL="$BARE" MOCK_QUEUE_RUNS="$WORK/queue_runs" MOCK_KNOWN_RED="$KNOWN" \
  MOCK_JOBS="gates_3	77	failure" MOCK_JOB_LOG='FAILED: flaky_gate' run_contains \
  "land re-enqueues after a known-red queue failure" 0 \
  "merge_group run 901 failed only where a known-red issue is open (#41): gates_3=failure; re-enqueuing once" \
  land --number 7 --required a $W
armed "a known-red bounce" 2
bounces green_row
MOCK_SNAPS="$WORK/s" MOCK_QUEUE_RUNS="$WORK/queue_runs" MOCK_KNOWN_RED="$KNOWN" \
  MOCK_JOBS="gates_3	77	failure" MOCK_JOB_LOG='FAILED: flaky_gate' run_contains \
  "land stops at a second known-red queue failure" 3 \
  "verdict: QUEUE_FAILED (known-red #41) — PR 7" land --number 7 --required a $W
also "the second failure names both runs" \
  "merge_group run 902 concluded failure: gates_3=failure; run 901 failed before it and was re-enqueued"
armed "a second known-red bounce" 2
bounces merged_row
MOCK_SNAPS="$WORK/s" MOCK_QUEUE_RUNS="$WORK/queue_runs" MOCK_KNOWN_RED="$KNOWN" \
  MOCK_JOBS="gates_3	77	failure" MOCK_JOB_LOG='FAILED: flaky_gate broken_gate' run_contains \
  "land stops when one failed gate is not known" 3 "no known-red issue names: broken_gate" \
  land --number 7 --required a $W
armed "a bounce with an unknown failure" 1
# The job that only reports on its shards is not a failure of its own.
bounces merged_row
MOCK_SNAPS="$WORK/s" MOCK_REPO_URL="$BARE" MOCK_QUEUE_RUNS="$WORK/queue_runs" \
  MOCK_KNOWN_RED="$(known 42 1 'x/y_test.mdk flakes')" \
  MOCK_JOBS="inlang-shard 2/5	77	failure
inlang	78	failure" MOCK_JOB_LOG='  FAIL x/y_test.mdk:3: one [native]' run_contains \
  "land re-enqueues when only a shard and its summary failed" 0 "is open (#42)" \
  land --number 7 --required a $W

# A rejected candidate need not create a workflow. No retry is useful until
# its merge/dependency problem is resolved, even with green head checks.
for reason in invalid_merge_commit stack_out_of_order; do
  : >"$MOCK_LOG"
  { green_row; ck a COMPLETED SUCCESS; echo --
    q_row; ck a COMPLETED SUCCESS; echo --
    green_row ''; ck a COMPLETED SUCCESS; removed_row "$reason"; } >"$WORK/s"
  MOCK_SNAPS="$WORK/s" run_contains "land stops on $reason without a run" 6 \
    "merge queue rejected this attempt: $reason; not re-arming" land --number 7 --required a $W
  if [ "$(grep -c 'pr merge 7' "$MOCK_LOG")" -eq 1 ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1)); echo "FAIL: land re-armed after $reason" >&2
  fi
done

# Queue membership may already exist on entry, or last less than one poll.
for observation in queued missed; do
  : >"$MOCK_LOG"
  { if [ "$observation" = queued ]; then q_row; else green_row; fi
    ck a COMPLETED SUCCESS; echo --
    green_row ''; ck a COMPLETED SUCCESS; removed_row invalid_merge_commit; } >"$WORK/s"
  MOCK_SNAPS="$WORK/s" run_contains "land catches $observation queue rejection" 6 \
    "invalid_merge_commit; not re-arming" land --number 7 --required a $W
  arms="$(grep -c 'pr merge 7' "$MOCK_LOG" || true)"
  if { [ "$observation" = queued ] && [ "$arms" -eq 0 ]; } ||
     { [ "$observation" = missed ] && [ "$arms" -eq 1 ]; }; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1)); echo "FAIL: unexpected arm count for $observation rejection: $arms" >&2
  fi
done

# An earlier rejection cannot veto a fresh explicit attempt or a later lapse.
: >"$MOCK_LOG"
{ green_row; ck a COMPLETED SUCCESS; removed_row invalid_merge_commit 2020-01-01T00:00:00Z; echo --
  q_row; ck a COMPLETED SUCCESS; echo --
  green_row ''; ck a COMPLETED SUCCESS; removed_row invalid_merge_commit 2020-01-01T00:00:00Z; echo --
  merged_row; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" MOCK_REPO_URL="$BARE" run_contains "land ignores stale rejection" 0 \
  "is an ancestor of MedakaLang/medaka main" land --number 7 --required a $W
if [ "$(grep -c 'pr merge 7' "$MOCK_LOG")" -eq 2 ] &&
   grep -q 'REMOVED_FROM_MERGE_QUEUE_EVENT' "$MOCK_LOG"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: stale rejection blocked re-arm or removal event was not queried" >&2
fi

# A previous removal and a fresh enqueue can share a timestamp. Only a new
# event identity may reject this attempt; a same-second new event must stop it.
for event in old new; do
  : >"$MOCK_LOG"
  { q_row; ck a COMPLETED SUCCESS; removed_row invalid_merge_commit 2026-10-22T00:00:00Z old; echo --
    green_row ''; ck a COMPLETED SUCCESS; removed_row invalid_merge_commit 2026-10-22T00:00:00Z "$event"; echo --
    merged_row; } >"$WORK/s"
  if [ "$event" = old ]; then
    MOCK_SNAPS="$WORK/s" MOCK_REPO_URL="$BARE" run_contains "land ignores same-second prior removal" 0 \
      "is an ancestor of MedakaLang/medaka main" land --number 7 --required a $W
    expected_arms=1
  else
    MOCK_SNAPS="$WORK/s" run_contains "land catches same-second new removal" 6 \
      "invalid_merge_commit; not re-arming" land --number 7 --required a $W
    expected_arms=0
  fi
  arms="$(grep -c 'pr merge 7' "$MOCK_LOG" || true)"
  if [ "$arms" -eq "$expected_arms" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1)); echo "FAIL: same-second $event event caused $arms arm requests" >&2
  fi
done

# Out of the queue with a run still finishing: keep waiting, do not re-arm.
{ green_row; ck a COMPLETED SUCCESS; echo --
  q_row; ck a COMPLETED SUCCESS; echo --
  green_row ''; ck a COMPLETED SUCCESS; echo --
  prrow CLOSED MERGEABLE CLEAN "$C1" false '' ''; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" MOCK_QUEUE_RUN="902	in_progress	" run_contains \
  "land waits on an unfinished merge-queue run" 5 "run 902 is still in_progress" \
  land --number 7 --required a $W

# Out of the queue with no failing run: a lapse; re-arm and keep going.
: >"$MOCK_LOG"
{ green_row; ck a COMPLETED SUCCESS; echo --
  q_row; ck a COMPLETED SUCCESS; echo --
  green_row ''; ck a COMPLETED SUCCESS; echo --
  q_row; ck a COMPLETED SUCCESS; echo --
  merged_row; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" MOCK_REPO_URL="$BARE" MOCK_QUEUE_RUN="903	completed	cancelled" run_contains \
  "land re-arms after a lapse" 0 "re-arming (1/3)" land --number 7 --required a $W
if [ "$(grep -c 'pr merge 7' "$MOCK_LOG")" -eq 2 ]; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: land did not re-arm exactly once after a lapse" >&2
fi

# Green and armed but never queued: re-arm after three idle polls, bounded.
{ green_row; ck a COMPLETED SUCCESS; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "land gives up on a PR the queue never takes" 6 \
  "never entered the queue after 3 re-arms" land --number 7 --required a $W

{ prrow OPEN MERGEABLE DRAFT "$C1" false '' '' true; ck a COMPLETED SUCCESS; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "land refuses a draft" 6 "gh pr ready 7" \
  land --number 7 --required a $W

# A red PR check ends land too, before any queue logic.
{ green_row; ck a COMPLETED FAILURE; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "land reports red PR CI" 1 "verdict: RED" \
  land --number 7 --required a $W

# The first entry of the queue that stays MERGEABLE past the grace is STUCK, with
# what is known of the stall (#5048). The enqueue instant is prrow's.
stalled_row() { prrow OPEN MERGEABLE CLEAN "$C1" true MERGEABLE '' false "$1"; }
{ q_row; ck a COMPLETED SUCCESS; echo --
  stalled_row 1; ck a COMPLETED SUCCESS; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" MOCK_QUEUE_RUN="901	completed	success" \
  MOCK_JOBS="soundness: started_at=2026-10-22T00:02:00Z completed_at=2026-10-22T00:09:00Z success" \
  run_contains "land reports a queue entry that stays MERGEABLE" 6 \
  "first in the merge queue and MERGEABLE for over 5s" land --number 7 --required a --queue-grace 5 $W
also "the stall names the entry" "isInMergeQueue=true state=MERGEABLE position=1 enqueuedAt=2026-10-22T00:00:00Z age="
also "the stall lists the first state seen" "Z AWAITING_CHECKS position=?"
also "the stall lists the last state seen" "Z MERGEABLE position=1"
also "the stall names the merge_group run" "merge_group run: 901 completed success"
also "the stall says when the queue's jobs started" "  soundness: started_at=2026-10-22T00:02:00Z"
also "the stall says when the head's checks started" "  a: startedAt=2026-10-22T00:01:00Z success"
# Behind another entry, MERGEABLE is waiting for that one.
{ stalled_row 2; ck a COMPLETED SUCCESS; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "land waits behind another MERGEABLE entry" 7 "verdict: TIMEOUT" \
  land --number 7 --required a --queue-grace 5 $W

# land says once whether preflight passed for the head, from the record preflight keeps
# in the clone, and says nothing about it when the checks are green already.
pending() { { blocked_row; ck a IN_PROGRESS ''; echo --; merged_row; ck a COMPLETED SUCCESS; } >"$WORK/s"; }
blocked_row() { prrow OPEN MERGEABLE BLOCKED "$C1" false '' armed; }
page() { printf 'page\t%s\t%s\n' "$1" "${2:-false}"; }
# opened NUMBER STATE PATH...: one open PR as the helper reads it, with all its files.
opened() {
  onum="$1"; ostate="$2"; shift 2
  printf 'pr\t%s\t%s\t%s\tb%s\tTitle %s\n' "$onum" "$ostate" "$#" "$onum" "$onum"
  for opath in "$@"; do printf 'file\t%s\t%s\n' "$onum" "$opath"; done
}
OVER="$(page 5
  opened 7 open compiler/driver/loader.mdk notes/a
  opened 8 armed test/snapshots/compiler/loader.md
  opened 9 draft notes/a
  opened 10 queued notes/b
  opened 11 open test/selfproc_goldens/legA/driver.loader.golden notes/a)"
pending
MOCK_SNAPS="$WORK/s" MOCK_REPO_URL="$BARE" MOCK_OPEN_PRS="$OVER" run_contains \
  "land warns of a head preflight has not passed" 0 \
  "warning: preflight: test/preflight.sh has not passed for $(printf '%.9s' "$C1") in this clone" \
  land --number 7 --required a $W
also "land's warnings leave the verdict alone" "verdict: MERGED"
also "land names the PRs that share a file, drafts aside" \
  "note: open PRs that touch files of this one: #8 #11 — sh scripts/pr.sh overlap --number 7"
if [ "$(printf '%s\n' "$out" | grep -c '^warning: preflight')" -eq 1 ]; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: land repeats its preflight warning" >&2
fi
mkdir .git/preflight-ok && : >".git/preflight-ok/$C1"
pending
MOCK_SNAPS="$WORK/s" MOCK_REPO_URL="$BARE" run_contains "land says when it cannot read the open PRs" 0 \
  "note: overlap: could not read the open PRs" land --number 7 --required a $W
also_not "land is quiet about a head preflight passed" "preflight"
rm -r .git/preflight-ok
{ blocked_row; ck a COMPLETED SUCCESS; echo --; merged_row; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" MOCK_REPO_URL="$BARE" run_expect "land of a green head" 0 land --number 7 --required a $W
also_not "land does not ask for preflight once the checks are green" "preflight"
{ prrow OPEN MERGEABLE BLOCKED 0123456789012345678901234567890123456789 false '' armed; ck a IN_PROGRESS ''; } >"$WORK/s"
MOCK_SNAPS="$WORK/s" run_contains "land says when the head is not in this clone" 7 \
  "012345678 is not a commit of this clone, so whether test/preflight.sh passed for it is not known" \
  land --number 7 --required a --interval 1 --timeout 1 --repo MedakaLang/medaka

# ---------------------------------------------------------------------------
# overlap (in the same clone, whose main gets one merge that touches notes/a)
# ---------------------------------------------------------------------------

mkdir "$CLONE/notes" && echo a >"$CLONE/notes/a"
git -C "$CLONE" add notes && git -C "$CLONE" commit -qm "a merge" && git -C "$CLONE" push -q origin main
O="--repo MedakaLang/medaka"
MOCK_OPEN_PRS="$OVER" MOCK_REPO_URL="$BARE" run_contains "overlap names the PR that changes a twin" 0 \
  "open PR #8 (armed, b8): Title 8" overlap --number 7 $O
also "overlap marks a generated file" "  ~test/snapshots/compiler/loader.md"
also "overlap knows the LEG A golden" "  ~test/selfproc_goldens/legA/driver.loader.golden"
also "overlap lists drafts" "open PR #9 (draft, b9)"
also "overlap counts the merges to main by path" "     1  notes/a  (last: "
also_not "overlap leaves out a PR with no shared file" "#10"
also_not "overlap leaves out the PR itself" "#7 "
also_not "overlap found some, so it does not say none" "no other open PR"
printf 'notes/b\n\n' >"$WORK/planned"
MOCK_OPEN_PRS="$(page 1; opened 9 draft notes/a)" MOCK_REPO_URL="$BARE" run_contains \
  "overlap of a planned file list" 0 "no other open PR touches these files" overlap --files "$WORK/planned" $O
also "overlap says no merge touches them" "no merge to main in 7 days touches these files"
# What was not read is named, and no all-clear is printed.
MOCK_REPO_URL="$BARE" run_contains "overlap without the open PRs" 1 \
  "incomplete, could not read: the open PRs" overlap --files "$WORK/planned" $O
also_not "no all-clear without the open PRs" "no other open PR"
MOCK_REPO_URL="$BARE" run_contains "overlap without the PR's files" 1 \
  "could not read the open PRs, nor the files of PR 7" overlap --number 7 $O
MOCK_OPEN_PRS="$(page 101 true)" MOCK_REPO_URL="$BARE" run_contains "overlap past the first 100 PRs" 1 \
  "could not read: the open PRs past the 100 updated last" overlap --files "$WORK/planned" $O
MOCK_OPEN_PRS="$(page 0)" MOCK_REPO_URL='' run_contains "overlap without main" 1 \
  "could not read: the merges to main" overlap --files "$WORK/planned" $O
also_not "no all-clear without main" "no merge to main"
# A PR of more files than the one read holds is read by itself.
BIG="$(page 1; printf 'pr\t12\topen\t2\tb12\tBig\nfile\t12\tnotes/z\n')"
MOCK_OPEN_PRS="$BIG" MOCK_PR_FILES="notes/z
notes/b" MOCK_REPO_URL="$BARE" run_contains "overlap reads the rest of a large PR" 0 "open PR #12" \
  overlap --files "$WORK/planned" $O
MOCK_OPEN_PRS="$BIG" MOCK_REPO_URL="$BARE" run_contains "overlap says when it cannot" 1 \
  "could not read: some files of PR 12" overlap --files "$WORK/planned" $O
# A PR that is no longer open has its files read the same way.
MOCK_OPEN_PRS="$(page 1; opened 9 open notes/b)" MOCK_PR_FILES="notes/b" MOCK_REPO_URL="$BARE" \
  run_contains "overlap of a merged PR" 0 "open PR #9" overlap --number 3 $O
run_contains "overlap wants a PR or a list" 1 "exactly one of" overlap $O

# ---------------------------------------------------------------------------
# .claude/hooks/pr-wait-guard.py — routes PR polls to watch/land
# ---------------------------------------------------------------------------

# guard <D|A> <tool> <command>: D = the hook must deny, A = it must allow.
GUARD="$ROOT/.claude/hooks/pr-wait-guard.py"
guard() {
  want="$1"
  got="$(python3 -c 'import json, sys; print(json.dumps({"tool_name": sys.argv[1], "tool_input": {"command": sys.argv[2]}}))' "$2" "$3" | python3 "$GUARD")"
  case "$got" in *'"deny"'*) got=D ;; *) got=A ;; esac
  if [ "$got" = "$want" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1)); echo "FAIL: pr-wait-guard want $want got $got: [$2] $3" >&2
  fi
}
guard D Bash 'while true; do gh pr checks 12; sleep 30; done'
guard D Bash 'until [ "$(gh pr view 12 --json state --jq .state)" = MERGED ]; do sleep 60; done'
guard D Bash 'gh pr checks 12 --watch'
guard D Bash 'for i in $(seq 30); do gh api graphql -f query="{...isInMergeQueue...}"; sleep 20; done'
guard D Bash 'sleep 300; gh pr view 12 --json statusCheckRollup'
guard D Monitor 'gh pr view 12 --json state,statusCheckRollup'
guard A Bash 'gh pr view 12 --json state,mergeStateStatus'
guard A Bash 'for n in 1 2 3; do gh pr view $n --json state; done'
guard A Bash 'sh scripts/pr.sh watch --number 12'
guard A Bash 'while read l; do echo $l; done < f'
guard A Bash 'gh run watch 123456'
guard A Bash 'PR_WAIT_OK=1 sh -c "while true; do gh pr view 1; sleep 5; done"'
guard A Bash 'make medaka'
guard D Bash 'until ! pgrep -f "x"; do sleep 1; done'
guard D Bash 'while pgrep -fa foo; do sleep 2; done'
guard A Bash 'pgrep -f x'
guard A Bash 'until ! pgrep x; do sleep 1; done'

# ---------------------------------------------------------------------------
# .claude/hooks/script-reminder.py — the gate that refuses throwaway Python
# ---------------------------------------------------------------------------

# gate <D|d|U|N> <session> <tool> <field> <text> [path]: the hook must refuse
# with the full text (D) or the short one (d), let the call run with the note
# of a checkout that has no compiler (U), or say nothing (N). X is any other
# answer. The call is made from $GATE_CWD, a directory of a stub checkout.
GATE="$ROOT/.claude/hooks/script-reminder.py"
GS="$WORK/gate/s/scratchpad"
mkdir -p "$WORK/gate/count" "$WORK/gate/built/compiler" "$WORK/gate/built/sub" "$WORK/gate/unbuilt/compiler" "$GS"
: >"$WORK/gate/built/compiler/medaka.toml"
: >"$WORK/gate/unbuilt/compiler/medaka.toml"
printf '#!/bin/sh\n' >"$WORK/gate/built/medaka"
chmod +x "$WORK/gate/built/medaka"
GATE_CWD="$WORK/gate/built/sub"
gate() {
  want="$1"
  got="$(python3 -c 'import json, sys
given = {sys.argv[4]: sys.argv[5]}
if len(sys.argv) > 6:
    given["file_path"] = sys.argv[6]
print(json.dumps({"session_id": sys.argv[2], "cwd": sys.argv[1], "tool_name": sys.argv[3], "tool_input": given}))' "$GATE_CWD" "$2" "$3" "$4" "$5" ${6+"$6"} \
    | MEDAKA_SCRIPT_REMINDER_DIR="$WORK/gate/count" MEDAKA_NO_SCRIPT_REMINDER="${GATE_OFF:-}" python3 "$GATE")"
  case "$got" in
    *'"permissionDecision": "deny"'*'import fs.{editFile}'*'python-because:'*) got=D ;;
    *'"permissionDecision": "deny"'*'python-because:'*) got=d ;;
    *permissionDecision*) got=X ;;
    *additionalContext*'make medaka'*) got=U ;;
    '') got=N ;;
    *) got=X ;;
  esac
  if [ "$got" = "$want" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1)); echo "FAIL: python gate want $want got $got: [$2 $3] $5" >&2
  fi
}
EDIT_PY='python3 - <<EOF
s = open("a.txt").read()
assert s.count("x") == 1
open("a.txt", "w").write(s.replace("x", "y"))
EOF'
PRINT_PY='print(open("a").read())'
# Refused: Python whose program is the command, whatever it does.
gate D g1 Bash command "$EDIT_PY"
gate d g1 Bash command "$EDIT_PY"
gate d g1 Bash command "python3 -c 'print(1)'"
gate d g1 Bash command 'python3 -I - <<EOF
print(1)
EOF'
gate d g1 Bash command 'cd x && S=1 timeout 60 python3 - a b <<EOF
print(1)
EOF'
gate d g1 Bash command 'systemd-run --quiet --scope -p MemoryMax=8G timeout 60 python3 -c "print(1)"'
gate d g1 Bash command 'for f in a b; do python3 -c "print(1)" "$f"; done'
gate d g1 Bash command 'gh api x | python3'
gate d g1 Bash command 'echo "$(python3 -c "print(1)")"'
gate d g1 Bash command 'sh <<EOF
python3 -c "print(1)"
EOF'
# Refused: a `.py` file written to a scratch directory, and one run from there.
gate D g2 Write content "$PRINT_PY" "$GS/report.py"
gate d g2 Bash command "cat > $GS/report.py <<EOF
$PRINT_PY
EOF"
gate d g2 Bash command 'cat > "$S/report.py" <<EOF
print(1)
EOF'
gate d g2 Bash command "cat > $GS/run.sh <<EOF
python3 -c 'print(1)'
EOF"
printf '%s\n' "$PRINT_PY" >"$GS/old.py"
gate d g2 Bash command "python3 $GS/old.py a.txt"
# Let through: Python that says why it is not Medaka, in three words or more.
gate N g2 Bash command "$EDIT_PY
# python-because: reads a pickle of perf stacks"
gate N g2 Bash command "python3 -c 'print(1)' # python-because: a test of Python itself"
gate d g2 Bash command "python3 -c 'print(1)' # python-because: faster"
gate d g2 Bash command "python3 -c 'print(1)' # python-because:"
gate N g2 Write content "# python-because: reads a pickle of perf stacks
$PRINT_PY" "$GS/report.py"
printf '# python-because: plots with a library Medaka lacks\n%s\n' "$PRINT_PY" >"$GS/kept.py"
gate N g2 Bash command "python3 $GS/kept.py a.txt"
# Let through: a script kept in the checkout, a module, and text that names Python.
gate N g2 Bash command 'python3 scripts/agent_usage.py --days 1'
gate N g2 Bash command 'python3 "$ROOT/scripts/agent_usage.py"'
gate N g2 Bash command 'python3 -m json.tool a.json'
gate N g2 Bash command 'python3 --version'
gate N g2 Bash command 'grep -rn "python3 -c" test/ && echo python3 - done'
gate N g2 Bash command 'git commit -m "no more python3 - <<EOF heredocs"'
gate N g2 Bash command 'cat > docs/x.md <<EOF
Before:
python3 - <<PY
print(1)
PY
EOF'
gate N g2 Bash command 'cat > test/lib/kept.sh <<EOF
python3 -c "print(1)"
EOF'
gate N g2 Bash command './medaka run - <<EOF
main = resultOrPanic "edit" (editFile "a" (replaceOnce "x" "
python3 -c 1"))
EOF'
gate N g2 Write content "$PRINT_PY" /x/proj/scripts/kept.py
gate N g2 Write content "$PRINT_PY" "$GS/notes.txt"
gate N g2 Bash command 'sed -i s/x/y/ a.txt'
gate N g2 Edit old_string 'open("a", "w").write(s.replace("x", "y"))'
# Text first, a run after it: the run is what counts.
gate d g2 Bash command 'cat > docs/x.md <<EOF
python3 -c 1
EOF
python3 -c "print(1)"'
# A checkout with no compiler has nothing to run a Medaka script with.
GATE_CWD="$WORK/gate/unbuilt"
gate U g1 Bash command "$EDIT_PY"
gate N g1 Bash command 'python3 scripts/agent_usage.py'
GATE_CWD="$WORK/gate/built/sub"
GATE_OFF=1
gate N g4 Bash command "$EDIT_PY"
GATE_OFF=
# The full text comes back with every tenth; a session with no name gets it each time.
gate D g3 Bash command "$EDIT_PY"
for _ in 2 3 4 5 6 7 8 9 10; do gate d g3 Bash command "$EDIT_PY"; done
gate D g3 Bash command "$EDIT_PY"
gate D '../g5' Bash command "$EDIT_PY"
gate D '../g5' Bash command "$EDIT_PY"
# Whatever it is given, the hook ends 0: any other code would refuse the call.
if [ "$(printf 'not json' | python3 "$GATE"; echo "rc=$?")" = "rc=0" ] \
  && [ "$(printf '{"tool_name":"Bash","tool_input":{"command":7},"cwd":3}' | python3 "$GATE"; echo "rc=$?")" = "rc=0" ] \
  && [ "$(printf '[1]' | python3 "$GATE"; echo "rc=$?")" = "rc=0" ] \
  && [ ! -e "$WORK/gate/g5" ]; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: python gate: input that is not a call, or a session name used as a path" >&2
fi
# The settings name the hook by the path a running session already calls.
if grep -q 'hooks/script-reminder.py' "$ROOT/.claude/settings.json"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: python gate: .claude/settings.json no longer names .claude/hooks/script-reminder.py" >&2
fi

# ---------------------------------------------------------------------------
# .claude/hooks/check-after-edit.py — the check of a `.mdk` file after an edit
# ---------------------------------------------------------------------------

# Two throwaway checkouts whose `medaka` is a stub. It logs when it starts and
# ends, finds an error in a file that holds BAD, and does what the files beside
# it ask: `slow` waits, `touch` changes the file under the check, `long` says more.
EDIT="$ROOT/.claude/hooks/check-after-edit.py"
EC="$WORK/edit-check"
mkdir -p "$EC/one/.git" "$EC/one/src" "$EC/two/.git" "$EC/bare/.git" "$EC/state"
touch "$EC/one/.git/HEAD" "$EC/two/.git/HEAD" "$EC/bare/.git/HEAD"
cat >"$EC/one/medaka" <<'STUB'
#!/bin/sh
here="$(cd "$(dirname "$0")" && pwd)"
internal=
if [ "$2" = --allow-internal ]; then internal=1; set -- "$1" "$3"; fi
echo "start${internal:+ internal} $2" >>"$here/../log"
[ ! -f "$here/slow" ] || sleep 2
[ ! -f "$here/touch" ] || echo "-- later" >>"$2"
code=0
if [ -z "$internal" ] && grep -q rawPrim "$2"; then
  echo "error: $2:1:0: \`rawPrim\` is an internal-only primitive and cannot be used outside the standard library" >&2
  code=1
fi
if grep -q BAD "$2"; then
  echo "warning: this ./medaka was built from compiler or stdlib source that differs from $here; rebuild with \`make medaka\`" >&2
  echo "error: $2:1:0: unbound variable \`BAD\`" >&2
  [ ! -f "$here/long" ] || awk 'BEGIN { for (i = 0; i < 400; i++) print "  | a line of the report, number " i }' >&2
  code=1
fi
echo "end $2" >>"$here/../log"
exit $code
STUB
chmod +x "$EC/one/medaka"
cp "$EC/one/medaka" "$EC/two/medaka"
echo 'ok = 1' >"$EC/one/src/good.mdk"
echo 'x = BAD' >"$EC/one/src/bad.mdk"
echo 'x = BAD' >"$EC/one/src/changing.mdk"
echo 'ok = 1' >"$EC/two/good.mdk"
echo 'x = BAD' >"$EC/bare/bad.mdk"
echo 'x = BAD' >"$EC/one/notes.txt"
# `outside` is in no checkout: a `.git` with no HEAD is not a repository.
mkdir -p "$EC/one/test/fx" "$EC/outside/.git"
echo 'x = rawPrim' >"$EC/one/test/fx/internal.mdk"
echo 'x = rawPrim BAD' >"$EC/one/test/fx/internal_bad.mdk"
echo 'x = rawPrim' >"$EC/one/test/internal_test.mdk"
echo 'x = rawPrim' >"$EC/one/src/internal.mdk"
echo 'x = BAD' >"$EC/outside/bad.mdk"

# edited <file> <out>: the hook as Claude Code runs it after an edit of <file>.
# What it says goes to <out>, and its exit code is the function's. $AGENT names
# the subagent that made the edit, and $IN the directory it works in.
edited() {
  python3 -c 'import json, sys; print(json.dumps({"hook_event_name": "PostToolUse", "tool_name": "Edit", "session_id": "s1", "agent_id": sys.argv[3], "cwd": sys.argv[2], "tool_input": {"file_path": sys.argv[1]}}))' "$1" "${IN:-$EC}" "${AGENT:-}" \
    | MEDAKA_EDIT_CHECK_DIR="$EC/state" MEDAKA_USAGE_DIR="$EC/usage" MEDAKA_EDIT_CHECK_SLOTS="${SLOTS:-2}" CLAUDE_PROJECT_DIR="$EC" python3 "$EDIT" >"$2" 2>&1
}
# edit_check <name> <expect_exit> <expect_log> <file> [needle...]
edit_check() {
  name="$1"; want="$2"; want_log="$3"; file="$4"; shift 4
  : >"$EC/log"
  set +e
  edited "$file" "$EC/said"
  rc=$?
  set -e
  ok=1
  [ "$rc" = "$want" ] || ok=0
  [ "$(tr '\n' ';' <"$EC/log")" = "$want_log" ] || ok=0
  # A hook that has nothing to report says nothing at all.
  [ "$want" != 0 ] || [ ! -s "$EC/said" ] || ok=0
  for needle in "$@"; do
    grep -qF -- "$needle" "$EC/said" || ok=0
  done
  if [ "$ok" = 1 ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: check-after-edit: $name (exit $rc, want $want)" >&2
    sed 's/^/    | /' "$EC/said" "$EC/log" >&2
  fi
}
# started <file>: waits until the stub has begun to check <file>.
started() {
  tries=0
  until grep -qF "start $1" "$EC/log" || [ "$tries" -ge 100 ]; do
    tries=$((tries + 1))
    sleep 0.1
  done
}

edit_check "a file that checks says nothing" 0 "start $EC/one/src/good.mdk;end $EC/one/src/good.mdk;" "$EC/one/src/good.mdk"
edit_check "an error is handed to the model, the place from the checkout" 2 "start $EC/one/src/bad.mdk;end $EC/one/src/bad.mdk;" "$EC/one/src/bad.mdk" \
  "medaka check after the edit of src/bad.mdk: 1 error." 'error: src/bad.mdk:1:0: unbound variable `BAD`' "were not checked"
if grep -q "was built from compiler" "$EC/said"; then
  fail=$((fail + 1)); echo "FAIL: check-after-edit: the report repeats that the compiler is older than its sources" >&2
else
  pass=$((pass + 1))
fi
edit_check "a fixture that uses an internal primitive is checked as its gate builds it" 0 \
  "start $EC/one/test/fx/internal.mdk;end $EC/one/test/fx/internal.mdk;start internal $EC/one/test/fx/internal.mdk;end $EC/one/test/fx/internal.mdk;" "$EC/one/test/fx/internal.mdk"
edit_check "its other errors are the ones reported" 2 \
  "start $EC/one/test/fx/internal_bad.mdk;end $EC/one/test/fx/internal_bad.mdk;start internal $EC/one/test/fx/internal_bad.mdk;end $EC/one/test/fx/internal_bad.mdk;" "$EC/one/test/fx/internal_bad.mdk" \
  "internal_bad.mdk: 1 error." 'unbound variable `BAD`'
for internal_file in test/internal_test.mdk src/internal.mdk; do
  edit_check "an internal primitive in $internal_file is an error" 2 \
    "start $EC/one/$internal_file;end $EC/one/$internal_file;" "$EC/one/$internal_file" "is an internal-only primitive"
done
IN="$EC/one" edit_check "a file outside every checkout is not checked" 0 "" "$EC/outside/bad.mdk"
edit_check "a file that is not Medaka source is not checked" 0 "" "$EC/one/notes.txt"
edit_check "a checkout with no compiler built says nothing" 0 "" "$EC/bare/bad.mdk"
MEDAKA_NO_EDIT_CHECK=1 edit_check "the environment turns it off" 0 "" "$EC/one/src/bad.mdk"
touch "$EC/one/touch"
edit_check "a file that changed under the check is not reported" 0 "start $EC/one/src/changing.mdk;end $EC/one/src/changing.mdk;" "$EC/one/src/changing.mdk"
rm "$EC/one/touch"
touch "$EC/one/long"
edit_check "a long report is cut, and says how to read the rest" 2 "start $EC/one/src/bad.mdk;end $EC/one/src/bad.mdk;" "$EC/one/src/bad.mdk" \
  'more lines: `medaka check src/bad.mdk` prints them all]'
if [ "$(wc -c <"$EC/said")" -lt 7000 ]; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: check-after-edit: a long report was handed on whole" >&2
fi
rm "$EC/one/long"

# The repository's settings run it after an Edit and after a Write.
if python3 -c 'import json, sys
hooks = json.load(open(sys.argv[1]))["hooks"]["PostToolUse"]
wired = [h for group in hooks for h in group["hooks"] if set(group["matcher"].split("|")) >= {"Edit", "Write"} and "check-after-edit.py" in h.get("command", "")]
sys.exit(0 if wired else 1)' "$ROOT/.claude/settings.json"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: check-after-edit: .claude/settings.json does not run it after Edit and Write" >&2
fi

# An edit that follows takes over: the first check is stopped and says nothing,
# and the second covers the files of both.
: >"$EC/log"
touch "$EC/one/slow"
(set +e; edited "$EC/one/src/bad.mdk" "$EC/first.said"; echo "$?" >"$EC/first.rc") &
first=$!
started "$EC/one/src/bad.mdk"
rm "$EC/one/slow"
set +e
edited "$EC/one/src/good.mdk" "$EC/second.said"
second_rc=$?
wait "$first"
set -e
if [ "$(cat "$EC/first.rc")" = 0 ] && [ ! -s "$EC/first.said" ] && [ "$second_rc" = 2 ] \
  && grep -qF "medaka check after the edit of src/good.mdk (checked with src/bad.mdk, edited before it): 1 error." "$EC/second.said" \
  && [ "$(grep -c "end $EC/one/src/bad.mdk" "$EC/log")" = 1 ]; then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
  echo "FAIL: check-after-edit: an edit that follows takes over (first $(cat "$EC/first.rc"), second $second_rc)" >&2
  sed 's/^/    | /' "$EC/first.said" "$EC/second.said" "$EC/log" >&2
fi
# Another agent's edit neither stops the check under way nor takes its file.
: >"$EC/log"
touch "$EC/one/slow"
(set +e; AGENT=a edited "$EC/one/src/bad.mdk" "$EC/first.said"; echo "$?" >"$EC/first.rc") &
first=$!
started "$EC/one/src/bad.mdk"
rm "$EC/one/slow"
set +e
AGENT=b edited "$EC/one/src/good.mdk" "$EC/second.said"
second_rc=$?
wait "$first"
set -e
if [ "$(cat "$EC/first.rc")" = 2 ] && [ "$second_rc" = 0 ] && [ ! -s "$EC/second.said" ] \
  && grep -qF "medaka check after the edit of src/bad.mdk: 1 error." "$EC/first.said"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
  echo "FAIL: check-after-edit: an agent hears only of its own edits (first $(cat "$EC/first.rc"), second $second_rc)" >&2
  sed 's/^/    | /' "$EC/first.said" "$EC/second.said" "$EC/log" >&2
fi
# Reported once: the next edit elsewhere does not check the file again.
edit_check "a file reported is not checked with the next edit" 0 "start $EC/one/src/good.mdk;end $EC/one/src/good.mdk;" "$EC/one/src/good.mdk"

# One slot: a check in another checkout waits for the one under way.
: >"$EC/log"
touch "$EC/one/slow"
(SLOTS=1 edited "$EC/one/src/good.mdk" "$EC/first.said") &
first=$!
started "$EC/one/src/good.mdk"
set +e
SLOTS=1 edited "$EC/two/good.mdk" "$EC/second.said"
wait "$first"
set -e
rm "$EC/one/slow"
if [ "$(tr '\n' ';' <"$EC/log")" = "start $EC/one/src/good.mdk;end $EC/one/src/good.mdk;start $EC/two/good.mdk;end $EC/two/good.mdk;" ]; then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
  echo "FAIL: check-after-edit: with one slot, two checks ran at a time" >&2
  sed 's/^/    | /' "$EC/log" >&2
fi

# Each run above left a line in the usage record, and the runs that checked
# nothing but a checkout with no compiler left none.
recorded() { grep -c "\"outcome\": \"$1\"" "$EC/usage/edit-check.jsonl" 2>/dev/null || true; }
if [ "$(recorded clean)" -ge 3 ] && [ "$(recorded errors)" = 7 ] && [ "$(recorded no-compiler)" = 1 ] \
  && [ "$(recorded changed)" = 1 ] && [ "$(recorded overtaken)" = 1 ] \
  && grep -qF '"file": "src/bad.mdk"' "$EC/usage/edit-check.jsonl" \
  && ! grep -q "notes.txt" "$EC/usage/edit-check.jsonl"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
  echo "FAIL: check-after-edit: the usage record of the runs above" >&2
  sed 's/^/    | /' "$EC/usage/edit-check.jsonl" >&2
fi
before=$(wc -l <"$EC/usage/edit-check.jsonl")
MEDAKA_NO_USAGE_RECORD=1 edit_check "a run with the record turned off still checks" 0 "start $EC/one/src/good.mdk;end $EC/one/src/good.mdk;" "$EC/one/src/good.mdk"
if [ "$(wc -l <"$EC/usage/edit-check.jsonl")" = "$before" ]; then
  pass=$((pass + 1))
else
  fail=$((fail + 1)); echo "FAIL: check-after-edit: MEDAKA_NO_USAGE_RECORD left a line" >&2
fi

# ---------------------------------------------------------------------------
# scripts/agent_usage.py — the report of the three records
# ---------------------------------------------------------------------------

# A server's record with two calls and a probe's, the hook's record from above,
# and a session's transcript: two calls of the server's tools (one a subagent's),
# one `medaka check` in a shell, and the notice of a server that did not connect.
# The subagent also writes throwaway scripts: two in Python, one of which edits
# a file and one of which says why it is Python, one in shell and two in Medaka, beside a probe and a file kept in the
# checkout, which are none.
# A line that is not the assistant's turn repeats a call and is not one.
mkdir -p "$EC/usage/mcp" "$EC/transcripts/-x-proj-wt/s1/subagents" "$EC/transcripts/-other/s9"
cat >"$EC/usage/mcp/20261225-wt-1.jsonl" <<'TRACE'
{"schema_version":1,"session_id":"s","request_id":"1","tool":"medaka_check","classification":"organic","event":"start","outcome":null,"duration_ns":null,"response_bytes":null}
{"schema_version":1,"session_id":"s","request_id":"1","tool":"medaka_check","classification":"organic","event":"finish","outcome":"success","duration_ns":2000000000,"response_bytes":40}
{"schema_version":1,"session_id":"s","request_id":"2","tool":"medaka_find","classification":"organic","event":"finish","outcome":"tool_error","duration_ns":500000000,"response_bytes":40}
{"schema_version":1,"session_id":"s","request_id":"3","tool":"medaka_find","classification":"probe","event":"finish","outcome":"success","duration_ns":1,"response_bytes":40}
TRACE
cat >"$EC/transcripts/-x-proj-wt/s1.jsonl" <<'LINES'
{"type":"assistant","timestamp":"2026-12-25T01:00:00.000Z","message":{"role":"assistant","content":[{"type":"tool_use","name":"mcp__medaka__medaka_check","input":{}}]}}
{"type":"api-request-blob","timestamp":"2026-12-25T01:00:30.000Z","message":{"content":[{"type":"tool_use","name":"mcp__medaka__medaka_check","input":{}}]}}
{"type":"assistant","timestamp":"2026-12-25T01:01:00.000Z","message":{"role":"assistant","content":[{"type":"tool_use","name":"Bash","input":{"command":"./medaka check a.mdk"}},{"type":"tool_use","name":"Bash","input":{"command":"ls"}}]}}
{"type":"attachment","timestamp":"2026-12-26T09:00:00.000Z","attachment":{"type":"deferred_tools_delta","text":"The following MCP servers are configured but failed to connect: medaka (CONNECTION_CLOSED)"}}
LINES
cat >"$EC/transcripts/-x-proj-wt/s1/subagents/agent-a.jsonl" <<'LINES'
{"type":"assistant","timestamp":"2026-12-25T02:00:00.000Z","message":{"role":"assistant","content":[{"type":"tool_use","name":"mcp__medaka__medaka_find","input":{}}]}}
{"type":"assistant","timestamp":"2026-12-25T02:01:00.000Z","message":{"role":"assistant","content":[{"type":"tool_use","name":"Bash","input":{"command":"python3 -I - <<EOF\n# python-because: reads  a pickle of stacks\nprint(1)\nEOF"}},{"type":"tool_use","name":"Write","input":{"file_path":"/var/tmp/s/scratchpad/fix.py","content":"s = open('a').read()\nopen('a', 'w').write(s.replace('x', 'y'))\n"}},{"type":"tool_use","name":"Bash","input":{"command":"./medaka run - <a.mdk"}},{"type":"tool_use","name":"Bash","input":{"command":"./medaka run probe.mdk"}},{"type":"tool_use","name":"Write","input":{"file_path":"/var/tmp/s/scratchpad/edit.mdk","content":"import fs\nmain = println 1\n"}},{"type":"tool_use","name":"Write","input":{"file_path":"/var/tmp/s/scratchpad/probe.mdk","content":"main = println 1\n"}},{"type":"tool_use","name":"Write","input":{"file_path":"/var/tmp/s/scratchpad/go.sh","content":"ls\n"}},{"type":"tool_use","name":"Write","input":{"file_path":"/x/proj/wt/scripts/kept.py","content":"print(1)\n"}}]}}
LINES
cp "$EC/transcripts/-x-proj-wt/s1.jsonl" "$EC/transcripts/-other/s9.jsonl"
if python3 "$ROOT/scripts/agent_usage.py" --days 0 --usage-dir "$EC/usage" --transcripts "$EC/transcripts" --project=-x-proj --json >"$EC/usage.json" 2>"$EC/usage.err" \
  && python3 -c 'import json, sys
r = json.load(open(sys.argv[1]))
server, days = r["server"], r["sessions"]
assert server["connections"] == 1, server
assert server["tools"]["medaka_check"] == {"calls": 1, "outcomes": {"success": 1}, "median_seconds": 2.0}, server
assert server["tools"]["medaka_find"] == {"calls": 1, "outcomes": {"tool_error": 1}, "median_seconds": 0.5}, server
edits = list(r["edits"].values())
assert len(edits) == 1 and edits[0]["outcomes"]["errors"] == 7 and edits[0]["outcomes"]["overtaken"] == 1, edits
assert days["2026-12-25"] == {"sessions": 1, "with_tool_calls": 1, "not_connected": 0, "tool_calls": {"medaka_check": 1, "medaka_find": 1}, "shell_checks": 1}, days
assert days["2026-12-26"] == {"sessions": 1, "with_tool_calls": 0, "not_connected": 1, "tool_calls": {}, "shell_checks": 0}, days
assert r["scripts"] == {"2026-12-25": {"python": 2, "python_edits": 1, "python_because": 1, "shell": 1, "medaka": 2}}, r["scripts"]
assert r["python_reasons"] == [["reads a pickle of stacks", 1]], r["python_reasons"]' "$EC/usage.json" 2>>"$EC/usage.err" \
  && python3 "$ROOT/scripts/agent_usage.py" --days 0 --usage-dir "$EC/usage" --transcripts "$EC/transcripts" --project=-x-proj | grep -q '^  2026-12-25  1 *1 *0 *medaka_check 1, medaka_find 1 *1$'; then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
  echo "FAIL: agent_usage: the report of a server's record, the hook's and a transcript" >&2
  sed 's/^/    | /' "$EC/usage.err" "$EC/usage.json" >&2
fi

# ---------------------------------------------------------------------------
# scripts/sprint-resync.sh — a run that reports success has re-derived and pushed
# ---------------------------------------------------------------------------

# A throwaway origin and clone whose `make medaka`, LEG A capture and snapshot check
# are stubs. The capture stub records each run in the ignored file `derived`.
RS="$WORK/resync"
mkdir -p "$RS/seed/test/snapshots"
(
  set -e
  cd "$RS/seed"
  git init -q -b main .
  git config user.email t@example.invalid
  git config user.name t
  printf 'medaka:\n\t@:\nsnapshot-check:\n\t@test ! -f stale\n' >Makefile
  printf 'echo run >>derived\n' >test/capture_goldens.sh
  printf 'derived\nstale\n' >.gitignore
  echo base >test/snapshots/a.md
  git add -A
  git commit -qm base
  git clone -q --bare . ../origin.git
  git clone -q ../origin.git ../clone
  echo main >test/snapshots/a.md
  git commit -qam main
  git push -q ../origin.git main
  cd ../clone
  git config user.email t@example.invalid
  git config user.name t
  git checkout -q -b sprint/x
  echo sprint >test/snapshots/a.md
  git commit -qam sprint
) >/dev/null 2>&1 || echo "FAIL: sprint-resync fixture repository" >&2

# resync <name> <expect_exit> <expect_derivations> <expect_pushed yes|no>
resync() {
  rm -f "$RS/clone/derived"
  (cd "$RS/clone" && sh "$ROOT/scripts/sprint-resync.sh" sprint/x --push) >"$WORK/resync.log" 2>&1
  rc=$?
  derived=0
  [ ! -f "$RS/clone/derived" ] || derived=$(($(wc -l <"$RS/clone/derived")))
  pushed=no
  [ "$(git -C "$RS/origin.git" rev-parse -q --verify refs/heads/sprint/x)" != "$(git -C "$RS/clone" rev-parse HEAD)" ] || pushed=yes
  if [ "$rc $derived $pushed" = "$2 $3 $4" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: sprint-resync $1 — want exit/derivations/pushed '$2 $3 $4', got '$rc $derived $pushed'" >&2
    cat "$WORK/resync.log" >&2
  fi
}
# The merge commit is refused by a hook, which leaves the merge in progress.
set +e
printf '#!/bin/sh\nexit 1\n' >"$RS/clone/.git/hooks/pre-commit"
chmod +x "$RS/clone/.git/hooks/pre-commit"
resync "refused merge commit" 2 0 no
resync "merge still in progress" 2 0 no
rm "$RS/clone/.git/hooks/pre-commit"
git -C "$RS/clone" commit -q --no-edit
# The branch now contains origin/main but nothing was re-derived.
touch "$RS/clone/stale"
resync "stale snapshots after a partial run" 4 1 no
rm "$RS/clone/stale"
resync "re-run after a partial run" 0 1 yes

# ---------------------------------------------------------------------------
# The two gate drivers do not grade a stale ./medaka, and the must-fail suite does
# not call a pin its own branch wrote DRAINED.
# ---------------------------------------------------------------------------

# A throwaway tree holding the two drivers and a stub binary. The stub is stale
# when the ignored file `stale` exists, and `run` prints one line.
GD="$WORK/gates"
mkdir -p "$GD/test/must_fail_fixtures/1-old"
cp "$ROOT/test/run_gates.sh" "$ROOT/test/lib_scratch.sh" "$ROOT/test/lib_stale_warning.sh" \
  "$ROOT/test/gate_native_rows.sh" \
  "$ROOT/test/diff_compiler_must_fail.sh" "$ROOT/test/lib_must_fail.sh" "$ROOT/test/gates.toml" "$GD/test/"
cat >"$GD/medaka" <<'EOF'
#!/bin/sh
case "$1" in
  --version) [ -z "${MEDAKA_STRICT:-}" ] || [ ! -f "$(dirname "$0")/stale" ] || { echo "stub is stale" >&2; exit 1; } ;;
  run) echo fixed ;;
esac
EOF
chmod +x "$GD/medaka"
printf '#!/bin/sh\nexit 0\n' >"$GD/test/diff_compiler_stub.sh"
printf 'stale\n' >"$GD/.gitignore"
printf 'issue: 1\nwhat: a stub pin\ncmd: run a.mdk\nexit: 0\nstdout: broken\ncontrol: none stub\n' \
  >"$GD/test/must_fail_fixtures/1-old/claim.txt"
(
  set -e
  cd "$GD"
  git init -q -b main .
  git config user.email t@example.invalid
  git config user.name t
  git add -A
  git commit -qm base
  git update-ref refs/remotes/origin/main HEAD
) >/dev/null 2>&1 || echo "FAIL: gate-driver fixture tree" >&2
mkdir "$GD/test/must_fail_fixtures/2-new"
sed 's/^issue: 1/issue: 2/' "$GD/test/must_fail_fixtures/1-old/claim.txt" >"$GD/test/must_fail_fixtures/2-new/claim.txt"

# driver <name> <expect_exit> <needle> <script> [args...]
driver() {
  name="$1"; expect="$2"; needle="$3"; shift 3
  out="$(env -u MEDAKA -u MEDAKA_ROOT -u NO_STALE_CHECK -u MEDAKA_STRICT sh "$@" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$expect" ] && printf '%s\n' "$out" | grep -q -e "$needle"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL: %s — want exit %s and "%s", got exit %s:\n%s\n' "$name" "$expect" "$needle" "$rc" "$out" >&2
  fi
}
driver "an old pin drains" 1 '^DRAINED    1-old ' "$GD/test/diff_compiler_must_fail.sh"
driver "a pin this branch adds is suspect" 1 '^SUSPECT    2-new ' "$GD/test/diff_compiler_must_fail.sh"
# An empty corpus passes only where nothing suggests it is misread: a glob that finds
# no fixture, a fixture without its claim, a missing README.md or directory, a selection.
PINS="$GD/test/must_fail_fixtures"
sed 's|"$FIXDIR"/\*/;|"$FIXDIR"/no-such*/;|' "$GD/test/diff_compiler_must_fail.sh" >"$GD/test/misread.sh"
echo readme >"$PINS/README.md"
driver "a corpus the loop misses is not empty" 1 '^FAIL: .* is not empty' "$GD/test/misread.sh"
driver "must-fail takes no selection" 2 '^takes no arguments' "$GD/test/diff_compiler_must_fail.sh" 1-old
rm "$PINS/1-old/claim.txt" "$PINS/2-new/claim.txt"
driver "a fixture without its claim is malformed" 1 '^MALFORMED  1-old ' "$GD/test/diff_compiler_must_fail.sh"
driver "a fixture without its claim is not nothing" 1 '^FAIL: .* is not empty' "$GD/test/misread.sh"
rmdir "$PINS/1-old" "$PINS/2-new"
driver "an empty corpus passes, and says so" 0 'NOTHING WAS GRADED' "$GD/test/diff_compiler_must_fail.sh"
rm "$PINS/README.md"
driver "a corpus without its README.md is not trusted" 1 'README.md is missing' "$GD/test/diff_compiler_must_fail.sh"
rmdir "$PINS"
driver "no corpus directory" 2 '^missing fixture dir' "$GD/test/diff_compiler_must_fail.sh"
driver "a fresh binary is graded" 0 '1 passed' "$GD/test/run_gates.sh" diff_compiler_stub
touch "$GD/stale"
driver "must-fail refuses a stale binary" 2 '^STALE BINARY' "$GD/test/diff_compiler_must_fail.sh"
# `--build` builds for the patterns it is given, then runs them; a stub stands in for
# the builder, and leaves the oracle the gate asks for.
builder=build_oracles
cat >"$GD/test/$builder.sh" <<'EOF'
#!/bin/sh
[ "$1 $2" = "--for diff_compiler_probe" ] || exit 1
mkdir -p "$(dirname "$0")/bin" && touch "$(dirname "$0")/bin/probe_main"
EOF
cat >"$GD/test/diff_compiler_probe.sh" <<'EOF'
#!/bin/sh
[ -f "$(dirname "$0")/bin/probe_main" ] || { echo "build the oracle first"; exit 2; }
EOF
rm "$GD/stale"
driver "run_gates without --build skips a gate with no oracle" 1 'phantom skip' "$GD/test/run_gates.sh" diff_compiler_probe
driver "run_gates --build builds the oracles, then runs" 0 '1 passed' "$GD/test/run_gates.sh" --build diff_compiler_probe
driver "run_gates --build wants a pattern" 1 '^usage' "$GD/test/run_gates.sh" --build
driver "run_gates --build stops when the build fails" 1 'no gate ran' "$GD/test/run_gates.sh" --build diff_compiler_stub

# A gate run by hand refuses an oracle older than its source, except where mtimes
# say nothing (CI) or the caller says so.
cp "$ROOT/test/typecheck_compiler_source.sh" "$GD/test/"
# `medaka gate balance` reads the oracles a gate needs from the paths it spells out.
bin="$GD/test/bin"
mkdir -p "$GD/compiler" "$GD/stdlib" "$GD/runtime"
printf '#!/bin/sh\n' >"$bin/diagnostics_project_main"
chmod +x "$bin/diagnostics_project_main"
touch -t 202001010000 "$bin/diagnostics_project_main"
echo x >"$GD/compiler/a.mdk"
driver "typecheck_compiler_source refuses a stale oracle" 2 '^STALE ORACLE' \
  -c 'unset CI; sh "$0"' "$GD/test/typecheck_compiler_source.sh"
driver "NO_STALE_CHECK=1 lets it run" 1 'mis-glob' \
  -c 'unset CI; NO_STALE_CHECK=1 sh "$0"' "$GD/test/typecheck_compiler_source.sh"
touch "$GD/stale"
driver "run_gates refuses a stale binary" 1 '^STALE BINARY' "$GD/test/run_gates.sh" diff_compiler_stub

# ---------------------------------------------------------------------------
# The GitLab twin, scripts/mr.sh, has its own suite (mocked curl plus throwaway git repos). It runs here
# so the two helpers share one gate and one shard.
if sh "$ROOT/test/mr_helper_test.sh"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
  echo "FAIL: test/mr_helper_test.sh" >&2
fi

# The GitLab shard copy's sync script (scripts/gitlab_sync_shards.sh) rides the same gate; its suite also
# fails if the real .gitlab-ci.yml has drifted from ci.yml's generated region.
if sh "$ROOT/test/gitlab_sync_shards_test.sh"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
  echo "FAIL: test/gitlab_sync_shards_test.sh" >&2
fi

# The changelog check (test/changelog_check.sh) rides the same gate, over its own throwaway repositories.
if sh "$ROOT/test/changelog_check_test.sh"; then
  pass=$((pass + 1))
else
  fail=$((fail + 1))
  echo "FAIL: test/changelog_check_test.sh" >&2
fi

# ---------------------------------------------------------------------------
echo "pr_helper_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
