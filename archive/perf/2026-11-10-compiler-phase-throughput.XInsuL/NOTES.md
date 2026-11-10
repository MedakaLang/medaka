# Compiler phase throughput: Medaka vs ocamlopt vs GHC — measurement notes

Raw numbers: [results.json](results.json). Generator: [gen.py](gen.py). Harness:
[bench.py](bench.py). This file is method, commands and caveats; it is not the
narrative report.

## What was measured

- **Source:** Medaka `db4b756c0` (`medaka 0.1.0-preview (db4b756c0, built 2026-11-10)`),
  the worktree's own `./medaka`, confirmed fresh with `MEDAKA_STRICT=1 ./medaka --version`.
- **Toolchains:** ocamlopt 5.3.0 (no flambda), GHC 9.6.6, clang/LLD 21.1.8,
  rustc 1.85.1, Valgrind 3.24.0, perf 6.12. Debian 13 x86-64, 12 cores, shared box.
- **Input:** one generated program, emitted in each language by `gen.py`. A
  *unit* is about 55 Medaka lines: a four-constructor ADT, a record, an
  interface impl (Haskell: class instance; OCaml: an explicit dictionary
  record), multi-clause and `match` pattern matching, closures and higher-order
  calls, string building, let chains and list code. Four structural variants,
  every constant derived from the unit index, each unit's `run` calls the
  previous one, so nothing is dead code. All three programs print the same
  number at every size (checked; `program_output` in the raw data).

| tag | units | Medaka lines | OCaml lines | Haskell lines |
|---|---:|---:|---:|---:|
| floor | 1 | 87 | 71 | 89 |
| 2k | 34 | 1,910 | 1,630 | 1,912 |
| 10k | 170 | 9,424 | 8,056 | 9,426 |
| 40k | 680 | 37,601 | 32,153 | 37,603 |
| mfloor | 2 modules x 1 | 155 | 117 | 156 |
| multi | 20 modules x 17 (+ shared `common`, entry) | 18,901 | 16,087 | 18,920 |

The OCaml file is about 15% shorter for the same program (no signatures, no
impl block). Lines per second therefore uses each compiler's own line count;
the cross-compiler **ratios** below are net CPU seconds for the same units.

## Commands

Everything Medaka runs with `GC_MARKERS=1` and `MEDAKA_PERF=1`; every command
is run under `nice`. CPU is user+sys of the waited-for process tree (`wait4`
rusage), min of 3; peak RSS is the largest process in that tree.

| what | command |
|---|---|
| Medaka front end | `medaka check prog.mdk` |
| Medaka build | `medaka build prog.mdk -o out` (default: clang `-O2`, ThinLTO, LLD) |
| Medaka build split | same, with `CC` and `MEDAKA_EMITTER` pointed at rusage shims, `MEDAKA_CACHE_DIR` in scratch, one warm-up build first |
| Medaka stages, single file | `test/bin/profile_main stdlib/runtime.mdk stdlib/core.mdk prog.mdk` |
| Medaka stages, modules | `test/bin/profile_modules_main stdlib/runtime.mdk stdlib/core.mdk entry.mdk <dir>` |
| Medaka stage Ir | `valgrind --tool=callgrind --cache-sim=no --branch-sim=no` on the stage profiler with `GC_INITIAL_HEAP_SIZE=2147483648`, then `callgrind_annotate --inclusive=yes --threshold=100`, read at each stage's entry symbol |
| OCaml | `ocamlopt.opt -dprofile -I <dir> <files> -o prog`; front end only: `ocamlopt.opt -stop-after typing` |
| GHC | `ghc -O0\|-O2 -fforce-recomp -ddump-timings -i<dir> -outputdir <dir> Main.hs -o prog`; front end only: `ghc -fno-code` |
| instructions | `perf stat -x, -e instructions:u -- <command>` (user-space, follows children), one run |
| Rust (optional) | `rustc prog.rs` and `rustc -O prog.rs` |

`profile_main` and `profile_modules_main` are the tree's existing per-stage
drivers (`compiler/entries/`), and the callgrind read is the method of
`test/diff_compiler_stage_ir_scaling.sh`. Both oracles were built for this
measurement with `FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one <name>`;
they are non-LTO builds (`MEDAKA_NO_LTO=1` is that script's setting for them).

"Net of floor" means the cost at a size minus the cost on the one-unit floor
program: the marginal cost of the generated code, with process start-up, the
prelude and library interfaces subtracted. Lines per second is net lines over
net seconds.

## Results at the 10k size (net of floor)

| pipeline segment | Medaka | ocamlopt | GHC -O0 | GHC -O2 |
|---|---:|---:|---:|---:|
| lex + parse | 0.213 s; 43.8k l/s | 0.053 s; 151k l/s | 0.380 s; 24.6k l/s | 0.363 s; 25.7k l/s |
| names + types | 1.634 s; 5.7k l/s | 0.230 s; 34.7k l/s | 0.999 s; 9.3k l/s | 1.013 s; 9.2k l/s |
| middle, to backend IR | 0.316 s; 29.5k l/s | 0.059 s; 135k l/s | 1.332 s; 7.0k l/s | 16.82 s; 555 l/s |
| native code, link included | 10.99 s; 850 l/s | 0.474 s; 16.8k l/s | 3.454 s; 2.7k l/s | 5.802 s; 1.6k l/s |
| **front end only, whole process** | 1.306 s; 7.2k l/s | 0.301 s; 26.5k l/s | 1.524 s; 6.1k l/s | same |
| **whole build** | 12.24 s; 762 l/s | 0.827 s; 9.7k l/s | 6.176 s; 1.5k l/s | 24.03 s; 388 l/s |

What each cell is made of:

- **Medaka** — lex + parse: `parse` stage. Names + types: `exhaust-guards` +
  `desugar` + `resolve` + `typecheck` (0.021 + 0.060 + 0.055 + 1.498 s). Middle:
  `dce` + `lower` (0.034 + 0.282 s). Native code: `emit` (LLVM text, 1.941 s) +
  clang (9.047 s; optimisation, codegen and the ThinLTO link are one clang
  invocation and cannot be separated here). Front end only: `medaka check`.
  Whole build: `medaka build`.
- **ocamlopt** — `parsing`; `typing`; `transl`; `generate` + `assemble` +
  `c-linker`.
- **GHC** — `Parser`; `Renamer/typechecker`; `Desugar` + every Core-to-Core
  pass + `CoreTidy` + `CorePrep` + `CoreToStg`; `CodeGen` + assembler/linker.

Medaka's stage rows, 10k, net of floor: lex 0.051 s (inferred, see below),
parse 0.213, exhaust-guards 0.021, desugar 0.060, resolve 0.055, typecheck
1.498, elaborate 1.584, dce 0.034, lower 0.282, emit 1.941, clang 9.047. On
the **build** path the typed front end is `elaborate` (inference plus
dictionary elaboration, 1.584 s), not `typecheck`: the `medaka build` driver
itself does not typecheck (its own CPU is 0.17–0.27 s at every size, by
difference), and the emitter process runs parse → desugar → resolve →
elaborate → dce → lower → emit. Emitter process: 3.504 s net; clang: 9.047 s
net; so clang is 74% of a 10k-line build's CPU and the emitter 29% (they sum
to slightly more than the unwrapped total because they come from a separate
wrapped run).

### Same-program CPU ratios (Medaka net seconds / other compiler's)

| segment | size | vs ocamlopt | vs GHC -O0 | vs GHC -O2 |
|---|---|---:|---:|---:|
| lex + parse | 2k / 10k / 40k | 2.7 / 4.0 / 5.0 | 0.41 / 0.56 / 0.74 | 0.38 / 0.59 / 0.74 |
| names + types | 2k / 10k / 40k | 4.5 / 7.1 / 14.9 | 1.19 / 1.64 / 2.45 | 1.19 / 1.61 / 2.74 |
| middle | 2k / 10k / 40k | 5.1 / 5.4 / 7.1 | 0.26 / 0.24 / 0.26 | 0.02 / 0.02 / 0.02 |
| native code + link | 2k / 10k / 40k | 20.6 / 23.2 / 22.1 | 3.6 / 3.2 / 2.5 | 1.9 / 1.9 / 0.94 |
| front end only | 2k / 10k / 40k / multi | 2.5 / 4.3 / 8.3 / 4.0 | 0.39 / 0.86 / 1.57 / 0.94 | same |
| whole build | 2k / 10k / 40k / multi | 14.2 / 14.8 / 16.8 / 15.0 | 2.3 / 2.0 / 1.9 / 2.5 | 0.57 / 0.51 / 0.44 / 0.69 |

A ratio above 1 means Medaka spends more CPU. Nothing is two orders of
magnitude off. One segment is one order off against one compiler: native code
generation against ocamlopt (about 22x at every size), and that segment is
82% clang at 10k. Against GHC, Medaka's front end is level at 10k and its
whole build sits between `-O0` and `-O2`.

Instruction counts (perf, user space, whole tree; not affected by box load)
tell the same story with smaller factors: at 10k the Medaka front end runs
2.5x ocamlopt's instructions per line but 4.3x its CPU time.

| net instructions per source line | 2k | 10k | 40k | multi |
|---|---:|---:|---:|---:|
| Medaka `check` | 0.37 M | 0.58 M | 0.92 M | 0.50 M |
| ocamlopt `-stop-after typing` | 0.22 M | 0.23 M | 0.25 M | 0.24 M |
| Medaka `build` | 5.98 M | 6.31 M | 6.66 M | 6.25 M |
| ocamlopt build | 0.72 M | 0.75 M | 0.77 M | 0.74 M |
| GHC -O0 build | 2.25 M | 2.44 M | 2.83 M | 2.05 M |
| GHC -O2 build | 8.28 M | 9.60 M | 14.2 M | 6.62 M |

(GHC `-fno-code` instruction counts are in the raw data; a per-line net figure
was not derived for it.)

## Scaling: which Medaka phases are not linear

Log-log slope of net cost against net lines, single file:

| Medaka phase | time, 2k→10k | time, 10k→40k | Ir, 2k→10k (heap pinned) |
|---|---:|---:|---:|
| parse | 1.21 | 1.14 | 1.00 (lex 1.00) |
| desugar | 1.50 | 1.31 | 1.00 |
| resolve | 1.47 | 1.36 | 1.07 |
| typecheck | 1.32 | **1.62** | 1.15 |
| elaborate | 1.23 | **1.62** | 1.14 |
| dce | 1.29 | **1.64** | **1.61** |
| lower | 1.03 | 1.04 | 0.99 |
| emit | 1.11 | 1.13 | 1.00 |
| clang | 1.06 | 1.08 | — |
| `check` (verb) | 1.43 | 1.52 | — |
| emitter process | 1.22 | 1.46 | — |
| `build` (verb) | 1.04 | 1.18 | — |

For comparison: ocamlopt typing 1.06 / 1.07, whole build 1.01 / 1.09; GHC
Renamer/typechecker 1.14 / 1.31 (-O0), `-fno-code` 0.95 / 1.08, whole `-O2`
build 1.11 / 1.28.

- **By instruction count** (deterministic; Boehm heap pinned at 2 GiB so few
  collections run) every Medaka stage is linear except `dce` (1.61) and,
  mildly, `typecheck`/`elaborate` (1.15) and `lint` (1.20). `dce` is small in
  absolute terms (0.34 s at 40k).
- **By time** (default heap), typecheck and elaborate are clearly superlinear
  and get worse with size. Their allocation is also superlinear: typecheck
  allocates 206 → 840 → 4,525 MB at 2k / 10k / 40k (floor 80 MB), a slope of
  1.10 then 1.27 net of floor. The gap between the 1.15 Ir slope and the 1.3–1.6
  time slope is attributed to collection cost growing with the live heap.
  That attribution is an **inference**: Ir was not measured at 40k and was
  measured with the heap pinned, so the collector's own share at default heap
  was not observed directly.
- The superlinearity is in **module size, not program size**. The 20-module
  program (18.9k lines) typechecks at 8.9k lines/s and checks at 7.8k lines/s;
  the 37.6k-line single file typechecks at 2.6k lines/s and checks at 3.5k.

Collector share of the stage profiler's instructions, same callgrind runs
(heap pinned): `GC_*` self Ir is 16.5% (floor), 16.8% (2k), 17.8% (10k), 18.4%
(multi); the runtime's `mdk_alloc*` entry points are a further 18.6% at 10k.
The stage profiler is a non-LTO build, so `mdk_alloc` is not inlined there as
it is in the shipped binary.

## Peak RSS (KiB)

| | 2k | 10k | 40k | multi |
|---|---:|---:|---:|---:|
| Medaka `check` | 150,524 | 177,752 | 626,588 | 248,632 |
| Medaka emitter process (inside `build`) | 180,040 | 608,316 | 2,055,272 | 1,002,792 |
| clang + LLD (inside `build`) | 106,896 | 154,964 | 344,964 | 227,080 |
| ocamlopt build | 38,204 | 110,288 | 396,140 | 57,124 |
| ocamlopt `-stop-after typing` | 30,896 | 74,300 | 256,508 | 39,896 |
| GHC -O0 | 217,428 | 415,892 | 1,205,544 | 242,860 |
| GHC -O2 | 237,116 | 457,068 | 2,601,132 | 280,576 |
| GHC `-fno-code` | 204,276 | 386,624 | 821,924 | 216,896 |

Floors: Medaka check 42,508, emitter 55,016; ocamlopt 20,692; GHC 158,572.
Net of floor, the Medaka emitter holds about 55 KiB per source line at
10k–40k; ocamlopt about 12; GHC -O0 about 28. (The stage profiler's own RSS, 4.9 GiB at 40k, is
not a production number: it runs fmt and lint too and keeps every stage's
output alive.)

## Real code

Medaka on its own compiler (`compiler/driver/medaka_cli.mdk`), `GC_MARKERS=1`:

| | CPU-s | peak RSS | lines | lines/s |
|---|---:|---:|---:|---:|
| `medaka check` (min of 2) | 39.59 | 2.13 GiB | 291,095 opened | 7.4k |
| stage profiler total (min of 2) | 40.96 | 1.12 GiB | 268,905 | 6.6k |
| — load (lex + parse) | 5.24 | | | 51.3k |
| — desugar | 0.66 | | | 405k |
| — resolve | 3.93 | | | 68.5k |
| — typecheck | 31.12 | | | 8.6k |
| `medaka build`, emitter process (1 run) | 73.84 | 6.49 GiB | 268,905 assumed | 3.6k |
| `medaka build`, clang + LLD (1 run) | 159.39 | 0.85 GiB | 268,905 assumed | 1.7k |
| `medaka build`, total (1 run) | 233.78 | | 268,905 assumed | 1.15k |

`medaka check` executed 155.9 G user instructions. The stage profiler loaded
310 modules (55,731 declarations); its 268,905 lines are the 286 compiler and
26 stdlib sources it opened under `strace`. `medaka check` opened 370 compiler
and 47 stdlib sources. Real lines include comments and blank lines, which the
generated program has almost none of.

Real typecheck (8.6k lines/s) agrees with the generated multi-module program
(8.9k lines/s), and real `check` (6.8k on the profiler's line count, 7.4k on
files opened) with generated multi `check` (7.8k). Real clang throughput (1.7k lines/s) is higher than generated (0.9–1.0k).

ocamlopt on the 61 stdlib `.ml` files it ships with that compile standalone
(19,142 lines; one `ocamlopt.opt -c -w -a` process per file, single run):
2.40 CPU-s in total, 8.0k lines/s including 61 process start-ups; the
`typing` rows sum to 0.568 s, 33.7k lines/s — the same as the generated
program's 34.7k. Five files did not compile standalone and are excluded
(`camlinternalFormatBasics`, `camlinternalMod`, `ephemeron`, `printexc`,
`semaphore`).

## Rust reference (optional, whole pipeline only)

Not a twin: the Rust program uses `Vec` and slices where the others use cons
lists, and is 85 lines per unit. rustc codegen is multi-threaded, so CPU
exceeds wall. Per-phase timing needs nightly `-Z time-passes`; not available.

| | 2k (34 units) | 10k (170) | 40k (680) |
|---|---:|---:|---:|
| `rustc` (debug) net CPU-s; own lines/s | 1.10; 2.5k | 6.54; 2.2k | 31.07; 1.9k |
| `rustc -O` net CPU-s; own lines/s | 6.72; 417 | 39.0; 368 | 258.6; 223 |
| Medaka build CPU / rustc debug CPU, same units | 2.0 | 1.9 | 2.0 |
| Medaka build CPU / rustc -O CPU, same units | 0.33 | 0.31 | 0.24 |

## What is inferred or by difference, not directly measured

- **Medaka lex time.** Lexing runs inside the `parse` timer. The 0.051 s
  (181k lines/s) at 10k is the parse time times lexing's share of parse Ir
  (24%, from callgrind at the `tokenize` entry symbol).
- **Medaka clang vs link.** One clang invocation optimises, generates code and
  links (ThinLTO defers codegen to the link). Not separated.
- **Medaka driver CPU** (0.17–0.39 s) is the tree total minus emitter minus
  clang minus the shims' own start-up cost.
- **GHC assembler + linker** is whole-tree CPU minus the sum of GHC's own
  `-ddump-timings` rows (those are the GHC process's CPU clock and do not see
  `as`/`ld`). It also absorbs start-up and anything GHC does not time.
- **GC as the cause of the time-vs-Ir slope gap** in typecheck/elaborate (see
  Scaling).
- **Real-code build lines.** The build's own source closure was not listed;
  the stage profiler's 268,905 lines are assumed.
- **`medaka check` real-code lines** are files opened, which is not proof they
  were typechecked.
- **Net-of-floor rows near the timer resolution.** ocamlopt `-dprofile` prints
  milliseconds; its 2k rows and every `link` row are a few ms and their
  lines/s figures are not meaningful. In the multi-module OCaml run, sub-phase
  rows under 1 ms per file print as `------` and count as zero.

## Not measured

- Per-stage Ir at 40k. The stage profiler needs 4.9 GiB and 49 CPU-s natively
  at that size; under callgrind that is roughly 40 minutes and well over that
  memory on a shared box. Ir slopes are 2k→10k only.
- Backend stages (`lower`, `emit`) for the multi-module program:
  `profile_modules_main` stops after typecheck. The multi build is split only
  into emitter process and clang.
- GHC and ocamlopt under callgrind. Their instruction counts are from `perf
  stat` for whole processes; their per-phase numbers are their own timers
  (CPU-time based) only.
- Wasm backend, `medaka run`, incremental or cached builds, and anything on
  macOS.

## Caveats

- **Shared box.** Up to four measurement jobs ran at once beside other
  sessions' builds. CPU seconds are min of 3 and still noisy at the level of
  10–15% (the wrapped 40k build read 68.8 CPU-s against 64.3 unwrapped).
  Instruction counts (perf, callgrind) are the load-independent numbers. The
  real-code build is a single run.
- **Different back ends.** ocamlopt and GHC use their own code generators and
  call only an assembler and linker. Medaka emits LLVM text and pays clang
  `-O2` with ThinLTO. ocamlopt here has no flambda, so it does little
  optimisation; GHC `-O2` is the closer match for optimisation effort and is
  2x slower than Medaka on the same program.
- **`medaka check` vs the `typecheck` stage.** `check` uses the prelude's
  interface; the stage profiler re-parses and re-checks `runtime.mdk` and
  `core.mdk` on every run (the floor subtracts that) and is a non-LTO binary.
  At 40k the stage reads 14.4 s where the whole `check` verb reads 10.8 s.
- **One interface, many impls.** Every unit adds one impl of the same
  interface (680 at 40k). Real code has that shape for derived classes, but a
  phase that scans impls linearly would look worse here than on a program
  with many small interfaces.
- **Every build recompiles `runtime/medaka_process.c`.** The shim log shows a
  `clang -c runtime/medaka_process.c` in each `medaka build`, after the cached
  runtime object. It is in the clang floor, so it does not move the net rows.
- Rust lines per unit differ, so its lines/s is not comparable with the
  others; use the same-units ratio.

## Reproduce

```sh
FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one profile_main
FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one profile_modules_main
PHASES_SCRATCH=/var/tmp/medaka-scratch/phase-throughput \
  python3 archive/perf/2026-11-10-compiler-phase-throughput.XInsuL/bench.py all
python3 archive/perf/2026-11-10-compiler-phase-throughput.XInsuL/bench.py table
```

`all` is serial and takes roughly an hour, most of it GHC `-O2`, `rustc -O`
and the two full compiler builds in `real`. The recorded run instead used
`bench.py seq …` in up to four concurrent batches. The scratch directory used
for the recorded run was machine-local
(`/var/tmp/medaka-scratch/claude-0/…/scratchpad/phases`) and is not a durable
input; `gen.py` regenerates every source.
