# Releasing compiler state before VM execution

Full PDS ran in 8.80 seconds compared with 9.57 seconds before the change, with identical output to a separately compiled native binary. Median peak RSS fell from 224.3 to 190.1 MiB. The representative corpus showed a similar memory reduction. Small programs had mixed timing results. [Implementation](https://gitlab.com/medakalang/medaka/-/commit/8d08bde8f62ad4200970f70039b1c0546ce7ca82)

## What stayed live

The original source command ran the VM inside calls that still held the checked program, its syntax trees and the fallback compilation closures. One installed executable ran the same PDS program both directly and as a saved test probe. After the first statement of full PDS, the collector reported about 47.2 MiB in use in the direct command and 2.3 MiB in the saved probe. The saved probe had already been compiled by the same binary. Both arms produced the native transcript. [Source versus saved](source-vs-saved.tsv) · [Driver](source-vs-saved.py.txt)

The driver now finishes preparation and returns an action to its caller. The VM action carries the encoded bytes and entry index. Module interfaces and loaded source records are released after a successful one-shot preparation. Diagnostics already carry any source required for buffered warnings. The tree engine owns its checked program while it runs, and the CLI still records execution timings before the final diagnostics flush.

A single experimental executable isolated the effects of returning from preparation, dropping the decoded object and clearing each cache. On full PDS it reported about 43.1 MiB with the old call scope, 22.7 MiB after the compiler returned, 22.0 MiB after releasing the decoded object and 15.3 MiB after clearing all three candidate caches. On representative PDS the project-pass cache had negligible effect, so the change releases only module interfaces and loaded source records. Each process used the same monolithic build, a 128 MiB initial heap and one GC marker. The distribution build below measures the shipped call arrangement separately. [Cache comparisons](cache-variants.tsv)

## Installed commands

The baseline uses the Git tree of main at `700e480fa45a81e12b670c991be52b9cc1503e0b`. Its binary SHA-256 is `d239717198cb1a6ceb428b31b13f6e33881f3786aed78a054969f9770a6a08bb`. The candidate used the source in `8d08bde8f62ad4200970f70039b1c0546ce7ca82`, built before the source commit. Its distribution contained 60 installed interfaces and its binary SHA-256 is `1a1a63016e23427a2126001ca4a1dee0852416bda1eace0aee525f6dd43a3a98`. Both Linux x86-64 compilers use the ordinary release build. The candidate ThinLTO link had 1,448 partitions. [Baseline pipeline](https://gitlab.com/medakalang/medaka/-/pipelines/3152519974)

| Whole source command | Before, ms | After, ms |
|---|---:|---:|
| Full PDS | 9,570.48 | 8,797.53 |
| Representative PDS | 4,960.17 | 4,582.87 |
| Four imports | 180.79 | 175.07 |
| Fibonacci 25 | 65.01 | 66.99 |
| Gzip, 64 KiB | 953.21 | 988.15 |
| SQL parser probe | 1,295.32 | 1,329.11 |

These medians use seven shuffled CPU 8 rounds after warmup under ordinary GC settings. Each timed command started a new process. The warmups verified user-only lowering, linking and zero bytecode library frames. The gzip decoder reproduced its independent reference bytes. Five separate CPU 7 rounds with ordinary GC measured peak RSS on full PDS at 229,676 and 194,620 KiB, representative PDS at 229,816 and 194,616 KiB, and four imports at 156,200 and 156,224 KiB. [Wall samples](installed-wall.tsv) · [Peak RSS](installed-rss.tsv)

Three shuffled CPU 5 rounds marked the start of user code, enabled Boehm statistics, set a 128 MiB initial heap and used one marker. The table gives medians across the three processes per arm. The live-heap measure sums the median scanned and atomic sizes reported by collections after entry. Peak RSS includes compilation and execution. All 12 processes matched fresh native output. [Collector samples](installed-collections.tsv) · [Measurement driver](collections.py.txt)

| Full PDS after user entry | Before | After |
|---|---:|---:|
| Live heap, MiB | 46.5 | 23.5 |
| Collections | 32 | 33 |
| Median stop per collection, ms | 55.06 | 28.87 |
| Total collection time, ms | 1,891.59 | 958.58 |

Both installed engines also agreed with their original results across 36 command cases. These exercised help, usage, stdin, argument forwarding, static errors, warning ranges, warning plus panic, JSON panic, profile refusal, plain success and deep recursion. The VM completed the million-deep case and the evaluator reported its expected stack error. Return codes, stdout, normalized stderr and link receipts matched in each pair. [Command outcomes](installed-commands.tsv) · [Driver](commands.py.txt)

## Reproduction on Linux x86-64

Build and extract distributions for the source commits above using `make medaka` and `sh scripts/make_dist.sh`. Set SRC, BASE, CANDIDATE and REPORT to absolute paths. Use a fresh output directory for each command. The source-versus-saved probe also takes a directory for its marked PDS copy and results. The native reference and gzip inputs use the [integer study's fixture generator and release measurement driver](../2026-12-04-vm-integer-externs.GAxsNgHp/REPORT.md).

~~~sh
DRIVERS="$SRC/archive/perf/2026-12-04-vm-integer-externs.GAxsNgHp"
python3 "$DRIVERS/inputs.py.txt" "$SRC" "$BASE" "$FIXTURES"
taskset -c 5 python3 "$REPORT/collections.py.txt" "$SRC" "$BASE" "$CANDIDATE" "$WORK/collections"
taskset -c 7 python3 "$REPORT/rss.py.txt" "$SRC" "$FIXTURES" "$BASE" "$CANDIDATE" "$WORK/rss"
python3 "$DRIVERS/measure.py.txt" "$SRC" "$BASE" "$CANDIDATE" "$FIXTURES" "$FIXTURES" "$WORK/wall" --mode wall --cpu 8 --rounds 7
python3 "$REPORT/commands.py.txt" "$SRC" "$BASE" "$CANDIDATE" "$WORK/commands"
taskset -c 5 python3 "$REPORT/source-vs-saved.py.txt" "$SRC" "$BASE" "$FIXTURES" "$WORK"
~~~

## After integrating the served-library changes

We repeated the comparison on the tree of GitLab main at `d5ef16a5d`. The control used the [GitLab build](https://gitlab.com/medakalang/medaka/-/pipelines/3152775284) of that tree. The candidate was a fresh packaged build with this driver change, with binary SHA-256 `931ac468ab2f66c919d0d9b7ba09d875cb5f8f8905a84f9ca3704b85f5578948`. All 36 command outcomes matched. [Command results](integrated-commands.tsv)

On full PDS, median post-entry live data fell from 46.45 to 23.53 MiB, total post-entry collector pauses from 2.08 to 1.11 seconds, and peak RSS from 229,472 to 194,352 KiB. On representative PDS the live-data reduction repeated, while the peak RSS reduction was smaller, from 229,180 to 220,832 KiB. [Collector measurements](integrated-gc.tsv) · [RSS measurements](integrated-rss.tsv)

Seven shuffled ordinary pairs measured 9.54 to 8.64 seconds for full PDS and 4.92 to 4.64 seconds for the representative workload. Gzip moved from 1,018 to 992 ms. SQL moved from 1,272 to 1,291 ms, four imports from 176 to 181 ms and Fibonacci 25 from 68 to 70 ms. [Wall times](integrated-wall.tsv)
