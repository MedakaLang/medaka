# VM REPL: time per input against session length

**Status:** CLOSED RECORD.
**Date:** 2026-12-09
**Outcome:** inconclusive (a measurement of a cost that is not yet fixed)
**Sources:** `6941586100755ffa947e5f030df285ce5d78d370` (branch `vm-repl`)
**Related work:** MedakaLang/medaka#4811 (interpreter epic), GitLab MR !302

## Conclusion

An expression at the `medaka repl` prompt costs about 23 ms whatever the length of the
session. A definition does not: its cost grows with the number of definitions the session
already holds, roughly as the square of that number. The 100th definition takes about as
long as an expression; a session of 800 definitions takes 405 s in all, half a second a
line on average.

The cost is the typechecker's graph drive. Each input is a module of its own that imports
every name the session has in scope, and the drive it is checked by is handed every earlier
input as a module of the graph. An earlier input is served from the interface cache, not
checked again, but the drive's whole-graph passes still walk it and its imports. An
expression is flat because `it` replaces the name it bound before, so the scope does not
grow.

## Method and controls

Workload: a session of `n` lines piped to `medaka repl` (the VM engine), either `n`
expressions `i + 2` or `n` definitions `f<i> x = x + <i>`, none of which names another. The
interval is the whole process, startup included (about 0.1 s). One run per row, on the
build box while another test run was using some of its cores, so read the rows for their
growth and not for their last digit.

```sh
awk -v n="$n" 'BEGIN { for (i = 0; i < n; i++) print i " + 2" }' > expr.$n
awk -v n="$n" 'BEGIN { for (i = 0; i < n; i++) print "f" i " x = x + " i }' > defs.$n
./medaka repl < defs.$n > /dev/null
```

The profile is `perf record -F 149 --call-graph dwarf,16384` over the 250-definition
session, read with `perf report --children`.

## Results

| Workload | Metric and unit | n = 100 | n = 200 | n = 400 | n = 800 |
|---|---|---:|---:|---:|---:|
| expressions | whole session, ms | 2367 | 4527 | 9040 | 18613 |
| expressions | per line, ms | 23.7 | 22.6 | 22.6 | 23.3 |
| definitions | whole session, ms | 2328 | 8110 | 50557 | 405744 |
| definitions | per line (mean), ms | 23.3 | 40.6 | 126.4 | 507.2 |

For comparison, `medaka repl --engine eval` runs 201 expressions in 1567 ms (7.8 ms a line)
and the VM session runs them in 4486 ms (22.3 ms a line): the VM session drives each
expression twice, once for its value and once for the `debug it` that renders it.

Inclusive share of the 250-definition session (the main thread accounts for 54 % of the
samples; the rest is the collector's marker threads and samples perf could not unwind):

| Function | Share |
|---|---:|
| `checkInput` (`compiler/tools/repl_compile.mdk`) | 42.9 % |
| `driveGraphK` (`compiler/types/typecheck.mdk`) | 42.3 % |
| `workModules` | 12.2 % |
| `graphPreamble` | 11.3 % |
| `dictPassModulesIfEnabled` | 10.1 % |
| `mangleUnitsEvFor` | 6.4 % |
| `buildDeclEnvs` | 5.6 % |
| `stampGraphDecls` | 4.2 % |
| `GC_generic_malloc_many` (all callers) | 31.2 % |

No single pass dominates: each walks the whole graph once per input.

## Evidence and validation

[results.txt](results.txt) holds the raw rows. Every session exited 0 with an empty
stderr.

## Limits and follow-up

Nothing was changed. Two changes were considered and not made:

- Import into an input only the session names its text uses. This shortens each module's
  import list but leaves every earlier input in the graph.
- Hand the drive only the earlier inputs the new one reaches. A served module's cache key
  includes the interface rows of every module before it in the graph
  (`graphPart` in `compiler/types/serve_policy.mdk`), so a module recorded in one graph
  misses in a smaller one and is checked again. Doing this needs a key that depends on a
  module's import closure alone, which is the read-only drive's rule and not the recording
  drive's.

Not measured: sessions that declare many types or instances, and sessions that import
project modules.
