# Allocation to read the first line of a file

Reading the first line through `file.readLine` allocated 98,288 bytes at
each measured file size. The whole-file `io.readLines` allocated fewer bytes on
the smallest input. Its allocation grew to 6,303,824 bytes on the largest.

| Bytes after the first CRLF, excluding the final LF | Buffered first line | Whole-file read and list head |
| ---: | ---: | ---: |
| 8,192 | 98,288 | 36,944 |
| 131,072 | 98,288 | 405,584 |
| 2,097,152 | 98,288 | 6,303,824 |

The figures are bytes allocated during one open, read and close on Debian
x86-64 with clang 21.1.8. Both arms use the same native binary. Each file
has two lines so the line count and the first answer stay fixed. The suffix
consists of ASCII letters. The probe samples `allocBytes` immediately
before and after the operation and checks the returned line. Each cell is
the median of five fresh processes with one GC marker thread. Allocation
counts do not measure peak resident memory or full-file throughput.

## Reproduce

From the revision introducing `file.readUntil`, based on
`2a048ad32e2f3b5d4d386ac6392ff59fc84f32fd`, run from the repository root.

```sh
make medaka
work=$(mktemp -d)
MEDAKA_STRICT=1 ./medaka build archive/perf/2026-11-24-first-file-line.1faNK1/first.mdk -o "$work/first"
for size in 8192 131072 2097152; do
  python3 -c 'from pathlib import Path; import sys; Path(sys.argv[1]).write_bytes(b"first line\r\n" + b"s" * int(sys.argv[2]) + b"\n")' "$work/data" "$size"
  for mode in stream whole; do
    for run in 1 2 3 4 5; do
      GC_MARKERS=1 "$work/first" "$mode" "$work/data"
    done
  done
done
```
