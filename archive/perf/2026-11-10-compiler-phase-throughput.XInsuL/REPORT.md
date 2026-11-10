# Compile speed by phase, against ocamlopt and GHC

**Status:** CLOSED RECORD.
**Date:** 2026-11-10
**Outcome:** inconclusive as a change (nothing was changed); a baseline
**Sources:** `db4b756c0a7eaed02a003cb16dfdf27a948858f3`, `./medaka` built there with `make medaka`
**Related work:** #4093 (box-throughput epic); the runtime baseline in [../2026-11-10-ocaml-haskell-baseline.1uUYEL/REPORT.md](../2026-11-10-ocaml-haskell-baseline.1uUYEL/REPORT.md)

## Conclusion

On one generated program emitted identically in Medaka, OCaml and Haskell, no
phase of the Medaka compiler is two orders of magnitude slower than its
counterpart. One is one order slower: native code generation costs about 22
times ocamlopt's CPU at every size, and 82% of that segment is clang at `-O2`
with ThinLTO. A whole Medaka build takes 15 times ocamlopt's CPU, twice
GHC `-O0`'s, and half of GHC `-O2`'s.

The front end (`medaka check`) is level with GHC and four times ocamlopt at
10,000 lines, and it gets worse as a single module grows: typecheck runs at
8,900 lines per CPU second across 20 modules of about 950 lines and at 2,600 in
one 37,600-line file.

Building the compiler itself is 234 CPU seconds, 159 of them clang, with the
emitter process peaking at 6.5 GiB.

These are throughput baselines on a generated program plus one real workload.
CPU seconds were taken on a shared, busy box and are good to 10–15%.

## Method and controls

[gen.py](gen.py) emits the same program in the three languages: a unit of
about 55 Medaka lines (a four-constructor data type, a record, an interface
impl, multi-clause and `match` pattern matching, closures, string building,
let chains, list code), repeated with constants derived from the unit index
and each unit calling the previous one. Sizes are about 2,000, 10,000 and
37,600 lines in one file, and 18,900 lines in 20 modules. All three programs
print the same number at every size.

[bench.py](bench.py) measures each compiler per phase: Medaka through the
tree's stage profilers (`profile_main`, `profile_modules_main`) and through
`medaka check` and `medaka build` with clang and the emitter behind
resource-usage shims; ocamlopt 5.3.0 (no flambda) through `-dprofile`;
GHC 9.6.6 through `-ddump-timings` at `-O0` and `-O2`. CPU is user + sys of
the process tree, minimum of three, with `GC_MARKERS=1` for Medaka. Every
figure is net of a one-unit program, so process start-up and the prelude are
subtracted. Whole-process instruction counts are from
`perf stat -e instructions:u`; per-stage Medaka instruction counts are from
callgrind with the Boehm heap pinned at 2 GiB.

[NOTES.md](NOTES.md) has the exact commands, what each table cell is made of,
which figures are by difference or inferred, and what was not measured.

## Results

Medaka's net CPU seconds divided by the other compiler's, same program
(2k / 10k / 40k lines):

| Segment | vs ocamlopt | vs GHC -O0 | vs GHC -O2 |
|---|---:|---:|---:|
| Lex and parse | 2.7 / 4.0 / 5.0 | 0.41 / 0.56 / 0.74 | 0.38 / 0.59 / 0.74 |
| Names and types | 4.5 / 7.1 / 14.9 | 1.19 / 1.64 / 2.45 | 1.19 / 1.61 / 2.74 |
| Middle, to backend IR | 5.1 / 5.4 / 7.1 | 0.26 / 0.24 / 0.26 | 0.02 / 0.02 / 0.02 |
| Native code and link | 20.6 / 23.2 / 22.1 | 3.6 / 3.2 / 2.5 | 1.9 / 1.9 / 0.94 |
| Front end only | 2.5 / 4.3 / 8.3 | 0.39 / 0.86 / 1.57 | same |
| Whole build | 14.2 / 14.8 / 16.8 | 2.3 / 2.0 / 1.9 | 0.57 / 0.51 / 0.44 |

Source lines per CPU second at 10,000 lines, on each compiler's own line count:

| Segment | Medaka | ocamlopt | GHC -O0 | GHC -O2 |
|---|---:|---:|---:|---:|
| Lex and parse | 43,800 | 151,000 | 24,600 | 25,700 |
| Names and types | 5,700 | 34,700 | 9,300 | 9,200 |
| Middle, to backend IR | 29,500 | 135,000 | 7,000 | 555 |
| Native code and link | 850 | 16,800 | 2,700 | 1,600 |
| Front end only | 7,200 | 26,500 | 6,100 | 6,100 |
| Whole build | 762 | 9,700 | 1,500 | 388 |

Medaka's stages at 10,000 lines, net CPU seconds: parse 0.213, desugar 0.060,
resolve 0.055, elaborate 1.584, dead-code elimination 0.034, lower 0.282, emit
1.941, clang 9.047. Clang is 68% of that sum.

Net instructions per source line (not affected by box load):

| | 2k | 10k | 40k | 20 modules |
|---|---:|---:|---:|---:|
| Medaka `check` | 0.37 M | 0.58 M | 0.92 M | 0.50 M |
| ocamlopt, typing only | 0.22 M | 0.23 M | 0.25 M | 0.24 M |
| Medaka `build` | 5.98 M | 6.31 M | 6.66 M | 6.25 M |
| ocamlopt build | 0.72 M | 0.75 M | 0.77 M | 0.74 M |
| GHC -O0 build | 2.25 M | 2.44 M | 2.83 M | 2.05 M |
| GHC -O2 build | 8.28 M | 9.60 M | 14.2 M | 6.62 M |

Scaling of Medaka's phases, as the exponent of cost against lines:

| Phase | Time, 2k→10k | Time, 10k→40k | Instructions, 2k→10k, heap pinned |
|---|---:|---:|---:|
| parse | 1.21 | 1.14 | 1.00 |
| typecheck | 1.32 | 1.62 | 1.15 |
| elaborate | 1.23 | 1.62 | 1.14 |
| dead-code elimination | 1.29 | 1.64 | 1.61 |
| lower | 1.03 | 1.04 | 0.99 |
| emit | 1.11 | 1.13 | 1.00 |
| clang | 1.06 | 1.08 | not measured |

For comparison, ocamlopt's typing is 1.06 and 1.07. The gap between
typecheck's 1.15 by instructions and 1.3–1.6 by time is attributed to
collection cost growing with the live heap. That is an inference: the
collector's share at the default heap size was not observed.

Peak RSS at 10,000 / 37,600 lines: Medaka `check` 174 MiB / 612 MiB; the
Medaka emitter inside `build` 594 MiB / 2,007 MiB; ocamlopt 108 MiB / 387 MiB;
GHC `-O0` 406 MiB / 1,177 MiB. Net of the floor the emitter holds about
55 KiB per source line, ocamlopt about 12, GHC `-O0` about 28.

The compiler on itself (`compiler/driver/medaka_cli.mdk`, about 269,000 lines
in 310 modules):

| | CPU seconds | Peak RSS |
|---|---:|---:|
| `medaka check`, minimum of two | 39.6 | 2.13 GiB |
| stage profiler: load, lex and parse | 5.2 | |
| stage profiler: resolve | 3.9 | |
| stage profiler: typecheck | 31.1 | |
| `medaka build`, emitter process, one run | 73.8 | 6.49 GiB |
| `medaka build`, clang and the linker, one run | 159.4 | 0.85 GiB |

Real typecheck throughput (8,600 lines per second) agrees with the generated
20-module program (8,900). ocamlopt's typing on its own standard library
sources is 33,700 lines per second, against 34,700 on the generated program.

## Evidence and validation

Raw numbers: [results.json](results.json). The three generated programs print
the same output at every size, recorded there as `program_output`. The stage
profilers were built for this measurement with
`test/build_oracles.sh --build-one`; they are non-LTO builds.

## Limits and follow-up

- Different back ends: ocamlopt and GHC generate code themselves and call only
  an assembler and linker; Medaka pays clang. ocamlopt without flambda does
  little optimisation, so GHC `-O2` is the closer match for effort.
- The generated program gives every unit an impl of one interface (680 at the
  largest size), which would exaggerate any phase that scans impls linearly.
- Clang's time could not be split from the link's, since ThinLTO defers code
  generation to the link.
- Not measured: per-stage instruction counts at the largest size, the backend
  stages of the multi-module program, the Wasm backend, `medaka run`, cached
  or incremental builds, macOS.
- The real-compiler build row is a single run on a busy box.
