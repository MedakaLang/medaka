# Float parameters and results travel unboxed in the native backend

**Status:** CLOSED RECORD.
**Date:** 2026-12-27
**Outcome:** improvement
**Sources:** baseline `cdb3da33a`; the candidate is the commit that adds this directory
**Related work:** #5070 (float unboxing is limited to single-clause `if` bodies), step 2;
[the forty programs](../2026-12-26-programs-against-ocaml.6NTbFg/REPORT.md);
[scalar representation on Core IR](DESIGN.md), the design for step 3

## Conclusion

A `Float` parameter or result of a function travels as a `double` whenever the body
computes with it, whatever the shape of the body and however many clauses it has. If the
body also needs it as a word, to store, capture or return it, its box word travels beside
it (0 for none yet), and the box is made at most once, at the first such read. "Computes
with it" means arithmetic, a comparison, a `Float` operand of the C runtime, or passing it
to such a position. The rule is a fixed point over the program's functions, in
`collectFloatWorkers` of `compiler/backend/llvm_emit.mdk`, and uses the raw workers the
fixed-width integers already had. The separate `__fw` machinery is gone.

Two smaller changes belong to it. A `Float` literal read as a word is a constant cell. A
call of `Num Float`'s arithmetic method that specialization left is the operator, as it
already was at `Int` (`numOperator` in `compiler/ir/core_opt_unfold.mdk`); without it `sum`
over an array boxed its accumulator.

The n-body program executes 29% fewer instructions and allocates 34% fewer bytes; numeric
loops over parameters run in 17% to 75% of the instructions. Nothing in the program set got worse by
0.5%, in instructions or in bytes.

## Method and controls

`perf stat -e instructions:u`, one run for each cell, `GC_MARKERS=1`, each program alone
under a 4 GB limit. Bytes are what the runtime handed out, counted by a build of the runtime
that prints it at exit. Both compilers are two-stage builds. The set is the forty
programs of the related report at its input sizes and the twenty of
`test/bench_fixtures`; [programs.tsv](programs.tsv) has all rows. The numeric loops and
their OCaml twins are in [loops](loops); OCaml is
plain `ocamlopt`, as in the related report.

Runs of one binary differ: `c14_monad` by 3%, `bf_strbuild` by 2.4%, both collector timing.
Their IR is the same under both compilers.

## Results

| Program | Instructions before | after | OCaml | Bytes before | after | OCaml |
|---|---:|---:|---:|---:|---:|---:|
| `c04_nbody` | 2,470 M | 1,742 M | 950 M | 1,072 MB | 704 MB | |
| spectral norm | 1,544 M | 877 M | 977 M | 316 MB | 2.3 MB | 628 MB |
| matrix product | 1,128 M | 507 M | 634 M | 259 MB | 3.9 MB | 259 MB |
| polynomial, a list of coefficients | 1,235 M | 493 M | 441 M | 470 MB | 45 MB | 314 MB |
| mandelbrot | 88.3 M | 66.3 M | 150 M | 7 KB | 7 KB | 138 MB |
| running mean over a list | 548 M | 548 M | 647 M | 4.8 MB | 4.8 MB | 644 MB |
| `fold` sum | 573 M | 573 M | 1,569 M | 8.0 MB | 8.0 MB | 644 MB |
| simulation step over records | 606 M | 624 M | 517 M | 192 MB | 192 MB | 384 MB |
| store only | 497 M | 493 M | 588 M | 239 MB | 232 MB | 212 MB |
| `bench_fixtures/fhelp` | 421 M | 263 M | | 7 KB | 7 KB | |
| `bench_fixtures/floatsum` | 351 M | 61 M | | 7 KB | 7 KB | |
| `bench_fixtures/taylor` | 186 M | 52 M | | 7 KB | 7 KB | |
| `bench_fixtures/mandel` | 88.3 M | 66.3 M | | 7 KB | 7 KB | |
| `14_graph` | 4,398 M | 4,298 M | | 471 MB | 471 MB | |

The simulation step is 3% slower. Its inner loop is the same; its starting record is now
a constant cell, and LLVM no longer keeps that record's fields in registers across the
first iterations' check.

Compiler cost: emitting the compiler's own IR takes 0.29% more instructions
(143.86 G, then 144.28 G), `check` of it the same (51.34 G, 51.35 G), and a whole `build`
with `clang` 0.02% to 0.17% fewer (`c04_nbody`, `c05_spectral`, `14_graph`).

## What still allocates

- `Float` fields of records and constructors, tuples, `Option`, lists and array cells hold
  a pointer to a box. This is all that `c04_nbody` still allocates for numbers.
- A closure called through its value takes and returns words, so a local function that is
  not lifted, or a function passed as a value to an unspecialized caller, boxes.
- An interface method's implementation takes words, except `Num Float`'s operators.
- A function with a tail call to a closure or to a function returning a word returns a word.

Wasm is unchanged but for the `Num Float` operators.

## Evidence and validation

- `compiler/backend/llvm_emit_float_test.mdk` (allocation, constant stack at ten million
  steps, one box at most, effects in order, special values, partial and dictionary calls),
  `float_reads_test.mdk`, and a case in `llvm_emit_fastcc_test.mdk`.
- [generator/gen.mdk](generator/gen.mdk.txt) writes float-carrying programs: mutually
  recursive functions with several clauses, records, constructors, lists, options, tuples,
  local functions, partial applications, generic `Num` functions, effects, and NaN, -0.0
  and the infinities as literals. `medaka run gen.mdk SEED COUNT [panics]` prints one file;
  `OLD=<medaka> WORK=<dir> sh camp.sh NEW OUT 1001 1125` runs the campaign.
  Seeds 3001 to 3130 gave 122 files, 3,660 programs, and 325 single programs that may
  panic, 39 of which did: old native, new native and the VM printed the same bytes, with the
  same exit code and, between the two native builds, the same standard error. For two of
  them the old compiler's build failed in LLVM (below), and new native was compared with
  the VM alone. Three more files failed in LLVM under both compilers, and six were rejected
  by the typechecker. The generator draws its programs from one family of shapes, so this
  says nothing of code that is not in it.
- Nine files, 270 programs, built for Wasm printed what the VM printed.
- `test/selfcompile_fixpoint.sh`, `test/bootstrap_from_seed.sh` and
  `test/diff_compiler_ir_scaling.sh` pass. A function of 800, 1,600 and 3,200 `let`s of
  Floats emits in 0.97, 1.67 and 3.06 G instructions.

## Limits and follow-up

- LLVM 21's `TailCallElimPass` can break a function that holds a `musttail` call and, after
  inlining, a self-call with work after it; the build then fails with "musttail call must
  precede a ret". [llvm_musttail_repro.mdk](llvm_musttail_repro.mdk.txt) has no Float and fails
  with both compilers. It hits about one generated file of thirty programs in forty. The
  old float workers had a second cause of the same message, a call marked `tail` whose result
  was then unboxed; that one is gone. Closed since by `anchorCalls` in
  `compiler/backend/llvm_text_coverage.mdk`.
- `max` and `min` of two NaNs whose sign differs can differ between the VM and native code,
  since `compareNaN` reads the sign and `clang` may fold an operation to the other NaN. The
  generator avoids them. Both compilers behave the same.
- [DESIGN.md](DESIGN.md) is the way on to raw fields, methods and Wasm.
