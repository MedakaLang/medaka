# Read function bodies when a root reaches them

The four-import VM command went from 249.7 to 241.9 ms. Expanding a clause on its first visit saves 5.2–6.0 MB of allocation in the route calculation. The command still exceeds the 100 ms startup target in MedakaLang/medaka#4792.

Both builds used base `9a5c661b199b411cab9deca4078108b41411b67a`. The candidate indexes the original clauses by name and traverses their bodies when they enter the worklist. The baseline builds an adjacency list for every function before visiting the roots. Both preserve clause order and the first route recorded for each extern.

## Whole command

Run `make medaka` in each worktree, set `MEDAKA_ROOT` to that tree, and invoke `./medaka run --engine vm test/stage_count_fixtures/startup4.mdk`. Repeat with `--engine eval`. This fixture imports fs, regex, json and map. Both strict builds printed `hi` and performed one prescan and one module typecheck with `MEDAKA_VM_LINK=require`. Processes used the same CPU and `GC_INITIAL_HEAP_SIZE=2147483648`. Each pair alternated order. Wall medians cover nine pairs and `perf stat -e instructions:u` medians cover five separate pairs. Individual samples and stage counts are in [startup.json](startup.json).

| Engine | Parent ms | Candidate ms | Parent instructions | Candidate instructions |
| --- | ---: | ---: | ---: | ---: |
| VM | 249.7 | 241.9 | 1,195,563,302 | 1,179,293,793 |
| Eval | 292.2 | 296.8 | 1,470,822,322 | 1,454,760,355 |

The eval command used fewer instructions and took longer in this run on the shared host.

## Route calculation

Copy [probe.mdk.txt](probe.mdk.txt) into the compiler entries directory of each tree as `reached_body_cost.mdk`. Build both copies using the same compiler and invoke each executable with the root mode (`emitted` or `dispatched`), `stdlib/runtime.mdk`, `stdlib/core.mdk`, the entry file, its directory and the stdlib directory. The probe measures allocator bytes immediately around `reachedExternRoutes`. Instruction counts cover the whole probe, including reading source and printing the routes. These runs used one pinned CPU and a 256 MiB initial GC heap. All three pairs returned byte-identical ordered routes for each mode and workload. Full measurements are in [routes.tsv](routes.tsv).

| Roots | Workload | Parent bytes | Candidate bytes |
| --- | --- | ---: | ---: |
| Emitted | Four imports | 41,210,848 | 35,982,176 |
| Dispatched | Four imports | 41,336,960 | 35,363,536 |
| Emitted | Sparse user chain | 11,287,920 | 10,452,464 |
| Dispatched | Sparse user chain | 11,065,888 | 10,230,432 |
| Emitted | Dense user chain | 11,636,112 | 11,426,816 |
| Dispatched | Dense user chain | 11,972,496 | 11,767,296 |

For both user chains, generate `f0` through `f599` as `fN x = fNEXT (x + 1)` and end with `f600 x = intToString x`. The sparse entry calls `f600 1` and the dense entry calls `f0 1`. Both load the ordinary core.

The two native emitters also produced identical LLVM and diagnostics on 99 inputs. This comparison covered every entry under `test/llvm_fixtures_modules` with the extern-data-only core, then repeated six scope and reexport cases and the four-import command with the full core.
