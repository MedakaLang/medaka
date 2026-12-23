# The first `medaka_find` in a server process, and the one after an edit

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** measurement only; no change was made.
**Sources:** `4ca1d53db`, the head of pull request #5856. The measured binary was built from a local commit with the same compiler sources and says `medaka 0.1.0-preview (b5556d3db, built 2026-12-23)`.
**Related work:** the M4 evaluation of the MCP server (`docs/findings/mcp-m4-evaluation/REPORT.md`), which named this call's cost as a reason an agent prefers `grep`.

## Conclusion

The first `medaka_find` of a server process started in this repository's root takes 16 to
17 seconds of wall time, 22 CPU-seconds and 1.7 to 1.8 GB of resident memory. Later calls
on unchanged files take 0.04 to 0.15 seconds. The index covers 880 files and 20 MB of
source: 787 under `compiler/`, 296 of them tests, and 93 of the library.

An edit of one file costs the same again. The snapshot's identity is a digest of every
file's text (`digestOf`, `compiler/tools/agent_symbols.mdk`), and a snapshot with another
digest is built from nothing: no parse, no walk and no row of the old one is reused. So
an agent that edits and then asks pays the 16 seconds on each round, in a process that
has stayed up. An index kept on disk between processes would remove the first of those
waits and none of the others.

The time has no single owner. A search by `query` and a lookup by `name` build the same
whole snapshot. Its phases, in order, from a sampled profile of the main thread
(16.5 CPU-seconds; about a tenth of the samples were assigned by their neighbours in
time, since the server has no phase timer):

| Phase | CPU-seconds |
|---|---:|
| listing the files, the digest | 0.05 or less |
| lexing and parsing | 3.8 |
| the identifier list and the last lines of each file (`source_tokens`) | 1.3 |
| rekeying imports, ordering | 0.6 |
| the walk that records declarations and uses (`refindex`) | 4.8 |
| matching every identifier to what the walk recorded (`token_account`) | 2.9 |
| packing the index into arrays (`packed_index`) | 2.9 |
| the symbol list, the search, the reply | under 0.1 |

Collector frames are 57 percent of the samples over all threads.

By nearest compiler function, the largest of 4,925 main-thread samples: the closure in
`token_account` that settles a located occurrence 505, `pack` and three of its closures
617, two closures of `source_tokens` 324, `pushDef` 177, `lineStartsOf` and
`lineStartIndex` of `support/source_index` 185, `walkExpr` 108, `defSiteId` 100. Hashing
strings is the leaf of 451 samples, most under `pushDef` and `pack`; `list.reverse` of 183,
163 of them under `pack`; `list.lookup` of 151.

## Method and controls

One `medaka mcp` process per measurement, started in the repository root, driven by
[`timed.py`](timed.py) with the calls in [`calls.json`](calls.json): `initialize`, then
`medaka_find` with a `query`, then with a `name`, then the same again. Wall time is from
sending a request to reading its answer; CPU time is the process's own from
`/proc/<pid>/stat`. Two runs. The box's load average was 15 to 20 throughout, so the wall
times are high; the heap was not pinned. The profile is `perf record --call-graph
dwarf` of one such process.

The cost of an edit was measured on a copy of a 2-file and a 32-file project, not on the
compiler: the first call took 0.63 and 0.67 seconds, the call after appending to one leaf
file 0.55 and 0.72 seconds, a whole rebuild each time. That the compiler's snapshot is
rebuilt whole after an edit is read from the code, not timed.

## Results

| Call, one process, repository root | Wall, two runs | CPU |
|---|---:|---:|
| first `medaka_find` (`query`) | 16.4 s, 17.0 s | 22 s |
| then `medaka_find` (`name`) | 0.15 s, 0.05 s | 0.18 s, 0.06 s |
| the same again | 0.04 s, 0.06 s | the same |

## Evidence and validation

`timed.py` and `calls.json` are beside this report. The profile (`perf.data`, 119 MB) and
its text were machine-local under the session's scratch directory and are not kept.

## Limits and follow-up

What each remedy would leave, all estimates:

- **Parses kept by content hash**, in memory or on disk: at most 5.8 of 16.5 seconds
  saved, less the cost of reading them back.
- **A file's rows kept by the hash of its text and of what it imports**, replayed in
  place of its parse, walk and matching: an edit then costs the edited file, the files
  that import it, and the packing, about 3 to 4 seconds here when the edited file is not
  one that most files import. The same rows on disk make a new process's first call cost
  about that much too.
- **The packed index and the symbol list whole on disk**, by snapshot digest: 0.5 to 1
  second for a new process on unchanged files, and nothing for an edit.

What a kept row depends on beyond its file's text: the export surfaces of the modules
the file imports, through re-exports; the prelude; for a test file, its subject's private
names; the set of files and the manifests' dependency roots, which decide how an import
spelling resolves; the compiler's own fingerprint. A handle is a snapshot's digest and an
ordinal, so a snapshot read back must give the same ordinals.

Not measured: the size of a serialized index, the speed of reading one back, and how the
4.8 seconds of the walk divide between a file's own rows and the join across files.
