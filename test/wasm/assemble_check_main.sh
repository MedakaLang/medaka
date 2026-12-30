#!/usr/bin/env bash
# assemble_check_main.sh — a whole compiler entry assembles on Wasm.
#
# `compiler/entries/check_main.mdk` (lexer to typechecker, with the real prelude) is
# emitted as WAT, which must parse and validate, and in which every `$mdk_w_*` function
# that is referenced must be defined.  Small fixtures do not reach what this one does:
#   - the demand plan decides which functions get a closure wrapper, and a form of
#     expression it does not walk leaves a `ref.func` of a wrapper that is never written;
#   - a constructor with fields used as a value needs a closure;
#   - a decision tree's literal switch inside a constructor's case leaves no value on the
#     stack, since each of its paths branches away.
#
# Validation is fatal; REQUIRE_VALIDATE=0 makes it a report.
# Under another shell (`sh <script>`), start again in bash: dash stops at bash syntax
# with exit 2, the code of a toolchain skip.
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
EMITBIN="$ROOT/test/bin/wasm_emit_modules_main"
RUNTIME="$ROOT/stdlib/runtime.mdk"
CORE="$ROOT/stdlib/core.mdk"
ENTRY="$ROOT/compiler/entries/check_main.mdk"
SELFHOST="$ROOT/compiler"
STDLIB="$ROOT/stdlib"

command -v wasm-tools >/dev/null 2>&1 || { echo "wasm-tools not on PATH — skipping linkage gate"; exit 2; }
[ -x "$EMITBIN" ] || { echo "build the wasm modules emitter: sh test/wasm/build_wasm_oracle.sh (missing $EMITBIN)"; exit 2; }

WAT="$(mktemp /tmp/assemble_check_main.XXXXXX.wat)"
WASM="$(mktemp /tmp/assemble_check_main.XXXXXX.wasm)"
trap 'rm -f "$WAT" "$WASM"' EXIT

echo "emitting check_main front-end -> WAT ..."
"$EMITBIN" "$RUNTIME" "$CORE" "$ENTRY" "$SELFHOST" "$STDLIB" > "$WAT" 2>/dev/null
[ -s "$WAT" ] || { echo "FAIL: emitter produced empty WAT"; exit 1; }
echo "  WAT: $(wc -l < "$WAT") lines"

# ── linkage invariant: every referenced $mdk_w_* func is also defined ────────────
DEFS="$(grep -oE '\(func \$mdk_w_[A-Za-z0-9_]+' "$WAT" | sed 's/(func //' | sort -u)"
REFS="$(grep -oE '\$mdk_w_[A-Za-z0-9_]+' "$WAT" | sort -u)"
MISSING="$(comm -13 <(printf '%s\n' "$DEFS") <(printf '%s\n' "$REFS"))"
NMISS="$(printf '%s' "$MISSING" | grep -c . )"
if [ "$NMISS" -ne 0 ]; then
  echo "FAIL: $NMISS referenced \$mdk_w_* funcs are NOT defined:"
  printf '%s\n' "$MISSING" | sed 's/^/    /'
  exit 1
fi
echo "  linkage ok: 0 referenced-but-undefined \$mdk_w_* funcs"

# ── wasm-tools parse: the hard ASSEMBLE assertion ────────────────────────────────
if ! wasm-tools parse "$WAT" -o "$WASM" 2>/tmp/assemble_check_main.parseerr; then
  echo "FAIL: wasm-tools parse rejected the WAT:"
  sed 's/^/    /' /tmp/assemble_check_main.parseerr | head -8
  exit 1
fi
echo "ASSEMBLE_OK"

# ── wasm-tools validate: fatal by default (REQUIRE_VALIDATE=0 demotes to a report) ──
if wasm-tools validate "$WASM" 2>/tmp/assemble_check_main.valerr; then
  echo "VALIDATE_OK"
else
  echo "validate: FAILED — see the error below + the script header for the residual class"
  sed 's/^/    /' /tmp/assemble_check_main.valerr | head -4
  if [ "${REQUIRE_VALIDATE:-1}" = "1" ]; then exit 1; fi
fi
exit 0
