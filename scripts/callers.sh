#!/bin/sh
# callers.sh — whole-tree caller lookup for one name (#5010). NOT A GATE (ledgered in
# test/CI-COVERAGE-TOOLS.txt): it reads the tree and asserts nothing about the compiler.
#
# Usage: sh scripts/callers.sh <name>
#
# Runs `git grep -n -F -- <name>` from the repository root over every tracked file, with no
# --include filter, so a "nothing uses X" claim covers .py, .yml, .toml and .md as well as
# .sh and .mdk. The exact command is printed first so the claim can quote it.
#
# Exit 0 = at least one match (path:line:text). 1 = no match ("no matches" is printed).
# 2 = usage error, or git failed.

set -u

usage() {
  echo "usage: sh scripts/callers.sh <name>" >&2
  exit 2
}

[ $# -eq 1 ] || usage
[ -n "$1" ] || usage

top=$(git rev-parse --show-toplevel 2>/dev/null) || {
  echo "callers.sh: not inside a git tree" >&2
  exit 2
}
cd "$top" || exit 2

printf '%s\n' "\$ git grep -n -F -- '$1'   (cwd $top)"
git grep -n -F -- "$1"
rc=$?
if [ "$rc" -eq 0 ]; then
  exit 0
fi
if [ "$rc" -eq 1 ]; then
  echo "no matches"
  exit 1
fi
echo "callers.sh: git grep failed (exit $rc)" >&2
exit 2
