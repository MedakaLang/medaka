# Runtime baseline against OCaml and Haskell

**Status:** CLOSED RECORD.
**Date:** 2026-11-10
**Outcome:** inconclusive as a change (nothing was changed); a baseline and a ranked list of gaps
**Sources:** `db4b756c0a7eaed02a003cb16dfdf27a948858f3`, `./medaka` built there with `make medaka`
**Related work:** #4093 (box-throughput epic), #5034 / #5045 (late-statepoint feasibility)

## Conclusion

On sixteen small programs written the same way in Medaka, OCaml 5.3.0 and
GHC 9.6.6, Medaka's generated code is not orders of magnitude behind. Against
OCaml the geometric mean is 1.08× the instructions and 1.2–1.3× the CPU
seconds; against GHC it is 1.82× and 1.7–1.9×. Scalar code (calls, integer loops, array
loops, closures LLVM can see through) is at par or faster.

The gap is concentrated in three places:

1. **The cost of an allocation.** A short-lived cons cell costs about 75
   instructions of allocator and collector work in Medaka, against about 1.4
   out-of-line plus a three-instruction inline bump in OCaml. Allocation-heavy
   programs spend 40–80% of their instructions in allocator and collector
   symbols where OCaml spends 0–28%.
2. **Allocations the other compilers do not make.** Floats boxed across calls,
   constant constructor applications built at run time, interface-polymorphic
   code that is not specialised, list pipelines that are not fused.
3. **Requested sizes are padded.** A 24-byte cell occupies 32 bytes, a 16-byte
   one 32, a 48-byte one 64.

A callgrind profile of the compiler checking its own lexer closure shows the
same picture on real code: 48.5% of instructions in the allocator and
collector, and about 31% inside `map` insertion and lookup (those two overlap,
since map insertion allocates).

These are micro-kernels plus one compiler workload. They locate gaps; they do
not predict the speedup of any one fix.

## Method and controls

Each program exists as `mdk/<name>.mdk.txt`, `ocaml/<name>.ml` and
`haskell/<name>.hs`: the same algorithm, recursion structure, data shapes and
constants, printing one integer. [bench.py](bench.py) copies the sources to a
scratch directory, builds them, and refuses to report unless all languages
print the same integer. `hashbench` and `wordfreq_hash` have no Haskell twin
(no hash-table package is installed).

- Medaka: `medaka build` (clang 21.1.8 `-O2`, ThinLTO, Boehm 8.2.8), run with
  `GC_MARKERS=1`.
- OCaml: `ocamlopt -O3`. This compiler is not built with flambda, so `-O3` is
  ignored and there is no cross-function inlining or functor specialisation.
- Haskell: `ghc -O2`, strict constructor fields, no pragmas, run with
  `+RTS -V0` (tick timer off, for repeatable instruction counts).

Measured per program and language: instructions under
`valgrind --tool=callgrind` (3.24, deterministic); the share of those in
runtime allocator and collector symbols (name patterns in `bench.py`; the
inline allocation fast path is not counted for OCaml or GHC, and Medaka's
`mdk_alloc` is out of line and is counted); bytes allocated as each runtime
reports them (`allocBytes ()`, `OCAMLRUNPARAM=v=0x400`, `+RTS -s`); CPU seconds
(user + sys) and peak RSS, minimum of five native runs on a shared box. The
instruction counts are the primary metric; CPU seconds are noisy. Medaka's
byte count is the collector's, after size rounding. `startup` measures the
process floor, which is subtracted from the instruction table.

Reproduce from the repository root with an empty scratch directory:

```sh
python3 archive/perf/2026-11-10-ocaml-haskell-baseline.1uUYEL/bench.py \
  --root "$PWD" --work /var/tmp/medaka-scratch/baseline-replay
python3 archive/perf/2026-11-10-ocaml-haskell-baseline.1uUYEL/tables.py
```

The compiler profile is one run of
`GC_MARKERS=1 valgrind --tool=callgrind ./medaka check compiler/frontend/lexer.mdk`
(4.24 B instructions), bucketed by symbol name.

## Results

Instructions executed, millions, start-up floor subtracted
(floors: Medaka 836,955; OCaml 416,751; Haskell 624,134):

| Program | Medaka | OCaml | Haskell | Medaka / OCaml | Medaka / Haskell |
|---|---:|---:|---:|---:|---:|
| bintrees | 1950.6 | 1903.3 | 393.2 | 1.02× | 4.96× |
| closures | 480.0 | 2014.0 | 300.0 | 0.24× | 1.60× |
| collatz | 1631.2 | 2693.3 | 2079.3 | 0.61× | 0.78× |
| exprsimp | 1704.9 | 892.6 | 850.8 | 1.91× | 2.00× |
| fib | 1960.6 | 1644.4 | 1770.9 | 1.19× | 1.11× |
| hashbench | 176.1 | 258.4 | — | 0.68× | — |
| listops | 718.8 | 1933.5 | 30.0 | 0.37× | 23.96× |
| listsum | 2070.2 | 452.7 | 804.5 | 4.57× | 2.57× |
| mandel | 3509.9 | 597.5 | 1928.2 | 5.87× | 1.82× |
| mapbench | 860.5 | 808.3 | 764.9 | 1.06× | 1.12× |
| nqueens | 1093.0 | 884.9 | 1611.9 | 1.24× | 0.68× |
| sieve | 208.5 | 542.6 | 822.1 | 0.38× | 0.25× |
| typeclass | 1954.8 | 1450.5 | 255.0 | 1.35× | 7.67× |
| wordfreq | 1093.1 | 971.1 | 1020.1 | 1.13× | 1.07× |
| wordfreq_hash | 404.5 | 696.8 | — | 0.58× | — |

CPU seconds (minimum of five, from the run filed in `results.json`):

| Program | Medaka | OCaml | Haskell | Medaka / OCaml | Medaka / Haskell |
|---|---:|---:|---:|---:|---:|
| bintrees | 0.225 | 0.151 | 0.041 | 1.49× | 5.52× |
| closures | 0.131 | 0.157 | 0.113 | 0.84× | 1.17× |
| collatz | 0.247 | 0.309 | 0.267 | 0.80× | 0.93× |
| exprsimp | 0.278 | 0.211 | 0.238 | 1.32× | 1.17× |
| fib | 0.176 | 0.180 | 0.147 | 0.98× | 1.20× |
| hashbench | 0.051 | 0.057 | — | 0.90× | — |
| listops | 0.160 | 0.159 | 0.003 | 1.01× | 57.29× |
| listsum | 0.165 | 0.043 | 0.052 | 3.85× | 3.15× |
| mandel | 0.254 | 0.106 | 0.240 | 2.40× | 1.06× |
| mapbench | 0.214 | 0.189 | 0.300 | 1.13× | 0.71× |
| nqueens | 0.120 | 0.125 | 0.139 | 0.96× | 0.87× |
| sieve | 0.092 | 0.107 | 0.049 | 0.86× | 1.87× |
| typeclass | 0.126 | 0.083 | 0.067 | 1.51× | 1.89× |
| wordfreq | 0.142 | 0.106 | 0.136 | 1.34× | 1.05× |
| wordfreq_hash | 0.057 | 0.057 | — | 1.00× | — |

The suite was run three times. Instruction counts agreed to within 0.01%.
CPU seconds for a single program moved by up to 30% between runs (the
programs run for 0.05–0.3 s on a shared box); the geometric mean against
OCaml was 1.22×, 1.29× and 1.27×, and against GHC 1.73×, 1.78× and 1.88×.

Bytes allocated (MB) and share of instructions in allocator/collector symbols:

| Program | Medaka MB | OCaml MB | Haskell MB | Medaka % | OCaml % | Haskell % |
|---|---:|---:|---:|---:|---:|---:|
| bintrees | 419.4 | 157.3 | 0.1 | 48 | 46 | 0 |
| closures | 0.0 | 2400.0 | 0.1 | 0 | 0 | 0 |
| exprsimp | 314.7 | 181.5 | 265.4 | 41 | 10 | 4 |
| hashbench | 33.6 | 11.8 | — | 60 | 19 | — |
| listops | 160.0 | 120.0 | 0.1 | 81 | 52 | 1 |
| listsum | 640.6 | 480.5 | 800.9 | 72 | 6 | 4 |
| mandel | 1125.5 | 551.3 | 1924.6 | 81 | 0 | 2 |
| mapbench | 206.9 | 156.9 | 161.7 | 49 | 28 | 53 |
| nqueens | 27.4 | 20.5 | 33.8 | 5 | 0 | 0 |
| sieve | 80.0 | 80.0 | 1.3 | 0 | 46 | 0 |
| typeclass | 320.0 | 240.0 | 0.1 | 36 | 0 | 0 |
| wordfreq | 213.1 | 138.8 | 312.7 | 59 | 27 | 35 |
| wordfreq_hash | 81.1 | 24.0 | — | 51 | 27 | — |

`collatz` and `fib` allocate nothing in any language. Peak RSS is 14 MiB for
every language on most programs; the exceptions are in
[results.json](results.json).

What each gap is, read from the emitted LLVM, OCaml's assembly and GHC's Core:

| Program | What the faster compiler does that Medaka does not |
|---|---|
| listsum | OCaml allocates a cons cell with `sub r15, 24; cmp; jb` inline. Medaka calls `mdk_alloc` (out of line, 23% of the run), which calls `GC_end_stubborn_change` (a no-op here, 4.8%); the collector's marking, block management and free-list rebuilding are the other 44%. 75 instructions of memory management per cell against about 5. |
| mandel | Every float that crosses a call is a 16-byte heap box, two per inner iteration. Float boxes are pointer-free, so they take `GC_malloc_atomic`, which bypasses the inline free lists: `GC_malloc_kind` alone is 45% of the run, about 81 instructions per box. OCaml boxes the same floats but with the inline bump. |
| typeclass | GHC specialises `run` at `Int` and at `V2`, inlines the methods and unboxes `V2`: no allocation, no indirect call. Medaka passes a dictionary, loads the slot, checks the closure arity and calls indirectly, and allocates two `V2` cells per step. The dictionary is a compile-time constant at both call sites. |
| bintrees | GHC shares the two identical `make (d - 1)` calls (common-subexpression elimination on a pure call), so a tree is 17 cells. OCaml and GHC also build `Node Leaf Leaf` once, statically; Medaka allocates it each time, which is half of all its cells here. |
| exprsimp | Medaka allocates 73% more bytes than OCaml for the same trees (size padding, plus constants such as `Num 0` that OCaml builds statically), and spends 41% in memory management against 10%. The match itself is also longer: in `bintrees.check`, about 13 instructions to discriminate the constructor against OCaml's two, plus a not-exhaustive trap arm on an exhaustive match. |
| listops | GHC fuses `map`, `filter` and `fold` over the range into one loop with no list. Medaka is already 2.7× ahead of OCaml here. |
| fib, nqueens | Small and not a priority. In `fib` LLVM proves two of the three overflow checks away and one `jo` remains; the rest of the 1.19× is the C calling convention's callee-saved pushes (about 20 instructions per call against OCaml's 16). |

Map against hash table, in Medaka, on the same workload:

| Workload | `map` | `hash_map` | Change |
|---|---:|---:|---:|
| 200k Int inserts, 200k lookups, fold (instructions, M) | 860.5 | 176.1 | −79.5% |
| same (bytes allocated, MB) | 206.9 | 33.6 | −83.8% |
| same (CPU seconds) | 0.214 | 0.051 | −76.1% |
| 200k String words counted (instructions, M) | 1093.1 | 404.5 | −63.0% |
| same (bytes allocated, MB) | 213.1 | 81.1 | −61.9% |

Medaka's `map` costs about the same as OCaml's `Map` (1.06×) and Haskell's
`Data.Map.Strict` (1.12×): the implementation is not the problem, the choice
of structure is.

The compiler checking its lexer closure (4.24 B instructions, self cost):

| Bucket | Share |
|---|---:|
| Collector (mark, sweep, reclaim, block management) | 32.8% |
| Allocator (`mdk_alloc` 10.8%, `GC_end_stubborn_change` 2.3%, `GC_malloc_kind` 1.3%, rest) | 15.7% |
| `map.*` (insert, lookup, rebalance) | 12.9% |
| `memcmp` (almost all String key comparison) | 3.9% |
| Other Medaka code | 31.1% |
| C runtime and libc | 3.6% |

Inclusive of what they call, `map` insertion is 24% of the run and lookup 7%.
The largest callers of insertion are `exhaust.buildOracle` (4.7%),
`tc_scope.nameableIfaceMethodSet` (3.2%), `resolve.importNamesIn` (1.5%) and
`tc_module.checkBodyImpl` (1.3%). Collections that happen to trigger inside a
map insertion are charged to it, so the inclusive figures overstate the map's
own share somewhat.

## Evidence and validation

All sixteen programs print the same integer in every language that has a twin,
natively and under callgrind; `bench.py` exits non-zero otherwise.
[results.json](results.json) holds every number above plus the twelve hottest
functions per run. Known values were checked by hand: 664,579 primes below
10,000,000; 14,200 solutions to twelve queens; `fib 38 = 39088169`.

The compiler profile and the dumped LLVM, OCaml assembly and GHC Core are
machine-local, under
`/var/tmp/medaka-scratch/claude-0/-root-medaka/4fa52b33-8a47-4534-8da6-3ac85e63b2c7/scratchpad/`
(`check_lexer.callgrind.out`, `ir/`, `code/`); they are regenerated by
`medaka build --keep-ir`, `ocamlopt -S` and `ghc -ddump-simpl`.

## Limits and follow-up

- Micro-kernels exaggerate whichever mechanism they isolate. `listsum` is a
  worst case for a free-list allocator: nothing survives.
- Two GHC results are single-optimisation wins (`listops` fusion, `bintrees`
  sharing) and say nothing about allocation cost.
- GHC's `mandel` allocates 1.9 GB, which was not investigated; treat its row as
  unexplained.
- OCaml without flambda is the weaker OCaml configuration.
- The allocator/collector share uses symbol-name patterns; a function missing
  from a pattern is counted as mutator.
- The compiler profile is the lexer closure only (4.2 B instructions). A full
  check is about 149 B and retains far more, so the collector share there is
  larger (see the 2026-11-09 allocation entry in `compiler/PERF-RESULTS.md`).
- The allocation-path findings were followed up on the compiler in
  [../2026-11-10-alloc-hit-path.xBsMrm/REPORT.md](../2026-11-10-alloc-hit-path.xBsMrm/REPORT.md).
  Compile speed by phase is in
  [../2026-11-10-compiler-phase-throughput.XInsuL/REPORT.md](../2026-11-10-compiler-phase-throughput.XInsuL/REPORT.md).
- Not measured: what interning names, sharing the per-module tables, or any of
  the optimisations in the table above would save on the compiler. Each needs
  its own two-arm measurement.
- The compiler profile predates #5036 (reuse of exhaustiveness witness
  buckets), which touches `frontend/exhaust.mdk`; the `buildOracle` share may
  have moved since.
