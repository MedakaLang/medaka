# Two storage choices for the installed VM library environment

The VM startup experiment on `0f53298ece21d92d58f792e0d36cb6e9c27b8862` saved 28.2 MB of declarations and type information during installation. Two follow-up experiments measured the cost of making that image smaller and the benefit of adding another stage to it. Neither met the four-import startup target of 100 ms. All times below include process startup, loading, checking, lowering and execution of a previously unseen program on Linux x86-64. [Baseline and build instructions](../2026-12-03-installed-library-environment.0jteqh2r/REPORT.md)

## Compressing each module independently

Compressing the 122 records individually with Zstandard level 5 reduced the payload from 28,194,140 to 6,709,407 bytes. The two experimental executables linked from the same compiler and native package objects were 49,420,400 and 27,939,296 bytes. The compressed executable also requires libzstd. A directory of module names and record kinds narrows the lookup. The reader decompresses a candidate record and checks the full original inputs before using it. It releases the temporary buffer after copying the syntax or reconstructing a fresh type interface.

| Program | Raw median ms, CPU 8 / 10 | Compressed median ms, CPU 8 / 10 | Raw / compressed million instructions, CPU 10 |
|---|---:|---:|---:|
| Four imports | 115.6 / 109.0 | 126.1 / 123.6 | 420 / 551 |
| Fibonacci 0 | 44.0 / 43.1 | 47.4 / 45.6 | 158 / 197 |
| Fibonacci 25 | 49.3 / 49.6 | 53.8 / 53.0 | 253 / 292 |
| Async | 130.8 / 135.9 | 140.1 / 142.1 | 510 / 612 |
| Regex | 146.7 / 144.3 | 156.2 / 148.1 | 699 / 798 |
| TOML | 176.4 / 180.7 | 185.8 / 184.7 | 843 / 939 |

Each CPU ran nine fresh processes per arm in randomized order and three separate instruction counts. The ordinary collector settings apply to both metrics in this experiment. Proof runs checked exact output, normal exit, the expected section hits and a linked VM route. The four-import program used 26 sections in both arms. Decompressing on demand added 130 million instructions there. An installation that decompresses once would pay that cost at a different time and use additional disk space. [CPU 8 samples](storage-cpu8.tsv) · [CPU 10 samples](storage-cpu10.tsv)

The modified reader passed the baseline's relocation, changed-source, damaged-sidecar, strict-mode, private sibling, target-policy and JSON cases against the ordinary CLI. With interior pointers separately enabled and disabled, a forced collection preserved 193,102 cells, 258,886 edges and 65,844 shared edges across all 60 type graphs. Each of the 3,395 mutable cells tested independent of a second read. Memcheck found zero address errors with undefined-value checks disabled and the baseline suppression for the GC thread stack. [Audit](../2026-12-03-installed-library-environment.0jteqh2r/audit.c.txt) · [Fallback cases](../2026-12-03-installed-library-environment.0jteqh2r/controls.py.txt)

## Saving desugared declarations

Saving the output of desugaring for 59 verified libraries grew the uncompressed payload from 28,194,140 to 44,078,956 bytes. The lookup also requires that the exact declaration list accepted by the loader reaches the desugar call. Keeping that list when every import retains its original module key made all 59 eligible. The producer saves each module's reserved binder range. The consumer can relocate the hydrated tree or update just the recorded binder offsets before publishing the freshly loaded tree. The experiment verified that the 12,834 saved positive binder ordinals belonged to the expected modules and covered each range exactly once.

| Program | Desugar normally | Relocate the saved tree | Place binders while loading |
|---|---:|---:|---:|
| Four imports, median ms | 113.8 | 114.8 | 110.5 |
| Four imports, million instructions | 417.3 | 409.6 | 404.1 |
| Fibonacci 0, million instructions | 156.6 | 156.6 | 156.6 |
| Fibonacci 25, million instructions | 252.1 | 252.1 | 252.1 |
| Regex, million instructions | 695.1 | 688.3 | 685.4 |
| TOML, million instructions | 836.6 | 832.2 | 825.7 |

These three arms used the same executable. An additional control kept the earlier 28.2 MB image in its own executable. It took 113.6 ms for four imports. Walls used normal collector settings and instruction counts used one GC marker. Eleven libraries served their desugared declarations on this input. The binder check compared every tree with a freshly desugared tree after placing both in the same range. It passed for all libraries, reordered imports, an interleaved user module and async. Moving one binder by one ordinal triggered the comparison's panic. Keeping a second full syntax tree costs 15.9 MB for a median gain of 3.3 ms on four imports. [Samples](declarations.tsv) · [Binder check](verify-binders.py.txt)

## Reproduction

Build the baseline using its report. Set `RAW` to that build directory, `PREVIOUS` to the baseline report directory, and `HERE` to this one. `CHECKOUT`, `INSTALL`, `FIXTURES` and `TMPDIR` have the meanings given in the baseline report. The compressed build additionally requires zstd headers and libzstd. The compressed producer prints its output directory on its first line. Set `PACKED` to that directory. Choose a new directory for `DECLS`. These research binaries use compiler-specific object layouts.

```sh
python3 "$HERE/compress.py.txt" "$CHECKOUT" "$RAW" "$TMPDIR"
GC_MARKERS=1 EXPECT_INTERIOR=0 "$PACKED/audit"
GC_MARKERS=1 GC_ALL_INTERIOR_POINTERS=1 EXPECT_INTERIOR=1 "$PACKED/audit"
python3 "$PREVIOUS/controls.py.txt" "$CHECKOUT" "$INSTALL" "$PACKED/install/medaka" "$TMPDIR"
taskset -c 10 python3 "$HERE/measure-storage.py.txt" "$CHECKOUT" "$RAW/installation" "$PACKED/install" "$FIXTURES" "$TMPDIR" "$PREVIOUS"

python3 "$HERE/build-declarations.py.txt" "$CHECKOUT" "$RAW" "$INSTALL" "$PREVIOUS" "$DECLS"
python3 "$HERE/verify-binders.py.txt" "$CHECKOUT" "$DECLS" "$RAW" "$TMPDIR"
VM_PREVIOUS_CLI="$RAW/installation/medaka" python3 "$HERE/measure-declarations.py.txt" "$CHECKOUT" "$INSTALL" "$DECLS/placed-install" "$FIXTURES" "$TMPDIR"
```
