# Collisions in the VM's prepared dictionary index

The linker prepares immutable typeclass dictionaries. The interpreter checks a small per-program index before it validates a dictionary through its heap header and owner. Two prepared values with the same address hash used to displace each other during linking. This made runtime cost depend on where the allocator placed those values, even when the program, bytecode, input and number of dictionary operations were identical.

A 64 KiB gzip command issued 1,792,518 dictionary lookups. Exactly 1,792,482 of them referred to prepared dictionaries in this program. Ten runs of the single-slot index fell back on 7 to 1,185,383 of those lookups, with a median of 329,963. The candidate examined at most four consecutive slots. It found every prepared dictionary on all ten runs. The 137-case SQL program had 11,437 eligible requests. Median displaced requests fell from 706 to zero, although one candidate run still had 8,630. [Lookup counts](lookup-counts.tsv)

The table still holds 32 pointers. Probing stops at an empty slot or an exact address match. Linking can replace the last slot of a full probe sequence, and execution rechecks the prepared dictionary address before using its template. A miss takes the existing validation path. Each probe is bounded independently of program size. [Original implementation and workload](../2026-12-03-prepared-vm-dictionaries.thy1svDk/REPORT.md)

## Runtime comparison

Two matched replay binaries used the same compiler, package and runtime objects apart from the dictionary lookup. In a five-round whole-command cohort the median instruction count for gzip changed by −0.11%. Full PDS, representative PDS, SQL and typed Fibonacci changed by at most 0.02%. The lookup matters most for programs that repeatedly access a displaced dictionary. [Application samples](replay-hardware.tsv)

Across 25 hardware-counter runs on CPU 6, median gzip instructions fell from 10.250 to 10.079 billion. The 90th percentile fell from 10.412 to 10.080 billion. Generic Fibonacci instructions increased by 0.14% at the median. Ordinary wall medians in a separate 15-run cohort on CPU 8 changed by +2.55% for gzip and +0.46% for generic Fibonacci. Hardware and ordinary wall cohorts have different collector settings. [Runtime counter distribution](replay-variation-hardware.tsv) · [Runtime wall distribution](replay-variation-wall.tsv)

## Installed distributions

Across 21 pairs, median gzip time fell from 1,171 to 1,146 ms. Its 90th percentile fell from 1,405 to 1,239 ms. In the separate 25-pair counter run, median gzip instructions fell by 1.86% and its 90th percentile fell by 3.00%. Median cycles increased by 0.30%. Full and representative PDS, SQL, typed Fibonacci and four imports changed by at most 0.14% in median hardware instructions across three paired runs. [Elapsed samples](wall.tsv) · [Hardware samples](hardware.tsv) · [Applications](applications.tsv)

Generic Fibonacci took 225 to 229 ms at the median. Its installed instruction count increased by 8.08% and cycles by 4.15%. Callgrind isolated 183.2 million additional instructions inside VM execution. Of those, 182.1 million were in `mdk_vm_cell`, which checks heap and registered static cells, and 1.1 million were in the changed dictionary lookup. Separate placements of frequently used addresses have previously changed the cost of the static registry on this workload. [Execution profile](fib-callgrind.tsv) · [Controlled placement experiment](../2026-12-04-static-lookup-placements.31zbfBWb/REPORT.md)

Keep the bounded probe experimental. It prevented repeat validations for gzip, but the installed distribution traded a modest gzip improvement for a larger generic arithmetic cost. The saturation fixture and source change are included with the measurements. [Candidate patch](candidate.patch.txt)

## Correctness controls

The saturation fixture generated 96 user instances with two interface shapes. Each constrained call returned its own method's independently specified result. The instrumented run prepared 97 dictionaries and executed 96 lookups. Exactly 32 were found in the index, and all 64 displaced lookups returned the correct result through validation. The installed control and candidate both printed all 96 answers. The candidate passed all 85 VM driver tests, 56 bytecode tests and 12 parity checks. Its patch also runs this case through the public VM and evaluator in the VM driver suite. [Source generator](saturation.py.txt)

## Reproduction

The installed baseline was `b0564251fc7afccbb335b9eec607ce9343e1c8e1`, executable SHA-256 `09fd2a8dbcc23b0b9bab5d5a148ccae936618a9b98dd3dd997c01123c05c6a66`. The candidate was `cabbe3c528d193115850a891b371e88cf7be04f2`, SHA-256 `55d35661fbff573b4d4e36bb773868b98679af8532e2290f7975b7c65c80bef5`. Apply the candidate patch to the baseline to reproduce the runtime and driver test. Each release contained 60 installed module interfaces. Build each checkout with `make medaka`, package it with `sh scripts/make_dist.sh` and extract into separate directories. Run the linked drivers on Linux with fresh output directories. [Fixture builder](../2026-12-04-vm-integer-externs.GAxsNgHp/inputs.py.txt) · [Distribution driver](distribution.py.txt) · [Application driver](../2026-12-04-vm-integer-externs.GAxsNgHp/measure.py.txt)

~~~sh
python3 "$INTEGER_REPORT/inputs.py.txt" "$SOURCE" "$BASE" "$FIXTURES"
python3 distribution.py.txt "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES/65536-L6.gz" "$WORK/wall" --cpu 8 --rounds 21
python3 distribution.py.txt "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES/65536-L6.gz" "$WORK/counters" --cpu 6 --rounds 25 --hardware
python3 "$INTEGER_REPORT/measure.py.txt" "$SOURCE" "$BASE" "$CANDIDATE" "$FIXTURES" "$FIXTURES" "$WORK/apps" --cpu 4 --rounds 3
python3 saturation.py.txt "$WORK/saturation" "$CANDIDATE"
~~~

The counting driver writes an instrumented dictionary source into a new scratch directory. In a measurement checkout, substitute that file for `runtime/vm/dictionary.c` before rebuilding. Set `PREPARED_HIT_LOG` to a new file for each run. Its first row counts all queries. Subsequent rows record the reference, low hash bits, positive index hits and successful slow validations of locally prepared dictionaries. [Counter instrumentation](count-layouts.py.txt)
