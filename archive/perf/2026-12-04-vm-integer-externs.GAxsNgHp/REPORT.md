# Direct bytecode for saturated fixed-width integer primitives

On the full PDS repository corpus the installed VM retired 18.4% fewer user instructions. The ordinary fresh-process median fell from 16.70 to 13.30 seconds. On the representative subset the median fell from 7.96 to 6.84 seconds. Every run reproduced the compiled native transcript, including the rejection cases. The four-import and Fibonacci instruction counts changed by less than 0.01%. This change addresses execution time in programs that use fixed-width integers.

The bytecode emitter already creates first-class wrappers for runtime primitives. It now remembers the reference and opcode of each validated fixed-width integer wrapper. A resolved global call with the wrapper's exact arity emits the primitive after evaluating its arguments in source order. A reference taken as a value still denotes the wrapper. The selection depends on the resolved binding and argument count. Each selected instruction goes through the VM's existing operand and arithmetic checks. [Implementation](https://gitlab.com/medakalang/medaka/-/commit/de3772f8e52a265ecaf4f12443d3c6292b2b116c)

## Installed commands

Times below are medians of five fresh processes per arm after a warmup. The wall cohort used ordinary collector settings. A separate cohort ran under hardware counters on CPU 8 with one GC marker. Both shuffled workload and arm order in each round, required a linked package and checked output, errors and exit status. Gzip output was compared byte for byte with Python zlib. Each installation contained 60 generated module interfaces. Host contention changed elapsed time between cohorts. [Wall samples](wall.tsv) · [Final hardware samples](final-cpu8.tsv) · [Driver](measure.py.txt)

| Input | Ordinary wall, before → after | User instructions, before → after | Instruction change |
|---|---:|---:|---:|
| Full repository corpus | 16.70 → 13.30 s | 154.15 → 125.82 B | −18.38% |
| Representative repository corpus | 7.96 → 6.84 s | 65.81 → 54.67 B | −16.92% |
| Gzip, 64 KiB | 1.56 → 1.65 s | 10.42 → 10.30 B | −1.16% |
| SQL parser, 137 cases | 1.56 → 1.63 s | 7.564 → 7.562 B | −0.02% |
| Four imports | 220 → 204 ms | 713.60 → 713.62 M | <0.01% |
| Fibonacci 25 | 81 → 77 ms | 325.38 → 325.39 M | <0.01% |

The initial implementation recorded an 18.36% full-corpus instruction saving independently on CPUs 6 and 8. The hardware-run medians there were 14.74 → 12.85 s and 15.83 → 12.87 s. The representative subset saved 16.91% of instructions on both. The final implementation added an explicit arity guard. Using the same installation path, all five source entries produced byte-for-byte identical objects and entry indices under the initial and final implementations. [CPU 6](initial-cpu6.tsv) · [CPU 8](initial-cpu8.tsv) · [Object comparison](objects.txt)

## Runtime and language checks

Replaying the baseline and initial candidate objects through one counting runtime attributed the saving to wrapper dispatch. On the full corpus VM dispatches fell from 862,782,412 to 628,951,265. The baseline executed 233,833,795 instructions in the fixed-width U64 wrappers. The candidate executed zero there. Both allocated 124,255,160 U64 boxes and made 233,265,525 checked U64 reads. The candidate still allocates a box for each boxed result. Both bytecode objects passed the normal package loader, and both transcripts matched the native executable. [Counts](runtime.tsv)

The emitter suite passed 120/120, VM suite 56/56 and CLI parity suite 12/12. Six additional sources checked partial application, first-class use, local shadowing, argument effects, shift boundaries and signed bit conversion under the VM, evaluator and native backend on both arms. [Language checks](values.py.txt)

## Reproduction

The baseline was `15d77eb3c3d1241ca3dfeb33829099c6831c7936`. The final candidate sources were committed as `de3772f8e52a265ecaf4f12443d3c6292b2b116c` after packaging. The executables recorded the baseline checkout identity with a dirty marker. The baseline SHA-256 was `8385154788a0991fb8b608c5945cc39f60f25485744bd10f72ca9741cb5e61a3` and the final candidate was `021655a581d32b1e3f132a6d969f22d9f98d5ebd016a88d2de1fbe7a19593798`. Build both checkouts with `make medaka`, package them with the repository distribution script and extract each archive into its own directory. Run the following with absolute paths and new result directories. [Fixture builder](inputs.py.txt)

~~~sh
python3 inputs.py.txt "$CHECKOUT" "$BASE_INSTALL" "$FIXTURES"
python3 values.py.txt "$WORK/values" "$BASE_INSTALL" "$FINAL_INSTALL"
python3 measure.py.txt "$CHECKOUT" "$BASE_INSTALL" "$FINAL_INSTALL" "$FIXTURES" "$FIXTURES" "$WORK/hardware" --cpu 8
python3 measure.py.txt "$CHECKOUT" "$BASE_INSTALL" "$FINAL_INSTALL" "$FIXTURES" "$FIXTURES" "$WORK/wall" --cpu 6 --mode wall
~~~

For dispatch attribution, build the matching rehearsal checkout at `bc85c23715a48970a0944254b00b25e0e99232da` and its installation. Supply an empty directory for `COUNT`. The replay adapter changes the object handed to the normal loader. It retains the options, arguments, validation and package of the common runtime. [Object builder](build-worker.py.txt) · [Counters](count.py.txt) · [Replay](replay.py.txt)

~~~sh
python3 build-worker.py.txt "$REHEARSAL" "$COUNT"
python3 count.py.txt "$REHEARSAL" "$COUNT"
python3 replay.py.txt "$COUNT" "$REHEARSAL" "$REHEARSAL_INSTALL" "$BASE_INSTALL" "$FINAL_INSTALL" "$FIXTURES"
~~~
