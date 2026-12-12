# Native file buffering and copy memory

**Status** — completed on Debian x86-64, 2026-11-23, with clang 21.1.8. The baseline is queue commit `ef422eda9e1df1fe6db29d112082d2d27dbf4e35`. The candidate is the file implementation committed with this report.

## Results

| Native workload | Observation |
| --- | --- |
| 65,536 one-byte writes, then one-byte reads to EOF | Eight kernel writes and nine kernel reads on the fixture, including the final EOF read. The program reported 65,536 bytes. |
| Copy 256 MiB with a 448 MiB address-space limit | The candidate copied every byte. Peak process RSS was about 2.5 MiB. The queue baseline failed its first 256 MiB allocation. |

The copy stages the source in temporary storage before opening the destination. Its process memory stays bounded, while temporary storage grows with the source. The host can place that storage on a memory-backed filesystem. Wasm uses its whole-file host calls and has a different memory profile.

## Reproduce

Run the following from the repository root on Linux. The copy check uses GNU time and `RLIMIT_AS`. The syscall count uses strace restricted to the fixture. Creating the empty file first lets strace resolve its path.

```sh
probes=archive/perf/2026-11-23-stdlib-io.RIHmzI
work=$(mktemp -d)
make medaka
MEDAKA_STRICT=1 ./medaka build "$probes/file_bench.mdk" -o "$work/file-bench"
MEDAKA_STRICT=1 ./medaka build "$probes/copy.mdk" -o "$work/copy"
touch "$work/data"
strace -f -qq -c -P "$work/data" -e trace=read,write "$work/file-bench" "$work/data" 1 65536
python3 "$probes/check_copy.py" "$work/copy" --large
```

The copy check holds Boehm GC at one marker thread and sets its initial heap to 1 MiB. It checks ordinary binary data, replacing longer and empty files, destination preservation on source failure, and same-path, hard-link and symlink behavior before the large copy. It compares the complete output and reads peak RSS from the child process. To reproduce the baseline, build the same copy program with a compiler rebuilt on the baseline, then run the same Python command against that binary.

Each reported syscall or memory measurement is one complete run. These measurements describe syscall batching and process memory on this host. They do not establish a throughput threshold.
