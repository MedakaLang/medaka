# Reusing boxed U64 zero and one during VM execution

On the full PDS repository transcript, two pointers per VM execution saved 26,246,558 U64 allocations. Seven ordinary pairs of installed source commands measured 9.78 seconds for the baseline and 9.30 seconds with reuse. Both produced the complete native transcript.

The per-execution cache already identifies recently allocated U64 boxes by address. It now also remembers its zero and one results. Either cell is immutable, stays reachable across collections and retains the native boxed representation when passed to compiled code. On reuse, the result still enters the existing address cache. The implementation and the collector regression are in [the source commit](https://gitlab.com/medakalang/medaka/-/commit/02d5533defbc270c55bdb3d358145892c4ab6820).

## Installed results

Both Linux x86-64 GitLab builds ran with their matching runtime, standard library and 60 freshly written interfaces. Each source command verified linked execution, user-only lowering, zero library frames, exit status, stdout and stderr. The gzip output also matched an independent decompression. The baseline uses the Git tree of main at `700e480fa`, binary SHA-256 `d239717198cb1a6ceb428b31b13f6e33881f3786aed78a054969f9770a6a08bb`. The candidate merged-results build was `58676b1159beb300217235de4afa5ee51d7ab929`, binary SHA-256 `3bb604472aca8a742b87b90d9447738e042af584bbf7c2b8aabf11718950e39f`. [Baseline pipeline](https://gitlab.com/medakalang/medaka/-/pipelines/3152519974) · [Candidate pipeline](https://gitlab.com/medakalang/medaka/-/pipelines/3152728103)

| Source command | Baseline wall | With reuse | Instructions | Cycles |
| --- | ---: | ---: | ---: | ---: |
| Full PDS | 9781 ms | 9302 ms | −0.94% | −6.95% |
| Representative PDS | 5024 ms | 4894 ms | −1.51% | +5.52% |
| Gzip | 1008 ms | 1031 ms | −0.42% | +0.46% |
| SQL probe | 1481 ms | 1458 ms | −0.01% | +2.35% |
| Four imports | 187 ms | 183 ms | <0.01% | −0.60% |
| Fibonacci 25 | 68.1 ms | 69.6 ms | +0.11% | +0.17% |

Wall times are medians of seven shuffled pairs on CPU 8. Counters are medians of five shuffled pairs on CPU 6 with one GC marker. Representative PDS consumed more cycles in that cohort despite finishing sooner in the ordinary wall cohort. The two PDS cases account for the measured allocation gains. Elapsed times include source checking, VM preparation and execution. [Wall samples](installed-wall.tsv) · [Counter samples](installed-counters.tsv)

## Allocation and correctness controls

Identical PDS bytecode was executed against a compiled standard-library package. Counting actual U64 box allocations, including ones outside the cache helper, gave 108,241,463 before and 81,994,905 after on full PDS. The representative subset went from 42,505,368 to 30,787,055. Both hosts matched the native transcripts. [Allocation counts](allocations.tsv) · [Counter placement](count-allocations.py.txt)

A single executable selected ordinary allocation, reuse of zero and one, or a 32-entry table of recent results. The two-entry policy retired 2.06% fewer instructions on full bytecode and 2.37% fewer on representative bytecode. The larger table increased lookup work. A separate trial admitting heap-verified inputs to the existing address cache consumed 1.58% more cycles on full PDS and 4.48% more on the representative subset and was left out. [Same-executable policy comparison](cache-policies.tsv) · [Verified-input trial](verified-inputs.tsv)

The numeric regression exercised address-cache eviction and collection at O0 and O2, including incremental collection, interior pointers and forced collection. It failed with the baseline allocator. The product passed the same regression on emulated ARM64 in ordinary, interior-pointer and forced-collection modes. Memcheck reported zero address errors at O2 with undefined-value checks disabled and the existing Boehm conservative-stack suppression. The installed candidate also passed all 944 field and 1,028 scalar reference vectors, all 12 signed SQLite rowids with an integrity check, and 18 public arithmetic checks across the native, tree, linked VM and closed VM paths. [Collector test driver](numeric-tests.py.txt) · [Public controls](../2026-12-04-guarded-forwarding.am1PqM5I/controls.py.txt) · [Arithmetic and SQLite inputs](../2026-12-04-vm-u64-intermediates.XvScYv3R/vectors.py.txt)

## Reproduction

Build and package main at `700e480fa` and the candidate at `02d5533de` with `make medaka` and `sh scripts/make_dist.sh`. Extract each distribution. The installed measurement driver and fixture generator come from the integer extern report. Supply absolute paths and fresh output directories. For allocation counts, use the package object, split runner and captured PDS object from the shift experiment. [Installed drivers](../2026-12-04-vm-integer-externs.GAxsNgHp/REPORT.md) · [Bytecode host setup](../2026-12-04-vm-shift-results.9dXQx2h4/REPORT.md)

~~~sh
python3 "$INTEGER_REPORT/inputs.py.txt" "$SOURCE" "$BASE" "$FIXTURES"
python3 "$INTEGER_REPORT/measure.py.txt" "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES" "$FIXTURES" "$COUNTERS" --mode hardware --cpu 6 --rounds 5
python3 "$INTEGER_REPORT/measure.py.txt" "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES" "$FIXTURES" "$TIMES" --mode wall --cpu 8 --rounds 7
python3 count-allocations.py.txt "$BASE_SOURCE" "$SOURCE" "$BYTECODE_INPUTS" "$FIXTURES" "$WORK"
python3 numeric-tests.py.txt "$SOURCE" "$BASE_SOURCE" "$WORK"
~~~
