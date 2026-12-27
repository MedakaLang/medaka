#!/bin/sh
# test/check_self.sh — FAST "is the compiler source type-clean" gate, run
# against the ALREADY-BUILT ./medaka alone. No oracle build, no differential
# compare, no rebuild of ./medaka.
#
# Why this exists (issue #833): `make medaka` deliberately does not gate on
# type errors (the bootstrap emit path builds an ill-typed compiler green —
# see AGENTS.md), and the existing strict gate,
# test/typecheck_compiler_source.sh, needs a separate oracle
# (test/bin/diagnostics_project_main) built and kept fresh after every
# compiler-source edit — during a tight edit-verify loop on e.g. typecheck.mdk,
# rebuilding/refreshing that oracle is the slow part, not the check itself.
# This script answers ONLY "is the compiler source type-clean" by reusing the
# `./medaka check` CLI's OWN exit-code contract (it already exits 1 on any
# ERROR-severity diagnostic anywhere in the loaded project — see
# `checkRoute`/`locatedProjectDiags` in compiler/driver/medaka_cli.mdk), with
# nothing to build beyond `./medaka` itself.
#
# A non-exhaustive match, function, guard or binding in the closure also fails, though `check` only
# warns of one: a constructor added to a compiler ADT without an arm somewhere
# is a panic waiting in the compiler (#1239). The closure has none, so there is no
# allow-list; an arm that cannot be reached says so with a `panic`. An `_ =>` arm
# is exhaustive and is `test/catch_all_census.py`'s business.
#
# Scope (DERIVED from typecheck_compiler_source.sh, not invented): this is the
# first PASS line of that script only — "medaka_cli.mdk closure is
# type-clean" — i.e. `compiler/driver/medaka_cli.mdk` and everything it
# transitively imports (frontend/types/ir/backend/driver/tools: essentially
# the whole compiler). Under the hood, `medaka check` on a multi-module entry
# runs the exact same `analyzeProject` function
# (compiler/driver/diagnostics.mdk) that
# compiler/entries/diagnostics_project_main.mdk (the oracle
# typecheck_compiler_source.sh's first pass drives) also runs — so this is not
# an approximation of that pass, it is the same underlying check reached
# through a different, already-built entry point.
#
# ⚠️ Deliberately NOT covered: typecheck_compiler_source.sh's SECOND pass,
# which also typechecks every compiler/entries/*.mdk (issue #472 — those probe
# files aren't reachable from medaka_cli.mdk's import graph) via one aggregate
# root, ~75s through its oracle — over the sub-minute goal this script exists to hit. typecheck_compiler_source.sh (full run, with its oracle)
# remains the authority for entries coverage; run it (or `make preflight`)
# before relying on that surface. This script is the fast first-line signal
# for the medaka_cli.mdk closure alone.
#
# Usage: sh test/check_self.sh
# Exit:  0 clean (no error and no missing case in the medaka_cli.mdk closure);
#        1 one was found (the located diagnostic is printed);
#        2 ./medaka is missing/not executable — build it first: make medaka.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MEDAKA="$ROOT/medaka"
ENTRY="compiler/driver/medaka_cli.mdk"

[ -x "$MEDAKA" ] || {
  echo "check-self: $MEDAKA not found (or not executable) — build it first: make medaka"
  exit 2
}

# NOTE: run with cwd=$ROOT and pass ENTRY relative, same convention as
# typecheck_compiler_source.sh (module ids are derived from the path string
# passed in, so mixing an absolute entry with the CLI's own root-search would
# risk a mismatch).
out="$(cd "$ROOT" && "$MEDAKA" check "$ENTRY" 2>&1)"
status=$?

if [ "$status" -ne 0 ]; then
  echo "FAIL: compiler source has a type/resolve error (medaka_cli.mdk closure):"
  printf '%s\n' "$out"
  exit 1
fi

# The located non-exhaustive warnings of a `check` output on stdin.
nonexhaustive_of() {
  grep -E '^warning: .*:[0-9]+:[0-9]+: (non-exhaustive |the (arms|clauses) of .* overlap in too many ways|guards may not be exhaustive|refutable binding pattern)' || true
}

# The control keeps the pattern in step with the wording of the four warnings.
control="$(mktemp -d)"
trap 'rm -rf "$control"' EXIT
cat > "$control/probe.mdk" <<'EOF'
data C = A | B | Z

f : C -> Int
f A = 1
f B = 2

g : C -> Int
g c = match c
  A => 1
  B => 2

h : C -> Int
h c
  | f c == 1 = 1

k : C -> Int
k c =
  let A = c
  1

main = println (f A + g B + h A + k A)
EOF
found="$("$MEDAKA" check "$control/probe.mdk" 2>&1 | nonexhaustive_of | wc -l | tr -d ' ')"
if [ "$found" != 4 ]; then
  echo "FAIL: the control program's four missing-case warnings were read as $found; fix nonexhaustive_of in $0"
  exit 1
fi

partial="$(printf '%s\n' "$out" | nonexhaustive_of)"
if [ -n "$partial" ]; then
  echo "FAIL: compiler source leaves a case out (medaka_cli.mdk closure); add it:"
  printf '%s\n' "$partial"
  exit 1
fi

echo "PASS: medaka_cli.mdk closure is type-clean and exhaustive (./medaka check, no oracle)."
exit 0
