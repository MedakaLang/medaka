#!/bin/sh
# test/changelog_check.sh -- a pull request that changes user-facing source says
# what a Medaka user will notice, or says that they will notice nothing.
#
# shell-because: trust-anchor — compares git revisions of the PR range; must not depend on the binary under test
#
# The `compiler-soundness` CI job runs it, unguarded, so a pull request that only
# touches editors/ or changes/ is graded too.
#
# It fails when either holds for BASE..HEAD:
#   1. A file added or edited under changes/ (README.md aside) is not named
#      <slug-or-PR-number>.<kind>.md, or holds no text.
#   2. A user-facing file changed, no entry file was added or edited, and no commit
#      message in the range carries `Changelog: none (<reason>)`.
# User-facing: compiler/, stdlib/, runtime/, editors/, except *.md, *_test.mdk,
# compiler/seed/, compiler/entries/ and *.golden.
# The kinds are also listed in scripts/release_notes.mdk and changes/README.md.
#
# BASE/HEAD by event:
#   pull_request  the merge-base of the payload's base and head SHAs (PR_BASE and
#                 PR_HEAD override them). Empty SHAs fail.
#   merge_group   passes: the pull request run checked it.
#   otherwise     the merge-base of HEAD and origin/main; no origin/main => SKIP.
# A BASE without changes/README.md passes, so a branch cut before the changelog
# existed is not held to it.
#
# Usage: sh test/changelog_check.sh [repo-root]

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT" || exit 1

TAB="$(printf '\t')"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/changelog_check.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT

fail() { echo "changelog: FAIL: $*" >&2; exit 1; }
pass() { echo "changelog: ok: $*"; exit 0; }

payload_sha() {
  [ -n "${GITHUB_EVENT_PATH:-}" ] && [ -r "$GITHUB_EVENT_PATH" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  jq -r "$1 // empty" "$GITHUB_EVENT_PATH" 2>/dev/null
}

case "${GITHUB_EVENT_NAME:-}" in
  merge_group)
    pass "merge_group: the pull request run already checked this change" ;;
  pull_request)
    base_ref="${PR_BASE:-$(payload_sha .pull_request.base.sha)}"
    HEAD="${PR_HEAD:-$(payload_sha .pull_request.head.sha)}"
    [ -n "$base_ref" ] && [ -n "$HEAD" ] ||
      fail "event pull_request but its payload SHAs are empty (base='$base_ref' head='$HEAD'); refusing to pass silently" ;;
  *)
    git rev-parse --verify -q origin/main >/dev/null || { echo "changelog: SKIP: no origin/main"; exit 0; }
    base_ref=origin/main
    HEAD=HEAD ;;
esac

# A shallow history can hide a commit's trailer or give a wrong merge-base. CI
# checks this job out whole; anywhere else, complete it or refuse.
if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = true ]; then
  git fetch --no-tags --unshallow origin >/dev/null 2>&1 || true
  [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" != true ] ||
    fail "the history is shallow and could not be completed from origin; run git fetch --unshallow origin"
fi

BASE="$(git merge-base "$base_ref" "$HEAD" 2>/dev/null)"
[ -n "$BASE" ] || fail "no merge-base of $base_ref and $HEAD"

git cat-file -e "$BASE:changes/README.md" 2>/dev/null ||
  pass "the merge-base $BASE has no changes/README.md: this branch was cut before the changelog existed"

git -c core.quotePath=false diff --no-renames --name-status "$BASE" "$HEAD" > "$TMP/diff" ||
  fail "cannot compare $BASE with $HEAD"
git log --pretty=%B "$BASE..$HEAD" > "$TMP/msgs" || fail "cannot walk $BASE..$HEAD"
echo "changelog: base $BASE head $HEAD (committed changes only)"

: > "$TMP/facing"
entries=0
bad=0
while IFS="$TAB" read -r status path; do
  case "$path" in
    changes/README.md) ;;
    changes/*)
      [ "$status" != D ] || continue
      name="${path#changes/}"
      if ! printf '%s\n' "$name" | grep -qE '^[A-Za-z0-9][A-Za-z0-9_-]*\.(breaking|added|changed|fixed|security)\.md$'; then
        echo "changelog: FAIL: $path is not named changes/<slug-or-PR-number>.<kind>.md, where <kind> is breaking, added, changed, fixed or security (see changes/README.md)" >&2
        bad=1
      elif ! git show "$HEAD:$path" | grep -q '[^[:space:]]'; then
        echo "changelog: FAIL: $path is empty; write one to a few plain sentences for a Medaka user, or delete it" >&2
        bad=1
      else
        entries=$((entries + 1))
      fi ;;
    *.md | *_test.mdk | *.golden | compiler/seed/* | compiler/entries/*) ;;
    compiler/* | stdlib/* | runtime/* | editors/*)
      printf '%s\n' "$path" >> "$TMP/facing" ;;
  esac
done < "$TMP/diff"

[ "$bad" -eq 0 ] || exit 1

facing=$(($(wc -l < "$TMP/facing")))
[ "$facing" -gt 0 ] || pass "no user-facing source changed"
[ "$entries" -eq 0 ] || pass "$entries changelog entry file(s) added or edited"

# The reason must hold a letter or a digit before any `<`, so the placeholder
# this script prints is not a reason.
reason="$(grep -E '^Changelog:[[:space:]]+none[[:space:]]+[^[:alnum:]<]*[[:alnum:]]' "$TMP/msgs" | head -1)"
[ -z "$reason" ] || pass "$reason"

{
  echo "changelog: FAIL: this pull request changes user-facing source and has no changelog entry:"
  head -10 "$TMP/facing" | sed 's/^/    /'
  [ "$facing" -le 10 ] || echo "    ... and $((facing - 10)) more"
  echo "  Fix it in one of two ways."
  echo "  1. A Medaka user can notice the change: commit a file"
  echo "         changes/<slug-or-PR-number>.<kind>.md"
  echo "     where <kind> is breaking, added, changed, fixed or security, holding one to"
  echo "     a few plain sentences for that user. See changes/README.md."
  echo "  2. A Medaka user cannot notice it: put this line, with your reason, in a commit"
  echo "     message of this branch (git commit --allow-empty adds one without a change):"
  echo "         Changelog: none (<reason>)"
} >&2
exit 1
