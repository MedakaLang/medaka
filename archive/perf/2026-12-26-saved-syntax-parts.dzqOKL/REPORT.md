# A module's saved syntax in three parts: `check` reads heads, a repeated `run` reads imports

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement
**Sources:** baseline `0ea6026fc` (`main`), candidate the pull request this report is filed with
**Related work:** `docs/design/IMPORT-COST-DESIGN.md` §3 and §7 step 2; the report before it, [import cost](../2026-12-25-import-cost.iEF6Dd/REPORT.md); the prototype that measured shortened bodies, [library function bodies](../2026-12-01-library-function-bodies.dbeoti95/REPORT.md)

## Conclusion

A script that imports four stdlib modules loads sixteen. Before this change every
`check` and every `run` of it decoded the whole saved syntax of all sixteen, 1.43 MB
with every function body, and a `run` answered from its kept object did so only to
learn which files the program is made of.

The saved syntax of a module is now three parts, each a line with its own digest and its
place in the header: its imports, its heads (`frontend.decl_heads`) and the whole. A
reader cuts out, hashes and decodes one part.

- `check` loads the heads of each stdlib module. It hands a served module on as its
  heads already, cut from a whole decode; now that decode is not done. When a module read
  as heads turns out to be checked (a stdlib test sibling's subject, a module of the
  capture set), the load is taken again whole.
- A `run` that may be answered from its kept object loads imports (heads under
  `--policy`, whose remarks read the labels a module declares). Nothing kept: the load is
  taken again whole. The second load parses no module the first parsed whole, so the
  entry and every module outside the stdlib is parsed once.

On the four-import script: `check` 361.5 M to 286.0 M instructions (-20.9%), a repeated
`run` 179.1 M to 54.7 M (-69.5%, 39 ms to 24 ms), a first `run` 638.3 M to 647.5 M
(+1.4%). A script with no import is unchanged.

## Method and controls

Programs: [startup0](startup0.mdk.txt) (no import), `test/stage_count_fixtures/startup4.mdk`
(imports `fs`, `regex`, `json`, `map`; prints one line) and [prog](prog.mdk.txt), which is
`startup4` with a call into `map` and one into `string`. Both binaries are default builds (`make medaka`,
units) by the same builder, each with the interface files its own build wrote.

- `check`: `MEDAKA_NO_CHECK_STORE=1 medaka check FILE`.
- first run: `MEDAKA_CACHE_DIR=<empty directory> medaka run FILE`; run again: the same
  command a second time; uncached: `MEDAKA_NO_RUN_CACHE=1 medaka run FILE`.
- Instructions: `perf stat -e instructions:u`, collector threads included. Each row
  repeated twice per arm, arms alternating; the two samples agreed to 0.2 M
  ([measure.log](measure.log), [measure.sh.txt](measure.sh.txt)).
- Wall: median of 25 alternating fresh processes pinned to one CPU of a shared box at
  load 5. Read the wall column as a direction, the instruction column as the size.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| `check startup4` | M instructions | 361.5 | 286.0 | -20.9% |
| `check startup4` | ms | 98.8 | 85.7 | -13.3% |
| `check prog` | M instructions | 368.9 | 293.3 | -20.5% |
| `check prog` | ms | 78.8 | 73.5 | -6.7% |
| `run startup4`, again | M instructions | 179.1 | 54.7 | -69.5% |
| `run startup4`, again | ms | 39.2 | 24.2 | -38.2% |
| `run prog`, again | M instructions | 179.3 | 54.7 | -69.5% |
| `run prog`, again | ms | 42.4 | 25.4 | -40.2% |
| `run startup4`, first | M instructions | 638.3 | 647.5 | +1.4% |
| `run prog`, first | M instructions | 648.7 | 658.1 | +1.4% |
| `run startup4`, uncached | M instructions | 637.0 | 640.0 | +0.5% |
| `run startup4`, uncached | ms | 170.9 | 167.5 | -2.0% |
| `check startup0` | M instructions | 89.3 | 89.3 | 0 |
| `run startup0`, again | M instructions | 42.8 | 42.8 | 0 |

A repeated run of an empty script is 42.8 M, so the four imports now cost a repeated run
12 M where they cost it 136 M.

Sizes, for `stdlib/map.mdk` (68.8 KB of source): imports 0.7 KB, heads 96.5 KB, whole
237.5 KB. The file grows by the heads, 41%.

**A cost that is not instructions of the loader.** A first draft cut each part with two
whole-file string copies and measured +82 M to +103 M on a first run. That was one
collection: a first run of these scripts allocates just under the 133 MB at which the
first collection starts, and 4 MB of copies moved it over. The parts are now cut once
each by byte offsets from the header. Any change that adds a few megabytes of allocation
to a first `run` can move that collection, so a first-run measurement should count
collections (`GC_PRINT_STATS=1`) beside instructions.

## Evidence and validation

- `compiler/types/prelude_decls_test.mdk`: each part is what its writer cut; a damaged
  part is refused by the reader that takes it and by no other; a file cut short.
- `compiler/driver/interface_files_test.mdk`: the part parser gives the part of every
  module but the entry and says which; the load after it gives again what was parsed
  whole and nothing else; `servedFromHeads` is `servedHeads` of the whole or refuses;
  the saved heads and imports of every stdlib module are those of its saved whole.
- Outputs compared with the baseline, each binary in its own tree, the candidate twice
  ([diff_fixtures.sh.txt](diff_fixtures.sh.txt)): every engine fixture with an import
  under `check` (86), half of them under `run` with an empty then a filled cache (43),
  and `check` of `stdlib/map.mdk`, two stdlib test siblings and two compiler modules.
  No difference.
- By hand: a policy naming a declared, an undeclared and a misspelt label gives the same
  remarks on a first and a repeated run as the baseline; with one part of one file
  damaged, the reader of that part says the file is stale, once, and parses the source,
  and a `run` that said so keeps nothing.
- `test/diff_interface_onoff.sh`, `test/diff_compiler_selfproc.sh`,
  `test/stage_counts_test.mdk` and `test/arch_ratchet.sh` pass on the candidate.

Not run here: the differential suite, which this diff selects whole and CI runs.

## Limits and follow-up

- `check --json`, the MCP check, the LSP, `build`, `test` and `run --engine eval` read
  the whole as before. The first two can take heads the way `check` does once their
  redrive of a rejected graph is given the same second load.
- A first `run` still reads every body: its target gate reads the references of each
  one. Design §7 step 3 saves that answer with the module's interface.
- The heads are 41% of the whole because they hold every clause of every function with
  its patterns, private ones included. An importer reads far less; that is design §7
  step 4, the surface.
- What is left of `check startup4` over an empty script (197 M): decoding heads 47 M,
  the interfaces' fact sections about 50 M, the graph's own work (preamble, stamping,
  resolve) about 55 M.
- A damaged whole part is no longer noticed by a `check` that reads heads.
  `medaka interface verify` reads all three parts.
