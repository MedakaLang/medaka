# Allocation while decoding an HTTP query component

Using the shared percent codec reduced native allocation for a 2,304-byte
query value from 97,600 to 30,816 bytes when every byte was escaped. The
same value written literally went from 27,376 to 6,992 bytes.

| Decoded bytes | Literal, before | Literal, after | Escaped, before | Escaped, after |
| ---: | ---: | ---: | ---: | ---: |
| 96 | 4,144 | 4,032 | 8,032 | 3,952 |
| 768 | 17,184 | 3,072 | 39,088 | 10,800 |
| 2,304 | 27,376 | 6,992 | 97,600 | 30,816 |

Each cell is the median of five fresh native processes on Debian x86-64
with clang 21.1.8 and one GC marker thread. The probe parses the HTTP
request before sampling `allocBytes`, measures one `parseTargetQuery`,
and verifies the decoded name, value and path after the second sample.
The value repeats `abc`, written either literally or as `%61%62%63`.
The figures include the query parser's delimiter scan and text validation.
They measure allocation within the sampled call. Small readings vary with
the allocator's block accounting.

## Reproduce

Use separate worktrees for the parent revision
`02b762f57cf5f428be31977d35de6427e6e10bcd` and the revision introducing
`stdlib/percent.mdk`. Set `base` and `candidate` to their absolute paths.

```sh
probe="$candidate/archive/perf/2026-11-24-http-percent.TUdDro/query.mdk"
out=$(mktemp -d)
for tree in "$base" "$candidate"; do
  make -C "$tree" medaka
  MEDAKA_STRICT=1 "$tree/medaka" build "$probe" -o "$out/query"
  for mode in plain escaped; do
    for groups in 32 256 768; do
      for run in 1 2 3 4 5; do
        GC_MARKERS=1 "$out/query" "$mode" "$groups"
      done
    done
  done
done
```
