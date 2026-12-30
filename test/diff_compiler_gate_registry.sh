#!/bin/sh
# shell-because: trust-anchor — circular: checks the machinery a native gate would run inside
# diff_compiler_gate_registry.sh — the gate registry's own drift gate (#2176, S-4).
#
# Wraps `medaka gate verify` (compiler/tools/gate_verify.mdk), which checks:
#
#   1. every gate CANDIDATE (test/preflight.sh's own `_gate_candidates` —
#      tracked-or-untracked `*.sh`, minus every name in
#      test/CI-COVERAGE-TOOLS.txt) is enrolled (some entry's `run` field
#      equals its path) or excluded there. No third state.
#   2. every entry's `run` target exists on disk.
#   3. every entry's non-empty `oracles` names a real `test/build_oracles.sh
#      --list` entry (or the small named wasm-foreign exception — see
#      `gate_verify.mdk`'s `foreignOracles`).
#   4. every entry is reachable by at least one selector.
#   5. every entry's `corpus` value is a real DIRECTORY (S-5).
#   6. every entry `name` is UNIQUE (#2199) — with `shard` on the entry, two
#      twins make "which matrix row does `foo` go in" ambiguous.
#   7. every `name` — a gate's and a `[[shard]]` row's — is inside a
#      conservative charset (#2204, S-4). A name is interpolated into ci.yml
#      as YAML and then re-read as an UNQUOTED SHELL WORD, so a quote, a `$`,
#      a `;` or a space in one does not make a bad name, it makes a different
#      workflow or a different command, silently. Nothing else looks at a
#      name's spelling — check 4 proves a name is SELECTABLE, and a name full
#      of metacharacters selects perfectly well.
#   8. every entry's `cost` is one of `cheap`/`medium`/`heavy` (FR-5, review
#      finding S2-3) — an unrecognized string used to fall through
#      `timeoutFor`'s `otherwise = 900` fallback silently.
#   9. every entry's `tiers` is a well-formed set of run tokens (#2181).
#  10. every entry's `migration` is one of the eight destinations (#2591).
#  11. a `shell:*` migration is PAIRED with its run script's own
#      `shell-because: <class>` header line, which must name the same class
#      (#2591). A `shell:*` value is a permanent exemption from the migration;
#      unpaired, it is a claim one side grants itself and nothing reads.
#  13. derived `baselineKey`s are UNIQUE across entries (#3335) unless the
#      collision is declared with `shares_baseline_with`; a declaration that
#      no longer matches a collision is itself a violation. (Check 12 is the
#      `blocked:*` pairing, described below.)
#
# TEXT-ONLY, NO BUILD beyond `./medaka` itself already existing — this does not
# invoke clang, an oracle probe, or any other compiler. `verify` shells out to
# `git ls-files` (twice, mirroring test/preflight.sh exactly) and to
# `test/build_oracles.sh --list` (which itself builds nothing).
#
# A fixture-driven self-test of checks 1-7 was considered and rejected in
# favor of a one-off manual demonstration recorded in this slice's report
# (`/var/tmp/medaka-sprints/gate-registry/reports/S-4-gate-verify.md`): each
# class was reproduced by hand against a temp-copied, mutated registry and
# confirmed to red with the right violation named, then the tree was
# restored. Baking that into the gate would mean shipping a SECOND copy of
# "how to construct a violating registry" that has to stay in sync with the
# schema `gate_registry.mdk` reads — the shipped gate instead simply runs `verify`
# on the real tree, which is what CI actually needs protected.
#
# Check 8 is the one exception, deliberately: unlike 1-7 (which only re-check
# invariants the real committed tree already satisfies), an unvalidated
# `cost` string used to fall through SILENTLY — no gate anywhere pinned that
# a typo like `cost = "banana"` gets caught — so this is a real NEW behavior
# that needs its own red/green regression, not a restatement of something the
# real tree already proves. `test/gate_registry_fixtures/{invalid_cost,
# valid_cost}.toml` isolate exactly the `cost` field. Run against a THROWAWAY
# `MEDAKA_ROOT` (a freshly `git init`'d dir holding only the fixture's own
# `run` target) rather than the real repo root — pointing `--registry` at a
# 1-entry fixture while `MEDAKA_ROOT` stays the real tree would flood check 1
# (unenrolled gate scripts, which scans the WHOLE real tree via `git
# ls-files`) with hundreds of irrelevant violations, which is exactly the
# practical problem the "no fixture corpus for checks 1-7" decision above was
# avoiding. Checks 9 through 12 join check 8 on the same grounds and in the same
# shape, one red fixture per arm against the shared `valid_cost.toml` control.
#
# Every fixture registry declares TWO entries — `tidy` (test/tidy.sh, no header)
# and `anchored` (test/anchored.sh, carrying one header per pairing check) —
# because checks 11 and 12 each need both a script that states no class and one
# that states a specific class to compare against. Both scripts are written into
# the throwaway root below, so check 1 stays clean and each fixture's red is
# about the one field it mutates.
#
# Usage:  sh test/diff_compiler_gate_registry.sh
# Exit:   0 medaka gate verify reports zero violations; 1 it reds; 2 no native
#         medaka binary to run it with.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MEDAKA="${MEDAKA:-$ROOT/medaka}"

[ -x "$MEDAKA" ] || { echo "build native first: make medaka (missing $MEDAKA)"; exit 2; }

MEDAKA_ROOT="$ROOT" "$MEDAKA" gate verify
verify_rc=$?

# ── check 8's own regression: invalid_cost.toml must red, valid_cost.toml
#    must stay green, against a throwaway root ────────────────────────────
FIXTMP="$(mktemp -d)"
trap 'rm -rf "$FIXTMP"' EXIT

mkdir -p "$FIXTMP/test/gate_shards"
printf '#!/bin/sh\ntrue\n' >"$FIXTMP/test/tidy.sh"
chmod +x "$FIXTMP/test/tidy.sh"
# The counterpart for both pairing checks: a script that DOES state a class, so
# a fixture can name a different one and exercise the mismatch arm rather than
# only the missing-header arm. It carries one header per pairing check — check
# 11 reads only `shell-because:` lines and check 12 only `blocked-because:`
# ones, and no entry is ever both — so the two fixtures can share one script.
printf '#!/bin/sh\n# shell-because: instrumentation — synthetic fixture script\n# blocked-because: concurrent-spawn — synthetic fixture script\ntrue\n' \
  >"$FIXTMP/test/anchored.sh"
chmod +x "$FIXTMP/test/anchored.sh"
printf 'a\n' >"$FIXTMP/test/gate_shards/a.txt"
( cd "$FIXTMP" && git init -q && git add -A && git -c user.name=test -c user.email=test@example.invalid commit -q -m init ) || {
  echo "diff_compiler_gate_registry: could not init the throwaway fixture root"
  exit 2
}

if MEDAKA_ROOT="$FIXTMP" "$MEDAKA" gate verify \
    --registry "$ROOT/test/gate_registry_fixtures/invalid_cost.toml" \
    >"$FIXTMP/invalid.out" 2>&1; then
  echo "diff_compiler_gate_registry: FAIL — invalid_cost.toml did not red:"
  cat "$FIXTMP/invalid.out"
  verify_rc=1
elif ! grep -q "cost 'banana' is not one of cheap/medium/heavy" "$FIXTMP/invalid.out"; then
  echo "diff_compiler_gate_registry: FAIL — invalid_cost.toml reds for the wrong reason:"
  cat "$FIXTMP/invalid.out"
  verify_rc=1
else
  echo "OK    check 8 regression: invalid_cost.toml reds with the cost-class message"
fi

if MEDAKA_ROOT="$FIXTMP" "$MEDAKA" gate verify \
    --registry "$ROOT/test/gate_registry_fixtures/valid_cost.toml" \
    >"$FIXTMP/valid.out" 2>&1; then
  echo "OK    check 8 regression: valid_cost.toml stays green"
else
  echo "diff_compiler_gate_registry: FAIL — valid_cost.toml (cost = \"cheap\") reds:"
  cat "$FIXTMP/valid.out"
  verify_rc=1
fi

if MEDAKA_ROOT="$FIXTMP" "$MEDAKA" gate verify \
    --registry "$ROOT/test/gate_registry_fixtures/invalid_link.toml" \
    >"$FIXTMP/invalid.out" 2>&1; then
  echo "diff_compiler_gate_registry: FAIL — invalid_link.toml did not red:"
  cat "$FIXTMP/invalid.out"
  verify_rc=1
elif ! grep -q "link 'warp' is not one of production/differential" "$FIXTMP/invalid.out"; then
  echo "diff_compiler_gate_registry: FAIL — invalid_link.toml reds for the wrong reason:"
  cat "$FIXTMP/invalid.out"
  verify_rc=1
else
  echo "OK    check 13 regression: invalid_link.toml reds with the link-profile message"
fi

# ── check 9's own regression (#2181): invalid_tiers.toml must red, and
#    valid_cost.toml is its control too — the two fixtures differ in exactly
#    one line, so a green control proves the red is about `tiers` and nothing
#    else. ─────────────────────────────────────────────────────────────────
if MEDAKA_ROOT="$FIXTMP" "$MEDAKA" gate verify \
    --registry "$ROOT/test/gate_registry_fixtures/invalid_tiers.toml" \
    >"$FIXTMP/invalid_tiers.out" 2>&1; then
  echo "diff_compiler_gate_registry: FAIL — invalid_tiers.toml did not red:"
  cat "$FIXTMP/invalid_tiers.out"
  verify_rc=1
elif ! grep -q "mixes 'ondemand' with a real run" "$FIXTMP/invalid_tiers.out"; then
  echo "diff_compiler_gate_registry: FAIL — invalid_tiers.toml reds for the wrong reason:"
  cat "$FIXTMP/invalid_tiers.out"
  verify_rc=1
else
  echo "OK    check 9 regression: invalid_tiers.toml reds with the tiers message"
fi

# ── check 10's own regression (#2591): an unrecognized `migration` value.
#    Same shape and the same control. ───────────────────────────────────────
if MEDAKA_ROOT="$FIXTMP" "$MEDAKA" gate verify \
    --registry "$ROOT/test/gate_registry_fixtures/invalid_migration.toml" \
    >"$FIXTMP/invalid_migration.out" 2>&1; then
  echo "diff_compiler_gate_registry: FAIL — invalid_migration.toml did not red:"
  cat "$FIXTMP/invalid_migration.out"
  verify_rc=1
elif ! grep -q "migration 'banana' is not one of" "$FIXTMP/invalid_migration.out"; then
  echo "diff_compiler_gate_registry: FAIL — invalid_migration.toml reds for the wrong reason:"
  cat "$FIXTMP/invalid_migration.out"
  verify_rc=1
else
  echo "OK    check 10 regression: invalid_migration.toml reds with the migration-class message"
fi

# ── check 11's own regression (#2591), both arms. The MISSING arm: a
#    `shell:*` entry whose script states no reason at all. ──────────────────
if MEDAKA_ROOT="$FIXTMP" "$MEDAKA" gate verify \
    --registry "$ROOT/test/gate_registry_fixtures/unpaired_shell_because.toml" \
    >"$FIXTMP/unpaired.out" 2>&1; then
  echo "diff_compiler_gate_registry: FAIL — unpaired_shell_because.toml did not red:"
  cat "$FIXTMP/unpaired.out"
  verify_rc=1
elif ! grep -q "carries no 'shell-because: trust-anchor' header line" "$FIXTMP/unpaired.out"; then
  echo "diff_compiler_gate_registry: FAIL — unpaired_shell_because.toml reds for the wrong reason:"
  cat "$FIXTMP/unpaired.out"
  verify_rc=1
else
  echo "OK    check 11 regression: unpaired_shell_because.toml reds with the missing-header message"
fi

# ── The MISMATCH arm, the one a missing-header check alone cannot catch: the
#    script states `instrumentation`, the entry claims `trust-anchor`. Both
#    sides are well-formed; only the comparison catches it. ─────────────────
if MEDAKA_ROOT="$FIXTMP" "$MEDAKA" gate verify \
    --registry "$ROOT/test/gate_registry_fixtures/mismatched_shell_because.toml" \
    >"$FIXTMP/mismatched.out" 2>&1; then
  echo "diff_compiler_gate_registry: FAIL — mismatched_shell_because.toml did not red:"
  cat "$FIXTMP/mismatched.out"
  verify_rc=1
elif ! grep -q "states 'shell-because: instrumentation'" "$FIXTMP/mismatched.out"; then
  echo "diff_compiler_gate_registry: FAIL — mismatched_shell_because.toml reds for the wrong reason:"
  cat "$FIXTMP/mismatched.out"
  verify_rc=1
else
  echo "OK    check 11 regression: mismatched_shell_because.toml reds with the class-mismatch message"
fi

# ── check 12's own regression (#2595), both arms. `blocked:<capability>` is a
#    WAIT, not an exemption: the label expires when the capability lands, and
#    only the pairing makes that expiry findable. The MISSING arm first: a
#    `blocked:*` entry whose script names no capability. ────────────────────
if MEDAKA_ROOT="$FIXTMP" "$MEDAKA" gate verify \
    --registry "$ROOT/test/gate_registry_fixtures/unpaired_blocked_because.toml" \
    >"$FIXTMP/unpaired_blocked.out" 2>&1; then
  echo "diff_compiler_gate_registry: FAIL — unpaired_blocked_because.toml did not red:"
  cat "$FIXTMP/unpaired_blocked.out"
  verify_rc=1
elif ! grep -q "carries no 'blocked-because: interactive-handle' header line" "$FIXTMP/unpaired_blocked.out"; then
  echo "diff_compiler_gate_registry: FAIL — unpaired_blocked_because.toml reds for the wrong reason:"
  cat "$FIXTMP/unpaired_blocked.out"
  verify_rc=1
else
  echo "OK    check 12 regression: unpaired_blocked_because.toml reds with the missing-header message"
fi

# ── The MISMATCH arm: the script names `concurrent-spawn`, the entry claims
#    `detached-process`. Both well-formed; only the comparison catches it. ───
if MEDAKA_ROOT="$FIXTMP" "$MEDAKA" gate verify \
    --registry "$ROOT/test/gate_registry_fixtures/mismatched_blocked_because.toml" \
    >"$FIXTMP/mismatched_blocked.out" 2>&1; then
  echo "diff_compiler_gate_registry: FAIL — mismatched_blocked_because.toml did not red:"
  cat "$FIXTMP/mismatched_blocked.out"
  verify_rc=1
elif ! grep -q "states 'blocked-because: concurrent-spawn'" "$FIXTMP/mismatched_blocked.out"; then
  echo "diff_compiler_gate_registry: FAIL — mismatched_blocked_because.toml reds for the wrong reason:"
  cat "$FIXTMP/mismatched_blocked.out"
  verify_rc=1
else
  echo "OK    check 12 regression: mismatched_blocked_because.toml reds with the class-mismatch message"
fi

# ── A merge-tier entry must name something it reads (#4819) ─────────────────
if MEDAKA_ROOT="$FIXTMP" "$MEDAKA" gate verify \
    --registry "$ROOT/test/gate_registry_fixtures/unselectable.toml" \
    >"$FIXTMP/unselectable.out" 2>&1; then
  echo "diff_compiler_gate_registry: FAIL — unselectable.toml did not red:"
  cat "$FIXTMP/unselectable.out"
  verify_rc=1
elif ! grep -q 'tidy: `sources` and `corpus` are both empty' "$FIXTMP/unselectable.out" ||
     ! grep -q 'FAIL — 1 violation(s)' "$FIXTMP/unselectable.out"; then
  echo "diff_compiler_gate_registry: FAIL — unselectable.toml reds for the wrong reason:"
  cat "$FIXTMP/unselectable.out"
  verify_rc=1
else
  echo "OK    unselectable.toml reds with the empty-sources message, and only that"
fi

# ── `gate explain` and test/preflight.sh select from one registry by one rule ─
#
# The rule is written twice, in Medaka and in awk, because ci.yml's `detect` job
# runs preflight before any compiler exists. One path for each part of the rule: a
# directory glob, a whole-tree glob alone, a sibling test, a gate's own file (merge
# and nightly), a corpus outside the fixture scan, a prose page and a claimed one.
# A blast-radius path is left out: preflight widens it to the whole family.
agree=0
for path in \
  compiler/types/tc_infer.mdk \
  compiler/types/repr_test.mdk \
  compiler/support/util_test.mdk \
  compiler/frontend/lex_scan.mdk \
  compiler/backend/wasm_emit.mdk \
  compiler/tools/test_cmd.mdk \
  compiler/unknown/x.mdk \
  unknown_component/unmapped.mdk \
  test/gates.toml \
  test/run_gates.sh \
  test/snapshots/x.md \
  test/diff_compiler_stage_ir_scaling.sh \
  test/arch_boundaries_test.mdk \
  docs/spec/SYNTAX.md \
  docs/ops/MCP.md \
  Makefile
do
  printf '%s\n' "$path" >"$FIXTMP/path.txt"
  PREFLIGHT_DRY=1 PREFLIGHT_CHANGED_FILE="$FIXTMP/path.txt" sh "$ROOT/test/preflight.sh" >"$FIXTMP/pf.out" 2>&1 || {
    echo "diff_compiler_gate_registry: FAIL — preflight cannot derive a selection for $path:"
    cat "$FIXTMP/pf.out"
    verify_rc=1
    continue
  }
  awk -F'"' '
    FILENAME ~ /gates\.toml$/ { if (/^name = "/) n = $2; if (/^run = "/) name[$2] = n; next }
    /^  (GATE|NIGHTLY) / { split($0, w, " "); print w[1], name[w[2]]; next }
    /^  UNMAPPED / { print "UNMAPPED" }
  ' "$ROOT/test/gates.toml" "$FIXTMP/pf.out" | LC_ALL=C sort >"$FIXTMP/pf.sel"
  MEDAKA_ROOT="$ROOT" "$MEDAKA" gate explain "$path" 2>&1 | awk '
    $1 == "GATE" || $1 == "NIGHTLY" { print $1, $2 }
    $1 == "UNMAPPED" { print "UNMAPPED" }
  ' | LC_ALL=C sort >"$FIXTMP/ex.sel"
  if [ -s "$FIXTMP/ex.sel" ] && cmp -s "$FIXTMP/pf.sel" "$FIXTMP/ex.sel"; then
    agree=$((agree + 1))
  else
    echo "diff_compiler_gate_registry: FAIL — preflight (<) and \`gate explain\` (>) select differently for $path:"
    diff "$FIXTMP/pf.sel" "$FIXTMP/ex.sel" | sed 's/^/  /'
    verify_rc=1
  fi
done
echo "      preflight and \`gate explain\` agree on $agree path(s)"

exit "$verify_rc"
