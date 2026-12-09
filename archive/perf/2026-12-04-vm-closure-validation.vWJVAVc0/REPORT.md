# Validating a bytecode closure against the active program

When the interpreter calls a bytecode closure from the program it is already executing, it can reuse the program pointer it holds. The closure reader also knows the closure is a managed allocation large enough for its header. A function with captures checks the allocation size for the additional words. A foreign closure still checks its owning allocation and every call checks program identity, function ordinal and arity. Host callbacks enter with no current program. [Runtime change](https://gitlab.com/medakalang/medaka/-/commit/9a41c601d15f0972c4813b428bfef56f13493d29)

## Execution

Three hardware profiles each of saved SQL and gzip bytecode put 14–26% of SQL cycle samples and 15–19% of gzip samples in Boehm’s allocation-base lookup. The comparison below keeps address placement fixed between all four validation modes in each executable. Sixteen non-PIE executables varied native package code and closure addresses independently. Every run checked its answer, including the complete SQL output and the decompressed gzip bytes. The table gives median paired changes across placements on CPU 6. [All 256 observations](placements.tsv)

| Workload | Instructions, owner reuse alone | Instructions, extent reuse alone | Instructions, both | Cycles, both |
|---|---:|---:|---:|---:|
| SQL parser | −1.77% | −1.39% | −3.43% | −3.96% |
| Generic Fibonacci 25 | −1.11% | −1.08% | −2.37% | −1.01% |
| Gzip | −1.10% | −0.79% | −2.07% | +1.19% |
| Typed Fibonacci 25 | <0.01% | <0.01% | <0.01% | −1.18% |

SQL, generic Fibonacci and gzip retired fewer instructions at every placement with both changes. Typed Fibonacci uses direct integer calls.

## Installed commands

The baseline and candidate GitLab builds have identical compiler and standard library source. Each installation regenerated its 60 interfaces. Seven shuffled pairs on CPU 8 used ordinary collector settings. Five separate pairs on CPU 6 counted retired user instructions with one collector marker. Every warmup required a linked run with zero bytecode library frames. Every PDS run matched the native transcript. [Baseline build](https://gitlab.com/medakalang/medaka/-/pipelines/3152952020) · [Candidate build](https://gitlab.com/medakalang/medaka/-/pipelines/3153132650) · [Elapsed samples](installed-wall.tsv) · [Counter samples](installed-counters.tsv)

| Workload | Median ms before | Median ms after | Change in retired instructions |
|---|---:|---:|---:|
| SQL parser | 1,404 | 1,414 | −1.02% |
| Generic Fibonacci 25 | 229.5 | 197.3 | −21.50% |
| Gzip | 1,074 | 1,043 | −1.75% |
| Typed Fibonacci 25 | 71.3 | 72.0 | <0.01% |
| Four imports | 200.4 | 192.4 | <0.01% |
| Representative PDS | 4,876 | 5,091 | −0.05% |
| Full PDS | 9,513 | 9,499 | +0.01% |

Generic Fibonacci is particularly sensitive to native closure placement. The 2.37% instruction reduction with identical addresses gives the estimate attributable to these two changes. The two installed executables differed by 21.50%. Wall times on the shared machine varied across workloads. [Earlier placement study](../2026-12-04-vm-native-adapter-lookups.fIE6WspY/REPORT.md)

## Validation and reproduction

A sixteen-capture function accepted its full closure, and both the interpreter and host paths refused a closure containing only the header. The existing apply suite exercises foreign programs with different constants, partial applications, collection and captured callbacks. The apply and closure suites passed at O0 and O2 under ordinary, incremental and interior-pointer collection and under all three modes on emulated ARM64 at O2. Native Memcheck recorded zero address errors with undefined-value checks disabled and the Boehm conservative-stack suppression. The full runtime self-test and separate dictionary, global and result ownership tests also passed at O0 and O2. The two installed CLIs matched in all 36 command cases, including profile refusals, panics, deep recursion and explicit evaluator runs. [Command outcomes](command-outcomes.tsv) [Native test driver](check-closures.py.txt) · [ARM64 driver](arm.py.txt)

Use the installed benchmark fixture generator and saved bytecode recipe from the earlier adapter study. Set BASE and CANDIDATE to the two installations, SRC to the candidate source and INPUTS to the generated inputs. The installed driver takes its generic Fibonacci program from the file beside it. [Fixture and package preparation](../2026-12-04-vm-native-adapter-lookups.fIE6WspY/REPORT.md) · [Installed driver](installed.py.txt)

~~~sh
python3 "$REPORT/installed.py.txt" "$SRC" "$BASE" "$CANDIDATE" "$INPUTS" "$INPUTS" "$WALL" --cpu 8 --mode wall --rounds 7
python3 "$REPORT/installed.py.txt" "$SRC" "$BASE" "$CANDIDATE" "$INPUTS" "$INPUTS" "$COUNTERS" --cpu 6 --mode hardware --rounds 5
~~~

For the placement experiment the runtime began at loaded-U64 revision 851ea1c93ab7a09e855e680d5891d5ff03abe27b. Generate the same saved objects and common package as in the earlier adapter study. The component driver creates a private copy of that runtime in WORK and writes the host beside it. The placement driver compiles the four modes into each binary. WORK must exist and the placements subdirectory must be new. For the ARM64 check the native test driver first writes the C entry point under TESTS/product-tests. GC_PREFIX contains the ARM64 collector headers and static library in Debian layout. [Component driver](components.py.txt) · [Placement driver](placements.py.txt)

~~~sh
python3 "$REPORT/components.py.txt" "$U64_SOURCE" "$PACKAGE_OBJECT" "$WORK"
python3 "$REPORT/placements.py.txt" "$WORK/closure-components" "$PACKAGE_OBJECT" "$OBJECTS" "$INPUTS" "$WORK/placements" 6
python3 "$REPORT/check-closures.py.txt" "$SRC" "$TESTS/product-tests"
python3 "$REPORT/arm.py.txt" "$SRC" "$TESTS" "$GC_PREFIX"
~~~
