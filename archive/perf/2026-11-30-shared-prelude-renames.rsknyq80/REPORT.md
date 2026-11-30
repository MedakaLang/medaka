# Sharing the prelude rename map across modules

The four-import VM startup profile attributed 114.9 million Callgrind
instructions to qualifying names for target checking. Each module rebuilt
a map with the same implicit prelude. Building that map once per export view
saved 30.2 million whole-process instructions (2.4%). Each module applies its
own import precedence and local method exclusions to the shared map. The
emitter uses the same routine to name declarations and their evidence routes.

| Four-import startup | Baseline | Shared map |
|---|---:|---:|
| Linked VM, median instructions | 1,262,437,905 | 1,232,282,561 |
| Eval, median instructions | 1,576,985,582 | 1,552,492,896 |
| Linked VM, median elapsed | 331.7 ms | 307.6 ms |
| Eval, median elapsed | 380.9 ms | 398.0 ms |
| Linked VM, post-check allocation | 27.54 MiB | 25.80 MiB |

Both CLIs printed `hi`, parsed and checked one module, and produced identical
stage counts. Wall time varied under concurrent builds. The eval timing series
ran slower despite using fewer instructions. The 100 ms goal in
MedakaLang/medaka#4792 remains open. [Raw samples and stage counts](samples.json).

## Reproduction

Build the baseline at `cfd605ed2f38c0dfe20305e4b32eb50869d72878` and the
revision containing this report with `make medaka` in separate trees. Use
`MEDAKA_ROOT` set to each binary's own worktree, `MEDAKA_STRICT=1`,
`MEDAKA_VM_LINK=require`, and `GC_INITIAL_HEAP_SIZE=2147483648`. Pin both
processes to CPU 7. Time nine fresh processes per engine and take five separate
instruction counts, alternating arm order. To record post-check allocation,
run the VM once per arm with `MEDAKA_PERF=1`.

```sh
./medaka run --engine vm test/stage_count_fixtures/startup4.mdk
perf stat -x, -e instructions:u ./medaka run --engine vm test/stage_count_fixtures/startup4.mdk
```

Repeat with `--engine eval`. For the emitted-code comparison, run both
`medaka_emitter` binaries on the same input paths. The 92 module fixtures
in `test/llvm_fixtures_modules` use the catalog prelude prepared by
`test/diff_compiler_llvm_modules.sh`. Repeat six constructor, import and
re-export cases and the startup fixture with the full prelude. All 99 pairs
produced byte-identical LLVM and stderr.
