# `medaka run` on twelve small scripts

**Status:** CLOSED RECORD.
**Date:** 2026-12-27
**Outcome:** improvement; five attempts rejected
**Sources:** baseline `0199fcdcb1dc8b38e8ef6ee244d89c5b2e739c29`; the candidate is the commit that adds this report
**Related work:** #5689; [library callbacks](../2026-12-25-vm-library-callbacks.9V1IJt/REPORT.md)

## Conclusion

A cached run of `println "hi"` takes 17.6 M user instructions in place of 52.7 M,
and the twelve scripts take 4% to 42% fewer (median 19%). User CPU fell in every
script, but the box was loaded and most of those differences are near its noise.
Outputs are equal on both arms. `medaka check` of the compiler takes 1.5% fewer
instructions and emitting it 1.1% fewer, with the same IR; the user time of
neither moved beyond noise.

String and integer keys are still compared through the dictionary: a cheaper
`mdk_string_compare` took most of what specialised copies promised.

## Method and controls

The scripts and the generator of their inputs are in `evidence/scripts/`; each runs
65 to 500 ms of user CPU on the baseline, so several are below the 0.2 s aimed at.
`evidence/bench.sh.txt` runs the two binaries in turn, nine times a script, each with
its own `MEDAKA_ROOT` and a warm run cache. Instructions are the least of the nine,
user CPU the median. Both binaries are `make medaka` development builds, linked from
units, on a shared 12-core x86_64 box at a load of about 10. Start-up is inside
every number.

## Results

| Script | M instructions | Change | User ms | Change |
|---|---:|---:|---:|---:|
| s00_hello | 52.7 → 17.6 | -66.5% | 13.4 → 5.1 | -61.9% |
| s01_words | 1281.3 → 1016.0 | -20.7% | 151.9 → 105.7 | -30.4% |
| s02_json | 927.6 → 785.9 | -15.3% | 106.7 → 105.6 | -1.0% |
| s03_csv | 957.8 → 739.1 | -22.8% | 114.1 → 100.1 | -12.3% |
| s04_sort | 3286.1 → 1899.7 | -42.2% | 495.7 → 375.8 | -24.2% |
| s05_walk | 442.9 → 338.2 | -23.6% | 66.4 → 60.0 | -9.5% |
| s06_regex | 1134.4 → 1087.2 | -4.2% | 161.3 → 146.4 | -9.2% |
| s07_report | 877.8 → 762.8 | -13.1% | 92.5 → 82.1 | -11.2% |
| s08_ints | 791.6 → 658.4 | -16.8% | 77.5 → 69.2 | -10.7% |
| s09_dedupe | 1589.1 → 1149.7 | -27.6% | 162.3 → 121.4 | -25.2% |
| s10_memo | 1110.2 → 781.9 | -29.6% | 128.7 → 110.8 | -13.9% |
| s11_diff | 800.6 → 679.1 | -15.2% | 129.2 → 113.8 | -11.9% |
| s12_table | 899.0 → 797.1 | -11.3% | 116.6 → 104.8 | -10.1% |

Share of the baseline's user instructions by cause, in percent
(`evidence/shares.txt` has both arms; one sample each 100,003 instructions):

```text
script        loop  entry  check    lib   dict    cmp  alloc  locks  other
s00_hello      0.0    0.8    2.0   23.2    1.6    2.4    8.4    0.4   61.2
s01_words     18.6   15.3    6.4   17.5    5.6   11.2    9.5    2.3   13.5
s02_json      24.9    6.7    8.5   19.1    1.4    1.8   14.4    1.6   21.4
s03_csv       37.3    7.0    8.4   10.0    2.5    7.8    7.4    1.0   18.8
s04_sort      37.7   19.6   13.7    3.4    1.0   12.1    4.6    0.3    7.2
s05_walk      15.7    7.3    2.9   14.2    1.2    6.8   12.4    2.7   37.3
s06_regex      5.9    5.1    3.1   46.4    0.6    6.0   12.6    2.3   18.0
s07_report    30.1    4.2   14.9    9.3    0.8    1.1   11.7    1.3   26.7
s08_ints      19.5   20.6    4.9    7.0    4.6   11.7    9.2    1.5   21.2
s09_dedupe    32.2   14.5    4.8   14.8    1.8    8.8    6.7    0.6   16.1
s10_memo      46.0    3.4    4.3    2.6    5.9   13.6    6.3    1.1   17.0
s11_diff       4.6    3.1    3.7   26.8    2.4   24.1   17.2    3.0   15.3
s12_table     25.3   10.3    6.8   14.8    5.4    3.0   11.3    2.8   20.0
```

`loop` is the bytecode loop and its stack, `entry` a library callback's entry into the
VM, `check` the tests of extern arguments and heap cells, `lib` precompiled library
code, `dict` dictionary slots, `cmp` string comparison and hashing, `alloc` allocation
and collection; `other` holds the runtime's string work, I/O and the loader. Start-up
is the first row's 52.7 M, spread over the columns: 2% to 12% of a script. Sampling
overstates `locks`; callgrind counts 0.2% to 0.4% of instructions there.

What changed, largest gain first:

- Start-up: the static cell rows are borrowed and indexed on the first lookup, the
  package's export rows are sorted when they are emitted, and extern tables that a
  cached run does not read are built on demand. `path.join` no longer scans a segment
  that has no slash to strip.
- A library callback is tried as a leaf when any path through it can finish as one,
  total externs included. One that cannot finish hands its frame to an execution,
  which goes on at the instruction where the leaf stopped (below).
- A saturated constrained call of a library function is an exact call, its arguments
  stay on the operand stack, and a total extern runs in place of its wrapper.
- Native closures and dictionaries proven since the last collection are not proven
  again; constructor arities are a hash table.
- `mdk_string_compare` compares eight bytes at a time.

### Callbacks that stop part of the way

The first form of the leaf dropped its work when it met an instruction it does not
run, and an execution began the callback again. A callback that calls a costly total
extern and then prints ran the extern twice. The leaf now hands over its locals, its
operands and its place. Five programs of that shape are `evidence/scripts/cb_*`; the
table has M user instructions, the least of three runs, start-up included, and
`evidence/callbacks.txt` has the raw numbers with peak memory.

| Program | Baseline | Leaf that restarts | Leaf that goes on | Against the baseline |
|---|---:|---:|---:|---:|
| cb_g1, reverses a long string, then prints | 1373.8 | 2395.8 | 1267.4 | -7.7% |
| cb_g2, joins and searches lines, then prints | 432.7 | 637.9 | 356.6 | -17.6% |
| cb_g3, searches a text, prints now and then | 440.8 | 437.0 | 303.0 | -31.3% |
| cb_d1, one call in six stops | 2132.4 | 2431.5 | 2088.4 | -2.1% |
| cb_m1, joins 600 MB of text | 288.5 | 402.2 | 248.5 | -13.9% |

The twelve scripts keep their gains: measured again, they take 4% to 42% fewer
instructions than the baseline (`evidence/callbacks.txt`). `stop_test` in
`test/vm/callback_test.c` counts the calls of an extern that comes before the stop and
wants exactly one for each element.

Peak memory of `cb_m1` is 1.20 GB in some runs and 2.38 GB in others, on the baseline
and on the leaf that goes on; the leaf that restarts took 2.37 GB in all three.

Rejected:

- Specialised copies of the `map` and `set` functions at `String` and `Int`: estimated
  from callgrind at no more than 6% of two scripts, against a larger package and a
  longer start. Not built.
- Fewer locks (lever 4): a libgc whose list refill keeps the lock in place of
  releasing it around each block. Instructions fell 0.2% to 0.8% in most scripts, and
  the cycles of three scripts moved both ways within 6%. Reverted.
- Merging the static cell rows by segment at registration: 31 M instructions of
  start-up in a development build, against 2.9 M for the hash table.
- On-demand opcode tables in `bc_isa`: 0.3 M of start-up, against a dependency for a
  module that is kept a leaf. Reverted.
- 64 places for prepared dictionaries: the larger program record stayed reachable
  from a stale stack word in the ownership test under
  `GC_ALL_INTERIOR_POINTERS=1`. The table keeps its 32 places, probed four deep.

## Evidence and validation

`evidence/bench.txt`, `evidence/shares.txt` and `evidence/check-and-emit.txt` are the
raw tables. The VM's C and Medaka suites, the split-package suite, the emitter
fixpoint, the typed IR goldens and the seed bootstrap passed. A test runs a program
whose own `Ord` and `Hashable` instances reverse and fold keys, on the VM and the
evaluator, and another checks string order against code points at every length to 28.
The four-engine differential and the full suite were left to CI.

## Limits and follow-up

- One machine, development builds. A release links the program whole and registers
  far fewer static cell tables, so its start-up gains less; that was not measured.
- `s06_regex` gained least: it is compiled library code and allocation.
- An out-of-memory stop inside a total extern run in place reports its caller's site.
