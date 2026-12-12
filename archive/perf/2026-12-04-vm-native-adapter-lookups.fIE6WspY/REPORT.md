# Ruling out absent native closure adapters

The VM can call an ordinary compiled closure through its public vector. Some closures also have a native adapter that can return control to the VM. The linked standard library used here has 72 exact closure entries and 38 lifted code entries. Generic Fibonacci performed 1,092,533 lookups and used the public vector every time. Gzip used 525,481 exact entries and 26 lifted entries, then fell through on another 190,085 calls. [Lookup counts](lookups.tsv) · [Instrumentation](observe.py.txt)

Each immutable table now holds a 256-bit membership filter. An unset bit rules out the key before binary search. A set bit takes the ordinary search, with exact closure identity taking precedence and lifted code still checked against the closure's vector and arity. The exact filter takes 32 bytes per prepared adapter index. The lifted filter takes another 32 bytes per registered code image.

## Execution measurements

The first comparison kept static closure placement fixed. Both lookup implementations ran in a single executable against the same objects and native library. Each fresh process selected a lookup implementation when it prepared the export index. Five shuffled pairs reduced median instructions by 11.30% on generic Fibonacci and 2.34% on gzip. Median cycles fell by 12.01% and 4.66% respectively. The full PDS corpus used 0.09% fewer instructions, the representative corpus used 0.01% fewer and typed Fibonacci changed by less than 0.01%. Each run checked its output, including the gzip payload and native PDS transcripts. These timings start with bytecode already compiled. [Raw samples](same-image.tsv)

Two separately linked executables using the production lookup reduced generic Fibonacci instructions by 10.00%. Gzip used 1.65% more instructions in that comparison. To test how much could be attributed to the lookup, sixteen additional non-PIE executables each measured both implementations with identical code and closure addresses. Across those placements generic Fibonacci used 4.33% to 11.30% fewer instructions (median 9.80%), and fewer cycles in all sixteen. Gzip used 0.03% to 0.42% fewer instructions with a median reduction of 0.33%. Its cycle counts varied in both directions. The replicated benefit is on ordinary dynamic calls that miss both adapter tables. [Separate executables](separate-executables.tsv) · [Fixed addresses](fixed-layouts.tsv) · [Placement driver](placements.py.txt)

## Installed compiler

The source implementation was `50fe47fe9fcceb33209fc83761f5337484264c40`, based on `c58ce92cf`. Both Linux x86-64 distributions contained 60 installed interfaces. The control at `3c07dbddd3fc20ce09a7034154016506e4ed6075` had identical compiler, runtime and library sources to the parent. Its CLI SHA-256 was `0a365ed24b0da44b4b033deed81cf77ba1968cfc7d38d8930b81a3cff5708bc9`. The candidate SHA-256 was `2aa34d92bb608714e274e3466efe96338980166bb913888cc20369d41cc3adf9`.

Fifteen shuffled pairs of the whole installed command on CPU 7 reduced median generic Fibonacci instructions by 20.46% and cycles by 21.01%. The elapsed median under the counter was 255 versus 211 ms. The fixed-placement comparison above attributes a median 9.80% instruction saving to the lookup itself. Dynamic gzip used 1.23% fewer instructions in the same installed runs. In a separate five-pair cohort on CPU 6 it used 1.00% fewer. Typed Fibonacci, four imports, SQL and both PDS workloads changed by at most 0.06% in instructions. Seven ordinary wall-time pairs on CPU 8 put gzip at 1.038 versus 0.999 seconds, full PDS at 10.48 versus 10.68 seconds, and four imports at 200 versus 185 ms. The launch timing varied on the shared machine. [Generic Fibonacci and gzip](installed-generic.tsv) · [Installed counters](installed-hardware.tsv) · [Ordinary wall samples](installed-wall.tsv)

## Correctness

The collision fixture looks up 514 ordinary closures in one index. It registers 257 entries split between two adapters and checks every closure, including all 257 without an adapter. It passed at both O0 and O2. Memcheck recorded zero address errors on the O2 fixture with undefined-value checks disabled. The production compiler passed all 56 VM core tests, 84 command tests and twelve parity tests. The core suite exercises exact-entry preference, lifted functions, different code owners, wrong vector and arity, and callbacks at O0 and O2.


## Reproduce

Build the control and candidate with `make medaka` in independent worktrees, verify their installed interfaces and create their archives with `sh scripts/make_dist.sh`. Extract both archives. The commands below take absolute paths to the control installation (`BASE`), candidate installation (`CANDIDATE`), candidate worktree (`SRC`) and new result directories. The measurement requires Linux perf access on the selected CPUs. [Input generation and command comparison](../2026-12-04-vm-integer-externs.GAxsNgHp/REPORT.md) · [Generic Fibonacci driver](../2026-12-04-prepared-layout-collisions.B0WFDGNY/distribution.py.txt)

```sh
DRIVERS="$SRC/archive/perf/2026-12-04-vm-integer-externs.GAxsNgHp"
GENERIC="$SRC/archive/perf/2026-12-04-prepared-layout-collisions.B0WFDGNY/distribution.py.txt"
python3 "$DRIVERS/inputs.py.txt" "$SRC" "$BASE" "$INPUTS"
python3 "$GENERIC" "$SRC" "$BASE" "$CANDIDATE" "$INPUTS/65536-L6.gz" "$GENERIC_RESULTS" --rounds 15 --cpu 7 --hardware
python3 "$DRIVERS/measure.py.txt" "$SRC" "$BASE" "$CANDIDATE" "$INPUTS" "$INPUTS" "$COUNTERS" --mode hardware --cpu 6 --rounds 5
python3 "$DRIVERS/measure.py.txt" "$SRC" "$BASE" "$CANDIDATE" "$INPUTS" "$INPUTS" "$WALL" --mode wall --cpu 8 --rounds 7
```

The standalone placement experiment used a common compiler and package from guarded-forwarding source `583e88fc99a6e0ca9792898652fd0f10fc76247d`. Set `COMMON` to that built worktree, `CLI` to its extracted distribution, `REPORT` to this directory, and start with an empty `WORK`. The compiler writes each entry index and its sibling bytecode file. The placement driver compiles the baseline and filtered searches into the same non-PIE binary, links sixteen placements, and checks every output. [Lookup variants](filter-trial.py.txt)

```sh
MEDAKA_EMIT_HALF=package "$COMMON/medaka_emitter" "$COMMON/stdlib/runtime.mdk" "$COMMON/stdlib/core.mdk" "$COMMON/stdlib" > "$WORK/package.ll"
clang-21 -O2 -x ir -c "$WORK/package.ll" -o "$WORK/package.o"
n=0
for file in "$GENERIC_RESULTS/fib.mdk" "$INPUTS/fib.mdk" "$COMMON/test/stage_count_fixtures/startup4.mdk" "$COMMON/sqlite/sql_probe.mdk" "$COMMON/gzip/inflate_demo.mdk"; do
  MEDAKA_STRICT=1 MEDAKA_ROOT="$CLI" MEDAKA_VM_LINK=require "$CLI/medaka" test --vm-probe build "$file" "$WORK/id-$n" "$file"
  n=$((n+1))
done
python3 "$REPORT/placements.py.txt" "$COMMON" "$WORK/package.o" "$WORK" "$INPUTS" "$WORK/placements" 5
```
