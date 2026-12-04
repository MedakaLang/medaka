# Keeping consecutive VM U64 results unboxed

The installed VM ran the full PDS repository program in 11.18 seconds against 12.25 seconds on the baseline, a reduction of 8.77%. The representative subset fell from 6.58 to 5.86 seconds. Both workloads matched their native transcripts in every run. Arithmetic results that previously needed 30.39 million temporary boxes now pass directly between adjacent VM instructions on the full run. Workloads with little U64 arithmetic can pay extra dispatch cost.

## Final installed commands

The wall column uses the median of five fresh processes with ordinary GC on CPU 8. A separate five-round cohort measured retired user instructions and cycles on CPU 6 with one GC marker. Both shuffled workload and arm order after a warmup. Each VM invocation required the linked distribution. [Wall samples](wall.tsv) · [Hardware samples](hardware.tsv)

| Workload | Median wall before → after | User instructions | User cycles |
|---|---:|---:|---:|
| Full PDS repository | 12.25 → 11.18 s | −13.28% | −7.09% |
| Representative repository | 6.58 → 5.86 s | −12.22% | −10.30% |
| Gzip, 64 KiB | 1.13 → 1.31 s | +2.45% | +7.03% |
| SQL parser, 137 cases | 1.53 → 1.54 s | +0.71% | −1.20% |
| Four imports | 212 → 202 ms | +0.01% | +1.90% |
| Fibonacci 25 | 88 → 80 ms | +1.50% | +1.37% |

A separate gzip comparison on CPU 5 checked the full decoded output on 4, 64 and 512 KiB inputs. Median user instruction changes were −0.09%, +2.49% and +1.57%. Cycles changed by +11.32%, +0.60% and −1.29%. Wall times varied across cohorts on this shared host. [Size sweep](gzip.tsv)

Twenty-one additional ordinary fresh processes per arm on CPU 4 gave gzip medians of 1,102 and 1,081 ms. The median within-round difference was +12 ms and the 90th percentiles were 1,278 and 1,258 ms. That repeat did not reproduce the five-round elapsed-time increase. The instruction increase at 64 KiB did reproduce on both hardware-counter CPUs. Generic Fibonacci medians were 225 and 222 ms in the same repeat. [Longer wall comparison](repeat-wall.tsv) · [Repeat driver](repeat.py.txt) · [Gzip size driver](gzip-size.py.txt)

## Where the allocations go

On a full PDS repository run the VM produced 124,255,136 U64 opcode results. Tracking the operand stack through each instruction finds 71,671,821 results consumed by a numeric operation within the same basic block, 39,237,786 stored in a local slot, 13,123,141 passed to a call and 222,352 returned. The other 36 reach a private VM instruction. The largest adjacent pairs were bitwise AND followed by OR (8.02 million) and multiply followed by add (5.19 million). The earlier census stopped at the first call even when its arguments sat above the result being tracked. That gave 41.08 million numeric uses and assigned 43.72 million results to calls. The measured allocation reduction uses separate runtime counters. [Corrected stack uses](stack-uses.tsv) · [Earlier census and adjacent pairs](result-uses.txt)

The linker marks an arithmetic or bitwise producer whose immediate successor accepts its U64 result. The interpreter keeps the intermediate bits in a C integer, charges each original instruction and boxes the result when it leaves the sequence. A branch to a marked instruction can still enter with ordinary boxed operands. Each VM execution also remembers the addresses of up to 32 live U64 boxes that it allocated. On a hit the decoder rechecks the numeric tag. All other addresses take the usual checked cell path. Both changes apply to existing objects at load or execution time.

On identical bytecode the final runtime allocated 93,862,426 U64 result boxes on the full PDS run, down from 124,255,136. That saves 30,392,710 allocations (24.46%). On the representative run it saved 11,929,773 boxes. The two full-run candidate builds counted 202,872,815 checked reads each and about 73.8 million hits in the live-box table. Exact hit counts depend on object addresses. The counters cover VM arithmetic results. [Final baseline and candidate counts](final-allocation-counts.tsv) · [Prototype counts](allocation-counts.tsv) · [Counter instrumentation](count-results.py.txt)

## Development measurements

The first packaged prototype ran on the integrated default rehearsal. Five ordinary fresh processes per arm reduced the median full PDS time from 12.31 to 10.84 seconds. The representative median fell from 6.11 to 5.73 seconds. Its separate counter cohort retired 13.73% fewer instructions on the full run. A linked runtime replay of the revised implementation also reduced full PDS instructions and cycles. Each arm checked the same native transcript. [Prototype wall](prototype-wall.tsv) · [Prototype hardware](prototype-hardware.tsv) · [Revised runtime replay](replay-hardware.tsv)

The first revised implementation carried both the current and next bytecode positions by address across the numeric sequence helper. Its installed, opt-in VM reduced median full PDS time from 12.15 to 11.10 seconds and the representative subset from 6.23 to 5.70 seconds. User instruction counts fell by 13.12% and 12.08%. The 64 KiB gzip program retired 3.56% more instructions on the shared machine. A separate size sweep measured +0.04%, +1.84% and +0.29% on 4, 64 and 512 KiB. Timing here includes source preparation. [Intermediate wall](intermediate-wall.tsv) · [Intermediate hardware](intermediate-hardware.tsv) · [Gzip wall](intermediate-gzip-wall.tsv) · [Gzip hardware](intermediate-gzip-hardware.tsv)

Giving the helper a single local output offset kept the interpreter's ordinary program counter independent of it. Two matched replay runtimes compared just that change under the same CLI and package. Median instructions fell by 1.79% on full PDS, 1.72% on gzip, 0.69% on SQL and 0.67% on typed Fibonacci. Four imports changed by 0.01%. This selected the offset handling for the final release candidate. [Offset comparison](dispatch-offset-hardware.tsv)

## Controls

A straight sequence and a branch into its middle have direct C regression tests for values, stack limits and the exact offset reported at each instruction limit. The integer tests exercise the known-box and ordinary cell readers across allocation and collection. Both suites passed at O0 and O2 under ordinary GC, incremental GC and forced collections. [Test matrix](numeric-tests.tsv)

The final candidate passed all 56 bytecode VM tests, 84 command driver tests and 12 engine parity tests.

A second driver varied instruction and word limits across both branch arms. Independently compiled baseline and candidate runtimes matched on all 324 cases, including tagged results, word and frame peaks, executed instruction counts, and the function, byte offset and reason on failure. Build this driver once per checkout from the repository root and compare the two outputs. [Quota driver](limits.c.txt)

~~~sh
clang -O2 -pthread -Iruntime -x c "$REPORT/limits.c.txt" runtime/*.c runtime/vm/*.c -lgc -lm -ldl -o "$WORK/limits"
"$WORK/limits" > "$WORK/limits.tsv"
~~~

The installed VMs also checked all 944 field and 1,028 scalar rows against the ledgered libsecp256k1 corpora. In a separate application they rewrote a SQLite database containing twelve explicit rowids spanning the signed range used by the demo and the variable-length integer boundaries. Python SQLite verified the complete sorted rows and database integrity in both outputs. [Application checks](vectors.py.txt)

## Reproduction

The installed baseline uses revision `a09129a3962391e7c097320cbcc1299cfbe58fca` and the candidate uses `070b7505f34a69e7e4def855e0b6dde9f28cb442`. Both contained sixty generated module interfaces. SHA-256 for the executables was `9be8bbaa7436bc92eccbd8d240199f39fcdc1315847d56c2789d793a561ca8b0` and `f86b87e246766e81d29d51c27b5bfc1c99acfe600bf63fc8d05fc83d50167773`, respectively. Build with `make medaka`, package with `sh scripts/make_dist.sh` and extract the archives into separate directories. Supply absolute paths and fresh output directories to the following commands. [Fixture builder](../2026-12-04-vm-integer-externs.GAxsNgHp/inputs.py.txt) · [Installed workload driver](../2026-12-04-vm-integer-externs.GAxsNgHp/measure.py.txt)

~~~sh
python3 "$INTEGER_REPORT/inputs.py.txt" "$SOURCE" "$BASE" "$FIXTURES"
python3 "$INTEGER_REPORT/measure.py.txt" "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES" "$FIXTURES" "$WORK/wall" --mode wall --cpu 8 --rounds 5
python3 "$INTEGER_REPORT/measure.py.txt" "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES" "$FIXTURES" "$WORK/hardware" --cpu 6 --rounds 5
python3 repeat.py.txt "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES/65536-L6.gz" "$WORK/repeat" --cpu 4 --rounds 21
python3 gzip-size.py.txt "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES/65536-L6.gz" "$WORK/sizes" --cpu 5 --rounds 5 --hardware
python3 vectors.py.txt "$SOURCE" "$BASE" "$WORK/vectors-before"
python3 vectors.py.txt "$SOURCE" "$CANDIDATE" "$WORK/vectors-after"
~~~

To repeat the allocation census, run the counter script once per source tree, supplying that checkout and a fresh scratch directory. In a separate measurement checkout, use the generated `number.c` and `integer.c` in place of its two runtime files, build and set `VM_U64_RESULT_COUNTS` to an output path. The file records checked reads, address hits and result allocations. Only the last field is instrumented on the baseline. The archived census used the same CLI and package objects with the two versions of the runtime and a single baseline-emitted PDS object, following the integer-extern replay method. [Replay worker and controls](../2026-12-04-vm-integer-externs.GAxsNgHp/REPORT.md#reproduction)

To reproduce the corrected use census, run the analysis with the matching ISA header, the full workload's instruction listing and executed site counts, and its decoded reference names. An instruction's declared pop count includes its variable argument count. When all popped operands are above the tracked result, the analysis carries that result past the instruction at its new stack depth. It stops conservatively at a branch target or an unknown private opcode. [Analyzer](stack-uses.py.txt) · [Instruction counts](full-sites.txt.gz) · [Reference names](full-targets.txt.gz)

~~~sh
python3 stack-uses.py.txt "$SOURCE/runtime/vm/opcodes.h" full-sites.txt.gz full-targets.txt.gz
~~~
