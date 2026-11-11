# VM deadline for the deep recursive-interface fixture

**Status:** CLOSED RECORD.
**Date:** 2026-11-11
**Outcome:** A separate bounded VM deadline is needed for the engine gate.
**Sources:** `fc60110bc122df1747753d738ccab3ec5818d1c8`; [harness patch](budget.patch).

## Conclusion

`test/engine_fixtures/default_deep_recursion.mdk` produces the correct VM result
but sits at the former shared 60-second deadline. Two four-worker corpus runs
lost this worker to SIGALRM, while its isolated comparison passed unchanged.
A direct run took 62.20 user CPU seconds and returned
`(3000000, 10000000, 3000000, 3000000)`.

The VM arm now has `VM_TIMEOUT`, defaulting to three times `TIMEOUT` (180 seconds).
The other arms keep their existing deadline. This changes neither language
execution limits nor comparison/ledger rules. A killed VM still fails the gate.

## Method and controls

The workload calls recursive interface defaults over Int and a constrained Box,
including paths of ten million and three million elements. The compiled VM
oracle includes loading, checking, bytecode preparation and execution in its
measured interval. It was rebuilt from the source above in its own worktree.
The native compiler used Debian clang 21.1.8, `-O2`, ThinLTO, on Linux x86_64.
Default GC settings match the actual gate; these observations are deadline
diagnostics, not a before/after performance comparison or a speed claim.

Commands, from the integrated worktree:

```sh
ENGINE_JOBS=4 MEDAKA_CODEGEN_JOBS=2 JOBS=4 MEDAKA_STRICT=1 bash test/lib_engines_differential.sh
ONLY=engine/default_deep_recursion ENGINE_JOBS=1 MEDAKA_STRICT=1 /usr/bin/time -p bash test/lib_engines_differential.sh
timeout 180 /usr/bin/time -v test/bin/vm_autoprint_main stdlib/runtime.mdk stdlib/core.mdk test/engine_fixtures/default_deep_recursion.mdk test/engine_fixtures stdlib
ONLY=engine/default_deep_recursion VM_TIMEOUT=1 bash test/lib_engines_differential.sh
```

`TMPDIR=/var/tmp/medaka-scratch` was set for all runs. The direct observation ran
while the second corpus sweep was active; the isolated comparison ran between
the two sweeps. Each command above was run once except the complete default
corpus command, which ran twice. No averaging or minimum selection was used.

## Results

| Observation | Result |
|---|---|
| Four-worker corpus, first run | One of 822 workers missing: VM SIGALRM on deep recursion |
| Four-worker corpus, second run | Same missing worker; no complete gate verdict |
| Isolated unchanged 60-second comparison | VM/native/Wasm agree; eval retains its existing known gap |
| Direct VM | Correct tuple; 62.20 s user, 0.41 s system, 62.42 s elapsed |
| Direct VM peak RSS | 728736 KiB; no swaps |
| Forced `VM_TIMEOUT=1` | SIGALRM; zero comparisons; nonzero exit 2 |

## Evidence and validation

- [First parallel run](parallel-60-first.log), [second parallel run](parallel-60-second.log)
- [Isolated comparison](isolated-60.log)
- [Direct stdout](direct.stdout), [direct timing and stderr](direct.stderr)
- [Forced deadline failure](deadline-1.log)

The isolated comparison is one of 822 fixtures, not a full-corpus pass. Both
original full runs are incomplete and must not be reported as passing. The
forced small budget proves that the new VM-specific override reaches the worker
and preserves the timeout failure behavior.

## Limits and follow-up

These measurements do not establish a speed change, allocation improvement, or
the interpreter's overall performance acceptance. They establish that a valid
large VM computation can exceed 60 seconds on this host.

With the default `VM_TIMEOUT`, the same four-worker corpus command completed
over all 822 fixtures: 821 VM clean, 1 VM known (ledgered), 0 VM regressions,
0 regressions across the other engines ([budgeted run](parallel-budgeted.log)).
