# Sharing repeated published schemes in module interfaces

Keep the existing interface format. A per-section dictionary reduced the size of the installed standard library's 58 module interface files by 22%. Decoding the 11 modules used by the four-import startup probe took 22% fewer instructions in isolation. On the installed CLI, the same optimization increased instructions by 6% under the default collector. This was an experiment on 1ff201df5. The reader and packer in this directory reproduce the experiment.

GHC's binary interface writer optionally shares types. Medaka's module sections also repeat types between published bindings, exported bindings and alternate schemes for standalone values. The trial replaces repeated, byte-identical published schemes with local dictionary indices. The reader decodes each shared scheme once, gives the first reference that copy and makes independent inference cells for subsequent references with freezePub. [GHC interface serialization](https://downloads.haskell.org/ghc/9.12.4.20260713/docs/libraries/ghc-9.12.4.20260713/src/GHC.Iface.Binary.html)

## Correctness and decoder cost

The packer rebuilt the byte extents and SHA-256 digests of the framed sections and their indices. Across 116 sections, file size fell from 3,816,129 to 2,961,834 bytes. Re-encoding each fully typed section in the original grammar yielded the same 3,722,374 bytes on both arms, SHA-256 fb2c13bc138cdf4a578975532314ee2a0a6c672cc7aac0b0db708ae693b0b055. A mutation probe checked that a quantified variable can repeat within one scheme while two bindings and two export positions have independent inference cells. Invalid dictionary indices and a malformed unused pool entry failed decoding.

The isolated probe decoded the four-import program's 11 dependency sections. Allocation fell from 36,998,000 to 28,646,720 bytes and median user instructions fell from 112,625,486 to 87,581,743 over five fresh processes. These numbers include neither startup nor the rest of the front end.

## Installed VM command

Two isolated installations used the identical candidate executable, stdlib sources and package. Only one installation's module interface files were packed. Each fresh process ran with MEDAKA_STRICT. Both arms produced the expected output, used the linked VM and lowered only the user module. Stage counters showed one parser invocation and one module typechecked. Sample order alternated. Timings on this shared Linux host were noisy, including on the Fibonacci-zero control which loaded no relevant dependency sections. [Installed samples](samples.tsv)

| Input | Median elapsed, 16 samples each | Median user instructions, 6 samples each | Median user cycles, 6 samples each |
|---|---:|---:|---:|
| Four imports | 309.94 → 312.10 ms | 883.92 → 938.02 M | 547.75 → 575.73 M |
| Fibonacci at zero | 90.01 → 123.00 ms | 231.38 → 231.38 M | 133.39 → 132.25 M |

Ten further pairs per GC setting ran the four-import case with GC_PRINT_STATS enabled. Both ordinary arms collected twice. In the first pair the compact arm reported mark-stack exhaustion, grew its mark stack to 8192 frames, and spent 23.5 ms in the second stop-the-world mark. The plain arm spent 13.8 ms there. Changing collector settings reversed the instruction result. [Collector samples](gc-samples.tsv)

| Setting | Collections per process | Plain, M instructions | Compact, M instructions |
|---|---:|---:|---:|
| Default | 2 | 884.05 | 938.13 |
| Two markers | 2 | 883.71 | 938.00 |
| One marker | 2 | 874.73 | 855.91 |
| 256 MiB initial heap | 1 | 844.16 | 816.06 |

## Reproduce the installed comparison

Use a disposable checkout of 1ff201df5 on Linux. Apply the reader patch, build the CLI, and copy the binary, emitter, runtime directory and generated stdlib to two empty installation directories. The two directories can share hard links. The packer replaces each changed file atomically. It checks the original extent and digest of every section, round-trips the text and emits fresh extents and digests before writing its private compact copy. This prototype uses the existing header version only for a controlled comparison.

```sh
git apply --unidiff-zero "$REPORT/direct-reader.diff.txt"
JOBS=1 MEDAKA_CODEGEN_JOBS=1 make medaka
mkdir "$PLAIN" "$COMPACT"
cp -a medaka medaka_emitter runtime stdlib "$PLAIN/"
cp -al "$PLAIN/." "$COMPACT/"
python3 "$REPORT/pack.py.txt" "$COMPACT/stdlib"
probe="$PWD/test/stage_count_fixtures/startup4.mdk"
for install in "$PLAIN" "$COMPACT"
do
  MEDAKA_STRICT=1 MEDAKA_ROOT="$install" perf stat -e instructions:u,cycles:u "$install/medaka" run --engine=vm "$probe"
done
```

With a cold process and ordinary GC settings the extra marking outweighed the decoder savings. These samples cover one import workload and a startup control. They do not measure other interface encodings or a long-lived compiler session.
