# Compiler emission: indexed kind and predicate-scope lookup

**Status:** DRAFT — broad validation pending.
**Date:** 2026-11-10 UTC
**Outcome:** Corrected candidate reduced instructions and Boehm allocation; broad validation pending.
**Sources:** Baseline `7e0e0db3ebac5c54c1a3602c4c5c78cae868fba0` (compiler and stdlib source also match `5e262607f17428621529f5d9168380c9395bd8a9`); corrected candidate is the baseline plus [kind-scope-candidate.patch](kind-scope-candidate.patch).
**Related work:** [Compiler build census](../2026-11-10-compiler-build-census.R8ICYv/REPORT.md).

## Conclusion

The corrected candidate reduced whole-CLI emitter instructions by 13.30% and cumulative Boehm allocation by 6.05% on this workload, while emitting byte-identical LLVM. It falls short of the 15% instruction target. A prior candidate was rejected after a same-name cubic scaling regression; the corrected helper was separately tested on the problematic shape. Broad validation remains pending.

## Method and controls

The workload is the complete compiler CLI emission: `medaka_emitter` reads `stdlib/runtime.mdk`, `stdlib/core.mdk`, `compiler/driver/medaka_cli.mdk`, with `compiler` and `stdlib` as module roots. Both arms must read the same immutable source snapshot, currently machine-local `/tmp/medaka-build-profile-033c9f1/source-current` made from the baseline source. Paths enter emitted source locations; changing the snapshot path breaks the exact comparison.

Use a two-generation rebuilt emitter for each arm. Baseline binary SHA-256 was `0212ad9e9b012eb05015fc1487e98a84cb029a9768604977c0d1f1926d3229a8`; corrected candidate was `6307eeb747ed27ca0db0f87e9fdb0d374f33f890b83feb1159a241797e34de09`. Pin `GC_INITIAL_HEAP_SIZE=2147483648` and `GC_MARKERS=1`. Count emitter instructions with Valgrind Cachegrind, cache and branch simulation disabled; this excludes clang and the build orchestration. Run the native allocation measurement separately with the same emitter arguments, snapshot and heap settings. The baseline generation log and raw profiles are machine-local under `/tmp/medaka-build-profile-033c9f1/` and are not durable evidence.

For each arm, with absolute paths in `EMITTER`, `SNAPSHOT`, and `OUT`:

```sh
GC_INITIAL_HEAP_SIZE=2147483648 GC_MARKERS=1 \
  valgrind --tool=cachegrind --cache-sim=no --branch-sim=no \
  --cachegrind-out-file="$OUT.cg" "$EMITTER" \
  "$SNAPSHOT/stdlib/runtime.mdk" "$SNAPSHOT/stdlib/core.mdk" \
  "$SNAPSHOT/compiler/driver/medaka_cli.mdk" \
  "$SNAPSHOT/compiler" "$SNAPSHOT/stdlib" > "$OUT.ll" 2> "$OUT.err"
```

For cumulative Boehm allocation, compile [gc_total_probe.c](gc_total_probe.c) and run [run_gc_total.py](run_gc_total.py) with the same arguments:

```sh
cc -shared -fPIC -O2 -o /tmp/gc_total_probe.so gc_total_probe.c -ldl
python3 run_gc_total.py /tmp/gc_total_probe.so "$OUT.native.ll" "$OUT.native.err" \
  "$EMITTER" "$SNAPSHOT/stdlib/runtime.mdk" "$SNAPSHOT/stdlib/core.mdk" \
  "$SNAPSHOT/compiler/driver/medaka_cli.mdk" \
  "$SNAPSHOT/compiler" "$SNAPSHOT/stdlib"
```

The probe is specific to Linux x86-64 ELF PIE executables with unstripped static Boehm symbols; its wrapper validates symbol offsets and executable identity. It measures cumulative Boehm allocation, not libc allocation, live heap, peak RSS or wall time. Compare output LLVM bytes between arms and between native and Cachegrind runs. Repeat native measurements before claiming deterministic allocation.

## Results

| Workload | Metric and unit | Before | After | Change |
|---|---|---:|---:|---:|
| Whole CLI emission | Cachegrind Ir | 268,173,233,244 | 232,495,689,299 | −13.30% |
| Whole CLI emission | Boehm cumulative allocated bytes | 38,341,128,744 | 36,022,207,280 | −6.05% |

Baseline native LLVM, corrected candidate native LLVM, and both corrected-candidate and baseline Cachegrind LLVM were byte-identical, SHA-256 `8529621671398de7f7b45c4b8cdbc1807fce55db0f34b7a613f24d111f7b3d55`. The allocation baseline is the mean of two runs; the corrected candidate is one run. Each instruction count is one run; neither metric is a wall-time estimate.

The [rejected cubic candidate](rejected-cubic-candidate.patch) measured 231,967,470,092 Ir (−13.50%) and 35,989,460,832 Boehm bytes (one run). An [earlier candidate](intermediate-candidate.patch) measured 231,700,560,453 Ir and a two-run mean of 35,989,264,944 bytes. These measurements do not describe the corrected candidate.

A separate same-name scaling probe built the corrected production helper and called it 100 times with 512 and 1,024 generated owners. It measured 36,358,945 and 65,584,835 Ir (1.804×), and 1,699,808 and 3,338,208 allocated bytes (1.964×). Instruction counts include one plan construction and output; allocation snapshots exclude setup and include result-length measurement. Both runs returned the expected 100 rows. These observations apply to this workload, not every possible scope; scratch source and binary are machine-local under `/tmp/medaka-build-profile-033c9f1/scope-ir`. The probe binary was built from the scratch `types/tc_elab_test.mdk` with `medaka build`; its production module matched the corrected source. Each instruction arm used `GC_INITIAL_HEAP_SIZE=2147483648 GC_MARKERS=1 valgrind --tool=cachegrind --cache-sim=no --branch-sim=no --cachegrind-out-file=<output> /tmp/medaka-build-profile-033c9f1/scope-ir-probe <512-or-1024>`. The probe binary is not durable evidence.

## Evidence and validation

The corrected candidate passed 68 affected elaboration tests. For the rejected candidate, before a subsequent test-only change, it passed 67 affected elaboration tests; the earlier candidate passed 29 global and 28 environment tests, and `make check-self`. The original `test/typecheck_compiler_source.sh` run completed its first two checks cleanly (CLI and all 71 entries), then failed its policy check because a test helper explicitly matched `OriginUnresolved`. The helper was changed to explicit builtin/module arms and a wildcard, and formatting and lint passed; the remaining policy and elaboration checks were then rerun from the same source-check script and passed, completing source validation using the original first two checks and the resumed suffix. The affected elaboration test rerun then passed all 67 tests. The test-only edit is excluded from the compiler source fingerprint and did not change production sources measured here.

Local preflight built its derived oracles and passed `diff_compiler_must_fail`, `diff_interface_onoff`, and `diff_compiler_dict_semantics`. It was deliberately terminated (exit 143) during `diff_compiler_dict_semantics_permute` to limit shared-box use; this was not a completed or green preflight run. The remaining gates were not run locally; these checks predate the correction.

The GC probe and wrapper are retained beside this report. The corrected candidate patch SHA-256 is `ce74bc506a5e313331a90f8f0f2950b50e1c7e6719d5461b5d7ff8e3548740a2`. The measured candidate LEG A golden diff adds ten lines and deletes none. The architecture census recorded `tc_elab.mdk` growing from 1,992 to 2,111 lines and its sibling test from 1,268 to 1,407; `typecheck.mdk` did not grow, and the change adds no global state or dependencies. A formatting residual was reproduced and matched existing issue #4896. Broad validation of the corrected candidate remains pending.

## Limits and follow-up

This measures compiler-side LLVM emission only; it excludes LLVM compilation/linking, binary-cache hits and other build stages. Instruction counts do not measure memory stalls or time, and Boehm bytes do not measure retained memory. A result on this fixed compiler-source graph does not establish scaling on other programs. Do not compare the earlier census instruction total directly: it used a different binary and input path.
