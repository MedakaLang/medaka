# The symbol index keeps what each file asked of other modules, so an edit costs the files that asked

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement; one rejected attempt recorded.
**Sources:** baseline `a2af7fcbe` (`main`, with per-file reuse); candidate that commit with this change's `compiler/tools/refindex.mdk`.
**Related work:** [per-file reuse in the symbol index](../2026-12-23-symbol-index-per-file-reuse.N18Nq5/REPORT.md), whose limit this removes.

## Conclusion

Per-file reuse kept a file's result under a digest of what every module below it gave,
so an export added to a module most others import was indexed again in nearly every
file: 13 to 16 CPU-seconds on this repository (883 files) for `support/util.mdk`,
`support/path.mdk` and `frontend/ast.mdk`. With this change the first `medaka_find`
after such an edit costs 0.9 to 1.6 CPU-seconds, the same as after an edit to a body.
The first call of a process is unchanged (17 to 19 CPU-seconds), and resident memory
after it rises by about 43 MB.

A file's result is now kept with each question its indexing asked of another module's
scope tables and the answer it had (`ScopeRead`, `Answer`): the origin of one name in
one module, every member of a module for an import of everything, a module's effect
labels, a type's constructors, an interface's methods, whether a constructor takes
named fields. A build indexes a file again when its text or the prelude's changed, or
when one of those questions has another answer now. A question whose answer was "no
such name" is kept too, so a name that appears later reaches the file that asked.

Of 8,424 import lines under `compiler/`, 110 import everything of a module; the others
name what they take, which is why the reach of an edit is small.

## Method and controls

As in the report this follows: one `medaka mcp` process per run driven by
[`timed.py`](timed.py), both binaries over one checkout of the baseline's tree (a
second worktree), files restored between runs, CPU time from `/proc/<pid>/stat`, two
runs per binary, interleaved, in one session at a load average of 6 to 12. The heap
was not pinned. [`hub_calls.json`](hub_calls.json) is a first `medaka_find` and then,
five times, an export appended to a module and the same `medaka_find`.

## Results

First `medaka_find` after the event, one process, in this order:

| After | Direct importers | Wall before | Wall after | CPU-s before | CPU-s after |
|---|---:|---:|---:|---:|---:|
| the process starts | | 11.0, 11.6 s | 12.3, 11.5 s | 18.6, 17.1 | 18.4, 17.8 |
| an export added to `driver/loader.mdk` | 56 | 3.2, 4.2 s | 1.23, 1.18 s | 4.0, 4.9 | 1.50, 1.42 |
| an export added to `support/path.mdk` | 75 | 9.7, 9.1 s | 1.02, 1.13 s | 13.6, 12.6 | 1.03, 1.13 |
| an export added to `types/tc_types.mdk` | 121 | 8.0, 8.2 s | 1.18, 1.08 s | 10.8, 10.4 | 1.42, 1.33 |
| an export added to `support/util.mdk` | 338 | 11.9, 11.1 s | 0.87, 0.95 s | 15.6, 14.0 | 0.86, 0.91 |
| an export added to `frontend/ast.mdk` | 477 | 11.8, 12.5 s | 1.14, 1.39 s | 15.4, 15.7 | 1.24, 1.55 |

Resident memory after the first call: 1,373 and 1,376 MB before, 1,416 and 1,419 MB
after. After the five edits: 1,423 and 1,516 MB before, 1,555 and 1,559 MB after.

The candidate alone on [`calls.json`](calls.json), the list of the earlier report (CPU-seconds, two
runs): a comment added to a test file 1.10, 1.03; a private function added to
`types/tc_infer.mdk` 0.91, 1.07; an export added to `tools/mcp_changed.mdk` 1.04,
0.77; an export added to `support/util.mdk` 0.73, 1.06; a dry-run rename after them
24.3, 26.5 (28.6 and 28.9 in the earlier report's session; not compared in one
session here).

### Rejected: a digest per module, narrowed to direct imports

The first attempt kept the digests and narrowed them: a file's key took the digest of
each module it imports and of each module whose declarations those modules' exports
name, in place of the digest of everything below. Same calls, CPU-seconds, two runs:
`loader` 3.1, 3.4; `path` 3.1, 3.0; `tc_types` 7.3, 7.1; `util` 12.6, 12.5; `ast` 13.4,
13.6. It helps a module that is reached mostly through others (`path`) and does
nothing for one that most files import directly, since every direct importer is still
indexed again whatever it imports. It was dropped for the per-question record.

## Evidence and validation

- **The whole tree, eight edited states.** [`stages.py`](stages.py) writes eight
  stages of edits to the compiler's own sources, each on top of the last;
  [`real_tree_test.txt`](real_tree_test.txt) is the test that applies them. At each
  stage it opens a snapshot in a session that has seen every earlier stage and one in a
  new session, and compares everything the two answer from: every symbol with its
  definitions, uses and import sites, every located token with what it binds to, the
  left-over identifiers, the instances and the smaller tables, about 989,000 lines.
  All eight agree. [`stages_out.txt`](stages_out.txt) has the run: files indexed again
  at each stage, of 883: 4 (a private function in a module with a test sibling and an
  unasked export in `util`), 15 (an export of `util` renamed under its importers), 140
  (a constructor of `frontend/ast.mdk` renamed under its uses), 2 (a test file that
  stops parsing), 76 (`support/path.mdk` cut to one export), 3 (`path` and `util`
  importing each other), 4 (a body and a comment), 211 (every first text again).
- **Cold answers through the server.** The 743 `medaka_find` calls of the earlier
  report, baseline binary against candidate, each in a new process over the same
  tree: the same text for all 743.
- **Tests.** `compiler/tools/agent_symbols_test.mdk` compares the same things on small
  projects and asserts which files each build indexed: an export nobody asks for
  (its module alone), an export under an import of everything (the importer too), a
  constructor that gains named fields (a file that gets it through a re-export, and
  not the re-exporting module), a new constructor (both), a qualified name asked for
  before its module exports it (the file that asked), a private name (the module's
  test sibling and no other importer), two modules that import each other.

## Limits and follow-up

- The record covers the seven kinds of question the index asks today. A scope table
  added to `refindex.mdk` needs its writes to go through `scope` and its reads through
  a reader that notes them; a read that is not noted makes a kept result outlive its
  inputs, and the tests above are what would show it.
- The first call of a process still indexes every file. The kept results, questions
  and answers included, are plain data and can go to disk; not done, not measured.
- What the second or so after a small edit is spent on was not profiled here. `core`
  and `runtime` are indexed in every build.
- A file added, removed or renamed still drops everything kept.
