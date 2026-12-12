# Iteration protocol: cost of external iterators, lockstep walks and the facts behind D2

**Status:** CLOSED RECORD.
**Date:** 2026-12-01
**Outcome:** inconclusive on speed (no external encoding beats the list pipeline on native), conclusive on the facts the design leans on. Nothing was changed in the tree.
**Sources:** GitLab `main` at `0247a1cc71f50be4c034e20b42be71cb1ba1fed9`, binary from `make medaka` on that commit.
**Related work:** [`docs/design/ITERATION-PROTOCOL-DESIGN.md`](../../../docs/design/ITERATION-PROTOCOL-DESIGN.md), which answers MedakaLang/medaka#4513 (iteration protocol); MedakaLang/medaka#5451 (optimizer: static-argument specialisation); MedakaLang/medaka#5533 (Deque has no foldUntil override); MedakaLang/medaka#5534 (Map/Set Eq and Ord build both entry lists).

## Conclusion

Three results, all on Debian x86-64 with clang 21.1.8.

1. **Pipeline cost.** For `1..n |> map (* 3) |> keep evens |> sum`, no external-iterator encoding beats the list pipeline on native. Per element on native: hand-fused loop 4.0 instructions and 0 bytes; list per stage 397 and 80; one hand-fused `fold` 163 and 32; the step-and-state iterator 428 and 120; the Rust-shape interface 612 and 200; `seq.mdk` as shipped 1,136 and 409; transducers over a range source 139 and 16; transducers through `foldUntil` on a list 275 and 48. The cheapest library form is internal iteration with control (transducers over a source), not an external iterator. The VM ranks the encodings differently from native, so no encoding is chosen on speed.
2. **Lockstep comparison of two `Map Int Int`.** The shipped `Eq (Map k v)` (`eq (entries a) (entries b)`) costs 1,931 instructions and 128 bytes per element when the maps are equal, and allocates 128,000,000 bytes at 10^6 entries when the first keys differ. A tree enumeration in lockstep costs 283 instructions and 96 bytes per element, and allocates 0 bytes when the first keys differ. The same enumeration as a `Seq (k, v)` through `S.unfold` and `S.next` costs 1,445 instructions and 480 bytes per element, and allocates 4,096 bytes when the first keys differ. The VM is slower with the enumeration (2,720 to 30,649 instructions per element).
3. **Facts.** Early exit through `foldUntil` stops after one predicate call on every container probed. A `Deque` first-element hit allocates 3,598,976 bytes at 10^5 (no `foldUntil` override). `medaka run` completes a tail loop at 24,000 iterations and stops with `E-STACK-OVERFLOW` at 25,000. An effect-indexed sequence cannot be `Foldable`; a pure one can, and `find` and `any` then terminate on an infinite sequence on all three engines. The signatures of the options type-check under `MEDAKA_STRICT=1 medaka check`.

The claim is scoped to library encodings on today's compiler. It says nothing about what the optimizer could do once per-element closure calls are specialised (MedakaLang/medaka#5451).

## Method and controls

**Workload.** Pipeline: elements `1..n`, `map (* 3)`, keep the even ones, sum, at n = 10^4, 10^5 and 10^6; every variant prints `750001500000` at 10^6 on native, VM and Wasm. Lockstep: two `Map Int Int` of n entries, equal, and with the first key different, at the same sizes; the cost of building the maps (`lockstep/l_build.mdk.txt`) is subtracted. Facts: single probes under [`facts/`](facts/).

**Engines.** Native (`medaka build`, then run), the VM (`medaka run --engine vm`) and the tree-walker (`medaka run`), all with `MEDAKA_STRICT=1`; Wasm through node. No heap configuration was set.

**Metrics.** Instructions are `perf stat -x, -e instructions:u` of the whole process. Per-element figures are `(I(10^6) - I(10^5)) / 900,000`, so start-up and compilation cancel. Bytes are the same difference of `allocBytes ()` read around the pipeline. `run` cannot reach 10^5 for most variants, so its column is `(I(2*10^4) - I(10^4)) / 10^4`. Wasm is node's `instructions:u` with the JIT included, the same difference over 10^5 to 10^6: a coarse signal only. Each (variant, size, engine) is one run; there is no repeat count and no spread.

**Commands.** One script per table; each line of [`out/results.tsv`](out/results.tsv) is one run:

```text
sh measure_all.sh          # every probe at 10^4, 10^5, 10^6 on native, vm, run
sh measure_run20k.sh       # the 2*10^4 row for the run column
sh wasm_all.sh             # wasm, with MEDAKA_WASM_EMITTER from test/wasm/build_wasm_oracle.sh --modules-only
sh summarize.sh            # per-element table -> out/per_element.tsv
# inside run_one.sh, per probe and size:
MEDAKA_STRICT=1 medaka build probe.mdk -o probe.bin
perf stat -x, -e instructions:u probe.bin
perf stat -x, -e instructions:u env MEDAKA_STRICT=1 medaka run --engine vm probe.mdk
perf stat -x, -e instructions:u env MEDAKA_STRICT=1 medaka run probe.mdk
```

`measure_diff.sh` re-runs the "first key differs" rows (the first attempt used a name that `map` does not export). `check_all.sh` runs `medaka check` over the stubs and facts; `facts/run_facts.sh`, `facts/run_facts2.sh` and `facts/rows/gen_rows.sh` produce the fact outputs.

## Results

**Table 1. Pipeline cost per element** (probes in [`pipeline/`](pipeline/); per-element table in [`out/per_element.tsv`](out/per_element.tsv) and [`out/run_per_element.tsv`](out/run_per_element.tsv); Wasm in [`out/wasm/results.tsv`](out/wasm/results.tsv)).

| Variant | Probe | native instr | native bytes | vm instr | run instr | run at 10^5 | wasm instr |
|---|---|---:|---:|---:|---:|---|---:|
| hand-fused loop | `t_v0_hand` | 4.0 | 0 | 1,060 | 30,736 | `E-STACK-OVERFLOW` | 320 |
| A: list per stage | `t_va_list` | 397 | 80 | 8,059 | 143,671 | `E-STACK-OVERFLOW` | 2,839 |
| A: one `fold`, fused by hand | `t_va_fold` | 163 | 32 | 4,522 | 49,068 | `E-STACK-OVERFLOW` | 1,149 |
| B3: step and state | `t_vb_step` | 428 | 120 | 18,604 | 62,760 | `E-STACK-OVERFLOW` | 1,148 |
| B2: Rust-shape interface | `t_vb_iface` | 612 | 200 | 32,851 | 96,533 | `E-STACK-OVERFLOW` | 943 |
| B1: `seq.mdk` as shipped | `t_vc_seq` | 1,136 | 409 | 14,264 | 190,587 | completes (and 10^6) | 2,258 |
| C: transducers over a range source | `t_vd_reduce` | 139 | 16 | 8,411 | 66,805 | `E-STACK-OVERFLOW` | 839 |
| C: transducers through `foldUntil` on a list | `t_vd_foldUntil` | 275 | 48 | 8,756 | 65,279 | `E-STACK-OVERFLOW` | 1,674 |

**Table 2. Lockstep comparison of two `Map Int Int`, per element** (probes in [`lockstep/`](lockstep/)).

| Variant | equal maps, native instr | bytes | vm instr | vm bytes | first key differs, bytes at 10^6 |
|---|---:|---:|---:|---:|---:|
| shipped `Eq (Map k v)`: `eq (entries a) (entries b)` | 1,931 | 128 | 2,720 | 128 | 128,000,000 |
| tree enumeration in lockstep (OCaml's `Map.equal`) | 283 | 96 | 30,649 | 240 | 0 |
| the same enumeration as `Seq (k, v)` through `S.unfold` and `S.next` | 1,445 | 480 | 56,305 | 1,808 | 4,096 |

With the first key different, the two lazy forms allocate a constant amount at every size (at most 8,176 bytes at 10^4, 10^5 and 10^6); the entry-list form allocates 128 bytes per element. The entry-list form's instructions grow linearly in that case (32 M over the build at 10^5, 333 M at 10^6); the lazy forms' differences do not (enumeration +14.0 M and -1.9 M, `Seq` +11.8 M and +62.1 M), so they are not a per-element cost.

**Table 3. Facts the design leans on** (outputs in [`out/facts/`](out/facts/), [`out/`](out/) and [`facts/rows/`](facts/rows/)).

| Question | Answer | Evidence |
|---|---|---|
| Does early exit stop the walk today? | Yes on every container: one predicate call | `out/facts/f_early_exit.*.txt` |
| What does a first-element hit cost? | 0 bytes on `List`, `Array`, `Vector`, `Heap`; 4,096 on `Map` (one GC block); 3,598,976 on a 10^5 `Deque` | same |
| Where is the interpreter's wall? | Between 24,000 (completes) and 25,000 (stops) iterations of a tail loop | `out/facts/wall.txt` |
| Does an effectful step type-check with the expected row? | Yes as `Seq (e : Effect) a`, with two traps (an open-row source must be a function; an effect-indexed sequence cannot be `Foldable`) | `facts/rows/*.check.txt` |
| Can an effect-indexed sequence be `Foldable`? | No (one spelling rejected soundly, the other inexpressible); a pure one can | `out/check_f_seq_foldable*.txt`, `out/facts/f_pureseq_foldable.*.txt` |
| Can an interface method hand out a sequence whose row the caller picks? | Yes, and an impl cannot hide an effect in it | `out/check_option_b_iface.txt`, `facts/f_iface_row_launder.mdk.txt` |

## Evidence and validation

**What is filed.** Probes: [`pipeline/`](pipeline/), [`lockstep/`](lockstep/), [`facts/`](facts/) (with [`facts/rows/`](facts/rows/)), [`stubs/`](stubs/). Scripts: the `*.sh.txt` files here and under `facts/`. Outputs: [`out/results.tsv`](out/results.tsv), [`out/per_element.tsv`](out/per_element.tsv), [`out/run_per_element.tsv`](out/run_per_element.tsv), [`out/wasm/results.tsv`](out/wasm/results.tsv), `out/check_*.txt`, `out/facts/*.txt`. Primary sources of the precedent survey: [`precedent_sources.md`](precedent_sources.md). [`INDEX.txt`](INDEX.txt) is the measuring session's own index of its working directory; it also names `out/gen/` (generated sources, binaries, raw perf files), `out/chk_*.mdk`, the Wasm artefacts and the build log, which are not filed. The scripts regenerate `out/gen/`.

**Storage.** Probes are stored as `<name>.mdk.txt` and scripts as `<name>.sh.txt`. A `.sh` anywhere in the tree must be run in CI or listed in `test/CI-COVERAGE-TOOLS.txt` (each existing `archive/perf` script is listed there by hand), and a staged `.mdk` outside `test/` is formatted and linted by the pre-commit hook; the pipeline and lockstep probes are templates with `@N@` and `@B@` placeholders that do not parse. To re-run, strip the `.txt` suffix from every `*.mdk.txt` and `*.sh.txt`.

**Machine-local paths.** The scripts carry absolute paths from the measuring session and need them repointed before a re-run. They are not durable reproduction inputs:

- `D=/var/tmp/medaka-sprints/design-d2-iteration-protocol/raw` (the working directory; a copy of this directory with suffixes stripped has the same layout);
- `M=/root/medaka/.claude/worktrees/agent-a6c0b55b8a99d4136/medaka` (the `medaka` binary built at the pinned commit);
- the Wasm script's path to a Wasm emitter built with `test/wasm/build_wasm_oracle.sh --modules-only`, and a worktree path in `wasm_all.sh`.

Some filed outputs (`out/facts/wall_*.txt`, `out/facts/wall.txt`, `out/check_*.txt`) quote those paths in compiler messages.

**Correctness.** Every pipeline variant printed `750001500000` at 10^6 on native, VM and Wasm. The options' signatures were checked with `MEDAKA_STRICT=1 medaka check` (`out/check_*.txt`). The "first key differs" rows were re-run by `measure_diff.sh` after a first attempt used a name `map` does not export; the filed `out/results.tsv` holds the re-run.

## Limits and follow-up

- Not measured: allocation under the interpreter and Wasm per variant (`allocBytes` is `<IO>`, and the Wasm probes drop it); the size and start-up cost of a `Foldable Seq` instance in a program that imports `seq` (MedakaLang/medaka#5404 (prelude instance cost) measured the prelude's instances; whether a non-prelude instance is carried by non-importers was not checked); compile-time cost of the B2 instance chains.
- Wasm completes every pipeline at 10^6, but the lockstep and fact probes were not run on Wasm. The Wasm column is node instructions with the JIT included.
- Under `run`, none of the lockstep probes reaches 10^5, because building the maps through the prelude's `map` overflows first (MedakaLang/medaka#5473 (prelude `map` recursion depth)).
- Where the `Seq` lockstep form's +62.1 M instructions at 10^6 comes from was not traced (collector work is the likely source; unverified).
- Part of the entry-list form's cost in the equal case is the dictionary `Eq` on each tuple, not the lists.
- One run per cell; no variance estimate. Engine rankings differ, so the figures support "no encoding is cheaper on native" and not a ranking among the close ones.
- The precedent survey rows marked *memory* in the design note were not re-read; [`precedent_sources.md`](precedent_sources.md) lists only what was.
- Follow-up work is in MedakaLang/medaka#5533 (Deque has no foldUntil override) and MedakaLang/medaka#5534 (Map/Set Eq and Ord build both entry lists).
