# Is the tree's MCP server better for an agent than no server? A third, small series

Issue #4777 (MCP: evaluate task outcomes and migrate agent workflows). 147 counted runs
on 2026-12-24: 42 with `claude-sonnet-5-6` and 105 with `claude-haiku-5-5`. It follows
[the second evaluation](../mcp-second-evaluation/REPORT.md) and the two rounds of fixes
that report asked for (PR #5889, PR #5892). The budget was $10; $7.39 was spent.

## In short

- **With a server an agent now finishes sooner, and a weaker model on much less input.**
  Sonnet's 21 server runs took 1,950 seconds in all and its 21 shell runs 5,076. Haiku's
  35 server runs took 2,635 seconds and 7.7 million input tokens, its 35 shell runs 3,754
  seconds and 15.0 million.
- **It is not more often right.** Sonnet: 21 of 21 with a shell, 19 of 21 with the
  server. Haiku: 29 of 35 with a shell, 30 of 35 with the server. With three and five
  runs a task, neither difference is a finding.
- **The gain is in the tasks where the server was called.** Sonnet called it in every run
  of the four tasks that change or trace many files, and those ran in 0.25 to 0.69 of the
  shell's time. In the three tasks that ask a question about a small part of the code it
  loaded a tool's description and then answered from the shell, in all nine runs.
- **This build against the one the second evaluation counted** (Haiku only): 0.72 of the
  shell's time where the earlier server took 1.02, by the geometric mean of the tasks'
  median ratios, and 7.7 million input tokens where it took 10.5. A field rename went from 283 seconds to 90.
- **Two things the server still lost runs on**, both now changed on the branch that
  carries this report: a rename left the two test titles that name the function, which
  Haiku then left too in 5 of 10 server runs; and `medaka_explain` took one place a call,
  so Sonnet read the source instead and had one place of fifteen wrong in 2 of 3 runs.

## What was asked

With the fixes since the second evaluation, is the tree's MCP server better for an agent
than no server? The second evaluation's answer was: as often right, faster on wide
changes, no help to a weaker model overall.

| Arm | MCP server |
| --- | --- |
| shell | none |
| tree | `medaka mcp` of the compiler under test, five tools |
| before | `medaka mcp` of the build the second evaluation counted (Haiku only) |

The conditions were written down before the first paid trial and are quoted in
[Conditions](#conditions). In brief: main at `270612909` (the merge of PR #5892) with
commit `007a686e9` on top, the same `medaka` on PATH in every arm, tool search on,
`claude -p` 2.1.358 at medium effort, and the second evaluation's workspace trees and
answer keys, byte for byte.

**Seven tasks**, chosen for cost: the six of the second evaluation that the server could
bear on and that cost under $0.25 a Sonnet trial, and one new one.

| Task | What it asks |
| --- | --- |
| rename-record-field | Rename a field that another record of the tree also has (61 places, 12 files) |
| rename-common-function | Rename a function 14 files use, where other modules have one of the name |
| change-common-signature | Add a parameter to a function with many callers |
| needs-an-instance | Make a program compile that lacks an instance |
| dispatch-table | Say which `impl` runs at each of 15 places of a small program |
| unused-exports | Say which exports of one module no other file uses |
| uses-of-record-field | List every line that reads or writes one field (new) |

`uses-of-record-field` was written after `medaka_find` learned to decide a field's uses by
checking, for that ability. Its key is the lines the reference solution of
`rename-record-field` changes. It is a task chosen to suit the tool, and is to be read as
such.

A run is **correct** when every criterion of its task holds and no limit was hit. All
criteria of these tasks are decided by program.

## Sonnet

| Task | shell: correct, median s (range) | tree: correct, median s (range) | server calls |
| --- | --- | --- | --- |
| change-common-signature | 3/3, 258 (180-865) | 3/3, 178 (64-185) | 3 of 3 runs |
| dispatch-table | 3/3, 28 (26-34) | 1/3, 24 (17-24) | none |
| needs-an-instance | 3/3, 96 (85-118) | 3/3, 88 (70-89) | none |
| rename-common-function | 3/3, 532 (482-535) | 3/3, 133 (109-146) | 3 of 3 |
| rename-record-field | 3/3, 293 (247-315) | 3/3, 186 (147-238) | 3 of 3 |
| unused-exports | 3/3, 311 (16-350) | 3/3, 17 (15-22) | none |
| uses-of-record-field | 3/3, 94 (86-124) | 3/3, 63 (63-72) | 3 of 3 |
| all | 21/21, 5,076 s, $3.10 | 19/21, 1,950 s, $2.39 | |

Input with cached tokens: 3.5 million with a shell, 2.8 million with the server. Tool
calls that returned an error: 11 and 3.

- **Where the server was called, the run was shorter**: 0.69, 0.25, 0.64 and 0.67 of the
  shell's median. The function rename is the plainest case: one `medaka_rename`, then
  `medaka_check` and `medaka_test`, against a scripted replacement checked file by file.
- **`unused-exports` is not the server's doing.** No server run called it. They scripted
  the count and answered in 15 to 22 seconds, as one shell run did. The two slow shell
  runs went on to delete the exports in a copy and compile it, which the server runs did
  not do. All six answers are right.
- **`dispatch-table` lost two runs without a tool call.** In all three server runs the
  agent loaded `medaka_explain`, which answered one place a call, and read the source
  instead. Two of them gave line 18 for a place whose `impl` is at line 16. The three
  shell runs read the source too and were right. Three runs an arm do not tell a cause
  from chance; what the runs do show is that the tool was not worth 15 calls to Sonnet.
- **`medaka_test` was called 13 times** and could not run a test, as `medaka test` could
  not in this workspace (see [Limits](#limits)).

## Haiku

| Task | shell | before | tree |
| --- | --- | --- | --- |
| change-common-signature | 5/5, 131 s | 5/5, 89 s | 5/5, 86 s |
| dispatch-table | 5/5, 61 s | 4/5, 54 s | 4/5, 47 s |
| needs-an-instance | 5/5, 138 s | 5/5, 161 s | 5/5, 101 s |
| rename-common-function | 5/5, 105 s | 3/5, 120 s | 2/5, 68 s |
| rename-record-field | 1/5, 203 s | 5/5, 283 s | 5/5, 90 s |
| unused-exports | 4/5, 45 s | 2/5, 48 s | 4/5, 49 s |
| uses-of-record-field | 4/5, 82 s | 5/5, 77 s | 5/5, 69 s |
| all | 29/35, 3,754 s, $0.68 | 29/35, 4,936 s, $0.51 | 30/35, 2,635 s, $0.38 |

Correct runs and the median time. Input with cached tokens: 15.0, 10.5 and 7.7 million.
Turns a run, mean: 18.6, 21.0 and 12.5.

- **The field rename is the server's clearest gain, and it got faster.** By shell Haiku
  renamed two places of the other record in 4 of 5 runs. With either server it was right
  in all 10. The earlier server took 283 seconds, this one 90.
- **The function rename is the server's clearest loss.** `medaka_rename` edits code and
  lists the comment and string places it leaves. Two of the eight are the titles of the
  tests of the renamed function, which the key counts. Haiku read "which no rename edits"
  as a decision made for it and left them in 5 of 10 server runs ("Renaming those was not
  in the edit set, so I left them"). By shell it replaced the word everywhere and was
  right 5 of 5. Sonnet edited the titles by hand in all 3 server runs.
- **Tracing a field's uses took one call where it took fifteen.** `uses-of-record-field`:
  5 calls of `medaka_find` in 5 runs with this server; 8 of `medaka_find` and 73 of
  `medaka_explain` with the earlier one, one run of which took 665 seconds.
- **Asked for unused exports, the server was a loop.** Two server runs asked
  `medaka_find` about each export in turn, 41 and 42 calls, and one asked 67 times and
  still missed a name. The other runs counted with the shell.
- **`dispatch-table`**: Haiku called `medaka_explain` 6 to 15 times a run. One run with
  the earlier server had five places wrong, and one with this server the place Sonnet
  missed.

## What changed because of it

On the branch that carries this report, after the series and not measured by it:

- `medaka_explain` with a `file` alone lists every dispatch of the file as the
  typechecker decided it, and with a `line` those of the line.
- `medaka_find` with a `file` and `what: "uses"` says how much the other files use each
  export, and which they use nowhere. On the task's module it names the key's 18.
- A rename edits the comments and test titles that can only be about the renamed name and
  write it as code, and takes `mentions` to edit all such places or none.
- A doctest's expression is code: `medaka_find` lists its names and `medaka_rename`
  edits them.

## Limits

- **Small.** Three runs a cell for Sonnet and five for Haiku. A difference of one run is
  not a finding, and the times are from a shared box whose mean load at a trial's start
  was 8 to 11.
- **One new task suits the tool** (above).
- **`medaka test` did not run in the workspace**, in any arm: the tree's
  `medaka-test-pins.toml` is in an older format than the compiler under test reads
  ("missing string-array field 'detail_lines'"). Agents said so in their answers or
  copied the tree without the file. No criterion needs a test to run.
- **The `before` arm is the earlier server with the new compiler on its shell**, so it
  shows the server's change alone.
- **No `service` arm**: the second evaluation found nothing it did that the tree's server
  did not.

## Faults and corrections

- **Two Sonnet trials were lost and run again.** Claude Code 2.1.358 writes a `system`
  event `permission_denied` whose `message` is text; the transcript reader took every
  message for an object and raised, and the trial's result was lost with its workspace
  (`rename-record-field` tree 2, `rename-common-function` shell 1). The reader was fixed
  and both were run again. Their first runs cost $0.31, which the harness's total does not
  count and the $7.39 above does.
- **The budget guard stopped the Haiku label once**, at 71 of 105 trials, because three
  trials in flight reserve $3.75. The rest ran two at a time. Every planned trial has a
  result.
- **Found before the first paid trial and fixed in the build under test**:
  `medaka_find` with a `name` and a `file` answered over every declaration of the name in
  the project, and with a `name` beside a `line` asked for a `symbol` (commit
  `007a686e9`).

## Conditions

As written before the first paid trial (`CONDITIONS.md` in the series' directory):

- Budget $10 over every label. Toolchain under test: main at `270612909` plus commit
  `007a686e9` on branch `mcp/eval-3`; binary SHA-256 begins `04a63e1ceebf9625`. It is the
  `medaka` on PATH in every arm and the tree arm's server.
- Arm `before`: the `medaka mcp` of the second evaluation's counted build (`782eb21d7`,
  SHA-256 begins `3b79bd72cdad7e8d`).
- Workspace trees and answer keys copied from the second evaluation, byte for byte.
  `evaluate.py check` passed for the seven tasks: each reference solution passes and each
  untouched workspace fails.
- Harness: `scripts/mcp_bench/evaluate.py` of the branch, with an arm `before`
  (`--before-root`) and the third task file added. Tool search on.
- Plan: label `sonnet`, arms shell and tree, three repetitions, 42 trials; label `haiku`,
  arms shell, before and tree, five repetitions, 105 trials; Sonnet first; a trial the
  budget stops is named and not run elsewhere.
- Read from it: correct runs an arm, time a task, cost.

The runs are in [results-sonnet.json](results-sonnet.json) and
[results-haiku.json](results-haiku.json).
