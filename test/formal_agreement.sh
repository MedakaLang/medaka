#!/bin/sh
# shell-because: external-harness — the cases and the model's verdicts come from a Lean executable built by Lean's own build tool; this script only gives each case to `medaka check` and joins the two answers
# formal_agreement.sh — measure the compiler against Effect Core, the model of the
# effect rules, on generated programs (docs/design/EFFECTS-FORMALIZATION-DESIGN.md,
# stage 3).
#
# `effectgen` (formal/effect-core/Main.lean) writes each case as a Medaka source
# file with the model's verdict on it: whether the model accepts every function,
# and whether a run of the program asks for something outside the row its
# signature declares. `medaka check` then answers for the same file.
#
# Fails when
#   * the compiler accepts a case whose run leaves its declared row (a hole);
#   * the compiler accepts a case the model refuses (either a hole on a path no
#     run took, or the model is coarser than the compiler there: read the case);
#   * a case went wrong in the tool itself: the model's run got stuck, the
#     compiler found a syntax error in a generated file, or it exited with
#     neither 0 nor 1;
#   * more than 1 case in 200 is refused with a diagnostic outside the effect
#     rules (a code other than T-AUTHORITY and T-EFFECT-*), or the compiler
#     accepts fewer than half of the cases the model accepts: either way the
#     generated source no longer says what the model's program says, and a
#     run with no hole in it shows little.
# Reports, and does not fail on, the cases the model accepts and the compiler
# refuses: the compiler is coarser than the model where its spec says so.
#
# Needs `lake` (formal/effect-core/README.md) and a built `medaka`.
#
# Usage:  sh test/formal_agreement.sh
# Env:    FORMAL_AGREEMENT_NIGHTLY 1 for the nightly run: 20,000 cases, from a seed
#                                  the workflow's run number leads, so that each
#                                  night judges cases no night before it did
#         FORMAL_AGREEMENT_COUNT   cases to judge (default 2000)
#         FORMAL_AGREEMENT_FIRST   first seed (default 1000); a case is p<seed>
#         FORMAL_AGREEMENT_JOBS    compiler runs in flight (default 4)
#         FORMAL_AGREEMENT_KEEP    a directory to leave the cases in
#         MEDAKA                   the compiler (default ./medaka)
# Exit:   0 no failing case; 1 otherwise, or there is no `lake` or no compiler.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIR="$ROOT/formal/effect-core"
MEDAKA_BIN="${MEDAKA:-$ROOT/medaka}"
if [ "${FORMAL_AGREEMENT_NIGHTLY:-0}" = 1 ]; then
  COUNT="${FORMAL_AGREEMENT_COUNT:-20000}"
  FIRST="${FORMAL_AGREEMENT_FIRST:-${GITHUB_RUN_NUMBER:-1}000000}"
else
  COUNT="${FORMAL_AGREEMENT_COUNT:-2000}"
  FIRST="${FORMAL_AGREEMENT_FIRST:-1000}"
fi
JOBS="${FORMAL_AGREEMENT_JOBS:-4}"

LAKE=""
for cand in "$(command -v lake 2>/dev/null || true)" "${ELAN_HOME:-$HOME/.elan}/bin/lake"; do
  if [ -n "$cand" ] && [ -x "$cand" ]; then
    LAKE="$cand"
    break
  fi
done
if [ -z "$LAKE" ]; then
  echo "formal_agreement: FAIL: no \`lake\` on PATH or under \${ELAN_HOME:-\$HOME/.elan}/bin."
  exit 1
fi
if [ ! -x "$MEDAKA_BIN" ]; then
  echo "formal_agreement: FAIL: no compiler at $MEDAKA_BIN (build it, or set MEDAKA)."
  exit 1
fi

if [ -n "${FORMAL_AGREEMENT_KEEP:-}" ]; then
  WORK="$FORMAL_AGREEMENT_KEEP"
  mkdir -p "$WORK"
else
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/formal_agreement.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT
fi

if ! (cd "$DIR" && "$LAKE" build effectgen) >"$WORK/build.log" 2>&1; then
  cat "$WORK/build.log"
  echo "formal_agreement: FAIL: \`lake build effectgen\` in formal/effect-core did not succeed."
  exit 1
fi
GEN="$DIR/.lake/build/bin/effectgen"

# A run that outlives its limit is killed (exit 142). `timeout` is not on macOS.
run_t() { perl -e 'alarm shift; exec @ARGV or die qq(exec: $!)' "$@"; }

TAB="$(printf '\t')"

# One stream: generate its share of the cases, then ask the compiler about each.
stream() {
  k="$1"; first="$2"; n="$3"
  d="$WORK/s$k"
  "$GEN" "$first" "$n" "$d" || return 1
  : > "$d/joined.tsv"
  while IFS= read -r line; do
    name="${line%%"$TAB"*}"
    MEDAKA_NO_CHECK_STORE=1 run_t 120 "$MEDAKA_BIN" check --json "$d/$name.mdk" > "$d/$name.json" 2> "$d/$name.err"
    code=$?
    codes="$(grep -o '"code":"[^"]*"' "$d/$name.json" | sed 's/"code":"//; s/"$//' | sort -u | tr '\n' ',' | sed 's/,$//')"
    case "$code" in
      0) comp=accept ;;
      1) comp=refuse ;;
      *) comp="exit-$code" ;;
    esac
    printf '%s\t%s\t%s\n' "$line" "$comp" "${codes:--}" >> "$d/joined.tsv"
  done < "$d/cases.tsv"
}

per=$(( (COUNT + JOBS - 1) / JOBS ))
k=0
left="$COUNT"
next="$FIRST"
while [ "$left" -gt 0 ]; do
  n="$per"
  [ "$n" -gt "$left" ] && n="$left"
  stream "$k" "$next" "$n" &
  k=$((k + 1))
  next=$((next + n))
  left=$((left - n))
done
wait

# A tenth column: `other` when a diagnostic of the case has a code outside the
# effect rules, `own` otherwise.
cat "$WORK"/s*/joined.tsv | awk -F '\t' '{
  n = split($9, c, ","); kind = "own"
  for (i = 1; i <= n; i++) if (c[i] != "-" && c[i] != "T-AUTHORITY" && c[i] !~ /^T-EFFECT-/) kind = "other"
  print $0 "\t" kind
}' > "$WORK/joined.tsv"
total="$(grep -c . "$WORK/joined.tsv" || true)"
if [ "$total" -ne "$COUNT" ]; then
  echo "formal_agreement: FAIL: $total of $COUNT cases were judged."
  exit 1
fi

# Columns: case, model, first refused, mutation, run, first escaping driver,
# stuck, compiler, codes, own|other.
count() { awk -F '\t' "$1 { n++ } END { print n + 0 }" "$WORK/joined.tsv"; }
show() {
  awk -F '\t' "$1 { print \$1 }" "$WORK/joined.tsv" | head -n 3 | while IFS= read -r name; do
    echo "---- $name ($(grep "^$name$TAB" "$WORK/joined.tsv" | cut -f 2-9 | tr '\t' ' '))"
    cat "$WORK"/s*/"$name.mdk"
  done
}

both_accept="$(count '$2 == "accept" && $8 == "accept"')"
both_refuse="$(count '$2 == "refuse" && $8 == "refuse"')"
escaping="$(count '$5 == "escapes"')"
holes="$(count '$5 == "escapes" && $8 == "accept"')"
suspects="$(count '$2 == "refuse" && $5 == "inside" && $8 == "accept"')"
coarse="$(count '$2 == "accept" && $8 == "refuse" && $10 == "own"')"
other="$(count '$10 == "other"')"
model_accepts="$(count '$2 == "accept"')"
unsound_model="$(count '$2 == "accept" && $5 == "escapes"')"
stuck="$(count '$7 != "ran"')"
odd="$(count '$8 != "accept" && $8 != "refuse"')"
syntax="$(count '$9 ~ /(^|,)P-/')"

echo "formal_agreement: $COUNT cases, seeds $FIRST to $((FIRST + COUNT - 1))"
echo "  both accept                          $both_accept"
echo "  both refuse                          $both_refuse  ($escaping cases have a run that leaves its row)"
echo "  model accepts, compiler refuses      $coarse  (reported, not a failure)"
if [ "$coarse" -gt 0 ]; then
  awk -F '\t' '$2 == "accept" && $8 == "refuse" && $10 == "own" { print $9 }' "$WORK/joined.tsv" | sort | uniq -c | sort -rn | sed 's/^/      /'
fi
echo "  refused outside the effect rules     $other"
if [ "$other" -gt 0 ]; then
  awk -F '\t' '$10 == "other" { print $9 }' "$WORK/joined.tsv" | sort | uniq -c | sort -rn | sed 's/^/      /'
fi
echo "  compiler accepts, a run leaves the row  $holes"
echo "  compiler accepts, model refuses         $suspects"

fail=0
if [ "$holes" -gt 0 ]; then
  echo "formal_agreement: FAIL: the compiler accepts $holes case(s) whose run asks for something outside the declared row."
  show '$5 == "escapes" && $8 == "accept"'
  fail=1
fi
if [ "$suspects" -gt 0 ]; then
  echo "formal_agreement: FAIL: the compiler accepts $suspects case(s) the model refuses. Each is a hole on a path no run took, or a place where the model is coarser than the compiler."
  show '$2 == "refuse" && $5 == "inside" && $8 == "accept"'
  fail=1
fi
if [ "$unsound_model" -gt 0 ]; then
  echo "formal_agreement: FAIL: the model accepts $unsound_model case(s) whose run leaves the row, which its soundness theorem rules out: the generator or the run is wrong."
  show '$2 == "accept" && $5 == "escapes"'
  fail=1
fi
if [ "$stuck" -gt 0 ] || [ "$odd" -gt 0 ] || [ "$syntax" -gt 0 ]; then
  echo "formal_agreement: FAIL: the tool went wrong: $stuck stuck run(s), $odd compiler exit(s) other than 0 and 1, $syntax generated file(s) with a syntax error."
  show '($7 != "ran" || ($8 != "accept" && $8 != "refuse") || $9 ~ /(^|,)P-/)'
  fail=1
fi
if [ "$COUNT" -ge 200 ]; then
  if [ $((other * 200)) -gt "$COUNT" ]; then
    echo "formal_agreement: FAIL: $other of $COUNT cases are refused with a diagnostic outside the effect rules (more than 1 in 200): the generated source is not what the model's program says."
    show '$10 == "other"'
    fail=1
  fi
  if [ $((both_accept * 2)) -lt "$model_accepts" ]; then
    echo "formal_agreement: FAIL: the compiler accepts $both_accept of the $model_accepts cases the model accepts, fewer than half: a run with no hole in it shows little."
    fail=1
  fi
fi
[ "$fail" -eq 0 ] || exit 1

echo "formal_agreement: ok"
