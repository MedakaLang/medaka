# Forty compiled programs against OCaml: two lifting gaps and a collection floor

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement
**Sources:** base `308ba4dfb`; candidate `90652b93f`

## Conclusion

The ratio of instructions to the same algorithm in OCaml (5.3.0 without
flambda, `-inline 100`) falls from 1.20 to 0.985 in the geometric mean of 40 programs, and the
worst program from 11.1 to 2.6. Three changes, a commit each:

1. **A function a block binds is a local function** (`core_opt_name_lambdas`).
   `let rec go i acc = …` in a block reached Core as nested lambdas under a
   recursive `let`, which no pass on local functions reads. Each call built
   partial applications. c08_dp 86.5 G to 7.7 G instructions and 33.5 GB to
   123 MB allocated; 16_mutable halved.
2. **A local called from a lambda or a sibling is lifted**
   (`core_opt_lift`), when the closures that call it grow by no more than its
   own closure costs. c05_spectral halved (its loop then takes raw floats and
   allocates 1 MB instead of 2.3 GB); 04_sched −13%.
3. **At least 32 MiB of allocation between two collections** (`mdk_gc_init`).
   Programs with a few live megabytes marked them hundreds of times:
   23_search −37%, 15_layout −32%, 17_nested −26%. This buys instructions with
   memory: a program whose peak was 18 to 40 MB peaks up to about 45 MB higher. c12_sort
   is 10% worse, as one collection falls where more is live.

The first two together are the "passes" column. `check` of the whole compiler
does not move: 47.94 G instructions against 47.97 G, 2.17 against 2.16 GB.

## Method and controls

Dedicated box, shared with other work, so instructions are the measure and CPU
seconds have about 20% of noise. One run a cell; `perf stat -e
instructions:u`, `GC_MARKERS=1`, `/usr/bin/time` (`meas.sh.txt`). Allocated bytes are
`GC_get_total_bytes` at exit, from a runtime with a destructor that prints it.
Both arms are each tree's own `./medaka build`. The first 26 programs are
machine-local (rewritten on inputs that run for one to three seconds); the 14
`cNN_` programs and their OCaml ports are in `programs/`. 08_schema is not like
for like: its OCaml port uses `Str`. Output is byte-identical in the three arms,
apart from 21_perf, which prints times.

## Results

| Program | Minstr base | passes | passes+floor | OCaml | ratio before | ratio after | CPU s base | after | OCaml | peak MB base | after | OCaml | allocated MB base | after |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 01_ml | 13093 | 13073 | 11715 | 11007 | 1.19 | 1.06 | 2.16 | 1.57 | 1.15 | 26 | 70 | 21 | 3475 | 3473 |
| 02_sheet | 9246 | 9228 | 8615 | 7173 | 1.29 | 1.20 | 1.61 | 1.59 | 0.93 | 37 | 53 | 24 | 2728 | 2710 |
| 03_adventure | 9350 | 9423 | 9062 | 10939 | 0.85 | 0.83 | 1.77 | 1.73 | 1.01 | 67 | 85 | 56 | 2317 | 2343 |
| 04_sched | 10395 | 9001 | 8354 | 5839 | 1.78 | 1.43 | 1.80 | 1.40 | 0.67 | 26 | 61 | 29 | 2931 | 2909 |
| 05_merge | 7772 | 7769 | 7749 | 14943 | 0.52 | 0.52 | 1.55 | 1.76 | 1.44 | 531 | 531 | 189 | 1142 | 1139 |
| 06_store | 8594 | 8586 | 7978 | 8839 | 0.97 | 0.90 | 1.23 | 1.46 | 0.94 | 32 | 55 | 38 | 2416 | 2414 |
| 07_regex | 12526 | 11652 | 11653 | 7241 | 1.73 | 1.61 | 1.93 | 2.12 | 0.84 | 98 | 98 | 49 | 2895 | 2665 |
| 08_schema | 8181 | 7620 | 7030 | 4978 | 1.64 | 1.41 | 1.46 | 1.37 | 0.73 | 96 | 88 | 89 | 2185 | 2184 |
| 09_ledger | 8488 | 8261 | 8233 | 10440 | 0.81 | 0.79 | 1.35 | 1.56 | 0.95 | 143 | 144 | 94 | 2246 | 2187 |
| 10_unicode | 3686 | 3542 | 3497 | 4441 | 0.83 | 0.79 | 1.72 | 1.73 | 0.51 | 288 | 275 | 101 | 828 | 782 |
| 11_algebra | 8475 | 8389 | 6940 | 4867 | 1.74 | 1.43 | 1.19 | 1.00 | 0.52 | 18 | 49 | 18 | 2409 | 2382 |
| 12_eventstore | 5108 | 5050 | 4134 | 5154 | 0.99 | 0.80 | 2.06 | 2.24 | 1.43 | 25 | 52 | 18 | 1229 | 1190 |
| 13_cli | 10358 | 9981 | 9357 | 17411 | 0.59 | 0.54 | 1.85 | 1.96 | 1.75 | 109 | 118 | 39 | 2713 | 2713 |
| 14_graph | 4513 | 4450 | 4306 | 4229 | 1.07 | 1.02 | 0.77 | 0.94 | 0.58 | 155 | 129 | 40 | 456 | 448 |
| 15_layout | 5988 | 5967 | 4037 | 3124 | 1.92 | 1.29 | 1.56 | 1.22 | 0.45 | 38 | 63 | 42 | 1435 | 1428 |
| 16_mutable | 13386 | 6484 | 5470 | 7412 | 1.81 | 0.74 | 1.79 | 0.74 | 0.62 | 47 | 66 | 46 | 2708 | 1264 |
| 17_nested | 6144 | 6123 | 4514 | 3121 | 1.97 | 1.45 | 1.79 | 1.18 | 0.30 | 32 | 58 | 23 | 1736 | 1735 |
| 18_unit | 5938 | 5938 | 5812 | 5201 | 1.14 | 1.12 | 1.85 | 1.81 | 0.53 | 83 | 85 | 48 | 893 | 893 |
| 19_state | 4509 | 4290 | 4207 | 3641 | 1.24 | 1.16 | 0.92 | 0.85 | 0.44 | 70 | 75 | 41 | 1425 | 1324 |
| 20_effect | 12377 | 11320 | 11252 | 10422 | 1.19 | 1.08 | 2.04 | 1.76 | 0.96 | 334 | 334 | 108 | 2135 | 1896 |
| 21_perf | 7157 | 7077 | 6669 | 7211 | 0.99 | 0.92 | 1.72 | 1.63 | 0.79 | 91 | 109 | 49 | 1602 | 1591 |
| 22_calendar | 9533 | 9533 | 8391 | 4914 | 1.94 | 1.71 | 1.30 | 1.38 | 0.40 | 18 | 44 | 18 | 3374 | 3369 |
| 23_search | 7291 | 7279 | 4572 | 2406 | 3.03 | 1.90 | 1.10 | 0.79 | 0.27 | 18 | 54 | 18 | 2248 | 2242 |
| 24_huffman | 4781 | 4683 | 3739 | 2693 | 1.78 | 1.39 | 1.11 | 0.64 | 0.31 | 20 | 46 | 18 | 1013 | 1009 |
| 25_report | 9223 | 8968 | 8500 | 7363 | 1.25 | 1.15 | 1.62 | 1.55 | 0.67 | 55 | 82 | 47 | 2743 | 2676 |
| 26_lru | 8642 | 8241 | 7354 | 8212 | 1.05 | 0.90 | 1.39 | 1.38 | 0.79 | 44 | 60 | 42 | 2498 | 2370 |
| c01_word | 9007 | 8836 | 8836 | 17973 | 0.50 | 0.49 | 3.04 | 3.35 | 3.63 | 1528 | 1527 | 520 | 1712 | 1712 |
| c02_json | 10516 | 10516 | 10515 | 5201 | 2.02 | 2.02 | 3.68 | 4.36 | 0.58 | 777 | 777 | 182 | 1931 | 1931 |
| c03_csv | 1975 | 1909 | 1870 | 2597 | 0.76 | 0.72 | 0.85 | 0.83 | 0.27 | 265 | 262 | 101 | 433 | 433 |
| c04_nbody | 2706 | 2679 | 2469 | 950 | 2.85 | 2.60 | 0.31 | 0.30 | 0.08 | 18 | 38 | 18 | 1024 | 1022 |
| c05_spectral | 12342 | 6162 | 6161 | 10046 | 1.23 | 0.61 | 1.32 | 0.27 | 0.73 | 18 | 18 | 18 | 2321 | 1 |
| c06_bintree | 3401 | 3401 | 3457 | 2628 | 1.29 | 1.32 | 0.60 | 0.43 | 0.26 | 64 | 55 | 31 | 527 | 527 |
| c07_queen | 6558 | 6556 | 5955 | 4538 | 1.45 | 1.31 | 0.61 | 0.68 | 0.46 | 18 | 46 | 18 | 1950 | 1949 |
| c08_dp | 86467 | 7718 | 7805 | 7790 | 11.10 | 1.00 | 9.67 | 0.54 | 0.70 | 511 | 130 | 126 | 33505 | 123 |
| c09_dijkstra | 3269 | 3267 | 3149 | 2007 | 1.63 | 1.57 | 1.70 | 1.32 | 0.71 | 84 | 83 | 63 | 486 | 492 |
| c10_lang | 1697 | 1702 | 1629 | 3156 | 0.54 | 0.52 | 0.46 | 0.30 | 0.43 | 127 | 126 | 74 | 329 | 329 |
| c11_string | 5080 | 5079 | 5013 | 6552 | 0.78 | 0.77 | 0.99 | 1.01 | 0.54 | 229 | 248 | 103 | 595 | 595 |
| c12_sort | 6795 | 6795 | 7472 | 12527 | 0.54 | 0.60 | 5.96 | 6.07 | 4.01 | 364 | 363 | 307 | 347 | 347 |
| c13_state | 1021 | 1021 | 876 | 1687 | 0.61 | 0.52 | 0.58 | 0.28 | 0.25 | 159 | 124 | 46 | 244 | 244 |
| c14_monad | 1892 | 1891 | 1702 | 6214 | 0.30 | 0.27 | 0.66 | 0.45 | 0.81 | 145 | 145 | 169 | 524 | 523 |

03_adventure executes 0.8% more and allocates 1.1% more from the two passes; the
cause was not found.

The floor at other sizes, in Minstr (the row 0 is libgc's rule):

| MiB | 17_nested | 15_layout | 23_search | 01_ml | c06_bintrees | c12_sort |
|---:|---:|---:|---:|---:|---:|---:|
| 0 | 6098 | 5970 | 7033 | 13053 | 3401 | 6795 |
| 8 | 6159 | 5965 | 4942 | 13042 | 3648 | 6644 |
| 16 | 5112 | 4841 | 4683 | 12039 | 3384 | 6781 |
| 32 | 4501 | 4040 | 4566 | 11777 | 3457 | 7472 |
| 64 | 4146 | 3624 | 4471 | 11620 | 3286 | 7171 |

An initial heap of 4 or 8 MiB for user programs was rejected before, for
`bintrees` and `listops`; the floor does not expand the heap ahead of need. A
floor was also rejected before for the emitter, whose heap is far larger.

## What is left, by cause

- **Boxed floats in a loop with a `match` body** (c04_nbody, 2.6x): every one of
  its 1.02 GB is a boxed float or a cell that holds one. Raw float workers take only
  a single clause of variables; a loop over a list is refused. This is
  steps 2 and 3 of #5070, a design.
- **The allocator call**: `mdk_alloc_fields` is 15 to 26% of the
  instructions of 02_sheet, 04_sched, 11_algebra, 22_calendar, 23_search and
  24_huffman. It is 17 instructions a cell; OCaml bumps a pointer. Inlining it
  was tried and rejected in earlier reports.
- **Marking of a large live heap** (c02_json 28%, 07_regex 33%, c09_dijkstra 18%): the
  collector is not generational. OCaml's minor collections do not touch it.
- **Memory of small cells**: c01_words, c02_json and 05_merge peak at 2.8 to 4.3 times
  OCaml. The words of a list of strings and Boehm's size classes; a representation question.
- **A partial application of a dictionary method** passed to a sort or a heap (c09_dijkstra
  9%, `Set.fromList` 24%): `compare` of an instance with a context is applied
  to its dictionaries once and then goes through `mdk_apply_general` at each
  call. A shorter path for it in the runtime gave 1.7% on the program that
  does nothing else and was not kept.
- **Algorithm, not code**: `Set.fromList` sorts all its input, so 200,000 values
  with 113 distinct ones cost six times OCaml's insertion.

## Evidence and validation

- 3,200 programs of a generator with a Python model on the VM: 3,180 as the
  model says, 20 refused by the typechecker on both arms. A sample of 30 native and Wasm.
- 2,500 programs that are all local functions, lambdas, siblings and rebound
  names (`local-functions-generator.mdk.txt`): the base compiler's tree
  evaluator against the VM and native of the candidate, no difference; 29 on Wasm.
- The 40 programs on small inputs, base VM against candidate VM, native and
  Wasm: identical, but for 14_graph on Wasm, which overflows the JavaScript stack on
  both arms with the same output.
- Self-compile fixpoint, seed bootstrap, `diff_compiler_gc_stress.sh`,
  `diff_compiler_closure_alloc.sh`, `diff_compiler_llvm_typed*.sh`,
  `diff_wasm_emitted_size.sh`, the TMC parity test: pass.
- Compile time of one function with N local helpers in a chain: 7.5, 14.3 and 29.0 G
  instructions at N = 250, 500, 1000 (base 12.6, 25.6, 51.7). A block that
  binds N functions made the first pass quadratic, so it leaves blocks of more
  than 64 alone, and those then cost what they did.

## Limits and follow-up

The full suites were not run. The floor was measured on x86-64 Linux with the
vendored libgc only.
