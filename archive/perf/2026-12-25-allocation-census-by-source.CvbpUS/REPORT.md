# Which functions build the compiler's cells, and what could go unbuilt

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** measurement, and one change from it
([PR #5978](https://github.com/MedakaLang/medaka/pull/5978): three sites,
2.45% of the bytes `check` allocates). No single source dominates: the cells
come from 3,500 to 5,300 compiler functions and the top ten hold 15 to 20%.
The largest groups that could go unbuilt are lookup keys on `check` (10.8% of
bytes) and map nodes in the emitter (17.9% of bytes).
**Sources:** census: `main` `660290411` with the prototype of the
[frame lifetime report](../2026-12-25-frame-lifetime-of-cells.tvkbgn/REPORT.md)
and the patch attached here. The change: `main` `b3360326e`.
**Related work:** the
[returned results report](../2026-12-25-results-returned-in-registers.C8kY8y/REPORT.md)
(`Some` and tuples a caller drops at once); the
[nursery screen](../2026-12-25-nursery-screen.lbbIr9/REPORT.md) (where the
collector's cycles go).

## Conclusion

`check` of the compiler's entry allocates 320.3 M cells (10.61 GB); emitting
the compiler allocates 696.4 M (25.47 GB), its front end and typechecker
included.

| Share of cells (of bytes) | `check` | emitter |
|---|---:|---:|
| constructor cells | 34.6% (36.2%) | 37.2% (38.2%) |
| list cells | 28.2% (27.2%) | 31.0% (27.2%) |
| tuples | 10.7% (10.3%) | 6.7% (5.9%) |
| `Some` | 10.5% (5.1%) | 7.7% (3.4%) |
| closures and partial applications | 7.1% (8.1%) | 7.6% (8.4%) |
| strings | 7.0% (9.2%) | 7.5% (13.0%) |
| cells of 16, 32 or 48 bytes | 97.5% | 96.9% |

Charged to the innermost compiler function on the stack (library code
charged to its caller):

| | `check` | emitter |
|---|---:|---:|
| functions that allocate | 3,521 | 5,274 |
| the top 10 hold | 15.2% | 20.0% |
| the top 100 hold | 53.5% | 50.9% |
| the top 1,000 hold | 97.1% | 92.7% |

Groups a change could reach, share of cells (of bytes):

| | `check` | emitter | what would reach it |
|---|---:|---:|---|
| 17 functions that build lookup keys and identities | 11.5% (10.8%) | 5.8% (5.3%) | compiler source |
| the parser engine: results, failures, closures | 9.6% (8.1%) | 4.4% (3.4%) | compiler source; the engine's one-field wrapper alone is 1.9% of `check` |
| tree rewrites (`map*`, `rewrite*`, `walk*`, `stamp*`, `subst*`) | 6.2% (5.8%) | 14.7% (13.4%) | compiler source: rebuild a node only when a child changed |
| `llvm_text_coverage.scan`, one checking pass | | 4.0% (4.9%) | compiler source |
| map and set nodes | 7.8% (11.3%) | 13.6% (17.9%) | the library, or mutable tables where a map is built once; 313 and 613 callers |
| list cells built in library code | 13.9% (13.5%) | 16.9% (14.8%) | the library and its callers; reversing an accumulator is 2.1% and 3.6% |
| `Some` | 10.5% (5.1%) | 7.7% (3.4%) | the code generator: a representation without a cell |
| `Some` and tuples a direct caller drops | 8.2% (5.0%) | 5.7% (3.3%) | the code generator: results in registers (earlier report) |

1. **There is no one place.** The tail is flat past the first ten functions,
   so a hunt through the compiler's source buys about one percent of bytes a
   site.
2. **Lookup keys are the largest avoidable group on `check`.** A type head is
   turned into a key of two to four cells each time it is compared
   (`tabKeyOf`, 3.0% of cells), and identities are rendered to strings of four
   length-prefixed fields (`identKey`, `regKeyRender`, 3.6%).
3. **Map nodes are the largest group in the emitter.** Every insert copies a
   path of 48-byte nodes. The callers are spread: `bindPats` 2.0%, then
   nothing above 0.7%.
4. **What the code generator could remove is mostly 16-byte cells**, so its
   share of bytes is half its share of cells.
5. **The first three sites** (PR #5978: a tuple-tag probe that built up to 31
   strings a name, an identity comparison that built four cells, a key
   rendered through four strings) cut `check`'s bytes by 2.45% and its
   instructions by 0.85%. Both runs take 14 collections, so the collector's
   work did not change and cycles do not separate them. Over many inputs the
   number of collections follows the bytes.

## Method and controls

- **Census:** the compiler's plain IR with the frame hooks of the frame
  lifetime prototype, built `-O2`, linked with the shadow runtime
  (`census-runtime.patch.txt`). Each allocation is charged to the innermost
  activation, to its caller, and to the innermost activation that is not
  library code: a stdlib module, an `impl`, a specialised copy of a library
  function, or `support.*`. A cell is classified sixteen allocations after it
  is made, when its header is written. `alctab.py.txt` tabulates;
  `groups.py.txt` forms the groups above.
- **Controls:** output equal to the plain compiler's on both workloads; no row
  dropped; `check` counts 320,328,627 cells, the count of the same hooked
  build in the frame lifetime report. A build without hooks allocates
  316.0 M: the hooks keep 1.4% more cells alive than a release has.
- **The change:** each arm its own checkout and `make medaka`; both check the
  untouched checkout's tree; one marker thread; bytes from libgc's total at
  exit; `perf stat` three interleaved runs an arm (`raw/first-sites-ab.txt`).
  Box load 17.

## Results

`raw/census-check.txt` and `raw/census-emitter.txt` hold every table: by
kind, size, module, function, owner, library function with its caller and its
owner, each kind by function, and constructor cells by type number.

The ten largest owners on `check`, share of cells: `tabKeyOf` 3.0%,
`identKey` 1.9%, `failP` 1.7%, `mapChildExprs` 1.4%, `rowFlatGo` 1.3%,
`regKeyRender` 1.3%, `walkDispatch` 1.2%, `identOriginOf` 1.2%,
`tupleHeadTagTc` 1.1%, `recordInvocationView` 1.0%. Of these,
`identOriginOf`, `tupleHeadTagTc` and part of `identKey` are what PR #5978
removes.

On the emitter: `core_walk.mapChildrenScoped` 4.6%,
`llvm_text_coverage.scan` 4.0%, `runStrictEmissionBridges` 2.1%,
`core_walk.bindPats` 2.1%, `ast_walk.mapChildExprs` 1.5%, `tabKeyOf` 1.4%,
`checkedCallWithConvention` 1.3%, `core_ir.mapExprBinders` 1.1%,
`core_walk.mapChildren` 1.1%, `identKey` 0.9%.

By phase, share of cells: `check` is 38.4% front end and 60.5% typechecker;
the emitter is 19.9% front end, 31.1% typechecker, 25.2% `ir.*` and 23.0%
`backend.*`.

## Limits and follow-up

- One input a workload: the compiler itself.
- The group of key builders is chosen by name. That each key is dropped after
  one use is measured only for the three sites changed.
- An activation that left by a tail call is no longer on the stack, so a
  caller here is the nearest activation still live.
- What a share of bytes is worth in CPU is not measured beyond the one
  change. The nursery screen puts marking and sweeping at 30% of `check`'s
  cycles and allocation at 9%.
- Not sized: how many nodes a rewrite rebuilds unchanged; how many maps are
  built once and then only read; one-field single-constructor types other
  than the parser's.
