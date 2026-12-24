#!/usr/bin/env bash
# diff_wasm_modules.sh — Slice W9 differential gate (WASMGC-DESIGN.md §9 / §8).  The
# MULTI-MODULE + REAL-PRELUDE peer of diff_wasm_typed.sh: it drives the
# wasm_emit_modules_main entry through the FULL `medaka build` front end (loader →
# elaborateModules with the REAL core.mdk prelude → core_ir_lower → DCE → wasm_emit),
# so dispatch flows through the real prelude and DCE prunes it to what each program
# reaches.  For each fixture (a single .mdk OR a multi-file program dir with entry.mdk),
# oracle = the native-compiled `medaka build`; emitter = the modules entry → WAT →
# wasm-tools → Node 24 → byte-diff stdout AND stderr AND exit code.
#
# #531: this gate used to compare stdout ONLY, discarding the oracle's stderr
# outright (`2>/dev/null`) and capturing wasm's stderr to a file that was never
# compared — and never looked at either engine's exit code. Any divergence living
# in stderr or the exit code (which is most of the interesting native/wasm trap
# surface — a coded panic vs a bare engine trap, a wrong exit status) passed
# silently: both engines print the same (possibly empty) stdout, and empty ==
# empty reads as a pass. #371 (wasm poly `/`/`%` briefly emitting a raw engine
# trap instead of the coded `[E-DIV-ZERO]`/`[E-MOD-ZERO]` line) is exactly this
# shape and had to be pinned with bespoke per-fixture stderr-grepping asserts
# because the generic compare could not see it. It now can: every fixture's
# native/wasm run is compared on all three channels, generically.
#
# REAL-PRELUDE GAP HANDLING (W9 incremental landing — see the slice writeup):
# the DCE'd real prelude retains every impl WHOLE, including POINT-FREE impls
# (`toList = identity`, `length = fold g 0`, `foldMap f = fold …`) whose source clause
# arity is LESS than the method's user arity.  Eta-expanding them correctly needs the
# method's declared-interface arity (to separate user args from forwarded `requires`
# dicts), which the WasmGC emitter does not yet thread (the install*-hook the LLVM
# emitter has, that wasm_emit deliberately lacks).  Until that lands, EVERY real-prelude
# program emits invalid WAT at those impls.  This gate therefore classifies a fixture
# that fails ONLY at wasm-tools validate as a KNOWN-GAP SKIP (not a failure), reports
# it, and still FAILS on any fixture that emits+validates+runs but byte-DIFFERS — so it
# locks in correctness for whatever the modules path CAN do while making the remaining
# MVP gap explicit.  A fixture that fully passes is an `ok`.
# Under another shell (`sh <script>`), start again in bash: dash stops at bash syntax
# with exit 2, the code of a toolchain skip.
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MEDAKA="$ROOT/medaka"
EMITTER="$ROOT/medaka_emitter"
EMITBIN="$ROOT/test/bin/wasm_emit_modules_main"
RUNTIME="$ROOT/stdlib/runtime.mdk"
CORE="$ROOT/stdlib/core.mdk"
STDLIB="$ROOT/stdlib"
FIXDIR="$ROOT/test/wasm/fixtures_modules"
RUNJS="$ROOT/test/wasm/run.js"
CC="${CC:-clang}"

# Dictionary/instance-resolution `gap` messages of wasm_emit.mdk (layer-15 "no impl of
# method", F10 dispatch-arm arity, W5 dict param / forwarded dict / RNone witness /
# CDict over unknown function, E23 CDict value over unknown function).  Derived from
# every gap call site, not guessed; documented MVP feature gaps (unsupported node/op/
# extern, native-only FFI, out-of-slice RNone/RScalar routes) are NOT in this set.
is_dict_resolution_failure() {
  grep -qE "no impl of method '|no method table for instance '|is not a slot of interface '|has no single callee|dispatch arm for '|dict param '.*' not in scope|forwarded dict '.*' not in scope|RNone route as a dict witness|CDict (value )?over unknown function" "$1"
}

# A tolerated GAP is a `gap`-helper panic that is not a resolution failure.
is_tolerated_gap() {
  grep -q 'wasm_emit gap — ' "$1" && ! is_dict_resolution_failure "$1"
}

# Classifier probe: `--classify <emit.err>` prints GAP or FAIL for a seeded emit error.
if [ "${1:-}" = "--classify" ]; then
  if is_tolerated_gap "$2"; then echo GAP; else echo FAIL; fi
  exit 0
fi

# ── Per-fixture worker (parallel fan-out target) ───────────────────────────────
# Re-invoked as `bash "$0" --one <name> <entry> <root>` under an xargs -P pool.
# Writes an outcome code to $RESULTDIR/<name>.status: 0=ok, 1=FAIL (real
# divergence / build / parse / TMC-assert), 2=GAP (known MVP emit/validate gap —
# NOT a failure). Shared state via env; per-fixture .err (no shared scratch).
if [ "${1:-}" = "--one" ]; then
  name="$2"; entry="$3"; root="$4"
  obin="$WORKDIR/$name.oracle"; wat="$WORKDIR/$name.wat"; wasm="$WORKDIR/$name.wasm"
  st=0; msg=""
  if ! "$MEDAKA" build "$entry" -o "$obin" >"$WORKDIR/$name.build.err" 2>&1; then
    msg="$(printf 'FAIL %s (oracle build)\n%s' "$name" "$(cat "$WORKDIR/$name.build.err")")"; st=1
  elif ! "$EMITBIN" "$RUNTIME" "$CORE" "$entry" "$root" "$STDLIB" > "$wat" 2>"$WORKDIR/$name.emit.err"; then
    # Only a message produced by wasm_emit.mdk's own `gap` helper (the literal
    # substring "wasm_emit gap — ", emitted by every documented known-gap panic)
    # is a tolerated GAP, and not even every such message: a dictionary/instance
    # RESOLUTION failure (see is_dict_resolution_failure) reports a dispatch the
    # emitter should have resolved, not a missing MVP feature, so it is a FAIL.
    # Any other emit-time panic (e.g. a hard closure-check panic, S4) is a real
    # FAIL too — classifying it as GAP would silently hide the exact regression
    # class this gate exists to catch loudly.
    if is_tolerated_gap "$WORKDIR/$name.emit.err"; then
      msg="$(printf 'GAP  %s (emit) %s' "$name" "$(head -1 "$WORKDIR/$name.emit.err" | sed 's/.*gap — //')")"; st=2
    else
      msg="$(printf 'FAIL %s (emit)\n%s' "$name" "$(cat "$WORKDIR/$name.emit.err")")"; st=1
    fi
  elif ! wasm-tools parse "$wat" -o "$wasm" 2>"$WORKDIR/$name.parse.err"; then
    msg="$(printf 'FAIL %s (wasm-tools parse)\n%s' "$name" "$(head -2 "$WORKDIR/$name.parse.err")")"; st=1
  elif ! wasm-tools validate --features=all "$wasm" 2>"$WORKDIR/$name.val.err"; then
    msg="$(printf 'GAP  %s (validate: real-prelude point-free impl arity — %s)' "$name" "$(head -1 "$WORKDIR/$name.val.err")")"; st=2
  else
    # #531: compare ALL THREE channels — stdout, stderr, and exit code — for BOTH
    # engines, generically, not just stdout. A trap-shaped divergence (coded panic
    # vs bare engine trap, or a differing exit status) shows up on stderr/exit even
    # when stdout is identical (often empty on both sides), so stdout alone cannot
    # see it. Native's stderr used to be discarded outright (`2>/dev/null`).
    ref="$("$obin" 2>"$WORKDIR/$name.oracle.err")"; orc=$?
    got="$("$NODE" "$RUNJS" "$wasm" 2>"$WORKDIR/$name.run.err")"; wrc=$?
    oerr="$(cat "$WORKDIR/$name.oracle.err" 2>/dev/null)"
    werr="$(cat "$WORKDIR/$name.run.err" 2>/dev/null)"
    if [ "$ref" = "$got" ] && [ "$oerr" = "$werr" ] && [ "$orc" = "$wrc" ]; then
      msg="ok   $name -> $ref"
    else
      diverges=""
      [ "$ref" = "$got" ] || diverges="${diverges}stdout "
      [ "$oerr" = "$werr" ] || diverges="${diverges}stderr "
      [ "$orc" = "$wrc" ] || diverges="${diverges}exit "
      msg="$(printf 'FAIL %s (diverges: %s)\n  oracle: stdout=%s stderr=%s exit=%s\n  wasm  : stdout=%s stderr=%s exit=%s' \
        "$name" "$diverges" "$ref" "$oerr" "$orc" "$got" "$werr" "$wrc")"
      st=1
    fi
    # layer-8 IR-shape assertion for the dispatched List map fixture (must lower to
    # a dest-passing loop with 0 recursive self-calls — a dropped impl-TMC overflows V8).
    if [ "$st" = 0 ] && [ "$name" = "w_dispatch_map_stack.mdk" ]; then
      mapbody="$(awk '/func \$f.impl.4c697374.6d6170/{f=1} f&&/^  \(func /&&!/f.impl.4c697374.6d6170/{f=0} f' "$wat")"
      rec="$(printf '%s' "$mapbody" | grep -c 'call \$f.impl.4c697374.6d6170')"
      lp="$(printf '%s' "$mapbody" | grep -c 'loop \$l.tmcloop.0')"
      if [ "$rec" -eq 0 ] && [ "$lp" -ge 1 ]; then
        msg="$msg
TMC-ASSERT ok   $name: \$f.impl.4c697374.6d6170 is a dest-passing loop, 0 recursive call"
      else
        msg="$(printf '%s\nTMC-ASSERT FAIL %s: recursive-call=%s loop=%s (expected 0 / >=1)' "$msg" "$name" "$rec" "$lp")"; st=1
      fi
    fi
    # P0-7 return_call assertion: the un-annotated Num-poly self-tail-recursive
    # `polyLoop` lowers its recursive call to a CDict head; it MUST become a
    # `return_call` (constant stack), NOT a plain `call` + `return`.  We check the
    # $..__polyLoop function body has >=1 `return_call $..__polyLoop` and 0 plain
    # `call $..__polyLoop` (the sole plain call to it is from `main`, a separate fn).
    if [ "$st" = 0 ] && [ "$name" = "w_polynum_tail_stack.mdk" ]; then
      lpbody="$(awk '/func \$f[.]user[.][0-9a-f]*706f6c794c6f6f70 /{f=1} f&&/^  \(func /&&!/706f6c794c6f6f70 /{f=0} f' "$wat")"
      plain="$(printf '%s' "$lpbody" | grep -cE '^\s*call \$f[.]user[.][0-9a-f]*706f6c794c6f6f70')"
      rc="$(printf '%s' "$lpbody" | grep -cE 'return_call \$f[.]user[.][0-9a-f]*706f6c794c6f6f70')"
      if [ "$rc" -ge 1 ] && [ "$plain" -eq 0 ]; then
        msg="$msg
RETCALL-ASSERT ok   $name: recursive self-call is return_call, 0 plain call"
      else
        msg="$(printf '%s\nRETCALL-ASSERT FAIL %s: plain-call=%s return_call=%s (expected 0 / >=1)' "$msg" "$name" "$plain" "$rc")"; st=1
      fi
    fi
    # A dispatched implementation may use `return_call` only for its own exact
    # callable key. The simple fixture pins one self edge; the multi-module
    # fixture keeps same-spelled IA/IB implementations live and proves IA never
    # tail-calls IB just because both methods are named `walk`.
    if [ "$st" = 0 ] && [ "$name" = "w_selftail_dict.mdk" ]; then
      walkbody="$(awk '/func \$f.impl.7a5a775f35665f73656c667461696c5f35665f646963745f32655f436f756e746572.77616c6b /{f=1} f&&/^  \(func /&&!/f.impl.7a5a775f35665f73656c667461696c5f35665f646963745f32655f436f756e746572.77616c6b /{f=0} f' "$wat")"
      plain="$(printf '%s' "$walkbody" | grep -cE '^[[:space:]]*call \$f.impl.7a5a775f35665f73656c667461696c5f35665f646963745f32655f436f756e746572.77616c6b')"
      rc="$(printf '%s' "$walkbody" | grep -cF 'return_call $f.impl.7a5a775f35665f73656c667461696c5f35665f646963745f32655f436f756e746572.77616c6b')"
      if [ "$rc" -eq 1 ] && [ "$plain" -eq 0 ]; then
        msg="$msg
SELFKEY-ASSERT ok   $name: exactly 1 self return_call, 0 plain self call"
      else
        msg="$(printf '%s\nSELFKEY-ASSERT FAIL %s: plain-self-call=%s self-return-call=%s (expected 0 / 1)' "$msg" "$name" "$plain" "$rc")"; st=1
      fi
    fi
    if [ "$st" = 0 ] && [ "$name" = "w_selfkey_foreign" ]; then
      ia_lines="$(grep -E '^  \(func \$f[.]impl[.][0-9a-f]*5f33615f5f33615f49415f37635f[0-9a-f]*[.]77616c6b ' "$wat")"
      ib_lines="$(grep -E '^  \(func \$f[.]impl[.][0-9a-f]*5f33615f5f33615f49425f37635f[0-9a-f]*[.]77616c6b ' "$wat")"
      ia_defs="$(printf '%s\n' "$ia_lines" | grep -c '^  (func ')"
      ib_defs="$(printf '%s\n' "$ib_lines" | grep -c '^  (func ')"
      ia_sym="$(printf '%s\n' "$ia_lines" | head -1 | sed -E 's/^  \(func (\$[^ ]+).*/\1/')"
      ib_sym="$(printf '%s\n' "$ib_lines" | head -1 | sed -E 's/^  \(func (\$[^ ]+).*/\1/')"
      iabody="$(awk -v needle="  (func $ia_sym " 'index($0, needle)==1 {f=1} f&&/^  \(func /&&index($0, needle)!=1 {f=0} f' "$wat")"
      foreign_rc="$(printf '%s' "$iabody" | grep -cF "return_call $ib_sym")"
      if [ "$ia_defs" -eq 1 ] && [ "$ib_defs" -eq 1 ] && [ "$foreign_rc" -eq 0 ]; then
        msg="$msg
SELFKEY-ASSERT ok   $name: both qualified impls live; IA has 0 return_call to IB"
      else
        msg="$(printf '%s\nSELFKEY-ASSERT FAIL %s: IA-defs=%s IB-defs=%s IA-to-IB-return=%s (expected 1 / 1 / 0)' "$msg" "$name" "$ia_defs" "$ib_defs" "$foreign_rc")"; st=1
      fi
    fi
    # S-wasm-rebuild-hoist re-pin (#2255 item 1 / #2256, 4b91ef988): a capture-free
    # lifted let-group member's `$clos` must be read from the hoisted `constLgClosure`
    # global, never re-rebuilt on a tail-recursive re-entry. A reverted hoist re-emits
    # a `ref.func $mdk_lgN_<name>` immediately followed by the
    # `i32.const`/`array.new_fixed $argarr 0`/`struct.new $clos` rebuild sequence, at
    # `$mdk_lg0_dbl`'s use site (emitSelfRecLocalBind) and/or `$mdk_lg2_sumTo`'s
    # prologue (emitLgLifted) — every OTHER `ref.func` targeting a lifted let-group
    # member is the two hoisted `(global $mdk_cc_*` initializers, which read it once.
    # So `ref.func $mdk_lg` must occur ONLY on a `(global $mdk_cc_*` line, never inside
    # a function body — unlike `struct.new $clos` alone, which also legitimately
    # appears in the unrelated `$mdk_pap` partial-application closure builder and so
    # can't be used as the discriminator by itself.
    if [ "$st" = 0 ] && [ "$name" = "w13_lg_capture_free_tailrec.mdk" ]; then
      total="$(grep -c 'ref\.func \$f[.]gen[.]group[.]' "$wat")"
      hoisted="$(grep -c '(global \$g[.]const[.].*ref\.func \$f[.]gen[.]group[.]' "$wat")"
      if [ "$hoisted" -ge 1 ] && [ "$total" -eq "$hoisted" ]; then
        msg="$msg
HOIST-ASSERT ok   $name: ref.func \$mdk_lg only in hoisted globals ($hoisted), 0 in function bodies"
      else
        msg="$(printf '%s\nHOIST-ASSERT FAIL %s: ref.func \\$mdk_lg total=%s hoisted-global=%s (expected equal, >=1)' "$msg" "$name" "$total" "$hoisted")"; st=1
      fi
    fi
  fi
  echo "$st" > "$RESULTDIR/$name.status"
  printf '%s\n' "$msg"
  exit 0
fi

command -v wasm-tools >/dev/null 2>&1 || { echo "wasm-tools not on PATH — skipping W9 gate"; exit 2; }
command -v "$CC" >/dev/null 2>&1 || { echo "no C compiler ($CC) — skipping W9 gate"; exit 2; }
[ -x "$MEDAKA" ] || { echo "build the native compiler first: make medaka (missing $MEDAKA)"; exit 2; }
[ -x "$EMITBIN" ] || { echo "build the wasm modules emitter: sh test/wasm/build_wasm_oracle.sh (missing $EMITBIN)"; exit 2; }

# ── Node >= 22 selection (finalized WasmGC encoding) ─────────────────────────
NODE=node
major=$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
if [ "$major" -lt 22 ]; then
  export NVM_DIR="$HOME/.nvm"
  # shellcheck disable=SC1091
  [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh" >/dev/null 2>&1 && nvm use 24 >/dev/null 2>&1 || true
  major=$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
fi
if [ "$major" -lt 22 ]; then
  echo "W9 SKIP  Node >= 22 required for the finalized WasmGC encoding (have $($NODE --version 2>/dev/null))"
  exit 2
fi

[ -x "$EMITTER" ] && export MEDAKA_EMITTER="$EMITTER"

WORK="$(mktemp -d)"
RESULTS="$(mktemp -d)"
trap 'rm -rf "$WORK" "$RESULTS"' EXIT

# Build the worklist: single-file fixtures + multi-file program dirs, each as a
# tab-separated "<name>\t<entry>\t<root>" line, then fan across an xargs -P pool of
# --one workers (see top of file). NODE resolved to an absolute path once.
JOBS="${JOBS:-$(sysctl -n hw.logicalcpu 2>/dev/null || nproc 2>/dev/null || echo 4)}"
NODE_ABS="$(command -v "$NODE" 2>/dev/null || echo "$NODE")"
{
  for f in "$FIXDIR"/*.mdk; do
    [ -f "$f" ] || continue
    printf '%s\t%s\t%s\n' "$(basename "$f")" "$f" "$(dirname "$f")"
  done
  for dir in "$FIXDIR"/*/; do
    [ -d "$dir" ] || continue
    entry="${dir%/}/entry.mdk"
    [ -f "$entry" ] || continue
    printf '%s\t%s\t%s\n' "$(basename "${dir%/}")" "$entry" "${dir%/}"
  done
  # The located-trap fixtures: native and wasm must print the same
  # `file:line:col: runtime error [E-..]: ..` line (test/diff_compiler_eval_json_test.mdk
  # pins that line against `medaka run`).  Their imported module sits in a
  # subdirectory, so each is its own root.
  for f in "$ROOT"/test/trap_site_fixtures/*.mdk; do
    [ -f "$f" ] || continue
    printf '%s\t%s\t%s\n' "trap_site_$(basename "$f")" "$f" "$(dirname "$f")"
  done
  # The test-sibling fixtures: each `<subject>_test.mdk` carries a `main` that
  # reads its subject's private names, so native and wasm must agree on what
  # the privileged view computes.  The fixture directory is the root.
  for f in "$ROOT"/test/sibling_view_fixtures/p*_test.mdk "$ROOT"/test/sibling_view_fixtures/counter_test.mdk; do
    [ -f "$f" ] || continue
    printf '%s\t%s\t%s\n' "sibling_view_$(basename "$f")" "$f" "$(dirname "$f")"
  done
  # An entry file whose name is not a WAT identifier: its module id is part of
  # every type word it declares (`café(1).Mod5`, #1397), and the emitted type
  # and impl names must still be legal.  Generated here, not committed, so the
  # shared corpus carries no such file name.
  mkdir -p "$WORK/nonident"
  cp "$FIXDIR/eq_custom_dispatch.mdk" "$WORK/nonident/café(1).mdk"
  printf '%s\t%s\t%s\n' "nonident_entry" "$WORK/nonident/café(1).mdk" "$WORK/nonident"
  # An entry whose module id is the prelude's.
  mkdir -p "$WORK/coreentry"
  cp "$FIXDIR/core_named_entry.mdk" "$WORK/coreentry/core.mdk"
  printf '%s\t%s\t%s\n' "core_entry" "$WORK/coreentry/core.mdk" "$WORK/coreentry"
} > "$WORK/worklist.tsv"

MEDAKA="$MEDAKA" EMITBIN="$EMITBIN" RUNTIME="$RUNTIME" CORE="$CORE" STDLIB="$STDLIB" \
MEDAKA_EMITTER="${MEDAKA_EMITTER:-$EMITTER}" NODE="$NODE_ABS" RUNJS="$RUNJS" \
WORKDIR="$WORK" RESULTDIR="$RESULTS" \
  xargs -P "$JOBS" -n 3 bash "$0" --one < "$WORK/worklist.tsv"

pass=0; fail=0; gap=0
for s in "$RESULTS"/*.status; do
  [ -f "$s" ] || continue
  case "$(cat "$s")" in
    0) pass=$((pass+1)) ;;
    2) gap=$((gap+1)) ;;
    *) fail=$((fail+1)) ;;
  esac
done

checked=$((pass+fail+gap))
printf '\n%d ok, %d gap (known real-prelude MVP gap), %d failing (%d checked)\n' "$pass" "$gap" "$fail" "$checked"
# checked == 0 means the worklist/result plumbing produced NOTHING to compare (e.g.
# an empty fixture dir, or every --one worker dying before writing a .status) — that
# must NOT read as a pass. [ "$fail" -eq 0 ] alone is true on 0/0/0, which is the
# exact "reported success having compared nothing" disease this gate exists to avoid
# in the stdout/stderr/exit dimension; do not let it reappear in the fixture-count
# dimension too.
if [ "$checked" -eq 0 ]; then
  echo "FAIL  0 fixtures checked — worklist or --one workers produced no results (this is NOT a pass)"
  exit 1
fi
# Green when nothing DIVERGES (a known-gap SKIP is not a failure); fails on a real
# byte-diff or an unexpected build/parse error.
[ "$fail" -eq 0 ]
