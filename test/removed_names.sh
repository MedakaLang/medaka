#!/bin/sh
# removed_names.sh — who still names a declaration this diff removed?
#
#   sh test/removed_names.sh <base-ref>
#
# Several gates keep a ledger that spells compiler names: a keying allowlist, pinned
# signatures, the wildcard census, the agent docs' symbols. Deleting a name leaves its
# rows behind, and each ledger's own gate finds them one at a time, after a build. This
# asks all of them at once, from the diff and before one: it takes every top-level
# declaration or constructor the diff removes from compiler/ or stdlib/ that no source
# there declares any more, and prints each line that still names it.
#
# NOT A GATE, and always exit 0 on a readable diff: a name in a ledger or a document
# may be meant (a removed-syntax table, say), and the ledgers' gates are what decide.
# test/preflight.sh runs it; test/diff_compiler_preflight_base.sh tests it.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
[ $# -eq 1 ] || { echo "usage: sh test/removed_names.sh <base-ref>" >&2; exit 2; }
base="$(git merge-base "$1" HEAD 2>/dev/null)" || {
  echo "removed_names: cannot resolve base ref '$1'" >&2
  exit 1
}

. "$ROOT/test/lib_scratch.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/medaka-removed-names.XXXXXX")" || exit 1
trap 'rm -rf "$work"' EXIT HUP INT TERM

# The names a stream of source lines declares. A value is read from its signature, which
# prose at column 0 of a block comment does not look like; a constructor follows an
# indented `|` or `=`, or stands in a one-line `data`.
declared() {
  awk '
    function lead(s) { return match(s, /^[A-Za-z_][A-Za-z0-9_]*/) ? substr(s, 1, RLENGTH) : "" }
    function ctor(s,    name) {
      sub(/^[ \t]+/, "", s)
      name = lead(s)
      if (name ~ /^[A-Z]/) print name
    }
    /^[ \t]+[|=][ \t]*[A-Z]/ { sub(/^[ \t]+[|=]/, ""); ctor($0); next }
    /^[A-Za-z_]/ {
      line = $0
      sub(/^public +/, "", line); sub(/^export +/, "", line)
      if (line ~ /^[a-z_][A-Za-z0-9_]* :([ \t]|$)/) { print lead(line); next }
      if (line !~ /^(data|type|newtype|interface|extern|effect)[ \t]+[A-Za-z_]/) next
      sub(/^[a-z]+[ \t]+/, "", line)
      print lead(line)
      if (!(at = index(line, "="))) next
      n = split(substr(line, at + 1), parts, "|")
      for (i = 1; i <= n; i++) ctor(parts[i])
    }
  ' "$@"
}

git diff -U0 "$base" -- 'compiler/*.mdk' 'stdlib/*.mdk' |
  sed -n '/^---/d; s/^-//p' | declared | LC_ALL=C sort -u > "$work/removed"
[ -s "$work/removed" ] || exit 0
git ls-files -z 'compiler/*.mdk' 'stdlib/*.mdk' | xargs -0 cat 2>/dev/null |
  declared | LC_ALL=C sort -u > "$work/declared"
LC_ALL=C comm -23 "$work/removed" "$work/declared" > "$work/gone"
[ -s "$work/gone" ] || exit 0

# A document names a declaration in backticks. A ledger names it as a bare word, outside
# its own comments; a name that is also an English word counts only as a ledger
# row's first word.
grep -E '[a-z0-9][A-Z]|_|^[A-Z]' "$work/gone" > "$work/marked"
grep -vE '[a-z0-9][A-Z]|_|^[A-Z]' "$work/gone" | sed 's/.*/^&[[:space:]]/' > "$work/plain"
{
  for ledger in test/registry_keying_ratchet.sh test/typecheck_compiler_source.sh \
    test/catch_all_census.ledger test/AGENT-DOC-SYMBOL-EXCEPTIONS.txt \
    test/diff_compiler_stage_ir_scaling.sh; do
    [ -f "$ledger" ] || continue
    {
      grep -nwF -f "$work/marked" "$ledger"
      grep -nE -f "$work/plain" "$ledger"
    } | grep -vE '^[0-9]+:[[:space:]]*#' | LC_ALL=C sort -t: -k1,1n -u | sed "s|^|$ledger:|"
  done
  sed 's/.*/`&`/' "$work/marked" > "$work/quoted"
  git ls-files -z 'AGENTS.md' 'compiler/AGENTS.md' '.claude/*.md' 'docs/spec/*.md' 'docs/stdlib/*.md' |
    xargs -0 grep -nF -f "$work/quoted" /dev/null 2>/dev/null
} > "$work/hits"
[ -s "$work/hits" ] || exit 0

echo "── names this diff removed that are still written down ───────"
echo "  Each line belongs to a gate or an agent document; correct or drop it."
cut -c1-200 "$work/hits" | sed 's/^/  STALE     /'
echo
exit 0
