#!/bin/sh
# shell-because: trust-anchor — circular: checks the machinery a native gate would run inside
# A compiler linked from units prints what the whole-program compiler prints.
#
# Outside CI `make medaka` links ./medaka from one LLVM module a source module
# (UNITS in test/build_native_medaka.sh). CI and a release link the whole
# program, and every gate at merge runs that binary, so nothing there runs the
# first. This builds the CLI from units into a scratch path, every unit lowered
# into an empty store, has that binary emit the CLI's own graph as one program,
# and compares the text with what this tree's emitter prints for the same graph.
# A unit lowered, stored or linked wrongly makes another compiler, and the
# compiler's own source is the largest program there is to show that on.
#
# It says nothing about speed: LLVM inlines nothing across units, which the
# reports under archive/perf/ (unit-built-compiler-speed) put at half a percent.
#
# It also asks the linker what each unit's object depends on. An edit to one module
# is a build of one unit only while no unit's object reads another's: lld compiles
# a unit again whenever a module it took a definition from changes, and it takes a
# variable's definition whatever its import limit is, unless the definition is
# `weak` (`sharedLinkage`, compiler/backend/llvm_emit.mdk).
#
# Needs ./medaka_emitter built from this tree (`make medaka`).
#
# Usage:  sh test/selfcompile_unit_build.sh
# Exit:   0 the two texts are the same and no unit reads another; 1 not so, or a step failed;
#         2 skipped: no emitter, or a toolchain that cannot link units (no lld).
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EMITTER="${MEDAKA_EMITTER:-$ROOT/medaka_emitter}"
RUNTIME="$ROOT/stdlib/runtime.mdk"
CORE="$ROOT/stdlib/core.mdk"
CLI="$ROOT/compiler/driver/medaka_cli.mdk"
SELFHOST="$ROOT/compiler"
STDLIB="$ROOT/stdlib"

[ -x "$EMITTER" ] || { echo "build native first: make medaka (missing $EMITTER)"; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
OUT="$WORK/medaka_units"

# emit BINARY: the CLI's graph as one program, by BINARY as the emitter. No store
# and no interface file: each binary checks and lowers every module itself.
emit() {
  MEDAKA_EMITTER_MODE=1 MEDAKA_EMIT_UNITS=0 MEDAKA_MODULE_STORE= MEDAKA_NO_INTERFACE=1 \
    "$1" "$RUNTIME" "$CORE" "$CLI" "$SELFHOST" "$STDLIB"
}

# MEDAKA_UNIT_READ_CHECK=1: each unit is lowered a second time against only the rows
# and facts its key names, and the build fails on one that comes out otherwise
# (docs/design/SEPARATE-COMPILATION-DESIGN.md, 2.6).
echo "step 1: the CLI linked from units, every unit lowered, and lowered again against what it read ..."
if ! MEDAKA_BUILD_UNITS=1 MEDAKA_BUILD_CACHE_DIR= MEDAKA_UNIT_STORE="$WORK/units" MEDAKA_MODULE_STORE= \
     MEDAKA_UNIT_IMPORTS="$WORK/imports" MEDAKA_UNIT_READ_CHECK=1 \
     sh "$ROOT/test/build_native_medaka.sh" "$OUT" > "$WORK/build.log" 2>&1; then
  echo "FAIL (unit build):"; tail -n 40 "$WORK/build.log"; exit 1
fi
if ! grep -q 'units and the entry' "$WORK/build.log"; then
  # A build with no lld links one module with clang and names the path `plain`.
  if grep -q '(plain' "$WORK/build.log"; then
    echo "SKIP: this toolchain links no units (no lld)"; exit 2
  fi
  echo "FAIL: the build did not link units. Its log:"; tail -n 40 "$WORK/build.log"; exit 1
fi
grep 'units and the entry' "$WORK/build.log" | sed 's/^ */  /'
if ! grep -q 'stage B: built .*-hot,' "$WORK/build.log"; then
  echo "  imports not asked about: the link's import policy is not \`hot\`"
elif [ ! -f "$WORK/imports" ]; then
  echo "FAIL: the build listed no imports (MEDAKA_UNIT_IMPORTS)"; exit 1
elif [ -s "$WORK/imports" ]; then
  echo "FAIL: $(wc -l < "$WORK/imports" | tr -d ' ') times a unit's object reads another module, so an edit there compiles it again. The first:"
  head -n 5 "$WORK/imports"; exit 1
else
  echo "  no unit's object reads another module"
fi

echo "step 2: the unit-built CLI emits the CLI ..."
if ! emit "$OUT" > "$WORK/units.ll" 2> "$WORK/units.err"; then
  echo "FAIL (the unit-built compiler's emit):"; tail -n 40 "$WORK/units.err"; exit 1
fi

echo "step 3: this tree's emitter emits the CLI ..."
if ! emit "$EMITTER" > "$WORK/whole.ll" 2> "$WORK/whole.err"; then
  echo "FAIL (the emitter's emit):"; tail -n 40 "$WORK/whole.err"; exit 1
fi

if [ ! -s "$WORK/whole.ll" ]; then
  echo "FAIL: the emitter printed nothing"; exit 1
fi
if cmp -s "$WORK/units.ll" "$WORK/whole.ll"; then
  echo "PASS: the unit-built compiler prints the compiler's IR as the emitter does ($(wc -c < "$WORK/whole.ll" | tr -d ' ') bytes)."
  exit 0
fi
echo "FAIL: the unit-built compiler prints another program than the emitter. First difference:"
cmp "$WORK/units.ll" "$WORK/whole.ll" | head -n 1
diff "$WORK/units.ll" "$WORK/whole.ll" | head -n 20
exit 1
