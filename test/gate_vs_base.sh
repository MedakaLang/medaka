#!/bin/sh
# gate_vs_base.sh — is a red gate this branch's, or was it red before it?
#
#   sh test/preflight.sh --vs-base [--base REF] <gate>...
#
# Runs each gate at the commit this branch forked from REF (default origin/main; the cut
# commit of a sprint is a REF too), in a worktree of its own under the scratch
# directory. The caller's tree is only read, and the worktree is removed at the end and
# on a signal. A gate is named as run_gates.sh names it.
#
# It does not run the gate here: it is for a gate that is red here already. One line a
# gate, last on stdout:
#   vs-base: BASE <gate>     red there too, so this branch did not break it
#   vs-base: OURS <gate>     green there, or not a gate there
#   vs-base: UNKNOWN <gate>  it was skipped there, or its oracles did not build there
# Exit: 0 every gate is BASE, 1 one is OURS, 2 one is UNKNOWN or nothing could run.
#
# Another tree's build of the same commit is reused where the build cache holds it
# (test/build_native_medaka.sh).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/test/lib_scratch.sh"
. "$ROOT/test/gate_native_rows.sh"

stop() { echo "vs-base: $*" >&2; exit 2; }

ref=origin/main
if [ "${1:-}" = --base ]; then
  [ $# -ge 2 ] || stop "--base takes a ref"
  ref="$2"; shift 2
fi
[ $# -gt 0 ] || stop "usage: sh test/preflight.sh --vs-base [--base REF] <gate>..."

# The file gate $2 is in tree $1, relative to it; nothing when there is none.
gate_file() {
  for at in "test/$2.sh" "$2.sh"; do
    [ ! -f "$1/$at" ] || { printf '%s\n' "$at"; return 0; }
  done
  (ROOT="$1"; _native_rows) 2>/dev/null | awk -v n="$2" '$1 == n { print $2; exit }'
}

for gate in "$@"; do
  [ -n "$(gate_file "$ROOT" "$gate")" ] || stop "'$gate' is no gate of this tree (one name, no wildcard)"
done
base="$(git -C "$ROOT" merge-base "$ref" HEAD 2>/dev/null)" || stop "cannot resolve '$ref', or it shares no commit with HEAD"
[ "$base" != "$(git -C "$ROOT" rev-parse HEAD)" ] ||
  echo "vs-base: note: HEAD is the base; only uncommitted changes can be this branch's"

work="$(mktemp -d "${TMPDIR:-/tmp}/medaka-vs-base.XXXXXX")" || stop "no scratch directory"
tree="$work/tree"
child=''
# A shell waits for a foreground child before it runs a trap, so each step is a process
# group of its own, in the background, that a signal can end first.
clean() {
  trap '' HUP INT TERM
  [ -z "$child" ] || { kill -TERM "-$child" 2>/dev/null; wait "$child" 2>/dev/null; }
  git -C "$ROOT" worktree remove --force "$tree" 2>/dev/null
  rm -rf "$work"
  git -C "$ROOT" worktree prune 2>/dev/null
}
trap clean EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
step() {
  log="$1"; shift
  perl -e 'setpgrp(0, 0); exec @ARGV; exit 127' "$@" >"$log" 2>&1 </dev/null &
  child=$!
  wait "$child"
  rc=$?
  child=''
  return "$rc"
}

# What the caller's tree exports would point the base's gates back at that tree.
unset MEDAKA MEDAKA_ROOT MEDAKA_EMITTER MEDAKA_STRICT NO_STALE_CHECK GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE MAKEFLAGS MAKELEVEL

echo "vs-base: $(printf '%.9s' "$base"), where HEAD forked from $ref, in $tree"
git -C "$ROOT" worktree add -q --detach "$tree" "$base" >"$work/log" 2>&1 ||
  { cat "$work/log" >&2; stop "could not make a worktree of the base"; }
step "$work/log" make -C "$tree" medaka ||
  { tail -20 "$work/log" >&2; stop "the base did not build"; }

ours=0; unknown=0; verdicts=''
for gate in "$@"; do
  there="$(gate_file "$tree" "$gate")"
  if [ -z "$there" ] || [ ! -f "$tree/$there" ]; then
    echo "$gate: no such gate at the base"
    says=OURS
  elif ! step "$work/log" sh "$tree/test/build_oracles.sh" --for "$gate"; then
    tail -20 "$work/log"
    says=UNKNOWN
  elif step "$work/log" sh "$tree/test/run_gates.sh" "$gate"; then
    says=OURS
  # `FAIL*`, `BROKEN` and `SKIP` are run_gates.sh's words for a gate that did not run.
  elif grep -q '^FAIL  ' "$work/log" && ! grep -q -e '^FAIL\* ' -e '^BROKEN ' "$work/log"; then
    says=BASE
  else
    says=UNKNOWN
  fi
  case "$says" in
    OURS) ours=1 ;;
    UNKNOWN) unknown=1 ;;
  esac
  [ "$says" = OURS ] || tail -40 "$work/log"
  [ -z "$there" ] || git -C "$ROOT" diff --quiet "$base" -- "$there" 2>/dev/null ||
    echo "$gate: note: $there itself differs from the base's"
  verdicts="${verdicts}vs-base: $says $gate
"
done
printf '%s' "$verdicts"
[ "$unknown" -eq 0 ] || exit 2
exit "$ours"
