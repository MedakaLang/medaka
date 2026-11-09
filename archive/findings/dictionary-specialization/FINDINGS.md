# Dictionary specialization on compiler and PDS workloads

This experiment compares the bounded specializer from PR #5000 with the same
compiler with only that pass disabled. The String OrdMap delegation remains in
both arms. The new developer report observes the existing selector; it changes
neither eligibility nor budgets.

## Results and recommendation

| Measure | Specialization off | On | Change |
|---|---:|---:|---:|
| Compiler instructions | 7,426,912,385 | 6,868,810,390 | **−7.52%** |
| Compiler allocated MiB | 1,422.032 | 1,421.731 | −0.021% |
| Compiler workload executable bytes | 4,834,200 | 4,857,432 | +0.48% |
| Compiler workload LLVM bytes | 33,618,891 | 33,765,034 | +0.43% |
| Compiler warm build, minimum seconds | 87.94 | 120.54 | +37.1% observed |
| PDS instructions | 921,229,814 | 921,234,703 | +0.0005% |
| PDS allocated bytes | 189,406,400 | 189,406,400 | unchanged |
| PDS executable bytes | 1,047,784 | 1,047,120 | −0.06% |
| PDS LLVM bytes | 7,197,624 | 7,225,557 | +0.39% |
| PDS warm build, minimum seconds | 17.81 | 22.28 | +25.1% observed |

[before.json](before.json) and [after.json](after.json) retain exact values and
provenance. Executable sizes refer to the **last warm build actually profiled**.
Compiler warm samples were 88.15/87.94/93.92 seconds off versus
214.50/171.71/120.54 on; PDS samples were 18.54/17.81/18.50 versus
22.28/22.81/22.72. The compilation regressions are observations, not established
causal costs: shared-host load changed substantially, even within the optimized
compiler series. Min-of-three did not eliminate that confounding. A quiet,
interleaved comparison is needed before attributing the build-time increase.
The instruction comparison does not rely on these wall-clock samples.

The existing specialization is useful for compiler CPU work, but it barely
changes this workload's allocation burden. It provides no useful improvement
for the selected PDS operation. Whole-process instruction differences of
0.0005% do not establish an application regression or gain. Production compiler
diagnostics agree after canonicalizing only the common input-root path prefix;
the existing imported-module warning is preserved. Both PDS arms return the
independently expected 1,000 entries.

**Recommendation: retain the current budgets, source-order selection and
dictionary shapes; expansion is not justified by these workloads.** Neither
global budget is exhausted. The per-function cap rejects RegKey map operations,
but [disassembly and profile evidence](profile.txt) show that LLVM removes the
outer indirect call in the remaining generic `map.get` after String and Int
split off into workers. That generic function now calls `List.compare` directly;
the latter retains nested dictionary dispatch. A source-level budget rejection
therefore does **not** establish a wasted slot or a missed outer-call optimization.
The Int get worker has no separately observed profile symbol, which likewise
does not establish that it is cold: LLVM may inline it.

Before expanding this pass, a proposed selection change must beat this residual
generic code, improve the whole workload, and resolve compilation cost under
stable load. The report and harness now support that comparison. The current
results support the existing compiler CPU benefit, not broader specialization
or a claim that specialization solves its allocation problem.

## Workloads and scope

- **Compiler:** the existing `compiler/entries/profile_modules_main.mdk` runs
  parse, module loading, desugaring, resolution and typechecking on the real
  `compiler/frontend/lexer.mdk` import closure. Compiler checking was chosen
  because the allocation census and [compiler performance record](../../../compiler/PERF-RESULTS.md)
  identify allocation and map lookup as remaining costs. The lexer closure
  keeps Callgrind practical. This is a front-end driver, not a timing of the
  complete CLI or emitter; its existing operation-count instrumentation is on
  in both arms. A separate production `check --json` verifies diagnostics.
- **Application:** the existing `pds/test/performance_resource_main.mdk
  mst-insert 1000` builds an MST one record at a time through the real PDS
  insertion path used by repository writes. The fixture predates specialization
  and has its own allocation counter and expected 1,000-entry result. It includes
  key/value construction, CBOR and CID hashing. It was selected from the prior
  [PDS write-path profiling](../../../docs/design/INTEGER-TYPES-DESIGN.md), not constructed to saturate dictionary dispatch.
  Other modes in this driver contribute to its compiled closure, so a selected
  worker is not necessarily executed by `mst-insert`.

## Method

Both isolated trees start at `de9858aa06cf6a01ce237585514cc4d40e372ecf`, the merge
of #5000. The [baseline patch](baseline.patch) replaces only the `specialize-dictionaries` pass
body with identity. Each arm runs `FORCE_EMITTER_REBUILD=1 make medaka` twice;
its own emitter compiles its own source. Neither arm borrows the shared checkout's
emitter. Inputs are the same absolute paths in the common source tree; runtime,
stdlib, optimization settings and heap size are equal. LLVM/clang 19 is pinned
by absolute tool directory, with executable hashes checked before and after
the run; a shared-host default-clang change invalidated the preliminary runs,
which were discarded and repeated under that pin.

The harness [scripts/bench_dictionary_workloads.py](../../../scripts/bench_dictionary_workloads.py)
records commits, source patches, source stamps, binary hashes, tool versions,
kept LLVM, executable sizes, an initial build and three warm build times. Each
workload runs under Callgrind with `GC_INITIAL_HEAP_SIZE=2147483648`. Instruction
counts cover the entire process, including initialization; allocation is the
runtime's allocated-byte counter over the existing driver measurement interval,
not allocation-event counts or retained heap size. Compiler allocation spans
parse/load/desugar/resolve/typecheck; PDS allocation brackets the insertion loop.
Compiler allocation is
printed in MiB by the existing stage profiler. Warm compilation cost is the
minimum of three samples on a shared host; it is weaker evidence than instruction
and allocation counts.

## Selection and budgets

[selection.txt](selection.txt) retains selected and budget-rejected events,
event counts, and hashes of the full reports.

The report for the compiler workload selects **10 workers / 251 expressions**
(out of 16 / 768). It selects String and Int `map.set`, `map.get`, `map.has` and
`map.delete`, String `map.insertWith`, and Int `list.lookup`. Nine application
sites for `types.registry.RegKey` get/set are rejected by the **two workers per
function** limit after String and Int have occupied both slots. No call is
rejected by either global budget. These are static sites, not nine independent
worker opportunities: the rejected sites share two function/dictionary pairs.

The PDS closure selects **7 workers / 159 expressions**: String `map.get`,
`map.set`, `map.has`, `map.delete`, `list.lookup`, `set.has` and `set.insert`.
It has **no budget rejection**. Source order therefore does not exclude an
otherwise eligible PDS worker in this workload.

## Reproduce

Use fresh directories and the exact merge commit. The single experimental edit
below retains the OrdMap delegation introduced in #5000:

```sh
export PATH=/usr/lib/llvm-19/bin:$PATH
export CC=/usr/lib/llvm-19/bin/clang
export MEDAKA_LLVM_BINDIR=/usr/lib/llvm-19/bin
git worktree add --detach /tmp/dict-off de9858aa06cf6a01ce237585514cc4d40e372ecf
git worktree add --detach /tmp/dict-on de9858aa06cf6a01ce237585514cc4d40e372ecf
python3 - <<'PY'
from pathlib import Path
p = Path('/tmp/dict-off/compiler/ir/core_ir_lower.mdk')
s = p.read_text()
old = 'typedOnly c.pcLowering (specializeDictionaries c.pcNoInline) p'
assert s.count(old) == 1
p.write_text(s.replace(old, 'p'))
PY
FORCE_EMITTER_REBUILD=1 make -C /tmp/dict-off medaka
FORCE_EMITTER_REBUILD=1 make -C /tmp/dict-off medaka
FORCE_EMITTER_REBUILD=1 make -C /tmp/dict-on medaka
FORCE_EMITTER_REBUILD=1 make -C /tmp/dict-on medaka
python3 scripts/bench_dictionary_workloads.py --medaka /tmp/dict-off/medaka \
  --source-root /tmp/dict-off --output /tmp/dict-off-results --expect-workers none \
  --toolchain-bin /usr/lib/llvm-19/bin
python3 scripts/bench_dictionary_workloads.py --medaka /tmp/dict-on/medaka \
  --source-root /tmp/dict-off --output /tmp/dict-on-results --expect-workers some \
  --toolchain-bin /usr/lib/llvm-19/bin
```

Run the arms serially after other large builds finish. Compare each workload's
`instructions`, allocation, executable/IR sizes and minimum
`build.warm_builds[].seconds` in `result.json`. `compiler.inclusive` and
`pds.inclusive` contain inclusive Callgrind attribution; do not add inclusive
rows, which overlap. Raw Callgrind files are retained for other views.

For selection evidence, build this PR's compiler and run it against the same
common-tree workload sources with `MEDAKA_SPECIALIZE_REPORT=1`. Retain stderr.
The measured compilers remain at #5000: the experiment isolates specialization,
not the cost of implementing the reporting facility. Direct-emitter captures
from this PR and the unmodified #5000 emitter were byte-identical for **both**
workload programs with identical runtime/core, entry and search-root arguments.
