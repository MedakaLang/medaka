#!/bin/sh
# Product parity: Float record-field and constructor-pattern paths compile through both Wasm products.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RUNTIME="$ROOT/stdlib/runtime.mdk"; CORE="$ROOT/stdlib/core.mdk"
MODULES="$ROOT/test/bin/wasm_emit_modules_main"; PLAYGROUND="$ROOT/playground/dist/playground.wasm"
WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT HUP INT TERM
cat > "$WORK/input.mdk" <<'EOF'
data R = R { u : Float }

negR : R -> Float
negR r = -r.u

main = println (negR (R { u = 1.5 }) < 0.0)
EOF
printf '%s\n' True > "$WORK/expected"
fail=0; checks=0
bad() { echo "FAIL $1"; fail=$((fail + 1)); }
check_wat() {
  label="$1"; wat="$2"; wasm="$WORK/$label.wasm"; checks=$((checks + 1))
  [ -s "$wat" ] || { bad "$label emitted empty WAT"; return; }
  wasm-tools parse "$wat" -o "$wasm" >"$WORK/$label.parse.out" 2>"$WORK/$label.parse.err" || { bad "$label WAT did not parse"; return; }
  wasm-tools validate --features=all "$wasm" >"$WORK/$label.validate.out" 2>"$WORK/$label.validate.err" || { bad "$label Wasm did not validate"; return; }
  node "$ROOT/test/wasm/run.js" "$wasm" >"$WORK/$label.out" 2>"$WORK/$label.err" || { bad "$label Wasm run exited nonzero"; return; }
  [ ! -s "$WORK/$label.err" ] || { bad "$label Wasm wrote stderr"; return; }
  cmp -s "$WORK/expected" "$WORK/$label.out" || bad "$label stdout differed"
}
check_cli() {
  label="$1"; wasm="$WORK/$label.wasm"; checks=$((checks + 1))
  [ -s "$wasm" ] || { bad "$label emitted empty Wasm"; return; }
  wasm-tools validate --features=all "$wasm" >"$WORK/$label.validate.out" 2>"$WORK/$label.validate.err" || { bad "$label Wasm did not validate"; return; }
  node "$ROOT/test/wasm/run.js" "$wasm" >"$WORK/$label.out" 2>"$WORK/$label.err" || { bad "$label Wasm run exited nonzero"; return; }
  [ ! -s "$WORK/$label.err" ] || { bad "$label Wasm wrote stderr"; return; }
  cmp -s "$WORK/expected" "$WORK/$label.out" || bad "$label stdout differed"
}
check_product_imports() {
  checks=$((checks + 1))
  node - "$@" <<'JS' || bad "product static import sets differ"
const fs = require('node:fs');
const imports = (file) => WebAssembly.Module.imports(new WebAssembly.Module(fs.readFileSync(file)))
  .map(({ module, name, kind }) => JSON.stringify([module, name, kind])).sort();
const sets = process.argv.slice(2).map(imports);
if (sets.some((set) => !set.length || JSON.stringify(set) !== JSON.stringify(sets[0]))) process.exit(1);
JS
}
command -v wasm-tools >/dev/null 2>&1 || bad "wasm-tools unavailable"
command -v node >/dev/null 2>&1 || bad "node unavailable"
bash "$ROOT/playground/build_playground_wasm.sh" >"$WORK/build.out" 2>"$WORK/build.err" || bad "fresh playground build failed"
# A phone's browser gives a worker a small stack, and its quick compile tier several times
# V8's frame size. The compiler walks the prelude's declarations on every compile, so a
# walk that takes a frame for each one fails there on any program: 90 KB in V8's baseline
# tier is half as much again as a short program needs and less than such a walk takes.
checks=$((checks + 1))
node --liftoff-only --stack-size=90 "$ROOT/playground/dev_compile_node.mjs" \
  --interface "$ROOT/playground/dist/core.mdki" \
  --fingerprint "$ROOT/playground/dist/compiler_fingerprint.txt" \
  "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/stack.wat" 2>"$WORK/stack.err" \
  || bad "the playground compiler needs more than 90 KB of stack for a short program"
# Compile scratch entry copies that report the plan retained after successful
# gateway validation. The comments are stripped before comparing renderer text.
cp -R "$ROOT/compiler" "$WORK/compiler"
node - "$WORK/compiler" <<'JS' || bad "observation patch failed"
const fs = require('node:fs');
const dir = process.argv[2] + '/entries/';
const comment = 'stringConcat (map (i => ";; DEMAND \\{i.namespace} \\{i.field}\\n") demand.imports)';
function patch(file, from, to) {
  const path = dir + file, source = fs.readFileSync(path, 'utf8');
  if (source.split(from).length !== 2) throw Error(`observation site changed: ${file}`);
  fs.writeFileSync(path, source.replace(from, to));
}
const observe = `let observed = match plan.wasmPhysical
        Some demand => ${comment}
        None => panic "missing demand"
      let _ = putStr observed
      putStr text`;
patch('wasm_emit_modules_main.mdk', '    Ok text => putStr text', '    Ok text =>\n      ' + observe);
const pgObserve = `let observed = match plan.wasmPhysical
          Some demand => ${comment}
          None => panic "missing demand"
        let _ = putStr observed
        putStr text`;
patch('playground_main.mdk', '        emitWatMarker warnTriples\n        putStr text', '        emitWatMarker warnTriples\n        ' + pgObserve);
JS
# The observation binary only emits Wasm for a handful of small inputs and is
# compared by its output, so it links unoptimised and without LTO: the same
# emitter text, a quarter of the CPU.
MEDAKA_STRICT=1 MEDAKA_CLANG_OPT=-O0 MEDAKA_NO_LTO=1 "$ROOT/medaka" build --allow-internal "$WORK/compiler/entries/wasm_emit_modules_main.mdk" -o "$WORK/observe-modules" >"$WORK/observe-build.out" 2>"$WORK/observe-build.err" || bad "observation entry build failed"
"$MODULES" "$RUNTIME" "$CORE" "$WORK/compiler/entries/playground_main.mdk" "$WORK/compiler" "$ROOT/stdlib" >"$WORK/observe-playground.wat" 2>"$WORK/observe-playground.err" || bad "observation playground emission failed"
wasm-tools parse "$WORK/observe-playground.wat" -o "$WORK/observe-playground.wasm" || bad "observation playground parse failed"
wasm-tools validate --features=all "$WORK/observe-playground.wasm" || bad "observation playground validation failed"
check_observed() {
  case_name="$1"; modules_label="$2"; playground_label="$3"; cli_label="$4"
  checks=$((checks + 1))
  "$WORK/observe-modules" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/observe-modules-$case_name.wat" 2>"$WORK/observe-modules-$case_name.err" || { bad "$case_name observed modules failed"; return; }
  node "$ROOT/playground/dev_compile_node.mjs" "$WORK/observe-playground.wasm" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/observe-playground-$case_name.wat" 2>"$WORK/observe-playground-$case_name.err" || { bad "$case_name observed playground failed"; return; }
  MEDAKA_STRICT=1 MEDAKA_WASM_EMITTER="$WORK/observe-modules" "$ROOT/medaka" build --target wasm --keep-ir "$WORK/input.mdk" -o "$WORK/observe-cli-$case_name.wasm" >"$WORK/observe-cli-$case_name.out" 2>"$WORK/observe-cli-$case_name.err" || { bad "$case_name observed CLI failed"; return; }
  wasm-tools parse "$WORK/observe-modules-$case_name.wat" -o "$WORK/observe-modules-$case_name.wasm" || { bad "$case_name observed modules parse failed"; return; }
  wasm-tools parse "$WORK/observe-playground-$case_name.wat" -o "$WORK/observe-playground-$case_name.wasm" || { bad "$case_name observed playground parse failed"; return; }
  cmp -s "$WORK/observe-modules-$case_name.wasm" "$WORK/$modules_label.wasm" || bad "$case_name modules artifact changed"
  cmp -s "$WORK/observe-playground-$case_name.wasm" "$WORK/$playground_label.wasm" || bad "$case_name playground artifact changed"
  cmp -s "$WORK/observe-cli-$case_name.wasm" "$WORK/$cli_label.wasm" || bad "$case_name CLI artifact changed"
  node - "$WORK" "$case_name" "$modules_label" "$playground_label" "$cli_label" <<'JS' || bad "$case_name validated import projection mismatch"
const fs = require('node:fs'), [dir, name, ...labels] = process.argv.slice(2);
const observers = [`observe-modules-${name}.wat`, `observe-playground-${name}.wat`, `observe-cli-${name}.wasm.wat`];
for (let i = 0; i < observers.length; i++) {
  const source = fs.readFileSync(`${dir}/${observers[i]}`, 'utf8');
  const demand = [...source.matchAll(/^;; DEMAND (\S+) (\S+)$/gm)].map(m => JSON.stringify([m[1], m[2], 'function'])).sort();
  const clean = source.replace(/^;; DEMAND .*\n/gm, '');
  const actual = WebAssembly.Module.imports(new WebAssembly.Module(fs.readFileSync(`${dir}/${labels[i]}.wasm`)))
    .map(({module, name, kind}) => JSON.stringify([module, name, kind])).sort();
  if (!demand.length || JSON.stringify(demand) !== JSON.stringify(actual)) throw Error(`${name}: ${labels[i]} demand mismatch`);
  const originalWat = labels[i].startsWith('cli') ? `${labels[i]}.wasm.wat` : `${labels[i]}.wat`;
  if (clean !== fs.readFileSync(`${dir}/${originalWat}`, 'utf8')) throw Error(`${name}: ${labels[i]} WAT changed`);
}
JS
}
# Scanner dispatch-TMC keeps prelude tokenization within the browser stack.
cat > "$WORK/scanner.mdk" <<'EOF'
import frontend.lexer.{tokenize}
main = length (tokenize "main = 42")
EOF
checks=$((checks + 1))
if "$MODULES" "$RUNTIME" "$CORE" "$WORK/scanner.mdk" "$WORK" "$ROOT/compiler" "$ROOT/stdlib" >"$WORK/scanner.wat" 2>"$WORK/scanner.err"; then
  grep -qF ';; tmc: m66726f6e74656e642e6c65785f7363616e__scan trmc' "$WORK/scanner.wat" || bad "scanner lost Stage-1 TMC marker"
  awk 'index($0, "  (func $f.user.6d363637323666366537343635366536343265366336353738356637333633363136655f5f7363616e ") == 1 { in_scan = 1 }
       in_scan { print }
       in_scan && /^  \)$/ { exit }' "$WORK/scanner.wat" > "$WORK/scanner-function.wat"
  for property in 'loop $l.tmcloop.0' 'br $l.tmcloop.0'; do
    grep -qF "$property" "$WORK/scanner-function.wat" || bad "scanner lost bounded-stack property: $property"
  done
  if grep -Eq '(return_)?call \$f[.]user[.]6d363637323666366537343635366536343265366336353738356637333633363136655f5f7363616e([[:space:]]|$)' "$WORK/scanner-function.wat"; then
    bad "scanner Stage-1 loop calls itself"
  fi
  wasm-tools parse "$WORK/scanner.wat" -o "$WORK/scanner.wasm" >"$WORK/scanner.parse.out" 2>"$WORK/scanner.parse.err" || bad "scanner WAT did not parse"
  wasm-tools validate --features=all "$WORK/scanner.wasm" >"$WORK/scanner.validate.out" 2>"$WORK/scanner.validate.err" || bad "scanner Wasm did not validate"
else
  bad "scanner emission failed"
  cat "$WORK/scanner.err"
fi
check_playground_sibling() {
  suite="$1"
  for arm in vm native; do
    checks=$((checks + 1))
    if [ "$arm" = vm ]; then
      MEDAKA_STRICT=1 "$ROOT/medaka" test --engines vm "$ROOT/playground/$suite.mdk" >"$WORK/$suite.$arm.out" 2>"$WORK/$suite.$arm.err" || bad "$suite $arm tests failed"
    else
      MEDAKA_STRICT=1 "$ROOT/medaka" test --native "$ROOT/playground/$suite.mdk" >"$WORK/$suite.$arm.out" 2>"$WORK/$suite.$arm.err" || bad "$suite $arm tests failed"
    fi
  done
}
check_playground_sibling graphics_test
check_playground_sibling animation_test
if [ -x "$MODULES" ] && "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules.wat" 2>"$WORK/modules.emit.err"; then check_wat modules "$WORK/modules.wat"; else bad "modules emitter failed"; cat "$WORK/modules.emit.err"; fi
if [ -f "$PLAYGROUND" ] && node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground.wat" 2>"$WORK/playground.emit.err"; then check_wat playground "$WORK/playground.wat"; else bad "playground compiler failed"; cat "$WORK/playground.emit.err"; fi
if MEDAKA_STRICT=1 MEDAKA_WASM_EMITTER="$MODULES" "$ROOT/medaka" build --target wasm --keep-ir "$WORK/input.mdk" -o "$WORK/cli.wasm" >"$WORK/cli.build.out" 2>"$WORK/cli.build.err"; then check_wat cli-text "$WORK/cli.wasm.wat"; check_cli cli; else bad "CLI Float compiler failed"; cat "$WORK/cli.build.err"; fi
check_product_imports "$WORK/modules.wasm" "$WORK/playground.wasm" "$WORK/cli.wasm"
# The same compilation arrives whole through a pipe, whose writes are asynchronous:
# a helper that exits before its write ends would cut it off at the pipe's buffer.
# The program prints one 80,000-character literal, so its WAT is larger than that buffer.
checks=$((checks + 1))
python3 -c 'print("main = println \"" + "medaka! " * 10000 + "\"")' > "$WORK/pipe-input.mdk"
python3 - "$ROOT" "$PLAYGROUND" "$WORK/pipe-input.mdk" "$WORK" <<'PY' || bad "playground output through a pipe is not the whole WAT"
import pathlib
import subprocess
import sys

root, wasm, source, work = map(pathlib.Path, sys.argv[1:])
cmd = ["node", str(root / "playground/dev_compile_node.mjs"), str(wasm),
       str(root / "stdlib/runtime.mdk"), str(root / "stdlib/core.mdk"), str(source)]
with (work / "pipe-control.wat").open("wb") as output:
    control = subprocess.run(cmd, stdout=output, stderr=subprocess.PIPE, timeout=120)
full = (work / "pipe-control.wat").read_bytes()
assert control.returncode == 0 and not control.stderr and b"(module" in full
piped = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
assert piped.returncode == 0 and not piped.stderr, (piped.returncode, piped.stderr)
assert len(full) > 65536 and piped.stdout == full, (len(piped.stdout), len(full))
print(f"pipe {len(piped.stdout)} bytes; file {len(full)} bytes")
PY
check_observed float modules playground cli
cat > "$WORK/input.mdk" <<'EOF'
data Box = Box Float

negBox : Box -> Float
negBox b = match b
  Box f => -f

main = println (negBox (Box 2.5) < 0.0)
EOF
if [ -x "$MODULES" ] && "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules-p2.wat" 2>"$WORK/modules-p2.emit.err"; then check_wat modules-p2 "$WORK/modules-p2.wat"; else bad "P2 modules emitter failed"; cat "$WORK/modules-p2.emit.err"; fi
if [ -f "$PLAYGROUND" ] && node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground-p2.wat" 2>"$WORK/playground-p2.emit.err"; then check_wat playground-p2 "$WORK/playground-p2.wat"; else bad "P2 playground compiler failed"; cat "$WORK/playground-p2.emit.err"; fi
cat > "$WORK/input.mdk" <<'EOF'
myId : a -> a
myId x = x

main = myId 6.0
EOF
printf '%s\n' 6.0 > "$WORK/expected"
if [ -x "$MODULES" ] && "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules-main-float.wat" 2>"$WORK/modules-main-float.emit.err"; then check_wat modules-main-float "$WORK/modules-main-float.wat"; else bad "Float-main modules emitter failed"; cat "$WORK/modules-main-float.emit.err"; fi
if [ -f "$PLAYGROUND" ] && node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground-main-float.wat" 2>"$WORK/playground-main-float.emit.err"; then check_wat playground-main-float "$WORK/playground-main-float.wat"; else bad "Float-main playground compiler failed"; cat "$WORK/playground-main-float.emit.err"; fi
cp "$ROOT/test/engine_fixtures/record_field_order_unscanned_ctor.mdk" "$WORK/input.mdk"
cp "$ROOT/test/engine_value_pins/engine/record_field_order_unscanned_ctor.pin" "$WORK/expected"
if [ -x "$MODULES" ] && "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules-record-order.wat" 2>"$WORK/modules-record-order.emit.err"; then check_wat modules-record-order "$WORK/modules-record-order.wat"; else bad "Record-order modules emitter failed"; cat "$WORK/modules-record-order.emit.err"; fi
if [ -f "$PLAYGROUND" ] && node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground-record-order.wat" 2>"$WORK/playground-record-order.emit.err"; then check_wat playground-record-order "$WORK/playground-record-order.wat"; else bad "Record-order playground compiler failed"; cat "$WORK/playground-record-order.emit.err"; fi
# An update nested in another update's field keeps the outer base: both stash their
# base in a scratch local, and the inner one must not overwrite the outer's (the
# compiler's own `noteInterners` has this shape, so the playground compiler trapped).
cat > "$WORK/input.mdk" <<'EOF'
data L = L { a : Int, b : Int }

data I = I { lin : L, cat : Int }

upd : I -> I
upd i = I { i | lin = L { i.lin | b = 7 } }

main =
  let r = upd (I { lin = L { a = 1, b = 2 }, cat = 3 })
  println "\{r.lin.a} \{r.lin.b} \{r.cat}"
EOF
printf '%s\n' '1 7 3' > "$WORK/expected"
if [ -x "$MODULES" ] && "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules-nested-update.wat" 2>"$WORK/modules-nested-update.emit.err"; then check_wat modules-nested-update "$WORK/modules-nested-update.wat"; else bad "Nested-update modules emitter failed"; cat "$WORK/modules-nested-update.emit.err"; fi
if [ -f "$PLAYGROUND" ] && node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground-nested-update.wat" 2>"$WORK/playground-nested-update.emit.err"; then check_wat playground-nested-update "$WORK/playground-nested-update.wat"; else bad "Nested-update playground compiler failed"; cat "$WORK/playground-nested-update.emit.err"; fi
cat > "$WORK/input.mdk" <<'EOF'
main = 42
EOF
printf '%s\n' 42 > "$WORK/expected"
if [ -x "$MODULES" ] && "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules-int-control.wat" 2>"$WORK/modules-int-control.emit.err"; then check_wat modules-int-control "$WORK/modules-int-control.wat"; else bad "Int-control modules emitter failed"; cat "$WORK/modules-int-control.emit.err"; fi
if [ -f "$PLAYGROUND" ] && node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground-int-control.wat" 2>"$WORK/playground-int-control.emit.err"; then check_wat playground-int-control "$WORK/playground-int-control.wat"; else bad "Int-control playground compiler failed"; cat "$WORK/playground-int-control.emit.err"; fi
if MEDAKA_STRICT=1 MEDAKA_WASM_EMITTER="$MODULES" "$ROOT/medaka" build --target wasm --keep-ir "$WORK/input.mdk" -o "$WORK/cli-int-control.wasm" >"$WORK/cli-int-control.build.out" 2>"$WORK/cli-int-control.build.err"; then check_wat cli-int-text "$WORK/cli-int-control.wasm.wat"; check_cli cli-int-control; else bad "CLI Int-control compiler failed"; cat "$WORK/cli-int-control.build.err"; fi
check_product_imports "$WORK/modules-int-control.wasm" "$WORK/playground-int-control.wasm" "$WORK/cli-int-control.wasm"
check_observed int modules-int-control playground-int-control cli-int-control
# Re-enter the actual playground guest between colliding programs. CLI and
# modules are separate public processes; each sees the same source order.
printf '%s\n' 'f x = x' 'main = println ((f intToString) 42)' > "$WORK/p.mdk"
printf '%s\n' 'f x = x + 1' 'main = f 1' > "$WORK/u.mdk"
printf '%s\n' 'f x = x + 1' 'main = f 42' > "$WORK/connected.mdk"
cat > "$WORK/reemit.mjs" <<'JS'
import fs from 'node:fs';
import path from 'node:path';
const [root, work] = process.argv.slice(2);
const {loadCompiler, compile} = await import(path.join(root, 'playground/compile.mjs'));
const wasm = await loadCompiler(path.join(root, 'playground/dist/playground.wasm'));
const stdlib = {runtime: fs.readFileSync(path.join(root, 'stdlib/runtime.mdk'), 'utf8'), core: fs.readFileSync(path.join(root, 'stdlib/core.mdk'), 'utf8')};
for (const [name, file] of [['p1', 'p'], ['u', 'u'], ['p2', 'p'], ['connected', 'connected']]) {
  const result = await compile(fs.readFileSync(path.join(work, file + '.mdk'), 'utf8'), {wasm, stdlib});
  if (!result.ok) throw Error(`${name}: ${JSON.stringify(result.diagnostics)}`);
  fs.writeFileSync(path.join(work, `reemit-playground-${name}.wat`), result.wat);
}
JS
node "$WORK/reemit.mjs" "$ROOT" "$WORK" >"$WORK/reemit.out" 2>"$WORK/reemit.err" || { bad "persistent playground re-emission failed"; cat "$WORK/reemit.err"; }
for name in p1 u p2 connected; do
  case "$name" in p1|p2) input=p; value=42 ;; u) input=u; value=2 ;; connected) input=connected; value=43 ;; esac
  cp "$WORK/$input.mdk" "$WORK/input.mdk"
  printf '%s\n' "$value" > "$WORK/expected"
  if "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/reemit-modules-$name.wat" 2>"$WORK/reemit-modules-$name.err"; then check_wat "reemit-modules-$name" "$WORK/reemit-modules-$name.wat"; else bad "modules re-emission $name failed"; fi
  if MEDAKA_STRICT=1 MEDAKA_WASM_EMITTER="$MODULES" "$ROOT/medaka" build --target wasm --keep-ir "$WORK/input.mdk" -o "$WORK/reemit-cli-$name.wasm" >"$WORK/reemit-cli-$name.out" 2>"$WORK/reemit-cli-$name.err"; then check_cli "reemit-cli-$name"; else bad "CLI re-emission $name failed"; fi
  check_wat "reemit-playground-$name" "$WORK/reemit-playground-$name.wat"
done
for mode in modules cli playground; do
  checks=$((checks + 1))
  cmp -s "$WORK/reemit-$mode-p1.wasm" "$WORK/reemit-$mode-p2.wasm" || bad "$mode P artifacts changed after unrelated U"
done
for mode in modules playground cli; do
  wat="$WORK/reemit-$mode-p1.wat"
  [ "$mode" != cli ] || wat="$WORK/reemit-cli-p1.wasm.wat"
  grep -qF '(import ' "$wat" || bad "$mode P missing import"
  grep -qF 'gen.wrapper' "$wat" || bad "$mode P missing wrapper"
done
cp "$RUNTIME" "$WORK/runtime-missing-row.mdk"
printf '\nextern zzPlaygroundMissingRow : Int\n' >> "$WORK/runtime-missing-row.mdk"
checks=$((checks + 1))
# The native playground entry is an oracle (test/bin/playground_main, the same
# source this tree builds); a tree without it builds one, unoptimised.
PLAYGROUND_MAIN="$ROOT/test/bin/playground_main"
if [ -x "$PLAYGROUND_MAIN" ] || { PLAYGROUND_MAIN="$WORK/playground-main"; MEDAKA_CLANG_OPT=-O0 MEDAKA_NO_LTO=1 "$ROOT/medaka" build --allow-internal "$ROOT/compiler/entries/playground_main.mdk" -o "$PLAYGROUND_MAIN" >"$WORK/playground-main.build.out" 2>"$WORK/playground-main.build.err"; }; then
  "$PLAYGROUND_MAIN" compile "$WORK/runtime-missing-row.mdk" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/playground-missing-row.out" 2>"$WORK/playground-missing-row.err" && bad "playground accepted a runtime extern missing from the catalog"
  grep -qF "runtime extern 'zzPlaygroundMissingRow' has no row" "$WORK/playground-missing-row.err" || bad "playground missing-row refusal was not named"
  [ ! -s "$WORK/playground-missing-row.out" ] || bad "playground missing-row refusal wrote a WAT marker"
else
  bad "playground compiler entry failed to build"
fi
# A Unit main is the one program shape with NO output: nothing in the user's code
# forces the $str rep, so the string types are gated off while the prelude's
# `impl Monoid String where empty = ""` is still emitted naming $u8arr.  The
# module then fails to ASSEMBLE, which the playground reports as a compiler
# failure.  Expected stdout is empty and the wasm must parse + validate.
cat > "$WORK/input.mdk" <<'EOF'
main : <IO> Unit
main = ()
EOF
: > "$WORK/expected"
if [ -x "$MODULES" ] && "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules-unit-main.wat" 2>"$WORK/modules-unit-main.emit.err"; then check_wat modules-unit-main "$WORK/modules-unit-main.wat"; else bad "Unit-main modules emitter failed"; cat "$WORK/modules-unit-main.emit.err"; fi
if [ -f "$PLAYGROUND" ] && node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground-unit-main.wat" 2>"$WORK/playground-unit-main.emit.err"; then check_wat playground-unit-main "$WORK/playground-unit-main.wat"; else bad "Unit-main playground compiler failed"; cat "$WORK/playground-unit-main.emit.err"; fi
# #2424: a Unit-returning call BELOW main's top-level head (here under an else-less
# `if`) was routed to the Int printer, so `b` was followed by a spurious `0`.
cat > "$WORK/input.mdk" <<'EOF'
main = if True then println "b"
EOF
printf '%s\n' b > "$WORK/expected"
if [ -x "$MODULES" ] && "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules-elseless-if.wat" 2>"$WORK/modules-elseless-if.emit.err"; then check_wat modules-elseless-if "$WORK/modules-elseless-if.wat"; else bad "Else-less-if modules emitter failed"; cat "$WORK/modules-elseless-if.emit.err"; fi
if [ -f "$PLAYGROUND" ] && node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground-elseless-if.wat" 2>"$WORK/playground-elseless-if.emit.err"; then check_wat playground-elseless-if "$WORK/playground-elseless-if.wat"; else bad "Else-less-if playground compiler failed"; cat "$WORK/playground-elseless-if.emit.err"; fi
# #2424's second face: a main DECLARED Unit whose first match arm is `panic`.
# The structural kind walk reads a match's first arm, so this printed a trailing
# `0` even after the else-less-if fix; the declared type must win.
cat > "$WORK/input.mdk" <<'EOF'
main : <IO> Unit
main = match [1]
  [] => panic "empty"
  x :: _ => println (debug x)
EOF
printf '%s\n' 1 > "$WORK/expected"
if [ -x "$MODULES" ] && "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules-declared-unit-panic.wat" 2>"$WORK/modules-declared-unit-panic.emit.err"; then check_wat modules-declared-unit-panic "$WORK/modules-declared-unit-panic.wat"; else bad "Declared-Unit-panic modules emitter failed"; cat "$WORK/modules-declared-unit-panic.emit.err"; fi
if [ -f "$PLAYGROUND" ] && node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground-declared-unit-panic.wat" 2>"$WORK/playground-declared-unit-panic.emit.err"; then check_wat playground-declared-unit-panic "$WORK/playground-declared-unit-panic.wat"; else bad "Declared-Unit-panic playground compiler failed"; cat "$WORK/playground-declared-unit-panic.emit.err"; fi
# Product-input parity, FFI extern table: the modules entry passes the validated
# FFI extern table into WasmEmitInput; the playground entry passed `[]` until
# 2026-09-03, so the emitter fell through to its generic unbound-variable gap
# instead of the named native-only refusal (#2129's message, which the
# modules emitter gives when it is started without a profile) — and compile.mjs
# dropped the guest's stderr on the trap path, so the browser showed a bare
# "compiler trap: unreachable" either way.  Both products must refuse, and refuse
# by name; the second grep is the fall-through control.  The playground compiles
# for wasmgc/browser-worker, so its refusal is the target check's, which names
# the extern, the `js` binding it lacks and how `main` reaches it, before the emitter runs.
cat > "$WORK/input.mdk" <<'EOF2'
extern cNegate : Int -> <FFI "c/x"> Int

main : <FFI "c*"> Int
main = cNegate 5
EOF2
check_ffi_wall() {
  label="$1"; outf="$2"; errf="$3"; want="$4"; checks=$((checks + 1))
  if grep -qF "$want" "$outf" "$errf"; then :; else bad "$label did not refuse the FFI extern by name"; cat "$outf" "$errf"; fi
  if grep -qi "unbound variable" "$outf" "$errf"; then bad "$label fell through to the generic unbound-variable panic"; fi
}
if [ -x "$MODULES" ]; then
  "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules-ffi.out" 2>"$WORK/modules-ffi.err" && bad "modules emitter accepted an FFI extern"
  check_ffi_wall modules-ffi "$WORK/modules-ffi.out" "$WORK/modules-ffi.err" "the extern 'cNegate' has no \`js\` binding"
else bad "modules emitter missing for the FFI-wall case"; fi
if [ -f "$PLAYGROUND" ]; then
  node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground-ffi.out" 2>"$WORK/playground-ffi.err" && bad "playground compiler accepted an FFI extern"
  check_ffi_wall playground-ffi "$WORK/playground-ffi.out" "$WORK/playground-ffi.err" 'via `main → cNegate`, and has no binding for the host `js`, which the target `wasmgc/browser-worker`'
else bad "playground compiler missing for the FFI-wall case"; fi
# A declared bound builds in both products and is enforced when the program
# runs: the host refuses the callback's read of a path that leaves `cfg/*`,
# with the native runtime's text for a path that climbs out of its bound.
# The formal callback shadows a live pure global.
cat > "$WORK/input.mdk" <<'EOF2'
cb _ = "pure"
readCfg : (String -> <FileRead "cfg/*"> Result String String) -> <FileRead "cfg/*"> Result String String
readCfg cb = cb "../data.txt"
main =
  println (cb ())
  println (readCfg (name => readFile ("cfg/" ++ name)))
EOF2
printf '%s\n' pure 'Err (ENOTCAPABLE: cfg/../data.txt is outside the granted authority ["cfg/*"])' > "$WORK/expected"
if "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules-file.wat" 2>"$WORK/modules-file.err"; then check_wat modules-file "$WORK/modules-file.wat"; else bad "modules refused a declared bound"; cat "$WORK/modules-file.err"; fi
if node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground-file.wat" 2>"$WORK/playground-file.err"; then check_wat playground-file "$WORK/playground-file.wat"; else bad "playground refused a declared bound"; cat "$WORK/playground-file.err"; fi
# A pure function using a point-free prelude helper needs no host confinement.
cat > "$WORK/input.mdk" <<'EOF2'
readCfg : Unit -> <FileRead "cfg/*"> Int
readCfg _ = length [1, 2]
main = println (readCfg ())
EOF2
printf '%s\n' 2 > "$WORK/expected"
if "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" >"$WORK/modules-pure-bound.wat" 2>"$WORK/modules-pure-bound.err"; then check_wat modules-pure-bound "$WORK/modules-pure-bound.wat"; else bad "modules refused a pure bound"; fi
if node "$ROOT/playground/dev_compile_node.mjs" "$PLAYGROUND" "$RUNTIME" "$CORE" "$WORK/input.mdk" >"$WORK/playground-pure-bound.wat" 2>"$WORK/playground-pure-bound.err"; then check_wat playground-pure-bound "$WORK/playground-pure-bound.wat"; else bad "playground refused a pure bound"; fi
# Ordinary programs importing browser-vfs modules (#3688). The wasm-compiled
# compiler must compile them the way the native one does: the same source
# compiled natively is the oracle for every expected file below. The playground
# arm registers the same stdlib and playground-local modules the live page ships.
cat > "$WORK/pg_compile_extra.mjs" <<'EOF2'
import fs from 'node:fs';
import path from 'node:path';
const [root, userPath] = process.argv.slice(2);
const manifest = (name) => JSON.parse(fs.readFileSync(path.join(root, 'playground/dist', name), 'utf8'));
const stdlibIds = manifest('stdlib_modules.json');
const playgroundIds = manifest('playground_modules.json');
if (!stdlibIds.length || !playgroundIds.length) { console.error('playground module manifests list no module'); process.exit(2); }
const extra = {};
for (const id of stdlibIds) extra[id] = fs.readFileSync(path.join(root, 'stdlib', id.replace(/\./g, '/') + '.mdk'), 'utf8');
for (const id of playgroundIds) extra[id] = fs.readFileSync(path.join(root, 'playground', id + '.mdk'), 'utf8');
const { loadCompiler, compile } = await import(path.join(root, 'playground/compile.mjs'));
const wasm = await loadCompiler(path.join(root, 'playground/dist/playground.wasm'));
const stdlib = {
  runtime: fs.readFileSync(path.join(root, 'stdlib/runtime.mdk'), 'utf8'),
  core: fs.readFileSync(path.join(root, 'stdlib/core.mdk'), 'utf8'),
  extra,
};
const r = await compile(fs.readFileSync(userPath, 'utf8'), { wasm, stdlib });
if (r.ok) { process.stdout.write(r.wat); process.exit(0); }
process.stdout.write(JSON.stringify(r.diagnostics, null, 2) + '\n');
process.exit(1);
EOF2
check_imports_program() {
  prog="$1"
  if "$MODULES" "$RUNTIME" "$CORE" "$WORK/input.mdk" "$WORK" "$ROOT/playground" "$ROOT/stdlib" >"$WORK/modules-$prog.wat" 2>"$WORK/modules-$prog.emit.err"; then check_wat "modules-$prog" "$WORK/modules-$prog.wat"; else bad "$prog modules emitter failed"; cat "$WORK/modules-$prog.emit.err"; fi
  if node "$WORK/pg_compile_extra.mjs" "$ROOT" "$WORK/input.mdk" >"$WORK/playground-$prog.wat" 2>"$WORK/playground-$prog.emit.err"; then check_wat "playground-$prog" "$WORK/playground-$prog.wat"; else bad "$prog playground compiler failed"; head -c 600 "$WORK/playground-$prog.wat" "$WORK/playground-$prog.emit.err"; fi
}
cat > "$WORK/input.mdk" <<'EOF2'
import int

safeDiv : Int -> Int -> Option Int
safeDiv _ 0 = None
safeDiv a b = Some (a / b)

parseAndHalve : String -> Result String Int
parseAndHalve s = match Int.parse s
  Some n => Ok (n / 2)
  None => Err "not a number: \{s}"

main =
  println (safeDiv 10 2)
  println (safeDiv 10 0)
  println (parseAndHalve "42")
  println (parseAndHalve "forty")
  println (optionOr 0 (safeDiv 1 0))
EOF2
printf '%s\n' 'Some 5' 'None' 'Ok 21' 'Err (not a number: forty)' '0' > "$WORK/expected"
check_imports_program option-result
cat > "$WORK/input.mdk" <<'EOF2'
import json.{parse, render, get, asInt, asString}

main =
  match parse "{\"name\": \"medaka\", \"stars\": 3, \"tags\": [\"fp\", \"effects\"]}"
    Err e => println "parse error: \{e}"
    Ok j =>
      println (render j)
      println (get "name" j |> flatMap asString)
      println (get "stars" j |> flatMap asInt)
EOF2
printf '%s\n' '{"name":"medaka","stars":3,"tags":["fp","effects"]}' 'Some medaka' 'Some 3' > "$WORK/expected"
check_imports_program json
cat > "$WORK/input.mdk" <<'EOF2'
import array as A
import vector as V

main =
  let arr = A.fromList [3, 1, 2]
  arr[0] := 99
  println arr
  println arr[1]
  A.sortInPlace arr
  println arr
  let v = V.new ()
  V.pushInPlace "a" v
  V.pushInPlace "b" v
  println (length v)
  println (V.popInPlace v)
EOF2
printf '%s\n' '[|99, 1, 2|]' '1' '[|1, 2, 99|]' '2' 'Some b' > "$WORK/expected"
check_imports_program arrays-vectors
cat > "$WORK/input.mdk" <<'EOF2'
import float
import int

main =
  println (Int.parse "42")
  println (Int.parse "-17")
  println (Int.parse "abc")
  println (Int.parse " 42 ")
  println (Float.parse "3.5")
EOF2
printf '%s\n' 'Some 42' 'Some (-17)' 'None' 'None' 'Some 3.5' > "$WORK/expected"
check_imports_program string-to-int
cat > "$WORK/input.mdk" <<'EOF2'
import animation.{Frame}
import graphics.{Point(..)}

main = println (debug (Point { x = 1.0, y = 2.0 }))
EOF2
printf '%s\n' 'Point { x = 1.0, y = 2.0 }' > "$WORK/expected"
check_imports_program playground-animation-modules
# The playground compiles for wasmgc/browser-worker: a program performing a label
# that profile withholds gets, in compile AND analyze mode, the diagnostics native
# `medaka check --json --target wasmgc/browser-worker` gives (#3669). Each side is
# reduced to `code file line:col message` lines; the file is the basename (the
# playground's entry is ./main.mdk, so each probe is a main.mdk of its own).
cat > "$WORK/diag_lines.mjs" <<'EOF2'
import fs from 'node:fs';
import path from 'node:path';
const [root, mode, userPath, ...siblings] = process.argv.slice(2);
const lines = (diag) => diag.files.flatMap((f) => f.diagnostics.map((d) =>
  [d.code, path.basename(f.file), d.range.start.line + ':' + d.range.start.character, d.message].join(' ')));
if (mode === 'native') {
  process.stdout.write(lines(JSON.parse(fs.readFileSync(userPath, 'utf8'))).join('\n') + '\n');
  process.exit(0);
}
const dist = path.join(root, 'playground/dist');
const lists = ['stdlib_modules.json', 'playground_modules.json']
  .map((name) => JSON.parse(fs.readFileSync(path.join(dist, name), 'utf8')));
const ids = lists.flat();
const extra = {};
for (const id of ids) extra[id] = fs.readFileSync(path.join(dist, id + '.mdk'), 'utf8');
for (const s of siblings) extra[path.basename(s, '.mdk')] = fs.readFileSync(s, 'utf8');
const pg = await import(path.join(root, 'playground/compile.mjs'));
const wasm = await pg.loadCompiler(path.join(dist, 'playground.wasm'));
const stdlib = {
  runtime: fs.readFileSync(path.join(dist, 'runtime.mdk'), 'utf8'),
  core: fs.readFileSync(path.join(dist, 'core.mdk'), 'utf8'),
  extra,
};
const r = await pg[mode](fs.readFileSync(userPath, 'utf8'), { wasm, stdlib });
process.stdout.write(lines(r.diagnostics || { files: [] }).join('\n') + '\n');
EOF2
check_target_refusal() {
  name="$1"; want="$2"; dir="$WORK/target-$name"; shift 2
  checks=$((checks + 1))
  "$ROOT/medaka" check --json --target wasmgc/browser-worker "$dir/main.mdk" >"$dir/native.json" 2>"$dir/native.err"
  node "$WORK/diag_lines.mjs" "$ROOT" native "$dir/native.json" >"$dir/native.lines" 2>>"$dir/native.err" || { bad "$name native check output did not parse"; return; }
  grep -qF "$want" "$dir/native.lines" || { bad "$name native check did not report: $want"; cat "$dir/native.lines"; return; }
  for mode in compile analyze; do
    node "$WORK/diag_lines.mjs" "$ROOT" "$mode" "$dir/main.mdk" "$@" >"$dir/$mode.lines" 2>"$dir/$mode.err" || { bad "$name playground $mode failed"; cat "$dir/$mode.err"; continue; }
    cmp -s "$dir/native.lines" "$dir/$mode.lines" || { bad "$name playground $mode differs from native check --target"; diff "$dir/native.lines" "$dir/$mode.lines"; }
  done
}
mkdir -p "$WORK/target-io-exec" "$WORK/target-exec" "$WORK/target-net-via"
cat > "$WORK/target-io-exec/main.mdk" <<'EOF2'
main : <IO> Unit
main = match runCommand "ls" []
  Ok _ => println "ran"
  Err e => println e
EOF2
check_target_refusal io-exec 'T-EFFECT-LEAK main.mdk 1:29 performs <Exec "ls"> where only <Clock, FileLink, FileRead, FileWrite, Rand, Stderr, Stdout> is allowed; `IO` on `wasmgc/browser-worker` is <Clock, FileLink, FileRead, FileWrite, Rand, Stderr, Stdout>'
cat > "$WORK/target-exec/main.mdk" <<'EOF2'
main : <Exec, Stdout> Unit
main = match runCommand "ls" []
  Ok _ => println "ran"
  Err e => println e
EOF2
check_target_refusal exec 'T-TARGET-CAPABILITY main.mdk 0:0 `main` performs <Exec>, and the target `wasmgc/browser-worker` does not grant Exec'
cat > "$WORK/target-net-via/netmod.mdk" <<'EOF2'
export
lookup : String -> <Net> Unit
lookup h = match netResolve h
  Ok _ => ()
  Err _ => ()
EOF2
cat > "$WORK/target-net-via/main.mdk" <<'EOF2'
import netmod.{lookup}

fetchIt : String -> <Net> Unit
fetchIt h = lookup h

main =
  let _ = fetchIt "example.com"
  println "done"
EOF2
check_target_refusal net-via 'T-TARGET-CAPABILITY main.mdk 5:0 `main` performs <Net> via `main → fetchIt → lookup`, and the target `wasmgc/browser-worker` does not grant Net' "$WORK/target-net-via/netmod.mdk"
# The same for diagnostics of every other kind (#2470): the editor's squiggles
# (`analyze`) and the Run button (`compile`) show one report, and it is the one native
# `check --json` gives. One process compiles every program, so a report one program
# leaves behind shows in the next. A `main` that is a function is not here: the
# playground marks its head, and `medaka` its body.
PARITY="$WORK/parity"
parity_case() { mkdir -p "$PARITY/$1"; printf '%s\n' "$2" > "$PARITY/$1/codes"; cat > "$PARITY/$1/main.mdk"; }
parity_case parse 'P-PARSE' <<'EOF2'
main = println (1 +
EOF2
parity_case type 'T-TYPE-MISMATCH' <<'EOF2'
main = println ("a" ++ 1)
EOF2
parity_case unbound 'R-UNBOUND' <<'EOF2'
main = println (lenght [1, 2])
EOF2
parity_case derive 'R-CANNOT-DERIVE' <<'EOF2'
newtype Metres = Metres Int deriving (Num)

main = println 1
EOF2
parity_case warning 'W-NONEXHAUSTIVE' <<'EOF2'
f : Option Int -> Int
f o = match o
  Some n => n

main = println (f (Some 1))
EOF2
parity_case error-then-warning 'T-NO-IMPL W-NONEXHAUSTIVE' <<'EOF2'
data H = H

f : Option Int -> Int
f o = match o
  Some n => n

main = H
EOF2
parity_case clean '' <<'EOF2'
main = println 1
EOF2
for dir in "$PARITY"/*/; do
  "$ROOT/medaka" check --json --target wasmgc/browser-worker "${dir}main.mdk" >"${dir}native.json" 2>"${dir}native.err"
done
cat > "$WORK/parity.mjs" <<'EOF2'
import fs from 'node:fs';
import path from 'node:path';
const [root, cases] = process.argv.slice(2);
const pg = await import(path.join(root, 'playground/compile.mjs'));
const dist = path.join(root, 'playground/dist');
const read = (name) => fs.readFileSync(path.join(dist, name), 'utf8');
const wasm = await pg.loadCompiler(path.join(dist, 'playground.wasm'));
const stdlib = { runtime: read('runtime.mdk'), core: read('core.mdk') };
// Every field of every diagnostic, apart from the directory of its file.
const report = (d) => JSON.stringify((d ? d.files : []).filter((f) => f.diagnostics.length)
  .map((f) => [path.basename(f.file), f.diagnostics.map((x) => Object.entries(x).sort())]));
let bad = 0;
const names = fs.readdirSync(cases).sort();
for (const name of names) {
  const dir = path.join(cases, name);
  const source = fs.readFileSync(path.join(dir, 'main.mdk'), 'utf8');
  const native = JSON.parse(fs.readFileSync(path.join(dir, 'native.json'), 'utf8'));
  const codes = native.files.flatMap((f) => f.diagnostics.map((d) => d.code)).join(' ');
  const want = fs.readFileSync(path.join(dir, 'codes'), 'utf8').trim();
  const got = { compile: await pg.compile(source, { wasm, stdlib }), analyze: await pg.analyze(source, { wasm, stdlib }) };
  const wrong = [];
  if (codes !== want) wrong.push(`native reports [${codes}], not [${want}]`);
  for (const [mode, r] of Object.entries(got))
    if (report(r.diagnostics) !== report(native)) wrong.push(`${mode}: ${report(r.diagnostics)}\n    native: ${report(native)}`);
  if (got.compile.ok !== got.analyze.ok) wrong.push(`compile ok=${got.compile.ok}, analyze ok=${got.analyze.ok}`);
  if (wrong.length) { bad++; console.log(`${name}: ${wrong.join('\n  ')}`); }
}
console.log(`diagnostic parity: ${names.length} programs, ${bad} differ`);
process.exit(bad || !names.length ? 1 : 0);
EOF2
checks=$((checks + 1))
node "$WORK/parity.mjs" "$ROOT" "$PARITY" || bad "playground diagnostics differ from native check"
# The editor maps those ranges onto its own offsets.
checks=$((checks + 1))
node "$ROOT/playground/squiggle_test.mjs" >"$WORK/squiggle.out" 2>&1 || { bad "squiggle_test.mjs failed"; cat "$WORK/squiggle.out"; }
# The compiler wasm's first run in a browser is baseline-tier (Liftoff), whose frames are
# several times larger than optimized ones, and a browser worker gives ~1 MB of stack. A
# program that imports `async` once overflowed it (`sealMethodReturnGoals` in
# compiler/types/tc_solve_test.mdk recursed once per goal). --liftoff-only pins that tier so the retry in
# compile.mjs cannot tier up and hide a regression; 400 KB is 4x what the compiler needs today and half what
# it needed before the fix.
check_liftoff_stack() {
  label="$1"; prog="$2"; want="$3"; need="$4"; checks=$((checks + 1))
  node --liftoff-only --stack-size=400 "$WORK/pg_compile_extra.mjs" "$ROOT" "$prog" >"$WORK/stack-$label.out" 2>"$WORK/stack-$label.err"
  rc=$?
  if grep -qi -e 'call stack' -e 'ran out of stack' "$WORK/stack-$label.out" "$WORK/stack-$label.err"; then bad "$label overflowed the 400 KB baseline-tier stack"; return; fi
  [ "$rc" -eq "$want" ] || { bad "$label exited $rc, expected $want"; head -c 400 "$WORK/stack-$label.out"; return; }
  [ -z "$need" ] || grep -q "$need" "$WORK/stack-$label.out" || bad "$label lost its diagnostic $need"
}
check_liftoff_stack async-overlap "$ROOT/test/async_fixtures/overlap_sleeps.mdk" 0 ""
check_liftoff_stack async-defer "$ROOT/test/visitor_battery/64_async_defer.mdk" 0 ""
check_liftoff_stack async-do "$ROOT/test/visitor_battery/49_async.mdk" 1 T-DO-NOT-MONAD
check_liftoff_stack async-do-panic "$ROOT/test/visitor_battery/65_async_do_panic.mdk" 1 T-NO-IMPL
check_liftoff_stack int-control "$ROOT/test/wasm/fixtures/lit_int.mdk" 0 ""
printf '%d checks, %d failing\n' "$checks" "$fail"
[ "$checks" -gt 0 ] && [ "$fail" -eq 0 ]
