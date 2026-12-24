# `medaka mcp`: checks around an unresolved name, named files, and the uses of a record field

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement, with one call made slower on purpose (it now gives the whole answer).
**Sources:** baseline `73f0582f0` (`main`); candidates `960a3b009`, `a60266f16`, `83e37d274` (PR #5889) and `628954295`, `509daf22a` (the PR after it).
**Related work:** PR #5889; the second usefulness evaluation, [`docs/findings/mcp-second-evaluation/REPORT.md`](../../../docs/findings/mcp-second-evaluation/REPORT.md).

## Conclusion

Four calls of one `medaka mcp` process on a 397-file load are faster, and one is
slower for a complete answer. All figures are wall time of one call, one run
each, on a shared box; they support "several times faster", not a percentage.

- A check of a project in which a name does not resolve, and the check after
  the name is fixed, took as long as a first check. They now take what a check
  after a type error takes.
- A check of named files (`paths`, `file`) ran each file alone in a drive that
  keeps nothing. Inside a project it is now the session's check.
- A rename of a record field with a common name spent 46 s locating the 5,835
  comments and strings it then showed 50 of.
- `medaka_find` on a field whose name another reachable record has used to
  answer "INCOMPLETE: 100 more places". It now decides them by checks, which
  costs a first call of a process about 25 s more and a later call about 13 s,
  and the same question of unchanged sources 0.6 s.

What a first call of a process costs is untouched: about 9 to 12 s for the
symbol index and 18 to 26 s for the first check.

## Method and controls

Workload: the compiler tree the second evaluation used (`compiler/` of `main` at
`09da40775`, without `seed/`, `*.md` and `*.golden`; 725 files, no git
repository), copied fresh before each run. Machine-local:
`/var/tmp/mcp-eval-2`. The field is `Gate.name` of `tools/gate_registry.mdk`;
the project has 5,835 comment and string places with the word `name`, and 100
accesses `.name` that the index cannot tell from another record's.

Each run starts one `medaka mcp` with the tree as its working directory and
sends the calls of one file in order, with shell steps between them that edit
the tree. [`probe.py`](probe.py) prints wall time per call and the CPU time of
the server process (`/proc/<pid>/stat`):

```sh
python3 -I probe.py <medaka> <tree copy> calls_check_errors.json
```

Binaries: `make medaka` of each commit, linked from units, default heap. One run
per cell. The box ran other sessions' builds: a cold field rename measured
42.2 s once and 51 to 55 s three times later the same day on the same binary.
Cold figures are therefore given as measured, with that spread.

## Results

| Call (one process, 397 files loaded) | Before | After | Commit |
|---|---:|---:|---|
| `medaka_check` after an unbound name is introduced | 16.2 s | 3.6 s | `a60266f16` |
| `medaka_check` after that name is fixed | 17.3 s | 4.5 s | `a60266f16` |
| `medaka_check` after a type error, and after its fix | 3.5 s | 3.5 s | unchanged |
| `medaka_check {paths: [one file]}`, second call onward | 8-14 s | 3-4 s | `83e37d274` |
| dry-run rename of `Gate.name`, first call of the process | 110.8 s | 64.5 s | `960a3b009` |
| the same | 64.5 s | 42.2 s | `a60266f16` |
| `medaka_find` of `Gate.name`, first call of the process | 12 s, undecided | 36.5 s, decided | `628954295` |
| the same call again | 0.3 s, undecided | 0.6 s, decided | `628954295` |
| the same after an unrelated edit | about 1 s, undecided | 13.4 s, decided | `628954295` |
| the same with an error in the project | about 1 s, undecided | 6.4 s, undecided | `628954295` |
| dry-run rename after a `medaka_find` of the field | 15.3 s | 10.8 s | `509daf22a` |
| rename after its dry run | 15.0 s | 11.7 s | `509daf22a` |

Why the unresolved name was slow: a module's recorded interface is valid under a
key that holds the impl rows of every module of the driven graph. A graph that
resolve rejects is driven without its blocked modules, as another graph, so
every key missed and the drive recorded over what the accepted graph had left.
The drive now keys with the rows each module gave the last recording drive,
serves, and records nothing (`ServingWithin`, `compiler/types/serve_policy.mdk`).

Where a warm field rename's 10 s go, from a `perf record --call-graph dwarf`
of the second dry run (1,187 samples over 7 s): `mentionsOf` 42% (every file
with the word is lexed to tell a comment from an identifier), `verified` 34%
(the index of the renamed text, compared with the one before), `editsOf` 3%.

## Evidence and validation

- Call files: [`calls_check_errors.json`](calls_check_errors.json),
  [`calls_field_rename.json`](calls_field_rename.json),
  [`calls_field_find.json`](calls_field_find.json),
  [`calls_find_then_rename.json`](calls_find_then_rename.json).
- Correctness of serving a rejected graph: `compiler/driver/diagnostics_test.mdk`
  ("a rejected graph whose rejected module declares an impl is served what the
  accepted graph recorded, and records nothing") compares each warm answer with a
  cold one. A separate adversarial pass ran 26 multi-step sequences in that
  harness and 8 steps against a live server on the compiler's sources, each warm
  answer against a cold one: no difference.
- The decided `medaka_find` lists 63 places in 4 files, the same 63 that the
  rename edits and a check of the renamed tree accepts.
- Not measured: the agent service's routed calls, macOS, a tree in a git
  repository (the evaluation tree has none).

## Limits and follow-up

- First calls are unchanged. Removing the index and first-check cost of a new
  process needs a store on disk, which is not decided.
- The mention scan of a rename is 4 s for a word as common as `name`. The index
  holds each file's identifier tokens, which would spare the lexing; not done,
  since an identifier the index missed would then be reported as a comment.
- A check of one file alone (`dependents: false`) still keeps nothing between
  calls: its graph is another graph, and records do not cross graphs.
