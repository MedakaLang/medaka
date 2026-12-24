#!/bin/sh
# shell-because: trust-anchor — subject IS a verbatim chunk of ci.yml shell; nothing to migrate
# diff_compiler_reach_fail_open.sh — a broken project-reach selector must run
# EVERYTHING, never silently skip.
#
# `ci.yml`'s `detect` job scopes the library-project gates of a `pull_request`
# or `merge_group` run to the projects its diff reaches (`id: reach`, step
# "Derive the project reach for this diff", #2179). A diff with no path inside
# a library project answers `none` by design: a compiler change runs no
# library project's gates, and the daily schedule run of main does. Scoping is
# only safe to trust if every way the derivation can go WRONG answers `full` —
# the most expensive possible answer, never a silent skip. This gate proves
# that by FAULT INJECTION against the shipped step body, extracted verbatim out
# of ci.yml (never retyped), so what runs here is the actual script, not a
# paraphrase of it.
#
# Four designed answers, checked first so the faults below are measured
# against a step that does narrow:
#
#   PROJECT DIFF         a diff inside one project answers that project (and
#                         its dependents), on both scoped events.
#   COMPILER DIFF        a diff with no path inside a library project answers
#                         `none`.
#   MIXED DIFF           a compiler path beside a project path answers the
#                         project: the compiler path neither widens to `full`
#                         nor narrows to `none`.
#   RUNTIME DIFF         the C under runtime/ that every built program links
#                         answers `full`; the VM's sources alone answer `none`.
#
# Five fail-open triggers, named in the step's own banner comment
# (`.github/workflows/ci.yml`, just above `id: reach`):
#
#   UNSCOPED EVENT       the event is neither pull_request nor merge_group.
#   SCOPING PATH         the diff touches a path that decides the scoping
#                         (`.github/**`, test/gates.toml, test/preflight.sh).
#   DERIVATION FAILURE   `test/preflight.sh` exits nonzero.
#   UNMAPPED PATH        a path inside a library project that preflight has no
#                         opinion about. Not constructible from a real diff:
#                         preflight's generic arm claims every `<project>/*`
#                         path. Its branch is the same shape as the
#                         derivation-failure one and is left to that arm.
#   EMPTY SELECTION      preflight succeeds, prints no FULL/UNMAPPED line, yet
#                         the derived non-compiler project set is empty.
#
# ── WHY EMPTY SELECTION IS TESTED VIA A CRAFTED INTERMEDIATE FILE ────────────
#
# The other arms are reached with a real `changed.txt`. Empty selection cannot
# be reached that way under the CURRENT registry: every manifest-bearing project
# carries at least one gate whose registry `project` field is itself, so a
# real diff with a path inside one project's directory always derives at least
# one non-"compiler" project. That is a registry fact (verified below), not a
# defect in the step. Contract §7 pre-licenses exactly this situation: "if
# 'empty selection' turns out unreachable as a distinct arm, an N-way build
# differential ... discharges that arm instead." The differential here feeds
# the step's OWN post-preflight half a crafted `$RUNNER_TEMP/reach.txt` whose
# only GATE line resolves to registry `project = "compiler"` — the exact
# shape "preflight succeeded, said nothing about FULL/UNMAPPED, but derived
# zero library-project gates" — and shows the step still answers `full`.
#
# ── TEETH ────────────────────────────────────────────────────────────────────
#
# The scoping-path, derivation-failure and empty-selection arms each have a
# paired "gut the fail-open branch, same fault, does the answer or the reason
# text change" check — a check that cannot fail proves nothing.
#
# Usage:  sh test/diff_compiler_reach_fail_open.sh
# Exit:   0 all arms behave (green baseline narrows; every fault answers
#         `full`, with each gutted fail-open branch shown to matter — a
#         mutated copy without it does NOT give the same answer); 1 a fault
#         failed to fail open, or a designed answer is wrong; 2 setup problem.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
CI="$ROOT/.github/workflows/ci.yml"
[ -f "$CI" ] || { echo "missing $CI"; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "python3 not found"; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT INT TERM

fail=0
note() { printf '%s\n' "$1"; }
red() { printf 'FAIL: %s\n' "$1"; fail=1; }

# ── extract the shipped step body verbatim ───────────────────────────────────
cat > "$WORK/extract.py" <<'PYEOF'
import sys
STEP_NAME = "Derive the project reach for this diff"
def extract(ci_path, step_name):
    lines = open(ci_path).read().split("\n")
    i = 0
    while i < len(lines):
        if lines[i].strip() == "- name: %s" % step_name:
            break
        i += 1
    else:
        raise SystemExit("step not found: %s" % step_name)
    while lines[i].strip() != "run: |":
        i += 1
    indent = len(lines[i]) - len(lines[i].lstrip())
    body_indent = indent + 2
    i += 1
    out = []
    while i < len(lines):
        l = lines[i]
        if l.strip() == "":
            out.append("")
            i += 1
            continue
        if len(l) - len(l.lstrip()) < body_indent:
            break
        out.append(l[body_indent:])
        i += 1
    return "\n".join(out).rstrip() + "\n"

if __name__ == "__main__":
    body = extract(sys.argv[1], STEP_NAME)
    assert "${{" not in body, [l for l in body.split("\n") if "${{" in l]
    sys.stdout.write(body)
PYEOF
python3 "$WORK/extract.py" "$CI" > "$WORK/reach_body.sh" 2>"$WORK/extract.err"
if [ ! -s "$WORK/reach_body.sh" ]; then
  cat "$WORK/extract.err"
  echo "could not extract the 'reach' step body from ci.yml — is it still named the same?"
  exit 2
fi

run_reach() {
  # $1 = body script; $2 = event (default merge_group); changed.txt contents
  # (one path per line) come via stdin.
  _rt="$(mktemp -d "$WORK/rt.XXXXXX")"
  cat > "$_rt/changed.txt"
  : > "$_rt/out.txt"
  ( EVENT="${2:-merge_group}" RUNNER_TEMP="$_rt" GITHUB_OUTPUT="$_rt/out.txt" sh "$1" ) > "$_rt/log.txt" 2>&1
  echo "$_rt"
}

# ── arm 0: the designed answers ─────────────────────────────────────────────
# A real diff entirely inside one project, on both scoped events.
for ev in merge_group pull_request; do
  rt0="$(printf 'gzip/main.mdk\n' | run_reach "$WORK/reach_body.sh" "$ev")"
  out0="$(cat "$rt0/out.txt" 2>/dev/null || true)"
  case "$out0" in
    *project_reach=full*) red "baseline ($ev): an ordinary gzip/-only diff produced project_reach=full (should narrow to 'gzip'): $out0" ;;
    *project_reach=gzip*)   note "OK  baseline narrows on $ev: $out0" ;;
    *)                    red "baseline ($ev): unexpected output: $out0 (log: $(cat "$rt0/log.txt")))" ;;
  esac
done

# A diff with no path inside a library project reaches none of them. The
# second path sits under no directory anything claims: the step leaves "is this
# path known at all" to the compiler suite's own derivation (`gateset`).
rt0c="$(printf 'compiler/frontend/lexer.mdk\nzzz_unmapped_probe_dir/nothing.mdk\n' | run_reach "$WORK/reach_body.sh")"
out0c="$(cat "$rt0c/out.txt" 2>/dev/null || true)"
case "$out0c" in
  project_reach=none) note "OK  a compiler-side diff answers none" ;;
  *) red "compiler-diff arm: expected exactly project_reach=none, got: $out0c (log: $(cat "$rt0c/log.txt"))" ;;
esac

# A compiler path beside a project path: the project, and only by that path.
rt0m="$(printf 'compiler/frontend/lexer.mdk\ngzip/main.mdk\n' | run_reach "$WORK/reach_body.sh")"
out0m="$(cat "$rt0m/out.txt" 2>/dev/null || true)"
case "$out0m" in
  project_reach=gzip) note "OK  a mixed diff answers the project its project path reaches: $out0m" ;;
  *) red "mixed-diff arm: expected exactly project_reach=gzip, got: $out0m (log: $(cat "$rt0m/log.txt"))" ;;
esac

# The C every built program links is in every project's binaries; the VM's is not.
rt0r="$(printf 'compiler/frontend/lexer.mdk\nruntime/medaka_rt.c\n' | run_reach "$WORK/reach_body.sh")"
out0r="$(cat "$rt0r/out.txt" 2>/dev/null || true)"
case "$out0r" in
  project_reach=full) note "OK  a runtime diff answers full" ;;
  *) red "runtime arm: expected exactly project_reach=full, got: $out0r (log: $(cat "$rt0r/log.txt"))" ;;
esac
rt0v="$(printf 'runtime/vm/apply.c\n' | run_reach "$WORK/reach_body.sh")"
out0v="$(cat "$rt0v/out.txt" 2>/dev/null || true)"
case "$out0v" in
  project_reach=none) note "OK  a VM-only runtime diff answers none" ;;
  *) red "VM arm: expected exactly project_reach=none, got: $out0v (log: $(cat "$rt0v/log.txt"))" ;;
esac

# ── arm U: unscoped event — schedule, workflow_dispatch and push run it all ──
for ev in schedule workflow_dispatch push; do
  rtu="$(printf 'compiler/frontend/lexer.mdk\n' | run_reach "$WORK/reach_body.sh" "$ev")"
  outu="$(cat "$rtu/out.txt" 2>/dev/null || true)"
  case "$outu" in
    project_reach=full) note "OK  event $ev answers full" ;;
    *) red "unscoped-event arm: expected project_reach=full on $ev, got: $outu (log: $(cat "$rtu/log.txt"))" ;;
  esac
done

# ── arm S: scoping path — the scoping cannot scope itself out ───────────────
reasonS="a path that decides the scoping"
for sp in test/gates.toml test/preflight.sh .github/workflows/ci.yml .github/actions/setup-medaka/action.yml; do
  rts="$(printf 'compiler/frontend/lexer.mdk\n%s\n' "$sp" | run_reach "$WORK/reach_body.sh")"
  outs="$(cat "$rts/out.txt" 2>/dev/null || true)"
  case "$outs" in
    project_reach=full)
      if grep -q "$reasonS" "$rts/log.txt"; then
        note "OK  scoping path $sp answers full"
      else
        red "scoping-path arm: $sp answered full, but not via the scoping-path branch (reason text '$reasonS' absent): $(cat "$rts/log.txt")"
      fi ;;
    *) red "scoping-path arm: expected project_reach=full for $sp, got: $outs (log: $(cat "$rts/log.txt"))" ;;
  esac
done

# teeth: the SAME fault with that branch deleted must stop answering full.
grep -v '^\[ -z "\$scoping" \] || full ' "$WORK/reach_body.sh" > "$WORK/reach_body_noscoping.sh"
if cmp -s "$WORK/reach_body.sh" "$WORK/reach_body_noscoping.sh"; then
  red "could not gut the scoping-path fail-open branch for the teeth check — has the step body's shape changed?"
else
  rtsg="$(printf 'compiler/frontend/lexer.mdk\ntest/gates.toml\n' | run_reach "$WORK/reach_body_noscoping.sh")"
  outsg="$(cat "$rtsg/out.txt" 2>/dev/null || true)"
  case "$outsg" in
    *project_reach=full*) red "teeth check failed: removing the scoping-path fail-open branch STILL answered full: $(cat "$rtsg/log.txt")" ;;
    *) note "OK  teeth check: gutting the scoping-path branch changes the answer ($outsg)" ;;
  esac
fi

# ── arm 1: derivation failure — test/preflight.sh exits nonzero ─────────────
cat > "$WORK/broken_preflight.sh" <<'EOF'
this is not valid shell ((( &&&
EOF
sed 's|sh test/preflight\.sh|sh '"$WORK"'/broken_preflight.sh|' \
  "$WORK/reach_body.sh" > "$WORK/reach_body_derivfail.sh"
if [ "$(grep -c 'broken_preflight' "$WORK/reach_body_derivfail.sh")" -lt 1 ]; then
  red "could not patch the preflight invocation for the derivation-failure arm — has the step body's phrasing changed?"
fi
rt1="$(printf 'gzip/main.mdk\n' | run_reach "$WORK/reach_body_derivfail.sh")"
out1="$(cat "$rt1/out.txt" 2>/dev/null || true)"
reason1="refusing to narrow on a broken derivation"
case "$out1" in
  *project_reach=full*) : ;;
  *) red "derivation-failure arm: expected project_reach=full, got: $out1 (log: $(cat "$rt1/log.txt"))" ;;
esac
if ! grep -q "$reason1" "$rt1/log.txt"; then
  red "derivation-failure arm: fail-open fired but not via the preflight-exit-nonzero branch (reason text '$reason1' absent): $(cat "$rt1/log.txt")"
else
  note "OK  derivation-failure arm answers full via the preflight-exit-nonzero branch"
fi

# teeth check: the SAME fault, with that branch's code deleted, must NOT
# produce the same reason text — a check that cannot fail proves nothing.
python3 - "$WORK/reach_body_derivfail.sh" "$WORK/reach_body_derivfail_gutted.sh" <<'PYEOF'
import sys
src, dst = sys.argv[1], sys.argv[2]
lines = open(src).read().split("\n")
out = []
skip = 0
i = 0
while i < len(lines):
    l = lines[i]
    if l.strip().startswith("if ! PREFLIGHT_DRY=1"):
        # this if-block spans until its matching 'fi'
        depth = 0
        while True:
            if lines[i].strip() == "fi":
                i += 1
                break
            i += 1
        continue
    out.append(l)
    i += 1
open(dst, "w").write("\n".join(out))
PYEOF
if [ ! -s "$WORK/reach_body_derivfail_gutted.sh" ]; then
  red "could not gut the derivation-failure fail-open branch for the teeth check — has the step body's shape changed?"
else
  rt1g="$(printf 'gzip/main.mdk\n' | run_reach "$WORK/reach_body_derivfail_gutted.sh")"
  if grep -q "$reason1" "$rt1g/log.txt"; then
    red "teeth check failed: removing the derivation-failure fail-open branch STILL produced its reason text — the check proves nothing: $(cat "$rt1g/log.txt")"
  else
    note "OK  teeth check: gutting the derivation-failure branch removes its reason text (log: $(head -c 200 "$rt1g/log.txt" | tr '\n' ' '))"
  fi
fi

# ── arm 3: empty selection — preflight succeeds, no FULL/UNMAPPED, yet the
#    derived project set (excluding "compiler") is empty ────────────────────
#
# Reachability check first: does the registry give every manifest-bearing
# project at least one gate whose own `project` field is itself? If yes (as
# today), a real diff can never construct this arm — confirmed, then
# discharged via the pre-licensed N-way differential instead.
projects="$(git ls-files '*medaka.toml' 2>/dev/null | grep -v '^test/' | grep -v '^compiler/' | sed 's|/medaka\.toml$||' | sort -u)"
naturally_reachable=""
for p in $projects; do
  cnt="$(awk -v p="$p" '/^\[\[gate\]\]/{proj=""} /^project *= *"/{proj=$0; sub(/^project *= *"/,"",proj); sub(/".*$/,"",proj)} /^run *= *"/{r=$0; sub(/^run *= *"/,"",r); sub(/".*$/,"",r)} r ~ "^" p "/" && proj == p {c++} END{print c+0}' test/gates.toml)"
  if [ "${cnt:-0}" -eq 0 ]; then
    naturally_reachable="$naturally_reachable $p"
  fi
done
if [ -n "$naturally_reachable" ]; then
  red "REGISTRY CHANGED: project(s)$naturally_reachable now have NO self-owned gate — the empty-selection arm may be naturally reachable now; this gate's N-way-differential discharge is stale and needs a real fault-injection arm instead."
else
  note "OK  registry check: every manifest-bearing project owns >=1 gate under its own name — empty-selection is unreachable via a real diff (pre-licensed fallback applies)"
fi

# N-way differential: (a) real post-preflight half fed a crafted reach.txt
# whose only GATE resolves to project="compiler" -> must answer full;
# (b) the same input through a copy with the "zero library-project gates"
# fail-open branch deleted -> must NOT answer full (teeth for this arm too).
rt3="$WORK/rt3"
mkdir -p "$rt3"
cat > "$rt3/reach.txt" <<'EOF'
  GATE      test/diff_compiler_source_bytes_test.mdk
EOF
# The real body always calls preflight itself and overwrites reach.txt, so
# to exercise the parsing/empty-check half specifically, split the body at
# the preflight invocation and run only the tail against our crafted
# reach.txt directly.
python3 - "$WORK/reach_body.sh" "$WORK/reach_body_tail.sh" <<'PYEOF'
import sys
src, dst = sys.argv[1], sys.argv[2]
lines = open(src).read().split("\n")
# keep the head verbatim through the end of the full() function definition
# (its own closing '}') so the tail still has `full` available ...
head = []
i = 0
while i < len(lines):
    head.append(lines[i])
    if lines[i].strip() == "}":
        i += 1
        break
    i += 1
# ... then skip everything up to and including the preflight if-block, and
# keep the rest verbatim.
marker = 'if ! PREFLIGHT_DRY=1'
while i < len(lines) and marker not in lines[i]:
    i += 1
if i >= len(lines):
    raise SystemExit("marker not found")
while lines[i].strip() != "fi":
    i += 1
i += 1
tail = lines[i:]
out = head + tail
open(dst, "w").write("\n".join(out))
PYEOF
if [ ! -s "$WORK/reach_body_tail.sh" ]; then
  red "could not split the step body at the preflight call for the empty-selection arm — has the step body's shape changed?"
else
  rt3b="$WORK/rt3b"
  mkdir -p "$rt3b"
  cp "$rt3/reach.txt" "$rt3b/reach.txt"
  : > "$rt3b/out.txt"
  ( EVENT=merge_group RUNNER_TEMP="$rt3b" GITHUB_OUTPUT="$rt3b/out.txt" sh "$WORK/reach_body_tail.sh" ) > "$rt3b/log.txt" 2>&1
  out3b="$(cat "$rt3b/out.txt" 2>/dev/null || true)"
  case "$out3b" in
    *project_reach=full*) note "OK  empty-selection differential (real code, crafted reach.txt): $out3b" ;;
    *) red "empty-selection differential: crafted reach.txt (only a project=compiler GATE line) did not answer full, got: $out3b (log: $(cat "$rt3b/log.txt"))" ;;
  esac

  # teeth: gut the "zero library-project gates" fail-open and re-run —
  # must NOT answer full via that reason text.
  python3 - "$WORK/reach_body_tail.sh" "$WORK/reach_body_tail_gutted.sh" <<'PYEOF'
import sys
src, dst = sys.argv[1], sys.argv[2]
lines = open(src).read().split("\n")
out = []
i = 0
while i < len(lines):
    l = lines[i]
    if l.strip().startswith('[ -n "$reach" ] ||'):
        i += 1
        continue
    out.append(l)
    i += 1
open(dst, "w").write("\n".join(out))
PYEOF
  rt3c="$WORK/rt3c"
  mkdir -p "$rt3c"
  cp "$rt3/reach.txt" "$rt3c/reach.txt"
  : > "$rt3c/out.txt"
  ( EVENT=merge_group RUNNER_TEMP="$rt3c" GITHUB_OUTPUT="$rt3c/out.txt" sh "$WORK/reach_body_tail_gutted.sh" ) > "$rt3c/log.txt" 2>&1
  reason3="ZERO library-project gates"
  if ! grep -q "$reason3" "$rt3b/log.txt"; then
    red "empty-selection differential answered full, but not via the empty-selection branch (reason text '$reason3' absent): $(cat "$rt3b/log.txt")"
  fi
  if grep -q "$reason3" "$rt3c/log.txt"; then
    red "teeth check failed: removing the empty-selection fail-open branch STILL produced its reason text: $(cat "$rt3c/log.txt")"
  else
    note "OK  teeth check: gutting the empty-selection branch removes its reason text"
  fi
fi

if [ "$fail" -eq 0 ]; then
  echo "diff_compiler_reach_fail_open: PASS — the designed answers hold, all fault arms answer full"
  exit 0
else
  echo "diff_compiler_reach_fail_open: FAIL — see FAIL lines above"
  exit 1
fi
