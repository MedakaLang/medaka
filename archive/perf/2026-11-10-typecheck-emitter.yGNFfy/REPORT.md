# Compiler emission: indexed kind and predicate-scope lookup

**Status:** CLOSED RECORD.
**Date:** 2026-11-10 UTC
**Outcome:** Instruction-count and cumulative Boehm-allocation improvements; CI validation pending.
**Sources:** Baseline `7e0e0db3ebac5c54c1a3602c4c5c78cae868fba0` (compiler and stdlib source also match `5e262607f17428621529f5d9168380c9395bd8a9`); candidate is the exact baseline plus [kind-scope-candidate.patch](kind-scope-candidate.patch).
**Related work:** [Compiler build census](../2026-11-10-compiler-build-census.R8ICYv/REPORT.md).

## Conclusion

On the fixed whole-CLI emission workload, the candidate reduced emitter instructions from 268.17 billion to 231.97 billion (13.50%). The generated LLVM was byte-identical between the Cachegrind arms. The candidate uses the existing parameter-kind index at ten lookups and builds graph-local owner indexes for predicate-scope membership. The final candidate used 6.13% less cumulative Boehm allocation than the mean of two baseline runs; the final value is from one run. The instruction result narrowly missed the session target of 15%; no broader polarity-state change was taken solely to reach that threshold. CI validation remains pending.

## Method and controls

The workload is the complete compiler CLI emission: `medaka_emitter` reads `stdlib/runtime.mdk`, `stdlib/core.mdk`, `compiler/driver/medaka_cli.mdk`, with `compiler` and `stdlib` as module roots. Both arms must read the same immutable source snapshot, currently machine-local `/tmp/medaka-build-profile-033c9f1/source-current` made from the baseline source. Paths enter emitted source locations; changing the snapshot path breaks the exact comparison.

Use a two-generation rebuilt emitter for each arm. Baseline binary SHA-256 was `0212ad9e9b012eb05015fc1487e98a84cb029a9768604977c0d1f1926d3229a8`; candidate was `4e449b1907fce5a80d265b2904fcda3fa1a107671c15ad076aed625ae4468c85`. Pin `GC_INITIAL_HEAP_SIZE=2147483648` and `GC_MARKERS=1`. Count emitter instructions with Valgrind Cachegrind, cache and branch simulation disabled; this excludes clang and the build orchestration. Run the native allocation measurement separately with the same emitter arguments, snapshot and heap settings. The baseline generation log and raw profiles are machine-local under `/tmp/medaka-build-profile-033c9f1/` and are not durable evidence.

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
| Whole CLI emission | Cachegrind Ir | 268,173,233,244 | 231,967,470,092 | −13.50% |
| Whole CLI emission | Boehm cumulative allocated bytes | 38,341,128,744 | 35,989,460,832 | −6.13% |

Baseline native LLVM, final native LLVM, and both final and baseline Cachegrind LLVM were byte-identical, SHA-256 `8529621671398de7f7b45c4b8cdbc1807fce55db0f34b7a613f24d111f7b3d55`. The allocation baseline is the mean of two runs; the final candidate is one run. Each instruction count is one run; it is not a wall-time estimate. Of 36.21 billion fewer instructions, named `GC_*` exclusive functions account for 18.79 billion and all other functions for 17.42 billion. Exclusive map functions fell 4.28 billion, and `lookupTab` plus `tabKeyEq` fell 11.03 billion; these buckets are subsets of non-GC instructions, not additional savings. GC work may be triggered in a later phase than the allocation that caused it.

An [intermediate candidate](intermediate-candidate.patch) measured 231,700,560,453 Ir (−13.60%), and native allocation repeats were 38,341,126,048 and 38,341,131,440 bytes before versus 35,989,260,368 and 35,989,269,520 bytes after (means −6.13%). Its two native LLVM outputs matched the baseline hash. This is not the final candidate: the final source restores the two original private signatures and captures an immutable graph plan in the local traversal; its native allocation was measured once at 35,989,460,832 bytes, not repeated.

## Evidence and validation

Before a subsequent test-only change, the candidate passed 67 affected elaboration tests; the earlier candidate passed 29 global and 28 environment tests, and `make check-self`. The original `test/typecheck_compiler_source.sh` run completed its first two checks cleanly (CLI and all 71 entries), then failed its policy check because a test helper explicitly matched `OriginUnresolved`. The helper was changed to explicit builtin/module arms and a wildcard, and formatting and lint passed; the remaining policy and elaboration checks were then rerun from the same source-check script and passed, completing source validation using the original first two checks and the resumed suffix. The affected elaboration test rerun then passed all 67 tests. The test-only edit is excluded from the compiler source fingerprint and did not change production sources measured here.

Local preflight built its derived oracles and passed `diff_compiler_must_fail`, `diff_interface_onoff`, and `diff_compiler_dict_semantics`. It was deliberately terminated (exit 143) during `diff_compiler_dict_semantics_permute` to limit shared-box use; this was not a completed or green preflight run. The remaining gates are delegated to required CI checks.

The GC probe and wrapper are retained beside this report. The patch SHA-256 is `19aaf88cec1d6752e6ef3608a47f645c1154126bc519456565ca8a76728928de`; it matches the current compiler diff. The final LEG A golden diff adds ten lines and deletes none. The architecture census recorded `tc_elab.mdk` growing from 1,992 to 2,111 lines and its sibling test from 1,268 to 1,407; `typecheck.mdk` did not grow, and the change adds no global state or dependencies. A formatting residual was reproduced and matched existing issue #4896. The candidate is pinned by the baseline plus patch; later CI results are not part of this measurement.

## Limits and follow-up

This measures compiler-side LLVM emission only; it excludes LLVM compilation/linking, binary-cache hits and other build stages. Instruction counts do not measure memory stalls or time, and Boehm bytes do not measure retained memory. A result on this fixed compiler-source graph does not establish scaling on other programs. Do not compare the earlier census instruction total directly: it used a different binary and input path.
