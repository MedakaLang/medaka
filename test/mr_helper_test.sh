#!/bin/sh
# shell-because: external-harness — subject is a shell harness over live GitLab state and git push options; a native wrap gains nothing
# mr_helper_test.sh — exercises scripts/mr.sh with a mocked `curl` (test/fixtures/mr_mock_curl.sh) plus
# throwaway local git repos: a server repo for the ancestry and merge-result checks, and a bare remote that
# records the push options it receives. Never touches GitLab. POSIX sh, Linux and macOS.
#
# Run by test/pr_helper_test.sh (the PR/MR helper gate); also: sh test/mr_helper_test.sh

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
: "${MR:=$ROOT/scripts/mr.sh}"                # MR=<copy> runs the suite against another script (mutant rows)
MOCK="$ROOT/test/fixtures/mr_mock_curl.sh"
[ -f "$MR" ] || { echo "FAIL: $MR missing" >&2; exit 1; }
[ -f "$MOCK" ] || { echo "FAIL: $MOCK missing" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mr-helper-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

MD="$WORK/mock"
MR_CURL="$MOCK"; MR_API="http://mock/api"; MR_MOCK_DIR="$MD"; MR_MOCK_LOG="$WORK/curl.log"
MR_RAW_BASE="http://mock/raw"; GL_PROJECT="acme/widget"; PUSH_OPT_LOG="$WORK/push-options.txt"
export MR_CURL MR_API MR_MOCK_DIR MR_MOCK_LOG MR_RAW_BASE GL_PROJECT PUSH_OPT_LOG
unset GITLAB_TOKEN_FILE MR_REMOTE GL_HOST MR_GIT_URL MR_MOCK_GIT

pass=0
fail=0

git_quiet() { git -c user.email=t@t -c user.name=t -c init.defaultBranch=main "$@"; }

# ---- throwaway git repos ----------------------------------------------------
# server: main contains a merge commit M whose second parent is HEAD_SHA; STRAY is NOT on main.
SERVER="$WORK/server"
git_quiet init -q "$SERVER"
(
  cd "$SERVER" || exit 1
  echo a > f; git add f; git_quiet commit -qm base
  git branch -q -M main
  git checkout -q -b topic; echo b >> f; git_quiet commit -qam head
  git checkout -q main; git_quiet merge -q --no-ff topic -m "merge topic"
  git checkout -q -b stray HEAD~1; echo c >> f; git_quiet commit -qam stray
  git checkout -q main
  git config uploadpack.allowAnySHA1InWant true
) || { echo "FAIL: could not build the server repo" >&2; exit 1; }
MERGE_SHA="$(git -C "$SERVER" rev-parse main)"
HEAD_SHA="$(git -C "$SERVER" rev-parse "main^2")"
STRAY_SHA="$(git -C "$SERVER" rev-parse stray)"
MR_GIT_URL="$SERVER"; export MR_GIT_URL
MR_MOCK_GIT="$SERVER"; export MR_MOCK_GIT   # the mock answers the API's merge_base from this repo

MERGE_P1="$(git -C "$SERVER" rev-parse "main^1")"

CLONE="$WORK/clone"                       # the cwd mr.sh runs in (a repo, for git fetch)
git_quiet init -q "$CLONE"
FULL="$WORK/full"                         # a complete clone of $SERVER: mr.sh must leave it complete
SHAL="$WORK/shallow"                      # a depth-1 clone of $SERVER: mr.sh may deepen it only as far as land needs

A=1111111111111111111111111111111111111111
B=2222222222222222222222222222222222222222

# ---- mock-response writers ---------------------------------------------------
reset_mock() { rm -rf "$MD"; mkdir -p "$MD"; : > "$MR_MOCK_LOG"; : > "$PUSH_OPT_LOG"; }

# put_mr SEQ STATE SHA [STATUS] [CONFLICT] [DRAFT] [ARMED] [MERGE_SHA]
put_mr() {
  s="$1"; st="$2"; sha="$3"; ds="${4:-mergeable}"; cf="${5:-false}"; dr="${6:-false}"; ar="${7:-false}"; ms="${8:-}"
  if [ -n "$ms" ]; then ms="\"$ms\""; else ms=null; fi
  printf '{"state":"%s","sha":"%s","detailed_merge_status":"%s","has_conflicts":%s,"draft":%s,"merge_when_pipeline_succeeds":%s,"merge_commit_sha":%s}' \
    "$st" "$sha" "$ds" "$cf" "$dr" "$ar" "$ms" > "$MD/_merge_requests_7.$s"
}
# put_pl SEQ ID STATUS SHA REF
put_pl() { printf '[{"id":%s,"status":"%s","sha":"%s","ref":"%s"}]' "$2" "$3" "$4" "$5" > "$MD/_merge_requests_7_pipelines.$1"; }
put_pl_none() { printf '[]' > "$MD/_merge_requests_7_pipelines.$1"; }
# put_commit SHA PARENT1 PARENT2: the API's answer for the merge commit of a merged-results or train pipeline
put_commit() { printf '{"id":"%s","parent_ids":["%s","%s"]}' "$1" "$2" "$3" > "$MD/_repository_commits_$1.1"; }

# fresh_full: a new complete clone in $FULL; full_stays_complete NAME: mr.sh left it complete.
# fresh_shallow: a new depth-1 clone in $SHAL; shallow_unchanged / shallow_deepened NAME: what mr.sh did to it.
fresh_full() { rm -rf "$FULL"; git_quiet clone -q "$SERVER" "$FULL" 2>/dev/null; }
fresh_shallow() { rm -rf "$SHAL"; git_quiet clone -q --depth=1 "file://$SERVER" "$SHAL" 2>/dev/null; shallow_before="$(cat "$SHAL/.git/shallow")"; }
full_stays_complete() {
  if [ "$(git -C "$FULL" rev-parse --is-shallow-repository)" = false ]; then pass=$((pass + 1))
  else fail=$((fail + 1)); echo "FAIL: $1 — mr.sh made the caller's complete clone shallow" >&2; fi
}
shallow_unchanged() {
  if [ "$(cat "$SHAL/.git/shallow" 2>/dev/null)" = "$shallow_before" ]; then pass=$((pass + 1))
  else fail=$((fail + 1)); echo "FAIL: $1 — mr.sh changed the depth-1 clone's .git/shallow" >&2; fi
}
# api_read NAME yes|no: whether the last mr.sh run read the merge base through the API (yes) or decided with git (no)
api_read() {
  if grep -qF '/repository/merge_base' "$MR_MOCK_LOG"; then got=yes; else got=no; fi
  if [ "$got" = "$2" ]; then pass=$((pass + 1))
  else fail=$((fail + 1)); echo "FAIL: $1 — merge_base API read: got $got, want $2" >&2; fi
}

# check NAME EXPECT_EXIT NEEDLE ARGS...   (NEEDLE '' = none; fixed-string match on stdout+stderr)
# runs in $RUNDIR (default $CLONE)
RUNDIR="$CLONE"
check() {
  name="$1"; want="$2"; needle="$3"; shift 3
  out="$(cd "$RUNDIR" && sh "$MR" "$@" 2>"$WORK/err")"; rc=$?
  all="$out
$(cat "$WORK/err")"
  if [ "$rc" -ne "$want" ]; then
    fail=$((fail + 1))
    echo "FAIL: $name — expected exit $want, got $rc" >&2
    echo "  out: $out" >&2; echo "  err: $(cat "$WORK/err")" >&2
  elif [ -n "$needle" ] && ! printf '%s' "$all" | grep -qF -- "$needle"; then
    fail=$((fail + 1))
    echo "FAIL: $name — output lacks: $needle" >&2
    echo "  out: $out" >&2
  else
    pass=$((pass + 1))
  fi
}

# denies NAME NEEDLE ARGS...   (exit status ignored; the needle must NOT appear)
denies() {
  name="$1"; needle="$2"; shift 2
  out="$(cd "$CLONE" && sh "$MR" "$@" 2>&1)"
  if printf '%s' "$out" | grep -qF -- "$needle"; then
    fail=$((fail + 1)); echo "FAIL: $name — output must not contain: $needle" >&2; echo "  out: $out" >&2
  else
    pass=$((pass + 1))
  fi
}

W="--interval 0"

# ============================================================ watch: every verdict
reset_mock; put_mr 1 opened "$A"; put_pl 1 501 success "$A" refs/merge-requests/7/head
check "watch GREEN" 0 "verdict: GREEN" watch --iid 7 $W

reset_mock; put_mr 1 opened "$A"; put_pl 1 501 running "$A" refs/merge-requests/7/head; put_pl 2 501 success "$A" refs/merge-requests/7/head
check "watch waits through running, then GREEN" 0 "verdict: GREEN" watch --iid 7 $W
[ "$(grep -c 'merge_requests/7 *$' "$MR_MOCK_LOG")" -ge 2 ] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: watch did not poll more than once" >&2; }

reset_mock; put_mr 1 opened "$A"; put_pl 1 501 failed "$A" refs/merge-requests/7/head
printf '[{"id":11,"name":"gates: [gates_2]","allow_failure":false},{"id":12,"name":"nightly-fuzz","allow_failure":true}]' \
  > "$MD/_pipelines_501_jobs_scope_failed_per_page_100.1"
check "watch RED names the failed job" 1 "failed job: gates: [gates_2] (#11)" watch --iid 7 $W
denies "RED hides allow_failure jobs" "nightly-fuzz" watch --iid 7 $W

reset_mock; put_mr 1 opened "$A"; put_pl 1 502 failed "$A" refs/merge-requests/7/train
printf '[]' > "$MD/_pipelines_502_jobs_scope_failed_per_page_100.1"
check "watch QUEUE_FAILED for a failed train pipeline" 3 "verdict: QUEUE_FAILED" watch --iid 7 $W

reset_mock; put_mr 1 opened "$A"; put_pl 1 503 canceled "$A" refs/merge-requests/7/head
check "cancelled branch pipeline is RED (infra)" 1 "cancelled" watch --iid 7 $W

reset_mock; put_mr 1 opened "$A"; put_pl 1 504 canceled "$A" refs/merge-requests/7/train; put_pl 2 505 running "$A" refs/merge-requests/7/train
check "cancelled train pipeline is a restart, not RED" 7 "verdict: TIMEOUT" watch --iid 7 $W --timeout 0

reset_mock; put_mr 1 opened "$A" conflict true; put_pl 1 501 running "$A" refs/merge-requests/7/head
check "CONFLICT on two reads in a row" 2 "verdict: CONFLICT" watch --iid 7 $W
reset_mock; put_mr 1 opened "$A" conflict true; put_mr 2 opened "$A" mergeable false; put_pl 1 501 success "$A" refs/merge-requests/7/head
check "a single conflicting read is not CONFLICT" 0 "verdict: GREEN" watch --iid 7 $W

reset_mock; put_mr 1 opened "$A"; put_mr 2 opened "$B"; put_pl 1 501 running "$A" refs/merge-requests/7/head
check "HEAD_MOVED when the head changes mid-wait" 4 "verdict: HEAD_MOVED" watch --iid 7 $W
reset_mock; put_mr 1 opened "$B"; put_pl 1 501 success "$B" refs/merge-requests/7/head
check "HEAD_MOVED when --sha does not match" 4 "verdict: HEAD_MOVED" watch --iid 7 $W --sha "$A"

reset_mock; put_mr 1 closed "$A"; put_pl 1 501 success "$A" refs/merge-requests/7/head
check "CLOSED" 5 "verdict: CLOSED" watch --iid 7 $W
reset_mock; put_mr 1 merged "$A" not_open false false true "$MERGE_SHA"; put_pl 1 501 success "$A" refs/merge-requests/7/head
check "watch on a merged MR is MERGED" 0 "verdict: MERGED" watch --iid 7 $W

reset_mock; put_mr 1 opened "$A"; put_pl_none 1
check "STUCK with no pipeline past the grace" 6 "verdict: STUCK" watch --iid 7 $W --no-pipeline-grace -1
reset_mock; put_mr 1 opened "$A"; put_pl 1 501 manual "$A" refs/merge-requests/7/head
check "STUCK on a manual-only pipeline" 6 "play the manual job" watch --iid 7 $W

reset_mock; put_mr 1 opened "$A"; put_pl 1 501 running "$A" refs/merge-requests/7/head
check "TIMEOUT with --timeout 0 reports the state" 7 "pipeline=501 running" watch --iid 7 --timeout 0
check "status is a one-shot read" 7 "verdict: TIMEOUT" status --iid 7

reset_mock
check "ERROR after ten failed reads" 9 "verdict: ERROR" watch --iid 7 $W

# A pipeline from an OLDER head must never read as green for the new one.
reset_mock; put_mr 1 opened "$B"; put_pl 1 500 success "$A" refs/merge-requests/7/head; put_pl 2 501 success "$B" refs/merge-requests/7/head
check "stale branch pipeline is skipped until the fresh one exists" 0 "pipeline 501" watch --iid 7 $W --no-pipeline-grace 999

# ============================================================ merged-results pipelines
reset_mock; put_mr 1 opened "$HEAD_SHA"; put_pl 1 601 success "$MERGE_SHA" refs/merge-requests/7/merge; put_commit "$MERGE_SHA" "$MERGE_P1" "$HEAD_SHA"
check "merged-results pipeline verified by the merge commit's 2nd parent" 0 "verdict: GREEN" watch --iid 7 $W
reset_mock; put_mr 1 opened "$STRAY_SHA"; put_pl 1 601 success "$MERGE_SHA" refs/merge-requests/7/merge; put_commit "$MERGE_SHA" "$MERGE_P1" "$HEAD_SHA"
check "merged-results pipeline for another head is not green" 7 "verdict: TIMEOUT" watch --iid 7 --timeout 0

# The merge commit is read through the API, never fetched: a depth fetch into the caller's complete
# clone makes it shallow at the commit's parents. Every row runs in a fresh complete clone and again in a
# fresh depth-1 clone of $SERVER, whose .git/shallow must not move on a watch.

# clone_row KIND: a fresh clone of that kind, the cwd of the next `check`, and an empty mock
clone_row() { "fresh_$1"; if [ "$1" = full ]; then RUNDIR="$FULL"; else RUNDIR="$SHAL"; fi; reset_mock; }
# clone_intact KIND NAME: mr.sh left a watch's clone as it was
clone_intact() { if [ "$1" = full ]; then full_stays_complete "$2"; else shallow_unchanged "$2"; fi; }
# merged_results_row KIND HEAD [PARENT2]: an opened MR at HEAD whose newest pipeline runs on $MERGE_SHA, and
# (with PARENT2) the API's answer for that merge commit
merged_results_row() {
  clone_row "$1"; put_mr 1 opened "$2"; put_pl 1 601 success "$MERGE_SHA" refs/merge-requests/7/merge
  [ -z "${3:-}" ] || put_commit "$MERGE_SHA" "$MERGE_P1" "$3"
}
# train_row KIND: an armed MR whose train pipeline runs on a merge commit with $HEAD_SHA as 2nd parent
train_row() {
  clone_row "$1"; put_mr 1 opened "$HEAD_SHA" mergeable false false true
  put_pl 1 701 success "$MERGE_SHA" refs/merge-requests/7/train; put_commit "$MERGE_SHA" "$MERGE_P1" "$HEAD_SHA"
}

for kind in full shallow; do
  merged_results_row "$kind" "$HEAD_SHA" "$HEAD_SHA"
  check "$kind clone: merged-results pipeline whose 2nd parent is the head is GREEN" 0 "verdict: GREEN" watch --iid 7 $W
  clone_intact "$kind" "$kind merged-results GREEN"
  merged_results_row "$kind" "$HEAD_SHA" "$STRAY_SHA"
  check "$kind clone: merged-results pipeline whose 2nd parent differs is not green" 7 "verdict: TIMEOUT" watch --iid 7 --timeout 0
  clone_intact "$kind" "$kind merged-results other head"
  merged_results_row "$kind" "$HEAD_SHA"
  check "$kind clone: an unreadable merge commit is not green on one read" 7 "verdict: TIMEOUT" watch --iid 7 --timeout 0
  check "$kind clone: an unreadable merge commit is green on the same pipeline twice" 0 "verdict: GREEN" watch --iid 7 $W
  clone_intact "$kind" "$kind merged-results cannot tell"
  merged_results_row "$kind" "$HEAD_SHA"
  printf '{"id":"%s","parent_ids":["%s"]}' "$MERGE_SHA" "$HEAD_SHA" > "$MD/_repository_commits_$MERGE_SHA.1"
  check "$kind clone: a commit with one parent cannot be told, not green on one read" 7 "verdict: TIMEOUT" watch --iid 7 --timeout 0
  train_row "$kind"
  check "$kind clone: a train pipeline for the head is GREEN" 0 "verdict: GREEN" watch --iid 7 $W
  clone_intact "$kind" "$kind train watch"
  clone_row "$kind"
  check "$kind clone: a whole-API outage is ERROR" 9 "verdict: ERROR" watch --iid 7 $W
  clone_intact "$kind" "$kind API outage"
  train_row "$kind"; put_mr 2 merged "$HEAD_SHA" not_open false false true "$MERGE_SHA"
  check "$kind clone: land through a train pipeline reaches MERGED" 0 "is an ancestor of main" land --iid 7 $W
  if [ "$kind" = full ]; then full_stays_complete "land train"; else shallow_unchanged "land train"; fi
  # a complete clone that holds the head decides with git; a depth-1 clone that never had it uses the API
  if [ "$kind" = full ]; then api_read "full clone holding the head: git decides" no; else api_read "depth-1 clone: the API decides" yes; fi
done
# a head that never reached main is still NOT_ON_MAIN from a depth-1 clone
clone_row shallow; put_mr 1 merged "$STRAY_SHA" not_open false false true "$MERGE_SHA"; put_pl 1 701 success "$MERGE_SHA" refs/merge-requests/7/train
check "shallow clone: land NOT_ON_MAIN when the head did not land" 8 "verdict: NOT_ON_MAIN" land --iid 7 $W
shallow_unchanged "shallow NOT_ON_MAIN"
api_read "shallow NOT_ON_MAIN: the API decides" yes
# a complete clone holding a head that is not on main: git says no, with no API read
clone_row full; put_mr 1 merged "$STRAY_SHA" not_open false false true "$MERGE_SHA"; put_pl 1 701 success "$MERGE_SHA" refs/merge-requests/7/train
check "full clone holding the head: land NOT_ON_MAIN when the head did not land" 8 "verdict: NOT_ON_MAIN" land --iid 7 $W
full_stays_complete "full NOT_ON_MAIN"
api_read "full clone holding a stray head: git decides" no
# a complete clone that lacks the head (a single-branch clone of main never saw the stray branch): the API decides
fresh_full_main_only() { rm -rf "$FULL"; git_quiet clone -q --single-branch --branch main "file://$SERVER" "$FULL" 2>/dev/null; }
fresh_full_main_only; RUNDIR="$FULL"; reset_mock
put_mr 1 merged "$STRAY_SHA" not_open false false true "$MERGE_SHA"; put_pl 1 701 success "$MERGE_SHA" refs/merge-requests/7/train
check "full clone lacking the head: land NOT_ON_MAIN through the API" 8 "verdict: NOT_ON_MAIN" land --iid 7 $W
full_stays_complete "full lacking head NOT_ON_MAIN"
api_read "full clone lacking the head: the API decides" yes
rm -rf "$FULL"; git_quiet init -q "$FULL"; RUNDIR="$FULL"; reset_mock
put_mr 1 merged "$HEAD_SHA" not_open false false true "$MERGE_SHA"; put_pl 1 701 success "$MERGE_SHA" refs/merge-requests/7/train
check "complete clone lacking the head: land MERGED through the API" 0 "is an ancestor of main" land --iid 7 $W
full_stays_complete "full lacking head MERGED"
api_read "complete clone lacking the head, MERGED: the API decides" yes
RUNDIR="$CLONE"

# ============================================================ land: a head far below main's tip, and a failed lookup
# LONG: main has 700 commits above the merge of LONG_HEAD (so the head is ~700 below the tip), plus a stray
# branch that is not on main. A caller's shallow clone must come out exactly as it went in.
LONG="$WORK/long"
git_quiet init -q "$LONG"
awk 'function commit(ref, mark, msg, from, merge) {
       print "commit " ref; print "mark :" mark
       print "committer t <t@t> " (1700000000 + mark) " +0000"
       print "data " (length(msg) + 1); print msg
       if (from != "") print "from :" from
       if (merge != "") print "merge :" merge
       print ""
     }
     BEGIN {
       for (i = 1; i <= 10; i++) commit("refs/heads/main", i, "c" i, (i > 1) ? i - 1 : "")
       commit("refs/heads/topic", 11, "head", 10)
       commit("refs/heads/main", 12, "merge", 10, 11)
       commit("refs/heads/stray", 13, "stray", 10)
       for (i = 1; i <= 700; i++) commit("refs/heads/main", 13 + i, "a" i, (i == 1) ? 12 : 12 + i)
     }' > "$WORK/long.stream"
git -C "$LONG" fast-import --quiet < "$WORK/long.stream" || { echo "FAIL: could not build the long history" >&2; exit 1; }
LONG_MERGE="$(git -C "$LONG" rev-parse main~700)"
LONG_HEAD="$(git -C "$LONG" rev-parse topic)"
LONG_STRAY="$(git -C "$LONG" rev-parse stray)"
[ "$(git -C "$LONG" rev-parse "$LONG_MERGE^2")" = "$LONG_HEAD" ] && [ "$(git -C "$LONG" rev-list --count main)" -eq 712 ] \
  || { echo "FAIL: the long history is not the expected shape" >&2; exit 1; }
LCL="$WORK/lclone"
# long_clone DEPTH: a depth-DEPTH clone of LONG with a local branch `work` one commit above its tip
long_clone() {
  rm -rf "$LCL"; git_quiet clone -q --depth="$1" "file://$LONG" "$LCL" 2>/dev/null
  (cd "$LCL" && git_quiet checkout -q -b work && echo w > w && git add w && git_quiet commit -qm wip)
  lshallow="$(cat "$LCL/.git/shallow")"
}
# long_clone_same NAME VISIBLE: .git/shallow is byte-identical and `work` still sees VISIBLE commits
long_clone_same() {
  if [ "$(cat "$LCL/.git/shallow" 2>/dev/null)" = "$lshallow" ] && [ "$(git -C "$LCL" rev-list --count work)" -eq "$2" ]; then pass=$((pass + 1))
  else fail=$((fail + 1)); echo "FAIL: $1 — the caller's shallow clone changed (visible $(git -C "$LCL" rev-list --count work), want $2)" >&2; fi
}
# long_land HEAD: a merged MR with that head, run in $LCL, the mock answering merge_base from $LONG
long_land() {
  RUNDIR="$LCL"; reset_mock; MR_MOCK_GIT="$LONG"; MR_GIT_URL="$LONG"; export MR_MOCK_GIT MR_GIT_URL
  put_mr 1 merged "$1" not_open false false true "$LONG_MERGE"; put_pl 1 701 success "$LONG_MERGE" refs/merge-requests/7/train
}
long_clone 40; long_land "$LONG_HEAD"
check "depth-40 clone, head ~700 below main's tip: land MERGED" 0 "is an ancestor of main" land --iid 7 $W
long_clone_same "depth-40 clone after MERGED" 41
api_read "depth-40 clone: the API decides" yes
long_clone 600; long_land "$LONG_STRAY"
check "depth-600 clone, head not on main: land NOT_ON_MAIN" 8 "verdict: NOT_ON_MAIN" land --iid 7 $W
long_clone_same "depth-600 clone after NOT_ON_MAIN" 601
api_read "depth-600 clone: the API decides" yes
# the lookup fails: an HTTP error (the mock holds no answer) and a body that is not JSON, never NOT_ON_MAIN
MBKEY() { printf '_repository_merge_base_refs_5B_5D_%s_refs_5B_5D_main' "$1"; }
long_clone 40; long_land "$LONG_HEAD"; MR_MOCK_GIT=""
check "shallow clone, merge-base lookup is an HTTP error: ERROR" 9 "verdict: ERROR" land --iid 7 $W
long_clone_same "shallow clone after a failed lookup" 41
long_clone 40; long_land "$LONG_HEAD"; MR_MOCK_GIT=""; printf '<html>not json</html>' > "$MD/$(MBKEY "$LONG_HEAD").1"
check "shallow clone, merge-base body is not JSON: ERROR" 9 "verdict: ERROR" land --iid 7 $W
long_clone_same "shallow clone after a non-JSON lookup" 41
long_clone 40; long_land "$LONG_HEAD"; MR_MOCK_GIT=""; printf '{"message":"no id"}' > "$MD/$(MBKEY "$LONG_HEAD").1"
check "shallow clone, merge-base answer has no id: ERROR" 9 "verdict: ERROR" land --iid 7 $W
long_clone 40; long_land "$LONG_HEAD"
check "shallow clone, abbreviated upper-case --sha: land MERGED" 0 "is an ancestor of main" land --iid 7 $W --sha "$(printf '%s' "$LONG_HEAD" | cut -c1-12 | tr 'a-f' 'A-F')"
long_clone 40; long_land ""; MR_MOCK_GIT=""
check "shallow clone, no head and a failed lookup: ERROR, never MERGED" 9 "verdict: ERROR" land --iid 7 $W
fresh_full_main_only; long_land "$STRAY_SHA"; RUNDIR="$FULL"; MR_MOCK_GIT=""; MR_GIT_URL="$SERVER"
check "complete clone lacking the head, lookup is an HTTP error: ERROR" 9 "verdict: ERROR" land --iid 7 $W
full_stays_complete "full lacking head, failed lookup"
fresh_full_main_only; long_land "$STRAY_SHA"; RUNDIR="$FULL"; MR_MOCK_GIT=""; MR_GIT_URL="$SERVER"; printf '<html>not json</html>' > "$MD/$(MBKEY "$STRAY_SHA").1"
check "complete clone lacking the head, merge-base body is not JSON: ERROR" 9 "verdict: ERROR" land --iid 7 $W
full_stays_complete "full lacking head, non-JSON lookup"
MR_MOCK_GIT="$SERVER"; MR_GIT_URL="$SERVER"; export MR_MOCK_GIT MR_GIT_URL
RUNDIR="$CLONE"

# ============================================================ arch_ratchet.sh: have/ensure
# ensure() makes a commit present before the ratchet reads it; a depth fetch into a complete clone would
# make it shallow. The two functions are extracted by text, so a change there moves these rows.
ARCH_SH="${ARCH_SH:-$ROOT/test/arch_ratchet.sh}"
ENS="$WORK/ensure"; mkdir -p "$ENS/shim"
sed -n '/^have() /p; /^ensure() {/,/^}/p' "$ARCH_SH" > "$ENS/fns.sh"
REAL_GIT="$(command -v git)"
printf '#!/bin/sh\necho "git $*" >> %s/git.log\nexec %s "$@"\n' "$ENS" "$REAL_GIT" > "$ENS/shim/git"; chmod +x "$ENS/shim/git"
git_quiet init -q "$ENS/origin"
git_quiet -C "$ENS/origin" commit -q --allow-empty -m c1
git_quiet -C "$ENS/origin" commit -q --allow-empty -m c2
git -C "$ENS/origin" config uploadpack.allowAnySHA1InWant true
git_quiet clone -q "file://$ENS/origin" "$ENS/full" 2>/dev/null
git_quiet clone -q --depth=1 "file://$ENS/origin" "$ENS/shallow" 2>/dev/null
git -C "$ENS/origin" checkout -q -b side
git_quiet -C "$ENS/origin" commit -q --allow-empty -m side1
ABSENT="$(git -C "$ENS/origin" rev-parse HEAD)"
# ensure_in KIND: run ensure $ABSENT in that clone with git logged; the fetch argv lands in $ENS/fetch.log
ensure_in() {
  : > "$ENS/git.log"
  (cd "$ENS/$1" && PATH="$ENS/shim:$PATH" && . "$ENS/fns.sh" && ensure "$ABSENT"); ens_rc=$?
  grep ' fetch ' "$ENS/git.log" > "$ENS/fetch.log"
}
ensure_in full
[ "$ens_rc" -eq 0 ] && grep -qxF "git fetch --no-tags origin $ABSENT" "$ENS/fetch.log" && ! grep -qF -- --depth "$ENS/fetch.log" \
  && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: ensure in a complete clone must fetch with no --depth: $(cat "$ENS/fetch.log")" >&2; }
[ "$(git -C "$ENS/full" rev-parse --is-shallow-repository)" = false ] && pass=$((pass + 1)) \
  || { fail=$((fail + 1)); echo "FAIL: ensure made a complete clone shallow" >&2; }
ensure_in shallow
[ "$ens_rc" -eq 0 ] && grep -qxF "git fetch --no-tags --depth=1 origin $ABSENT" "$ENS/fetch.log" \
  && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: ensure in a depth-1 clone must fetch --depth=1: $(cat "$ENS/fetch.log")" >&2; }
[ "$(git -C "$ENS/shallow" rev-parse --is-shallow-repository)" = true ] && pass=$((pass + 1)) \
  || { fail=$((fail + 1)); echo "FAIL: ensure on a depth-1 clone must leave it shallow" >&2; }
ensure_in shallow
[ "$ens_rc" -eq 0 ] && [ ! -s "$ENS/fetch.log" ] && pass=$((pass + 1)) \
  || { fail=$((fail + 1)); echo "FAIL: ensure fetched a commit the clone already has: $(cat "$ENS/fetch.log")" >&2; }

# Check B on a closure golden: a rise lists one trailer per added row, naming it, and an unedited one is refused.
AR="$WORK/ratchet"
git_quiet init -q "$AR"
mkdir -p "$AR/compiler/types" "$AR/test/arch_goldens"
printf 'x = 1\n' > "$AR/compiler/types/typecheck.mdk"
printf 'a\n' > "$AR/test/arch_goldens/closure.m.golden"
git_quiet -C "$AR" add -A && git_quiet -C "$AR" commit -q -m base
AR_BASE="$(git -C "$AR" rev-parse HEAD)"
printf 'a\nb\nc\n' > "$AR/test/arch_goldens/closure.m.golden"
# ratchet_says MESSAGE WANT_RC WANT_LINES: commit the two added rows with that message; the FAIL's trailer lines
ratchet_says() {
  git_quiet -C "$AR" reset -q --soft "$AR_BASE"
  git_quiet -C "$AR" add -A && git_quiet -C "$AR" commit -q -m "$1"
  ar_out="$(env -u GITHUB_EVENT_NAME ARCH_RATCHET_BASE="$AR_BASE" sh "$ARCH_SH" "$AR" 2>&1)"; ar_rc=$?
  ar_lines="$(printf '%s\n' "$ar_out" | sed -n 's/^    \(Arch-Pin-Raise: .*\)$/\1/p')"
  if [ "$ar_rc" -eq "$2" ] && [ "$ar_lines" = "$3" ]; then pass=$((pass + 1)); else
    fail=$((fail + 1)); printf 'FAIL: arch_ratchet on "%s" (exit %s, want %s):\n%s\n' "$1" "$ar_rc" "$2" "$ar_out" >&2; fi
}
AR_WANT='Arch-Pin-Raise: closure.m.golden: <why it now reaches b>
Arch-Pin-Raise: closure.m.golden: <why it now reaches c>'
ratchet_says "no trailer" 1 "$AR_WANT"
ratchet_says "$AR_WANT" 1 "$AR_WANT"
ratchet_says "Arch-Pin-Raise: closure.m.golden: b holds the table" 1 "$AR_WANT"
ratchet_says "Arch-Pin-Raise: closure.m.golden: b holds the table
Arch-Pin-Raise: closure.m.golden: b imports c" 0 ""

# ============================================================ land
reset_mock; put_mr 1 merged "$HEAD_SHA" not_open false false true "$MERGE_SHA"; put_pl 1 701 success "$MERGE_SHA" refs/merge-requests/7/train
check "land MERGED when the head is on main" 0 "is an ancestor of main" land --iid 7 $W
reset_mock; put_mr 1 merged "$STRAY_SHA" not_open false false true "$MERGE_SHA"; put_pl 1 701 success "$MERGE_SHA" refs/merge-requests/7/train
check "land NOT_ON_MAIN when the head did not land" 8 "verdict: NOT_ON_MAIN" land --iid 7 $W

reset_mock; put_mr 1 opened "$A" mergeable false true false; put_pl 1 501 success "$A" refs/merge-requests/7/head
check "land STUCK on a draft" 6 "draft" land --iid 7 $W

reset_mock; put_mr 1 opened "$A" mergeable false false false; put_pl 1 501 success "$A" refs/merge-requests/7/head
check "land STUCK when green but unarmed and no token" 6 "not on the merge train" land --iid 7 $W

reset_mock; put_mr 1 opened "$HEAD_SHA" mergeable false false false; put_mr 2 merged "$HEAD_SHA" not_open false false true "$MERGE_SHA"
put_pl 1 501 success "$HEAD_SHA" refs/merge-requests/7/head; printf '{}' > "$MD/_merge_requests_7_merge.1"
printf 'SECRET-TOKEN-VALUE\n' > "$WORK/tok"; chmod 600 "$WORK/tok"
GITLAB_TOKEN_FILE="$WORK/tok"; export GITLAB_TOKEN_FILE
check "land arms via the API when a token file is set, then MERGED" 0 "verdict: MERGED" land --iid 7 $W
unset GITLAB_TOKEN_FILE
grep -qF -- '-X PUT' "$MR_MOCK_LOG" && grep -qF 'auto_merge=true' "$MR_MOCK_LOG" && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: land did not send the arming PUT" >&2; }
if grep -qF 'SECRET-TOKEN-VALUE' "$MR_MOCK_LOG"; then fail=$((fail + 1)); echo "FAIL: the token appeared in a curl argv" >&2; else pass=$((pass + 1)); fi
grep -qF -- '-H @' "$MR_MOCK_LOG" && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: the token was not passed as a header file" >&2; }

# armed through push options but only a merged-results pipeline (no train car): no token -> STUCK, token -> put on the train
reset_mock; put_mr 1 opened "$HEAD_SHA" mergeable false false true; put_pl 1 801 success "$MERGE_SHA" refs/merge-requests/7/merge
check "land STUCK when armed but still on the merged-results pipeline and no token" 6 "not on the merge train" land --iid 7 $W
reset_mock; put_mr 1 opened "$HEAD_SHA" mergeable false false true; put_mr 2 merged "$HEAD_SHA" not_open false false true "$MERGE_SHA"
put_pl 1 801 success "$MERGE_SHA" refs/merge-requests/7/merge; printf '{}' > "$MD/_merge_requests_7_merge.1"
GITLAB_TOKEN_FILE="$WORK/tok"; export GITLAB_TOKEN_FILE
check "land puts an armed MR with no train car on the train via the API, then MERGED" 0 "verdict: MERGED" land --iid 7 $W
unset GITLAB_TOKEN_FILE
grep -qF 'auto_merge=true' "$MR_MOCK_LOG" && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: land did not send the train PUT for an armed MR" >&2; }

reset_mock; put_mr 1 opened "$A"; put_pl 1 501 success "$A" refs/merge-requests/7/head
GITLAB_TOKEN_FILE="$WORK/missing"; export GITLAB_TOKEN_FILE
check "an unreadable token file is a hard error" 1 "not readable" status --iid 7
unset GITLAB_TOKEN_FILE

# ============================================================ argument handling and project derivation
check "watch without --iid" 9 "numeric MR number" watch
check "non-numeric --iid" 9 "numeric MR number" watch --iid abc
check "unknown subcommand prints usage" 64 "Usage:" frobnicate

reset_mock; put_mr 1 opened "$A"; put_pl 1 501 success "$A" refs/merge-requests/7/head
(
  cd "$CLONE" && git remote add gitlab git@gitlab.com:acme/widget.git
  GL_PROJECT="" MR_API="" env -u MR_API -u GL_PROJECT MR_CURL="$MOCK" sh "$MR" status --iid 7 >/dev/null 2>&1
)
grep -qF 'https://gitlab.com/api/v4/projects/acme%2Fwidget/merge_requests/7' "$MR_MOCK_LOG" && pass=$((pass + 1)) \
  || { fail=$((fail + 1)); echo "FAIL: the project was not derived from the gitlab remote" >&2; cat "$MR_MOCK_LOG" >&2; }

# ============================================================ jobs and log
reset_mock
printf '[{"id":1,"name":"build","status":"success","duration":10.2,"allow_failure":false},{"id":2,"name":"gates","status":"failed","duration":99,"allow_failure":false},{"id":3,"name":"detect","status":"failed","duration":3,"allow_failure":true}]' \
  > "$MD/_pipelines_800_jobs_per_page_100.1"
out="$(cd "$CLONE" && sh "$MR" jobs --pipeline 800)"
first="$(printf '%s\n' "$out" | head -1)"
case "$first" in failed*) pass=$((pass + 1)) ;; *) fail=$((fail + 1)); echo "FAIL: jobs must list failed first; got: $first" >&2 ;; esac
printf '%s' "$out" | grep -qF 'detect  #3 allow_failure' && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: jobs must flag allow_failure: $out" >&2; }
check "jobs rejects a non-numeric pipeline" 1 "numeric id" jobs --pipeline x

reset_mock
ESC="$(printf '\033')"
{
  printf '2026-11-23T19:39:12.107480Z 01O %s[0;32mhello%s[0m\n' "$ESC" "$ESC"
  printf '2026-11-23T19:39:13.000000Z 01E FAIL something broke\n'
  printf '2026-11-23T19:39:14.000000Z 01O+section_start:1:x\n'
  printf '2026-11-23T19:39:15.000000Z 01O last line\n'
} > "$MD/_raw_55_raw.1"
out="$(cd "$CLONE" && sh "$MR" log --job 55)"
[ "$(printf '%s\n' "$out" | head -1)" = "hello" ] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: log must strip colour and the timestamp prefix; got: $(printf '%s' "$out" | head -1)" >&2; }
[ "$(cd "$CLONE" && sh "$MR" log --job 55 --grep FAIL)" = "FAIL something broke" ] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: log --grep" >&2; }
[ "$(cd "$CLONE" && sh "$MR" log --job 55 --tail 1)" = "last line" ] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: log --tail" >&2; }

# ============================================================ open: real git push options
BARE="$WORK/remote.git"
git_quiet init -q --bare "$BARE"
git -C "$BARE" config receive.advertisePushOptions true
cat > "$BARE/hooks/post-receive" <<'HOOK'
#!/bin/sh
i=0
while [ "$i" -lt "${GIT_PUSH_OPTION_COUNT:-0}" ]; do
  eval "o=\$GIT_PUSH_OPTION_$i"
  printf '%s\n' "$o" >> "$PUSH_OPT_LOG"
  i=$((i + 1))
done
HOOK
chmod +x "$BARE/hooks/post-receive"
OPEN="$WORK/open"
git_quiet clone -q "$BARE" "$OPEN" 2>/dev/null
(cd "$OPEN" && git checkout -q -b topic-x && echo x > x && git add x && git_quiet commit -qm x)

open_mr() { (cd "$OPEN" && sh "$MR" open --remote origin "$@" 2>&1); }

reset_mock
printf '[{"iid":9,"web_url":"https://gitlab.com/acme/widget/-/merge_requests/9","merge_when_pipeline_succeeds":true}]' \
  > "$MD/_merge_requests_source_branch_topic_x_state_opened.1"
out="$(open_mr --title 'Fix the thing' --land)"
printf '%s' "$out" | grep -qF 'mr: !9 https://gitlab.com/acme/widget/-/merge_requests/9' && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: open must print the MR url: $out" >&2; }
printf '%s' "$out" | grep -qF 'armed: true' && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: open --land must report the armed state: $out" >&2; }
for opt in merge_request.create merge_request.target=main 'merge_request.title=Fix the thing' merge_request.merge_when_pipeline_succeeds merge_request.remove_source_branch; do
  grep -qxF -- "$opt" "$PUSH_OPT_LOG" && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: the remote did not receive push option: $opt" >&2; cat "$PUSH_OPT_LOG" >&2; }
done

# without --land the arming options must NOT be sent
(cd "$OPEN" && echo y > y && git add y && git_quiet commit -qm y)
: > "$PUSH_OPT_LOG"
out="$(open_mr --title 'Plain')"
grep -qF merge_when_pipeline_succeeds "$PUSH_OPT_LOG" && { fail=$((fail + 1)); echo "FAIL: open without --land armed the MR" >&2; } || pass=$((pass + 1))

# a read-back that finds no MR is a failure, not a success
(cd "$OPEN" && echo z > z && git add z && git_quiet commit -qm z)
reset_mock; printf '[]' > "$MD/_merge_requests_source_branch_topic_x_state_opened.1"
out="$(open_mr --title 'No MR appears')"; rc=$?
printf '%s' "$out" | grep -qF 'no open MR for this branch' && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: open must fail when the read-back finds no MR: $out" >&2; }

# guard rails
(cd "$OPEN" && git checkout -q main 2>/dev/null || git checkout -q -b main)
out="$(open_mr --title 'x' --branch main)"
printf '%s' "$out" | grep -qF 'refusing to push main' && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: open must refuse to push the target branch: $out" >&2; }
out="$(open_mr --title 'x' --branch topic-x --description 'two
lines')"
printf '%s' "$out" | grep -qF 'one line' && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: a multi-line description must be refused: $out" >&2; }
out="$(open_mr --branch topic-x)"
printf '%s' "$out" | grep -qF -- '--title is required' && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: open must require --title: $out" >&2; }

echo "mr_helper_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
