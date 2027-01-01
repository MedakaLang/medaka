#!/bin/sh
# test/changelog_check_test.sh -- test/changelog_check.sh over throwaway git
# repositories: each rule reds and each exemption passes. test/pr_helper_test.sh
# runs it.
#
# shell-because: external-harness — the subject is a shell script that reads git history

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHECK="$ROOT/test/changelog_check.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/changelog-check-test.XXXXXX")" || exit 1
trap 'rm -rf "$WORK"' EXIT
pass=0
failed=0
REPO="$WORK/repo"

g() { git -C "$REPO" "$@"; }
put() { # $1 = path, $2 = text
  mkdir -p "$REPO/$(dirname "$1")"
  printf '%s\n' "$2" > "$REPO/$1"
}
commit() { g add -A; g commit -q --allow-empty -m "$1"; }

# A base commit with the changelog and some source, marked as origin/main.
(
  set -e
  git init -q -b main "$REPO"
  g config user.email t@example.invalid
  g config user.name t
  g config commit.gpgsign false
  put changes/README.md "How to write one."
  put changes/old.fixed.md "An earlier entry."
  put compiler/a.mdk "a = 1"
  commit base
  g update-ref refs/remotes/origin/main HEAD
) || { echo "changelog_check_test: FAIL: fixture repository" >&2; exit 1; }
BASE="$(g rev-parse HEAD)"

start() { g checkout -q -B topic "$BASE" && g clean -qfdx; }

# expect <name> <exit> <needle> [env assignments...]
expect() {
  name="$1"; want="$2"; needle="$3"; shift 3
  out="$(env -u GITHUB_EVENT_NAME -u GITHUB_EVENT_PATH -u PR_BASE -u PR_HEAD "$@" sh "$CHECK" "$REPO" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$want" ] && printf '%s\n' "$out" | grep -qF -e "$needle"; then
    pass=$((pass + 1))
  else
    failed=$((failed + 1))
    printf 'FAIL: changelog_check %s — want exit %s and "%s", got exit %s:\n%s\n' "$name" "$want" "$needle" "$rc" "$out" >&2
  fi
}

# ── each user-facing directory without an entry ──
for f in compiler/a.mdk stdlib/b.mdk runtime/c.c editors/d/package.json; do
  start; put "$f" "changed"; commit "change $f"
  expect "no entry for $f" 1 "no changelog entry"
done
expect "the failure names the file" 1 "    editors/d/package.json"
expect "the failure offers an entry" 1 "changes/<slug-or-PR-number>.<kind>.md"
expect "the failure offers the trailer" 1 "Changelog: none (<reason>)"

start; g rm -q compiler/a.mdk; commit "delete"
expect "a deleted source file counts" 1 "no changelog entry"

# ── entries ──
start; put compiler/a.mdk "a = 2"; put changes/12.fixed.md "Fixed a thing."; commit fix
expect "an added entry passes" 0 "1 changelog entry"
start; put compiler/a.mdk "a = 2"; put changes/old.fixed.md "A longer entry."; commit fix
expect "an edited entry passes" 0 "1 changelog entry"
for kind in breaking added changed security; do
  start; put compiler/a.mdk "a = 2"; put "changes/a-slug.$kind.md" "Words."; commit "$kind"
  expect "kind $kind" 0 "1 changelog entry"
done
start; put compiler/a.mdk "a = 2"; g rm -q changes/old.fixed.md; commit fix
expect "deleting an entry is not writing one" 1 "no changelog entry"
start; put compiler/a.mdk "a = 2"; put changes/README.md "Edited."; commit fix
expect "editing the README is not an entry" 1 "no changelog entry"

for bad in 12.fix.md fixed.md 12.fixed.txt notes/12.fixed.md "a b.fixed.md"; do
  start; put "changes/$bad" "Words."; commit bad
  expect "bad name $bad" 1 "is not named changes/<slug-or-PR-number>.<kind>.md"
done
start; put changes/12.fix.md "Words."; commit "bad
Changelog: none (still wrong)"
expect "the trailer does not excuse a bad name" 1 "is not named"
start; put changes/12.fixed.md "   "; commit empty
expect "a blank entry" 1 "changes/12.fixed.md is empty"

# ── the trailer ──
start; put compiler/a.mdk "a = 2"; commit "refactor

Changelog: none (internal refactor)"
expect "trailer passes" 0 "Changelog: none (internal refactor)"
put compiler/a.mdk "a = 3"; commit "more"
expect "a trailer anywhere in the range passes" 0 "Changelog: none (internal refactor)"
for trailer in "Changelog: none" "Changelog: none ()" "Changelog: none (<reason>)" \
  "  Changelog: none (indented)" "Changelog: nonexistent"; do
  start; put compiler/a.mdk "a = 2"; commit "x

$trailer"
  expect "not a trailer: '$trailer'" 1 "no changelog entry"
done

# ── exemptions ──
start
for f in compiler/a_test.mdk stdlib/x_test.mdk compiler/seed/s.ll compiler/entries/e.mdk \
  runtime/r.golden test/t.sh docs/d.md Makefile; do
  put "$f" "changed"
done
commit exempt
expect "exempt paths" 0 "no user-facing source changed"

start; put compiler/ARCHITECTURE.md "changed"; commit docs
expect "a Markdown file under a source folder" 0 "no user-facing source changed"

# ── events ──
start; put compiler/a.mdk "a = 2"; commit fix
head="$(g rev-parse HEAD)"
expect "pull_request grades the payload's range" 1 "no changelog entry" \
  GITHUB_EVENT_NAME=pull_request PR_BASE="$BASE" PR_HEAD="$head"
printf '{"pull_request":{"base":{"sha":"%s"},"head":{"sha":"%s"}}}\n' "$BASE" "$head" > "$WORK/event.json"
if command -v jq >/dev/null 2>&1; then
  expect "pull_request reads the payload file" 1 "no changelog entry" \
    GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH="$WORK/event.json"
fi
expect "pull_request without SHAs fails" 1 "payload SHAs are empty" GITHUB_EVENT_NAME=pull_request
expect "merge_group passes and says why" 0 "the pull request run already checked" GITHUB_EVENT_NAME=merge_group

# Commits that reach main after the branch point are not the branch's change.
start; put docs/d.md "prose"; commit docs
head="$(g rev-parse HEAD)"
g checkout -q -B moved "$BASE"; put compiler/a.mdk "a = 9"; commit "on main"
moved="$(g rev-parse HEAD)"
expect "the range starts at the merge-base" 0 "no user-facing source changed" \
  GITHUB_EVENT_NAME=pull_request PR_BASE="$moved" PR_HEAD="$head"

# ── a branch cut before the changelog ──
g checkout -q --orphan before && g rm -qrf . && g clean -qfdx
put compiler/a.mdk "a = 1"; commit old
old="$(g rev-parse HEAD)"
put compiler/a.mdk "a = 2"; commit fix
expect "no changes/README.md at the merge-base" 0 "cut before the changelog existed" \
  GITHUB_EVENT_NAME=pull_request PR_BASE="$old" PR_HEAD="$(g rev-parse HEAD)"

g update-ref -d refs/remotes/origin/main
expect "no origin/main skips" 0 "SKIP: no origin/main"

echo "changelog_check_test: $pass passed, $failed failed"
[ "$failed" -eq 0 ]
