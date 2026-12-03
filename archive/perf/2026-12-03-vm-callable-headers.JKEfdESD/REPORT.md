# Identifying a callable from its closure header

The VM reads the closure vector to select the bytecode, native adapter or compiled closure validator. Each validator still checks the representation it owns. A partial application checks its saved argument count and its underlying closure. The selected route avoids two failed VM ownership probes when compiled Medaka passes a regular function to the interpreter.

On generic Fibonacci 25, the installed CLI retired 2.66 billion user instructions, down from 2.90 billion on both CPUs. Wall time was 230 to 231 ms on CPU 8 and 233 to 227 ms on CPU 10. Explicitly typed Fibonacci retired 322 million instructions in both builds. A run of the SQLite parser's 137 cases retired about 7.09 billion in both builds. Wall measurements include process startup and checking. [CPU 8 samples](installed-cpu8.tsv) · [CPU 10 samples](installed-cpu10.tsv)

| SQLite execution, 128 repetitions | CPU 8 before → after | CPU 10 before → after |
|---|---:|---:|
| Parse | 101.3 → 78.9 ms | 68.9 → 66.4 ms |
| Scan | 493.3 → 431.1 ms | 376.7 → 356.9 ms |
| Parse and scan | 591.3 → 576.6 ms | 471.3 → 451.6 ms |

These are medians of seven randomly interleaved rounds per CPU, timed inside the application. Python's SQLite implementation supplied both expected counts. The same program also ran under the native backend. A standalone runner using the same bytecode in both builds showed more variable wall times, including a slower scan. Callgrind counted 1.7% fewer VM instructions in the scan and 9.8% fewer in generic Fibonacci. For CRC-32 the scoped instruction counts differed by less than 0.01%. The installed 256 KiB checksum took 215 and 209 ms and matched Python's zlib result. [SQLite CPU 8](sqlite-cpu8.tsv) · [SQLite CPU 10](sqlite-cpu10.tsv) · [CRC-32](crc-cpu10.tsv) · [Scoped instruction counts](callgrind.tsv)

## Reproduction

The parent was `75b550d01c7cb37f8365438b1f8d939c6bf0a976`. The two installed CLI SHA-256 values were `866177bc889c680cb2f198084728dbcab92d0cd916adf76efde608a27019e68f` and `84a8c5818f75355c45fc00b89ebd8d27a3c5edcab2a9e64646f442e60df9889a`. Each installation had 60 generated interfaces. The drivers require the linked package and check program output on each run. Run each comparison on one CPU at a time with the two installation directories, the checkout and a scratch directory. The kernel drivers also take their checked-in fixture just before the scratch directory. [Installed CLI driver](../2026-12-02-static-cell-lookup.n1pWgAmi/measure.py.txt) · [SQLite driver and fixture](../2026-12-02-resolved-native-frames.ub6z1S/REPORT.md) · [Checksum driver and fixture](../2026-12-02-prelinked-native-calls.reysi9oy/REPORT.md)

The bytecode tests passed all 56 cases, including partial applications and native callbacks. CLI parity passed all 12 checks. Memcheck found zero invalid accesses in the generic Fibonacci smoke run with undefined-value and leak reporting disabled.
