# SHA-256 cost during interpreter startup

Clang unrolling the SHA-256 message schedule four rounds at a time and the
compression loop eight rounds at a time reduced whole-process instructions
for four-import startup by 5.3% on the linked VM and 6.7% on eval. Both
engines printed `hi`, parsed one module and checked one module. The VM still
exceeds the 100 ms startup target in MedakaLang/medaka#4792.

| Engine | Parent instructions | Unrolled instructions | Parent time | Unrolled time |
|---|---:|---:|---:|---:|
| Linked VM | 1,262,400,124 | 1,195,410,337 | 338.8 ms | 300.6 ms |
| Eval | 1,576,942,783 | 1,470,811,528 | 401.4 ms | 397.8 ms |

Each timing covers a fresh process through exit. Nine timing samples and five
separate instruction samples per arm alternate order on CPU 9 of the shared
Linux x86-64 build host. The table reports medians. [Samples and stage counts](samples.json)

## Reproduction

Build parent `cfd605ed2f38c0dfe20305e4b32eb50869d72878` and this revision
in separate worktrees with `make medaka`, using their own matching stdlib files
and Clang 21.1.8. In each tree, run both commands with `ENGINE=vm` and again
with `ENGINE=eval`.

```sh
export MEDAKA_ROOT="$PWD" MEDAKA_STRICT=1 MEDAKA_VM_LINK=require
export GC_INITIAL_HEAP_SIZE=2147483648
taskset -c 9 ./medaka run --engine "$ENGINE" test/stage_count_fixtures/startup4.mdk
taskset -c 9 perf stat -x, -e instructions:u ./medaka run --engine "$ENGINE" test/stage_count_fixtures/startup4.mdk
```

Verify stage counts in a separate process with `MEDAKA_STAGE_COUNTS=1`.
The initial Callgrind profile attributed 240,179,808 of 1,265,875,878 user
instructions to the compression function. An isolated hash of 2,107,494 bytes
from the fixture's eleven stdlib modules, repeated 24 times, dropped from
3.54 billion to 2.60 billion instructions. The two binaries also produced the
same SHA-256 as Python's hashlib for those bytes under AArch64 emulation.
Native AArch64 timing remains unmeasured.
