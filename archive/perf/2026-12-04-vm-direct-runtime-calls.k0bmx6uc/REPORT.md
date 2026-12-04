# Direct calls to C externs from bytecode

Keep the existing call path. The prototype removed every eligible wrapper call in the three application objects inspected. The largest gzip input saved 0.81% of user instructions and 0.80% of cycles. Full PDS saved 0.02% of instructions. Ordinary elapsed times varied enough to change direction between gzip runs. These results do not justify adding source-location state to the runtime call path. [Object counts](sites.tsv) · [Prototype patch](candidate.patch.txt)

## What changed

The compiler recognized resolved, saturated calls to a runtime C symbol, evaluated their arguments in source order and emitted the existing extern-call instruction with the call site. References and partial applications continued to call the wrapper. The VM carried the active extern site across the native invoke so a fault reported the source caller. The gzip object replaced 101 calls, PDS replaced 112 and the SQL parser replaced 50. Counts are static call sites. Common bytecode primitives such as reference assignment use a different path and were outside this experiment.

## Installed VM measurements

Both releases were built from `a09129a3962391e7c097320cbcc1299cfbe58fca` with the candidate patch applied to one checkout. Each contained 60 installed module interfaces. SHA-256 for the executables was `9be8bbaa7436bc92eccbd8d240199f39fcdc1315847d56c2789d793a561ca8b0` before and `c68b365789170de9e824d1531412ecf602993c8f13841faafcbb86ac7e59f090` after. Each observation launched a new installed process and executed source. One warmup preceded the measured rounds. Workload and arm order were shuffled.

| Workload | Median wall before → after | User instructions | User cycles |
|---|---:|---:|---:|
| Full PDS repository | 12.35 → 12.71 s | −0.02% | +1.99% |
| Representative repository | 6.28 → 6.36 s | −0.01% | −2.36% |
| SQL parser, 137 cases | 1.60 → 1.50 s | −0.18% | +8.13% |
| Gzip, 64 KiB | 1.13 → 1.11 s | −0.99% | −4.12% |
| Four imports | 208 → 204 ms | <0.01% | +5.82% |
| Fibonacci 25 | 82 → 77 ms | <0.01% | +1.06% |

Wall medians use five samples with normal GC. Hardware medians use three samples with a single GC marker in a separate cohort. The shared host had variable scheduling and GC costs. A separate input-size sweep used the same decompressed data, taking a prefix or repeating it eight times. The independent 64 KiB run changed from 1.12 to 1.25 seconds. At 512 KiB the ordinary median fell from 6.09 to 5.74 seconds, while the two hardware counters each fell by less than 1%. Every run checked the entire decompressed output. [Wall samples](wall.tsv) · [Hardware samples](cpu6.tsv) · [Size sweep, wall](gzip-wall.tsv) · [Size sweep, hardware](gzip-hardware.tsv)

## Reproduction and checks

Build each checkout with `make medaka`, package it with `sh scripts/make_dist.sh` and extract into separate directories. Apply the linked patch with `git apply` before building the candidate. Use the fixture builder and measurement driver from the integer-extern study. Supply fresh output directories for each command. [Fixture builder](../2026-12-04-vm-integer-externs.GAxsNgHp/inputs.py.txt) · [Measurement driver](../2026-12-04-vm-integer-externs.GAxsNgHp/measure.py.txt) · [Size sweep driver](gzip-size.py.txt)

~~~sh
python3 "$INTEGER_REPORT/inputs.py.txt" "$SOURCE" "$BASE" "$FIXTURES"
python3 "$INTEGER_REPORT/measure.py.txt" "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES" "$FIXTURES" "$WORK/wall" --mode wall --cpu 8 --rounds 5
python3 "$INTEGER_REPORT/measure.py.txt" "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES" "$FIXTURES" "$WORK/hardware" --cpu 6 --rounds 3
python3 gzip-size.py.txt "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES/65536-L6.gz" "$WORK/sizes-wall" --cpu 4 --rounds 5
python3 gzip-size.py.txt "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES/65536-L6.gz" "$WORK/sizes-hardware" --cpu 5 --rounds 3 --hardware
~~~

Both repository cases matched their compiled native output. The emitter passed all 120 tests and the compiler passed source soundness. First-class use, shadowing, partial application, effect order and source fault locations also matched the corresponding control.
