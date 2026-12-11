# Forwarding a fixed scalar argument into a VM call

On full signed repository verification, the VM returned from `carryOut` 8,020,008 times. Its source calls `U64.bitNot`, whose checked body applies the primitive XOR to the input and the all-ones 64-bit literal. The public wrapper crosses into the native library on each call. Exposing its body lets the bytecode emitter select XOR and lets the loader join it to the following bitwise operations. [Original bytecode](original-bytecode.txt) · [Expanded bytecode](expanded-bytecode.txt)

## Single-call comparison

A scratch copy of the repository replaced only `U64.bitNot s` with `U64.bitXor s 0xFFFFFFFFFFFFFFFF`. Both versions used the same installed compiler and matched the full and representative native output. Five shuffled rounds ran on one CPU at each measurement boundary. The installed command includes loading, checking and lowering the sources. The saved-program host compares the emitted objects in one executable with the same package and combined runtime. The columns give separately calculated medians.

| Measurement | Original instructions | Expanded instructions | Original time | Expanded time |
|---|---:|---:|---:|---:|
| Installed, full | 98.858 billion | 96.293 billion | 9.455 s | 8.912 s |
| Installed, representative | 43.552 billion | 42.599 billion | 5.048 s | 4.739 s |
| Saved, full | 81.997 billion | 79.871 billion | 6.178 s | 5.831 s |
| Saved, representative | 32.186 billion | 31.352 billion | 2.312 s | 2.350 s |

[Installed samples](public-source-trial.tsv) · [Saved program samples](saved-program-trial.tsv)

## Compiler change

The shared Core pass recognizes a head applied to all its parameters once in their original order, followed by one scalar literal. The ordinary rules for dictionary evidence, capture, zero-parameter values, source sites and call saturation still apply. The linked package carries the literal together with the existing forwarding head and its source location. Objects compiled by an earlier release retain their original code and package identity.

Building the standard-library package produced five such rows, for `string.startCursor`, `regex.complementRanges`, `regex.hexCode`, `u64.bitNot` and `json.eqStep`. The package producer test checks the row through actual library lowering. The reader test checks wide-integer limbs and relocation. The optimizer tests cover call chains, saturation, effectful argument expressions, and rejected reordered, repeated or omitted arguments.

## Rebuilt compiler on unchanged sources

The ordinary two-stage build produced an installed CLI with SHA-256 `2d4f27c0879760821b5e05dac926d775851fa201d1d2ce71d20f1b5d7d2627fc` and 60 fresh library interfaces. Its source checkout was based on `757697772ae2275a6d3f4776345b8c87bfee1ee5`. The control used the installed GitLab CLI for the identical compiler and library tree at `c619673e3`, SHA-256 `210f731d5eb1c4726aa7614c8cac1dba7f7ae3d6732a8b34b3150fb715fa1998`. The application source was identical in both arms. Loading the candidate object with its matching native package shows a constant, XOR and AND in the carry calculation. [Installed bytecode](compiler-bytecode.txt)

| Source command | Control instructions, millions | Candidate instructions, millions | Change | Control time, ms | Candidate time, ms |
|---|---:|---:|---:|---:|---:|
| Four imports | 712.24 | 712.78 | +0.08% | 215.93 | 207.74 |
| Fibonacci 25 | 331.05 | 331.28 | +0.07% | 84.81 | 92.22 |
| gzip, 65,536 bytes | 10,477.31 | 10,389.27 | −0.84% | 1,308.79 | 1,241.63 |
| SQL parser | 7,521.45 | 7,528.84 | +0.10% | 1,577.38 | 1,603.36 |
| Representative signed repositories | 43,539.26 | 42,597.03 | −2.16% | 5,327.72 | 5,828.71 |
| Full signed repositories | 98,851.46 | 96,257.88 | −2.62% | 10,220.69 | 10,213.41 |

Five shuffled fresh processes per arm ran on CPU 4 for instructions with one GC marker, and another five ran on CPU 8 for elapsed time with ordinary collection. Every command checked its complete output and required the linked route. Each gzip run reproduced the decompressed bytes. The full command saved 2.59 billion instructions while its median elapsed time changed by 7 ms on the shared machine. [Hardware samples](compiler-hardware.tsv) · [Elapsed samples](compiler-wall.tsv)

The representative and full transcripts matched native compilation on x86-64 and under AArch64 emulation, using a native package compiled for each architecture. The initial ARM host reached its 100-million-instruction ceiling before completing the representative run. Both sizes completed with the same two-billion-instruction host budget used for x86-64 saved programs. Additional source controls agreed under linked and closed VM execution, tree evaluation and native compilation. They covered abstract constructor forwarding in `string.startCursor`, partial and over-applied heads, a first-class `U64.bitNot` and two ordered effects.

## Reproduction

Build and package the baseline and this checkout separately with `make medaka` and `sh scripts/make_dist.sh OUTPUT_DIR`. Extract each distribution. The fixture and measurement drivers from the integer extern report accept these installations. [Fixture builder](../2026-12-04-vm-integer-externs.GAxsNgHp/inputs.py.txt) · [Measurement driver](../2026-12-04-vm-integer-externs.GAxsNgHp/measure.py.txt)

~~~sh
python3 "$DRIVERS/inputs.py.txt" "$CHECKOUT" "$BASE_INSTALL" "$FIXTURES"
python3 "$DRIVERS/measure.py.txt" "$CHECKOUT" "$BASE_INSTALL" "$CANDIDATE_INSTALL" "$FIXTURES" "$FIXTURES" "$OUT/hardware" --cpu 4 --mode hardware
python3 "$DRIVERS/measure.py.txt" "$CHECKOUT" "$BASE_INSTALL" "$CANDIDATE_INSTALL" "$FIXTURES" "$FIXTURES" "$OUT/wall" --cpu 8 --mode wall
~~~
