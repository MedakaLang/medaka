# Hardware SHA-256 for stdlib interface verification

On an AMD EPYC 9645 with SHA and SSSE3, the linked VM retired 12.9% fewer instructions on the four-import probe. The runtime selects the block compressor once per process. The scalar compressor covers other processors and shares padding and digest output with the accelerated path.

## Whole-process startup

The control is commit `fb6263e06`, which includes the scalar loop optimisation. The candidate adds the x86-64 SHA instructions. The four-import program parsed and typechecked one module in both arms, printed `hi` and exited successfully.

| Engine | Scalar instructions | Hardware instructions | Scalar elapsed | Hardware elapsed |
|---|---:|---:|---:|---:|
| Linked VM | 1,195,418,246 | 1,040,886,310 | 256.2 ms | 236.7 ms |
| Eval | 1,470,821,856 | 1,220,397,160 | 325.5 ms | 307.0 ms |

Build each arm with `make medaka`. Run `./medaka run --engine vm test/stage_count_fixtures/startup4.mdk` and repeat with `--engine eval`. Each fresh process had its own installation as `MEDAKA_ROOT`, with `MEDAKA_STRICT=1`, `MEDAKA_VM_LINK=require` and `GC_INITIAL_HEAP_SIZE=2147483648`. Arm order alternated on CPU 9 of the shared x86-64 Linux build box. The table gives median elapsed time from nine runs and median `perf stat -e instructions:u` from five separate runs. The four-import goal remains under 100 ms. [Individual samples](samples.json)

## Digest and dispatch controls

The compression workload hashed 2.1 MiB of interface data 24 times. Three hardware runs retired 337.6 million instructions each. The scalar runs retired 2.60 billion each. The compressor implements the four-word message schedule and paired rounds described in the [Intel SHA instruction reference](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sha-extensions.html).

The runtime's complete padding and output path matched Python `hashlib.sha256` for 266 binary messages. Lengths covered every byte count from 0 through 256, both sides of 512 and 1,024 bytes, and messages up to 200,000 bytes. Clang at `-O0` and `-O2`, GCC at `-O2` and a GCC address/undefined-behavior sanitizer build selected hardware. The same dispatch code selected scalar in QEMU's x86-64 Nehalem model. A statically compiled AArch64 run used scalar and matched all 266 digests. The repository's seven `sha256_fast_test` cases also compare against FIPS vectors and the independent Medaka implementation.
