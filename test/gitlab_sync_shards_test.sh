#!/bin/sh
# shell-because: external-harness — subject is a shell script over two YAML files; a native wrap gains nothing
# gitlab_sync_shards_test.sh — exercises scripts/gitlab_sync_shards.sh on throwaway copies of tiny ci.yml
# and .gitlab-ci.yml files: in sync, a moved gate, a new gate, a wasm flag flip, a missing marker, and
# --write healing each of them. Never touches the real files. POSIX sh, Linux and macOS.
#
# Run by test/pr_helper_test.sh; also: sh test/gitlab_sync_shards_test.sh

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SYNC="$ROOT/scripts/gitlab_sync_shards.sh"
[ -f "$SYNC" ] || { echo "FAIL: $SYNC missing" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/gl-sync-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
CI="$WORK/ci.yml"; GL="$WORK/gitlab-ci.yml"

pass=0
fail=0

write_ci() {
  # write_ci ROW1_PATTERNS ROW2_PATTERNS ROW2_WASM(1|0)
  {
    echo "jobs:"
    echo "  gates:"
    echo "    strategy:"
    echo "      matrix:"
    echo "        include:"
    echo "          # GENERATED:BEGIN gates-matrix — test fixture"
    echo "          - name: gates_1"
    echo "            # a comment mentioning pattern: \"not a row\""
    echo "            pattern: $1"
    echo '            wasm_arm: "1"'
    echo "          - name: gates_2"
    echo "            pattern: $2"
    [ "$3" != 1 ] || echo '            wasm_arm: "1"'
    echo "          # GENERATED:END gates-matrix"
  } > "$CI"
}

write_gl() {
  cat > "$GL" <<EOF
variables:
  X: "1"
gates:
  variables:
# BEGIN GENERATED PATTERNS
    PATTERNS_gates_1: "$1"
    PATTERNS_gates_2: "$2"
# END GENERATED PATTERNS
  script: [true]
  parallel:
    matrix:
# BEGIN GENERATED SHARDS (fixture)
      - SHARD: [gates_1]
        WASM_ARM: ["1"]
      - SHARD: [gates_2]
$3# END GENERATED SHARDS
EOF
}

# run NAME EXPECT_EXIT NEEDLE ARGS...
run() {
  name="$1"; want="$2"; needle="$3"; shift 3
  out="$(sh "$SYNC" --ci "$CI" --gitlab "$GL" "$@" 2>&1)"; rc=$?
  if [ "$rc" != "$want" ]; then
    fail=$((fail + 1)); echo "FAIL: $name: exit $rc, wanted $want: $out" >&2; return
  fi
  if [ -n "$needle" ] && ! printf '%s' "$out" | grep -qF -- "$needle"; then
    fail=$((fail + 1)); echo "FAIL: $name: output lacks '$needle': $out" >&2; return
  fi
  pass=$((pass + 1))
}

P1="\"'a_gate' 'pds/test/b'\""
P2="\"'c_gate'\""

write_ci "$P1" "$P2" 0; write_gl "a_gate pds/test/b" "c_gate" ""
run "in sync" 0 "matches" --check

write_gl "a_gate pds/test/b" "c_gate d_gate" ""
run "a gate only the registry moved here is drift" 1 "PATTERNS" --check
run "--write heals the pattern drift" 0 "rewrote" --write
run "healed file is in sync" 0 "matches" --check

write_ci "\"'a_gate' 'pds/test/b' 'new_gate'\"" "$P2" 0
run "a newly enrolled gate that GitLab lacks is drift" 1 "registry only" --check
run "--write adds the new gate" 0 "rewrote" --write
grep -qF 'new_gate' "$GL" && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: --write did not add new_gate" >&2; }

write_ci "$P1" "$P2" 1
run "a wasm-arm flip is drift" 1 "SHARDS" --check
run "--write applies the wasm flip" 0 "rewrote" --write
run "after the flip it is in sync" 0 "matches" --check

# the rest of the file must be left alone
grep -qF 'script: [true]' "$GL" && grep -qF 'X: "1"' "$GL" && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: --write touched lines outside the blocks" >&2; }

# --write on a synced file changes nothing
before="$(cksum < "$GL")"
run "--write on a synced file is a no-op" 0 "already in sync" --write
[ "$before" = "$(cksum < "$GL")" ] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: no-op --write changed the file" >&2; }

# unusable inputs are exit 2, never a silent pass
grep -v 'END GENERATED PATTERNS' "$GL" > "$WORK/broken.yml"; cp "$WORK/broken.yml" "$GL"
run "a missing marker is a usage error" 2 "GENERATED PATTERNS" --check
write_gl "a_gate pds/test/b" "c_gate" ""
grep -v 'GENERATED:END' "$CI" > "$WORK/broken-ci.yml"; cp "$WORK/broken-ci.yml" "$CI"
run "a ci.yml without its region is a usage error" 2 "gates-matrix" --check
out="$(sh "$SYNC" 2>&1)"; rc=$?
[ "$rc" = 2 ] && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: no mode flag must exit 2, got $rc: $out" >&2; }

# a row of the `gates-early` job is a row like any other on GitLab
write_ci "$P1" "$P2" 0
{
  echo "  gates-early:"
  echo "          # GENERATED:BEGIN early-gates-matrix — test fixture"
  echo "          - name: gates_3"
  echo "            pattern: \"'e_gate'\""
  echo "          # GENERATED:END early-gates-matrix"
} >> "$CI"
write_gl "a_gate pds/test/b" "c_gate" ""
run "a row only the early region holds is drift" 1 "PATTERNS_gates_3" --check
run "--write adds the early row" 0 "rewrote" --write
grep -qF 'PATTERNS_gates_3: "e_gate"' "$GL" && grep -qF 'SHARD: [gates_3]' "$GL" && pass=$((pass + 1)) || { fail=$((fail + 1)); echo "FAIL: --write did not add the early row" >&2; }
grep -v 'GENERATED:END early-gates-matrix' "$CI" > "$WORK/broken-early.yml"; cp "$WORK/broken-early.yml" "$CI"
run "an early region without its end marker is a usage error" 2 "early-gates-matrix" --check

# the real files must agree right now
if (cd "$ROOT" && sh scripts/gitlab_sync_shards.sh --check >/dev/null 2>&1); then pass=$((pass + 1)); else
  fail=$((fail + 1)); echo "FAIL: .gitlab-ci.yml has drifted from ci.yml (sh scripts/gitlab_sync_shards.sh --write)" >&2
fi

echo "gitlab_sync_shards_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
exit 0
