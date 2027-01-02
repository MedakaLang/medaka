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
#     run took, or the model is coarser than the compiler there: read the case),
#     unless the model refuses only inside local functions nothing uses that
#     name a method (the generator marks the case `:unused`): the compiler
#     settles the instance of a method named there at a use of the local
#     function, and no run enters it; or the model accepts it once a text that
#     goes through a generic function or a lambda is one not seen (`:unseen`,
#     which is listed for a reader and fails past 1 case in 500);
#   * a case went wrong in the tool itself: a run of the model got stuck, a
#     driver ran otherwise on the terms the checker was given than on the
#     bodies printed, the run that cuts long texts and stops at a limit
#     was not the model's own run where it did neither, or a driver's run left
#     its row though the model accepts the driver and every function it can
#     reach; the compiler found a lexical or a syntax error in a generated
#     file, it exited with neither 0 nor 1, or it exited 1 and named no
#     diagnostic (a crash looks like that);
#   * the run could not have found a hole: more than 1 case in 200 is refused
#     with a diagnostic outside the effect rules (a code other than
#     T-AUTHORITY, T-AUTHORITY-*, T-FILE-BOUND-VALUE and T-EFFECT-*), the
#     compiler
#     accepts fewer than half of the cases the model accepts, fewer than 1
#     case in 10 has a run that leaves its row by a read or fewer than 1 in
#     50 by a print, fewer than 1 in 4 has a changed signature, fewer than 1
#     in 4 has an interface, fewer than 1 in 20 a function under a context,
#     fewer than 1 in 25 one that uses the method of its context, fewer than
#     1 in 4 a data type that a function of the case uses or fewer than 1 in
#     5 one that a signature names, fewer than 1 in 8 a driver that takes a
#     result of a data type apart and applies or reads what it held, fewer
#     than 1 in 100 a signature changed
#     at a row in a type argument of a data type, or in more than 1 case in
#     100 the model
#     accepts every function and refuses a driver (a driver that does not
#     keep what the signatures say looks like that). One case in two is of
#     the path order (`FileRead`, with `d/*`, `d/st*` and exact paths, in place
#     of a label of the text order), and of those fewer than 1 in 5 is accepted
#     by both, fewer than 1 in 10 has a run that leaves its row by a read, or
#     fewer than 1 in 3 writes a stem or an exact path in a signature. (These are
#     judged from 200 cases up.)
#   * the compiler or the runtime answers otherwise than the model for a path
#     (the last part of the script): for shapes of pattern and lead, and
#     every name over `a`, `.` and `/` up to a length, the compiler is
#     asked whether the lead and the name as one literal is within the
#     bound, and a program reads the lead and then the name under the bound
#     on the bytecode machine, the tree evaluator and as a built binary;
#     the model (formal/effect-core/scripts/PathCases.lean) says of the
#     same text what its checker says, and whether the frames it puts in
#     force hold the read in that working directory.
#   * an engine that runs the accepted cases asks the runtime for other reads or
#     writes than the model's runs of them, or the engines differ (the part
#     after the cases);
#   * the compiler answers otherwise than the model for an append it does not
#     see whole (the part after the paths): scripts/UnseenCases.lean writes
#     a text before, between and after a name nothing is known of and a
#     value typed at a directory, a stem or an exact path, and says whether
#     `ATm.cat` of the parts is within the pattern of the signature.
#   * the compiler answers otherwise than the model for an instance at
#     `String` and a goal at `String @Store "a/*"` (the part before the
#     paths): scripts/ServesCases.lean writes an interface, an impl and a use
#     for every small method type at seven heads, with the method the
#     interface's own, its superinterface's or a context's, each in one
#     module and across an import, and says by the
#     rule of EffectCore/Variance.lean whether the instance serves the goal.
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
#         FORMAL_AGREEMENT_RUN_CASES  the accepted cases an engine runs, at most
#                                  (default 1000)
#         FORMAL_AGREEMENT_PATH_LENGTH  the longest name of the path part
#                                  (default 7: 3,280 names a shape)
#         FORMAL_AGREEMENT_KEEP    a directory to leave the cases in; its
#                                  subdirectories s0, r0, ... are replaced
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
for v in "$COUNT" "$FIRST" "$JOBS"; do
  case "$v" in
    ''|*[!0-9]*|0?*|????????????????*)
      echo "formal_agreement: FAIL: the count, the first seed and the jobs are whole numbers of at most 15 digits, written with no leading zero (got '$v')."
      exit 1
      ;;
  esac
done
if [ "$COUNT" -lt 1 ] || [ "$JOBS" -lt 1 ]; then
  echo "formal_agreement: FAIL: nothing to judge (count $COUNT, jobs $JOBS)."
  exit 1
fi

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

if ! (cd "$DIR" && "$LAKE" build effectgen EffectCore.Variance EffectCore.Frames.Refusal) >"$WORK/build.log" 2>&1; then
  cat "$WORK/build.log"
  echo "formal_agreement: FAIL: \`lake build effectgen\` in formal/effect-core did not succeed."
  exit 1
fi
GEN="$DIR/.lake/build/bin/effectgen"

# A run that outlives its limit is killed (exit 142). `timeout` is not on macOS.
run_t() { perl -e 'alarm shift; exec @ARGV or die qq(exec: $!)' "$@"; }

TAB="$(printf '\t')"

# One stream: generate its share of the cases, then ask the compiler about each.
# It starts from an empty directory and leaves `done` there when it is through,
# so a stream that fails, or the files of an earlier run, are not counted.
stream() {
  k="$1"; first="$2"; n="$3"
  d="$WORK/s$k"
  rm -rf "$d"
  # The generator makes thousands of cases a second; one it does not come back
  # from is a fault of the judge, and the stream is reported as unfinished.
  if ! run_t $((60 + n / 20)) "$GEN" "$first" "$n" "$d"; then
    mkdir -p "$d"
    judged=0
    [ -f "$d/cases.tsv" ] && judged="$(grep -c . "$d/cases.tsv" || true)"
    echo "$((first + judged))" > "$d/stopped-at"
    return 1
  fi
  : > "$d/joined.tsv"
  while IFS= read -r line; do
    name="${line%%"$TAB"*}"
    MEDAKA_NO_CHECK_STORE=1 run_t 120 "$MEDAKA_BIN" check --json "$d/$name.mdk" > "$d/$name.json" 2> "$d/$name.err"
    code=$?
    codes="$(grep -o '"code":"[^"]*"' "$d/$name.json" | sed 's/"code":"//; s/"$//' | sort -u | tr '\n' ',' | sed 's/,$//')"
    case "$code" in
      0) comp=accept ;;
      1) if [ -n "$codes" ]; then comp=refuse; else comp=no-diagnostic; fi ;;
      *) comp="exit-$code" ;;
    esac
    printf '%s\t%s\t%s\n' "$line" "$comp" "${codes:--}" >> "$d/joined.tsv"
  done < "$d/cases.tsv"
  : > "$d/done"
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

: > "$WORK/joined.tsv"
i=0
while [ "$i" -lt "$k" ]; do
  if [ ! -f "$WORK/s$i/done" ]; then
    if [ -f "$WORK/s$i/stopped-at" ]; then
      at="$(cat "$WORK/s$i/stopped-at")"
      echo "formal_agreement: FAIL: stream $i of $k did not finish: the generator failed or ran past its limit on seed $at. To judge that case alone: FORMAL_AGREEMENT_FIRST=$at FORMAL_AGREEMENT_COUNT=1 sh test/formal_agreement.sh"
      if [ -f "$WORK/s$i/p$at.mdk" ]; then
        echo "---- p$at.mdk"
        cat "$WORK/s$i/p$at.mdk"
      fi
    else
      echo "formal_agreement: FAIL: stream $i of $k did not finish: it was stopped."
    fi
    exit 1
  fi
  i=$((i + 1))
done

# A tenth column: `other` when a diagnostic of the case has a code outside the
# effect rules, `own` otherwise.
i=0
while [ "$i" -lt "$k" ]; do
  cat "$WORK/s$i/joined.tsv"
  i=$((i + 1))
done | awk -F '\t' '{
  n = split($9, c, ","); kind = "own"
  for (i = 1; i <= n; i++)
    if (c[i] != "-" && c[i] != "T-AUTHORITY" && c[i] != "T-FILE-BOUND-VALUE" && c[i] !~ /^T-AUTHORITY-/ && c[i] !~ /^T-EFFECT-/) kind = "other"
  print $0 "\t" kind
}' > "$WORK/joined.tsv"
total="$(grep -c . "$WORK/joined.tsv" || true)"
if [ "$total" -ne "$COUNT" ]; then
  echo "formal_agreement: FAIL: $total of $COUNT cases were judged."
  exit 1
fi

# Columns: case, model, first refused, mutation, run, first escaping driver
# with the kinds of request that escape, the state of the run (ran, cut, long,
# or what went wrong), compiler, codes, own|other.
count() { awk -F '\t' "$1 { n++ } END { print n + 0 }" "$WORK/joined.tsv"; }
show() {
  awk -F '\t' "$1 { print \$1 }" "$WORK/joined.tsv" | head -n 3 | while IFS= read -r name; do
    echo "---- $name ($(grep "^$name$TAB" "$WORK/joined.tsv" | cut -f 2-9 | tr '\t' ' '))"
    i=0
    while [ "$i" -lt "$k" ]; do
      [ ! -f "$WORK/s$i/$name.mdk" ] || cat "$WORK/s$i/$name.mdk"
      i=$((i + 1))
    done
  done
}

both_accept="$(count '$2 == "accept" && $8 == "accept"')"
both_refuse="$(count '$2 == "refuse" && $8 == "refuse"')"
escaping="$(count '$5 == "escapes"')"
esc_read="$(count '$6 ~ /\/read/')"
esc_print="$(count '$6 ~ /\/print/')"
narrowed="$(count '$4 != "-"')"
arg_changed="$(count '$4 ~ /\.arg$/')"
holes="$(count '$5 == "escapes" && $8 == "accept"')"
suspects="$(count '$2 == "refuse" && $5 == "inside" && $8 == "accept" && $3 !~ /:(unused|unseen)$/')"
unseen="$(count '$2 == "refuse" && $5 == "inside" && $8 == "accept" && $3 ~ /:unseen$/')"
unused="$(count '$2 == "refuse" && $5 == "inside" && $8 == "accept" && $3 ~ /:unused$/')"
coarse="$(count '$2 == "accept" && $8 == "refuse" && $10 == "own"')"
other="$(count '$10 == "other"')"
model_accepts="$(count '$2 == "accept"')"
unsound_model="$(count '($2 == "accept" && $5 == "escapes") || $7 == "accepted-escape"')"
stuck="$(count '$7 != "ran" && $7 != "cut" && $7 != "long" && $7 != "accepted-escape"')"
cut="$(count '$7 == "cut"')"
long="$(count '$7 == "long"')"
odd="$(count '$8 != "accept" && $8 != "refuse"')"
syntax="$(count '$9 ~ /(^|,)[PL]-/')"
driver_first="$(count '$2 == "refuse" && $3 ~ /^d/')"
# What each case is made of, from the generator's own table of this run: a count
# of the sources would also read the files an earlier run left in a kept directory.
i=0
while [ "$i" -lt "$k" ]; do
  cat "$WORK/s$i/units.tsv"
  i=$((i + 1))
done > "$WORK/units.tsv"
ucount() { awk -F '\t' "$1 { n++ } END { print n + 0 }" "$WORK/units.tsv"; }
with_iface="$(ucount '$2 > 0')"
with_context="$(ucount '$3 > 0')"
context_used="$(ucount '$4 > 0')"
with_data="$(ucount '$5 > 0')"
data_used="$(ucount '$5 > 0 && $6 > 0')"
data_signed="$(ucount '$5 > 0 && $7 > 0')"
data_apart="$(ucount '$5 > 0 && $8 > 0')"
# The cases with a data type among those the model accepts and the compiler
# refuses: the compiler takes an authority or a row argument of a data type as
# invariant, and the model lets it vary as the field does.
coarse_data="$(awk -F '\t' 'NR == FNR { if ($5 > 0) d[$1] = 1; next } $2 == "accept" && $8 == "refuse" && $10 == "own" && d[$1] { n++ } END { print n + 0 }' "$WORK/units.tsv" "$WORK/joined.tsv")"
impl_first="$(count '$2 == "refuse" && $3 ~ /^i/')"
# The same counts over the cases of the path order.
pcount() { awk -F '\t' "NR == FNR { if (\$9 == 1) p[\$1] = 1; next } p[\$1] && $1 { n++ } END { print n + 0 }" "$WORK/units.tsv" "$WORK/joined.tsv"; }
with_paths="$(ucount '$9 == 1')"
paths_signed="$(ucount '$9 == 1 && $10 > 0')"
paths_appended="$(ucount '$9 == 1 && $11 > 0')"
paths_accept="$(pcount '$2 == "accept" && $8 == "accept"')"
paths_escape="$(pcount '$6 ~ /\/read/')"
# Of programs with a binder over patterns: in how many a function uses it, and how the two sides answer.
bcount() { awk -F '\t' "NR == FNR { if (\$13 > 0) b[\$1] = 1; next } b[\$1] && $1 { n++ } END { print n + 0 }" "$WORK/units.tsv" "$WORK/joined.tsv"; }
with_ranged="$(ucount '$12 > 0')"
ranged_used="$(ucount '$13 > 0')"
ranged_accept="$(bcount '$2 == "accept" && $8 == "accept"')"
ranged_refuse="$(bcount '$2 == "refuse" && $8 == "refuse"')"

echo "formal_agreement: $COUNT cases, seeds $FIRST to $((FIRST + COUNT - 1)); $narrowed with a changed signature ($arg_changed at a row in a type argument of a data type); $with_iface with an interface, $with_context with a function under a context ($context_used where one uses the method of its context); $with_data with a data type ($data_used where a function uses one, $data_signed where a signature names one, $data_apart where a driver takes a result of one apart and uses what it held); $with_paths of the path order ($paths_signed with a stem or an exact path in a signature, $paths_appended where a function appends to a parameter typed at a path pattern, $paths_accept accepted by both, $paths_escape with a run that leaves its row by a read); $with_ranged with a binder over patterns ($ranged_used where a function uses one, $ranged_accept of those accepted by both, $ranged_refuse refused by both); $cut with a text of a run cut short, $long with a run stopped at a limit"
echo "  both accept                          $both_accept"
echo "  both refuse                          $both_refuse  ($escaping cases have a run that leaves its row; in $impl_first the model refuses an impl first; in $driver_first it refuses a driver and no function)"
echo "  model accepts, compiler refuses      $coarse  (reported, not a failure; $coarse_data of them have a data type)"
if [ "$coarse" -gt 0 ]; then
  awk -F '\t' '$2 == "accept" && $8 == "refuse" && $10 == "own" { print $9 }' "$WORK/joined.tsv" | sort | uniq -c | sort -rn | sed 's/^/      /'
fi
echo "  refused outside the effect rules     $other"
if [ "$other" -gt 0 ]; then
  awk -F '\t' '$10 == "other" { print $9 }' "$WORK/joined.tsv" | sort | uniq -c | sort -rn | sed 's/^/      /'
fi
echo "  compiler accepts, a run leaves the row  $holes"
echo "  compiler accepts, model refuses         $suspects"
echo "  compiler accepts, model refuses in unused code  $unused  (reported, not a failure: only in local functions nothing uses that name a method)"
echo "  compiler accepts, model refuses by a text the compiler takes as unseen  $unseen  (reported, and to be read: a fault of the compiler can look the same)"
fail=0
if [ "$unseen" -gt 0 ]; then
  awk -F '\t' '$2 == "refuse" && $5 == "inside" && $8 == "accept" && $3 ~ /:unseen$/ { print "           " $1 " " $3 }' "$WORK/joined.tsv"
fi
if [ $((unseen * 500)) -gt "$COUNT" ] && [ "$unseen" -gt 1 ]; then
  echo "formal_agreement: FAIL: in $unseen of $COUNT cases the compiler accepts what the model refuses unless a text is taken as unseen (more than 1 in 500): more than the difference in reading makes."
  fail=1
fi

if [ "$holes" -gt 0 ]; then
  echo "formal_agreement: FAIL: the compiler accepts $holes case(s) whose run asks for something outside the declared row."
  show '$5 == "escapes" && $8 == "accept"'
  fail=1
fi
if [ "$suspects" -gt 0 ]; then
  echo "formal_agreement: FAIL: the compiler accepts $suspects case(s) the model refuses. Each is a hole on a path no run took, or a place where the model is coarser than the compiler."
  show '$2 == "refuse" && $5 == "inside" && $8 == "accept" && $3 !~ /:(unused|unseen)$/'
  fail=1
fi
if [ "$unsound_model" -gt 0 ]; then
  echo "formal_agreement: FAIL: in $unsound_model case(s) the model accepts a driver and every function it can reach, and the driver's run leaves its row, which the soundness theorem rules out: the generator, the judge or the run is wrong."
  show '(($2 == "accept" && $5 == "escapes") || $7 == "accepted-escape")'
  fail=1
fi
if [ "$stuck" -gt 0 ] || [ "$odd" -gt 0 ] || [ "$syntax" -gt 0 ]; then
  echo "formal_agreement: FAIL: the tool went wrong: $stuck case(s) whose run of the model got stuck, differs on the terms the checker was given, or is not the model's own run, $odd compiler exit(s) other than 0 and 1 or with no diagnostic named, $syntax generated file(s) with a lexical or a syntax error."
  show '(($7 != "ran" && $7 != "cut" && $7 != "long" && $7 != "accepted-escape") || ($8 != "accept" && $8 != "refuse") || $9 ~ /(^|,)[PL]-/)'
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
  if [ $((esc_read * 10)) -lt "$COUNT" ] || [ $((esc_print * 50)) -lt "$COUNT" ]; then
    echo "formal_agreement: FAIL: of $COUNT cases, $esc_read have a run that leaves its row by a read (fewer than 1 in 10 fails) and $esc_print by a print (fewer than 1 in 50 fails): the drivers or the judge of a run no longer find a signature that lies."
    fail=1
  fi
  if [ $((driver_first * 100)) -gt "$COUNT" ]; then
    echo "formal_agreement: FAIL: in $driver_first of $COUNT cases the model accepts every function and refuses a driver (more than 1 in 100): the drivers no longer keep what the signatures say, so a refusal by both sides shows nothing about the functions."
    show '$2 == "refuse" && $3 ~ /^d/'
    fail=1
  fi
  if [ $((narrowed * 4)) -lt "$COUNT" ]; then
    echo "formal_agreement: FAIL: $narrowed of $COUNT cases have a changed signature, fewer than 1 in 4: the generator no longer makes signatures lie."
    fail=1
  fi
  if [ $((arg_changed * 100)) -lt "$COUNT" ]; then
    echo "formal_agreement: FAIL: $arg_changed of $COUNT cases have a signature changed at a row in a type argument of a data type, fewer than 1 in 100: the run says nothing of how a data type varies in a type parameter."
    fail=1
  fi
  if [ $((data_apart * 8)) -lt "$COUNT" ]; then
    echo "formal_agreement: FAIL: in $data_apart of $COUNT cases a driver takes a result of a data type apart and applies or reads what it held, fewer than 1 in 8: a row written as an argument of a returned data type is one no run is held to."
    fail=1
  fi
  if [ $((data_used * 4)) -lt "$COUNT" ] || [ $((data_signed * 5)) -lt "$COUNT" ]; then
    echo "formal_agreement: FAIL: of $COUNT cases, $with_data have a data type, in $data_used a function uses one (fewer than 1 in 4 fails) and in $data_signed a signature names one (fewer than 1 in 5 fails): the generator no longer makes them, so the run says nothing of the rules for data types."
    fail=1
  fi
  if [ $((with_paths * 3)) -lt "$COUNT" ] || [ $((paths_signed * 3)) -lt "$with_paths" ] || [ $((paths_appended * 20)) -lt "$with_paths" ] || [ $((paths_accept * 5)) -lt "$with_paths" ] || [ $((paths_escape * 10)) -lt "$with_paths" ]; then
    echo "formal_agreement: FAIL: of $COUNT cases, $with_paths are of the path order (fewer than 1 in 3 fails); of those $paths_signed write a stem or an exact path in a signature (fewer than 1 in 3 fails), in $paths_appended a function appends to a parameter typed at a path pattern (fewer than 1 in 20 fails), $paths_accept are accepted by both (fewer than 1 in 5 fails) and $paths_escape have a run that leaves its row by a read (fewer than 1 in 10 fails): the run says little of the rules for paths."
    fail=1
  fi
  if [ $((ranged_used * 40)) -lt "$COUNT" ] || [ $((ranged_accept * 5)) -lt "$ranged_used" ] || [ $((ranged_refuse * 5)) -lt "$ranged_used" ]; then
    echo "formal_agreement: FAIL: of $COUNT cases, $with_ranged have a binder over patterns and in $ranged_used a function uses one (fewer than 1 in 40 fails); of those $ranged_accept are accepted by both and $ranged_refuse refused by both (fewer than 1 in 5 of either fails): the run says little of such a binder."
    fail=1
  fi
  if [ $((with_iface * 4)) -lt "$COUNT" ] || [ $((with_context * 20)) -lt "$COUNT" ] || [ $((context_used * 25)) -lt "$COUNT" ]; then
    echo "formal_agreement: FAIL: of $COUNT cases, $with_iface have an interface (fewer than 1 in 4 fails), $with_context a function under a context (fewer than 1 in 20 fails) and in $context_used such a function uses the method of its context (fewer than 1 in 25 fails): the generator no longer makes them, so the run says nothing of the rules for interfaces."
    fail=1
  fi
fi
# What an engine asks the runtime for (formal/effect-core/README.md, "What a
# program's run asks for"). A case exports `drives`, which applies its drivers in
# turn, and the generator writes beside it the lines the runtime's log would have
# for the model's runs of them. The cases the compiler accepts, up to $RUN_CASES in
# all, are imported by one program for each stream, which marks each case with a
# read of its name and runs on the bytecode machine, the tree evaluator and as a
# built binary, in a directory that has the directories the texts name and no file.
RUN_CASES="${FORMAL_AGREEMENT_RUN_CASES:-1000}"
requests() {
  r="$WORK/r$1"
  rm -rf "$r"
  mkdir -p "$r/src" "$r/up/up/up/up/up/up/cwd"
  cwd="$r/up/up/up/up/up/up/cwd"
  mkdir "$cwd/cfg" "$cwd/data" "$cwd/etc" "$cwd/a" "$cwd/b"
  awk -F "$TAB" '$8 == "accept" { print $1 }' "$WORK/s$1/joined.tsv" | while IFS= read -r p; do
    [ -f "$WORK/s$1/$p.log" ] && echo "$p"
  done | head -n "$2" > "$r/cases"
  : > "$r/want"
  : > "$r/src/imports"
  : > "$r/src/body"
  while IFS= read -r p; do
    cp "$WORK/s$1/$p.mdk" "$r/src/"
    echo "import $p as P${p#p}" >> "$r/src/imports"
    printf '  let _ = readFile "case %s"\n  let _ = P%s.drives ()\n' "$p" "${p#p}" >> "$r/src/body"
    printf 'call\treadFile\t=case %s\n' "$p" >> "$r/want"
    cat "$WORK/s$1/$p.log" >> "$r/want"
  done < "$r/cases"
  { cat "$r/src/imports"; printf '\nmain =\n'; cat "$r/src/body"; echo "  ()"; } > "$r/src/main.mdk"
  for engine in vm eval built; do
    case "$engine" in
      built)
        (cd "$cwd" && run_t 600 "$MEDAKA_BIN" build "$r/src/main.mdk" -o "$r/main.bin") > "$r/$engine.err" 2>&1 &&
          (cd "$cwd" && MEDAKA_PERFORMED_LOG="$r/$engine.log" run_t 300 "$r/main.bin") >> "$r/$engine.err" 2>&1 ;;
      *)
        (cd "$cwd" && MEDAKA_NO_RUN_CACHE=1 MEDAKA_PERFORMED_LOG="$r/$engine.log" run_t 600 "$MEDAKA_BIN" run --engine="$engine" "$r/src/main.mdk") > "$r/$engine.err" 2>&1 ;;
    esac || echo "$engine" >> "$r/stopped"
    [ -f "$r/$engine.log" ] || : > "$r/$engine.log"
    # The lines outside `begin` and `end` are the compiler's own calls.  Within them
    # nothing is left out, so that a call no case makes is a difference.
    awk -F "$TAB" -v on="$([ "$engine" = built ] && echo 1 || echo 0)" '
      $1 == "begin" { on = 1; next }
      $1 == "end" { on = 0; next }
      on && $0 !~ /^log [0-9]+$/' \
      "$r/$engine.log" > "$r/$engine.run"
  done
  # Asked: every call but the second one `load` makes for a path the authority in
  # force refused, with the case before it. Made: each read but the ones with
  # `refused` after them. Held: those second calls.
  by_case() { awk -F "$TAB" -v OFS="$TAB" '$3 ~ /^=case / { c = substr($3, 7) } { print c, $0 }'; }
  by_case < "$r/want" > "$r/model.asked"
  for engine in vm built; do
    grep -v "^refused\|^call${TAB}readFileBytes${TAB}" "$r/$engine.run" | by_case > "$r/$engine.asked"
  done
  for engine in vm eval built; do
    awk -F "$TAB" '
      $1 == "refused" { held = ""; next }
      { if (held != "") print held; held = "" }
      $2 == "readFile" { held = $0 }
      END { if (held != "") print held }' "$r/$engine.run" > "$r/$engine.made"
  done
  grep "readFileBytes" "$r/built.run" > "$r/held"
  : > "$r/done"
}
i=0
while [ "$i" -lt "$k" ]; do
  requests "$i" $(( (RUN_CASES + k - 1) / k )) &
  i=$((i + 1))
done
wait
run_cases=0; run_asked=0; run_held=0
i=0
while [ "$i" -lt "$k" ]; do
  r="$WORK/r$i"
  if [ ! -f "$r/done" ] || [ -f "$r/stopped" ]; then
    echo "formal_agreement: FAIL: requests, stream $i: the program of its cases did not build or did not run to its end ($(tr '\n' ' ' < "$r/stopped" 2>/dev/null))."
    tail -n 5 "$r"/*.err
    fail=1
  fi
  for pair in "model.asked vm.asked" "model.asked built.asked" "built.run vm.run" "built.made eval.made"; do
    left="${pair% *}"; right="${pair#* }"
    if ! cmp -s "$r/$left" "$r/$right"; then
      echo "formal_agreement: FAIL: requests, stream $i: \`$left\` and \`$right\` differ (asked: what the model's runs ask for, and every call an engine made; run: with the refusals; made: the reads it carried out). The first lines that do:"
      diff "$r/$left" "$r/$right" | head -6
      fail=1
    fi
  done
  # The theorem seen_granted (Frames/Refusal.lean): a path that is not empty and holds no `..` is refused by
  # no frame in a program that checks.
  if awk -F "$TAB" '$3 != "=" && $3 !~ /\.\./' "$r/held" | grep . > "$r/wrongly"; then
    echo "formal_agreement: FAIL: requests, stream $i: the runtime refused a path with no \`..\` in a program the compiler accepts:"
    head -5 "$r/wrongly"
    fail=1
  fi
  run_cases=$((run_cases + $(wc -l < "$r/cases")))
  run_asked=$((run_asked + $(wc -l < "$r/want") - $(wc -l < "$r/cases")))
  run_held=$((run_held + $(wc -l < "$r/held")))
  i=$((i + 1))
done
echo "requests: $run_asked reads and writes asked for by $run_cases accepted cases on each engine against the model's runs; $run_held reads refused by the authority in force"
if [ "$COUNT" -ge 200 ] && { [ $((run_cases * 5)) -lt "$COUNT" ] && [ "$run_cases" -lt $((RUN_CASES / 2)) ] || [ "$run_asked" -lt "$run_cases" ]; }; then
  echo "formal_agreement: FAIL: requests: too few cases or requests to show anything."
  fail=1
fi
if [ "$COUNT" -ge 2000 ] && [ "$run_cases" -ge 500 ] && [ "$run_held" -eq 0 ]; then
  echo "formal_agreement: FAIL: requests: the authority in force refused no read, so nothing shows that an engine is given any."
  fail=1
fi

# The goals an instance serves (formal/effect-core/README.md, "The goals an
# instance serves"). Each file holds a share of the cases; the compiler
# refuses a case with T-AUTHORITY at the line the model's table gives for it.
SV="$WORK/serves"
rm -rf "$SV"
mkdir -p "$SV"
if ! (cd "$DIR" && "$LAKE" env lean --run scripts/ServesCases.lean "$SV" "$JOBS") > "$SV/model.err" 2>&1; then
  cat "$SV/model.err"
  echo "formal_agreement: FAIL: instances: scripts/ServesCases.lean did not write its cases."
  exit 1
fi
i=0
while [ "$i" -lt "$JOBS" ]; do
  (
    for sv in "g$i" "h$i"; do
      MEDAKA_NO_CHECK_STORE=1 run_t 600 "$MEDAKA_BIN" check --json "$SV/$sv.mdk" > "$SV/$sv.json" 2> "$SV/$sv.err"
      echo "$?" > "$SV/$sv.rc"
    done
  ) &
  i=$((i + 1))
done
wait
: > "$SV/both"
for svt in "$SV"/*.tsv; do
  sv="$(basename "$svt" .tsv)"
  serves_codes="$(grep -o '"code": *"[A-Z0-9-]*"' "$SV/$sv.json" | grep -v '"T-AUTHORITY"' | sort -u | tr '\n' ' ')"
  if [ "$(cat "$SV/$sv.rc")" -gt 1 ] || [ -n "$serves_codes" ] || ! grep -q '"diagnostics"' "$SV/$sv.json"; then
    head -5 "$SV/$sv.err"
    echo "formal_agreement: FAIL: instances: \`medaka check\` of $sv.mdk exited $(cat "$SV/$sv.rc") and gave the codes '$serves_codes' beside T-AUTHORITY, or no list of diagnostics: the generated file is not what was meant."
    fail=1
  fi
  grep -o '"line": *[0-9]*' "$SV/$sv.json" | grep -o '[0-9]*$' | sort -un > "$SV/$sv.lines"
  awk -F "$TAB" -v lines="$SV/$sv.lines" 'BEGIN { while ((getline l < lines) > 0) bad[l] = 1 } { print (($1 in bad) ? 0 : 1) "\t" $2 "\t" $3 }' "$svt" >> "$SV/both"
done
serves_all="$(grep -c . "$SV/both" || true)"
serves_yes="$(awk -F "$TAB" '$2 == 1' "$SV/both" | wc -l | tr -d ' ')"
serves_loose="$(awk -F "$TAB" '$1 == 1 && $2 == 0' "$SV/both" | wc -l | tr -d ' ')"
serves_strict="$(awk -F "$TAB" '$1 == 0 && $2 == 1' "$SV/both" | wc -l | tr -d ' ')"
echo "instances: $serves_all instances and goals at a narrower authority against EffectCore.serves, $serves_yes served"
if [ "$serves_loose" -gt 0 ] || [ "$serves_strict" -gt 0 ]; then
  echo "formal_agreement: FAIL: instances: the compiler lets an instance serve $serves_loose goal(s) the model says it does not (each is an authority that escapes) and refuses $serves_strict it does serve. The first (compiler, model, case):"
  awk -F "$TAB" '$1 != $2' "$SV/both" | head -5
  fail=1
fi
if [ "$serves_yes" -lt 100 ] || [ $((serves_all - serves_yes)) -lt 1000 ]; then
  echo "formal_agreement: FAIL: instances: $serves_yes of $serves_all goals are served: too few on one side to show anything."
  fail=1
fi

# The path order (formal/effect-core/README.md, "Paths"). The model says of a
# text whether the checker takes it to be within the pattern `d/*`
# (`Path.within`) and whether the run carries a read of it out in a given
# working directory (`Frames.Ev.granted`): its theorems put the first within
# the second. Here the compiler and the runtime are asked the same, of a lead
# and then every name over `a`, `.` and `/` up to a length:
#   * seen: one function for each name reads the lead and the name as one
#     literal under the bound, and `medaka check` accepts the function or
#     refuses it with T-EFFECT-LEAK;
#   * run: a program reads the lead, which the checker sees, and then a name
#     it does not, under the bound, and a read the bound refuses is
#     `NotCapable`. The runtime holds such a read to what its lead begins,
#     a directory or a stem in one, and to the row; the model puts the same
#     two in force.
# Each shape runs in a directory of its own named `a`, so that a name can
# climb out of the working directory and come back in by its name.
PATH_LEN="${FORMAL_AGREEMENT_PATH_LENGTH:-7}"
path_names=0
seen_names=0
mkdir -p "$WORK/paths"
PATHS_ROOT="$(cd "$WORK/paths" && pwd -P)"
# $1 a name for the shape, $2 the directory of the pattern the program
# declares, $3 the lead, $4 `run`, or `-` for a lead the checker lets no
# unseen name follow (the shape is then judged seen only),
# $5 `few` where the runtime refuses few names of the shape by its nature, or
# `binder` where the program passes the lead, without the `/` it ends in, as an exact path
# to a function with a pattern-ranging binder, which appends the `/` and the name: the path
# closes to the pattern of its directory, and the frames are those of the lead.
path_shape() {
  pw="$PATHS_ROOT/$1"
  rm -rf "$pw"
  mkdir -p "$pw/a/d/a"
  printf in > "$pw/a/d/a/a"
  printf out > "$pw/a/a"
  cwd="$pw/a"
  if ! (cd "$DIR" && "$LAKE" env lean --run scripts/PathCases.lean "$cwd" "$2" "$3" "$PATH_LEN") > "$pw/model.seen" 2> "$pw/model.err"; then
    cat "$pw/model.err"
    echo "formal_agreement: FAIL: paths, $1: the model did not list its verdicts."
    fail=1
    return
  fi
  shape_names="$(wc -l < "$pw/model.seen" | tr -d ' ')"
  if [ "$shape_names" -lt 1000 ] || grep -qv "^[01]$TAB[01]$TAB[01]$TAB=" "$pw/model.seen"; then
    echo "formal_agreement: FAIL: paths, $1: the model lists $shape_names lines, too few to show anything or not all of them verdicts."
    fail=1
    return
  fi

  # Seen: function k is on lines 2k-1 and 2k, and a diagnostic names its line from 0.
  awk -F "$TAB" -v d="$2" -v lead="$3" '{ printf "f%d : Unit -> <FileRead \"%s/*\"> Result String String\nf%d _ = readFile \"%s%s\"\n", NR, d, NR, lead, substr($4, 2) }' "$pw/model.seen" > "$pw/seen.mdk"
  echo 'main = println "seen"' >> "$pw/seen.mdk"
  (cd "$cwd" && MEDAKA_NO_CHECK_STORE=1 run_t 600 "$MEDAKA_BIN" check --json ../seen.mdk) > "$pw/seen.json" 2> "$pw/seen.err"
  seen_rc=$?
  other_codes="$(grep -o '"code": *"[A-Z0-9-]*"' "$pw/seen.json" | grep -v 'T-EFFECT-LEAK' | sort -u | tr '\n' ' ')"
  if [ "$seen_rc" -gt 1 ] || [ -n "$other_codes" ] || ! grep -q '"diagnostics"' "$pw/seen.json"; then
    head -5 "$pw/seen.err"
    echo "formal_agreement: FAIL: paths, $1: \`medaka check\` of the seen texts exited $seen_rc and gave the codes '$other_codes' beside T-EFFECT-LEAK, or no list of diagnostics: the generated file is not what was meant."
    fail=1
    return
  fi
  grep -o '"line": *[0-9]*' "$pw/seen.json" | grep -o '[0-9]*$' | sort -un > "$pw/seen.lines"
  # The refused lines are read before the first record, so that a file with none in it is not taken for the model's.
  awk -F "$TAB" -v lines="$pw/seen.lines" 'BEGIN { while ((getline l < lines) > 0) bad[int(l / 2) + 1] = 1 } { print ((NR in bad) ? 0 : 1) "\t" $0 }' "$pw/model.seen" > "$pw/seen.both"
  seen_loose="$(awk -F "$TAB" '$1 == 1 && $2 == 0' "$pw/seen.both" | wc -l | tr -d ' ')"
  seen_strict="$(awk -F "$TAB" '$1 == 0 && $2 == 1' "$pw/seen.both" | wc -l | tr -d ' ')"
  seen_unheld="$(awk -F "$TAB" '$1 == 1 && $4 == 0' "$pw/seen.both" | wc -l | tr -d ' ')"
  if [ "$seen_loose" -gt 0 ] || [ "$seen_strict" -gt 0 ]; then
    echo "formal_agreement: FAIL: paths, $1, seen: under \"$2/*\", of \"$3\" and a name as one literal, the compiler accepts $seen_loose texts the model's checker refuses ($seen_unheld of the texts it accepts are ones the model's runtime does not admit here: each of those is a hole, or the model is wrong) and refuses $seen_strict the model's checker accepts. The first (compiler, the model's checker, its pattern, its runtime, name):"
    awk -F "$TAB" '$1 != $2' "$pw/seen.both" | head -5
    fail=1
  fi
  seen_refused="$(awk -F "$TAB" '$2 == 0' "$pw/seen.both" | wc -l | tr -d ' ')"
  if [ "$seen_refused" -lt 50 ] || [ $((shape_names - seen_refused)) -lt 20 ]; then
    echo "formal_agreement: FAIL: paths, $1, seen: the model's checker refuses $seen_refused of $shape_names texts: too few on one side to show anything."
    fail=1
  fi
  seen_names=$((seen_names + shape_names))
  [ "$4" != "-" ] || return 0

  # Run.
  if ! (cd "$DIR" && "$LAKE" env lean --run scripts/PathCases.lean "$cwd" "$2" "$3" "$PATH_LEN" held) > "$pw/model" 2> "$pw/model.err"; then
    cat "$pw/model.err"
    echo "formal_agreement: FAIL: paths, $1: the model did not list which reads it carries out."
    fail=1
    return
  fi
  cut -f2 "$pw/model" > "$pw/names"
  reads="readFile (\"$3\" ++ name)"
  [ "${5:-}" != "binder" ] || reads="beneath \"${3%/}\" name"
  cat > "$cwd/case.mdk" <<PATHS_EOF
import fs.{readFile}
import io_error.{IoError, Kind(..)}
import string.{lines, stripPrefix}

beneath : (root : String @FileRead*) -> String -> <FileRead root> Result IoError String
beneath root name = readFile (root ++ "/" ++ name)

within : String -> <FileRead "$2/*"> Bool
within name = match $reads
  Ok _ => True
  Err e => match e.kind
    NotCapable => False
    _ => True

verdict : String -> <FileRead "$2/*", Stdout> Unit
verdict line = match stripPrefix "=" line
  Some name => println ((if within name then "1" else "0") ++ "\t=" ++ name)
  None => ()

main = each verdict (lines (readAll ()))
PATHS_EOF
  if ! (cd "$cwd" && run_t 300 "$MEDAKA_BIN" build case.mdk -o case.bin) > "$pw/build.log" 2>&1; then
    head -20 "$pw/build.log"
    echo "formal_agreement: FAIL: paths, $1: the program did not build."
    fail=1
    return
  fi
  for engine in vm eval built; do
    case "$engine" in
      vm) (cd "$cwd" && MEDAKA_NO_RUN_CACHE=1 run_t 600 "$MEDAKA_BIN" run case.mdk) < "$pw/names" > "$pw/$engine.out" 2> "$pw/$engine.err" ;;
      eval) (cd "$cwd" && MEDAKA_NO_RUN_CACHE=1 run_t 600 "$MEDAKA_BIN" run --engine=eval case.mdk) < "$pw/names" > "$pw/$engine.out" 2> "$pw/$engine.err" ;;
      built) (cd "$cwd" && run_t 600 ./case.bin) < "$pw/names" > "$pw/$engine.out" 2> "$pw/$engine.err" ;;
    esac
    if ! cmp -s "$pw/model" "$pw/$engine.out"; then
      paste "$pw/model" "$pw/$engine.out" > "$pw/$engine.both"
      loose="$(awk -F "$TAB" '$1 == 0 && $3 == 1' "$pw/$engine.both" | wc -l | tr -d ' ')"
      strict="$(awk -F "$TAB" '$1 == 1 && $3 == 0' "$pw/$engine.both" | wc -l | tr -d ' ')"
      echo "formal_agreement: FAIL: paths, $1, run on $engine: under \"$2/*\", reading \"$3\" and a name, the runtime admits $loose names the model refuses (each is a read the bound does not hold, or the model is wrong) and refuses $strict the model admits (the model says more than the runtime does); the lines differ or the program stopped. The first:"
      awk -F "$TAB" '$1 != $3 || $2 != $4' "$pw/$engine.both" | head -5
      head -5 "$pw/$engine.err"
      fail=1
    fi
  done
  shape_refused="$(grep -c '^0' "$pw/model")"
  refused_floor=50
  [ "${5:-}" != "few" ] || refused_floor=1
  if [ "$shape_refused" -lt "$refused_floor" ] || [ $((shape_names - shape_refused)) -lt 50 ]; then
    echo "formal_agreement: FAIL: paths, $1, run: the model refuses $shape_refused of $shape_names names: too few on one side to show anything."
    fail=1
  fi
  path_names=$((path_names + shape_names))
}
path_shape plain d d/ run
path_shape dot d ./d/ run
path_shape slashes d d// run
path_shape dotted-pattern ./d d/ run
path_shape below d d/a/ run
path_shape nested d/a d/a/ run
path_shape here . ./ run
path_shape absolute "$PATHS_ROOT/absolute/a/d" "$PATHS_ROOT/absolute/a/d/" run
path_shape root "" / run few
path_shape up .. ../ run
path_shape up-named ../a ../a/ run
path_shape pops d/.. d/../ run
path_shape pops-below d/.. d/../a/ run
path_shape stem d d/a run
path_shape stem-here . a run
path_shape stem-dot . .a run
path_shape stem-up .. ../a run
path_shape stop-dot d d/. run
path_shape binder d d/ run binder
path_shape binder-up .. ../ run binder
path_shape binder-pops d/.. d/../ run binder
path_shape bare d d -
path_shape apart a "" -
path_shape root-dots "" /../ -
echo "paths: $seen_names texts seen by the compiler against Path.within; $path_names names read on each of 3 engines against Frames.Ev.granted"

# The appends the checker does not see whole (formal/effect-core/README.md,
# "Paths"). A function is on two lines, and the model's table gives the first.
UN="$WORK/unseen"
rm -rf "$UN"
mkdir -p "$UN"
if ! (cd "$DIR" && "$LAKE" env lean --run scripts/UnseenCases.lean "$UN" 5) > "$UN/model.err" 2>&1; then
  cat "$UN/model.err"
  echo "formal_agreement: FAIL: appends: scripts/UnseenCases.lean did not write its cases."
  exit 1
fi
MEDAKA_NO_CHECK_STORE=1 run_t 600 "$MEDAKA_BIN" check --json "$UN/unseen.mdk" > "$UN/out.json" 2> "$UN/out.err"
un_rc=$?
un_codes="$(grep -o '"code": *"[A-Z0-9-]*"' "$UN/out.json" | grep -Ev '"(T-EFFECT-LEAK|T-AUTHORITY)"' | sort -u | tr '\n' ' ')"
if [ "$un_rc" -gt 1 ] || [ -n "$un_codes" ] || ! grep -q '"diagnostics"' "$UN/out.json"; then
  head -5 "$UN/out.err"
  echo "formal_agreement: FAIL: appends: \`medaka check\` exited $un_rc and gave the codes '$un_codes' beside T-EFFECT-LEAK and T-AUTHORITY, or no list of diagnostics: the generated file is not what was meant."
  fail=1
fi
grep -o '"line": *[0-9]*' "$UN/out.json" | grep -o '[0-9]*$' | sort -un > "$UN/lines"
awk -F "$TAB" -v lines="$UN/lines" 'BEGIN { while ((getline l < lines) > 0) bad[l] = 1 } { print ((($1 in bad) || (($1 + 1) in bad)) ? 0 : 1) "\t" $2 "\t" $3 "\t" $4 "\t" $5 }' "$UN/unseen.tsv" > "$UN/both"
un_all="$(grep -c . "$UN/both" || true)"
un_yes="$(awk -F "$TAB" '$2 == 1' "$UN/both" | wc -l | tr -d ' ')"
un_loose="$(awk -F "$TAB" '$1 == 1 && $2 == 0' "$UN/both" | wc -l | tr -d ' ')"
un_strict="$(awk -F "$TAB" '$1 == 0 && $2 == 1' "$UN/both" | wc -l | tr -d ' ')"
echo "appends: $un_all paths the checker does not see whole against ATm.cat, $un_yes within the signature's pattern"
if [ "$un_loose" -gt 0 ] || [ "$un_strict" -gt 0 ]; then
  echo "formal_agreement: FAIL: appends: the compiler accepts $un_loose path(s) the model takes to be outside the pattern and refuses $un_strict it takes to be within. The first (compiler, model, shape, pattern, text):"
  awk -F "$TAB" '$1 != $2' "$UN/both" | head -5
  fail=1
fi
# Each large shape on its own too: a shape one side of which is empty says nothing.
un_thin="$(awk -F "$TAB" '{ n[$3]++; y[$3] += $2 } END { for (k in n) if (n[k] >= 300 && (y[k] < 50 || n[k] - y[k] < 50)) printf "%s (%d of %d); ", k, y[k], n[k] }' "$UN/both")"
if [ -n "$un_thin" ]; then
  echo "formal_agreement: FAIL: appends: fewer than 50 paths on one side of a shape of 300 or more (within, all): $un_thin"
  fail=1
fi
if [ "$un_yes" -lt 1000 ] || [ $((un_all - un_yes)) -lt 1000 ]; then
  echo "formal_agreement: FAIL: appends: $un_yes of $un_all paths are within their pattern: too few on one side to show anything."
  fail=1
fi

[ "$fail" -eq 0 ] || exit 1

echo "formal_agreement: ok"
