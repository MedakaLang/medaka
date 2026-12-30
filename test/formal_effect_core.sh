#!/bin/sh
# shell-because: external-harness — the subject is the Lean development under formal/effect-core/, built by Lean's own build tool; none of it is Medaka
# formal_effect_core.sh — build Effect Core, the model of the effect rules
# (docs/design/EFFECTS-FORMALIZATION-DESIGN.md).
#
# The build is the whole check:
#   * every theorem is proved again by Lean's kernel;
#   * EffectCore/Audit.lean fails the build when a named theorem rests on an
#     axiom other than the three of Lean's standard library, and an unfinished
#     proof counts as one;
#   * EffectCore/Corpus.lean fails the build when the checker accepts a
#     historical hole or refuses its control.
#
# Needs `lake`, from the toolchain formal/effect-core/lean-toolchain names
# (formal/effect-core/README.md says how to install it). With no `lake` this
# gate fails: a proof nobody checked is not a pass.
#
# Usage:  sh test/formal_effect_core.sh
# Exit:   0 the build succeeded; 1 it failed, or there is no `lake`.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIR="$ROOT/formal/effect-core"

LAKE=""
for cand in "$(command -v lake 2>/dev/null || true)" "${ELAN_HOME:-$HOME/.elan}/bin/lake"; do
  if [ -n "$cand" ] && [ -x "$cand" ]; then
    LAKE="$cand"
    break
  fi
done
if [ -z "$LAKE" ]; then
  echo "formal_effect_core: FAIL: no \`lake\` on PATH or under \${ELAN_HOME:-\$HOME/.elan}/bin."
  echo "  Install elan, then: (cd formal/effect-core && elan toolchain install \"\$(cat lean-toolchain)\")"
  exit 1
fi

LOG="$(mktemp "${TMPDIR:-/tmp}/formal_effect_core.XXXXXX")"
trap 'rm -f "$LOG"' EXIT

if (cd "$DIR" && "$LAKE" build) >"$LOG" 2>&1; then
  echo "formal_effect_core: ok ($(tail -n 1 "$LOG"))"
  exit 0
fi
cat "$LOG"
echo "formal_effect_core: FAIL: \`lake build\` in formal/effect-core did not succeed."
exit 1
