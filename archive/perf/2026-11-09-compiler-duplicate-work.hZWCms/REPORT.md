# Eliminate duplicated compiler computations

**Status:** CLOSED RECORD.
**Date:** 2026-11-09 (UTC)
**Related work:** [PR #5036](https://github.com/MedakaLang/medaka/pull/5036).

Witness sources: `9a18bc00d1f7d95fed423ded8876048e828f4bb3` →
`9bca8ac9596b71b73ccfbc4499bd861f8e20e207`.
Resolver/parser sources: `9bca8ac9596b71b73ccfbc4499bd861f8e20e207` →
`9249291c6fc0d20e3e9bee0e2a2d050d1d84a2fd`.

Measured witness generation, resolver setup and strict parsing on the pinned
sources below. These are workload-specific improvements; later integration
with main does not change the source versions these measurements describe.

## 2026-11-09 — Share resolver inputs and defer parser diagnostic arrays

Two additional removals of repeated or unused computation, based on source
`9bca8ac95` (the witness-bucket change is already present in this baseline). Native probes use
clang 21.1.8, the default build optimization and a 2 GiB initial GC heap.

**Resolver:** both `buildEnv` and `buildEnvMM` now derive their field-owner rows
once for the field list, ownership list and ownership index, and share the
extraction of their own value names. The probe parses N declarations of the form
`data R1 = { field1 : Int, other1 : Int }`, then measures only
`resolveProgram [] [] decls`. Both versions return zero diagnostics.

| Records | Before bytes | After bytes | Reduction |
|---|---:|---:|---:|
| 250 | 1869328 | 1635952 | 12.5% |
| 500 | 3968128 | 3501376 | 11.8% |
| 1000 | 8468592 | 7539184 | 11.0% |
| 2000 | 18038880 | 16184144 | 10.3% |

**Parser:** successful strict parses and pre-scans no longer build a list and
array of token-end offsets. These are derived only when locating a diagnostic;
both pre-scan failures and grammar failures still receive the same offsets. The
probe measures `parseSource` on N bindings of the form `f1 x = x + 1`, checking
that exactly N declarations are returned.

| Bindings | Before bytes | After bytes | Reduction |
|---|---:|---:|---:|
| 250 | 4345712 | 4278432 | 1.5% |
| 500 | 8682400 | 8539680 | 1.6% |
| 1000 | 17384368 | 17107152 | 1.6% |
| 2000 | 34857424 | 34298928 | 1.6% |

Valgrind 3.24 Callgrind whole-process instruction counts, including fixture
generation and all four input sizes, independently confirm less work:

| Probe | Before Ir | After Ir | Reduction |
|---|---:|---:|---:|
| Resolver | 356673476 | 345617071 | 3.1% |
| Parser | 225605076 | 222425647 | 1.4% |

Commands: build the probe with `./medaka build <probe> -o <binary>`, run with
`GC_INITIAL_HEAP_SIZE=2147483648`, and count instructions with
`valgrind --tool=callgrind --vgdb=no --callgrind-out-file=<output> <binary>`.
Allocation is identical across three native repeats. Wall-clock samples on the
shared host are noisy and do not establish a latency improvement for these two
changes; these are allocation and instruction-count improvements.
Probe sources, Callgrind profiles, mutation logs and binary hashes are retained
at `/var/tmp/medaka-scratch/duplicate-work-9bca8ac95/`.

## 2026-11-09 — Reuse exhaustiveness witness constructor buckets

`witnessSig` built `headBuckets` for coverage, then discarded the result and
rescanned the entire pattern matrix for every constructor. It now reuses those
rows for constructor-only matrices, reversing each bucket to preserve row order.
Wildcard-headed matrices retain specialization against the full matrix. Missing
constructor lookup also reuses the bucket keys instead of scanning `headCtors`
once per constructor.

Native probe, clang 21.1.8 at the default build optimization, minimum of three
runs with `GC_INITIAL_HEAP_SIZE=2147483648`. Input: one ADT with N constructors,
each carrying Bool; rows cover True and False for every constructor except the
last, which covers only True. Oracle construction and parsing are outside the
measurement of `usefulWitness oracle None rows 1`. Both versions return the last
constructor applied to False. Baseline source: `9a18bc00d1f7d95fed423ded8876048e828f4bb3`.

| Constructors | Before ms | After ms | Before bytes | After bytes |
|---|---:|---:|---:|---:|
| 256 | 0.672 | 0.467 | 655040 | 663232 |
| 512 | 2.462 | 0.755 | 1396080 | 1412464 |
| 1024 | 8.147 | 1.673 | 3001040 | 3033808 |
| 2048 | 38.165 | 3.428 | 6407744 | 6473280 |

This is a traversal-time improvement (11.1× at N=2048), with about 1% more
allocation from the branch-row adapter and bucket reversals. It is a witness-path
microbenchmark, not a whole-compiler latency claim.

## Retained probe inputs

The original [witness](witness-probe.mdk.txt),
[resolver](resolver-probe.mdk.txt) and [parser](parser-probe.mdk.txt) programs
are kept as text inputs, with the [measured binary hashes](binary-hashes.json).
To rebuild one, run from the pinned compiler worktree, setting `report_dir` to
the absolute location of these saved inputs:

```sh
probe_work=$(mktemp -d "$PWD/compiler/entries/perf_probe_XXXXXX")
cp "$report_dir/resolver-probe.mdk.txt" "$probe_work/probe_test.mdk"
./medaka build --allow-internal "$probe_work/probe_test.mdk" -o "$probe_work/probe"
GC_INITIAL_HEAP_SIZE=2147483648 "$probe_work/probe"
rm -r "$probe_work"
```

The temporary source sits in the compiler project so its imports resolve, and
its `_test.mdk` suffix excludes it from compiler source fingerprints. Use the
other probe inputs for their respective measurements. The original
Callgrind profiles and mutation logs remain machine-local at the scratch path
above; they are supplementary artifacts, not required reproduction inputs.
