# Constant VM stack space for list construction recursion

**Status:** CLOSED RECORD.
**Date:** 2026-11-11 UTC.
**Outcome:** Constant VM stack space, with a modest instruction cost.
**Sources:** baseline `75f3d8077a1b8f852c0bbaadd80d9a7497a5ba92`; candidate `9c5a91332f7076d3d6e57db0e647ee75b6d53b0e`.
**Related work:** interpreter scaling #4799.

## Conclusion

Eligible recursive list construction now uses two VM frames and 17 stack words
at every measured size. Previously these grew with input size. Executed native
instructions remain linear but increase about 3.6–3.8%; this is a stack-space
improvement, not a speedup claim. The resulting list still requires linear heap
space; these stack metrics do not measure total allocation.

## Method and controls

Run `EVAL_VM_ONLY=1 sh test/diff_compiler_eval_scaling.sh` from the candidate
checkout after building its own compiler and `vm_object_main` oracle. The gate
prepares checked bytecode, then compiles `test/vm/profile.c` and the VM runtime
with `-O2 -g -fno-lto`. Callgrind measures inclusive Ir in `mdk_vm_run`, excluding
compiler, object loading and initialization. Each shape runs once at N=2000,
4000 and 8000, with `GC_INITIAL_HEAP_SIZE=268435456` and a 120-second process
limit. Results must equal N; the gate checks instruction growth and peak VM
frames/words. Ordinary non-tail recursion remains a growing-stack control.

The [baseline report](../2026-11-11-vm-scaling.msGIBD/REPORT.md) records the same
workloads before list-tail recursion lowering. Both arms use their own fresh
compiler/oracle. No wall-clock comparison is claimed.

## Results

| List size | Before Ir | After Ir | Before frames / words | After frames / words |
|---|---:|---:|---:|---:|
| 2000 | 17700687 | 18378308 | 2002 / 8006 | 2 / 17 |
| 4000 | 35433894 | 36724010 | 4002 / 16006 | 2 / 17 |
| 8000 | 70775664 | 73410502 | 8002 / 32006 | 2 / 17 |

Tail-recursive control remains two frames/nine words. Non-tail depth control
uses 2002, 4002 and 8002 frames. All three workloads retain linear Ir growth;
[raw measurements](scaling.log) include bytecode step counts.

## Evidence and validation

The [space-growth mutation](space-growth.patch) adds one real unused operand
word per builder append while preserving the result. Re-running the gate with
that runtime fails the intended listwalk space assertion at N=2000: result
2000, 110037 steps, two frames, 2010 words. See [mutation output](space-growth.log).
The runtime source bytes and mtime were restored afterward.

The full `default_deep_recursion.mdk` fixture returns
`(3000000, 10000000, 3000000, 3000000)` under the VM: [stdout](deep-vm.stdout),
[stderr](deep-vm.stderr). Its scoped native/Wasm/VM comparison passes after
removing the obsolete VM gap row; legacy eval retains its known tail-call gap.
See [differential output](deep-differential.log).

Validation also passed: VM native suite 28/28 at O0 and O2, CLI 48/48, ISA
13/13, architecture 122/122, compiler soundness, self-processing 58/58,
format/lint, snapshots and pre-commit. Both seed regenerations produced
`9b5f7b853f07e4a4595ad845f06f08c91ff22fdbcf14615290e76126d879863e`,
and C3a/C3b self-compilation fixpoint passed.

## Limits and follow-up

This is selective list-construction lowering using existing TRMC eligibility,
with lexical identity checks and ordinary emission for unsupported shapes.
It does not make arbitrary non-tail recursion use constant space. The engine
differential here ran one of 815 fixtures, not the complete corpus; full-suite
CI remains required. Native/VM callback interoperability and the remaining
Exec-policy gap are separate work.
