# Reusing loaded source digests during VM startup

The linked VM saved 52.3 million user instructions on the four-import startup
fixture. The loader retains the SHA-256 alongside the exact verified source
version. The syntax reader, interface reader and package verifier can then use
that digest. Reading a different version at the same path hashes the supplied
bytes. The loader discards records outside the current graph.

| Fresh process | Before | After | Difference |
|---|---:|---:|---:|
| Linked VM, median instructions | 1,262,407,200 | 1,210,118,483 | −4.1% |
| Eval, median instructions | 1,576,993,324 | 1,550,634,804 | −1.7% |
| Linked VM, median elapsed | 406.8 ms | 366.3 ms | −40.4 ms |
| Eval, median elapsed | 436.8 ms | 417.7 ms | −19.1 ms |

Both engines read 12 source modules, parsed and typechecked one, and printed
`hi`. The shared build host was running other jobs. Wall time measures startup
through exit and varies across runs. The whole-process startup target for
MedakaLang/medaka#4792 is 100 ms. [Samples and stage counts](samples.json).

## Reproduction

Build the baseline `cd3a46711feb95a9fd556537e00dcf980b0bbe04` and the change
containing this report in separate worktrees with `make medaka`. The measured
candidate applied the source digest change to `5ab7447410d8b63abdcccf090ee4e857bfae7918`.
The baseline differs from that parent only in the MCP regression test.

On the Debian x86-64 build host, pin the processes to CPU 7. Set
`MEDAKA_ROOT` to each executable's own worktree, `MEDAKA_STRICT=1`,
`MEDAKA_VM_LINK=require` and `GC_INITIAL_HEAP_SIZE=2147483648`. Run each engine
nine times for elapsed time and five times under the CPU counter, alternating
which arm runs first on every lap. Use the median of each set.

```sh
./medaka run --engine vm test/stage_count_fixtures/startup4.mdk
perf stat -x, -e instructions:u ./medaka run --engine vm test/stage_count_fixtures/startup4.mdk
```

Repeat with `--engine eval`. The loader regression exercises disk source, an
unsaved edit at the same path, and a caller still holding the earlier bytes.

## Editor integration

The same digest survives repeat loads of unchanged imports during a live
editor session. In a separate measurement, opening the four-import fixture
took 991.9 million instructions with verified syntax, semantic files and
digest reuse. The semantic-file reader alone took 1,017.9 million. The
syntax-only control took 2,124.9 million. A subsequent comment edit cost
296.1, 323.0 and 288.7 million instructions respectively. Reusing digests
removed most of the extra revalidation work per edit. The remaining warm
overhead relative to syntax alone measured 2.6%.
[Editor samples](editor-samples.csv).

The harness sent framed LSP initialize, didOpen, zero or twelve full-text
didChange notifications, shutdown and exit. Each revision added a different
trailing comment. All three builds published the same twelve per-file
diagnostic sets per revision and produced zero notices. The instruction
counter covered the entire process. The warm estimate subtracts the median
open-only run from the median twelve-edit run and divides by twelve. Three
samples per build and edit count ran on CPU 7 in alternating order.
