# Hex encoding during VM startup

The compiler qualifies a symbol with the hex-encoded UTF-8 bytes of its module name. Its private encoder and the standard library both previously built intermediate character lists. The compiler now calls the library encoder, which fills a byte buffer with the two ASCII digits of each input byte.

On the installed four-import VM command this saved 3.79 million user instructions out of 849.31 million. Elapsed time varied across CPUs. On CPU 10 the median changed from 215.78 to 214.75 ms, on CPU 6 from 211.73 to 213.74 ms and on CPU 9 from 218.17 to 216.69 ms. Fibonacci at zero used 241.48 and 241.16 million instructions respectively on CPU 10. Its elapsed time increased on all three CPUs, by 0.3 to 4.2 ms. The host was shared. [CPU 10 samples](installed.tsv) · [CPU 6 and 9 samples](repeat.tsv)

Build parent `cf55a7a5a76c87d676154823ea2caad2ea2b7154` and this change. Install each binary, emitter, runtime and stdlib into its own directory, set `MEDAKA_ROOT` to it and run `medaka interface write --stdlib`. Each arm had 59 interfaces. Run `medaka run --engine=vm` with the absolute path to `test/stage_count_fixtures/startup4.mdk` or to the Fibonacci program with argument zero. Both arms parsed and typechecked one source module, lowered only user code and produced the expected output. CPU 10 ran 15 alternating elapsed pairs and seven separate hardware-counter pairs. CPUs 6 and 9 each ran 25 randomized elapsed pairs after two warmup pairs. Every sample started a fresh process with default collector settings. [Fibonacci workload](../2026-11-30-linked-vm-acceptance.Ik3BNp/REPORT.md)

| Module name for 12,000 symbol pairs | Parent allocation | New allocation |
|---|---:|---:|
| Empty | 2.34 MB | 3.68 MB |
| `frontend.resolve` | 20.01 MB | 5.03 MB |
| `λ.漢🐟` repeated 16 times | 179.55 MB | 17.12 MB |

Build the probe as a compiler entry from each tree with the same host compiler and that tree's stdlib. Pass each module name as its single argument and alternate the binaries on one CPU. Allocation covers the loop constructing 12,000 qualified names with distinct numeric suffixes. The native probe also prints one qualified name and all 256 byte values encoded in both cases. We checked these against Python's UTF-8 and hex encoders. The VM and tree-walker separately passed the all-byte, mixed Unicode with an embedded zero, and empty-string cases. [Probe](probe.mdk.txt) · [Native samples](symbols.tsv)
