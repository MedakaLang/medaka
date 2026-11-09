# Demand-driven compiler startup (#4984)

Keep strict initialization. Explicit memo cells remove unused lint-hint parsing
without changing language semantics. This helps short native commands; these
measurements do not establish a Wasm startup improvement.

Measured against `9377ca5942cf4ff54c8486cce6379730fc0b4726` on Linux x86-64.
The modified compiler's source fingerprint is
`a49aa896f2602473588f679db445a2c32901dc96873db92a0349f778fc23744a`.
This is the implementation in `7584fa385`, before integrating the independent
lint cleanup from PR #4999. These are controlled measurements of that pair,
not measurements of the later combined merge.
[results.json](results.json) records binary, emitter, fixture and tool hashes,
individual samples, output checks and allocation repetitions.

## Why this work

In the baseline `--version` Callgrind profile, the 36 calls to
`lint_hints.exprOfText` cost 2,239,606 inclusive instructions (24.81% of the
process). The declaration-free `buildOracle []` costs only 10,497 (0.12%).
Neither is needed by this command. Three lint rules now use the existing
`lint_core.Memo`; `exhaust.builtinOracle` caches the immutable builtin oracle on
first demand. User-declaration oracle construction is unchanged.

The modified `--version` profile contains neither call. Linting three files with
all three hint rules enabled still parses exactly 36 hint expressions, once per
process. With those rules disabled it parses none. The enabled and disabled
lint probes preserve their respective stdout, stderr and exit status exactly.

## Results

Native instruction counts are whole-process Callgrind `Ir`, with `GC_MARKERS=1`.
Default heap uses the CLI's 128 MiB initial heap; fixed means
`GC_INITIAL_HEAP_SIZE=2147483648`.

| Command | Before Ir | After Ir | Change |
|---|---:|---:|---:|
| `--version`, default heap | 9,026,482 | 6,355,281 | -29.59% |
| `run hello`, default heap | 186,639,850 | 184,006,189 | -1.41% |
| `--version`, fixed heap | 15,298,094 | 12,626,760 | -17.46% |
| `run hello`, fixed heap | 192,905,396 | 190,277,396 | -1.36% |
| Three lint fixtures, hint rules enabled, fixed heap | 36,084,795 | 36,073,827 | -0.03% |
| Same fixtures, hint rules disabled, fixed heap | 30,020,060 | 27,346,866 | -8.90% |

Allocation is a separate **non-LTO `-O2` build profile**. An exit observer reads
`GC_get_total_bytes`; the original runtime allocators remain intact. Plain and
observed builds have identical output and successful exits. Three repetitions
give identical byte counts within each case. These are allocated bytes, not
object counts or production ThinLTO allocation measurements.

| Command | Before bytes | After bytes | Change |
|---|---:|---:|---:|
| `--version` | 2,293,760 | 1,458,608 | -36.41% |
| `run hello` | 37,077,552 | 36,251,120 | -2.23% |

The production executable grows from 15,517,608 to 15,520,712 bytes
(+3,104 bytes, +0.02%). No compilation-time improvement is claimed.

For the unoptimized playground Wasm module, five hardware `instructions:u`
samples cover Node startup, Wasm compilation/initialization and the no-argument
usage path. Baseline spans 557.43–566.02 million instructions; modified spans
560.20–565.47 million. Minima differ by **+0.50%** and ranges overlap. Arms ran
sequentially on a shared host: this establishes neither benefit nor regression.
It is not guest-only execution or a browser latency measurement. The playground
does not import the lint rules responsible for most of the native saving.

Wasm grows from 8,826,793 to 8,827,214 bytes (+421, +0.005%). Both modules
validate, print identical usage, and compile the hello program to byte-identical
WAT; both resulting programs print `hello, medaka`.

## Reproduction

Use isolated trees for the base and this change, with each tree's own `medaka`,
emitter, runtime and stdlib. Build using LLVM 21.1.8. The baseline was cold-built
and then rebuilt twice with `FORCE_EMITTER_REBUILD=1`; the modified tree ran its
own two-stage `make medaka`. No backend source changed, so emitter generations
have the same code-generation behavior. Never copy an emitter between arms.
Assert `MEDAKA_STRICT=1 "$ARM/medaka" --version` in each tree before measuring.

Run the archived measurement programs with absolute paths and new output
directories (the scripts fail on reused output):

```sh
python3 native.py "$ARM/medaka" "$ARM/test/native_cli_fixtures/run/hello.mdk" "$OUT/native"
python3 allocation.py "$ARM" "$OUT/allocation"
```

The allocation script builds and keeps whole non-LTO IR, compiles it with
`clang -O2`, links both plain and observed executables against that arm's runtime,
and stamps the correct compiler fingerprint and initial heap. It does not
replace allocation functions. Production CLI allocations cannot be inferred by
summing Callgrind's nested GC/refill call counts.

For the lint probe, run each arm under the same Callgrind settings, passing the
same three absolute fixture paths under `test/lint_rule_fixtures/`:
`not-eq.mdk`, `double-reverse.mdk`, `fuse-list-pipeline.mdk`. Enabled flags are
`--only=rule-not-eq,rule-double-reverse,rule-fuse-list-pipeline`; disabled is
`--only=rule-eager-default`. Compare both output streams and exit status.

For Wasm, build the modules emitter in each arm using
`MEDAKA_STRICT=1 bash test/wasm/build_wasm_oracle.sh --modules-only`, from that
arm's directory, with LLVM 21 first in `PATH`. Then:

```sh
env MEDAKA_STRICT=1 GC_MARKERS=1 "$ARM/test/bin/wasm_emit_modules_main" "$ARM/stdlib/runtime.mdk" "$ARM/stdlib/core.mdk" "$ARM/compiler/entries/playground_main.mdk" "$ARM/compiler" "$ARM/stdlib" > "$OUT/playground.wat" 2> "$OUT/playground.emit.err"
wasm-tools parse "$OUT/playground.wat" -o "$OUT/playground.wasm"
wasm-tools validate --features=all "$OUT/playground.wasm"
python3 wasm.py "$ARM/test/wasm/run.js" "$OUT/playground.wasm" "$ARM/test/bin/wasm_emit_modules_main" "$OUT/wasm"
```

Require successful emission and empty emitter stderr. Versions are Node
24.22.2, wasm-tools 1.219.1; the scripts pin the measured Linux tool paths.
The Wasm modules are neither stripped nor optimized by wasm-opt.

## Preservation and next step

Tests cover delayed hint compilation, sharing, builtin Bool/List coverage,
user-constructor isolation and bounded allocation on repeated oracle reads.
Replacing cached reads with `buildOracle []` makes the allocation test fail
(597,920 bytes versus its 16,384-byte bound). All 67 lint-rule fixtures pass.

Stage counts intentionally move: the first builtin oracle is now counted inside
the command, and enabled lint counts its 36 hint parses. The total work does not
grow. Per-process oracle sharing is preserved; probes aggregating two process
dumps gain two counts. Architecture and stage-count pins were derived and tested.

Land this bounded startup fix. Do not add lazy language semantics or a new
stdlib abstraction on this evidence. The next independent performance target
should be repeated build setup (#4171), profiled before implementation; the
remaining builtin-oracle startup cost alone does not justify broader machinery.
