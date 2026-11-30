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
