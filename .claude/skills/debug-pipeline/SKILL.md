---
name: debug-pipeline
description: Find which stage is at fault when a .mdk program fails or returns a wrong value — probes, Core IR dumps, dispatch/dict routing, engine disagreement (eval/VM/native/Wasm), and two-arm old-vs-new binary differentials.
---

# Debug a pipeline failure

The goal is to find the *first* stage that misbehaves, then read its source.
Errors don't abort on first failure — they accumulate in
`compiler/driver/diagnostics.mdk`, so a later-stage message may be downstream of
an earlier real cause.

**The real execution order** (driven by `compiler/driver/medaka_cli.mdk`):

```
lexer → parser → desugar → resolve → typecheck → Core IR → bytecode → VM
```

Two facts that decide *where a bug can possibly live* — get these wrong and you
will bisect in the wrong half of the compiler:

- **`desugar` runs FIRST**, before resolve/typecheck — not last. So the surface
  sugar nodes (`EGuards`, `ESection`, `EStringInterp`, `EDo`)
  are **already lowered to core** by the time resolve/typecheck/eval see the tree.
  A misbehaviour that needs the *sugar shape* to explain it is a `desugar.mdk` bug,
  and it cannot be downstream of typecheck.
- **`exhaust` is NOT a stage in the chain.** `compiler/frontend/exhaust.mdk` is
  called *from inside* `compiler/types/tc_match_checks.mdk` — once per `EMatch`, with the
  scrutinee type known (`checkMatchExhaustive` / `checkMatchRedundant`). (The one exception is
  `checkGuardExhaustivenessWith` (`exhaust.mdk`), a standalone pass on the RAW
  pre-desugar AST.)
- **Production marking happens inside typechecking, per binding group.**
  `checkBodyImpl` → `processSCC` → `markGroupClauses` mints `EMethodAt`/`EDictAt`
  on the inference schedule. `marker.mdk`'s whole-tree `markWithPrelude` is used
  by snapshot/probe paths, not `check`/`run`/`build` or the LSP. Trace a dispatch
  failure through the production route before drawing conclusions from a probe
  that pre-marks the whole AST; see AGENTS.md's `[P-NO-MARK-PASS]`.

## Isolate the stage

Build first: `make medaka`. The primary loop is a scratch `.mdk` file plus the
CLI, which reads real files and reports full accumulated diagnostics:

```sh
./medaka check scratch.mdk          # front end only (no eval)
./medaka check --json scratch.mdk   # ← REACH FOR THIS. One JSON object per diagnostic,
                                    #   carrying a STABLE `code` (T-* type · R-* resolve ·
                                    #   P-* parse · L-* lex · W-* warning), `kind`, a real
                                    #   `range`, `severity`, `message`, and — where the
                                    #   compiler can offer one — `help` + a machine-applicable
                                    #   `fix { range, replacement }`.
./medaka run   scratch.mdk          # full pipeline incl. eval
```

⚠️ **Make sure you're not debugging a stale binary.** Every `./medaka` invocation
checks a build-time source fingerprint against the live `<root>/compiler/*.mdk`
and WARNS on mismatch by default — `MEDAKA_STRICT=1` promotes that to a hard
`exit 1`. Set it whenever you need certainty that the fix you just made (or the
bug you're chasing) is actually in the binary you're running.

The `code` prefix tells you which stage owns the failure before you read a line of
source. Key off `code`, not the wording — it is the stable handle.

Reason about which stage owns the failure:

- **Parse** (`P-*` / `L-*`) — error with file/line/col (structured `ParseError` from
  `compiler/driver/loader.mdk`) → bug in `compiler/frontend/lexer.mdk` or
  `compiler/frontend/parser.mdk`.
- **Resolve/Typecheck** (`R-*` / `T-*` / `W-*`) — unbound name, type mismatch, or
  non-exhaustive-match warning → `compiler/frontend/resolve.mdk`,
  `compiler/types/tc_match_checks.mdk`, `compiler/frontend/exhaust.mdk`. Errors are
  collected by `compiler/driver/diagnostics.mdk` (no exit-on-error), so a later
  message can be downstream of an earlier real cause — **fix the first one.**
- For a wrong runtime result, compare the engines on the same input.

## Is it a run≠build miscompile?

The CLI runs bytecode by default. The tree evaluator, LLVM native backend and
WasmGC backend give you three other observations. Start with the same source
file and program arguments on each route.

```sh
./medaka run --engine eval program.mdk
MEDAKA_VM_LINK=require ./medaka run --engine vm program.mdk
MEDAKA_VM_LINK=closed ./medaka run --engine vm program.mdk
./medaka build program.mdk -o ./program-native
./program-native
```

Compare stdout, stderr and exit status. If the two VM modes disagree, inspect
package exports, compiled library calls and their callbacks. If both VM modes
disagree with eval and native, inspect bytecode emission and the VM runtime.
For disagreement across several Core consumers, inspect the typed Core IR.
The four-engine differential also exercises Wasm and compares the fixture's
expected value where available. Its VM-specific exceptions are recorded in
`test/engine_vm_divergence.txt`.

- ⚠️ **`medaka build` shells out to `./medaka_emitter`.** A fix you just made to
  the emitter is **not in the binary you just ran** unless you rebuild it:
  `FORCE_EMITTER_REBUILD=1 make medaka`. This trap has cost agents entire sessions.

## Entry probes — raw AST / type dumps

For internals the CLI doesn't print, use the entry probes in
`compiler/entries/`. These are standalone `.mdk` programs built into the
`./medaka` binary; run them with `./medaka run compiler/entries/<probe>.mdk`:

- `compiler/entries/parse_main.mdk` — dump the parsed AST for a file
- `compiler/entries/resolve_main.mdk` — dump resolved names
- `compiler/entries/typecheck_main.mdk` — dump inferred types
- `compiler/entries/eval_typed_main.mdk` — the **single-file** typed eval path
- `compiler/entries/eval_modules_main.mdk` — the **multi-module loader** path
- `compiler/entries/eval_main.mdk` — untyped single-file eval

These probes read the target file path as their argument — check each entry's
`main` for the exact invocation form.

## Who actually uses this binder?

`grep` matches text, not bindings — it can't tell a shadowed local from the
top-level of the same name, or follow an `as`-alias/re-export back to its origin.
`compiler/tools/refindex.mdk` (driven by `compiler/entries/refindex_main.mdk`)
resolves def/use through the same binder keys the resolver uses, so it separates
same-name-different-scope locals and collapses alias spellings to one binder:

```sh
medaka run compiler/entries/refindex_main.mdk --dump <runtime.mdk> <core.mdk> <entry.mdk> [root ...]
```

Reach for this over `grep` before renaming or removing a helper you suspect is
dead — it names every real use site of that exact binder, not every line that
happens to contain its spelling.

## The signature bug shape: loader-only dispatch failures

**A dispatch bug that reproduces through the loader but is a green single-file run
is *usually* the eval driver, not dict-passing.** The loader's `evalModulesWith` uses
per-module frames and a separate prelude/install order, so binding-order and
impl-install-order bugs surface *only* there.

**Run BOTH probes on the same input and diff:**

```sh
./medaka run compiler/entries/eval_modules_main.mdk   # loader path      (evalModules)
./medaka run compiler/entries/eval_typed_main.mdk     # single-file path
```

Identical input, but only the modules path errors ⇒ the eval driver
(`compiler/eval/eval.mdk`). One probe drives one path — you need both.

⚠️ **But VERIFY; this heuristic has a documented exception.** Phase 134 was
loader-only *and* dict-passing, and the two-probe comparison did **not** flag it —
both probes behaved identically. **"No divergence" does NOT exonerate
dict-passing.** The printer also renders `EDictApp`/`EMethodRef` transparently as
the bare name, so a dict-passed dump *looks* clean. When the comparison comes back
clean and the bug is still there, instrument eval's `EVar`/`EMethodRef`/`EDictApp`
arms and see how the name *actually* resolves. (Full counterexample:
`.claude/dossier/traps.md`, [T-DISPATCH-LOADER].)

Because single-file masks these, **the regression test must exercise the
multi-module path** (the `eval_modules_main` rows of `test/diff_compiler_eval_test.mdk`),
not a single-file doctest.

## Build a minimal repro

Shrink the failing program to the smallest snippet that still reproduces. Once
fixed, add it as a regression fixture in the matching gate. Fixtures are
**per-stage** — `test/parse_fixtures/`, `test/llvm_fixtures/`,
`test/eval_modules_fixtures/`, `test/fmt_fixtures/`, `test/wasm/fixtures/`, … —
there is no generic `test/fixtures/`.

⚠️ **A fixture directory is a SHARED CORPUS.** Adding one silently enrols you in
gates you never named. Before you add a file, find every consumer and run them all:

```sh
grep -rl '<fixture_dir>' test/
```

e.g. `test/eval_modules_fixtures/` feeds **both** the `eval_modules_main`
**and** `core_ir_modules_main` oracles of `diff_compiler_eval`; `test/wasm/fixtures/`
feeds **four** consumers. Capture the golden with `CAPTURE=1` on the specific gate.

## Probe and flag catalogue

Moved here from `AGENTS.md` — none of it is reachable until you are already
debugging. `AGENTS.md` keeps the ones whose failure mode is a right-looking wrong
answer ([D-JSON-HOLE], [D-BUILD-PIPE], [D-TWO-ARM-STDLIB], [D-RUN-VS-BUILD],
[D-GATE-OVERRIDE]).

**Incident narrative for every `[D-*]` item below: `.claude/dossier/tooling.md`.**
Come to it when you want to know why a rule is shaped the way it is — what went
wrong, and which previously-confident sentence turned out to be false.

**[D-CHECK-JSON]** `medaka check --json <file>` emits `Diag` JSON: `code`
(`T-*`/`R-*`/`P-*`/`L-*`/`W-*`), `kind`, `range`, `severity`, `message`, `help`/`fix`. **Key off
`code`.** An entry with `repeatOf` is another place of the mistake at that range, not a new
mistake. `run --json`/`lint --json` share it.

**[D-TYPES-FLAG]** `--types` restores the full prelude scheme dump (bare `check` shows only
your own bindings).

**[D-CORE-IR-TYPED]** `compiler/entries/core_ir_typed_modules_dump_main.mdk` — the TYPED,
DICT-PASSED Core IR (`$dict` params, routes). **The probe for any dispatch/dict-routing/
`requires` bug — reach for it BEFORE reasoning from source.**
⚠️ **[D-CORE-IR-TRAP] NOT `core_ir_dump_main.mdk`** — prelude-free, typecheck-free, hides
`$dict`/`CDict`/`CMethod`.

**[D-KEEP-IR]** `medaka build --keep-ir <file>` (or `MEDAKA_KEEP_IR=1`) → IR at `<output>.ll`;
prints only the path. **`cat` the `.ll`.** On write failure prints `warning: could not keep IR
at <path>: <err>` and the build still SUCCEEDS — the note is best-effort.
⚠️ `MEDAKA_KEEP_IR=""` correctly reads as **unset** (`envOr` maps `Some ""` to the default) —
the one documented exception to the empty-env-var-reads-as-SET trap.
⚠️ **[D-EMITTER-CLI]** `./medaka_emitter <file>` is NOT how to get IR (CLI:
`<runtime.mdk> <core.mdk> <entry.mdk> [root...]`). Use `medaka build --keep-ir`.

**[D-VM-LISTING]** `MEDAKA_VM_LISTING=<file> medaka run <program>` writes the bytecode the VM
is about to load: one block per function, one instruction per line at its byte offset, operands
shown with what they name (`compiler/backend/bc_listing.mdk`). A linked run lists only the
program's own functions; add `MEDAKA_VM_LINK=closed` to list the library's as well. The loader
fuses some instruction pairs afterwards, so the VM can execute fewer than a block lists.

**[D-TC-TRACE]** `MEDAKA_TC_TRACE=1 medaka check <file>` prints to stderr one `[tc-trace]` line
for each type error recorded, in the order recorded: code, the pass of
`compiler/types/tc_module.mdk` that was running, `module.binding`, position, message
(`compiler/support/stage_count.mdk`). Start there when you do not know who raised an error.

**[D-RUN-VS-BUILD]** `run`/`build` share the typechecker; differ only in engine. **NOT** two
independent observations of resolve/typecheck behavior.

## Two-arm differentials (old binary vs new binary)

⭐ **[D-TWO-ARM] A `medaka` binary resolves emitter + stdlib from `exeDir`**, never cwd, never
the target file's project root. `MEDAKA_EMITTER`/`MEDAKA_ROOT` exported in your shell CROSS the
arms — check first.
```sh
mkdir -p /tmp/alt && cp ./medaka /tmp/alt/
printf 'main = println 12345\n' > /tmp/hello.mdk
/tmp/alt/medaka run /tmp/hello.mdk                    # exit 1: looks in /tmp/alt/stdlib
MEDAKA_ROOT="$PWD" /tmp/alt/medaka run /tmp/hello.mdk # exit 0: 12345
```
⚠️ A cwd containing `stdlib/` does **not** rescue it.

🚨 **[D-TWO-ARM-STDLIB] The differential is UNSOUND when the target is a `stdlib/*` file** —
it manufactures false FINDINGS. ⇒ **Give each arm its own tree or set `MEDAKA_ROOT` per arm.**
One compiler against a changed library (a mutation check, old library against new):
`docs/ops/TOOLING-REFERENCE.md` § "Testing against a changed copy of the library".

🚨 **[D-TWO-ARM-RUNTIME] `medaka build` also needs `runtime/` beside the binary** (only the
FIRST `build` exposes the gap). Derive the mechanism, don't trust this paragraph:
`grep -n 'medaka_rt.c' compiler/driver/build_cmd.mdk` (the `joinPath root` site + the
`clangLink cc rtC …` call). Continuing [D-TWO-ARM]:
```sh
cp ./medaka_emitter /tmp/alt/ && ln -s "$PWD/stdlib" /tmp/alt/stdlib
/tmp/alt/medaka run   /tmp/hello.mdk                   # exit 0: 12345 — looks complete
/tmp/alt/medaka build /tmp/hello.mdk -o /tmp/alt/hello > /tmp/alt/b.log 2>&1; echo "build: $?"
cat /tmp/alt/b.log   # exit 1 — no such file: '/tmp/alt/runtime/medaka_rt.c'
ln -s "$PWD/runtime" /tmp/alt/runtime
/tmp/alt/medaka build /tmp/hello.mdk -o /tmp/alt/hello > /tmp/alt/b.log 2>&1; echo "build: $?"   # 0
```
⚠️ [D-BUILD-PIPE] applies here too — `medaka build`'s exit code does not survive a pipe, so
don't shorten to `| tail`. Redirect to a file, read `$?`, then read the file.

⚠️ Freshness across the two arms is **[B-STRICT-TWO-ARM]** in `AGENTS.md` (which stays
resident) — do not set `MEDAKA_STRICT=1` on both arms.

⚠️ **[D-GATE-OVERRIDE] Not every gate takes a second binary.** **Derive, don't trust a count:**
```sh
grep -rln 'MEDAKA="${MEDAKA:-' test/*.sh
```
⚠️ Run from a script file, not inline (this harness mangles a `${…}` in a quoted inline arg
and returns zero matches). Hardcoded: `test/diff_compiler_shadow_semantics_test.mdk` (**#1431**).
🚨 This paragraph carried a wrong COUNT for months *while citing the command that refutes it* —
a claim shipping its own derivation is only honest if someone ran it.

## Tips

- For LSP-surfaced errors, run `./medaka gate run diff_compiler_lsp` and
  `test/lsp_harness_test.mdk`.
- For multi-module bugs, run `./medaka gate run diff_compiler_check` and
  `./medaka gate run diff_compiler_eval` (the `eval_modules_main` rows) to isolate
  the loader path.
- Before blaming the compiler, run `gh issue list --label known-red` — one issue
  per expected-red gate, closed when it goes green again. A red gate is often
  already known and not your bug.
