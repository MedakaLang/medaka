#!/bin/sh
# shell-because: external-harness — the subject is the Lean development under formal/effect-core/, built by Lean's own build tool; none of it is Medaka
# formal_effect_core.sh — build Effect Core, the model of the effect rules
# (docs/design/EFFECTS-FORMALIZATION-DESIGN.md), and hold the hole corpus's
# index to it.
#
# 1. The build, with a warning counted as a failure:
#    * every theorem is proved again by Lean's kernel, and an unfinished proof
#      anywhere is a warning;
#    * EffectCore/Audit.lean fails the build when a named theorem rests on an
#      axiom other than the three of Lean's standard library;
#    * EffectCore/Corpus.lean fails the build when the checker accepts the hole
#      of one of its entries or refuses the control.
# 2. The index: the rows of test/effect_hole_fixtures/INDEX.tsv that claim a
#    core side are exactly the entries Lean lists, each once, and there are at
#    least CORE_FLOOR of them.
# 3. The root: the build checks only what the library's root imports, so the
#    script asks Lean for the root's imports and fails unless those two files
#    are among them.
# 4. The path cases: scripts/PathCases.lean, which the nightly comparison with
#    the runtime (test/formal_agreement.sh) reads the model's verdicts from,
#    runs, and of the 121 names up to four characters read after `d/` the
#    pattern `d/*` refuses the nine in which a `..` removes `d`, and admits
#    `a/..`, where it does not and which the checker refuses all the same.
#    Read after `./` in a working directory named `a`, the name `../a` is one
#    the runtime admits under `./*` and the pattern, asked of no working
#    directory, does not.
# 5. The instance cases: scripts/ServesCases.lean, which the nightly comparison
#    with the compiler reads the model's verdicts from, runs, finds the rule
#    for the goals an instance serves and the order on types to agree on each
#    case, and lists the cases it did, of which 579 are served.
#
# Needs `lake`, from the toolchain formal/effect-core/lean-toolchain names
# (formal/effect-core/README.md says how to install it). With no `lake` this
# gate fails: a proof nobody checked is not a pass.
#
# Usage:  sh test/formal_effect_core.sh
# Exit:   0 every step passed; 1 otherwise, or there is no `lake`.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIR="$ROOT/formal/effect-core"
INDEX="$ROOT/test/effect_hole_fixtures/INDEX.tsv"
# The entries present when this floor was last raised. Lower it only with the
# reason in the commit: fewer entries means a hole lost its core side.
CORE_FLOOR=21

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

WORK="$(mktemp -d "${TMPDIR:-/tmp}/formal_effect_core.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

if ! (cd "$DIR" && "$LAKE" build --wfail) >"$WORK/build.log" 2>&1; then
  cat "$WORK/build.log"
  echo "formal_effect_core: FAIL: \`lake build --wfail\` in formal/effect-core did not succeed."
  exit 1
fi

if ! (cd "$DIR" && "$LAKE" env lean --run scripts/CorpusIssues.lean) >"$WORK/entries.raw" 2>"$WORK/entries.err"; then
  cat "$WORK/entries.err"
  echo "formal_effect_core: FAIL: could not list the corpus entries."
  exit 1
fi
sort "$WORK/entries.raw" >"$WORK/entries"
awk -F '\t' '$3 == "yes" { print $1 }' "$INDEX" | sort >"$WORK/rows"

fail=0
n="$(grep -c . "$WORK/entries" || true)"
if [ "$n" -lt "$CORE_FLOOR" ]; then
  echo "formal_effect_core: FAIL: $n corpus entries, fewer than the floor of $CORE_FLOOR."
  fail=1
fi
dup="$(uniq -d "$WORK/entries")"
if [ -n "$dup" ]; then
  echo "formal_effect_core: FAIL: an issue has more than one corpus entry: $(echo $dup)"
  fail=1
fi
if ! cmp -s "$WORK/entries" "$WORK/rows"; then
  echo "formal_effect_core: FAIL: the index and the Lean corpus disagree."
  echo "  entries of EffectCore/Corpus.lean:           $(tr '\n' ' ' <"$WORK/entries")"
  echo "  rows of INDEX.tsv with \`yes\` under core:     $(tr '\n' ' ' <"$WORK/rows")"
  fail=1
fi
[ "$fail" -eq 0 ] || exit 1

# On a tree built before, a module the root no longer imports still has its
# compiled file, and nothing would say that its checks had stopped running.
# Lean lists the imports it reads, so one inside a comment does not count.
if ! (cd "$DIR" && "$LAKE" env lean --deps EffectCore.lean) >"$WORK/deps" 2>"$WORK/deps.err"; then
  cat "$WORK/deps.err"
  echo "formal_effect_core: FAIL: could not list the imports of formal/effect-core/EffectCore.lean."
  exit 1
fi
for mod in Audit Corpus; do
  if ! grep -q "/EffectCore/$mod\\.olean\$" "$WORK/deps"; then
    echo "formal_effect_core: FAIL: formal/effect-core/EffectCore.lean does not import EffectCore.$mod, so the build did not run its checks."
    exit 1
  fi
done

# Neither script below is part of the build, so nothing above reads it.
mkdir "$WORK/serves"
if ! (cd "$DIR" && "$LAKE" env lean --run scripts/ServesCases.lean "$WORK/serves" 1) >"$WORK/serves.err" 2>&1; then
  cat "$WORK/serves.err"
  echo "formal_effect_core: FAIL: scripts/ServesCases.lean did not run, or the rule for the goals an instance serves and the order on types differ on a case."
  exit 1
fi
serves_all="$(grep -c . "$WORK/serves/g0.tsv")"
serves_yes="$(cut -f 2 "$WORK/serves/g0.tsv" | grep -c '^1$')"
if [ "$serves_all" != 2016 ] || [ "$serves_yes" != 579 ]; then
  echo "formal_effect_core: FAIL: scripts/ServesCases.lean should list 2016 instances and goals, 579 of them served; it lists $serves_all, $serves_yes served."
  exit 1
fi

if ! (cd "$DIR" && "$LAKE" env lean --run scripts/PathCases.lean /w/a d d/ 4) >"$WORK/paths" 2>"$WORK/paths.err" \
  || ! (cd "$DIR" && "$LAKE" env lean --run scripts/PathCases.lean /w/a . ./ 4) >"$WORK/paths.here" 2>>"$WORK/paths.err"; then
  cat "$WORK/paths.err"
  echo "formal_effect_core: FAIL: scripts/PathCases.lean did not run."
  exit 1
fi
refused="$(awk -F '\t' '$3 == 0 { print $4 }' "$WORK/paths" | LC_ALL=C sort | tr '\n' ' ')"
if [ "$(grep -c . "$WORK/paths")" != 121 ] || [ "$refused" != "=.. =../ =../. =..// =../a =./.. =/.. =/../ =//.. " ] || ! grep -q '^0.1.1.=a/\.\.$' "$WORK/paths"; then
  echo "formal_effect_core: FAIL: of the 121 names up to four characters after \`d/\`, the model's \`d/*\` should refuse the nine in which a \`..\` removes \`d\` and admit \`a/..\`; it refuses: $refused($(grep -c . "$WORK/paths") names listed)"
  exit 1
fi
here="$(awk -F '\t' '$2 != $3' "$WORK/paths.here" | tr '\t\n' '  ')"
if [ "$(grep -c . "$WORK/paths.here")" != 121 ] || [ "$here" != "0 0 1 =../a " ]; then
  echo "formal_effect_core: FAIL: of the 121 names up to four characters after \`./\` in a working directory named \`a\`, the runtime's reading of \`./*\` and the pattern's own should differ on \`../a\` alone, which the runtime admits; they differ on: $here"
  exit 1
fi

echo "formal_effect_core: ok ($(tail -n 1 "$WORK/build.log") $n corpus entries, as the index lists)"
