#!/bin/sh
# shell-because: trust-anchor — subject IS a verbatim chunk of ci.yml shell; nothing to migrate
# diff_compiler_verified_tree.sh — a run may skip its heavy steps on an earlier
# pass only when that pass really covered the same tree; every other answer is
# a full run.
#
# `ci.yml`'s `detect` job looks for an artifact `verified-tree-<tree>` that an
# earlier wide, all-green run uploaded (`id: verified`, step "Has this exact
# tree already passed a full run?", producer job `verified-tree`). A match
# makes `docs_only` read `true` and every heavy step skips. This gate runs the
# shipped step body, extracted verbatim out of ci.yml, against a fake `gh`
# that serves canned artifact listings (filtered by the step's own `--jq`
# expression, through jq) and canned records.
#
# Designed answers:
#   REUSE              a wide record of this tree whose reach covers this run's.
#   REACH COVERS       `full` covers anything; anything covers `none`; a list
#                       covers a sub-list and nothing larger.
#   WIDE               only docs_only=false, compiler_touched=true,
#                       narrow=false makes this run wide (its pass recordable).
# Fail-closed arms (each must answer reuse=false):
#   UNSCOPED EVENT     schedule, push, workflow_dispatch.
#   DOCS ONLY          the heavy steps skip anyway; nothing to look up.
#   NO REACH           the reach step wrote nothing.
#   LOOKUP FAILS       `gh api` exits nonzero.
#   NO RECORD          the listing is empty.
#   FOREIGN RECORD     the artifact comes from a fork or another repository.
#   EXPIRED RECORD     the artifact has expired.
#   DOWNLOAD FAILS     the record cannot be downloaded.
#   WRONG TREE         the record names another tree.
#   NOT WIDE           the record says wide=false.
#   BAD RUN ID         the listing yields a non-numeric run id.
# Teeth: with the reach check gutted, a record that does not cover this run's
# reach is reused, so the REACH COVERS arm can fail.
#
# Usage:  sh test/diff_compiler_verified_tree.sh
# Exit:   0 every arm answers as designed; 1 an arm did not; 2 setup problem.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CI="$ROOT/.github/workflows/ci.yml"
[ -f "$CI" ] || { echo "missing $CI"; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "python3 not found"; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "jq not found"; exit 2; }
command -v git >/dev/null 2>&1 || { echo "git not found"; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT INT TERM

fail=0
red() { printf 'FAIL: %s\n' "$1"; fail=1; }

# ── extract the shipped step body verbatim ───────────────────────────────────
python3 - "$CI" > "$WORK/body.sh" 2>"$WORK/extract.err" <<'PYEOF'
import sys
lines = open(sys.argv[1]).read().split("\n")
name = "- name: Has this exact tree already passed a full run?"
i = next((k for k, l in enumerate(lines) if l.strip() == name), None)
if i is None:
    raise SystemExit("step not found")
while lines[i].strip() != "run: |":
    i += 1
body_indent = len(lines[i]) - len(lines[i].lstrip()) + 2
out = []
for l in lines[i + 1:]:
    if l.strip() and len(l) - len(l.lstrip()) < body_indent:
        break
    out.append(l[body_indent:])
body = "\n".join(out).rstrip() + "\n"
assert "${{" not in body
sys.stdout.write(body)
PYEOF
if [ ! -s "$WORK/body.sh" ]; then
  cat "$WORK/extract.err"
  echo "could not extract the verified-tree lookup step from ci.yml"
  exit 2
fi

# ── a checkout whose tree the step reads ─────────────────────────────────────
REPO_DIR="$WORK/repo"
mkdir -p "$REPO_DIR"
git -C "$REPO_DIR" init -q
printf 'x\n' > "$REPO_DIR/f"
git -C "$REPO_DIR" add f
git -C "$REPO_DIR" -c user.name=t -c user.email=t@t commit -qm t
TREE="$(git -C "$REPO_DIR" rev-parse 'HEAD^{tree}')"
OTHER="0123456789abcdef0123456789abcdef01234567"
REPO_ID=4242

# ── the fake gh ──────────────────────────────────────────────────────────────
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'EOF'
#!/bin/sh
case "$1" in
  api)
    [ -z "${FAKE_API_FAIL:-}" ] || exit 1
    shift
    filter=""
    while [ $# -gt 0 ]; do
      [ "$1" = "--jq" ] && { filter="$2"; shift; }
      shift
    done
    jq -r "$filter" "$FAKE_LISTING"
    ;;
  run)
    rid="$3"; dir=""
    while [ $# -gt 0 ]; do
      [ "$1" = "-D" ] && dir="$2"
      shift
    done
    [ -f "$FAKE_RECORDS/$rid" ] || exit 1
    mkdir -p "$dir" && cp "$FAKE_RECORDS/$rid" "$dir/verified-tree.txt"
    ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/gh"

# listing <json-artifacts-array>
listing() { printf '{"artifacts": %s}\n' "$1" > "$WORK/listing.json"; }
art() { # art <run id> [expired] [head repo id] [repo id]
  printf '{"expired": %s, "workflow_run": {"id": %s, "repository_id": %s, "head_repository_id": %s}}' \
    "${2:-false}" "$1" "${4:-$REPO_ID}" "${3:-$REPO_ID}"
}
record() { # record <run id> <tree> <wide> <reach>
  mkdir -p "$WORK/records"
  printf 'tree=%s\nwide=%s\nproject_reach=%s\nrun=%s\n' "$2" "$3" "$4" "$1" > "$WORK/records/$1"
}

# run_step <body> <event> <docs_only> <compiler_touched> <narrow> <reach>; prints the outputs
run_step() {
  rt="$(mktemp -d "$WORK/rt.XXXXXX")"
  : > "$rt/out"
  ( cd "$REPO_DIR" && PATH="$WORK/bin:$PATH" FAKE_LISTING="$WORK/listing.json" \
      FAKE_RECORDS="$WORK/records" EVENT="$2" GH_TOKEN=x REPO=o/r REPO_ID="$REPO_ID" \
      DOCS_ONLY="$3" COMPILER_TOUCHED="$4" NARROW="$5" REACH="$6" \
      RUNNER_TEMP="$rt" GITHUB_OUTPUT="$rt/out" sh "$1" ) > "$rt/log" 2>&1
  echo "rc=$?"
  sort "$rt/out"
}
reuse_of() { printf '%s\n' "$1" | sed -n 's/^reuse=//p' | tail -1; }
field_of() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | tail -1; }

expect() { # expect <label> <want reuse> <step output>
  got="$(reuse_of "$3")"
  rc="$(field_of "$3" rc)"
  [ "$rc" = 0 ] || red "$1: the step exited $rc"
  [ "$got" = "$2" ] || red "$1: reuse='$got', want '$2'"
}

B="$WORK/body.sh"
rm -rf "$WORK/records"

# ── REUSE ────────────────────────────────────────────────────────────────────
listing "[$(art 101)]"; record 101 "$TREE" true full
for ev in merge_group pull_request; do
  o="$(run_step "$B" "$ev" false true false none)"
  expect "REUSE ($ev)" true "$o"
  [ "$(field_of "$o" verified_by)" = 101 ] || red "REUSE ($ev): verified_by is not the recording run"
  [ "$(field_of "$o" tree)" = "$TREE" ] || red "REUSE ($ev): tree output is not the checkout's tree"
done

# ── REACH COVERS ─────────────────────────────────────────────────────────────
# recorded reach | this run's reach | want
while IFS='|' read -r rec cur want; do
  rm -rf "$WORK/records"; record 101 "$TREE" true "$rec"
  expect "REACH '$rec' covers '$cur'" "$want" "$(run_step "$B" merge_group false true false "$cur")"
done <<'EOF'
full|full|true
full|pds sqlite|true
none|none|true
pds|none|true
pds sqlite|sqlite|true
pds sqlite|sqlite pds|true
pds|pds sqlite|false
pds|full|false
none|pds|false
none|full|false
EOF

# ── WIDE ─────────────────────────────────────────────────────────────────────
rm -rf "$WORK/records"; listing "[]"
while IFS='|' read -r docs ct narrow want; do
  o="$(run_step "$B" merge_group "$docs" "$ct" "$narrow" full)"
  [ "$(field_of "$o" wide)" = "$want" ] || red "WIDE docs_only=$docs compiler_touched=$ct narrow=$narrow: wide='$(field_of "$o" wide)', want '$want'"
done <<'EOF'
false|true|false|true
true|true|false|false
false|false|false|false
false|true|true|false
EOF
o="$(run_step "$B" schedule false true false full)"
[ "$(field_of "$o" wide)" = true ] || red "WIDE: a schedule run is not wide"

# ── fail-closed arms ─────────────────────────────────────────────────────────
listing "[$(art 101)]"; record 101 "$TREE" true full
for ev in schedule push workflow_dispatch; do
  expect "UNSCOPED EVENT ($ev)" false "$(run_step "$B" "$ev" false true false full)"
done
expect "DOCS ONLY" false "$(run_step "$B" merge_group true true false full)"
expect "NO REACH" false "$(run_step "$B" merge_group false true false "")"
o="$(FAKE_API_FAIL=1 run_step "$B" merge_group false true false full)"
expect "LOOKUP FAILS" false "$o"
listing "[]"
expect "NO RECORD" false "$(run_step "$B" merge_group false true false full)"
listing "[$(art 101 false 777)]"
expect "FOREIGN RECORD (fork)" false "$(run_step "$B" merge_group false true false full)"
listing "[$(art 101 false "$REPO_ID" 777)]"
expect "FOREIGN RECORD (repository)" false "$(run_step "$B" merge_group false true false full)"
listing "[$(art 101 true)]"
expect "EXPIRED RECORD" false "$(run_step "$B" merge_group false true false full)"
listing "[$(art 102)]"
expect "DOWNLOAD FAILS" false "$(run_step "$B" merge_group false true false full)"
listing "[$(art 103)]"; record 103 "$OTHER" true full
expect "WRONG TREE" false "$(run_step "$B" merge_group false true false full)"
listing "[$(art 104)]"; record 104 "$TREE" false full
expect "NOT WIDE" false "$(run_step "$B" merge_group false true false full)"
printf '{"artifacts": [{"expired": false, "workflow_run": {"id": "1; touch pwned", "repository_id": %s, "head_repository_id": %s}}]}\n' \
  "$REPO_ID" "$REPO_ID" > "$WORK/listing.json"
expect "BAD RUN ID" false "$(run_step "$B" merge_group false true false full)"
# A bad record beside a good one: the good one is still found.
listing "[$(art 103), $(art 104), $(art 101)]"
expect "REUSE past bad records" true "$(run_step "$B" merge_group false true false full)"

# ── teeth: gut the reach check ───────────────────────────────────────────────
sed 's/^\( *\)if covers "\$r_reach" "\$REACH"; then$/\1if true; then/' "$B" > "$WORK/gutted.sh"
if cmp -s "$B" "$WORK/gutted.sh"; then
  red "TEETH: the reach check was not found in the step body"
else
  rm -rf "$WORK/records"; listing "[$(art 101)]"; record 101 "$TREE" true pds
  [ "$(reuse_of "$(run_step "$WORK/gutted.sh" merge_group false true false full)")" = true ] \
    || red "TEETH: without the reach check a non-covering record is still refused, so REACH COVERS proves nothing"
fi

if [ "$fail" -eq 0 ]; then
  echo "PASS: verified-tree lookup reuses only a covering wide record of this tree; every fault runs in full"
  exit 0
fi
exit 1
