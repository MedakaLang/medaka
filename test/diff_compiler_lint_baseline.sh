#!/bin/sh
# LINT ENFORCEMENT FLOOR: the count-baseline ratchet and the max-ratchet CI twin,
# both asserted where `--no-verify` / a hookless clone cannot route around them
# (#2619 baseline; #2642 the max-ratchet twin; #2528 the shared roots).
#
# `.githooks/pre-commit` enforces, per STAGED file, a MAX RATCHET for every gated
# rule (any NEW finding fails the commit), a per-file COUNT ratchet for every
# baselined rule (the tree is not yet clean of it), and a project-wide scan for
# the gated rules that compare a body against other files. The hook refuses a
# staged file outside those roots only for the cross-file errors its commit adds
# (test/precommit_cross_ratchet.awk, asserted in assertion 3); this gate has no
# such allowance. All three are
# per-commit and all three are bypassable: `git commit --no-verify` skips every
# hook, and a hook is not installed at all in a fresh clone. This gate makes the
# whole-tree assertion where neither can be routed around -- on every PR:
#
#   1. THE MAX-RATCHET CI TWIN: ONE `medaka lint --baseline` invocation checks the
#      baselined rules AND every gated per-file rule, including the same-file
#      arm of a rule that also has a cross-file tier (it shares the rule's name,
#      so naming the rule selects both). Gated rules have no row in
#      test/lint_baseline.toml, so the baseline's own invariant ("a file that HAS
#      findings for a rule but no row is a violation") makes ANY finding under a
#      gated rule fail here too -- folded into one pass rather than a second
#      full-tree lint run. It covers the SAME roots the hook can lint: every
#      top-level directory holding a tracked .mdk outside test/.
#   2. THE CROSS-FILE MAX RATCHET: a separate `--deny` pass over CROSS_ROOTS for
#      the gated rules that have a cross-file tier. It is separate because it has
#      to be: `--baseline` promotes PER-FILE findings, and a cross-file rule's
#      findings come from a whole-target-set tier the baseline never sees (#2861).
#
#   Both passes take test/lint_path_exempt.toml via `--exempt`, and assertion 0
#   bounds that table: every row names in `pinned-by` the pds/test/constant_time_*.sh
#   gate (or the lease replay) that pins its file, and carries a reason.
#
# The rule lists come from the binary (`medaka lint --list-rules --names`), never
# from this file or the hook: a rule cannot exist without registry metadata, so
# "every rule is enforced by something" holds by construction, and a new rule is
# enforced the moment it is registered. The hook derives the same lists the same
# way, so the two cannot drift.
#
# WHAT IT PROVES: no baselined-rule count exceeds its pinned row, no gated
# per-file rule has ANY finding anywhere under the lint roots, and no cross-file
# rule has ANY finding under CROSS_ROOTS. A count that FELL is fine -- the
# baseline is a ceiling, not an equality.
#
# WHAT IT DOES NOT PROVE, and the reason `make dup-census` exists: a cross-file
# rule reporting zero is not the same as the tree having no duplicates. The zero
# can be manufactured entirely by inline suppressions. The count those
# suppressions hide is reported by test/dup_suppression_census.sh, which this
# gate deliberately does NOT assert on -- it is a debt ledger, not a floor. Nor
# does it prove a rule is right, or that the pinned counts are ones anyone wants.
#
# Usage:  sh test/diff_compiler_lint_baseline.sh            # CHECK (the gate)
#         sh test/diff_compiler_lint_baseline.sh --write    # REGENERATE the file
#
# --write is the ONLY sanctioned way a baselined count moves. Hand-editing a
# row is how a baseline stops describing the tree, at which point it reports
# green about a state that never existed.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MEDAKA="$ROOT/medaka"
BASELINE_REL="test/lint_baseline.toml"
BASELINE="$ROOT/$BASELINE_REL"
# The hand-written path exemption table; both assertions below pass it.
EXEMPT_REL="test/lint_path_exempt.toml"
EXEMPT="$ROOT/$EXEMPT_REL"
# Narrower than the per-file roots on purpose: the other projects carry cross-file
# findings that are not yet drained (#2881). Keep in step with the hook.
CROSS_ROOTS="compiler stdlib sqlite"

[ -x "$MEDAKA" ] || { echo "build native first: make medaka (missing $MEDAKA)"; exit 2; }

# The baseline keys on paths relative to the working directory, so every
# invocation of it -- this gate's and the hook's -- runs at the repo root.
cd "$ROOT" || exit 2

# The project index shards go under a scratch directory, not into every linted
# root's .medaka/ (gitignored, so a leftover is invisible to git status).
LINT_CACHE_SCRATCH="$(mktemp -d)"
trap 'rm -rf "$LINT_CACHE_SCRATCH"' EXIT INT TERM
MEDAKA_LINT_CACHE_DIR="$LINT_CACHE_SCRATCH"
export MEDAKA_LINT_CACHE_DIR

rule_names() { "$MEDAKA" lint --list-rules --names "$@" 2>/dev/null; }
. "$ROOT/test/lint_rule_lists.sh"

# The derivation must survive an empty baselined set (the last baselined rule
# drained) and an empty cross set: no dangling comma in --only.  Checked against
# scratch registry listings, since the real registry has both kinds today.
derive_selftest() {
  (
    rule_names() {
      case "$*" in
        "--ratchet=gated --tier=cross") printf '%s\n' $FAKE_CROSS ;;
        "--ratchet=baselined") printf '%s\n' $FAKE_BASELINED ;;
        "--ratchet=gated") printf '%s\n' $FAKE_GATED ;;
      esac
    }
    FAKE_GATED="rule-a rule-dup rule-b"
    FAKE_CROSS="rule-dup"
    FAKE_BASELINED=""
    derive_lint_rules
    [ "$LINT_ONLY" = "rule-a,rule-b,rule-dup" ] || { echo "empty baselined: --only=$LINT_ONLY"; exit 1; }
    FAKE_BASELINED="rule-z"
    derive_lint_rules
    [ "$LINT_ONLY" = "rule-a,rule-b,rule-dup,rule-z" ] || { echo "baselined: --only=$LINT_ONLY"; exit 1; }
    FAKE_CROSS=""
    FAKE_GATED="rule-a"
    FAKE_BASELINED=""
    derive_lint_rules
    [ "$LINT_ONLY" = "rule-a" ] || { echo "no cross, no baselined: --only=$LINT_ONLY"; exit 1; }
  )
}
derive_selftest || { echo "FAIL: lint rule-list derivation (test/lint_rule_lists.sh)"; exit 1; }

derive_lint_rules
CROSS="$LINT_CROSS"
RULES="$LINT_BASELINED"
ONLY="$LINT_ONLY"
[ -n "$LINT_DENY" ] || { echo "could not list the gated lint rules from $MEDAKA"; exit 2; }

# Every .mdk outside test/, by name and not by directory: `medaka lint <dir>` walks
# what is on disk, build output under playground/dist/ included (#4941). An untracked
# file is linted, an ignored one is not.
targets="$(git ls-files -co --exclude-standard -- '*.mdk' ':(exclude)test/**' | LC_ALL=C sort -u |
  while IFS= read -r t; do [ ! -f "$t" ] || printf '%s ' "$t"; done)"
roots="$(printf '%s' "$targets" | tr ' ' '\n' | sed -n 's,/.*,,p' | sort -u | tr '\n' ' ')"
[ -n "$targets" ] || { echo "no lint targets found under $ROOT"; exit 2; }

if [ "${1:-}" = "--write" ]; then
  # shellcheck disable=SC2086
  "$MEDAKA" lint --internal --write-baseline="$BASELINE_REL" --only="${RULES:-$LINT_DENY}" $targets || exit 1
  echo "-- regenerated $BASELINE_REL; review 'git diff $BASELINE_REL' before committing"
  exit 0
fi

if [ ! -f "$BASELINE" ]; then
  echo "FAIL: missing $BASELINE_REL"
  echo "  regenerate: sh test/diff_compiler_lint_baseline.sh --write"
  exit 1
fi

# ── assertion 0: the exemption table is not a general escape hatch ──────────
# Every row must carry a non-empty reason and a `pinned-by` naming the
# pds/test/constant_time_*.sh gate, or test/process_authority_fixtures/lease_replay.py,
# that pins its file. That script must name the
# file on a non-comment line (a manifest or anchor), or, for a file the script
# pins only through the emitted IR closure it checks, the row's reason must say
# so. `medaka lint` checks the reason too; this gate also says WHICH files may be
# exempt at all.
[ -f "$EXEMPT" ] || { echo "FAIL: missing $EXEMPT_REL"; exit 1; }
exempt_rows="$(awk '
  function flush() { if (n) print file "\t" reason "\t" pinned; file = ""; reason = ""; pinned = "" }
  /^\[\[entry\]\]/ { flush(); n++; next }
  /^file = "/ { v = $0; sub(/^file = "/, "", v); sub(/"$/, "", v); file = v }
  /^reason = "/ { v = $0; sub(/^reason = "/, "", v); sub(/"$/, "", v); gsub(/^ +| +$/, "", v); reason = v }
  /^pinned-by = "/ { v = $0; sub(/^pinned-by = "/, "", v); sub(/"$/, "", v); pinned = v }
  END { flush() }' "$EXEMPT")"
exempt_entries="$(grep -c '^\[\[entry\]\]' "$EXEMPT")"
exempt_bad=0
exempt_checked=0
tab="$(printf '\t')"
while IFS="$tab" read -r f why by; do
  [ -n "$f" ] || continue
  exempt_checked=$((exempt_checked + 1))
  case "$by" in
    pds/test/constant_time_*.sh | test/process_authority_fixtures/lease_replay.py) [ -f "$ROOT/$by" ] || by="" ;;
    *) by="" ;;
  esac
  if [ -z "$why" ]; then
    echo "FAIL: $EXEMPT_REL row for $f has no reason"
    exempt_bad=1
  elif [ -z "$by" ]; then
    echo "FAIL: $EXEMPT_REL row for $f needs pinned-by = an existing pds/test/constant_time_*.sh or test/process_authority_fixtures/lease_replay.py"
    exempt_bad=1
  elif ! grep -v '^[[:space:]]*#' "$ROOT/$by" | grep -qF "$f"; then
    case "$why" in
      *"emitted closure pinned by $by"*) ;;
      *)
        echo "FAIL: $EXEMPT_REL exempts $f, but $by names it on no non-comment line"
        echo "  and the row's reason does not say it is in the emitted closure $by pins."
        exempt_bad=1
        ;;
    esac
  fi
done <<EOF_ROWS
$exempt_rows
EOF_ROWS
if [ "$exempt_checked" -ne "$exempt_entries" ]; then
  echo "FAIL: $EXEMPT_REL has $exempt_entries row(s) but $exempt_checked carry a file"
  exempt_bad=1
fi
if [ "$exempt_bad" -ne 0 ]; then
  echo "  The table is for bytes a constant-time gate pins. Fix the finding or"
  echo "  silence it inline with '-- lint-disable-next-line <rule>' instead."
  exit 1
fi

# ── assertion 0b: the derived list of byte-pinned paths is current ──────────
# test/pinned_paths.txt is what a drain's census (test/pinned_paths.sh --census)
# reads; a stale list is a census that silently misses a pinned file.
sh "$ROOT/test/pinned_paths.sh" || exit 1
# Census mode against the real table must be clean and silent for a gated rule,
# and must refuse (non-zero) when the lint run itself fails.
census_rule="${LINT_DENY%%,*}"
census_out="$(sh "$ROOT/test/pinned_paths.sh" --census "$census_rule" 2>&1)"
census_status=$?
if [ "$census_status" -ne 0 ] || [ -n "$census_out" ]; then
  echo "FAIL: pinned_paths.sh --census $census_rule exited $census_status with output:"
  echo "$census_out"
  exit 1
fi
census_wrap="$(mktemp)"
printf '#!/bin/sh\ncase "$1" in\n  lint) case "$2" in --list-rules) exec "%s" "$@" ;; *) exit 3 ;; esac ;;\n  *) exec "%s" "$@" ;;\nesac\n' "$MEDAKA" "$MEDAKA" >"$census_wrap"
chmod +x "$census_wrap"
if MEDAKA="$census_wrap" sh "$ROOT/test/pinned_paths.sh" --census "$census_rule" >/dev/null 2>&1; then
  echo "FAIL: pinned_paths.sh --census reported success when lint exited 3"
  rm -f "$census_wrap"
  exit 1
fi
rm -f "$census_wrap"

# ── assertion 1: count-baseline ratchet + the max-ratchet CI twin ───────────
log="$(mktemp)"
# shellcheck disable=SC2086
"$MEDAKA" lint --internal --exempt="$EXEMPT" --baseline="$BASELINE_REL" --only="$ONLY" $targets >"$log" 2>&1
status=$?

if [ "$status" -ne 0 ]; then
  echo "FAIL: lint baseline/max-ratchet violated ($ONLY)"
  echo ""
  grep 'medaka lint: baseline:' "$log" || cat "$log"
  echo ""
  echo "  A baselined rule's per-file count may only FALL; a GATED rule may"
  echo "  never fire at all. Remove the new finding(s), or silence an"
  echo "  intentional one with an inline"
  echo "  '-- lint-disable-next-line <rule>' directive above the site."
  echo "  A baselined count that legitimately moves is re-pinned by"
  echo "  REGENERATING:"
  echo "    sh test/diff_compiler_lint_baseline.sh --write"
  rm -f "$log"
  exit 1
fi

# ── assertion 2: the CROSS-FILE max ratchet ─────────────────────────────────
# A cross-file rule compares a body against OTHER files, so its findings are
# produced by a tier that runs once over the whole target set rather than per
# file. That tier is not reached by `--baseline` and its findings are WARNINGS,
# which exit 0. `--deny` is the promotion channel that DOES reach it, and it is
# the channel the hook's cross-file check uses, so the two agree by construction.
crosstargets=""
for r in $CROSS_ROOTS; do
  [ -d "$ROOT/$r" ] && crosstargets="$crosstargets $r"
done
crosslog="$(mktemp)"
crossstatus=0
if [ -n "$CROSS" ] && [ -n "$crosstargets" ]; then
  # shellcheck disable=SC2086
  "$MEDAKA" lint --internal --exempt="$EXEMPT" --only="$CROSS" --deny="$CROSS" $crosstargets >"$crosslog" 2>&1
  crossstatus=$?
fi

if [ "$crossstatus" -ne 0 ]; then
  echo "FAIL: cross-file lint rule(s) fired ($CROSS)"
  echo ""
  grep '^error:\|^warning:' "$crosslog" || cat "$crosslog"
  echo ""
  echo "  A cross-file rule may never fire at all. Remove the duplicate, or --"
  echo "  if the duplication is deliberate -- silence it at the site with"
  echo "  '-- lint-disable-next-line <rule>' AND a comment stating the"
  echo "  constraint that forced it. An issue number is not a reason."
  echo "  What the suppressions currently hide: make dup-census"
  rm -f "$log" "$crosslog"
  exit 1
fi

rm -f "$log" "$crosslog"

# ── assertion 3: the hook's allowance for a staged file outside the roots ───
# `.githooks/pre-commit` passes over a cross-file error that involves a staged
# file outside CROSS_ROOTS when the lint of a parent's blobs prints the same
# error; test/precommit_cross_ratchet.awk makes that decision. Cases a-i and m-o run
# it on lint output written here, cases j-l and p-r run the hook itself in a scratch
# repository, and the last row runs the awk on the real tree.
RATCHET_AWK="$ROOT/test/precommit_cross_ratchet.awk"
[ -f "$RATCHET_AWK" ] || { echo "FAIL: missing test/precommit_cross_ratchet.awk"; exit 1; }
rdir="$(mktemp -d)"
trap 'rm -rf "$LINT_CACHE_SCRATCH" "$rdir"' EXIT INT TERM
dupmsg() { # <fn> <file:line:col> <other file>
  printf "error: %s: [rule-duplicate-body] function '%s' has a body structurally identical to a definition in %s — consolidate into a shared module\n" "$2" "$1" "$3"
}
# <staged lint output> <HEAD lint output or ""> -> the awk's decisions
ratchet() {
  awk -v staged=" out/p.mdk " -v outroot=" out/p.mdk " -v headfile="$2" \
    -v prefix="$rdir/head/" -f "$RATCHET_AWK" "$1"
}
ratchet_expect() { # <case> <got> <want>
  if [ "$2" != "$3" ]; then
    echo "FAIL: precommit_cross_ratchet.awk case $1"
    echo "  want:"
    printf '%s\n' "$3" | sed 's/^/    /'
    echo "  got:"
    printf '%s\n' "$2" | sed 's/^/    /'
    exit 1
  fi
}
pair() { # <fn> <line in out/p.mdk> <line in lib/q.mdk> <path prefix of out/p.mdk>
  dupmsg "$1" "$4out/p.mdk:$2:1" "lib/q.mdk"
  dupmsg "$1" "lib/q.mdk:$3:1" "$4out/p.mdk"
}
{ echo "cross-file:"; pair f 10 20 ""; } >"$rdir/a.staged"
{ echo "cross-file:"; pair f 12 25 "$rdir/head/"; } >"$rdir/a.head"
ratchet_expect "a (the same pair at other lines passes)" \
  "$(ratchet "$rdir/a.staged" "$rdir/a.head" | sort)" \
  "I out/p.mdk
I out/p.mdk
P out/p.mdk
P out/p.mdk"
{ echo "cross-file:"; pair f 10 20 ""; pair g 30 40 ""; } >"$rdir/b.staged"
ratchet_expect "b (only the added pair blocks)" \
  "$(ratchet "$rdir/b.staged" "$rdir/a.head" | sed -n 's/^B //p' | sort)" \
  "lib/q.mdk:40:1
out/p.mdk:30:1"
{ echo "cross-file:"; dupmsg f lib/q.mdk:20:1 lib/r.mdk; dupmsg f lib/r.mdk:5:1 lib/q.mdk; } >"$rdir/c.staged"
ratchet_expect "c (a pair inside the roots blocks)" \
  "$(ratchet "$rdir/c.staged" "$rdir/c.staged" | sed -n 's/^B //p' | sort)" \
  "lib/q.mdk:20:1
lib/r.mdk:5:1"
: >"$rdir/empty"
ratchet_expect "d (a new file has no earlier errors)" \
  "$(ratchet "$rdir/a.staged" "$rdir/empty" | sed -n 's/^B //p' | sort)" \
  "lib/q.mdk:20:1
out/p.mdk:10:1"
printf 'cross-file:\nerror: lib/q.mdk: [rule-duplicate-body] no location\n' >"$rdir/e.staged"
ratchet_expect "e (an error with no location blocks)" \
  "$(ratchet "$rdir/e.staged" "$rdir/e.staged" | sed -n 's/^B //p')" \
  "(finding without a location)"
printf "error: out/p.mdk:3:1: [rule-x] function 'f' is bad\ncross-file:\n" >"$rdir/f.staged"
ratchet_expect "f (an error outside the cross-file section blocks)" \
  "$(ratchet "$rdir/f.staged" "$rdir/f.staged" | sed -n 's/^B //p')" \
  "out/p.mdk:3:1"

# Two staged files outside the roots that are a pair with each other: each error
# names both, so the hook lints both parents' blobs and finds the pair again.
{ echo "cross-file:"; dupmsg f out/p.mdk:10:1 out/r.mdk; dupmsg f out/r.mdk:5:1 out/p.mdk; } >"$rdir/g.staged"
ratchet_expect "g (an error names every staged file outside the roots it involves)" \
  "$(awk -v staged=" out/p.mdk out/r.mdk " -v outroot=" out/p.mdk out/r.mdk " -v headfile= -v prefix= \
    -f "$RATCHET_AWK" "$rdir/g.staged")" \
  "I out/p.mdk
I out/r.mdk
B out/p.mdk:10:1
I out/r.mdk
I out/p.mdk
B out/r.mdk:5:1"
# Two parents, as in a merge. Each prints the pair once under its own prefix, so
# the staged tree may print it once: an equal line counts as often as the parent
# that prints it most, not as often as all parents together.
{ echo "cross-file:"; pair f 12 25 "$rdir/other/"; } >"$rdir/h.other"
ratchet_parents() { # <staged lint output> -> the awk's decisions against both parents
  awk -v staged=" out/p.mdk " -v outroot=" out/p.mdk " -v headfile="$rdir/a.head $rdir/h.other" \
    -v prefix="$rdir/head/ $rdir/other/" -f "$RATCHET_AWK" "$1"
}
ratchet_expect "h (a pair either parent has passes)" \
  "$(ratchet_parents "$rdir/a.staged" | sed -n 's/^B //p')" \
  ""
{ echo "cross-file:"; pair f 10 20 ""; pair f 50 60 ""; } >"$rdir/i.staged"
ratchet_expect "i (two parents with one pair each do not cover two)" \
  "$(ratchet_parents "$rdir/i.staged" | sed -n 's/^B //p' | sort)" \
  "lib/q.mdk:60:1
out/p.mdk:50:1"

# With the unstaged files outside the roots linted too (`others`).
ratchet_others() { # <staged lint output> <HEAD lint output or ""> -> the awk's decisions
  awk -v staged=" out/p.mdk out/r.mdk " -v outroot=" out/p.mdk out/r.mdk " \
    -v others=" out/u.mdk out/w.mdk " -v headfile="$2" -v prefix="$rdir/head/" \
    -f "$RATCHET_AWK" "$1"
}
{ echo "cross-file:"; dupmsg f out/u.mdk:20:1 out/w.mdk; dupmsg f out/w.mdk:5:1 out/u.mdk; dupmsg g lib/q.mdk:5:1 out/u.mdk; } >"$rdir/m.staged"
ratchet_expect "m (a pair no staged file is part of prints nothing)" \
  "$(ratchet_others "$rdir/m.staged" "")" \
  ""
{ echo "cross-file:"; dupmsg f lib/q.mdk:20:1 "lib/r.mdk, out/u.mdk"; dupmsg f out/u.mdk:5:1 "lib/q.mdk, lib/r.mdk"; } >"$rdir/n.staged"
ratchet_expect "n (a pair inside the roots blocks with an outside copy beside it)" \
  "$(ratchet_others "$rdir/n.staged" "")" \
  "B lib/q.mdk:20:1"
# At HEAD the group is p, r, u; the staged tree has lost u, and p's blob path sorts
# differently from its own path.
{ echo "cross-file:"; dupmsg f out/p.mdk:9:1 out/r.mdk; dupmsg f out/r.mdk:9:1 out/p.mdk; } >"$rdir/o.staged"
{ echo "cross-file:"
  dupmsg f "$rdir/head/out/p.mdk:1:1" "out/u.mdk, $rdir/head/out/r.mdk"
  dupmsg f "$rdir/head/out/r.mdk:1:1" "out/u.mdk, $rdir/head/out/p.mdk"; } >"$rdir/o.head"
ratchet_expect "o (a group that lost a member is no new group)" \
  "$(ratchet_others "$rdir/o.staged" "$rdir/o.head" | grep -v '^I')" \
  "P out/p.mdk
P out/r.mdk"

# The hook itself, in a scratch repository with no roots: a/p.mdk and b/q.mdk
# are both outside them and hold one duplicated function. `hookcase` stages
# what its caller prepared and requires the hook's exit status and a line of
# its stderr: the lint refusal, or the note that the pair was passed over.
hookrepo="$rdir/repo"
mkdir -p "$hookrepo/test" "$hookrepo/a" "$hookrepo/b"
cp "$ROOT/test/lint_rule_lists.sh" "$RATCHET_AWK" "$hookrepo/test/"
: >"$hookrepo/test/lint_baseline.toml"
: >"$hookrepo/test/lint_path_exempt.toml"
hookgit() {
  (
    unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE
    git -C "$hookrepo" -c user.name=gate -c user.email=gate@example.invalid \
      -c core.hooksPath=/dev/null -c commit.gpgsign=false "$@"
  )
}
dupfn() { # <function name>: an exported function whose body every caller shares
  printf 'export\n%s : Int -> Int -> Int\n%s x y =\n  let a = x * 3 + y\n  let b = a * a - x\n  let c = b + a * y\n  if c > 100 then c - b else c + b\n\n' "$1" "$1"
}
constfn() { # <name> <value>: an exported constant, so a file can change without the pair moving
  printf 'export\n%s : Int\n%s = %s\n' "$1" "$1" "$2"
}
hookcase() { # <case> <want exit status> <want stderr line, a grep pattern>
  hookgit add -A
  hookst=0
  (
    unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE
    cd "$hookrepo" && MEDAKA="$MEDAKA" sh "$ROOT/.githooks/pre-commit" >"$rdir/hook.out" 2>"$rdir/hook.err"
  ) || hookst=$?
  if [ "$hookst" -ne "$2" ] || ! grep -q "$3" "$rdir/hook.err"; then
    echo "FAIL: .githooks/pre-commit case $1: exit $hookst, want $2 and a stderr line matching: $3"
    sed 's/^/    /' "$rdir/hook.err" | head -20
    exit 1
  fi
}
HOOK_REFUSED='pre-commit: lint violated'
HOOK_PASSED='cross-file error(s) in .* passed over'
hookgit init -q
hookgit checkout -q -b base
constfn one 1 >"$hookrepo/a/p.mdk"
constfn two 2 >"$hookrepo/b/q.mdk"
hookgit add -A
hookgit commit -q -m "two files, no pair"
hookgit checkout -q -b paired
{ dupfn mixLeft; constfn one 1; } >"$hookrepo/a/p.mdk"
{ dupfn mixRight; constfn two 2; } >"$hookrepo/b/q.mdk"
hookcase "j (a pair that no parent has blocks)" 1 "$HOOK_REFUSED"
hookgit commit -q -m "the pair"
{ dupfn mixLeft; constfn one 3; } >"$hookrepo/a/p.mdk"
{ dupfn mixRight; constfn two 4; } >"$hookrepo/b/q.mdk"
hookcase "k (a commit changing both files of a pair HEAD has passes)" 0 "$HOOK_PASSED"
hookgit reset -q --hard
hookgit checkout -q base
constfn five 5 >"$hookrepo/c.mdk"
hookgit add -A
hookgit commit -q -m "an unrelated file"
hookgit merge -q --no-commit --no-ff paired >/dev/null 2>&1
hookcase "l (a merge bringing in a pair the merged commit has passes)" 0 "$HOOK_PASSED"
hookgit merge --abort
# One staged file against the committed tree: at `base` neither file has the
# function, so the second commit is the one that copies it.
hookgit reset -q --hard
{ dupfn mixLeft; constfn one 1; } >"$hookrepo/a/p.mdk"
hookcase "p (the first copy passes)" 0 "checked this run"
hookgit commit -q -m "the first copy"
{ dupfn mixRight; constfn two 2; } >"$hookrepo/b/q.mdk"
hookcase "q (a copy of a committed function blocks)" 1 "Splitting the commit does not help"
hookgit commit -q -m "the pair, one file at a time"
constfn six 6 >"$hookrepo/c.mdk"
hookcase "r (a pair in files this commit leaves alone passes)" 0 "checked this run"

# The live row: agent-service/supervisor.mdk as the staged file outside the roots, its
# HEAD blob as the HEAD side. It asserts no block and that every cross-file
# error printed was passed over, not their number.
live=agent-service/supervisor.mdk
if [ ! -f "$ROOT/$live" ]; then
  echo "FAIL: the live row's file $live is gone; name another file outside the cross-file roots"
  exit 1
fi
if git cat-file -e "HEAD:$live" 2>/dev/null; then
  mkdir -p "$rdir/head/$(dirname "$live")"
  git show "HEAD:$live" >"$rdir/head/$live"
  # shellcheck disable=SC2086
  "$MEDAKA" lint --cache --internal --baseline="$BASELINE" --exempt="$EXEMPT" \
    --only="$ONLY" --deny="$LINT_DENY" $crosstargets "$live" >"$rdir/live.staged" 2>/dev/null
  # shellcheck disable=SC2086
  "$MEDAKA" lint --cache --internal --baseline="$BASELINE" --exempt="$EXEMPT" \
    --only="$ONLY" --deny="$LINT_DENY" $crosstargets "$rdir/head/$live" >"$rdir/live.head" 2>/dev/null
  live_out="$(awk -v staged=" $live " -v outroot=" $live " -v headfile="$rdir/live.head" \
    -v prefix="$rdir/head/" -f "$RATCHET_AWK" "$rdir/live.staged")"
  live_blocking="$(printf '%s\n' "$live_out" | grep -c '^B ')"
  live_passed="$(printf '%s\n' "$live_out" | grep -c '^P ')"
  live_errors="$(awk '/^cross-file:$/ { c = 1 } c && /^error: / { n++ } END { print n + 0 }' "$rdir/live.staged")"
  if [ "$live_blocking" -ne 0 ] || [ "$live_passed" -ne "$live_errors" ]; then
    echo "FAIL: $live against its HEAD blob: $live_blocking blocking, $live_passed passed over, $live_errors cross-file error(s) printed"
    exit 1
  fi
fi

rows="$(grep -c '^\[\[entry\]\]' "$BASELINE")"
echo "-- lint enforcement floor: ok ($rows pinned baseline row(s), $exempt_entries exempt file(s), cross-file clean, roots: $roots)"
exit 0
