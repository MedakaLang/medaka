---
name: add-primitive
description: Add or modify a native stdlib extern — signature in stdlib/runtime.mdk, implementation in compiler/eval/. Use when a built-in can't be written in Medaka.
---

# Add a stdlib primitive (extern)

**This file is the canonical procedure** — `stdlib/README.md` points here
rather than duplicating it.

Primitives are the native operations exposed to Medaka programs. Their
signatures live in `stdlib/runtime.mdk` (read from disk by the compiler at
startup — no generation/embed step) and their implementations are native,
one per execution engine:

- the bytecode VM (`runtime/vm/`), which `medaka run` and `medaka repl` use. It
  calls the C runtime, through `runtime/vm/externs_table.h`;
- the tree evaluator (`compiler/eval/`), which `--engine eval` selects;
- the LLVM backend (`compiler/backend/llvm_emit.mdk`), used by `medaka build`
  and `medaka test --native`;
- the WasmGC backend (`compiler/backend/wasm_emit.mdk`), used by the browser
  playground.

**A new primitive needs the tree evaluator and, for `medaka run`, the C function
and its call plan row**; whether it needs the WasmGC backend depends on where it
must run — see step 2 and step 4.

When you write **Medaka** code (e.g. wrappers in `core.mdk`/`list.mdk`), use
`x y => body`, never curried `x => y => body`.

## Steps

1. **Declare the signature** — add an `extern` line to `stdlib/runtime.mdk`:
   ```
   extern foo : a -> b
   ```
   Put an effect annotation on the **return type** if the operation is
   effectful — the effect checker reads these automatically:
   - pure → no annotation
   - IO → `<IO>`, or a finer-grained tag if one fits: `<Stdout>`, `<Stdin>`,
     `<FileRead "_">`, `<Net "_">` (see existing entries in `runtime.mdk` for
     examples of each)
   - every effect label is a host capability — there is no internal/purity
     label class. Mutation via refs and `panic`/unrecoverable exit carry no
     effect row at all (untracked); don't reach for `<Mut>`/`<Panic>` — those
     labels were removed from the language 2026-07-14.
   Type variables are implicitly universally quantified.

2. **Implement it in the interpreter** — write its `p<Name>` function in the
   `compiler/eval/*_externs.mdk` module of its area, and add a matching
   `("name", primN ...)` entry to the `externBindings` list in
   `compiler/eval/externs.mdk`, or to `ioHostExterns` a bit further down if
   it's real host I/O (file/env/stdin/clock — `ioExternBindings` overrides
   `externBindings` only under `medaka run --engine eval`'s driver; other consumers, like
   the differential oracle, need an effect-free-observable stand-in in
   `externBindings`). The name must match the extern exactly — a startup
   completeness check fails at runtime if `runtime.mdk` and the interpreter's
   bindings disagree.

3. **Rebuild** — `make medaka`. This recompiles the native compiler from
   `compiler/` source; the new extern becomes visible to the type checker and
   evaluator immediately.

4. **Wire up the compiled backends, or record the gap.**
   `compiler/backend/extern_catalog_gate_test.mdk` checks that every extern in
   `runtime.mdk` has a row in `compiler/backend/extern_catalog.mdk`, which
   names how each of the three engines (interpreter/LLVM/wasm) handles it; an
   engine that does not lower it gets a `NotProvided` disposition with a kind
   and a reason (read `test/CAPABILITY-MATRIX.md` for the kind vocabulary —
   `BUG`/`TODO`/`PERMANENT`/`WASM-GAP`/etc). If the
   primitive has no meaning in the browser, file `NotProvided` for `wasm` with an
   honest reason instead of implementing it there, and add its name to
   `NATIVE_ONLY_EXTERNS` in `playground/compile.mjs`, so that a program reaching
   it is told so by name.

   For llvm and the VM, give the row an `LlvmFamily` in its llvm column. An extern
   that is one C call then needs a row in `compiler/backend/native_call_plan.mdk`
   and no emitter code: `nativeCallSpecs` when the VM binds it too,
   `emitterCallSpecs` when it does not. Only an inline lowering adds a clause to
   its family's emitter (`externEmitter` in `compiler/backend/llvm_emit_expr.mdk`
   maps families to emitters). After a change to the call plan, regenerate the
   VM's table, with a binary built from the new plan:
   ```sh
   ./medaka run compiler/entries/bc_extern_gen_main.mdk > runtime/vm/externs_table.h
   ./medaka test compiler/backend/bc_extern_table_test.mdk
   ```

   For wasm, give the row a `WasmFamily` in its wasm column and add the clause to
   that family's emitter, a `compiler/backend/wasm_emit_extern_*.mdk` module
   (`emitAppRef` in `compiler/backend/wasm_emit_expr.mdk` selects it by
   `wasmFamily`), and list every runtime group the lowering needs in `wasmUseRows`
   (a `WasmUse` per group, implied ones written out). A new runtime group is a new
   `WasmUse` constructor, and each of these names it or its helper block:
   - `noteWasmUse` in `compiler/backend/wasm_emit_state.mdk`;
   - `useBlocks` in `compiler/backend/wasm_helper_demand.mdk`, which
     `sourceRoots` reads;
   - `helperOrder`, `functionsIn`, `namedUsesIn` (with its counts) and
     `helperTypes` in `compiler/backend/wasm_helper_manifest.mdk`, which
     `compiler/backend/wasm_preamble_test.mdk` holds to the block's text;
   - `plannedHelperBlock` in `compiler/backend/wasm_preamble.mdk`.

   Run the gate and the catalog's sibling test, which checks those demands and the
   WAT they produce:
   ```sh
   MEDAKA_STRICT=1 ./medaka test compiler/backend/extern_catalog_gate_test.mdk
   MEDAKA_STRICT=1 ./medaka test compiler/backend/extern_catalog_test.mdk
   ```

## New extern checklist

Each item is a condition and the command that proves it. Run the command against
the tree before you act on the item.

1. **LLVM preamble goldens.** An extern whose LLVM lowering calls a C runtime
   function adds an `fn` row to `runtimeDecls` in `compiler/backend/llvm_preamble.mdk`,
   so every typed golden gains that `declare` line. Proof:
   `ls test/llvm_fixtures_typed/*.ll.golden | wc -l`.
2. **Two seed re-mints, catalog row first.** The cold seed emitter panics on a
   `runtime.mdk` extern with no catalog row: `internal error: runtime extern '<name>'
   has no row in the extern catalog`. Add the `compiler/backend/extern_catalog.mdk` row
   and the emitter rows first. A `compiler/backend/native_call_plan.mdk` row is refused
   (`missing source callable shape`) until the extern has its ABI row, so the grants row
   (item 6) and the ABI row (item 5, generated from a scratch copy of `runtime.mdk` that
   declares the extern) come with them. Then `make medaka`, then `test/refresh_seed.sh`. Then add
   the `runtime.mdk` extern and the rest, `make medaka`, and `test/refresh_seed.sh` again.
   Finally `test/bootstrap_from_seed.sh` must print `C3a PASS`. Proof:
   `grep -n "has no row in the extern catalog" compiler/backend/core_validate.mdk`,
   `grep -n "missing source callable shape" compiler/backend/native_call_plan.mdk` and
   `grep -n "C3a PASS" test/bootstrap_from_seed.sh`.
3. **The domain ledger.** A pure extern needs a row in `test/EXTERN-DOMAIN-LEDGER.txt`,
   or `compiler/backend/extern_catalog_gate_test.mdk` fails with `pure extern ... has no
   row`. An effectful extern (a return type carrying an effect row, such as `hashFile`)
   gets no row. Proof: `grep -n "hashStringHex\|floatToFixed\|hashFile"
   test/EXTERN-DOMAIN-LEDGER.txt` and `grep -n "extern hashFile" stdlib/runtime.mdk`.
4. **The row ledger.** Every extern needs a verdict in `test/EXTERN-ROW-LEDGER.txt`
   on whether its implementations perform only what its effect row says, and a
   changed row needs its verdict given again, or
   `compiler/backend/extern_catalog_gate_test.mdk` fails with `has no verdict` or
   `was ruled on at`. Read the C, the VM binding and the evaluator binding before
   ruling. Proof: `grep -n "VERDICTS" -A22 test/EXTERN-ROW-LEDGER.txt`.
   An extern with an effect row also needs one `mdk_performed_extern("<name>",
   <k>, <cells>)` call as the first statement of its C function, with one cell
   for each `String` parameter its row names, in order, or
   `compiler/tools/containment_gate_test.mdk` fails with `has a row and no
   mdk_performed_extern call`. Proof:
   `grep -n "mdk_performed_extern(\"readFile\"" runtime/medaka_rt.c`.
5. **The ABI row.** An extern has a `CallableShape` row in
   `compiler/types/runtime_abi_data.mdk`, a generated file. After item 6:
   ```sh
   ./medaka run compiler/entries/runtime_abi_gen_main.mdk <abs path of runtime.mdk> > <scratch>/rows.mdk
   ./medaka fmt --write <scratch>/rows.mdk
   cp <scratch>/rows.mdk compiler/types/runtime_abi_data.mdk
   ./medaka test compiler/types/runtime_abi_test.mdk
   ```
   The test holds the file to `stdlib/runtime.mdk`, so it fails between the two re-mints
   of item 2.
6. **The grants row.** An extern taking a path gets a `runtimePathCount` row in
   `compiler/types/runtime_grants.mdk`. The default arm is `runtimePathCount _ = 0`.
   Proof: `grep -n "runtimePathCount \"hashFile\"" compiler/types/runtime_grants.mdk`.
7. **The engine fixture.** An extern that runs on all engines gets a fixture in
   `test/engine_fixtures/`. Its engine part is derived from the sorted fixture key, so
   there is no list to enrol it in. Build the `eval_autoprint_main` and
   `vm_autoprint_main` oracles before the engines gates:
   `sh test/build_oracles.sh --for 'diff_compiler_engines*'`. Proof:
   `grep -n "sorted$" -A2 test/lib_engines_differential.sh` and
   `grep -n "vm_autoprint_main" test/gates.toml`.
8. **The rest that moves.** The LEG A golden of each touched `compiler/eval/` module,
   such as `test/selfproc_goldens/legA/eval.externs.golden`, `docs/stdlib/all-names.md`,
   `docs/stdlib/runtime.md`, `docs/stdlib/inventory.json`, `docs/stdlib/ENGINES.md`
   (`make engines-doc`), and the snapshots of every touched compiler file. A new wasm function can trip the function ceiling in
   `test/wasm/diff_wasm_emitted_size.sh`, so check it whenever a wasm lowering is added.
   Proof: `grep -n "ceiling" test/wasm/diff_wasm_emitted_size.sh`.

## Verify

```sh
./medaka test stdlib/core.mdk        # run doctests
./medaka check stdlib/runtime.mdk    # extern signatures parse cleanly
```

Write an end-to-end program that calls the primitive and confirm it runs, on the
VM and on the tree evaluator:

```sh
./medaka run scratch.mdk
./medaka run --engine eval scratch.mdk
```

For a broader gate, run the diff suite that exercises eval, plus the
capability matrix if you touched more than the interpreter:

```sh
./medaka gate run diff_compiler_eval
./medaka test --native test/diff_compiler_check_test.mdk
./medaka test compiler/backend/extern_catalog_gate_test.mdk
```
