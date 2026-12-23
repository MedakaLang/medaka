# `check` outside the typechecker: parsing, import resolution and `String` compare

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement. `medaka check` of the compiler's CLI graph runs 4.7% fewer
mutator instructions and allocates 2.8% fewer bytes; with the collector on, 4.1% fewer
instructions in total. Two variants of the `String` compare change were slower than
the baseline and are recorded under Dead ends.
**Sources:** base `2aedb3efc5` (`main`); candidate is branch `perf/frontend`, three
commits: "perf(parse): one character array, per-token line indexes, token arrays built
once", "perf(runtime): `String` compare is one inlined three-way call", "perf(resolve):
import indexes built once per exporter".
**Related work:** the typechecker half of the same run is in
[bulk map builds and shared per-module indexes](../2026-12-23-check-map-builds-and-shared-indexes.1Qv834/REPORT.md).

## Conclusion

Loading, name resolution, desugaring and the raw-tree diagnostics are 13.4 G of the
47.7 G of mutator instructions a `check` of the CLI graph runs; the typechecker is
33.8 G. The stages outside the typechecker have no single hot spot. Three changes were
worth making.

**Parsing (6.70 G to 5.94 G).**

- A parse converted the source to a character array three times: once to lex, and once
  for each of two line-start tables. `lexSource` now returns the array with the tokens,
  and the one line-start table is built from it.
- The parser located every span with two binary searches over the line starts. Token
  offsets ascend, so one walk (`tokenLineIndexes`) records each token's start and end
  line, and `locOfSpanLines` reads them.
- The lexer returned lists the parser copied into arrays. `lexSource` fills the three
  arrays the parser reads.
- `orElse` and `many` allocated a record of the three rollback positions per
  alternative; they now hold them in locals. `emit` is written directly.

**`String` compare (a further 1.05 G, most of it in the typechecker).** `Ord String`'s
`compare` was `if a < b then Lt else if a > b then Gt else Eq`: two calls of the
two-way runtime compare, each inlined, which LLVM merged into one `memcmp` call. It is
now the three-way runtime compare, inlined into its callers, and that function decides
on the first byte when the first bytes differ. A lookup in a `String`-keyed map makes
about six comparisons, and most of them differ in the first byte: `memcmp` calls fell
from 171.8 M to 82.8 M.

**Import resolution (4.11 G to 3.51 G, part of it the compare).** Every import
statement (4,217 of them) built a set of the exporter's values, a set of its types and
constructors, and a map of its constructor origins. `indexExports` now builds the three
once per exporter. Each module's field-owner index starts from the prelude's rather
than re-inserting the prelude's rows, and `nameScopeWith` builds its bound-name map in
one `omFromPairs`.

The claim is for the whole-compiler `check`. The `String` compare change reaches every
program that orders strings; it was measured only on this workload.

## Method and controls

Workload: `./medaka check compiler/driver/medaka_cli.mdk` (441 modules, 401 parsed
files, 1.6 M tokens, 17 M source characters). Both arms check the base tree's sources;
each binary reads the stdlib beside itself. Debian 13 x86_64, clang 19, default
`make medaka` build (ThinLTO, link import policy `hot`).

The box is shared, so the steps were measured with collections off, as in the earlier
report:

```sh
GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=12884901888 perf stat -e instructions:u \
  /usr/bin/time -f %M ./medaka check <base>/compiler/driver/medaka_cli.mdk
```

`instructions:u` is then the mutator alone and repeats to the last digit, and peak RSS
is the bytes allocated. [`raw/ab3.sh.txt`](raw/ab3.sh.txt) is the script (its paths are
machine-local). [`raw/e2e.sh.txt`](raw/e2e.sh.txt) is the collector-on twin: seven
interleaved pairs, default markers, an 8 GB memory cap.

Stage costs are callgrind inclusive figures on the collections-off run. One stage was
profiled at a time with `--collect-atstart=no --toggle-collect=<stage entry symbol>`,
which gives exact inclusive costs without the recursion inflation a whole-run profile
has. Callgrind counts 47.70 G where `perf stat` counts 45.88 G; the stage figures are
callgrind's.

## Results

Stage map, callgrind, collections off:

| Stage | Base | Candidate |
|---|---:|---:|
| load (read, digest, lex, parse) | 7.34 G | 6.59 G |
| of which lexing | 2.25 G | 2.17 G |
| of which parsing after the lexer | 4.45 G | 3.60 G |
| name resolution | 4.11 G | 3.51 G |
| desugar | 1.03 G | 1.03 G |
| raw-tree diagnostics (guard exhaustiveness 0.63 G) | 0.84 G | 0.82 G |
| typecheck | 33.82 G | 32.52 G |
| whole run | 47.70 G | 45.03 G |

Steps, `perf stat`, collections off, one run each (the base was run five times and the
first-byte variant six, identical each time):

| Step (cumulative) | Mutator instructions | Allocated |
|---|---:|---:|
| base | 45.883 G | 10,057 MB |
| + parsing | 45.108 G | 9,829 MB |
| + `String` compare | 44.062 G | 9,830 MB |
| + import resolution | 43.719 G | 9,775 MB |

| Workload | Metric and unit | Before | After | Change |
|---|---|---:|---:|---:|
| `check` of the CLI graph, collections off | mutator instructions, G | 45.883 | 43.719 | −4.7% |
| same | bytes allocated, MB | 10,057 | 9,775 | −2.8% |
| same, collector on, median of 7 interleaved pairs | instructions, G | 57.885 | 55.511 | −4.1% |
| same | CPU-seconds | 21.28 | 20.76 | −2.4% |
| same | wall seconds | 15.91 | 15.26 | −4.1% |
| same | peak RSS, MB | 2,039 | 2,040 | 0 |

The candidate ran fewer instructions in all seven pairs (range 55.50 to 55.55 G against
57.86 to 57.90 G). CPU-seconds and wall time favoured the candidate in five and six
pairs of seven under a load average near 11, and support no claim on their own.

## Evidence and validation

- `check` prints the same bytes in both arms (md5 `2ce19bcaa67d7b244ac32f71329071fe`
  of stdout) for every measured step.
- [`raw/steps-collections-off.txt`](raw/steps-collections-off.txt): the seven
  collections-off readings (`cand1` parsing; `cand2`, `cand3`, `cand5` the dead ends
  below; `cand4` the committed compare; `cand6` the branch).
  [`raw/collector-on-seven-pairs.txt`](raw/collector-on-seven-pairs.txt): the
  collector-on pairs.
- Tests added: `compiler/frontend/parse_engine_test.mdk` (a span's location read off
  the token line indexes equals the searched one for every pair of token indexes,
  including out-of-range indexes, CRLF and lone-CR sources and offsets that step back;
  `lineStartsOfChars` against `lineStartsOf`), `compiler/frontend/lexer_test.mdk`
  (`lexSource` against `tokenizeWithOffsetPairs`), `stdlib/core_test.mdk` (`String`
  `compare` against `<`, `>` and `==`, with and without a shared first character, and a
  table of prefixes, empty strings and non-ASCII text),
  `compiler/frontend/visibility_test.mdk` (the three import indexes against the export
  lists), `compiler/frontend/resolve_test.mdk` (a field-owner index built over a shared
  prefix against the index of all the rows). Two mutants of the line walk (no fallback
  for an offset that steps back; `<` for `<=` at a line start) fail the span tests.
- The tree evaluator's `stringCompare`, the VM's and the WasmGC runtime's are bytewise
  three-way compares already, so the engines agree; the `core_test` rows run under each
  engine CI runs that file on.
- Run locally: the tests above, `test/typecheck_compiler_source.sh`,
  `test/diff_compiler_selfproc.sh`, `make snapshot-check` after blessing the touched
  files, the lint baseline gate, the architecture ratchet and the wasm size gate. The
  full differential suite was left to CI.

## Dead ends

- **`compare = stringCompare` with the runtime function out of line**: 47.407 G, 2.3 G
  worse than the two-way form. The `./medaka` link inlines only the runtime functions
  marked hot, so every comparison became a call that returns a boxed `Ordering`
  constructor to match on.
- **A first-byte shortcut in the two-way compare** (`mdk_string_compare_raw`), leaving
  `compare` as two `<`/`>` tests: 47.084 G, 2.0 G worse. The function is inlined twice
  into every `compare`, and the early return stops LLVM merging the two `memcmp` calls
  into one: `get` grew from 2.80 G to 4.09 G of its own instructions.
- **The three-way compare inlined, without the first-byte shortcut**: 46.066 G, 1.0 G
  worse than the two-way form it replaces. The shortcut is the whole gain; without it
  the three-way form only adds the `Ordering` match.
- **The field-owner index shared with the prelude** is in the change but saves little:
  `indexOwners` went from 0.223 G to 0.210 G, since the rows that cost come from the
  modules' imports, not from the prelude.

## Limits and follow-up

What is left outside the typechecker is a flat tail; the largest single functions are
under 0.3 G. Measured and left, largest first (candidate callgrind, collections off):

- The parser is 3.60 G for 1.6 M tokens, about 2,250 instructions a token, 2.07 G of it
  in the parser's own code spread over several hundred closures and the rest
  allocation. `runPWith` (18.0 M calls) and the `andThen` closure are the largest at
  0.31 G and 0.19 G. Another large step here means writing more of the grammar in direct
  style, as the binary-operator ladder and `atomRawLocated` already are.
- `map.fromList` still reaches `String.compare` through the dictionary: 1.11 G of its
  own instructions and 19.1 M compares at 0.81 G. The specialize pass selects a
  recursive function or a call that passes a lambda, and `fromList` is neither; its
  sort loops are top-level functions that would be copied if `fromList` were. A rule
  that also selects a function that hands its dictionary to a recursive one would need
  the worker budget (64) re-measured.
- `mdk_alloc_fields` is the largest function of the run: 258 M calls at 17 instructions
  each, 4.38 G. The fast path is 16 instructions and has nothing left to remove out of
  line. Inlining it at the call site would fold the size arithmetic away and costs
  code size at every allocation site, so it is a build-time question as much as a
  run-time one.
- The lexer is 2.17 G: the scanner 1.15 G (18 instructions a character of its own),
  layout 0.58 G as three list passes, the character conversion 0.25 G. Moving layout
  onto arrays is a rewrite of the layout rules for about 0.3 G.
- Desugar is 1.03 G in about six passes over each tree. Fusing passes would save about
  0.15 G and the passes depend on each other's order.
- Guard exhaustiveness builds its constructor oracle per module from the module's
  decls and its imports' (0.24 G), and `ctorDeclsBoundBy` re-collects the imported
  constructor decls per module (0.20 G).
- `nameScopeWith` is 0.47 G, a third of it list filters and `flatMap`s over the
  imported rows; `buildErrors` is 0.37 G.
- Character predicates in the lexer (`isAlnum`, `isNL`, `isCR`: 19 M calls) are calls
  into another module, which this link does not inline: about 0.2 G.
