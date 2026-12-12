# Stack use when a tail call finishes a partial application

The native compiler now completes one million tail calls through a runtime-created partial application. With the previous runtime path, x86-64 stack use grew from 0.84 MB at 300 calls to 12.22 MB at 30,000. The new path used 0.76 MB at both 3,000 and 30,000 calls. The direct control stayed near 0.73 MB in both builds. Each program printed 42. This addresses the native partial-application case in MedakaLang/medaka#4789.

## Reproduction

Copy [entry.mdk.txt](entry.mdk.txt) to `entry.mdk`. The source chooses the underlying function at runtime. A higher-order helper applies its first argument, and a separate caller supplies its final argument in tail position. This forces the native runtime to flatten a real partial closure. The direct control uses the same argument parser and result.

Build the emitter in each checkout with `FORCE_EMITTER_REBUILD=1 make medaka`. On x86-64 Linux, emit complete LLVM and link both programs with Debian clang 21.1.8 using the same flags. Each build uses its own runtime and stdlib.

```sh
./medaka_emitter stdlib/runtime.mdk stdlib/core.mdk "$probe/entry.mdk" "$probe" stdlib > "$probe/entry.ll"
clang-21 -O2 -fno-lto -pthread -Iruntime "$probe/entry.ll" runtime/medaka_rt.c runtime/medaka_process.c runtime/vm/*.c -lgc -lm -o "$probe/native"
valgrind --tool=massif --stacks=yes --heap=no --time-unit=i "$probe/native" indirect 30000
```

Use the maximum `mem_stacks_B` sample. Repeat at 300 and 3,000, then change `indirect` to `direct`. The comparison used control `9a5c661b1` and the candidate on `e34c6a962`. The two bases have byte-identical native backend and runtime sources. The complete measurements are in [stack.tsv](stack.tsv).

| Indirect calls | Parent stack bytes | Candidate stack bytes |
| ---: | ---: | ---: |
| 300 | 839,208 | 730,568 |
| 3,000 | 1,880,232 | 756,696 |
| 30,000 | 12,224,808 | 756,256 |

For this program the LLVM text went from 631,930 to 628,974 bytes. The linked executable's text went from 241,612 to 242,620 bytes. The two-argument shape shares one slow entry across all sites with that argument count.

The executable supplies its own adapter table as static data. Programs with no reachable tail-vector lookup can discard it at link time. With the shared collector used by `test/diff_compiler_emitted_code_floor.sh`, the `fib` executable stayed at 22,992 bytes and `bintrees` went from 25,336 to 25,328 bytes. Both passed the existing byte and instruction ceilings.

## Cross-engine and arity checks

Six signatures took 2, 7, 9, 17, 33 and 38 arguments. Each saved all but the last argument in one or two runtime partial applications. The final iteration selected a different function and computed a position-weighted sum to check the restored arguments. The cases cross the native register boundary and the 32-word local flattening buffer. All 56 combinations of arity, target, depth and optimization level returned the expected value. Native x86-64 and emulated AArch64 each completed one million calls at arities 2 and 33 with `-O0` and `-O2`. Results are in [arities.tsv](arities.tsv).

For AArch64, the generated LLVM and runtime were compiled with clang 21, `--target=aarch64-linux-gnu --gcc-toolchain=/usr`, and Debian's arm64 Boehm GC 8.2.8. The binaries ran under `qemu-aarch64 -L /usr/aarch64-linux-gnu`. The two-argument million-call program also printed its expected value on the linked VM and on WasmGC under Node. The [native space laws](../../../docs/spec/EMITTER-SEMANTICS.md#6-space-and-tail-call-laws) describe which call sites still require a return conversion.
