# Allocation to read the first grapheme

On Debian x86-64 with clang 21.1.8, taking the first cluster through
`grapheme.lazySplit` allocated 8,176 bytes at each input size. Calling
`grapheme.split` and taking the head allocated more as the string grew.
Both paths returned the same two-codepoint cluster, the letter a followed
by a combining acute accent.

| Input clusters | Lazy prefix, allocated bytes | Eager split, allocated bytes |
| ---: | ---: | ---: |
| 512 | 8,176 | 145,232 |
| 8,192 | 8,176 | 2,229,440 |
| 131,072 | 8,176 | 35,654,880 |

Each entry is the median of five native processes using the same binary.
The probe constructs the input before sampling `allocBytes` and checks the
answer after the second sample. The lazy arm materializes a one-element list
with `seq.toList (seq.take 1 ...)`, so its measurement includes that cost.
The caller retains the original string in both cases. The figures measure
bytes allocated during the first-cluster operation.

## Reproduce

Use the queue revision that introduced `seq`, based on
`806ada5464d1af31cfa77ac3e357dd9d053034f9`. Run from the repository root.

```sh
make medaka
probes=archive/perf/2026-11-24-lazy-graphemes.ntvGLs
work=$(mktemp -d)
MEDAKA_STRICT=1 ./medaka build "$probes/prefix.mdk" -o "$work/prefix"
for groups in 256 4096 65536; do
  for mode in lazy eager; do
    for run in 1 2 3 4 5; do
      GC_MARKERS=1 "$work/prefix" "$mode" "$groups"
    done
  done
done
```

Each group has two grapheme clusters. The eager arm uses the existing
`grapheme.split` implementation from the base revision.
