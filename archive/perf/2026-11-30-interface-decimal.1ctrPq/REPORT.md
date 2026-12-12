# Reading decimals in linked module syntax

The cursor reader retired 10.9% fewer instructions while decoding 2,091 declarations from eleven shipped stdlib syntax files. It reads the first digit once and tests overflow against the quotient and remainder of the least representable integer. It keeps the position of the first error, including the different positions reported for signed overflow and a positive value whose negation alone fits.

| Reader | Median user instructions | Allocated bytes |
| --- | ---: | ---: |
| Parent at `d012dd60d` | 72,616,776 | 10,544,176 |
| Overflow cutoff alone | 69,731,090 | 10,544,176 |
| Single-pass reader and cutoff | 64,687,379 | 10,544,176 |
| Same loop nested in the caller | 79,542,092 | 18,671,536 |

The top-level loop carries the cursor and sign as arguments. Nesting the loop made the native compiler allocate a closure on each recursive call. Both single-pass forms produced the same declaration count. The [reader samples](reader.tsv) cover three processes per arm and five for the nested loop.

## End-to-end four-import startup

| Engine | Parent instructions | Candidate instructions | Parent median ms | Candidate median ms |
| --- | ---: | ---: | ---: | ---: |
| Linked VM | 952,141,840 | 944,277,592 | 158.954 | 165.452 |
| Eval | 1,134,199,416 | 1,114,429,902 | 193.341 | 196.750 |

Both engines printed `hi`, parsed once and typechecked one module per process. Both retired fewer instructions. Elapsed medians increased on this shared host, and the linked VM exceeded the 100 ms target. Nine elapsed samples and five hardware-counter samples per arm alternated order on CPU 7. The control had the same compiler sources as `d012dd60d`. [Raw startup samples](startup.json)

## Reproduction

Build each checkout with `make medaka`. Pin the process to one CPU, set `MEDAKA_ROOT` to the checkout and compare the two engines using the same startup fixture.

```sh
env MEDAKA_STRICT=1 MEDAKA_VM_LINK=require GC_INITIAL_HEAP_SIZE=2147483648 \
  taskset -c 7 perf stat -e instructions:u ./medaka run --engine vm test/stage_count_fixtures/startup4.mdk
```

For the isolated measurement, copy the [reader program](reader.mdk.txt) into the compiler's entries directory in a disposable checkout. Build it with `medaka build` and pass the same eleven files to both executables in this order.

```bash
env GC_INITIAL_HEAP_SIZE=268435456 taskset -c 8 perf stat -e instructions:u \
  ./reader stdlib/{string,io,list,path,fs,array,u8,bytes,regex,json,map}.mdkd
```

The collector readings bracket reading the files and decoding their declarations. Hardware instruction counts cover the process. A separate comparison ran both cursor implementations on 5,652 inputs including signed bounds, long leading-zero runs, invalid delimiters and Unicode. It compared values, byte offsets and the result of advancing and reading again after failure.
