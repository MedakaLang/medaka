# The symbol index keeps each file's result, so an edit costs the files it reaches

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement.
**Sources:** baseline `2aedb3efc` (`main`); candidate that commit with this change's `compiler/tools/refindex.mdk`, `agent_symbols.mdk` and `packed_index.mdk`.
**Related work:** the measurement this follows, [the first `medaka_find` of a process](../2026-12-23-symbol-index-first-call.46r27H/REPORT.md).

## Conclusion

In a `medaka mcp` server that stays up, the first `medaka_find` after an edit to a
project of 880 files (this repository) took 11 to 13 seconds and 16 to 18 CPU-seconds,
as much as the first call of the process. It now takes 0.8 to 0.9 seconds and about 1
CPU-second when the edit changes a body, adds a private name, or changes what a module
with few importers exports. The first call of a process costs somewhat less (20 and 22
CPU-seconds before, 17 and 20 after) and peaks at 1.37 GB in place of 1.74 GB. Answers
are the same: 743 calls on a cold server and 456 after edits were compared with the
baseline's, text for text.

One case is still slow: an edit that changes what a widely imported module exports.
Adding an export to `compiler/support/util.mdk` costs 13 CPU-seconds, against 18
before, because every module that imports it, directly or through others, is indexed
again.

What changed, in three parts:

1. **A file is indexed into tables of its own.** The walk of a file reads the scope
   tables that earlier files wrote and writes rows nobody reads until the end, so what
   it records is a function of its text, the prelude's text, and the scope writes of the
   modules it imports. Those writes now go through one recorded function
   (`ScopeWrite`), and a file's result is kept under a digest of those inputs. A build
   replays the scope writes of a file whose digest is unchanged and neither parses nor
   walks it.
2. **A module gives two digests**: one of the writes any importer reads, one of the
   writes only its test sibling reads (its private names). A private function added to
   a module with a test sibling reaches that sibling and nobody else.
3. **A file's rows are packed once, and the index is assembled from the packs.** The
   whole-index packing hashed a key's text for every occurrence and built a list per row;
   it was two thirds of what was left after part 1. A pack numbers the texts of its own
   file, and assembly maps each pack's numbers to the whole's once per text and copies
   integers.

## Method and controls

One `medaka mcp` process per run, driven by [`timed.py`](timed.py) with the calls in
[`calls.json`](calls.json), both binaries over the same checkout of the baseline's tree
(a second worktree), the files restored between runs. Wall time is from sending a
request to reading its answer; CPU time is the process's own from `/proc/<pid>/stat`,
all threads. Two runs per binary, interleaved, in one session. The box was shared (load
average 10 to 13), so CPU time is the figure to compare and wall time is given as
measured. The heap was not pinned.

Each row below is the first `medaka_find` after the event named, in one process, in
this order. "Rename" is `medaka_rename` with `dryRun`, which builds a second snapshot
over the edited texts and then checks the files the rename touches.

## Results

| Call, 880 files | Wall before | Wall after | CPU-s before | CPU-s after |
|---|---:|---:|---:|---:|
| first of the process | 13.5, 13.3 s | 10.8, 12.5 s | 20.0, 22.3 | 16.7, 20.1 |
| again, nothing changed | 0.03, 0.03 s | 0.04, 0.04 s | 0.03, 0.03 | 0.05, 0.04 |
| after a comment added to a test file | 11.0, 11.9 s | 0.90, 0.84 s | 15.5, 16.5 | 1.03, 0.99 |
| after a private function added to `types/tc_infer.mdk` | 12.8, 11.4 s | 0.91, 0.85 s | 17.4, 16.1 | 1.10, 1.00 |
| after an export added to `tools/mcp_changed.mdk` | 12.9, 11.8 s | 0.88, 0.78 s | 18.3, 16.8 | 1.03, 0.94 |
| after an export added to `support/util.mdk` | 12.7, 12.0 s | 10.0, 9.5 s | 18.0, 18.0 | 13.2, 13.0 |
| rename, dry run | 32.3, 33.9 s | 20.4, 20.5 s | 45.8, 47.5 | 28.6, 28.9 |

Resident memory after the first call: 1,745 and 1,736 MB before, 1,373 and 1,369 MB
after. After the four edits, before the rename: 2,240 and 2,353 MB before, 1,411 and
1,433 MB after. After the rename, which holds two snapshots and the results of two
checks: 2,587 and 2,715 MB before, 2,827 and 2,837 MB after.

Earlier sessions the same day, at other loads, gave 24.8 and 26.1 CPU-seconds for the
baseline's first call and 16.7 to 18.5 for the candidate's; the first call's gain is
within what the box's load moves it by, and the rows after an edit are not.

The steps, measured in an earlier session, CPU-seconds of the call after a comment
added to a test file: 18.7 at the baseline; 5.7 with files kept and the whole index
packed again; 1.1 with the packs assembled. A profile of the middle step gave 67 percent of the
call to packing, 13 to merging rows and 11 to the symbol list.

## Evidence and validation

- [`answers.py`](answers.py) runs a list of calls through one server and writes each
  answer; [`answer_calls.py`](answer_calls.py) makes the list: 743 calls, a `medaka_find`
  by name for two functions, a type, a constructor and a field of every third file under
  `compiler/`, seven searches, and twenty file outlines. Baseline and candidate gave the
  same text for all 743, apart from the snapshot's id inside a paging cursor.
- The candidate, in one process, then went through three states of the tree (a private
  function in `types/tc_infer.mdk` with an export in `support/util.mdk`; a test file
  that no longer parses; the first texts again), 152 calls at each. A baseline process
  started at each state gave the same 456 answers.
- `compiler/tools/agent_symbols_test.mdk` has the same comparison as a test, over
  everything a snapshot answers from, at five states of a project with a re-export and
  a wildcard import, for a module with a test sibling, and for two modules that import
  each other, and asserts which files each build indexed.

## Limits and follow-up

- A change to what a module exports reaches every module that imports it through any
  chain, since a module's digest takes in those of all it imports. A module that does
  not re-export what it imports passes nothing on, so the reach could stop there. That
  needs a rule for which tables a re-export can carry, and was not attempted.
- The first call of a process still parses and walks every file. What is kept is in
  memory. A file's scope writes and pack are plain data, so they can be written to disk
  under the same digests; reading them back was not measured.
- `core` and `runtime` are parsed and indexed in every build; what that costs of the
  second a small edit takes was not measured.
- What is kept holds for one set of files and manifests. A file added, removed or
  renamed drops all of it, and that build costs what a first one does.
- A dry-run rename is still 20 seconds: after the index, it type-checks the files it
  touches and those that import them, before and after. That check is not part of this
  change.
